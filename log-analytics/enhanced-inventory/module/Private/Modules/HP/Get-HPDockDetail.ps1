function Get-HPDockDetail {
    <#
    .SYNOPSIS
        HP-specific dock enrichment: installed/available firmware and update status.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-DockHealthInventory when an HP dock is
        detected. With -AllowVendorDownloads it ensures HPCMSL is available
        (Initialize-HPCMSL) and calls the HP dock engine Get-HPDockUpdateDetails (check-only,
        no firmware update) to resolve the installed firmware, the latest available
        firmware/Softpaq, and whether an update is required.

        The engine reads the firmware version with a tool from HP's firmware package, which it
        downloads. So without -AllowVendorDownloads there is nothing to read, also when HPCMSL
        is installed: the firmware fields are "NA" and DetailSource says why.

        Returns a normalized detail object the dock collector merges into its record, or
        $null when HPCMSL is unavailable or no HP dock firmware data can be obtained.

    .PARAMETER AllowVendorDownloads
        Allow the HPCMSL installation and the download of the firmware package.

    .OUTPUTS
        PSCustomObject { ProductName, FirmwareVersion, LatestFirmware, UpdateAvailable,
        FirmwarePackage, DetailSource } or $null.

    .NOTES
        Author   : Enhanced Inventory contributors
        Engine   : Get-HPDockUpdateDetails (Gary Blok / Dan Felman, HP Inc.).
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    if (-not $AllowVendorDownloads) {
        Set-CollectorNote -Message "HP dock firmware was not checked: vendor downloads are not allowed (-AllowVendorDownloads)." -Component "Get-HPDockDetail"
        return [pscustomobject]@{
            ProductName     = ""      # the collector then keeps the Plug and Play name
            FirmwareVersion = "NA"
            LatestFirmware  = "NA"
            UpdateAvailable = "NA"
            FirmwarePackage = "NA"
            DetailSource    = "HP firmware check: vendor downloads not allowed"
        }
    }

    if (-not (Initialize-HPCMSL -AllowVendorDownloads)) {
        Write-Log -Message "HPCMSL unavailable; cannot enrich HP dock firmware." -Severity Warning -Component "Get-HPDockDetail"
        return $null
    }

    $dockUpdateDetails = Get-HPDockUpdateDetails -AllowVendorDownloads -ErrorAction SilentlyContinue
    if (-not $dockUpdateDetails) {
        return $null
    }

    [pscustomobject]@{
        ProductName     = "$($dockUpdateDetails.Dock)"
        FirmwareVersion = if ($dockUpdateDetails.InstalledFirmware) { "$($dockUpdateDetails.InstalledFirmware)".Trim() } else { "NA" }
        LatestFirmware  = if ($dockUpdateDetails.SoftpaqFirmware) { "$($dockUpdateDetails.SoftpaqFirmware)" } else { "NA" }
        UpdateAvailable = "$($dockUpdateDetails.UpdateRequired)"
        FirmwarePackage = "$($dockUpdateDetails.SoftpaqNumber)"
        DetailSource    = "HPCMSL"
    }
}

