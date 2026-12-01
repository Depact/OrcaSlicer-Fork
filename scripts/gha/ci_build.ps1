<#
.SYNOPSIS
    Orchestrates a GitHub Actions build: cancels stale runs, dispatches a new one,
    waits for it to finish, and reports or acts on the result.
.DESCRIPTION
    Full pipeline manager for OrcaSlicer CI:
    1. Finds and cancels pending/in-progress runs for the same branch (clears concurrency group)
    2. Dispatches a new workflow_dispatch for build_all.yml
    3. Waits for completion, printing job transitions and a status line every 2 minutes
    4. Reacts to the result: on success a short summary, on failure the failed jobs,
       failed steps and the error lines from their logs. -OnFailure Rerun re-runs the
       failed jobs automatically (MaxReruns times) before giving up.
    5. Exits 0 on success, 1 otherwise, so it can be used from scripts and CI.
.PARAMETER Repo
    Repository in 'owner/repo' format (default: Depact/OrcaSlicer-Fork)
.PARAMETER Branch
    Branch to build (default: current git branch)
.PARAMETER Workflow
    Workflow file to dispatch (default: build_all.yml)
.PARAMETER Token
    GitHub token with 'workflow' scope. Defaults to $env:GITHUB_TOKEN, then the
    credential Git Credential Manager stored for Depact.
.PARAMETER Wait
    Wait for the run to finish (default: $true)
.PARAMETER TimeoutMinutes
    Max minutes to wait for the whole pipeline, reruns included (default: 180)
.PARAMETER Inputs
    Hashtable of workflow inputs (default: @{})
.PARAMETER OnFailure
    Report (default) prints the failure detail, Rerun retries failed jobs up to
    -MaxReruns times, None skips the failure detail.
.PARAMETER MaxReruns
    How many times failed jobs are re-run when -OnFailure Rerun (default: 1)
.PARAMETER LogLines
    How many error lines to print per failed job (default: 40)
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -Branch 'feat/build-performance' -Wait $true -TimeoutMinutes 180
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -Wait $false
.EXAMPLE
    .\scripts\gha\ci_build.ps1 -OnFailure Rerun -MaxReruns 2
#>

param(
    [string]$Repo = "Depact/OrcaSlicer-Fork",
    [string]$Branch,
    [string]$Workflow = "build_all.yml",
    [string]$Token,
    [long]$RunId,
    [bool]$Wait = $true,
    [int]$TimeoutMinutes = 180,
    [hashtable]$Inputs = @{},
    [ValidateSet('Report', 'Rerun', 'None')]
    [string]$OnFailure = 'Report',
    [int]$MaxReruns = 1,
    [int]$LogLines = 40
)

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
            if ($Token) { Write-Host "Note:      the GITHUB_TOKEN env var lacks 'workflow' scope, using the stored Depact credential" -ForegroundColor DarkYellow }
            $Token = $stored
        }
    }
    if (-not $Token) { throw "No usable GitHub token. Set `$env:GITHUB_TOKEN or run: [Environment]::SetEnvironmentVariable('GITHUB_TOKEN', '<token>', 'User')" }
}

$targetBranch = if ($Branch) { $Branch } else { Get-CurrentBranch }
$runUrl = "https://github.com/$Repo/actions/runs"

Write-Host "=== OrcaSlicer CI Build Orchestrator ===" -ForegroundColor Cyan
Write-Host "Repo:      $Repo"
Write-Host "Branch:    $targetBranch"
Write-Host "Workflow:  $Workflow"
Write-Host "Wait:      $Wait"
Write-Host "Timeout:   ${TimeoutMinutes}min"
Write-Host "Inputs:    $($Inputs.Count) items"
Write-Host "OnFailure: $OnFailure (max reruns: $MaxReruns)"
Write-Host ""

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)

