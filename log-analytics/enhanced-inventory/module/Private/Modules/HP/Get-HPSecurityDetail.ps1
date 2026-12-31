function Get-HPSecurityDetail {
    <#
    .SYNOPSIS
        HP-specific security enrichment: Secure Platform Management (SPM) and Sure
        Recover settings.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-PlatformSecurityInventory on HP hardware.
        Reads HP_BIOSSetting (ROOT\HP\InstrumentedBIOS) and returns the HP Secure Platform
        and HP Sure Recover settings as two nested name/value collections. Key material is
        truncated to the trailing 15 characters.

        Returns $null on non-HP hardware or when the HP BIOS provider is absent. This
        combines the HP Secure Platform and Sure Recover settings into
        the single PlatformSecurityInventory table.

    .OUTPUTS
        PSCustomObject { SecurePlatform = @({Name,Value}), SureRecover = @({Name,Value}) }
        or $null.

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

    # Build a nested name/value list from a filtered set of HP_BIOSSetting objects.
    function ConvertTo-SettingList {
        param(
            [Parameter(Mandatory = $true)]
            $Settings,

            [Parameter()]
            [switch]$TruncateKeys
        )
        $list = [System.Collections.ArrayList]::new()
        foreach ($setting in ($Settings | Where-Object { $_.Name -notmatch "Set Once" })) {
            $value = if ($setting.CurrentValue) { $setting.CurrentValue } else { $setting.Value }
            if ($TruncateKeys -and $setting.Name -match "Key" -and "$value".Length -gt 15) {
                $value = "$value".Substring("$value".Length - 15, 15)
            }
            [void]$list.Add([pscustomobject]@{ "Name" = $setting.Name; "Value" = $value })
        }
        return $list
    }

    $securePlatform = ConvertTo-SettingList -Settings ($biosSettings | Where-Object { $_.Path -match "Secure Platform" }) -TruncateKeys
    $sureRecover = ConvertTo-SettingList -Settings ($biosSettings | Where-Object { $_.Path -match "HP Sure Recover" })

    if ($securePlatform.Count -eq 0 -and $sureRecover.Count -eq 0) {
        return $null
    }

    [pscustomobject]@{
        SecurePlatform = $securePlatform
        SureRecover    = $sureRecover
    }
}

