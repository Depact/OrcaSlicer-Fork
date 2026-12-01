<#
.SYNOPSIS
    PowerShell module for GitHub Actions API operations.
.DESCRIPTION
    Provides functions to interact with GitHub Actions workflows, runs, and jobs.
    Requires a GitHub token with 'workflow' scope (classic PAT) or 'Actions' permission (fine-grained).
.NOTES
    Author: OrcaSlicer team
    Token: Set $env:GITHUB_TOKEN or pass -Token parameter
#>

$script:ApiBase = "https://api.github.com"
$script:DefaultHeaders = @{
    "Accept"        = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
}
$script:DefaultToken = $env:GITHUB_TOKEN
$script:CredentialTarget = "git:https://Depact@github.com"

function Get-StoredGitHubToken {
    <#
    .SYNOPSIS
        Read the GitHub token Git Credential Manager stored for Depact.
    .DESCRIPTION
        The credential at 'git:https://Depact@github.com' is a gho_ token with
        gist, repo and workflow scope, so it can dispatch and cancel runs. The
        GITHUB_TOKEN user env var only carries 'repo'.
    #>
    param([string]$Target = $script:CredentialTarget)
    if (-not ("Win32.Cred" -as [type])) {
        Add-Type -Namespace Win32 -Name Cred -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
public struct CREDENTIAL {
  public uint Flags;
  public uint Type;
  public string TargetName;
  public string Comment;
  public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
  public uint CredentialBlobSize;
  public IntPtr CredentialBlob;
  public uint Persist;
  public uint AttributeCount;
  public IntPtr Attributes;
  public string TargetAlias;
  public string UserName;
}
[DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
public static extern bool CredReadW(string target, uint type, uint flags, out IntPtr credential);
[DllImport("advapi32.dll")]
public static extern void CredFree(IntPtr cred);
'@
    }
    $ptr = [IntPtr]::Zero
    if (-not [Win32.Cred]::CredReadW($Target, 1, 0, [ref]$ptr)) { return $null }
    try {
        $c = [Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type][Win32.Cred+CREDENTIAL])
        $blob = [byte[]]::new($c.CredentialBlobSize)
        if ($c.CredentialBlobSize -gt 0) {
            [Runtime.InteropServices.Marshal]::Copy($c.CredentialBlob, $blob, 0, $c.CredentialBlobSize)
        }
        [Text.Encoding]::Unicode.GetString($blob).TrimEnd([char]0)
    } finally {
        [Win32.Cred]::CredFree($ptr)
    }
}

function Get-AuthHeaders {
    param([string]$Token)
    $t = if ($Token) { $Token } elseif ($script:DefaultToken) { $script:DefaultToken } else { Get-StoredGitHubToken }
    if (-not $t) { throw "No GitHub token provided. Set the GITHUB_TOKEN env var or pass -Token." }
    @{ Authorization = "Bearer $t" } + $script:DefaultHeaders
}

function Test-TokenScope {
    <#
    .SYNOPSIS
        Check whether a token carries a given OAuth scope.
    .DESCRIPTION
        GitHub only reveals scopes on a 200 from /user, so this probes that endpoint
        and parses X-OAuth-Scopes. Fine-grained PATs report no scopes and are treated
        as unknown, which returns $true so the caller still tries them.
    #>
    param(
        [string]$Token,
        [string]$Scope = "workflow"
    )
    $t = if ($Token) { $Token } else { Get-StoredGitHubToken }
    if (-not $t) { return $false }
    try {
        $resp = Invoke-WebRequest -Uri "$script:ApiBase/user" -UseBasicParsing -Headers @{
            Authorization = "token $t"
            'User-Agent'  = 'OrcaCI'
        } -ErrorAction Stop
        $scopes = $resp.Headers['X-OAuth-Scopes']
        if (-not $scopes) { return $true }
        return (($scopes -split ',') | ForEach-Object { $_.Trim() }) -contains $Scope
    } catch {
        return $false
    }
}

