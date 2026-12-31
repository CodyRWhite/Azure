function Get-LenovoSecurityDetail {
    <#
    .SYNOPSIS
        Lenovo-specific security enrichment from the Lenovo_BiosSetting WMI provider.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-PlatformSecurityInventory on Lenovo
        hardware. Reads Lenovo_BiosSetting (root\wmi), parses each "CurrentSetting"
        ("Name,Value"), and returns the security-relevant settings as a nested name/value
        collection (TPM/security chip, Secure Boot, password, physical presence, etc.).

        Returns $null when the Lenovo_BiosSetting provider is absent (non-Lenovo, VM,
        or server). No external module is required.

    .OUTPUTS
        PSCustomObject { Security = @({Name,Value}) } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $lenovoSettings = Get-CimInstance -Namespace "root\wmi" -ClassName "Lenovo_BiosSetting" -ErrorAction SilentlyContinue
    if (-not $lenovoSettings) {
        return $null
    }

    # Setting names that relate to platform security.
    $securityPattern = "Security|TPM|TCG|SecureBoot|Password|PhysicalPresence|Tcg|Encryption|Fingerprint|Smm|Intel.*TXT|TrustedExecution|BootOrderLock|Wmi"

    $securityList = [System.Collections.ArrayList]::new()
    foreach ($lenovoSetting in $lenovoSettings) {
        $currentSetting = "$($lenovoSetting.CurrentSetting)"
        if ([string]::IsNullOrWhiteSpace($currentSetting)) { continue }

        $separatorIndex = $currentSetting.IndexOf(",")
        if ($separatorIndex -lt 0) { continue }

        $settingName = $currentSetting.Substring(0, $separatorIndex).Trim()
        if ($settingName -notmatch $securityPattern) { continue }

        $settingValue = $currentSetting.Substring($separatorIndex + 1)
        $semicolonIndex = $settingValue.IndexOf(";")
        if ($semicolonIndex -ge 0) { $settingValue = $settingValue.Substring(0, $semicolonIndex) }

        [void]$securityList.Add([pscustomobject]@{
                "Name"  = $settingName
                "Value" = $settingValue.Trim()
            })
    }

    if ($securityList.Count -eq 0) {
        return $null
    }

    [pscustomobject]@{
        Security = $securityList
    }
}

