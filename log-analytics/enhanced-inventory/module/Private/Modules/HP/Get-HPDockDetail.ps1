function Get-HPDockDetail {
    <#
    .SYNOPSIS
        HP-specific dock enrichment: installed/available firmware and update status.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-DockHealthInventory when an HP dock is
        detected. Ensures HPCMSL is available (Initialize-HPCMSL) and calls the HP dock
        engine Get-HPDockUpdateDetails (check-only, no firmware update) to resolve the
        installed firmware, the latest available firmware/Softpaq, and whether an update
        is required.

        Returns a normalized detail object the dock collector merges into its record, or
        $null when HPCMSL is unavailable or no HP dock firmware data can be obtained.

        NOTE: the HP engine may download/extract the dock Softpaq to determine the latest
        version, so this is the heaviest of the vendor helpers; it only runs when an HP
        dock is actually attached.

    .OUTPUTS
        PSCustomObject { ProductName, FirmwareVersion, LatestFirmware, UpdateAvailable,
        FirmwarePackage, DetailSource } or $null.

    .NOTES
        Author   : Enhanced Inventory contributors
        Engine   : Get-HPDockUpdateDetails (Gary Blok / Dan Felman, HP Inc.).
    #>
    [CmdletBinding()]
    param ()

    if (-not (Initialize-HPCMSL)) {
        Write-Log -Message "HPCMSL unavailable; cannot enrich HP dock firmware." -Severity Warning -Component "Get-HPDockDetail"
        return $null
    }

    $dockUpdateDetails = Get-HPDockUpdateDetails -ErrorAction SilentlyContinue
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

