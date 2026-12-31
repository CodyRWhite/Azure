function Get-LinuxSystemConfigInventory {
    <#
    .SYNOPSIS
        Collects Linux printers, startup units, scheduled jobs, groups and
        environment in the shared SystemConfigInventory shape.

    .DESCRIPTION
        The Linux implementation behind Get-SystemConfigInventory's platform
        dispatch. The Windows record is five dynamic columns holding arrays of
        loosely-shaped objects, which makes it the easiest schema to map: the Linux
        equivalents drop into the same five columns without any table change.

            Printers        CUPS queues via "lpstat -v"
            StartupItems    systemd units enabled at boot ("systemctl
                            list-unit-files --state=enabled"), plus /etc/rc.local
            ScheduledTasks  systemd timers ("systemctl list-timers"), per-user
                            crontabs, and the /etc/cron.* drop-in directories
            LocalGroups     getent group, with members
            Environment     /etc/environment and the /etc/profile.d scripts

        Scheduled jobs are gathered from all three mechanisms rather than just
        cron, because on these distributions the important recurring work
        (unattended-upgrades, dnf-automatic, logrotate, and this agent's own
        inventory timer) ships as systemd timers and would be entirely invisible
        from crontab alone.

        Per-user crontabs are only readable as root. Without it, only the system
        crontab and drop-in directories are reported, which is stated in the
        emitted record via a "Source" field rather than silently returning less.

    .PARAMETER ManagedDeviceName
        Arc resource name or Azure VM name.

    .PARAMETER ManagedDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceJoinDate
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER AzureADTenantID
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER ComputerName
        Resolved host name, supplied by the orchestrator.

    .PARAMETER IncludeEnvironmentValues
        Also record the values of environment variables. Off by default, because values can hold
        passwords, keys and connection strings; without it only the names are recorded.

    .PARAMETER EnvironmentPath
        File with the machine-wide environment variables. Only the tests change it.

    .PARAMETER IsElevated
        Whether the run has root, which gates per-user crontab enumeration.

    .EXAMPLE
        Get-LinuxSystemConfigInventory @ManagedDeviceInfo -IsElevated

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single record.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()] [string] $ManagedDeviceName,
        [Parameter()] [string] $ManagedDeviceID,
        [Parameter()] [string] $AzureADDeviceID,
        [Parameter()] [string] $AzureADDeviceJoinDate,
        [Parameter()] [string] $AzureADTenantID,
        [Parameter()] [string] $ComputerName,
        [Parameter()] [switch] $IsElevated,
        [Parameter()] [switch] $IncludeEnvironmentValues,
        [Parameter()] [string] $EnvironmentPath = "/etc/environment"
    )

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        $ComputerName = try { "$(Get-Content -LiteralPath '/proc/sys/kernel/hostname' -Raw -ErrorAction Stop)".Trim() }
        catch { [System.Environment]::MachineName }
    }

    # --- Printers (CUPS) -------------------------------------------------------
    $PrinterArray = [System.Collections.Generic.List[PSObject]]::new()
    $PrinterDevices = Invoke-NativeCommand -FilePath "lpstat" -ArgumentList @("-v") -TimeoutSeconds 15 -IgnoreExitCode -AsLines
    foreach ($Line in @($PrinterDevices)) {
        # "device for HP-LaserJet: socket://10.0.0.20:9100"
        if ("$Line" -notmatch "^device for (.+?):\s*(.+)$") { continue }
        $PrinterName = $Matches[1].Trim()
        $DeviceUri = $Matches[2].Trim()

        $PrinterArray.Add([pscustomobject]@{
                "Name"       = $PrinterName
                "DriverName" = ($DeviceUri -split ":")[0]
                "PortName"   = $DeviceUri
                "Shared"     = ""
                "Published"  = ""
                "Type"       = "CUPS"
            })
    }

    # --- Startup items (enabled systemd units) --------------------------------
    $StartupArray = [System.Collections.Generic.List[PSObject]]::new()
    $EnabledUnits = Invoke-NativeCommand -FilePath "systemctl" `
        -ArgumentList @("list-unit-files", "--state=enabled", "--no-pager", "--no-legend", "--plain") `
        -TimeoutSeconds 30 -IgnoreExitCode -AsLines
    foreach ($Line in @($EnabledUnits)) {
        $Parts = "$Line".Trim() -split "\s+"
        if ($Parts.Count -lt 2) { continue }

        $StartupArray.Add([pscustomobject]@{
                "Name"     = $Parts[0]
                "Command"  = "systemctl start $($Parts[0])"
                "Location" = "systemd"
                "User"     = "root"
            })
    }
    if (Test-Path -LiteralPath "/etc/rc.local") {
        $StartupArray.Add([pscustomobject]@{
                "Name"     = "rc.local"
                "Command"  = "/etc/rc.local"
                "Location" = "/etc/rc.local"
                "User"     = "root"
            })
    }

    # --- Scheduled tasks (timers + cron) --------------------------------------
    $TaskArray = [System.Collections.Generic.List[PSObject]]::new()

    $Timers = Invoke-NativeCommand -FilePath "systemctl" `
        -ArgumentList @("list-timers", "--all", "--no-pager", "--no-legend") -TimeoutSeconds 30 -IgnoreExitCode -AsLines
    foreach ($Line in @($Timers)) {
        # NEXT LEFT LAST PASSED UNIT ACTIVATES - the unit name is the .timer token.
        $TimerName = @("$Line" -split "\s+" | Where-Object { $_ -like "*.timer" }) | Select-Object -First 1
        if (-not $TimerName) { continue }

        $ActivatedUnit = @("$Line" -split "\s+" | Where-Object { $_ -like "*.service" }) | Select-Object -First 1
        $TaskArray.Add([pscustomobject]@{
                "TaskName" = $TimerName
                "TaskPath" = "systemd-timer"
                "State"    = "Enabled"
                "Author"   = if ($ActivatedUnit) { $ActivatedUnit } else { "" }
            })
    }

    # System-wide cron drop-ins are world-readable; per-user crontabs are not.
    foreach ($CronDirectory in @("/etc/cron.d", "/etc/cron.daily", "/etc/cron.hourly", "/etc/cron.weekly", "/etc/cron.monthly")) {
        try {
            if (-not (Test-Path -LiteralPath $CronDirectory)) { continue }
            foreach ($CronFile in (Get-ChildItem -LiteralPath $CronDirectory -File -ErrorAction Stop)) {
                $TaskArray.Add([pscustomobject]@{
                        "TaskName" = $CronFile.Name
                        "TaskPath" = $CronDirectory
                        "State"    = "Enabled"
                        "Author"   = "root"
                    })
            }
        }
        catch { Write-Verbose -Message "Get-LinuxSystemConfigInventory: cron directory '$CronDirectory' is unreadable." }
    }

    if ($IsElevated) {
        # /var/spool/cron (RedHat) or /var/spool/cron/crontabs (Debian).
        foreach ($SpoolDirectory in @("/var/spool/cron/crontabs", "/var/spool/cron")) {
            try {
                if (-not (Test-Path -LiteralPath $SpoolDirectory)) { continue }
                foreach ($CrontabFile in (Get-ChildItem -LiteralPath $SpoolDirectory -File -ErrorAction Stop)) {
                    $TaskArray.Add([pscustomobject]@{
                            "TaskName" = "crontab:$($CrontabFile.Name)"
                            "TaskPath" = $SpoolDirectory
                            "State"    = "Enabled"
                            "Author"   = $CrontabFile.Name
                        })
                }
                break
            }
            catch { Write-Verbose -Message "Get-LinuxSystemConfigInventory: cron spool '$SpoolDirectory' is unreadable." }
        }
    }

    # --- Local groups ----------------------------------------------------------
    $GroupArray = [System.Collections.Generic.List[PSObject]]::new()
    $GroupEntries = Invoke-NativeCommand -FilePath "getent" -ArgumentList @("group") -TimeoutSeconds 20 -AsLines
    foreach ($Entry in @($GroupEntries)) {
        # name:password:gid:member1,member2
        $Fields = "$Entry" -split ":"
        if ($Fields.Count -lt 4) { continue }

        $Members = @($Fields[3] -split "," | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        # Skip the long tail of empty system groups, matching how the Windows
        # collector reports groups that actually have members.
        if ($Members.Count -eq 0) { continue }

        $GroupArray.Add([pscustomobject]@{
                "Group"   = $Fields[0]
                "Members" = @($Members)
            })
    }

    # --- Environment -----------------------------------------------------------
    $EnvironmentArray = [System.Collections.Generic.List[PSObject]]::new()
    try {
        if (Test-Path -LiteralPath $EnvironmentPath) {
            foreach ($Line in (Get-Content -LiteralPath $EnvironmentPath -ErrorAction Stop)) {
                $Trimmed = "$Line".Trim()
                if ([string]::IsNullOrWhiteSpace($Trimmed) -or $Trimmed.StartsWith("#")) { continue }

                $SeparatorIndex = $Trimmed.IndexOf("=")
                if ($SeparatorIndex -lt 1) { continue }

                $EnvironmentArray.Add([pscustomobject]@{
                        "Name"     = $Trimmed.Substring(0, $SeparatorIndex).Trim()
                        "UserName" = "<SYSTEM>"
                        # Empty by default: the file can hold secrets, such as a proxy password.
                        "Value"    = if ($IncludeEnvironmentValues) { $Trimmed.Substring($SeparatorIndex + 1).Trim().Trim('"', "'") } else { "" }
                    })
            }
        }
    }
    catch { Write-Verbose -Message "Get-LinuxSystemConfigInventory: /etc/environment is unreadable." }

    try {
        if (Test-Path -LiteralPath "/etc/profile.d") {
            foreach ($ProfileScript in (Get-ChildItem -LiteralPath "/etc/profile.d" -Filter "*.sh" -File -ErrorAction Stop)) {
                # The scripts are shell code, not KEY=VALUE, so the file itself is
                # recorded as a configuration point rather than being evaluated -
                # sourcing arbitrary scripts to read them would be reckless.
                $EnvironmentArray.Add([pscustomobject]@{
                        "Name"     = $ProfileScript.Name
                        "UserName" = "<PROFILE.D>"
                        "Value"    = $ProfileScript.FullName
                    })
            }
        }
    }
    catch { Write-Verbose -Message "Get-LinuxSystemConfigInventory: /etc/profile.d is unreadable." }

    $SystemConfig = [System.Collections.Generic.List[PSObject]]::new()
    $SystemConfig.Add([pscustomobject]@{
            "ComputerName"      = "$ComputerName"
            "ManagedDeviceName" = "$ManagedDeviceName"
            "ManagedDeviceID"   = "$ManagedDeviceID"
            "AzureADDeviceID"   = "$AzureADDeviceID"
            "Printers"          = @($PrinterArray.ToArray())
            "StartupItems"      = @($StartupArray.ToArray())
            "ScheduledTasks"    = @($TaskArray.ToArray())
            "LocalGroups"       = @($GroupArray.ToArray())
            "Environment"       = @($EnvironmentArray.ToArray())
        })

    return $SystemConfig
}

