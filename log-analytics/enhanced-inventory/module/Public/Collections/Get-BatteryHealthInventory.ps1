function Get-BatteryHealthInventory {
    <#
    .SYNOPSIS
        Vendor-neutral battery health for any battery-equipped Windows device.

    .DESCRIPTION
        Parses the Windows "powercfg /batteryreport" XML, which is produced the same
        way on every OEM (HP, Dell, Lenovo, Microsoft, ...), so a single collector and
        a single Log Analytics table cover every laptop. Reports design vs.
        full-charge capacity, the derived degradation percentage, cycle count,
        chemistry, manufacturer and serial number - one record per battery.

        This is the single battery collector (it replaced the separate Dell- and
        HP-specific battery collectors). On HP hardware it enriches each record with the
        HP-firmware extras powercfg does not expose (cell manufacturer, remaining
        capacity) via Get-HPBatteryDetail. Dell/Lenovo need no helper - powercfg already
        provides their complete battery data set.

        Returns $null on devices with no battery (desktops, servers, VMs) or when the
        battery report cannot be generated.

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

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with one record per battery, or $null.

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
        $ComputerName
    )

    # --- Platform guard --------------------------------------------------------
    # These collectors depend on Windows-only vendor WMI providers and have no
    # Linux implementation. Get-CimInstance does not merely fail on Linux - the
    # command does not exist, so -ErrorAction SilentlyContinue cannot suppress the
    # CommandNotFoundException and Invoke-Collector records the run as "Failed".
    # Returning $null here reports NoData instead, which is the truthful answer and
    # keeps three spurious failures per run out of your collection-health reports.
    if ($IsLinux) { return $null }


    # Quick exit when there is no battery at all (desktop/server/VM).
    $hasBattery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
    if (-not $hasBattery) {
        return $null
    }

    # Generate the battery report XML to a temp file.
    $reportPath = Join-Path -Path $env:TEMP -ChildPath "EI_BatteryReport_$PID.xml"
    try {
        powercfg /batteryreport /output "$reportPath" /xml | Out-Null
        if (-not (Test-Path -LiteralPath $reportPath)) {
            return $null
        }
        [xml]$report = Get-Content -LiteralPath $reportPath -Raw -ErrorAction Stop
    }
    catch {
        Write-Log -Message "Failed to generate/parse powercfg battery report: $($_.Exception.Message)" -Severity Warning -Component "Get-BatteryHealthInventory"
        return $null
    }
    finally {
        Remove-Item -LiteralPath $reportPath -Force -ErrorAction SilentlyContinue
    }

    # PowerShell's XML adapter resolves elements by local name, ignoring the report's
    # default namespace, so we can navigate by property.
    $batteries = @($report.BatteryReport.Batteries.Battery)
    if (-not $batteries -or $batteries.Count -eq 0) {
        return $null
    }

    # HP enrichment (cell manufacturer + remaining capacity) when on HP hardware.
    $hpDetail = Get-HPBatteryDetail
    $vendorDetailSource = if ($hpDetail) { "HP WMI" } else { "powercfg only" }

    $BatteryInventory = [System.Collections.Generic.List[PSObject]]::new()
    foreach ($battery in $batteries) {
        $designed = [int64]("0" + ("$($battery.DesignCapacity)" -replace "[^\d]", ""))
        $fullCharge = [int64]("0" + ("$($battery.FullChargeCapacity)" -replace "[^\d]", ""))
        $cycleCount = "$($battery.CycleCount)"

        $degraded = if ($designed -gt 0 -and $fullCharge -gt 0) {
            "$([math]::Round(100 - (($fullCharge / $designed) * 100))) %"
        }
        else { "NA" }

        $BatteryInventory.Add([pscustomobject] @{
                "ComputerName"        = "$ComputerName"
                "ManagedDeviceName"   = "$ManagedDeviceName"
                "ManagedDeviceID"     = "$ManagedDeviceID"
                "AzureADDeviceID"     = "$AzureADDeviceID"
                "BatteryId"           = "$($battery.Id)"
                "Manufacturer"        = "$($battery.Manufacturer)"
                "SerialNumber"        = "$($battery.SerialNumber)"
                "Chemistry"           = "$($battery.Chemistry)"
                "BatteryDegraded"     = $degraded
                "CycleCount"          = if ([string]::IsNullOrWhiteSpace($cycleCount)) { "NA" } else { $cycleCount }
                "DesignedCapacity"    = if ($designed -gt 0) { "$([math]::Round($designed / 1000)) WHr" } else { "NA" }
                "FullChargedCapacity" = if ($fullCharge -gt 0) { "$([math]::Round($fullCharge / 1000)) WHr" } else { "NA" }
                # Vendor enrichment (HP only; "NA" elsewhere).
                "RemainingCapacity"   = if ($hpDetail) { "$($hpDetail.RemainingCapacity)" } else { "NA" }
                "CellManufacturer"    = if ($hpDetail) { "$($hpDetail.ManufactureName)" } else { "NA" }
                "VendorDetailSource"  = $vendorDetailSource
            })
    }

    return $BatteryInventory
}

