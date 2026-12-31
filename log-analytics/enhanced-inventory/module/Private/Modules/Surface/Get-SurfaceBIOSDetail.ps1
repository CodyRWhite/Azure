function Get-SurfaceBIOSDetail {
    <#
    .SYNOPSIS
        Microsoft Surface BIOS/firmware enrichment: component firmware versions plus a
        normalized curated set.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-BIOSSettingInventory on Microsoft Surface
        hardware. Surface does not expose a settings provider like HP_BIOSSetting; instead
        its value is the per-component firmware versions, which Windows surfaces through
        the PnP "Firmware" device class (e.g. System UEFI, Surface System Aggregator (SAM),
        touch, embedded controller). This helper returns:
          * Curated     - normalized cross-vendor fields (Secure Boot + TPM resolved from
                          standard Windows APIs; the rest "NA" - Surface UEFI/SEMM settings
                          are not readable without Surface enterprise tooling), and
          * AllSettings - one Name/Value entry per firmware component (version).

        If the Surface management module (SurfaceUefiManager) is not installed, a warning
        is logged noting that Surface IT tooling would enable richer UEFI configuration
        data - mirroring the Dell/Lenovo "verify tool, warn if absent" pattern.

        Returns $null when the device is not a Surface (no Surface model and no Surface
        firmware components found).

    .OUTPUTS
        PSCustomObject { Curated = @{...}, AllSettings = @({Name,Value}) } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $model = "$($computerSystem.Model)"
    $systemSku = "$($computerSystem.SystemSKUNumber)"

    # Confirm this is a Surface (model/SKU mention "Surface").
    $isSurface = ($model -match "Surface") -or ($systemSku -match "Surface")

    # Firmware component versions from the PnP Firmware device class.
    $allSettings = [System.Collections.ArrayList]::new()
    $firmwareDevices = Get-CimInstance -ClassName Win32_PnPSignedDriver -Filter "DeviceClass='FIRMWARE'" -ErrorAction SilentlyContinue
    foreach ($firmwareDevice in $firmwareDevices) {
        if ([string]::IsNullOrWhiteSpace("$($firmwareDevice.DeviceName)")) { continue }
        [void]$allSettings.Add([pscustomobject]@{
                "Name"  = "$($firmwareDevice.DeviceName)"
                "Value" = "$($firmwareDevice.DriverVersion)"
            })
    }

    # Not a Surface and no firmware components -> nothing to report.
    if (-not $isSurface -and $allSettings.Count -eq 0) {
        return $null
    }

    # Recommend Surface IT tooling for richer UEFI configuration data when absent.
    if (-not (Get-Module -ListAvailable -Name "SurfaceUefiManager" -ErrorAction SilentlyContinue)) {
        Write-Log -Message "SurfaceUefiManager not installed. Surface IT tooling would enable richer UEFI configuration inventory for '$model'." -Severity Warning -Component "Get-SurfaceBIOSDetail"
    }

    # Normalized curated fields from standard Windows APIs (Surface honours these).
    $secureBoot = try { if (Confirm-SecureBootUEFI) { "Enabled" } else { "Disabled" } } catch { "NA" }
    $tpm = try { $tpmInfo = Get-Tpm -ErrorAction Stop; if ($tpmInfo.TpmPresent) { "Present/Enabled=$($tpmInfo.TpmEnabled)" } else { "NotPresent" } } catch { "NA" }

    $curated = @{
        AdminPasswordSet = "NA"
        SecureBoot       = $secureBoot
        Virtualization   = "NA"
        VtForDirectIo    = "NA"
        Tpm              = $tpm
        WakeOnLAN        = "NA"
        PxeBoot          = "NA"
        UsbBoot          = "NA"
        BootMode         = "NA"
    }

    [pscustomobject]@{
        Curated     = $curated
        AllSettings = $allSettings
    }
}

