function Get-LinuxDeviceInventory {
    <#
    .SYNOPSIS
        Collects core hardware, OS, patch and network inventory for a Linux host,
        emitting the same record shape as the Windows Get-DeviceInventory.

    .DESCRIPTION
        The Linux implementation behind Get-DeviceInventory's platform dispatch.
        Every property name and its position match the Windows record, because both
        feed the SAME Log Analytics stream (Custom-Servers_DeviceInventory) and
        therefore the same table columns. Fields with no Linux analogue are emitted
        as empty strings rather than omitted - a missing property and an empty one
        are indistinguishable once ingested, but emitting them keeps the payload
        self-documenting and the column order stable.

        Sources:
            identity / DMI    /sys/class/dmi/id/*
            OS                /etc/os-release, /proc/sys/kernel/osrelease
            uptime            /proc/uptime
            CPU               lscpu -J, falling back to /proc/cpuinfo
            memory            /proc/meminfo MemTotal
            install date      filesystem birth time of /, then the root filesystem
                              creation time from tune2fs/xfs_info as a fallback
            patch state       apt/dnf history, /var/run/reboot-required,
                              needs-restarting -r
            network/storage   Get-LinuxNetworkAdapter / Get-LinuxStorage
            accounts          getent passwd (UID >= 1000) + lastlog

        Windows-only fields deliberately left empty: PCSystemType, PCSystemTypeEx,
        DefaultAUService, AUMetered, SystemSkuNumber, SystemSKU, Win11Ready,
        Win11ReadyReasons, OSLicenseChannel, OSActivationStatus, Monitors.

        OSSupportStatus is populated from the distribution's own SUPPORT_END field
        in /etc/os-release where it exists (Ubuntu 22.04+ and others publish it),
        which is the Linux counterpart of the Windows OS lifecycle lookup. No
        hard-coded EOL table is embedded here: it would silently rot, and a wrong
        support date in a report is worse than an honest "Unknown".

    .PARAMETER ManagedDeviceName
        Arc resource name or Azure VM name.

    .PARAMETER ManagedDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceID
        Arc/IMDS vmId, carried for schema parity with the Windows record.

    .PARAMETER AzureADDeviceJoinDate
        Synthetic join date supplied by the orchestrator. Unused here; accepted so
        the collector can be splatted with the same ManagedDeviceInfo hashtable.

    .PARAMETER AzureADTenantID
        Entra tenant id. Unused here; accepted for splatting parity.

    .PARAMETER DeviceContext
        The Get-DeviceContext result, passed in to avoid re-probing DMI and
        systemd-detect-virt that the orchestrator has already run.

    .EXAMPLE
        Get-LinuxDeviceInventory @ManagedDeviceInfo -DeviceContext $DeviceContext

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single inventory record.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]
        $ManagedDeviceName,

        [Parameter()]
        [string]
        $ManagedDeviceID,

        [Parameter()]
        [string]
        $AzureADDeviceID,

        [Parameter()]
        [string]
        $AzureADDeviceJoinDate,

        [Parameter()]
        [string]
        $AzureADTenantID,

        [Parameter()]
        [psobject]
        $DeviceContext,

        [Parameter()]
        [string]
        $ComputerName
    )

    if ($null -eq $DeviceContext) { $DeviceContext = Get-DeviceContext }
    $OsRelease = Get-LinuxOsRelease

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        # HOSTNAME is not exported into the environment on Linux; the kernel's own
        # value is authoritative and does not depend on a login shell.
        $ComputerName = try { "$(Get-Content -LiteralPath '/proc/sys/kernel/hostname' -Raw -ErrorAction Stop)".Trim() } catch { "" }
        if ([string]::IsNullOrWhiteSpace($ComputerName)) { $ComputerName = [System.Environment]::MachineName }
    }

    # --- DMI -------------------------------------------------------------------
    $DmiRoot = "/sys/class/dmi/id"
    function Read-DmiValue {
        param ([string] $AttributeName)
        try {
            $AttributePath = Join-Path -Path $DmiRoot -ChildPath $AttributeName
            if (Test-Path -LiteralPath $AttributePath) {
                return "$(Get-Content -LiteralPath $AttributePath -Raw -ErrorAction Stop)".Trim()
            }
        }
        catch { Write-Verbose -Message "Get-LinuxDeviceInventory: DMI attribute '$AttributeName' is unreadable (0400 without root, or absent)." }
        return ""
    }

    $SerialNumber = Read-DmiValue -AttributeName "product_serial"
    $SystemUuid = Read-DmiValue -AttributeName "product_uuid"
    $AssetTag = Read-DmiValue -AttributeName "chassis_asset_tag"
    $BiosVersion = Read-DmiValue -AttributeName "bios_version"
    $BiosDateRaw = Read-DmiValue -AttributeName "bios_date"

    # DMI bios_date is MM/DD/YYYY; normalise so the DCR's todatetime() promotion works.
    $BiosDate = ""
    if (-not [string]::IsNullOrWhiteSpace($BiosDateRaw)) {
        try {
            $BiosDate = ([datetime]::ParseExact($BiosDateRaw, "MM/dd/yyyy", [cultureinfo]::InvariantCulture)).ToString("yyyy-MM-dd")
        }
        catch { $BiosDate = $BiosDateRaw }
    }

    $FirmwareType = if (Test-Path -LiteralPath "/sys/firmware/efi") { "UEFI" } else { "BIOS" }

    # --- Uptime / boot time ----------------------------------------------------
    $UptimeText = ""
    $LastBoot = ""
    try {
        $UptimeSeconds = [double](("$(Get-Content -LiteralPath '/proc/uptime' -Raw -ErrorAction Stop)".Trim() -split "\s+")[0])
        $UptimeSpan = [timespan]::FromSeconds($UptimeSeconds)
        $UptimeText = "$([int]$UptimeSpan.TotalDays)"
        $LastBoot = (Get-Date).AddSeconds(-$UptimeSeconds).ToString("yyyy-MM-dd HH:mm:ss")
    }
    catch { $UptimeText = ""; $LastBoot = "" }

    # --- CPU -------------------------------------------------------------------
    $CpuName = ""
    $CpuVendor = ""
    $CpuCores = 0
    $CpuLogical = 0
    $LscpuJson = Invoke-NativeCommand -FilePath "lscpu" -ArgumentList @("-J") -TimeoutSeconds 15
    if (-not [string]::IsNullOrWhiteSpace($LscpuJson)) {
        try {
            $LscpuFields = @{}
            foreach ($Entry in ($LscpuJson | ConvertFrom-Json -ErrorAction Stop).lscpu) {
                $LscpuFields["$($Entry.field)".TrimEnd(":")] = "$($Entry.data)"
            }
            $CpuName = "$($LscpuFields['Model name'])"
            $CpuVendor = "$($LscpuFields['Vendor ID'])"
            $CpuLogical = ("$($LscpuFields['CPU(s)'])" -as [int])
            $SocketCount = ("$($LscpuFields['Socket(s)'])" -as [int])
            $CoresPerSocket = ("$($LscpuFields['Core(s) per socket'])" -as [int])
            if ($SocketCount -and $CoresPerSocket) { $CpuCores = $SocketCount * $CoresPerSocket }
        }
        catch { Write-Verbose -Message "Get-LinuxDeviceInventory: could not parse lscpu JSON; falling back to /proc/cpuinfo." }
    }
    if ([string]::IsNullOrWhiteSpace($CpuName)) {
        # /proc/cpuinfo fallback for hosts without util-linux's lscpu.
        try {
            $CpuInfoLines = Get-Content -LiteralPath "/proc/cpuinfo" -ErrorAction Stop
            $ModelLine = @($CpuInfoLines | Where-Object { $_ -match "^model name\s*:" }) | Select-Object -First 1
            if ($ModelLine) { $CpuName = ($ModelLine -split ":", 2)[1].Trim() }
            $VendorLine = @($CpuInfoLines | Where-Object { $_ -match "^vendor_id\s*:" }) | Select-Object -First 1
            if ($VendorLine) { $CpuVendor = ($VendorLine -split ":", 2)[1].Trim() }
            $CpuLogical = @($CpuInfoLines | Where-Object { $_ -match "^processor\s*:" }).Count
            $CoreIdLine = @($CpuInfoLines | Where-Object { $_ -match "^cpu cores\s*:" }) | Select-Object -First 1
            if ($CoreIdLine) { $CpuCores = ($CoreIdLine -split ":", 2)[1].Trim() -as [int] }
        }
        catch { Write-Verbose -Message "Get-LinuxDeviceInventory: /proc/cpuinfo is unreadable." }
    }
    if (-not $CpuCores) { $CpuCores = $CpuLogical }

    # --- Memory ----------------------------------------------------------------
    # MemTotal is in kB. The record holds whole GB, rounded as Get-DeviceInventory does on Windows.
    $PhysicalMemory = 0
    try {
        $MemTotalLine = @(Get-Content -LiteralPath "/proc/meminfo" -ErrorAction Stop |
                Where-Object { $_ -match "^MemTotal:" }) | Select-Object -First 1
        if ($MemTotalLine -match "(\d+)") { $PhysicalMemory = [Math]::Round(([long]$Matches[1] * 1024 / 1GB)) }
    }
    catch { $PhysicalMemory = 0 }

    # --- OS install date -------------------------------------------------------
    # The root filesystem's creation time is the closest analogue to the Windows
    # OS install date. stat's %W (birth time) is 0 on filesystems that do not
    # record it, in which case tune2fs/xfs_info is consulted.
    $InstallDate = ""
    $RootBirthEpoch = Invoke-NativeCommand -FilePath "stat" -ArgumentList @("-c", "%W", "/") -TimeoutSeconds 10 -IgnoreExitCode
    if (($RootBirthEpoch -as [long]) -gt 0) {
        try {
            $InstallDate = [System.DateTimeOffset]::FromUnixTimeSeconds([long]$RootBirthEpoch).UtcDateTime.ToString("yyyy-MM-dd HH:mm:ss")
        }
        catch { $InstallDate = "" }
    }
    if ([string]::IsNullOrWhiteSpace($InstallDate)) {
        # ext2/3/4: "Filesystem created:  Tue Mar  4 09:12:33 2025"
        $RootDevice = Invoke-NativeCommand -FilePath "findmnt" -ArgumentList @("-n", "-o", "SOURCE", "/") -TimeoutSeconds 10
        if (-not [string]::IsNullOrWhiteSpace($RootDevice)) {
            $Tune2fsOutput = Invoke-NativeCommand -FilePath "tune2fs" -ArgumentList @("-l", $RootDevice.Trim()) -TimeoutSeconds 15 -IgnoreExitCode
            if ($Tune2fsOutput -match "Filesystem created:\s+(.+)") {
                try { $InstallDate = ([datetime]$Matches[1].Trim()).ToString("yyyy-MM-dd HH:mm:ss") } catch { $InstallDate = "" }
            }
        }
    }

    # --- Patch state -----------------------------------------------------------
    $PendingReboot = "False"
    if (Test-Path -LiteralPath "/var/run/reboot-required") {
        $PendingReboot = "True"
    }
    else {
        # needs-restarting -r exits 1 when a reboot IS required - the exit code is
        # the answer, so the output alone cannot be relied on.
        $NeedsRestarting = Invoke-NativeCommand -FilePath "needs-restarting" -ArgumentList @("-r") -TimeoutSeconds 30 -IgnoreExitCode
        if ($NeedsRestarting -match "Reboot is required") { $PendingReboot = "True" }
    }

    $LastUpdateInstall = ""
    $UpdatePackageCount = 0
    switch ($OsRelease.PackageFamily) {
        "Debian" {
            # /var/log/apt/history.log records "Start-Date: YYYY-MM-DD  HH:MM:SS".
            try {
                $AptHistoryPath = "/var/log/apt/history.log"
                if (Test-Path -LiteralPath $AptHistoryPath) {
                    $StartDates = @(Get-Content -LiteralPath $AptHistoryPath -ErrorAction Stop |
                            Where-Object { $_ -match "^Start-Date:\s*(.+)$" } |
                            ForEach-Object { $Matches[1].Trim() })
                    if ($StartDates.Count -gt 0) {
                        try { $LastUpdateInstall = ([datetime]$StartDates[-1]).ToString("yyyy-MM-dd HH:mm:ss") }
                        catch { $LastUpdateInstall = $StartDates[-1] }
                    }
                    $UpdatePackageCount = $StartDates.Count
                }
            }
            catch { Write-Verbose -Message "Get-LinuxDeviceInventory: could not parse an apt history Start-Date." }
        }
        "RedHat" {
            $DnfHistory = Invoke-NativeCommand -FilePath "dnf" -ArgumentList @("-q", "history", "list") -TimeoutSeconds 60 -IgnoreExitCode
            if (-not [string]::IsNullOrWhiteSpace($DnfHistory)) {
                $HistoryRows = @($DnfHistory -split "`r?`n" | Where-Object { $_ -match "^\s*\d+\s+\|" })
                $UpdatePackageCount = $HistoryRows.Count
                if ($HistoryRows.Count -gt 0) {
                    # id | command | date | action | altered
                    $Columns = $HistoryRows[0] -split "\|"
                    if ($Columns.Count -ge 3) {
                        try { $LastUpdateInstall = ([datetime]$Columns[2].Trim()).ToString("yyyy-MM-dd HH:mm:ss") }
                        catch { $LastUpdateInstall = $Columns[2].Trim() }
                    }
                }
            }
        }
    }

    # --- OS support status -----------------------------------------------------
    $OsSupportStatus = "Unknown"
    if (-not [string]::IsNullOrWhiteSpace($OsRelease.SupportEndDate)) {
        try {
            $SupportEnd = [datetime]::ParseExact($OsRelease.SupportEndDate, "yyyy-MM-dd", [cultureinfo]::InvariantCulture)
            $OsSupportStatus = if ($SupportEnd -lt (Get-Date)) { "OutOfSupport" }
            elseif ($SupportEnd -lt (Get-Date).AddDays(180)) { "SupportEndingSoon" }
            else { "InSupport" }
        }
        catch { $OsSupportStatus = "Unknown" }
    }

    # --- Hardware age ----------------------------------------------------------
    # Derived from the BIOS release date, matching how the Windows record does it.
    $HardwareAgeYears = ""
    if (-not [string]::IsNullOrWhiteSpace($BiosDate)) {
        try {
            $HardwareAgeYears = [math]::Round(((Get-Date) - [datetime]$BiosDate).TotalDays / 365.25, 1)
        }
        catch { $HardwareAgeYears = "" }
    }

    # --- Network / storage -----------------------------------------------------
    # @() is mandatory here, not defensive. PowerShell unrolls a single-element
    # array when a function returns it, so a host with exactly one NIC would
    # assign a bare PSCustomObject and serialise NetworkAdapters as a JSON
    # object rather than an array - which silently breaks mv-expand in every
    # report query against that column.
    $NetworkArray = @(Get-LinuxNetworkAdapter)
    $Storage = Get-LinuxStorage -IsVirtual:([bool]$DeviceContext.IsVirtual)

    # --- Local accounts --------------------------------------------------------
    # UID >= 1000 excludes system accounts; nobody (65534) is excluded explicitly.
    $UserProfileArray = [System.Collections.Generic.List[PSObject]]::new()
    $LastLogonName = ""
    try {
        $PasswdEntries = Invoke-NativeCommand -FilePath "getent" -ArgumentList @("passwd") -TimeoutSeconds 20 -AsLines

        # lastlog gives the most recent login per account in one call.
        $LastLogByUser = @{}
        $LastLogOutput = Invoke-NativeCommand -FilePath "lastlog" -TimeoutSeconds 20 -IgnoreExitCode -AsLines
        foreach ($Line in @($LastLogOutput)) {
            $Parts = $Line -split "\s+", 2
            if ($Parts.Count -lt 2 -or $Parts[0] -eq "Username") { continue }
            if ($Parts[1] -match "\*\*Never logged in\*\*") { continue }
            $LastLogByUser[$Parts[0]] = $Parts[1].Trim()
        }

        $MostRecentLogon = [datetime]::MinValue
        foreach ($Entry in @($PasswdEntries)) {
            # name:password:uid:gid:gecos:home:shell
            $Fields = $Entry -split ":"
            if ($Fields.Count -lt 7) { continue }

            $UserId = $Fields[2] -as [int]
            if ($null -eq $UserId -or $UserId -lt 1000 -or $UserId -eq 65534) { continue }

            $AccountName = $Fields[0]
            $LastUseText = if ($LastLogByUser.ContainsKey($AccountName)) { $LastLogByUser[$AccountName] } else { "" }

            $NormalisedLastUse = ""
            if (-not [string]::IsNullOrWhiteSpace($LastUseText)) {
                # lastlog columns are Username / Port / From / Latest, and Port and
                # From are BLANK for an account that has only ever logged in at the
                # console - so the row is either
                #   "Mon Jan 15 08:30:28 -0500 2024"                  (no source)
                # or
                #   "pts/0  192.0.2.5  Fri Mar 15 14:02:11 -0500 2024"  (with source)
                # Anchoring on the trailing timestamp handles both; stripping a fixed
                # number of leading tokens does not, and silently ate the month in the
                # first form. The numeric offset ("-0500") also needs a colon inserted
                # before .NET will accept it.
                if ($LastUseText -match "(?<mon>\w{3})\s+(?<day>\d{1,2})\s+(?<time>\d{2}:\d{2}:\d{2})\s+(?<offset>[-+]\d{4})\s+(?<year>\d{4})\s*$") {
                    try {
                        $Normalised = "{0} {1} {2} {3} {4}" -f $Matches.mon, $Matches.day, $Matches.year, $Matches.time, $Matches.offset.Insert(3, ":")
                        $Parsed = [datetimeoffset]::Parse($Normalised, [cultureinfo]::InvariantCulture).LocalDateTime
                        $NormalisedLastUse = $Parsed.ToString("yyyy-MM-dd HH:mm")
                        if ($Parsed -gt $MostRecentLogon) {
                            $MostRecentLogon = $Parsed
                            $LastLogonName = $AccountName
                        }
                    }
                    catch { $NormalisedLastUse = $LastUseText }
                }
                else { $NormalisedLastUse = $LastUseText }
            }

            $UserProfileArray.Add([pscustomobject]@{
                    "Account"     = $AccountName
                    "SID"         = "uid:$UserId"
                    "LastUseTime" = $NormalisedLastUse
                    "Loaded"      = if ($Fields[6] -match "nologin|false") { "False" } else { "True" }
                })
        }
    }
    catch {
        Write-Verbose -Message "Get-LinuxDeviceInventory: account enumeration failed: $($_.Exception.Message)"
    }

    # --- Compose the record ----------------------------------------------------
    # Property order mirrors the Windows record exactly; both feed one DCR stream.
    $Inventory = [System.Collections.Generic.List[PSObject]]::new()
    $Inventory.Add([pscustomobject]@{
            "ComputerName"              = "$ComputerName"
            "ManagedDeviceName"         = "$ManagedDeviceName"
            "ManagedDeviceID"           = "$ManagedDeviceID"
            "AzureADDeviceID"           = "$AzureADDeviceID"
            "LastLogonName"             = "$LastLogonName"
            "Model"                     = "$($DeviceContext.Model)"
            "Manufacturer"              = "$($DeviceContext.Manufacturer)"
            "PCSystemType"              = ""
            "PCSystemTypeEx"            = ""
            "ComputerUpTime"            = "$UptimeText"
            "LastBoot"                  = "$LastBoot"
            "InstallDate"               = "$InstallDate"
            "WindowsVersion"            = ""
            "DefaultAUService"          = ""
            "AUMetered"                 = ""
            "SystemSkuNumber"           = ""
            "SerialNumber"              = "$SerialNumber"
            "SMBIOSUUID"                = "$SystemUuid"
            "BiosVersion"               = "$BiosVersion"
            "BiosDate"                  = "$BiosDate"
            "SystemSKU"                 = ""
            "FirmwareType"              = "$FirmwareType"
            "Memory"                    = "$PhysicalMemory"
            "OSBuild"                   = ""
            "OSRevision"                = ""
            "OSName"                    = "$($OsRelease.PrettyName)"
            "CPUManufacturer"           = "$CpuVendor"
            "CPUName"                   = "$CpuName"
            "CPUCores"                  = "$CpuCores"
            "CPULogical"                = "$CpuLogical"
            "DomainWorkgroup"           = "$(if ($DeviceContext.IsDomainJoined) { 'Domain' } else { 'Standalone' })"
            "SystemDrive"               = "/"
            "SystemArchitecture"        = "$(Invoke-NativeCommand -FilePath 'uname' -ArgumentList @('-m') -TimeoutSeconds 5)"
            "AssetTag"                  = "$AssetTag"
            "HardwareAgeYears"          = "$HardwareAgeYears"
            "PrimaryUser"               = ""
            "PendingReboot"             = "$PendingReboot"
            "LastUpdateInstall"         = "$LastUpdateInstall"
            "HotfixCount"               = "$UpdatePackageCount"
            "Win11Ready"                = ""
            "Win11ReadyReasons"         = ""
            "OSSupportStatus"           = "$OsSupportStatus"
            "OSLicenseChannel"          = ""
            "OSActivationStatus"        = ""
            "NetworkAdapters"           = @($NetworkArray)
            "DiskHealth"                = @($Storage.Disks)
            "Volumes"                   = @($Storage.Volumes)
            "Monitors"                  = @()
            "UserProfiles"              = @($UserProfileArray.ToArray())
            # --- Linux-only additions (new columns on the shared table) ---------
            "Platform"                  = "Linux"
            "KernelVersion"             = "$($DeviceContext.KernelVersion)"
            "DistroFamily"              = "$($OsRelease.PackageFamily)"
            "DistroId"                  = "$($OsRelease.Id)"
            "DistroVersionId"           = "$($OsRelease.VersionId)"
        })

    return $Inventory
}