function Invoke-GitHubApi {
    param(
        [string]$Method,
        [string]$Endpoint,
        [hashtable]$Headers,
        [string]$Body,
        [int]$ExpectedStatus = 200
    )
    try {
        $splat = @{
            Method      = $Method
            Uri         = "$script:ApiBase$Endpoint"
            Headers     = $Headers
            ContentType = 'application/json'
            ErrorAction = 'Stop'
        }
        if ($Body -and $Method -ine 'GET') { $splat.Body = $Body }
        $response = Invoke-RestMethod @splat
        return $response
    } catch {
        $statusCode = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $msg = ""
        if ($_.ErrorDetails.Message) {
            try { $msg = ($_.ErrorDetails.Message | ConvertFrom-Json).message } catch { $msg = $_.ErrorDetails.Message }
        }
        throw "GitHub API error ($statusCode): $msg"
    }
}

<#
.SYNOPSIS
    List workflow runs with optional filtering.
.DESCRIPTION
    Retrieves workflow runs for a repository, with filters for branch, status, event, and pagination.
.PARAMETER Repo
    Repository in 'owner/repo' format (default: Depact/OrcaSlicer-Fork)
.PARAMETER Branch
    Filter by branch name (e.g., 'main', 'feat/build-performance')
.PARAMETER Status
    Filter by status: 'queued', 'in_progress', 'completed'
.PARAMETER Conclusion
    Filter by conclusion: 'success', 'failure', 'neutral', 'cancelled', 'skipped', 'timed_out', 'action_required'
.PARAMETER Event
    Filter by event: 'push', 'pull_request', 'workflow_dispatch', 'schedule', etc.
.PARAMETER PerPage
    Results per page (max 100)
.PARAMETER Page
    Page number (1-based)
.PARAMETER Token
    GitHub token (defaults to the GITHUB_TOKEN env var, then the stored credential)
.EXAMPLE
    Get-Runs -Branch 'main' -Status 'in_progress'
.EXAMPLE
    Get-Runs -Repo 'owner/repo' -Conclusion 'failure' -PerPage 50
#>
function Get-Runs {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [string]$Branch,
        [string]$Status,
        [string]$Conclusion,
        [string]$Event,
        [int]$PerPage = 30,
        [int]$Page = 1,
        [string]$Token
    )
    $headers = Get-AuthHeaders -Token $Token
    $query = "per_page=$PerPage&page=$Page"
    if ($Branch) { $query += "&branch=$([uri]::EscapeDataString($Branch))" }
    if ($Status) { $query += "&status=$Status" }
    if ($Conclusion) { $query += "&conclusion=$Conclusion" }
    if ($Event) { $query += "&event=$Event" }
    $endpoint = "/repos/$Repo/actions/runs?$query"
    Invoke-GitHubApi -Method GET -Endpoint $endpoint -Headers $headers
}

<#
.SYNOPSIS
    Get detailed information for a specific workflow run.
.DESCRIPTION
    Retrieves full metadata for a single workflow run by its ID.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER RunId
    Workflow run ID (numeric)
.PARAMETER Token
    GitHub token
#>
function Get-RunDetails {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$RunId,
        [string]$Token
    )
    if (-not $RunId) { throw "RunId is required" }
    $headers = Get-AuthHeaders -Token $Token
    $endpoint = "/repos/$Repo/actions/runs/$RunId"
    Invoke-GitHubApi -Method GET -Endpoint $endpoint -Headers $headers
}

<#
.SYNOPSIS
    List jobs for a workflow run.
.DESCRIPTION
    Retrieves all jobs for a given workflow run with their status and conclusion.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER RunId
    Workflow run ID
.PARAMETER Token
    GitHub token
#>
function Get-Jobs {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$RunId,
        [string]$Token
    )
    if (-not $RunId) { throw "RunId is required" }
    $headers = Get-AuthHeaders -Token $Token
    $endpoint = "/repos/$Repo/actions/runs/$RunId/jobs?per_page=100"
    Invoke-GitHubApi -Method GET -Endpoint $endpoint -Headers $headers
}

