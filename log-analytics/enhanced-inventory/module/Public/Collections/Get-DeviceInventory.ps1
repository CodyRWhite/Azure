function Get-DeviceInventory {
    <#
    .SYNOPSIS
        Collects core hardware, OS, security and network inventory for the local device.

    .DESCRIPTION
        Produces a single inventory record covering identity, manufacturer/model,
        asset tag, BIOS/firmware, CPU/memory, Windows Update/patch posture, Windows 11
        readiness, OS lifecycle/licensing, network adapters, physical disk health,
        logical volumes (free space), attached monitors and user profiles.

        To avoid duplicating data, security posture (full TPM detail, ALL BitLocker
        volumes, Defender, Secure Boot, etc.) lives in Get-PlatformSecurityInventory, and
        local groups / environment variables live in Get-SystemConfigInventory. This
        record keeps only a minimal TPM 2.0 presence signal used for Win11 readiness.

        The collector is designed to run unchanged across laptops, desktops,
        Azure Arc / on-prem servers and virtual machines. Every CIM/WMI probe is
        individually guarded so that providers which are absent on a given device
        (for example storage reliability counters on a SAN-backed VM, or the
        MS_SystemInformation WMI class on a generic VM) degrade to a null/empty
        field instead of aborting the whole run.

        The output property names and order are part of the published Log Analytics
        schema (Data Collection Rule). Do not rename or reorder them without also
        updating the DCR.

    .PARAMETER ManagedDeviceName
        Intune managed device name (or Arc resource name on servers).

    .PARAMETER ManagedDeviceID
        Intune managed device id (or Arc vmId on servers).

    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id, or Arc vmId.

    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601). Used by the orchestrator's provisioning guard.

    .PARAMETER AzureADTenantID
        Entra tenant id.

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single inventory record.

    .NOTES
        Author   : Enhanced Inventory contributors
        Based on : MSEndpointMgr "Enhanced Inventory" device collector
                   https://msendpointmgr.com/2022/01/17/securing-intune-enhanced-inventory-with-azure-function/
    #>
    [CmdletBinding(DefaultParameterSetName = "Endpoint")]
    param (
        [Parameter(ParameterSetName = "Endpoint", Position = 0)]
        [string]
        $ManagedDeviceName,

        [Parameter(ParameterSetName = "Endpoint", Position = 1)]
        [string]
        $ManagedDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 2)]
        [string]
        $AzureADDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 3)]
        [string]
        $AzureADDeviceJoinDate,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 4)]
        [string]
        $AzureADTenantID
    )

    # --- Platform dispatch -----------------------------------------------------
    # PowerShell 7 on Linux ships no CIM/WMI provider, so none of the Win32_*
    # probes below exist there. Get-LinuxDeviceInventory produces the SAME record
    # shape - identical property names in identical order - because both platforms
    # feed one Data Collection Rule stream and therefore one set of table columns.
    # $IsLinux is an automatic variable on PowerShell 6+; on Windows PowerShell 5.1
    # it is undefined and therefore falsy, which is the correct answer there.
    if ($IsLinux) {
        return Get-LinuxDeviceInventory -ManagedDeviceName $ManagedDeviceName -ManagedDeviceID $ManagedDeviceID `
            -AzureADDeviceID $AzureADDeviceID -AzureADDeviceJoinDate $AzureADDeviceJoinDate `
            -AzureADTenantID $AzureADTenantID -DeviceContext $script:EnhancedInventoryDeviceContext
    }


    # Small helper so every WMI/CIM probe is uniformly guarded.
    function Get-Safe {
        param([scriptblock]$Script, $Default = $null)
        try { & $Script } catch { $Default }
    }

    $Date = (Get-Date)

    # --- Computer system ------------------------------------------------------
    $ComputerInfo = Get-Safe { Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop }
    $ComputerName = $ComputerInfo.Name
    $ComputerManufacturer = $ComputerInfo.Manufacturer

    # Most-recently-modified user profile = likely last interactive user.
    $UsersRoot = Join-Path -Path $env:SystemDrive -ChildPath "Users"
    $ComputerLastLogonName = Get-Safe {
        (Get-ChildItem -Path $UsersRoot -Directory -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1).Name
    }

    if ($ComputerManufacturer -match "HP|Hewlett-Packard") {
        $ComputerManufacturer = "HP"
    }

    # --- Windows Update posture ----------------------------------------------
    $DefaultAUService = Get-Safe {
        (New-Object -ComObject "Microsoft.Update.ServiceManager").Services |
            Where-Object { $_.IsDefaultAUService -eq $true } | Select-Object -ExpandProperty Name
    }
    $AUMeteredNetwork = Get-Safe {
        (Get-ItemProperty -Path "HKLM:\Software\Microsoft\WindowsUpdate\UX\Settings\" -ErrorAction Stop).AllowAutoWindowsUpdateDownloadOverMeteredNetwork
    }
    $AUMetered = if ($AUMeteredNetwork -eq "0") { "false" } else { "true" }

    # --- OS / BIOS ------------------------------------------------------------
    $ComputerOSInfo = Get-Safe { Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop }
    $ComputerBiosInfo = Get-Safe { Get-CimInstance -ClassName Win32_Bios -ErrorAction Stop }
    $ComputerModel = $ComputerInfo.Model
    $ComputerLastBoot = $ComputerOSInfo.LastBootUpTime
    $ComputerUptime = if ($ComputerLastBoot) { [int](New-TimeSpan -Start $ComputerLastBoot -End $Date).Days } else { $null }
    $ComputerInstallDate = $ComputerOSInfo.InstallDate

    $DisplayVersion = Get-Safe { (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name DisplayVersion -ErrorAction Stop).DisplayVersion }
    if ([string]::IsNullOrEmpty($DisplayVersion)) {
        $ComputerWindowsVersion = Get-Safe { (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name ReleaseId -ErrorAction Stop).ReleaseId }
    }
    else {
        $ComputerWindowsVersion = $DisplayVersion
    }

    $ComputerOSName = $ComputerOSInfo.Caption
    $ComputerSystemSkuNumber = $ComputerInfo.SystemSKUNumber
    $ComputerSerialNr = $ComputerBiosInfo.SerialNumber
    $ComputerBiosUUID = Get-Safe { Get-CimInstance Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -ExpandProperty UUID }
    $ComputerBiosVersion = $ComputerBiosInfo.SMBIOSBIOSVersion
    $ComputerBiosDate = $ComputerBiosInfo.ReleaseDate
    $ComputerFirmwareType = $env:firmware_type

    # PCSystemType / PCSystemTypeEx - SMBIOS-reported chassis role.
    $PCSystemType = $ComputerInfo.PCSystemType
    switch ($PCSystemType) {
        0 { $ComputerPCSystemType = "Unspecified" }
        1 { $ComputerPCSystemType = "Desktop" }
        2 { $ComputerPCSystemType = "Laptop" }
        3 { $ComputerPCSystemType = "Workstation" }
        4 { $ComputerPCSystemType = "EnterpriseServer" }
        5 { $ComputerPCSystemType = "SOHOServer" }
        6 { $ComputerPCSystemType = "AppliancePC" }
        7 { $ComputerPCSystemType = "PerformanceServer" }
        8 { $ComputerPCSystemType = "Maximum" }
        default { $ComputerPCSystemType = "Unspecified" }
    }
    $PCSystemTypeEx = $ComputerInfo.PCSystemTypeEx
    switch ($PCSystemTypeEx) {
        0 { $ComputerPCSystemTypeEx = "Unspecified" }
        1 { $ComputerPCSystemTypeEx = "Desktop" }
        2 { $ComputerPCSystemTypeEx = "Laptop" }
        3 { $ComputerPCSystemTypeEx = "Workstation" }
        4 { $ComputerPCSystemTypeEx = "EnterpriseServer" }
        5 { $ComputerPCSystemTypeEx = "SOHOServer" }
        6 { $ComputerPCSystemTypeEx = "AppliancePC" }
        7 { $ComputerPCSystemTypeEx = "PerformanceServer" }
        8 { $ComputerPCSystemTypeEx = "Slate" }
        9 { $ComputerPCSystemTypeEx = "Maximum" }
        default { $ComputerPCSystemTypeEx = "Unspecified" }
    }

    $ComputerPhysicalMemory = if ($ComputerInfo.TotalPhysicalMemory) { [Math]::Round(($ComputerInfo.TotalPhysicalMemory / 1GB)) } else { $null }
    $ComputerOSBuild = $ComputerOSInfo.BuildNumber
    $ComputerOSRevision = Get-Safe { (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name UBR -ErrorAction Stop).UBR }

    $ComputerCPU = Get-Safe { Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object Name, Manufacturer, NumberOfCores, NumberOfLogicalProcessors }
    $ComputerProcessorManufacturer = $ComputerCPU.Manufacturer | Select-Object -First 1
    $ComputerProcessorName = $ComputerCPU.Name | Select-Object -First 1
    $ComputerNumberOfCores = $ComputerCPU.NumberOfCores | Select-Object -First 1
    $ComputerNumberOfLogicalProcessors = $ComputerCPU.NumberOfLogicalProcessors | Select-Object -First 1
    $ComputerSystemDrive = $ComputerOSInfo.SystemDrive
    $ComputerSystemArchitecture = Get-Safe { $ComputerInfo.SystemType.Split("-").Trim()[0] }
    # MS_SystemInformation is OEM-provided; absent on many VMs/servers.
    $ComputerSystemSKU = Get-Safe { (Get-CimInstance -ClassName MS_SystemInformation -Namespace root\WMI -ErrorAction Stop).SystemSku.Trim() }

    # --- Domain / workgroup ---------------------------------------------------
    $ComputerDomainWorkgroup = Get-Safe {
        if ($ComputerInfo.PartOfDomain) { $ComputerInfo.Domain } else { $ComputerInfo.Workgroup }
    }

    # --- TPM (Windows 11 readiness only) --------------------------------------
    # Full TPM state and ALL BitLocker volumes live in Get-PlatformSecurityInventory
    # (the security-posture table) to avoid duplicating that data here. We keep a
    # minimal TPM 2.0 presence check purely to compute Win11Ready below.
    $TPMValues = Get-Safe { Get-Tpm -ErrorAction Stop | Select-Object -Property * }
    $ComputerTPMPresent = $TPMValues.TPMPresent
    $ComputerTPMSpecVersion = Get-Safe { (Get-CimInstance -Namespace "ROOT\CIMV2\Security\MicrosoftTpm" -ClassName "Win32_Tpm" -ErrorAction Stop).SpecVersion.Split(",").Trim()[0] }
    $ComputerDefaultAUService = $DefaultAUService
    $ComputerAUMetered = $AUMetered

    # --- Manufacturer-specific model / BIOS normalisation --------------------
    switch -Wildcard ($ComputerManufacturer) {
        "*Microsoft*" {
            $ComputerManufacturer = "Microsoft"
            $ComputerModel = Get-Safe { (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty Model).Trim() } $ComputerModel
            $ComputerSystemSKU = Get-Safe { Get-CimInstance -Namespace root\wmi -ClassName MS_SystemInformation -ErrorAction Stop | Select-Object -ExpandProperty SystemSKU } $ComputerSystemSKU
        }
        "*HP*" {
            $ComputerModel = Get-Safe { (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty Model).Trim() } $ComputerModel
            $ComputerSystemSKU = Get-Safe { (Get-CimInstance -ClassName MS_SystemInformation -Namespace root\WMI -ErrorAction Stop).BaseBoardProduct.Trim() } $ComputerSystemSKU

            $CurrentBIOSProperties = Get-Safe { Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop | Select-Object -Property * }
            switch -Wildcard ($($CurrentBIOSProperties.SMBIOSBIOSVersion)) {
                "*ver*" {
                    if ($CurrentBIOSProperties.SMBIOSBIOSVersion -match ".F.\d+$") {
                        $ComputerBiosVersion = ($CurrentBIOSProperties.SMBIOSBIOSVersion -split "Ver.")[1].Trim()
                    }
                    else {
                        $ComputerBiosVersion = Get-Safe {
                            [System.Version]::Parse(($CurrentBIOSProperties.SMBIOSBIOSVersion).TrimStart($CurrentBIOSProperties.SMBIOSBIOSVersion.Split(".")[0]).TrimStart(".").Trim().Split(" ")[0])
                        } $ComputerBiosVersion
                    }
                }
                default {
                    $ComputerBiosVersion = "$($CurrentBIOSProperties.SystemBiosMajorVersion).$($CurrentBIOSProperties.SystemBiosMinorVersion)"
                }
            }
        }
        "*Dell*" {
            $ComputerManufacturer = "Dell"
            $ComputerModel = Get-Safe { (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty Model).Trim() } $ComputerModel
            $ComputerSystemSKU = Get-Safe { (Get-CimInstance -ClassName MS_SystemInformation -Namespace root\WMI -ErrorAction Stop).SystemSku.Trim() } $ComputerSystemSKU
            $ComputerBiosVersion = Get-Safe { (Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop | Select-Object -ExpandProperty SMBIOSBIOSVersion).Trim() } $ComputerBiosVersion
        }
        "*Lenovo*" {
            $ComputerManufacturer = "Lenovo"
            $ComputerModel = Get-Safe { (Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -ExpandProperty Version).Trim() } $ComputerModel
            $ComputerSystemSKU = Get-Safe { ((Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty Model).SubString(0, 4)).Trim() } $ComputerSystemSKU
            $CurrentBIOSProperties = Get-Safe { Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop | Select-Object -Property * }
            $ComputerBiosVersion = "$($CurrentBIOSProperties.SystemBiosMajorVersion).$($CurrentBIOSProperties.SystemBiosMinorVersion)"
        }
    }

    # --- Network adapters (Up only) ------------------------------------------
    $NetWorkArray = [System.Collections.ArrayList]::new()
    $CurrentNetAdapters = Get-Safe { Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq "Up" } }
    foreach ($CurrentNetAdapter in $CurrentNetAdapters) {
        $IPConfiguration = Get-Safe { Get-NetIPConfiguration -InterfaceIndex $CurrentNetAdapter.ifIndex -ErrorAction Stop }
        # Richer per-adapter detail for helpdesk triage: DNS servers, DHCP state and
        # the network category (Public/Private/DomainAuthenticated).
        $dnsServers = Get-Safe { (Get-DnsClientServerAddress -InterfaceIndex $CurrentNetAdapter.ifIndex -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses -join ", " }
        $dhcpEnabled = Get-Safe { (Get-NetIPInterface -InterfaceIndex $CurrentNetAdapter.ifIndex -AddressFamily IPv4 -ErrorAction Stop).Dhcp }
        # NOTE: use [void]$Array.Add(...) for a single object. The original used
        # "+=" with a List, which nested the object and corrupted the JSON shape.
        [void]$NetWorkArray.Add([pscustomobject] @{
                "NetInterfaceDescription" = "$($CurrentNetAdapter.InterfaceDescription)"
                "NetProfileName"          = "$($IPConfiguration.NetProfile.Name)"
                "NetCategory"             = "$($IPConfiguration.NetProfile.NetworkCategory)"
                "NetIPv4Adress"           = "$($IPConfiguration.IPv4Address.IPAddress)"
                "NetInterfaceAlias"       = "$($CurrentNetAdapter.InterfaceAlias)"
                "NetIPv4DefaultGateway"   = "$($IPConfiguration.IPv4DefaultGateway.NextHop)"
                "NetDNSServers"           = "$dnsServers"
                "NetDHCPEnabled"          = "$dhcpEnabled"
                "NetLinkSpeed"            = "$($CurrentNetAdapter.LinkSpeed)"
                "MacAddress"              = "$($CurrentNetAdapter.MacAddress)"
            })
    }

    # --- Physical disk health -------------------------------------------------
    $DiskArray = [System.Collections.ArrayList]::new()
    $Disks = Get-Safe { Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.BusType -match "NVMe|SATA|SAS|ATAPI|RAID" } }
    foreach ($Disk in ($Disks | Sort-Object DeviceID)) {
        # Reliability counters are unavailable on many virtual/SAN disks - guard each.
        $DiskHealth = Get-Safe { Get-PhysicalDisk -UniqueId $($Disk.UniqueId) -ErrorAction Stop | Get-StorageReliabilityCounter -ErrorAction Stop | Select-Object Wear, ReadErrorsTotal, ReadErrorsUncorrected, WriteErrorsTotal, WriteErrorsUncorrected, Temperature, TemperatureMax }
        $DriveDetails = Get-Safe { Get-PhysicalDisk -UniqueId $($Disk.UniqueId) -ErrorAction Stop | Select-Object MediaType, HealthStatus }
        $DiskTempDelta = Get-Safe { [int]$($DiskHealth.Temperature) - [int]$($DiskHealth.TemperatureMax) }
        [void]$DiskArray.Add([pscustomobject] @{
                "Disk Number"                                   = $Disk.DeviceID
                "FriendlyName"                                  = $($Disk.FriendlyName)
                "HealthStatus"                                  = $DriveDetails.HealthStatus
                "MediaType"                                     = $DriveDetails.MediaType
                "SizeGB"                                        = [math]::Round($Disk.Size / 1GB, 2)
                "Disk Wear"                                     = $([int]($DiskHealth.Wear))
                "Disk $($Disk.DeviceID) Read Errors"            = $([int]($DiskHealth.ReadErrorsTotal))
                "Disk $($Disk.DeviceID) Temperature Delta"      = $DiskTempDelta
                "Disk $($Disk.DeviceID) ReadErrorsUncorrected"  = $($DiskHealth.ReadErrorsUncorrected)
                "Disk $($Disk.DeviceID) ReadErrorsTotal"        = $($DiskHealth.ReadErrorsTotal)
                "Disk $($Disk.DeviceID) WriteErrorsUncorrected" = $($DiskHealth.WriteErrorsUncorrected)
                "Disk $($Disk.DeviceID) WriteErrorsTotal"       = $($DiskHealth.WriteErrorsTotal)
            })
    }

    # NOTE: local group membership and environment variables moved to
    # Get-SystemConfigInventory (system configuration / local principals) so this record
    # stays focused on device hardware/OS/identity. Local administrators are also
    # surfaced as a security rollup in Get-PlatformSecurityInventory.

    # --- Attached monitors ----------------------------------------------------
    # EDID identity + desktop position/primary/resolution (see Get-MonitorInventory).
    $MonitorArray = Get-Safe { Get-MonitorInventory } ([System.Collections.ArrayList]::new())

    # --- Asset identity --------------------------------------------------------
    $Enclosure = Get-Safe { Get-CimInstance -ClassName Win32_SystemEnclosure -ErrorAction Stop }
    $ComputerAssetTag = ($Enclosure.SMBIOSAssetTag | Select-Object -First 1)
    if ($ComputerAssetTag) { $ComputerAssetTag = "$ComputerAssetTag".Trim() }

    # --- Hardware age - derived from the BIOS release date ---------------------
    $ComputerHardwareAgeYears = Get-Safe {
        if ($ComputerBiosDate) { [math]::Round((New-TimeSpan -Start ([datetime]$ComputerBiosDate) -End $Date).Days / 365.25, 1) }
    }

    # --- Logical volumes + free space (helpdesk capacity) ---------------------
    $VolumeArray = [System.Collections.ArrayList]::new()
    $Volumes = Get-Safe { Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop }
    foreach ($Volume in $Volumes) {
        $sizeGB = if ($Volume.Size) { [math]::Round($Volume.Size / 1GB, 1) } else { 0 }
        $freeGB = if ($Volume.FreeSpace) { [math]::Round($Volume.FreeSpace / 1GB, 1) } else { 0 }
        $freePct = if ($Volume.Size -gt 0) { [math]::Round(($Volume.FreeSpace / $Volume.Size) * 100) } else { 0 }
        [void]$VolumeArray.Add([pscustomobject] @{
                "Drive"       = "$($Volume.DeviceID)"
                "Label"       = "$($Volume.VolumeName)"
                "FileSystem"  = "$($Volume.FileSystem)"
                "SizeGB"      = $sizeGB
                "FreeGB"      = $freeGB
                "FreePercent" = $freePct
            })
    }

    # --- Patch / update state (helpdesk + compliance) -------------------------
    $LastHotfix = Get-Safe { Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1 }
    $ComputerLastUpdateInstall = if ($LastHotfix.InstalledOn) { ([datetime]$LastHotfix.InstalledOn).ToString("yyyy-MM-dd") }
    $ComputerHotfixCount = Get-Safe { @(Get-HotFix -ErrorAction Stop).Count } 0

    # Pending-reboot flags from the canonical Windows locations.
    $ComputerPendingReboot = Get-Safe {
        $pending = $false
        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") { $pending = $true }
        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") { $pending = $true }
        if ((Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations) { $pending = $true }
        $pending
    } $false

    # --- Users (helpdesk identification) --------------------------------------
    $UserProfileArray = [System.Collections.ArrayList]::new()
    $UserProfiles = Get-Safe { Get-CimInstance -ClassName Win32_UserProfile -Filter "Special=False" -ErrorAction Stop }
    foreach ($UserProfile in $UserProfiles) {
        $profileName = Get-Safe { ([System.Security.Principal.SecurityIdentifier]$UserProfile.SID).Translate([System.Security.Principal.NTAccount]).Value } $UserProfile.LocalPath
        [void]$UserProfileArray.Add([pscustomobject] @{
                "Account"     = "$profileName"
                "SID"         = "$($UserProfile.SID)"
                "LastUseTime" = if ($UserProfile.LastUseTime) { ([datetime]$UserProfile.LastUseTime).ToString("yyyy-MM-dd HH:mm") } else { "" }
                "Loaded"      = "$($UserProfile.Loaded)"
            })
    }
    # Primary user = most recently used non-special profile.
    $ComputerPrimaryUser = ($UserProfileArray | Where-Object { $_.LastUseTime } | Sort-Object LastUseTime -Descending | Select-Object -First 1).Account

    # --- Windows 11 readiness -------------------------------------------------
    # Approximation from the locally checkable signals (CPU model gating is omitted).
    $ComputerWin11ReadyReasons = [System.Collections.ArrayList]::new()
    $tpm2Ready = ("$ComputerTPMSpecVersion" -match "2\.0") -and ($ComputerTPMPresent -eq $true -or "$ComputerTPMPresent" -eq "True")
    if (-not $tpm2Ready) { [void]$ComputerWin11ReadyReasons.Add("TPM 2.0 not present/ready") }
    $secureBootCapable = Get-Safe { Confirm-SecureBootUEFI }
    if ($secureBootCapable -ne $true) { [void]$ComputerWin11ReadyReasons.Add("Secure Boot not enabled/UEFI") }
    if ([int]$ComputerPhysicalMemory -lt 4) { [void]$ComputerWin11ReadyReasons.Add("Less than 4 GB RAM") }
    $systemVolumeFree = ($VolumeArray | Where-Object { $_.Drive -eq $ComputerSystemDrive } | Select-Object -First 1)
    if ($systemVolumeFree -and $systemVolumeFree.SizeGB -lt 64) { [void]$ComputerWin11ReadyReasons.Add("System disk < 64 GB") }
    $ComputerWin11Ready = ($ComputerWin11ReadyReasons.Count -eq 0)

    # --- OS support lifecycle -------------------------------------------------
    # Windows 10 reached end of support 2025-10-14; flag legacy/unsupported builds.
    $ComputerOSSupportStatus = Get-Safe {
        if ($ComputerOSName -match "Windows 11") { "Supported" }
        elseif ($ComputerOSName -match "Windows 10") { "EndOfLife (Win10 EOS 2025-10-14)" }
        elseif ($ComputerOSName -match "Server 2012|Server 2008|Windows 7|Windows 8") { "EndOfLife" }
        elseif ($ComputerOSName -match "Server 2016|Server 2019|Server 2022|Server 2025") { "Supported" }
        else { "Unknown" }
    } "Unknown"

    # --- OS licensing / activation --------------------------------------------
    $WindowsLicense = Get-Safe {
        Get-CimInstance -ClassName SoftwareLicensingProduct -ErrorAction Stop |
            Where-Object { $_.ApplicationID -eq "55c92734-d682-4d71-983e-d6ec3f16059f" -and $_.PartialProductKey } |
            Select-Object -First 1
    }
    $ComputerOSActivationStatus = switch ([int]$WindowsLicense.LicenseStatus) {
        0 { "Unlicensed" } 1 { "Licensed" } 2 { "OOBGrace" } 3 { "OOTGrace" } 4 { "NonGenuineGrace" } 5 { "Notification" } 6 { "ExtendedGrace" } default { "Unknown" }
    }
    $ComputerOSLicenseChannel = Get-Safe { (Get-CimInstance -ClassName SoftwareLicensingService -ErrorAction Stop).OA3xOriginalProductKeyDescription }
    if (-not $ComputerOSLicenseChannel) { $ComputerOSLicenseChannel = "$($WindowsLicense.ProductKeyChannel)" }

    # --- Compose record (schema order is significant - see DCR) ---------------
    $Inventory = [System.Collections.Generic.List[PSObject]]::new()
    $Inventory.Add([pscustomobject] @{
            "ComputerName"              = "$ComputerName"
            "ManagedDeviceName"         = "$ManagedDeviceName"
            "ManagedDeviceID"           = "$ManagedDeviceID"
            "AzureADDeviceID"           = "$AzureADDeviceID"
            "LastLogonName"             = "$ComputerLastLogonName"
            "Model"                     = "$ComputerModel"
            "Manufacturer"              = "$ComputerManufacturer"
            "PCSystemType"              = "$ComputerPCSystemType"
            "PCSystemTypeEx"            = "$ComputerPCSystemTypeEx"
            "ComputerUpTime"            = "$ComputerUptime"
            "LastBoot"                  = "$ComputerLastBoot"
            "InstallDate"               = "$ComputerInstallDate"
            "WindowsVersion"            = "$ComputerWindowsVersion"
            "DefaultAUService"          = "$ComputerDefaultAUService"
            "AUMetered"                 = "$ComputerAUMetered"
            "SystemSkuNumber"           = "$ComputerSystemSkuNumber"
            "SerialNumber"              = "$ComputerSerialNr"
            "SMBIOSUUID"                = "$ComputerBiosUUID"
            "BiosVersion"               = "$ComputerBiosVersion"
            "BiosDate"                  = "$ComputerBiosDate"
            "SystemSKU"                 = "$ComputerSystemSKU"
            "FirmwareType"              = "$ComputerFirmwareType"
            "Memory"                    = "$ComputerPhysicalMemory"
            "OSBuild"                   = "$ComputerOSBuild"
            "OSRevision"                = "$ComputerOSRevision"
            "OSName"                    = "$ComputerOSName"
            "CPUManufacturer"           = "$ComputerProcessorManufacturer"
            "CPUName"                   = "$ComputerProcessorName"
            "CPUCores"                  = "$ComputerNumberOfCores"
            "CPULogical"                = "$ComputerNumberOfLogicalProcessors"
            "DomainWorkgroup"           = "$ComputerDomainWorkgroup"
            "SystemDrive"               = "$ComputerSystemDrive"
            "SystemArchitecture"        = "$ComputerSystemArchitecture"
            "AssetTag"                  = "$ComputerAssetTag"
            "HardwareAgeYears"          = "$ComputerHardwareAgeYears"
            "PrimaryUser"               = "$ComputerPrimaryUser"
            "PendingReboot"             = "$ComputerPendingReboot"
            "LastUpdateInstall"         = "$ComputerLastUpdateInstall"
            "HotfixCount"               = "$ComputerHotfixCount"
            "Win11Ready"                = "$ComputerWin11Ready"
            "Win11ReadyReasons"         = ($ComputerWin11ReadyReasons -join "; ")
            "OSSupportStatus"           = "$ComputerOSSupportStatus"
            "OSLicenseChannel"          = "$ComputerOSLicenseChannel"
            "OSActivationStatus"        = "$ComputerOSActivationStatus"
            "NetworkAdapters"           = $NetWorkArray
            "DiskHealth"                = $DiskArray
            "Volumes"                   = $VolumeArray
            "Monitors"                  = $MonitorArray
            "UserProfiles"              = $UserProfileArray
        })

    return $Inventory
}

