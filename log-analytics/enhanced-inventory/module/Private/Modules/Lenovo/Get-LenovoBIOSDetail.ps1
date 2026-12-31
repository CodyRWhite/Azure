function Get-LenovoBIOSDetail {
    <#
    .SYNOPSIS
        Lenovo BIOS enrichment: a normalized curated set plus the full Lenovo BIOS table.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-BIOSSettingInventory on Lenovo hardware.
        Reads Lenovo_BiosSetting (root\wmi), parses each "CurrentSetting" ("Name,Value"),
        and returns:
          * Curated     - normalized cross-vendor fields (same keys as the HP/Dell
                          helpers) so the shared table has consistent columns, and
          * AllSettings - the complete Name/Value list.
        Admin-password state comes from Lenovo_BiosPasswordSettings when available.

        Returns $null when the Lenovo_BiosSetting provider is absent. No module required.

    .OUTPUTS
        PSCustomObject { Curated = @{...}, AllSettings = @({Name,Value}) } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $lenovoSettings = Get-CimInstance -Namespace "root\wmi" -ClassName "Lenovo_BiosSetting" -ErrorAction SilentlyContinue
    if (-not $lenovoSettings) {
        return $null
    }

    # Parse Lenovo "Name,Value[;options]" entries into a Name/Value list.
    $allSettings = [System.Collections.ArrayList]::new()
    foreach ($lenovoSetting in $lenovoSettings) {
        $currentSetting = "$($lenovoSetting.CurrentSetting)"
        if ([string]::IsNullOrWhiteSpace($currentSetting)) { continue }
        $separatorIndex = $currentSetting.IndexOf(",")
        if ($separatorIndex -lt 0) { continue }
        $settingName = $currentSetting.Substring(0, $separatorIndex).Trim()
        $settingValue = $currentSetting.Substring($separatorIndex + 1)
        $semicolonIndex = $settingValue.IndexOf(";")
        if ($semicolonIndex -ge 0) { $settingValue = $settingValue.Substring(0, $semicolonIndex) }
        [void]$allSettings.Add([pscustomobject]@{ "Name" = $settingName; "Value" = $settingValue.Trim() })
    }
    if ($allSettings.Count -eq 0) { return $null }

    function Resolve-LenovoValue {
        param(
            [Parameter(Mandatory = $true)] $Settings,
            [Parameter(Mandatory = $true)] [string[]]$CandidateNames
        )
        foreach ($candidateName in $CandidateNames) {
            $match = $Settings | Where-Object { $_.Name -eq $candidateName } | Select-Object -First 1
            if ($match) { return "$($match.Value)" }
        }
        return "NA"
    }

    # Admin password state (bit 2 of PasswordState).
    $adminPasswordSet = "NA"
    $passwordSettings = Get-CimInstance -Namespace "root\wmi" -ClassName "Lenovo_BiosPasswordSettings" -ErrorAction SilentlyContinue
    if ($passwordSettings) {
        $passwordState = [int]($passwordSettings.PasswordState | Select-Object -First 1)
        $adminPasswordSet = if (($passwordState -band 2) -eq 2) { "True" } else { "False" }
    }

    $curated = @{
        AdminPasswordSet = $adminPasswordSet
        SecureBoot       = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("SecureBoot")
        Virtualization   = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("VirtualizationTechnology", "IntelVirtualizationTechnology")
        VtForDirectIo    = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("VTdFeature", "VtdFeature")
        Tpm              = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("SecurityChip", "TCG Security Feature")
        WakeOnLAN        = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("WakeOnLAN")
        PxeBoot          = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("PXEIPV4NetworkStack", "NetworkBoot", "PXEBootAgent")
        UsbBoot          = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("USBBoot")
        BootMode         = Resolve-LenovoValue -Settings $allSettings -CandidateNames @("BootMode", "UEFILegacyBoot")
    }

    [pscustomobject]@{
        Curated     = $curated
        AllSettings = $allSettings
    }
}

