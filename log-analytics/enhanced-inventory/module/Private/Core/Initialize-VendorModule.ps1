function Initialize-VendorModule {
    <#
    .SYNOPSIS
        Imports a hardware vendor's PowerShell module, and installs it only when that is allowed.

    .DESCRIPTION
        Shared by Initialize-HPCMSL and Initialize-DellBIOSProvider.

        Without -AllowVendorDownloads nothing is downloaded and the PowerShell Gallery is not
        contacted: the module is used when it is already installed. When it isn't, a log line and a
        note in CollectionMetadata say why there is no data.

        With -AllowVendorDownloads the module is installed or updated from the PowerShell Gallery,
        and the NuGet provider with it when that is missing. The trust setting of the gallery is
        never changed: -Force on Install-Module answers the question about an untrusted source for
        this one installation.

        Never calls Exit and never throws, so a missing module cannot stop the run.

    .PARAMETER Name
        Name of the module.

    .PARAMETER Component
        Component label for the log.

    .PARAMETER AllowVendorDownloads
        Allow the installation or update from the PowerShell Gallery.

    .OUTPUTS
        System.Boolean - $true when the module is installed, else $false.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $Name,

        [Parameter(Mandatory = $true)]
        [string]
        $Component,

        [Parameter()]
        [switch]
        $AllowVendorDownloads
    )

    $InstalledVersion = (Get-Module -ListAvailable -Name $Name | Sort-Object Version -Descending | Select-Object -First 1).Version

    if ($AllowVendorDownloads) {
        try {
            # Force TLS 1.2 for gallery/provider downloads.
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

            # Test with -ListAvailable: querying "-Name NuGet" directly triggers the OneGet
            # bootstrap *prompt* when the provider is absent (a ShouldContinue, not an error,
            # so -ErrorAction SilentlyContinue does NOT suppress it -- this is what blocks a
            # headless run). -ListAvailable only enumerates and never prompts.
            $NuGetProvider = Get-PackageProvider -ListAvailable -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq "NuGet" -and $_.Version -ge [version]"2.8.5.201" }
            if (-not $NuGetProvider) {
                # -Force downloads the provider non-interactively (no bootstrap prompt).
                Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Confirm:$false -ErrorAction Stop | Out-Null
            }
            Import-PackageProvider -Name NuGet -Force -ErrorAction SilentlyContinue | Out-Null

            # Online lookup requires connectivity; tolerate offline (keep installed version).
            $OnlineVersion = (Find-Module -Name $Name -Repository "PSGallery" -ErrorAction SilentlyContinue).Version
            Write-Log -Message "$Name installed version: $InstalledVersion /// online version: $OnlineVersion" -Component $Component

            if ($OnlineVersion -and ($OnlineVersion -gt $InstalledVersion)) {
                Write-Log -Message "Installing/updating $Name from the PowerShell Gallery." -Component $Component
                Install-Module -Name $Name -Repository "PSGallery" -Force -AllowClobber -Confirm:$false -ErrorAction Stop
            }
        }
        catch {
            Write-Log -Message "Failed to install or update $Name : $($_.Exception.Message)" -Severity Warning -Component $Component
        }
    }
    elseif (-not $InstalledVersion) {
        Set-CollectorNote -Message "$Name is not installed, and vendor downloads are not allowed (-AllowVendorDownloads)." -Component $Component
        return $false
    }

    if (-not (Get-Module -Name $Name)) {
        try {
            Import-Module -Name $Name -Force -ErrorAction Stop
        }
        catch {
            Write-Log -Message "Failed to import $Name : $($_.Exception.Message)" -Severity Warning -Component $Component
        }
    }

    if (-not (Get-Module -Name $Name -ListAvailable)) {
        Write-Log -Message "$Name is not available." -Severity Warning -Component $Component
        return $false
    }
    return $true
}
