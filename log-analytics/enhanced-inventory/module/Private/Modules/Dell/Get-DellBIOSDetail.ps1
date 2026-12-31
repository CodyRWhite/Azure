function Get-DellBIOSDetail {
    <#
    .SYNOPSIS
        Dell BIOS enrichment: a normalized curated set plus the full Dell BIOS table.

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-BIOSSettingInventory on Dell hardware.
        Uses DellBIOSProvider when it is installed, or installs it with -AllowVendorDownloads
        (Initialize-DellBIOSProvider), reads every
        attribute from the "DellSmbios:" PSDrive, and returns:
          * Curated     - normalized cross-vendor fields (same keys as the HP/Lenovo
                          helpers) so the shared table has consistent columns, and
          * AllSettings - the complete Category/Attribute/Value list.

        Returns $null when DellBIOSProvider is unavailable or the DellSmbios drive is
        absent (non-Dell hardware).

    .PARAMETER AllowVendorDownloads
        Allow the installation or update of DellBIOSProvider from the PowerShell Gallery.

    .OUTPUTS
        PSCustomObject { Curated = @{...}, AllSettings = @({Name,Value}) } or $null.

    .NOTES
        Author : Enhanced Inventory contributors. Requires DellBIOSProvider.
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    if (-not (Initialize-DellBIOSProvider -AllowVendorDownloads:$AllowVendorDownloads)) {
        return $null
    }
    if (-not (Test-Path -Path "DellSmbios:\" -ErrorAction SilentlyContinue)) {
        return $null
    }

    # Flatten every attribute into Name/Value (Category\Attribute).
    $allSettings = [System.Collections.ArrayList]::new()
    try {
        foreach ($category in (Get-ChildItem -Path "DellSmbios:\" -ErrorAction Stop)) {
            foreach ($attribute in (Get-ChildItem -Path "DellSmbios:\$($category.Category)" -ErrorAction SilentlyContinue)) {
                [void]$allSettings.Add([pscustomobject]@{
                        "Name"  = "$($category.Category)\$($attribute.Attribute)"
                        "Value" = "$($attribute.CurrentValue)"
                    })
            }
        }
    }
    catch {
        return $null
    }
    if ($allSettings.Count -eq 0) { return $null }

    # Resolve a curated value by attribute name (matches on the trailing attribute).
    function Resolve-DellValue {
        param(
            [Parameter(Mandatory = $true)] $Settings,
            [Parameter(Mandatory = $true)] [string[]]$CandidateNames
        )
        foreach ($candidateName in $CandidateNames) {
            $match = $Settings | Where-Object { $_.Name -match "\\$candidateName$" -or $_.Name -eq $candidateName } | Select-Object -First 1
            if ($match) { return "$($match.Value)" }
        }
        return "NA"
    }

    $curated = @{
        AdminPasswordSet = Resolve-DellValue -Settings $allSettings -CandidateNames @("IsAdminPasswordSet", "AdminPassword")
        SecureBoot       = Resolve-DellValue -Settings $allSettings -CandidateNames @("SecureBoot")
        Virtualization   = Resolve-DellValue -Settings $allSettings -CandidateNames @("Virtualization", "VirtualizationTechnology")
        VtForDirectIo    = Resolve-DellValue -Settings $allSettings -CandidateNames @("VtForDirectIo")
        Tpm              = Resolve-DellValue -Settings $allSettings -CandidateNames @("TpmSecurity")
        WakeOnLAN        = Resolve-DellValue -Settings $allSettings -CandidateNames @("WakeOnLan")
        PxeBoot          = Resolve-DellValue -Settings $allSettings -CandidateNames @("UefiNwStack", "UefiNetworkStack", "IntegratedNic")
        UsbBoot          = Resolve-DellValue -Settings $allSettings -CandidateNames @("UsbBoot", "UefiBootPathSecurity")
        BootMode         = Resolve-DellValue -Settings $allSettings -CandidateNames @("BootList", "BootMode")
    }

    [pscustomobject]@{
        Curated     = $curated
        AllSettings = $allSettings
    }
}

