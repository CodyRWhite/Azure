function Get-HPBatteryDetail {
    <#
    .SYNOPSIS
        HP-specific battery enrichment from the HP WMI BIOS instrumentation.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-BatteryHealthInventory on HP hardware.
        The cross-vendor powercfg report already provides capacity, cycle count,
        chemistry and serial for every OEM, so this helper only adds the HP-firmware
        extras that powercfg does not expose:
          * ManufactureName (battery cell manufacturer per HP firmware)
          * RemainingCapacity (current charge, from HP BatteryStatus)

        Returns $null on non-HP hardware or when the HP battery WMI provider is absent.

        NOTE: Dell and Lenovo have no equivalent firmware battery provider - powercfg
        already yields their full battery data set, so no Dell/Lenovo battery helper is
        needed (only HP exposes extra fields worth enriching).

    .OUTPUTS
        PSCustomObject { ManufactureName, RemainingCapacity } or $null.

    .NOTES
        Original HP battery logic: Gary Blok | HP Inc | @gwblok | GARYTOWN.COM
        Helper author              : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $namespace = "ROOT\WMI\InstrumentedBIOS"
    $manufactureName = (Get-CimInstance -Namespace $namespace -ClassName "MSBatteryClass" -ErrorAction SilentlyContinue).ManufactureName
    if (-not $manufactureName) {
        return $null
    }

    $staticData = Get-CimInstance -Namespace $namespace -ClassName "BatteryStaticData" -ErrorAction SilentlyContinue
    $remainingCapacityRaw = (Get-CimInstance -Namespace $namespace -ClassName "BatteryStatus" -ErrorAction SilentlyContinue).RemainingCapacity

    [pscustomobject]@{
        ManufactureName   = if ($staticData.ManufactureName) { "$($staticData.ManufactureName)" } else { "$manufactureName" }
        RemainingCapacity = if ($remainingCapacityRaw) { "$([math]::Round($remainingCapacityRaw / 1000)) WHr" } else { "NA" }
    }
}

