<#
.SYNOPSIS
    Orchestrates a GitHub Actions build: cancels stale runs, dispatches new one, waits for completion.
.DESCRIPTION
    Full pipeline manager for OrcaSlicer CI:
    1. Finds and cancels any pending/in-progress runs for the same branch (clears concurrency group)
    2. Dispatches a new workflow_dispatch for build_all.yml
    3. Waits for completion with live progress updates (shows running jobs, runner info)
    4. Reports final status with job summary (success/failed/skipped counts)
.PARAMETER Repo
    Repository in 'owner/repo' format (default: Depact/OrcaSlicer-Fork)
.PARAMETER Branch
    Branch to build (default: current git branch)
.PARAMETER Workflow
    Workflow file to dispatch (default: build_all.yml)
.PARAMETER Token
    GitHub token with 'workflow' scope (uses \$env:GITHUB_TOKEN by default)
.PARAMETER Wait
    Whether to wait for completion (default: $true)
.PARAMETER TimeoutMinutes
    Max minutes to wait (default: 180)
.PARAMETER Inputs
    Hashtable of workflow inputs (default: @{})
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -Branch 'feat/build-performance' -Wait $true -TimeoutMinutes 180
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -Token $env:GITHUB_TOKEN -Wait $false
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -Inputs @{ 'build-deps-only' = $true; 'clean-build' = $false }
#>

param(
    [string]$Repo = "Depact/OrcaSlicer-Fork",
    [string]$Branch,
    [string]$Workflow = "build_all.yml",
    [string]$Token,
    [bool]$Wait = $true,
    [int]$TimeoutMinutes = 180,
    [hashtable]$Inputs = @{}
)

# Import the module
$modulePath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "OrcaCI.psm1"
Import-Module $modulePath -Force

function Get-CurrentBranch {
    try {
        $branch = git rev-parse --abbrev-ref HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $branch) { return $branch.Trim() }
    } catch {}
    return "main"
}

function Get-StateColor {
    param([string]$State)
    switch ($State) {
        'success' { 'Green' }
        'failure' { 'Red' }
        'in_progress' { 'Yellow' }
        'cancelled' { 'DarkYellow' }
        'timed_out' { 'Red' }
        default { 'Gray' }
    }
}

# Dispatch and cancel need the 'workflow' scope, which the GITHUB_TOKEN user env
# var does not carry. Fall back to the token Git Credential Manager holds for Depact.
if (-not $Token) {
    $Token = $env:GITHUB_TOKEN
    if (-not ($Token -and (Test-TokenScope -Token $Token -Scope 'workflow'))) {
        $stored = Get-StoredGitHubToken
        if ($stored -and (Test-TokenScope -Token $stored -Scope 'workflow')) {
            if ($Token) { Write-Host "Note:      \$env:GITHUB_TOKEN lacks 'workflow' scope, using the stored Depact credential" -ForegroundColor DarkYellow }
            $Token = $stored
        }
    }
    if (-not $Token) { throw "No usable GitHub token. Set `$env:GITHUB_TOKEN or run: [Environment]::SetEnvironmentVariable('GITHUB_TOKEN', '<token>', 'User')" }
}

$targetBranch = if ($Branch) { $Branch } else { Get-CurrentBranch }
Write-Host "=== OrcaSlicer CI Build Orchestrator ===" -ForegroundColor Cyan
Write-Host "Repo:      $Repo"
Write-Host "Branch:    $targetBranch"
Write-Host "Workflow:  $Workflow"
Write-Host "Wait:      $Wait"
Write-Host "Timeout:   ${TimeoutMinutes}min"
Write-Host "Inputs:    $($Inputs.Count) items"
Write-Host ""

# Step 1: Find and cancel stale runs
Write-Host "[1/4] Checking for stale runs on '$targetBranch'..." -ForegroundColor Yellow
$inProgressRuns = Get-Runs -Repo $Repo -Branch $targetBranch -Status "in_progress" -PerPage 20 -Token $Token
$queuedRuns = Get-Runs -Repo $Repo -Branch $targetBranch -Status "queued" -PerPage 20 -Token $Token
$staleRuns = @($inProgressRuns.workflow_runs) + @($queuedRuns.workflow_runs)