if ($RunId) {
    Write-Host "[1/3] Attaching to existing run #$RunId (no dispatch)" -ForegroundColor Yellow
    $run = Get-RunDetails -Repo $Repo -RunId $RunId -Token $Token
    if (-not $Wait) {
        Write-Host "  Status: $($run.status) ($($run.conclusion))" -ForegroundColor Cyan
        Write-Host "  $($run.html_url)" -ForegroundColor Cyan
        exit 0
    }
} else {
    # Step 1: Find and cancel stale runs
    Write-Host "[1/4] Checking for stale runs on '$targetBranch'..." -ForegroundColor Yellow
    $inProgressRuns = Get-Runs -Repo $Repo -Branch $targetBranch -Status "in_progress" -PerPage 20 -Token $Token
    $queuedRuns = Get-Runs -Repo $Repo -Branch $targetBranch -Status "queued" -PerPage 20 -Token $Token
    $staleRuns = @($inProgressRuns.workflow_runs) + @($queuedRuns.workflow_runs)

    $cancelledCount = 0
    foreach ($staleRun in $staleRuns) {
        if ($staleRun.name -notlike "*build*") { continue }
        Write-Host "  Cancelling run #$($staleRun.id) ($($staleRun.display_title)) - status: $($staleRun.status)" -ForegroundColor Red
        try {
            Cancel-Run -Repo $Repo -RunId $staleRun.id -Token $Token
            $cancelledCount++
        } catch {
            Write-Warning "  Failed to cancel run #$($staleRun.id): $_"
        }
    }
    if ($cancelledCount -gt 0) {
        Write-Host "  Cancelled $cancelledCount run(s)" -ForegroundColor Green
        # GitHub needs a moment to release the concurrency group after a cancel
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

    # Step 3: Wait for the new run to appear
    Write-Host "[3/4] Waiting for workflow to start..." -ForegroundColor Yellow
    $foundRun = $null
    while (-not $foundRun) {
        Start-Sleep -Seconds 10
        if ((Get-Date) -gt $deadline) { throw "Timeout waiting for workflow to start (${TimeoutMinutes}min)" }
        $runs = Get-Runs -Repo $Repo -Branch $targetBranch -Event "workflow_dispatch" -PerPage 10 -Token $Token
        if ($runs.workflow_runs) {
            # Older dispatches on this branch are in the list too, so only accept a run
            # created after the dispatch call, allowing 60s of clock skew with GitHub.
            $foundRun = $runs.workflow_runs |
                Where-Object {
                    $_.name -like "*build*" -and
                    ([datetime]$_.created_at).ToUniversalTime() -ge $dispatchTime.AddSeconds(-60)
                } |
                Select-Object -First 1
        }
        if (-not $foundRun) { Write-Host "  Still waiting for run to appear..." }
    }
    $run = $foundRun
    $RunId = $foundRun.id
}

Write-Host "  Found run #${RunId}: $($run.display_title)" -ForegroundColor Green
Write-Host "[4/4] Monitoring run #${RunId}..." -ForegroundColor Yellow

function Watch-Run {
    param([long]$RunId, [datetime]$Deadline)

    $lastJobStatus = @{}
    $lastReportAt = $null

    while ($true) {
        Start-Sleep -Seconds 15
        if ((Get-Date) -gt $Deadline) { throw "Timeout after ${TimeoutMinutes} minutes" }

        $details = Get-RunDetails -Repo $Repo -RunId $RunId -Token $Token
        $jobList = @()
        $jobResponse = Get-Jobs -Repo $Repo -RunId $RunId -Token $Token
        if ($jobResponse.jobs) { $jobList = $jobResponse.jobs }

        $counts = @{ success = 0; failure = 0; cancelled = 0; skipped = 0; in_progress = 0; queued = 0; waiting = 0; other = 0 }
        foreach ($job in $jobList) {
            $state = if ($job.conclusion) { $job.conclusion } else { $job.status }
            if ($counts.ContainsKey($state)) { $counts[$state]++ } else { $counts.other++ }
        }

        foreach ($job in $jobList) {
            $key = "$($job.id)"
            $state = if ($job.conclusion) { $job.conclusion } else { $job.status }
            if ($lastJobStatus[$key] -ne $state) {
                $runner = if ($job.runner_name) { " [$($job.runner_name)]" } else { "" }
                Write-Host "  Job: $($job.name) -> $state$runner" -ForegroundColor (Get-StateColor $state)
                $lastJobStatus[$key] = $state
            }
        }

        $now = Get-Date
        if (-not $lastReportAt -or ($now - $lastReportAt).TotalMinutes -ge 2) {
            $line = "  Status: $($details.status)"
            if ($details.conclusion) { $line += " ($($details.conclusion))" }
            $line += " | attempt $($details.run_attempt) | Jobs: $($counts.success) OK, $($counts.failure) FAIL, $($counts.in_progress) RUN, $($counts.queued) QUEUED, $($counts.skipped) SKIP"
            $line += " | Elapsed: $(Format-Duration ([int][math]::Round(((Get-Date) - $script:startTime).TotalSeconds)))"
            Write-Host $line -ForegroundColor Cyan
            $lastReportAt = $now
        }

        if ($details.status -eq 'completed') { return $details }
    }
}

# Step 4: Wait, then react to the conclusion
$script:startTime = Get-Date
$attempt = 1
$details = $null

while ($true) {
    $details = Watch-Run -RunId $RunId -Deadline $deadline
    $conclusion = $details.conclusion

    $retryable = $conclusion -in @('failure', 'timed_out', 'startup_failure')
    if ($OnFailure -eq 'Rerun' -and $retryable -and $attempt -le $MaxReruns) {
        Write-Host ""
        Write-Host "Run finished '$conclusion'. Re-running failed jobs (attempt $attempt of $MaxReruns)..." -ForegroundColor Yellow
        Rerun-FailedJobs -Repo $Repo -RunId $RunId -Token $Token
        $attempt++
        Start-Sleep -Seconds 10
        continue
    }
    break
}

# Step 5: Final report
$succeeded = $details.conclusion -eq 'success'
Write-Host ""
Write-Host "=== BUILD $(if ($succeeded) { 'SUCCEEDED' } else { 'FAILED' }) ===" -ForegroundColor (Get-StateColor $(if ($succeeded) { 'success' } else { 'failure' }))
Write-Host "Run:        #$RunId  ($($details.run_attempt) attempt(s))"
Write-Host "Workflow:   $($details.name)"
Write-Host "Branch:     $($details.head_branch)"
Write-Host "Commit:     $($details.head_sha.Substring(0,8))"
Write-Host "Conclusion: $($details.conclusion)"
Write-Host "Duration:   $(Format-Duration ([int][math]::Round(((Get-Date) - $script:startTime).TotalSeconds)))"
Write-Host "URL:        $($details.html_url)"
Write-Host ""

$finalJobs = Get-Jobs -Repo $Repo -RunId $RunId -Token $Token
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

if (-not $succeeded -and $OnFailure -ne 'None') {
    Show-RunFailure -Repo $Repo -RunId $RunId -Token $Token -MaxLines $LogLines
    exit 1
}

if ($succeeded) {
    Write-Host ""
    Write-Host "Build succeeded." -ForegroundColor Green
    exit 0
}

Write-Host ""
Write-Host "Run finished '$($details.conclusion)'." -ForegroundColor Yellow
exit 1
