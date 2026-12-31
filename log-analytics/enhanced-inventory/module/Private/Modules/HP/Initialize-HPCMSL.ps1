function Initialize-HPCMSL {
    <#
    .SYNOPSIS
        Ensures the HP Client Management Script Library (HPCMSL) is installed and imported.

    .DESCRIPTION
        Bootstraps the prerequisites (NuGet provider, trusted PSGallery) and installs
        or updates the HPCMSL module, then imports it. HPCMSL is required by the HP
        dock collector (Get-DockInventory / Get-HPDockUpdateDetails).

        Returns $true when HPCMSL is available for use, otherwise $false. The function
        never calls Exit, so a missing module degrades gracefully instead of killing
        the host/agent process.

    .OUTPUTS
        System.Boolean - $true if HPCMSL is importable, else $false.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $RequiredModules = @("HPCMSL")

    try {
        # Force TLS 1.2 for gallery/provider downloads.
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

        # Test with -ListAvailable: querying "-Name NuGet" directly triggers the OneGet
        # bootstrap *prompt* when the provider is absent (a ShouldContinue, not an error,
        # so -ErrorAction SilentlyContinue does NOT suppress it -- this is what blocks a
        # headless run). -ListAvailable only enumerates and never prompts.
        $nuGetProvider = Get-PackageProvider -ListAvailable -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq "NuGet" -and $_.Version -ge [version]"2.8.5.201" }
        if (-not $nuGetProvider) {
            # -Force downloads the provider non-interactively (no bootstrap prompt).
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Confirm:$false -ErrorAction Stop | Out-Null
        }
        Import-PackageProvider -Name NuGet -Force -ErrorAction SilentlyContinue | Out-Null

        # Ensure PSGallery is trusted to avoid install-time prompts.
        if (Get-PSRepository -Name "PSGallery" -ErrorAction SilentlyContinue) {
            Set-PSRepository -Name "PSGallery" -InstallationPolicy Trusted -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-Log -Message "Failed to prepare package prerequisites for HPCMSL: $($_.Exception.Message)" -Severity Warning -Component "Initialize-HPCMSL"
    }

    foreach ($Module in $RequiredModules) {
        Write-Log -Message "Checking for $Module module..." -Component "Initialize-HPCMSL"

        $InstalledVersion = (Get-Module -ListAvailable -Name $Module | Sort-Object Version -Descending | Select-Object -First 1).Version
        # Online lookup requires connectivity; tolerate offline (keep installed version).
        $OnlineVersion = (Find-Module -Name $Module -ErrorAction SilentlyContinue).Version

        Write-Log -Message "Installed Version: $InstalledVersion /// Online Version: $OnlineVersion" -Component "Initialize-HPCMSL"

        if ($OnlineVersion -and ($OnlineVersion -gt $InstalledVersion)) {
            try {
                Write-Log -Message "Installing/updating $Module module..." -Component "Initialize-HPCMSL"
                Install-Module -Name $Module -Force -AllowClobber -Confirm:$false -ErrorAction Stop
            }
            catch {
                Write-Log -Message "Failed to install $Module : $($_.Exception.Message)" -Severity Warning -Component "Initialize-HPCMSL"
            }
        }

        if (-not (Get-Module -Name $Module)) {
            try {
                Import-Module -Name $Module -Force -ErrorAction Stop
            }
            catch {
                Write-Log -Message "Failed to import $Module : $($_.Exception.Message)" -Severity Warning -Component "Initialize-HPCMSL"
            }
        }
    }

    # Report readiness: every required module must be importable.
    foreach ($Module in $RequiredModules) {
        if (-not (Get-Module -Name $Module -ListAvailable)) {
            Write-Log -Message "$Module is not available; HP dock inventory cannot run." -Severity Warning -Component "Initialize-HPCMSL"
            return $false
        }
    }

    return $true
}

