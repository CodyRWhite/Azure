function Get-LogFilePath {
    <#
    .SYNOPSIS
        Builds the log file path for one inventory run.

    .DESCRIPTION
        Returns a new path each time it is called: one log file per run, named
        enhancedinventory_<yyyyMMdd_HHmmss>_<pid>.log. Nothing is created on disk.

            Windows : %APPDATA%\YourCompany\EnhancedInventory
                      (SYSTEM: C:\Windows\System32\config\systemprofile\AppData\Roaming\...)
            Linux   : /var/log/yourcompany/enhancedinventory (root)
                      $HOME/.local/state/yourcompany/enhancedinventory (otherwise)

    .PARAMETER ApplicationData
        Windows only: the roaming application data folder. Defaults to the folder that
        Windows reports for the running account.

    .PARAMETER ApplicationDataFallback
        Windows only: used when -ApplicationData is empty. Defaults to $env:APPDATA.

    .OUTPUTS
        System.String, or $null when no folder can be resolved. File logging is then
        off and collection continues.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()]
        [AllowEmptyString()]
        [string]
        $ApplicationData = [System.Environment]::GetFolderPath("ApplicationData"),

        [Parameter()]
        [AllowEmptyString()]
        [string]
        $ApplicationDataFallback = $env:APPDATA
    )

    $LogDirectory = if ($script:EnhancedInventoryIsWindows) {
        $Root = if (-not [string]::IsNullOrWhiteSpace($ApplicationData)) { $ApplicationData } else { $ApplicationDataFallback }
        if ([string]::IsNullOrWhiteSpace($Root)) { return $null }
        [System.IO.Path]::Combine($Root, "YourCompany", "EnhancedInventory")
    }
    elseif ([string]::IsNullOrWhiteSpace($env:HOME) -or [System.Environment]::UserName -eq "root") {
        "/var/log/yourcompany/enhancedinventory"
    }
    else {
        [System.IO.Path]::Combine($env:HOME, ".local/state/yourcompany/enhancedinventory")
    }

    $FileName = "enhancedinventory_{0}_{1}.log" -f (Get-Date).ToString("yyyyMMdd_HHmmss", [cultureinfo]::InvariantCulture), $PID
    return [System.IO.Path]::Combine($LogDirectory, $FileName)
}

function Remove-ExpiredLog {
    <#
    .SYNOPSIS
        Deletes old run logs, keeping the newest files within a count and an age limit.

    .DESCRIPTION
        Only files named enhancedinventory_*.log in the given folder are considered.
        A file that is locked or cannot be deleted is skipped. Never throws.

    .PARAMETER Directory
        The log folder. Empty or missing folders are ignored.

    .PARAMETER MaxFiles
        Number of newest files to keep. Default 30.

    .PARAMETER MaxAgeDays
        Files last written longer ago than this are deleted. Default 30.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowEmptyString()]
        [string]
        $Directory,

        [Parameter()]
        [int]
        $MaxFiles = 30,

        [Parameter()]
        [int]
        $MaxAgeDays = 30
    )

    try {
        if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory)) { return }

        # -like repeats the check because a Windows "*.log" filter can also match
        # longer extensions through 8.3 short names.
        $LogFiles = @(Get-ChildItem -LiteralPath $Directory -Filter "enhancedinventory_*.log" -File -ErrorAction Stop |
                Where-Object { $_.Name -like "enhancedinventory_*.log" } |
                Sort-Object -Property LastWriteTimeUtc -Descending)
        $Oldest = [datetime]::UtcNow.AddDays(-$MaxAgeDays)

        for ($Index = 0; $Index -lt $LogFiles.Count; $Index++) {
            if ($Index -lt $MaxFiles -and $LogFiles[$Index].LastWriteTimeUtc -ge $Oldest) { continue }
            try { Remove-Item -LiteralPath $LogFiles[$Index].FullName -Force -Confirm:$false -ErrorAction Stop }
            catch { Write-Verbose -Message "Remove-ExpiredLog: skipped '$($LogFiles[$Index].Name)': $($_.Exception.Message)" }
        }
    }
    catch { Write-Verbose -Message "Remove-ExpiredLog: '$Directory' could not be pruned: $($_.Exception.Message)" }
}

