function Get-BIOSSettingInventory {
    <#
    .SYNOPSIS
        Cross-vendor BIOS / firmware settings inventory (HP, Dell, Lenovo) in one table.

    .DESCRIPTION
        Single BIOS-settings collector that detects the manufacturer and calls the
        matching vendor enrichment helper, so one BIOSSettingInventory table covers the
        whole fleet (no separate per-vendor BIOS tables):
          * HP     -> Get-HPBIOSDetail     (HP_BIOSSetting WMI)
          * Dell   -> Get-DellBIOSDetail    (DellSmbios PSDrive; needs DellBIOSProvider)
          * Lenovo -> Get-LenovoBIOSDetail  (Lenovo_BiosSetting WMI)

        Each record carries:
          * a normalized curated set (AdminPasswordSet, SecureBoot, Virtualization,
            VtForDirectIo, Tpm, WakeOnLAN, PxeBoot, UsbBoot, BootMode) - same columns for
            every vendor, so the table is directly comparable, and
          * AllSettings - the full vendor BIOS dump (Name/Value) for ad-hoc reporting.

        Returns $null on unsupported hardware (non HP/Dell/Lenovo, VM, or server) or when
        the vendor BIOS provider/module is unavailable.

    .PARAMETER ManagedDeviceName
        Intune managed device name.
    .PARAMETER ManagedDeviceID
        Intune managed device id.
    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id.
    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601).
    .PARAMETER AzureADTenantID
        Entra tenant id.
    .PARAMETER ComputerName
        Local computer name (supplied by the orchestrator).

    .PARAMETER AllowVendorDownloads
        Dell only: allow the installation or update of DellBIOSProvider from the PowerShell
        Gallery. Without it, the module is used when it is already installed.

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single BIOS record, or $null.

    .NOTES
        Author : Enhanced Inventory contributors
        HP logic derives from Gary Blok (HP Inc., @gwblok). See vendor helper attribution.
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
        $AzureADTenantID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 5)]
        [string]
        $ComputerName,

        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    # --- Platform guard --------------------------------------------------------
    # These collectors depend on Windows-only vendor WMI providers and have no
    # Linux implementation. Get-CimInstance does not merely fail on Linux - the
    # command does not exist, so -ErrorAction SilentlyContinue cannot suppress the
    # CommandNotFoundException and Invoke-Collector records the run as "Failed".
    # Returning $null here reports NoData instead, which is the truthful answer and
    # keeps three spurious failures per run out of your collection-health reports.
    if ($IsLinux) { return $null }


    $computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $operatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $manufacturer = "$($computerSystem.Manufacturer)"

    # Self-gate: OEM BIOS firmware providers only exist on physical client hardware.
    # Skip virtual machines and server SKUs cheaply here so we never bootstrap a vendor
    # module (e.g. DellBIOSProvider) where it cannot apply. (This guard used to live in
    # the orchestrator; it belongs with the collector so the caller stays uniform.)
    $isVirtual = ("$($computerSystem.Model)" -match "Virtual|VMware") -or ($manufacturer -match "VMware|innotek|QEMU|Xen")
    $isServerOS = ($operatingSystem -and $operatingSystem.ProductType -ne 1)
    if ($isVirtual -or $isServerOS) {
        return $null
    }

    # Dispatch to the matching vendor BIOS helper.
    $detail = $null
    $detailSource = "None"
    switch -Wildcard ($manufacturer) {
        { $_ -match "HP|Hewlett" } { $detail = Get-HPBIOSDetail; $detailSource = "HP_BIOSSetting"; break }
        "*Dell*" { $detail = Get-DellBIOSDetail -AllowVendorDownloads:$AllowVendorDownloads; $detailSource = "DellSmbios"; break }
        "*Lenovo*" { $detail = Get-LenovoBIOSDetail; $detailSource = "Lenovo_BiosSetting"; break }
        "*Microsoft*" { $detail = Get-SurfaceBIOSDetail; $detailSource = "Surface firmware (PnP)"; break }
        default { $detail = $null }
    }

    if (-not $detail) {
        return $null
    }

    $curated = $detail.Curated

    $BIOSInventory = [System.Collections.Generic.List[PSObject]]::new()
    $BIOSInventory.Add([pscustomobject] @{
            "ComputerName"      = "$ComputerName"
            "ManagedDeviceName" = "$ManagedDeviceName"
            "ManagedDeviceID"   = "$ManagedDeviceID"
            "AzureADDeviceID"   = "$AzureADDeviceID"
            "Manufacturer"      = $manufacturer
            "DetailSource"      = $detailSource
            # Normalized curated columns (consistent across vendors; "NA" when absent).
            "AdminPasswordSet"  = "$($curated.AdminPasswordSet)"
            "SecureBoot"        = "$($curated.SecureBoot)"
            "Virtualization"    = "$($curated.Virtualization)"
            "VtForDirectIo"     = "$($curated.VtForDirectIo)"
            "Tpm"               = "$($curated.Tpm)"
            "WakeOnLAN"         = "$($curated.WakeOnLAN)"
            "PxeBoot"           = "$($curated.PxeBoot)"
            "UsbBoot"           = "$($curated.UsbBoot)"
            "BootMode"          = "$($curated.BootMode)"
            # Full per-vendor BIOS dump.
            "AllSettings"       = $detail.AllSettings
        })
    return $BIOSInventory
}

