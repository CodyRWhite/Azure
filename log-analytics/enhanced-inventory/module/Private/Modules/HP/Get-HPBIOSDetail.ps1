function Get-HPBIOSDetail {
    <#
    .SYNOPSIS
        HP BIOS enrichment: a normalized curated set plus the full HP BIOS settings table.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-BIOSSettingInventory on HP hardware.
        Reads HP_BIOSSetting (ROOT\HP\InstrumentedBIOS) and returns:
          * Curated     - a hashtable of normalized cross-vendor fields (admin password,
                          Secure Boot, virtualization, TPM, wake-on-LAN, PXE/USB boot,
                          boot mode) so the shared table has consistent columns, and
          * AllSettings - the complete Name/Value list for ad-hoc reporting.

        Returns $null when the HP BIOS provider is absent. No external module required.

    .OUTPUTS
        PSCustomObject { Curated = @{...}, AllSettings = @({Name,Value}) } or $null.

    .NOTES
        Original HP logic : Gary Blok | HP Inc | @gwblok | GARYTOWN.COM
        Helper author     : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $biosSettings = Get-CimInstance -Namespace "ROOT\HP\InstrumentedBIOS" -ClassName "HP_BIOSSetting" -ErrorAction SilentlyContinue
    if (-not $biosSettings) {
        return $null
    }

    # Resolve one setting's value by name (CurrentValue preferred, else Value).
    function Resolve-HPSetting {
        param(
            [Parameter(Mandatory = $true)] $Settings,
            [Parameter(Mandatory = $true)] [string]$Name,
            [ValidateSet("CurrentValue", "Value")] [string]$Property = "CurrentValue",
            [string]$Default = "NA"
        )
        $setting = $Settings | Where-Object -Property Name -EQ $Name | Select-Object -First 1
        if (-not $setting) { return $Default }
        $resolved = $setting.$Property
        if ([string]::IsNullOrEmpty([string]$resolved)) { return $Default }
        return $resolved
    }

    # Admin/setup password via the IsSet flag.
    $setupPassword = $biosSettings | Where-Object -Property Name -EQ "Setup Password" | Select-Object -First 1
    $adminPasswordSet = if ($setupPassword) { "$($setupPassword.IsSet -eq 1)" } else { "NA" }

    # Virtualization differs by CPU vendor (Intel VTx vs AMD SVM).
    $virtualization = Resolve-HPSetting -Settings $biosSettings -Name "Virtualization Technology (VTx)" -Default ""
    if (-not $virtualization) { $virtualization = Resolve-HPSetting -Settings $biosSettings -Name "SVM CPU Virtualization" }

    $curated = @{
        AdminPasswordSet = $adminPasswordSet
        SecureBoot       = Resolve-HPSetting -Settings $biosSettings -Name "Secure Boot"
        Virtualization   = $virtualization
        VtForDirectIo    = Resolve-HPSetting -Settings $biosSettings -Name "Virtualization Technology for Directed I/O (VTd)"
        Tpm              = Resolve-HPSetting -Settings $biosSettings -Name "TPM State"
        WakeOnLAN        = Resolve-HPSetting -Settings $biosSettings -Name "Wake on LAN"
        PxeBoot          = Resolve-HPSetting -Settings $biosSettings -Name "Network (PXE) Boot"
        UsbBoot          = Resolve-HPSetting -Settings $biosSettings -Name "USB Storage Boot"
        BootMode         = Resolve-HPSetting -Settings $biosSettings -Name "UEFI Boot Options"
    }

    # Full table: every HP setting as Name/Value.
    $allSettings = [System.Collections.ArrayList]::new()
    foreach ($setting in $biosSettings) {
        $value = if (-not [string]::IsNullOrEmpty([string]$setting.CurrentValue)) { $setting.CurrentValue } else { $setting.Value }
        [void]$allSettings.Add([pscustomobject]@{ "Name" = $setting.Name; "Value" = "$value" })
    }

    [pscustomobject]@{
        Curated     = $curated
        AllSettings = $allSettings
    }
}