function Write-Log {
    <#
    .SYNOPSIS
        Writes a CMTrace-formatted log entry for the Enhanced Inventory module.

    .DESCRIPTION
        Appends a single, structured log line to the module log file using the
        Configuration Manager Trace Log (CMTrace) schema, so the resulting file
        can be opened and colour-coded in CMTrace.exe / OneTrace / Support Center.

        The function also echoes the message to the appropriate PowerShell stream
        (Verbose / Warning / Error) so output remains visible when the module is
        run interactively or captured by Intune Proactive Remediation / Azure Arc
        run-command transcripts.

        Behaviour notes:
          * The log directory and file are created on demand. A new file starts with a
            header: product and version, user, machine, OS, PID, PowerShell version
            and log path.
          * There is one file per run. Old files are pruned on module import (see
            Remove-ExpiredLog); there is no size-based rollover.
          * The file is UTF-8 without a BOM, and line breaks in a message are written
            as " | ", so every entry stays on one line.
          * Writes are wrapped so logging failures NEVER terminate inventory
            collection - telemetry must not take down the agent.

        The default log file is set by Get-LogFilePath. When no folder can be resolved
        the message still goes to the PowerShell streams, but no file is written.

    .PARAMETER Message
        The text to record.

    .PARAMETER Severity
        Info (default), Warning, or Error. Mapped to the CMTrace numeric type
        (1 = Informational, 2 = Warning, 3 = Error) which drives row colouring.

    .PARAMETER Component
        The logical component/source emitting the entry (shown in the CMTrace
        "Component" column). Defaults to the calling function name when available,
        otherwise "EnhancedInventory".

    .PARAMETER LogFile
        Full path to the target log file. Defaults to the module-scoped
        $script:EnhancedInventoryLogFile, set on module import and again at the start of
        each Start-EnhancedInventory run.

    .EXAMPLE
        Write-Log -Message "Starting device inventory" -Component "Start-EnhancedInventory"

    .EXAMPLE
        Write-Log -Message "WMI query failed: $($_.Exception.Message)" -Severity Error

    .NOTES
        Author : Enhanced Inventory contributors
        Format : Microsoft CMTrace log schema.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSAvoidOverwritingBuiltInCmdlets", "", Justification = "Intentional logger name; renaming would break existing callers")]
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string]
        $Message,

        [Parameter(Position = 1)]
        [ValidateSet("Info", "Warning", "Error")]
        [string]
        $Severity = "Info",

        [Parameter(Position = 2)]
        [string]
        $Component,

        [Parameter()]
        [string]
        $LogFile
    )

    # ----- Resolve the target log file -------------------------------------
    if ([string]::IsNullOrWhiteSpace($LogFile)) { $LogFile = $script:EnhancedInventoryLogFile }

    # ----- Resolve the component (default to caller) -----------------------
    if ([string]::IsNullOrWhiteSpace($Component)) {
        $Component = if ($MyInvocation.PSCommandPath) {
            (Get-PSCallStack)[1].Command
        }
        else {
            "EnhancedInventory"
        }
        if ([string]::IsNullOrWhiteSpace($Component)) { $Component = "EnhancedInventory" }
    }

    # ----- Mirror to native PowerShell streams -----------------------------
    switch ($Severity) {
        "Warning" { Write-Warning -Message $Message }
        "Error" { Write-Error -Message $Message -ErrorAction Continue }
        default { Write-Verbose -Message $Message }
    }

    # No resolvable log folder: the streams above still carry the message.
    if ([string]::IsNullOrWhiteSpace($LogFile)) { return }

    # Logging must never break collection - swallow any IO error.
    try {
        # ----- Ensure the directory exists ---------------------------------
        $LogDir = Split-Path -Path $LogFile -Parent
        if ($LogDir -and -not (Test-Path -LiteralPath $LogDir)) {
            New-Item -Path $LogDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }

        # ----- Build the CMTrace record ------------------------------------
        $type = switch ($Severity) {
            "Info" { 1 }
            "Warning" { 2 }
            "Error" { 3 }
            default { 1 }
        }

        $now = Get-Date
        # CMTrace expects time as HH:mm:ss.fff and a UTC offset in minutes.
        $utcOffsetMinutes = [System.TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes
        $offsetSign = if ($utcOffsetMinutes -ge 0) { "+" } else { "-" }
        $timeStamp = "{0}{1}{2}" -f ($now.ToString("HH:mm:ss.fff")), $offsetSign, [math]::Abs($utcOffsetMinutes)
        $dateStamp = $now.ToString("MM-dd-yyyy")

        # The CMTrace context column is the running account; $env:USERNAME is a
        # Windows-only variable and is null under pwsh on Linux.
        $LogContextUser = if ($env:USERNAME) { $env:USERNAME } else { [System.Environment]::UserName }

        # A new file starts with the run header.
        $entries = [System.Collections.ArrayList]::new()
        if (-not (Test-Path -LiteralPath $LogFile)) {
            $headerUser = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$LogContextUser" } else { $LogContextUser }
            [void]$entries.Add(@(1, "Enhanced Inventory $script:EnhancedInventoryModuleVersion"))
            [void]$entries.Add(@(1, "User: $headerUser; Machine: $([System.Environment]::MachineName); OS: $([System.Environment]::OSVersion.VersionString)"))
            [void]$entries.Add(@(1, "PID: $PID; PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)); Log: $LogFile"))
        }
        # One entry per line: line breaks inside a message become " | ".
        [void]$entries.Add(@($type, ($Message.TrimEnd("`r", "`n") -replace "\r\n|\r|\n", " | ")))

        # Single-quoted template REQUIRED: it contains literal double quotes.
        $logText = foreach ($entry in $entries) {
            '<![LOG[{0}]LOG]!><time="{1}" date="{2}" component="{3}" context="{4}" type="{5}" thread="{6}" file="">' -f `
                $entry[1], $timeStamp, $dateStamp, $Component, $LogContextUser, $entry[0], $PID
        }

        # .NET instead of Add-Content: Windows PowerShell 5.1 would write a BOM.
        [System.IO.File]::AppendAllText($LogFile, (($logText -join [System.Environment]::NewLine) + [System.Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    }
    catch {
        Write-Verbose -Message "Write-Log failed to write to '$LogFile': $($_.Exception.Message)"
    }
}