<#
.SYNOPSIS
    Cancel a workflow run.
.DESCRIPTION
    Attempts to cancel a running or queued workflow run.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER RunId
    Workflow run ID
.PARAMETER Token
    GitHub token
#>
function Cancel-Run {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$RunId,
        [string]$Token
    )
    if (-not $RunId) { throw "RunId is required" }
    $headers = Get-AuthHeaders -Token $Token
    $endpoint = "/repos/$Repo/actions/runs/$RunId/cancel"
    Invoke-GitHubApi -Method POST -Endpoint $endpoint -Headers $headers -ExpectedStatus 202
}

<#
.SYNOPSIS
    Trigger a workflow_dispatch event.
.DESCRIPTION
    Manually triggers a workflow that has a workflow_dispatch trigger.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER WorkflowId
    Workflow file name (e.g., 'build_all.yml') or workflow ID
.PARAMETER Ref
    Git ref to run on (branch, tag, SHA). Default: 'main'
.PARAMETER Inputs
    Hashtable of workflow inputs (e.g., @{ 'build-deps-only' = $true })
.PARAMETER Token
    GitHub token
#>
function Dispatch-Workflow {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [string]$WorkflowId,
        [string]$Ref = "main",
        [hashtable]$Inputs = @{},
        [string]$Token
    )
    if (-not $WorkflowId) { throw "WorkflowId is required (e.g., 'build_all.yml')" }
    $headers = Get-AuthHeaders -Token $Token
    $body = @{ ref = $Ref; inputs = $Inputs } | ConvertTo-Json -Depth 3
    $endpoint = "/repos/$Repo/actions/workflows/$WorkflowId/dispatches"
    Invoke-GitHubApi -Method POST -Endpoint $endpoint -Headers $headers -Body $body -ExpectedStatus 204
    Write-Host "Workflow '$WorkflowId' dispatched on ref '$Ref'"
    Write-Host "  Workflow page: https://github.com/$Repo/actions/workflows/$WorkflowId"
}

<#
.SYNOPSIS
    Download the console log for a single job.
.DESCRIPTION
    The logs endpoint answers with a redirect to a signed blob URL; Invoke-RestMethod
    follows it and returns the plain text log. Returned as an array of lines.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER JobId
    Job ID (from Get-Jobs)
.PARAMETER Token
    GitHub token
.PARAMETER TailLines
    Return only the last N lines. 0 (default) returns everything.
#>
function Get-JobLogs {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$JobId,
        [string]$Token,
        [int]$TailLines = 0
    )
    if (-not $JobId) { throw "JobId is required" }
    $headers = Get-AuthHeaders -Token $Token
    $text = Invoke-GitHubApi -Method GET -Endpoint "/repos/$Repo/actions/jobs/$JobId/logs" -Headers $headers
    if ($null -eq $text) { return @() }
    $lines = @([string]$text -split "\r?\n")
    if ($TailLines -gt 0 -and $lines.Count -gt $TailLines) {
        $lines = $lines[($lines.Count - $TailLines)..($lines.Count - 1)]
    }
    $lines
}

<#
.SYNOPSIS
    Re-run only the jobs that failed in a completed run.
.DESCRIPTION
    Starts a new attempt for the failed jobs. The run ID stays the same and
    run_attempt increments, so callers must keep polling the same run.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER RunId
    Workflow run ID
.PARAMETER Token
    GitHub token
#>
function Rerun-FailedJobs {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$RunId,
        [string]$Token
    )
    if (-not $RunId) { throw "RunId is required" }
    $headers = Get-AuthHeaders -Token $Token
    Invoke-GitHubApi -Method POST -Endpoint "/repos/$Repo/actions/runs/$RunId/rerun-failed-jobs" -Headers $headers -ExpectedStatus 201
    Write-Host "Re-run of failed jobs requested for run #$RunId"
}

<#
.SYNOPSIS
    Print why a run failed: failed jobs, failed steps, and the error lines from their logs.