$cancelledCount = 0
if ($staleRuns) {
    foreach ($run in $staleRuns) {
        if ($run.name -like "*build*" -or $run.workflow_id -like "*build*") {
            Write-Host "  Cancelling run #$($run.id) ($($run.display_title)) - status: $($run.status)" -ForegroundColor Red
            try {
                Cancel-Run -Repo $Repo -RunId $run.id -Token $Token
                $cancelledCount++
            } catch {
                Write-Warning "  Failed to cancel run #$($run.id): $_"
            }
        }
    }
}
if ($cancelledCount -gt 0) {
    Write-Host "  Cancelled $cancelledCount run(s)" -ForegroundColor Green
    # Give GitHub a moment to process cancellations
    Start-Sleep -Seconds 3
} else {
    Write-Host "  No stale runs found" -ForegroundColor Green
}

# Step 2: Dispatch new workflow
Write-Host "[2/4] Dispatching $Workflow on '$targetBranch'..." -ForegroundColor Yellow
$dispatchTime = (Get-Date).ToUniversalTime()
try {
    Dispatch-Workflow -Repo $Repo -WorkflowId $Workflow -Ref $targetBranch -Inputs $Inputs -Token $Token
} catch {
    throw "Failed to dispatch workflow: $_"
}

if (-not $Wait) {
    Write-Host "[3/4] Dispatched. Not waiting (-Wait `$false)." -ForegroundColor Green
    Write-Host "Check progress at: https://github.com/$Repo/actions" -ForegroundColor Cyan
    exit 0
}

# Step 3: Wait for the new run to appear and complete
Write-Host "[3/4] Waiting for workflow to start..." -ForegroundColor Yellow
$startTime = Get-Date
$timeout = New-TimeSpan -Minutes $TimeoutMinutes
$runId = $null
$run = $null

do {
    Start-Sleep -Seconds 10
    $elapsed = (Get-Date) - $startTime
    if ($elapsed -gt $timeout) {
        throw "Timeout waiting for workflow to start (${TimeoutMinutes}min)"
    }
    $runs = Get-Runs -Repo $Repo -Branch $targetBranch -Event "workflow_dispatch" -PerPage 10 -Token $Token
    if ($runs.workflow_runs) {
        # Older dispatches on the branch sit in this list, so match one created after
        # the dispatch call, allowing 60s of clock skew between us and GitHub.
        $candidate = $runs.workflow_runs |
            Where-Object { $_.name -like "*build*" -and ([datetime]$_.created_at).ToUniversalTime() -ge $dispatchTime.AddSeconds(-60) } |
            Select-Object -First 1
        if ($candidate) {
            $runId = $candidate.id
            $run = $candidate
            break
        }
    }
    Write-Host "  Still waiting for run to appear... ($([math]::Round($elapsed.TotalMinutes, 1))min elapsed)"
} while ($true)

Write-Host "  Found run #${runId}: $($run.display_title) - status: $($run.status)" -ForegroundColor Green
Write-Host "[4/4] Monitoring run #${runId}..." -ForegroundColor Yellow

# Monitor loop
$lastJobStatus = @{}
$lastReportTime = $null

