function Get-LenovoDockDetail {
    <#
    .SYNOPSIS
        Lenovo-specific dock enrichment via Lenovo Dock Manager (best-effort firmware).

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-DockHealthInventory when a Lenovo dock is
        detected. Lenovo exposes no free PowerShell module for dock firmware; the
        management tool is Lenovo (Universal) Dock Manager.

        Behaviour:
          * Verifies Lenovo Dock Manager is installed (Test-ApplicationInstalled).
          * When present, performs a best-effort read of the firmware version Lenovo Dock
            Manager records under HKLM:\SOFTWARE\Lenovo.
          * When absent, writes a warning recommending its installation (it materially
            improves dock inventory quality) and returns "NA" values.

        The dock model and driver version are already captured by the caller from PnP;
        this helper only adds firmware/update fields.

    .PARAMETER ProductName
        The detected dock friendly name (from the dock collector).

    .PARAMETER DeviceId
        The detected dock PnP device id (from the dock collector).

    .OUTPUTS
        PSCustomObject { FirmwareVersion, LatestFirmware, UpdateAvailable, FirmwarePackage,
        DetailSource } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $ProductName,

        [Parameter(Mandatory = $true)]
        [string]
        $DeviceId
    )

    $result = [pscustomobject]@{
        FirmwareVersion = "NA"
        LatestFirmware  = "NA"
        UpdateAvailable = "NA"
        FirmwarePackage = "NA"
        DetailSource    = "NA"
    }

    # 1) Verify Lenovo Dock Manager is installed.
    $lenovoTool = Test-ApplicationInstalled -NamePattern "Lenovo.*Dock Manager"
    if (-not $lenovoTool) {
        Write-Log -Message "Lenovo Dock Manager is not installed. Installing it would improve Lenovo dock firmware inventory quality for '$ProductName'." -Severity Warning -Component "Get-LenovoDockDetail"
        $result.DetailSource = "Lenovo Dock Manager not installed (recommended for dock firmware)"
        return $result
    }

    # 2) Best-effort: read the firmware version Lenovo Dock Manager records in the registry.
    try {
        $lenovoDockKey = Get-ChildItem -Path "HKLM:\SOFTWARE\Lenovo" -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match "Dock" } | Select-Object -First 1
        if ($lenovoDockKey) {
            $props = Get-ItemProperty -Path $lenovoDockKey.PSPath -ErrorAction SilentlyContinue
            $firmwareProperty = $props.PSObject.Properties | Where-Object { $_.Name -match "Firmware|FWVersion|Version" } | Select-Object -First 1
            if ($firmwareProperty -and $firmwareProperty.Value) {
                $result.FirmwareVersion = "$($firmwareProperty.Value)"
                $result.DetailSource = "Lenovo Dock Manager registry ($($lenovoDockKey.PSChildName))"
                return $result
            }
        }
        $result.DetailSource = "Lenovo Dock Manager present ($($lenovoTool.DisplayName)); firmware not found in registry"
    }
    catch {
        Write-Log -Message "Lenovo dock enrichment failed for '$ProductName': $($_.Exception.Message)" -Severity Warning -Component "Get-LenovoDockDetail"
        $result.DetailSource = "Lenovo Dock Manager read error"
    }

    return $result
}

