function Invoke-BuildStep {
    param(
        [string]$Label,
        [string]$LogPath,
        [string[]]$Command,
        [string[]]$Arguments,
        [int]$TimeoutMinutes = 120,
        [int]$MaxRetries = 2
    )

    $previousPreference = $ErrorActionPreference
    $exceptionCaught = $null
    $exitCode = $null

    # Stream the log line by line instead of buffering it for the whole step: a
    # 30 minute build killed with Ctrl+C must still leave the log of what ran.
    $logWriter = $null
    if ($LogPath) {
        $logWriter = New-Object System.IO.StreamWriter($LogPath, $false, (New-Object System.Text.UTF8Encoding($false)))
        $logWriter.AutoFlush = $true
    }

    # Native tools report progress and errors on stderr. With 'Stop' the first
    # such line becomes a terminating error that hides the real failure, so the
    # preference is relaxed for the duration of the call.
    $ErrorActionPreference = "Continue"

    $timeoutMs = $TimeoutMinutes * 60 * 1000

    try {
        $lastLine = ""
        $retryCount = 0
        while ($true) {
            $processStartInfo = New-Object System.Diagnostics.ProcessStartInfo
            $processStartInfo.FileName = $Command
            if ($Arguments) { $processStartInfo.Arguments = $Arguments -join ' ' }
            $processStartInfo.UseShellExecute = $false
            $processStartInfo.RedirectStandardOutput = $true
            $processStartInfo.RedirectStandardError = $true
            $processStartInfo.CreateNoWindow = $true

            $process = New-Object System.Diagnostics.Process
            $process.StartInfo = $processStartInfo
            $process.Start() | Out-Null

            # Read stdout and stderr concurrently so neither pipe blocks the other.
            $stdoutReader = $process.StandardOutput
            $stderrReader = $process.StandardError
            $stdoutTask = [System.Threading.Tasks.Task]::Factory.StartNew({
                while ($null -ne ($line = $stdoutReader.ReadLine())) {
                    $raw = Format-StepOutputLine -Text $line -LastLine ([ref]$lastLine)
                    if (-not $raw) { return }
                    if ($raw -match '(?i)(error:|fatal:|FAILED:|^error\s|^fatal\s|^\s*error\s)') {
                        Write-Host $raw -ForegroundColor Red
                    } else {
                        Write-Host $raw -ForegroundColor DarkGray
                    }
                    if ($logWriter) { $logWriter.WriteLine($raw) }
                }
            })
            $stderrTask = [System.Threading.Tasks.Task]::Factory.StartNew({
                while ($null -ne ($line = $stderrReader.ReadLine())) {
                    $raw = Format-StepOutputLine -Text $line -LastLine ([ref]$lastLine)
                    if (-not $raw) { return }
                    if ($raw -match '(?i)(error:|fatal:|FAILED:|^error\s|^fatal\s|^\s*error\s)') {
                        Write-Host $raw -ForegroundColor Red
                    } else {
                        Write-Host $raw -ForegroundColor DarkGray
                    }
                    if ($logWriter) { $logWriter.WriteLine($raw) }
                }
            })

            $process.WaitForExit($timeoutMs) | Out-Null

            # Wait for the reader tasks to finish draining remaining output.
            # WaitAll throws AggregateException if any task faulted; ignore that
            # because the process exit code is what matters.
            try {
                [System.Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask), $timeoutMs) | Out-Null
            } catch {
                # Task faulted; we still have the process exit code below.
            }

            $attemptException = $null
            if (-not $process.HasExited) {
                # Process is still running after timeout: kill it and its children.
                try { $process.Kill() } catch {}
                $process.WaitForExit() | Out-Null
                $exitCode = -1  # timeout sentinel
                $attemptException = "timeout after $TimeoutMinutes minutes"
            } else {
                $exitCode = $process.ExitCode
            }

            $process.Dispose()

            if (-not $attemptException -and $exitCode -eq 0) {
                break  # success
            }

            $retryCount++
            if ($retryCount -gt $MaxRetries) {
                break  # exhausted retries
            }

            $reason = if ($attemptException) { $attemptException } else { "exit $exitCode" }
            Write-Host ""
            Write-Host "--- $Label attempt $retryCount of $MaxRetries failed ($reason), retrying in 10s ---" -ForegroundColor Yellow
            Start-Sleep -Seconds 10
        }
    } catch {
        $exceptionCaught = $_
        $exitCode = 1
    } finally {
        $ErrorActionPreference = $previousPreference
        if ($logWriter) { $logWriter.Dispose() }
    }

    # The tail must go through Write-Host: callers capture this function's output,
    # so anything written to the success stream is discarded when the throw unwinds.
    $reason = if ($exceptionCaught) { $exceptionCaught.Exception.Message } else { "exit $exitCode" }
    Write-Host "--- $Label failed after $retryCount retries ($reason) ---" -ForegroundColor Red
    Show-StepLogTail -LogPath $LogPath
    throw "$Label failed after $retryCount retries ($reason)"
}