do {
    Start-Sleep -Seconds 15
    $elapsed = (Get-Date) - $startTime
    if ($elapsed -gt $timeout) {
        throw "Timeout after ${TimeoutMinutes} minutes"
    }

    $runDetails = Get-RunDetails -Repo $Repo -RunId $runId -Token $Token
    $jobsResponse = Get-Jobs -Repo $Repo -RunId $runId -Token $Token

    $status = $runDetails.status
    $conclusion = $runDetails.conclusion

    # Process jobs
    $jobs = @()
    if ($jobsResponse.jobs) { $jobs = $jobsResponse.jobs }

    # Build status summary
    $counts = @{ success = 0; failure = 0; cancelled = 0; skipped = 0; in_progress = 0; queued = 0; waiting = 0; other = 0 }
    $runningJobs = @()

    foreach ($job in $jobs) {
        $state = if ($job.conclusion) { $job.conclusion } else { $job.status }
        if ($counts.ContainsKey($state)) { $counts[$state]++ } else { $counts.other++ }
        if ($job.status -eq 'in_progress') { $runningJobs += $job }
    }

    # Report changes
    $changed = $false
    foreach ($job in $jobs) {
        $key = "$($job.id)"
        $state = if ($job.conclusion) { $job.conclusion } else { $job.status }
        if (-not $lastJobStatus.ContainsKey($key) -or $lastJobStatus[$key] -ne $state) {
            $runner = if ($job.runner_name) { " [$($job.runner_name)]" } else { "" }
            $labels = if ($job.runner_labels) { " ($($job.runner_labels -join ','))" } else { "" }
            Write-Host "  Job: $($job.name) -> $state$runner$labels" -ForegroundColor (Get-StateColor $state)
            $lastJobStatus[$key] = $state
            $changed = $true
        }
    }

    # Periodic summary
    $now = Get-Date
    if (-not $lastReportTime -or ($now - $lastReportTime).TotalMinutes -ge 2) {
        $summary = "  Status: $status"
        if ($conclusion) { $summary += " ($conclusion)" }
        $summary += " | Jobs: $($counts.success) OK $($counts.failure) FAIL $($counts.in_progress) RUN $($counts.queued) QUEUED $($counts.skipped) SKIP $($counts.cancelled) CANCEL"
        $summary += " | Elapsed: $(Format-Duration [math]::Round($elapsed.TotalSeconds))"
        Write-Host $summary -ForegroundColor Cyan
        $lastReportTime = $now
    }

} until ($status -eq 'completed')

# Step 5: Final report
Write-Host ""
Write-Host "=== BUILD COMPLETE ===" -ForegroundColor (Get-StateColor $(if ($conclusion -eq 'success') { 'success' } else { 'failure' }))
Write-Host "Run:       #$runId"
Write-Host "Workflow:  $($runDetails.name)"
Write-Host "Branch:    $($runDetails.head_branch)"
Write-Host "Commit:    $($runDetails.head_sha.Substring(0,8))"
Write-Host "Conclusion: $conclusion"
Write-Host "Duration:  $(Format-Duration [math]::Round(((Get-Date) - $startTime).TotalSeconds))"
Write-Host ""

# Final job summary
$finalJobs = Get-Jobs -Repo $Repo -RunId $runId -Token $Token
$summary = @{ success = 0; failure = 0; cancelled = 0; skipped = 0; other = 0 }
if ($finalJobs.jobs) {
    foreach ($job in $finalJobs.jobs) {
        $state = if ($job.conclusion) { $job.conclusion } else { $job.status }
        if ($summary.ContainsKey($state)) { $summary[$state]++ } else { $summary.other++ }
    }
}

Write-Host "Job Summary:" -ForegroundColor Cyan
Write-Host "  OK:      $($summary.success)"
Write-Host "  FAIL:    $($summary.failure)" -ForegroundColor $(if ($summary.failure -gt 0) { 'Red' } else { 'Gray' })
Write-Host "  CANCEL:  $($summary.cancelled)"
Write-Host "  SKIP:    $($summary.skipped)"
Write-Host "  OTHER:   $($summary.other)"
Write-Host ""

if ($conclusion -ne 'success') {
    Write-Host "Failed jobs:" -ForegroundColor Red
    if ($finalJobs.jobs) {
        foreach ($job in $finalJobs.jobs) {
            if ($job.conclusion -eq 'failure' -or $job.conclusion -eq 'cancelled' -or $job.conclusion -eq 'timed_out') {
                Write-Host "  - $($job.name) ($($job.conclusion))" -ForegroundColor Red
            }
        }
    }
    exit 1
}

Write-Host "Build succeeded!" -ForegroundColor Green
exit 0