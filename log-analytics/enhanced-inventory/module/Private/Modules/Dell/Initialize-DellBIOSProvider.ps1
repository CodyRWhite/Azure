function Initialize-DellBIOSProvider {
    <#
    .SYNOPSIS
        Makes the DellBIOSProvider module ready for use, if it may.

    .DESCRIPTION
        Dell exposes BIOS / firmware attributes through the DellBIOSProvider PowerShell
        module (published by Dell Inc. on the PowerShell Gallery), which surfaces a
        "DellSmbios:" PSDrive. The Dell BIOS collector needs it. See Initialize-VendorModule:
        without -AllowVendorDownloads the module is only used when it is already installed.

        NOTE: DellBIOSProvider only loads meaningfully on Dell client hardware; the
        BIOS collector already gates this call behind a Dell manufacturer match.

    .PARAMETER AllowVendorDownloads
        Allow the installation or update from the PowerShell Gallery.

    .OUTPUTS
        System.Boolean - $true if DellBIOSProvider is installed, else $false.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    Initialize-VendorModule -Name "DellBIOSProvider" -Component "Initialize-DellBIOSProvider" -AllowVendorDownloads:$AllowVendorDownloads
}
