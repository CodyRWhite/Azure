function Initialize-HPCMSL {
    <#
    .SYNOPSIS
        Makes the HP Client Management Script Library (HPCMSL) ready for use, if it may.

    .DESCRIPTION
        HPCMSL is used by the HP dock check (Get-HPDockDetail / Get-HPDockUpdateDetails). See
        Initialize-VendorModule: without -AllowVendorDownloads the module is only used when it is
        already installed.

    .PARAMETER AllowVendorDownloads
        Allow the installation or update from the PowerShell Gallery.

    .OUTPUTS
        System.Boolean - $true if HPCMSL is installed, else $false.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    Initialize-VendorModule -Name "HPCMSL" -Component "Initialize-HPCMSL" -AllowVendorDownloads:$AllowVendorDownloads
}
