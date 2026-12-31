function Invoke-NativeCommand {
    <#
    .SYNOPSIS
        Runs a native (non-PowerShell) command with a hard timeout and returns its
        output as text, never throwing on a non-zero exit code.

    .DESCRIPTION
        The Linux collectors are built almost entirely on shelling out to system
        binaries (lsblk, systemctl, ip, dpkg-query, rpm, smartctl, ...). Calling
        those directly with the PowerShell call operator is unsafe inside an
        unattended inventory run for three reasons:

            1. A command that blocks (a hung NFS mount under df, an unresponsive
               disk under smartctl, a stalled dnf lock) would hang the scheduled
               run forever. Invoke-Collector isolates FAILURES, not HANGS.
            2. Native stderr output surfaces in PowerShell as ErrorRecords, so with
               $ErrorActionPreference = "Stop" in the caller's scope a mere warning
               written to stderr aborts the whole collector.
            3. A missing binary throws CommandNotFoundException, which every caller
               would otherwise have to wrap individually.

        This wrapper starts the process directly (System.Diagnostics.Process),
        reads stdout/stderr asynchronously so a full pipe buffer cannot deadlock,
        waits at most -TimeoutSeconds, and kills the process tree on expiry. On any
        failure it returns $null (or -DefaultValue), so callers can use a simple
        null check instead of try/catch around every probe.

    .PARAMETER FilePath
        The executable to run. Resolved via Get-Command; when it is not on PATH the
        function returns -DefaultValue without attempting to start anything.

    .PARAMETER ArgumentList
        Arguments passed to the executable. Each element is passed as a separate
        argument, so values containing spaces need no manual quoting.

    .PARAMETER TimeoutSeconds
        Maximum wall-clock time to allow. Default 20 seconds. On expiry the process
        is killed (with its children) and -DefaultValue is returned.

    .PARAMETER DefaultValue
        Value returned when the binary is absent, the process fails to start, the
        timeout expires, or the exit code is non-zero without -IgnoreExitCode.
        Defaults to $null.

    .PARAMETER IgnoreExitCode
        Return captured stdout even when the exit code is non-zero. Several useful
        tools exit non-zero on partial success - smartctl sets bit flags in its exit
        status while still emitting valid JSON, and "systemctl is-enabled" exits 1
        for a disabled-but-present unit.

    .PARAMETER AsLines
        Return the output split into an array of non-empty lines instead of one
        string.

    .EXAMPLE
        $KernelRelease = Invoke-NativeCommand -FilePath "uname" -ArgumentList @("-r")

    .EXAMPLE
        $Units = Invoke-NativeCommand -FilePath "systemctl" `
            -ArgumentList @("list-units", "--type=service", "--all", "--no-pager", "-o", "json") `
            -TimeoutSeconds 30

    .EXAMPLE
        # smartctl reports device health through its exit code; keep the JSON anyway.
        $SmartData = Invoke-NativeCommand -FilePath "smartctl" -ArgumentList @("-j", "-H", "/dev/sda") -IgnoreExitCode

    .OUTPUTS
        System.String (default), System.String[] (with -AsLines), or the value of
        -DefaultValue on any failure.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true, Position = 0)]
        [string]
        $FilePath,

        [Parameter(Position = 1)]
        [string[]]
        $ArgumentList = @(),

        [Parameter()]
        [ValidateRange(1, 600)]
        [int]
        $TimeoutSeconds = 20,

        [Parameter()]
        [object]
        $DefaultValue = $null,

        [Parameter()]
        [switch]
        $IgnoreExitCode,

        [Parameter()]
        [switch]
        $AsLines
    )

    # Resolve the binary up front so a missing tool is a quiet miss, not an exception.
    $ResolvedCommand = Get-Command -Name $FilePath -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -eq $ResolvedCommand) {
        Write-Verbose -Message "Invoke-NativeCommand: '$FilePath' is not available on this system."
        return $DefaultValue
    }

    $ProcessInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $ProcessInfo.FileName = $ResolvedCommand.Source
    $ProcessInfo.UseShellExecute = $false
    $ProcessInfo.RedirectStandardOutput = $true
    $ProcessInfo.RedirectStandardError = $true
    $ProcessInfo.CreateNoWindow = $true

    # ProcessStartInfo.ArgumentList exists on .NET Core (PowerShell 7) only; Windows
    # PowerShell 5.1 has to fall back to the legacy single Arguments string.
    $SupportsArgumentList = $ProcessInfo.PSObject.Properties.Name -contains "ArgumentList"
    foreach ($Argument in $ArgumentList) {
        if ($SupportsArgumentList) {
            $ProcessInfo.ArgumentList.Add($Argument)
        }
        else {
            $QuotedArgument = '"' + ($Argument -replace '"', '\"') + '"'
            $ProcessInfo.Arguments = (@($ProcessInfo.Arguments, $QuotedArgument) -join " ").Trim()
        }
    }

    $Process = $null
    try {
        $Process = [System.Diagnostics.Process]::new()
        $Process.StartInfo = $ProcessInfo

        if (-not $Process.Start()) {
            Write-Verbose -Message "Invoke-NativeCommand: '$FilePath' failed to start."
            return $DefaultValue
        }

        # Read both streams concurrently via Task-based async reads, started BEFORE
        # the wait. Reading one stream synchronously to completion deadlocks as soon
        # as the other stream's pipe buffer fills, which large lsblk/rpm output does.
        #
        # These must NOT be Register-ObjectEvent handlers. Those run on the
        # PowerShell eventing queue, which is only pumped while the runspace is
        # idle - and WaitForExit() blocks the runspace, so the handlers never fire
        # and every command silently returns empty. The reads are therefore done
        # here on the .NET thread pool instead.
        $StandardOutputTask = $Process.StandardOutput.ReadToEndAsync()
        $StandardErrorTask = $Process.StandardError.ReadToEndAsync()

        if (-not $Process.WaitForExit($TimeoutSeconds * 1000)) {
            Write-Verbose -Message "Invoke-NativeCommand: '$FilePath' exceeded $TimeoutSeconds second(s) - killing."
            try { $Process.Kill($true) } catch { Write-Verbose -Message "Invoke-NativeCommand: tree kill failed; falling back."; try { $Process.Kill() } catch { Write-Verbose -Message "Invoke-NativeCommand: process already exited." } }
            # Deliberately not awaiting the read tasks here: the process is gone and
            # the caller wants the default, not a wait on an abandoned pipe.
            return $DefaultValue
        }

        # WaitForExit(timeout) can return before the readers have drained; the
        # parameterless overload waits for the streams to reach end-of-file.
        try { $Process.WaitForExit() } catch { Write-Verbose -Message "Invoke-NativeCommand: stream drain wait failed; output may be truncated." }

        $CapturedOutput = $StandardOutputTask.GetAwaiter().GetResult()
        $CapturedError = $StandardErrorTask.GetAwaiter().GetResult()

        if ($Process.ExitCode -ne 0 -and -not $IgnoreExitCode) {
            Write-Verbose -Message ("Invoke-NativeCommand: '{0}' exited {1}: {2}" -f `
                    $FilePath, $Process.ExitCode, "$CapturedError".Trim())
            return $DefaultValue
        }

        if ([string]::IsNullOrWhiteSpace($CapturedOutput)) { return $DefaultValue }

        if ($AsLines) {
            return @($CapturedOutput -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
        return $CapturedOutput.Trim()
    }
    catch {
        Write-Verbose -Message "Invoke-NativeCommand: '$FilePath' raised $($_.Exception.Message)"
        return $DefaultValue
    }
    finally {
        if ($Process) { try { $Process.Dispose() } catch { Write-Verbose -Message "Invoke-NativeCommand: process dispose failed." } }
    }
}

