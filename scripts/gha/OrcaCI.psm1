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

function Get-AuthHeaders {
    param([string]$Token)
    $t = if ($Token) { $Token } elseif ($script:DefaultToken) { $script:DefaultToken } else { throw "No GitHub token provided. Set \$env:GITHUB_TOKEN or pass -Token." }
    @{ Authorization = "Bearer $t" } + $script:DefaultHeaders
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
    Repository in 'owner/repo' format (default: Depact/OrcaSlicer)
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
    GitHub token (uses \$env:GITHUB_TOKEN by default)
.EXAMPLE
    Get-Runs -Branch 'main' -Status 'in_progress'
.EXAMPLE
    Get-Runs -Repo 'owner/repo' -Conclusion 'failure' -PerPage 50
#>
function Get-Runs {
    param(
        [string]$Repo = "Depact/OrcaSlicer",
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
        [string]$Repo = "Depact/OrcaSlicer",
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
        [string]$Repo = "Depact/OrcaSlicer",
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
        [string]$Repo = "Depact/OrcaSlicer",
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
        [string]$Repo = "Depact/OrcaSlicer",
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

Export-ModuleMember -Function Get-Runs, Get-RunDetails, Get-Jobs, Cancel-Run, Dispatch-Workflow, Format-Duration