.DESCRIPTION
    Reads the jobs of a completed run, then for each failed job prints its failed
    steps and the lines of its console log that look like the actual cause, capped
    at MaxLines. Falls back to the log tail when no error pattern matches.
.PARAMETER Repo
    Repository in 'owner/repo' format
.PARAMETER RunId
    Workflow run ID
.PARAMETER Token
    GitHub token
.PARAMETER MaxLines
    Max error lines printed per job
#>
function Show-RunFailure {
    param(
        [string]$Repo = "Depact/OrcaSlicer-Fork",
        [long]$RunId,
        [string]$Token,
        [int]$MaxLines = 40
    )
    $jobResponse = Get-Jobs -Repo $Repo -RunId $RunId -Token $Token
    $failed = @()
    if ($jobResponse.jobs) {
        $failed = $jobResponse.jobs | Where-Object {
            $_.conclusion -in @('failure', 'cancelled', 'timed_out', 'startup_failure')
        }
    }
    if (-not $failed) {
        Write-Host "No failed jobs reported (the run may have been cancelled before any job started)." -ForegroundColor Yellow
        return
    }

    # Lines that carry the reason, not the runner's progress chatter
    $errorPattern = '##\[error\]|CMake Error|error [A-Z]{1,3}\d{3,4}|fatal error|FAILED:|^Error:|error MSB|make(\[\d+\])?: \*\*\*|Segmentation fault|No space left|exit code'

    foreach ($job in $failed) {
        Write-Host ""
        Write-Host "--- $($job.name) [$($job.conclusion)]" -ForegroundColor Red
        Write-Host "    $($job.html_url)"

        if ($job.steps) {
            $failedSteps = $job.steps | Where-Object { $_.conclusion -eq 'failure' }
            if ($failedSteps) {
                Write-Host "    Failed step(s):" -ForegroundColor Red
                foreach ($step in $failedSteps) { Write-Host "      - $($step.name)" }
            }
        }

        try {
            $log = Get-JobLogs -Repo $Repo -JobId $job.id -Token $Token
            $hits = @($log | Select-String -Pattern $errorPattern | ForEach-Object { $_.Line })
            if (-not $hits) { $hits = @($log | Where-Object { $_.Trim() } | Select-Object -Last 15) }
            if ($hits) {
                Write-Host "    Log excerpt:" -ForegroundColor DarkYellow
                foreach ($line in @($hits | Select-Object -Last $MaxLines)) {
                    # Strip ANSI colour codes and the runner's timestamp prefix
                    $clean = ($line -replace '\x1b\[[0-9;]*m', '') -replace '^\d{4}-\d\d-\d\dT[\d:.]+Z\s?', ''
                    Write-Host "      $($clean.TrimEnd())"
                }
            }
        } catch {
            Write-Host "    Could not fetch logs: $_" -ForegroundColor DarkYellow
        }
    }
}

<#
.SYNOPSIS
    Format a duration in seconds to human-readable string.
.DESCRIPTION
    Converts seconds to a compact duration string (e.g., 125s -> '2m 5s').
.PARAMETER TotalSeconds
    Duration in seconds
#>
function Format-Duration {
    param([int]$TotalSeconds)
    if ($TotalSeconds -lt 0) { return "0s" }
    $h = [math]::Floor($TotalSeconds / 3600)
    $m = [math]::Floor(($TotalSeconds % 3600) / 60)
    $s = $TotalSeconds % 60
    $parts = @()
    if ($h -gt 0) { $parts += "${h}h" }
    if ($m -gt 0 -or $h -gt 0) { $parts += "${m}m" }
    $parts += "${s}s"
    return $parts -join " "
}

Export-ModuleMember -Function Get-Runs, Get-RunDetails, Get-Jobs, Cancel-Run, Dispatch-Workflow, Format-Duration, Get-StoredGitHubToken, Test-TokenScope, Get-JobLogs, Rerun-FailedJobs, Show-RunFailure