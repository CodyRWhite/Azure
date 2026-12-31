function Get-DellSecurityDetail {
    <#
    .SYNOPSIS
        Dell-specific security enrichment from the DellSmbios Security category.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-PlatformSecurityInventory on Dell
        hardware. Reads the Security category from the "DellSmbios:" PSDrive (exposed by
        DellBIOSProvider) and returns those attributes as a nested name/value collection.

        Returns $null when the DellSmbios drive is unavailable (DellBIOSProvider not
        loaded, or non-Dell hardware).

    .OUTPUTS
        PSCustomObject { Security = @({Name,Value}) } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
        Requires DellBIOSProvider (Initialize-DellBIOSProvider).
    #>
    [CmdletBinding()]
    param ()

    if (-not (Test-Path -Path "DellSmbios:\Security" -ErrorAction SilentlyContinue)) {
        return $null
    }

    $securityList = [System.Collections.ArrayList]::new()
    try {
        foreach ($attribute in (Get-ChildItem -Path "DellSmbios:\Security" -ErrorAction Stop)) {
            [void]$securityList.Add([pscustomobject]@{
                    "Name"  = $attribute.Attribute
                    "Value" = "$($attribute.CurrentValue)"
                })
        }
    }
    catch {
        return $null
    }

    if ($securityList.Count -eq 0) {
        return $null
    }

    [pscustomobject]@{
        Security = $securityList
    }
}

