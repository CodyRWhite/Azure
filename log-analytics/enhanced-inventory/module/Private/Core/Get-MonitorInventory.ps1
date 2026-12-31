function Get-MonitorInventory {
    <#
    .SYNOPSIS
        Returns the attached monitors with EDID identity plus desktop position,
        primary-display flag and resolution.

    .DESCRIPTION
        Combines two sources into one per-monitor record:

          * EDID identity (root\wmi WmiMonitorID): manufacturer, model, serial,
            product code, year/week of manufacture. This works even under SYSTEM
            (e.g. Intune Proactive Remediation), so identity is always captured.

          * Desktop arrangement ([System.Windows.Forms.Screen]::AllScreens):
            Position (1 = left-most, ordered by X), IsPrimary, Resolution (WxH),
            and the X/Y origin of each display. The arrangement is correlated to
            the EDID monitors by left-to-right order.

        IMPORTANT: the desktop arrangement only exists inside an interactive user
        session. When the agent runs as SYSTEM in session 0 there is no desktop, so
        Position / IsPrimary / Resolution come back "NA" while the EDID identity is
        still reported. Run in the user session to capture arrangement/resolution.
        The ArrangementSource field records which case applied.

    .OUTPUTS
        System.Collections.ArrayList of per-monitor PSObjects (possibly empty).

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $monitorArray = [System.Collections.ArrayList]::new()

    # Decode a UInt16 char-code array (EDID field) into a clean string.
    function ConvertFrom-EdidString {
        param([Parameter(Mandatory = $true)] $CharCodes)
        if (-not $CharCodes) { return "" }
        (($CharCodes | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ }) -join "").Trim()
    }

    # --- EDID identity (reliable, works under SYSTEM) -------------------------
    $edidMonitors = @()
    try {
        $edidMonitors = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop)
    }
    catch {
        $edidMonitors = @()
    }

    # --- Desktop arrangement (user-session only) ------------------------------
    # Sorted left-to-right so the array index doubles as the screen position.
    $screens = @()
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $screens = @([System.Windows.Forms.Screen]::AllScreens | Sort-Object { $_.Bounds.X })
    }
    catch {
        $screens = @()
    }
    $arrangementSource = if ($screens.Count -gt 0) { "DisplayApi" } else { "Unavailable (no interactive session)" }

    # If we have neither source there is nothing to report.
    if ($edidMonitors.Count -eq 0 -and $screens.Count -eq 0) {
        return $monitorArray
    }

    # Correlate by left-to-right order. Walk the larger of the two lists so neither
    # identity nor an active display is dropped.
    $recordCount = [Math]::Max($edidMonitors.Count, $screens.Count)
    for ($index = 0; $index -lt $recordCount; $index++) {
        $edid = if ($index -lt $edidMonitors.Count) { $edidMonitors[$index] } else { $null }
        $screen = if ($index -lt $screens.Count) { $screens[$index] } else { $null }

        $resolution = if ($screen) { "$($screen.Bounds.Width)x$($screen.Bounds.Height)" } else { "NA" }

        [void]$monitorArray.Add([pscustomobject] @{
                "Position"          = $index + 1
                "IsPrimary"         = if ($screen) { "$($screen.Primary)" } else { "NA" }
                "Resolution"        = $resolution
                "PositionX"         = if ($screen) { "$($screen.Bounds.X)" } else { "NA" }
                "PositionY"         = if ($screen) { "$($screen.Bounds.Y)" } else { "NA" }
                "DeviceName"        = if ($screen) { "$($screen.DeviceName)" } else { "NA" }
                "Manufacturer"      = if ($edid) { ConvertFrom-EdidString $edid.ManufacturerName } else { "NA" }
                "Model"             = if ($edid) { ConvertFrom-EdidString $edid.UserFriendlyName } else { "NA" }
                "SerialNumber"      = if ($edid) { ConvertFrom-EdidString $edid.SerialNumberID } else { "NA" }
                "ProductCode"       = if ($edid) { ConvertFrom-EdidString $edid.ProductCodeID } else { "NA" }
                "YearOfManufacture" = if ($edid) { "$($edid.YearOfManufacture)" } else { "NA" }
                "WeekOfManufacture" = if ($edid) { "$($edid.WeekOfManufacture)" } else { "NA" }
                "Active"            = if ($edid) { "$($edid.Active)" } else { "NA" }
                "InstanceName"      = if ($edid) { "$($edid.InstanceName)" } else { "NA" }
                "ArrangementSource" = $arrangementSource
            })
    }

    return $monitorArray
}

