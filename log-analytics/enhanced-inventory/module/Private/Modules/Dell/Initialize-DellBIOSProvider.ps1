function Initialize-DellBIOSProvider {
    <#
    .SYNOPSIS
        Ensures the DellBIOSProvider module is installed and imported.

    .DESCRIPTION
        Dell exposes BIOS / firmware attributes through the DellBIOSProvider PowerShell
        module (published by Dell Inc. on the PowerShell Gallery), which surfaces a
        "DellSmbios:" PSDrive. This is the Dell counterpart to HPCMSL and is required by
        the Dell BIOS collector.

        Bootstraps NuGet + trusted PSGallery, installs/updates DellBIOSProvider, and
        imports it. Returns $true when the module is available, otherwise $false. Never
        calls Exit, so a missing module degrades gracefully.

        NOTE: DellBIOSProvider only loads meaningfully on Dell client hardware; the
        orchestrator already gates this call behind a Dell manufacturer match.

    .OUTPUTS
        System.Boolean - $true if DellBIOSProvider is importable, else $false.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    $RequiredModules = @("DellBIOSProvider")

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
        Write-Log -Message "Failed to prepare package prerequisites for DellBIOSProvider: $($_.Exception.Message)" -Severity Warning -Component "Initialize-DellBIOSProvider"
    }

    foreach ($Module in $RequiredModules) {
        Write-Log -Message "Checking for $Module module..." -Component "Initialize-DellBIOSProvider"

        $InstalledVersion = (Get-Module -ListAvailable -Name $Module | Sort-Object Version -Descending | Select-Object -First 1).Version
        $OnlineVersion = (Find-Module -Name $Module -ErrorAction SilentlyContinue).Version

        Write-Log -Message "Installed Version: $InstalledVersion /// Online Version: $OnlineVersion" -Component "Initialize-DellBIOSProvider"

        if ($OnlineVersion -and ($OnlineVersion -gt $InstalledVersion)) {
            try {
                Write-Log -Message "Installing/updating $Module module..." -Component "Initialize-DellBIOSProvider"
                Install-Module -Name $Module -Force -AllowClobber -Confirm:$false -ErrorAction Stop
            }
            catch {
                Write-Log -Message "Failed to install $Module : $($_.Exception.Message)" -Severity Warning -Component "Initialize-DellBIOSProvider"
            }
        }

        if (-not (Get-Module -Name $Module)) {
            try {
                Import-Module -Name $Module -Force -ErrorAction Stop
            }
            catch {
                Write-Log -Message "Failed to import $Module : $($_.Exception.Message)" -Severity Warning -Component "Initialize-DellBIOSProvider"
            }
        }
    }

    foreach ($Module in $RequiredModules) {
        if (-not (Get-Module -Name $Module -ListAvailable)) {
            Write-Log -Message "$Module is not available; Dell BIOS inventory cannot run." -Severity Warning -Component "Initialize-DellBIOSProvider"
            return $false
        }
    }

    return $true
}

