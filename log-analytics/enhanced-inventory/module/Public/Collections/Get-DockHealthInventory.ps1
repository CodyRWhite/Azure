function Get-DockHealthInventory {
    <#
    .SYNOPSIS
        Cross-vendor detection of attached docking stations (HP, Dell, Lenovo and generic).

    .DESCRIPTION
        Identifies connected docks from the Plug-and-Play device tree, so a single
        DockHealthInventory table covers every OEM instead of an HP-only collector.
        Docks are matched two ways:
          * by USB/PnP vendor id (HP 03F0/17E9, Dell 413C, Lenovo 17EF), and
          * by friendly-name keywords ("dock", "WD19/WD22/TB16/TB18", "ThinkPad ... Dock").

        For each detected dock it reports the vendor, product/friendly name, PnP device
        id, manufacturer and driver version (joined from Win32_PnpSignedDriver). Records
        are de-duplicated by product name (a dock surfaces many child PnP nodes).

        It then enriches each dock with firmware / update detail by calling the matching
        vendor helper, so a SINGLE DockHealthInventory table carries everything (no
        separate per-vendor dock tables):
          * HP     -> Get-HPDockDetail   (HPCMSL / Get-HPDockUpdateDetails - rich)
          * Dell   -> Get-DellDockDetail (Dell Command | Update, if installed)
          * Lenovo -> Get-LenovoDockDetail (Lenovo Dock Manager, if installed)
        When a vendor's management tool is absent the helper logs a recommendation and
        the firmware fields come back "NA"; the DetailSource field records what happened.

        Returns $null when no dock is detected (or on a device with no docks).

    .PARAMETER ManagedDeviceName
        Intune managed device name (or Arc resource name on servers).
    .PARAMETER ManagedDeviceID
        Intune managed device id (or Arc vmId on servers).
    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id, or Arc vmId.
    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601).
    .PARAMETER AzureADTenantID
        Entra tenant id.
    .PARAMETER ComputerName
        Local computer name (supplied by the orchestrator).

    .PARAMETER AllowVendorDownloads
        HP only: allow the HPCMSL installation and the download of HP's dock firmware package.
        Without it, the firmware fields of an HP dock are "NA".

    .OUTPUTS
        System.Collections.ArrayList of per-dock PSObjects, or $null.

    .NOTES
        Author : Enhanced Inventory contributors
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


    $pnpEntities = Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue
    if (-not $pnpEntities) {
        return $null
    }

    # Vendor id -> normalized vendor name. These are the USB/HID vendor ids docks expose.
    $vendorIdMap = @{
        "VID_03F0" = "HP"
        "VID_17E9" = "HP"
        "VID_413C" = "Dell"
        "VID_17EF" = "Lenovo"
        "VID_045E" = "Microsoft"
    }
    # Friendly-name keywords that positively identify a docking station product.
    $dockNamePattern = "dock|WD19|WD22|WD15|WD21|TB16|TB18|TB3|ThinkPad.*Dock|USB-?C.*Dock|Universal Dock|Thunderbolt Dock|Surface Dock"

    # Pre-index signed drivers by device id for driver-version lookup.
    $signedDrivers = Get-CimInstance -ClassName Win32_PnpSignedDriver -ErrorAction SilentlyContinue

    $seenProducts = New-Object System.Collections.Generic.HashSet[string]
    $DockArray = [System.Collections.ArrayList]::new()

    foreach ($pnpEntity in $pnpEntities) {
        $deviceId = "$($pnpEntity.DeviceID)"
        $friendlyName = "$($pnpEntity.Name)"
        if ([string]::IsNullOrWhiteSpace($friendlyName)) { continue }

        # Determine vendor from the embedded VID, if any.
        $vendor = $null
        foreach ($vendorId in $vendorIdMap.Keys) {
            if ($deviceId -match $vendorId) { $vendor = $vendorIdMap[$vendorId]; break }
        }

        # A device is treated as a dock if its name matches the dock pattern, OR it is a
        # known dock-vendor device whose name still mentions "dock".
        $nameLooksLikeDock = $friendlyName -match $dockNamePattern
        if (-not $nameLooksLikeDock) { continue }

        if (-not $vendor) {
            $vendor = switch -Wildcard ($friendlyName) {
                "*HP*" { "HP" }
                "*Dell*" { "Dell" }
                "*Lenovo*" { "Lenovo" }
                "*ThinkPad*" { "Lenovo" }
                default { "Unknown" }
            }
        }

        # De-duplicate by product name (docks surface many child PnP nodes).
        $productKey = $friendlyName.ToLowerInvariant()
        if ($seenProducts.Contains($productKey)) { continue }
        [void]$seenProducts.Add($productKey)

        $driverVersion = ($signedDrivers | Where-Object { $_.DeviceID -eq $pnpEntity.DeviceID } | Select-Object -First 1).DriverVersion

        # Vendor enrichment: ask the matching helper for firmware / update detail.
        # Helpers verify their management tool is installed and log a recommendation
        # (and return "NA") when it is not, so this never throws.
        # Microsoft Surface dock firmware surfaces through the PnP Firmware class, so the
        # cross-vendor DriverVersion already captures it; no separate helper is needed.
        $detail = switch ($vendor) {
            "HP" { Get-HPDockDetail -AllowVendorDownloads:$AllowVendorDownloads }
            "Dell" { Get-DellDockDetail -ProductName $friendlyName -DeviceId $deviceId }
            "Lenovo" { Get-LenovoDockDetail -ProductName $friendlyName -DeviceId $deviceId }
            default { $null }
        }

        [void]$DockArray.Add([pscustomobject] @{
                "ComputerName"      = "$ComputerName"
                "ManagedDeviceName" = "$ManagedDeviceName"
                "ManagedDeviceID"   = "$ManagedDeviceID"
                "AzureADDeviceID"   = "$AzureADDeviceID"
                "Vendor"            = $vendor
                "ProductName"       = if ($detail -and $detail.ProductName) { "$($detail.ProductName)" } else { $friendlyName }
                "Manufacturer"      = "$($pnpEntity.Manufacturer)"
                "DeviceID"          = $deviceId
                "DriverVersion"     = if ($driverVersion) { "$driverVersion" } else { "NA" }
                "FirmwareVersion"   = if ($detail) { "$($detail.FirmwareVersion)" } else { "NA" }
                "LatestFirmware"    = if ($detail) { "$($detail.LatestFirmware)" } else { "NA" }
                "UpdateAvailable"   = if ($detail) { "$($detail.UpdateAvailable)" } else { "NA" }
                "FirmwarePackage"   = if ($detail) { "$($detail.FirmwarePackage)" } else { "NA" }
                "DetailSource"      = if ($detail) { "$($detail.DetailSource)" } else { "PnP only" }
            })
    }

    if ($DockArray.Count -eq 0) {
        return $null
    }
    return $DockArray
}

