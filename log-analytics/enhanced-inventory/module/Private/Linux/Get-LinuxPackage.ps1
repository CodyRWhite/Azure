function Get-LinuxPackage {
    <#
    .SYNOPSIS
        Enumerates installed Linux packages across the distribution package manager
        plus snap and flatpak.

    .DESCRIPTION
        The Linux equivalent of Get-InstalledApplications (which reads the Windows
        uninstall registry hives). Dispatches on the PackageFamily resolved from
        /etc/os-release:

            Debian  dpkg-query, filtered to Status "install ok installed" so that
                    removed-but-not-purged packages (config files still on disk) are
                    not reported as installed - dpkg keeps those records forever and
                    they would otherwise inflate the inventory considerably.
            RedHat  rpm -qa with a custom query format.
            SUSE    rpm -qa (zypper sits on top of the same rpm database).

        Snap and flatpak are enumerated additionally when present, since on Ubuntu
        a meaningful amount of software (including the Microsoft Defender and
        monitoring agents on some builds) is delivered that way and would otherwise
        be invisible.

        Field separator is US (0x1F) rather than a printable character because
        package descriptions and vendor strings routinely contain commas, pipes and
        tabs, all of which would corrupt a naive split.

    .PARAMETER OsRelease
        The Get-LinuxOsRelease result. Passed in by the caller so a single run does
        not re-read and re-parse /etc/os-release once per collector.

    .EXAMPLE
        $Packages = Get-LinuxPackage -OsRelease (Get-LinuxOsRelease)

    .OUTPUTS
        System.Management.Automation.PSCustomObject[] with the properties Name,
        Version, Publisher, InstallDate, PackageType and Architecture. Property
        names line up with the AppInventory schema so Get-LinuxAppInventory is a
        straight projection.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param (
        [Parameter()]
        [psobject]
        $OsRelease
    )

    if ($null -eq $OsRelease) { $OsRelease = Get-LinuxOsRelease }

    $Packages = [System.Collections.Generic.List[PSObject]]::new()
    $FieldSeparator = [char]0x1F

    switch ($OsRelease.PackageFamily) {
        "Debian" {
            # ${db:Status-Abbrev} is not used: the full Status field is unambiguous
            # and "ii" abbreviations vary between dpkg versions.
            $QueryFormat = '${Package}' + $FieldSeparator + '${Version}' + $FieldSeparator +
                '${Maintainer}' + $FieldSeparator + '${Architecture}' + $FieldSeparator + '${Status}\n'
            $DpkgOutput = Invoke-NativeCommand -FilePath "dpkg-query" `
                -ArgumentList @("-W", "-f=$QueryFormat") -TimeoutSeconds 60 -AsLines

            foreach ($Line in @($DpkgOutput)) {
                $Parts = $Line -split $FieldSeparator
                if ($Parts.Count -lt 5) { continue }
                if ($Parts[4].Trim() -ne "install ok installed") { continue }

                $Packages.Add([pscustomobject]@{
                        Name         = $Parts[0].Trim()
                        Version      = $Parts[1].Trim()
                        Publisher    = $Parts[2].Trim()
                        InstallDate  = ""     # dpkg does not record an install date
                        PackageType  = "deb"
                        Architecture = $Parts[3].Trim()
                    })
            }
        }

        { $_ -in @("RedHat", "SUSE") } {
            # %{INSTALLTIME:date} is locale-dependent; the raw epoch is parsed here
            # instead so the result is stable regardless of the host locale.
            $QueryFormat = '%{NAME}' + $FieldSeparator + '%{VERSION}-%{RELEASE}' + $FieldSeparator +
                '%{VENDOR}' + $FieldSeparator + '%{ARCH}' + $FieldSeparator + '%{INSTALLTIME}\n'
            $RpmOutput = Invoke-NativeCommand -FilePath "rpm" `
                -ArgumentList @("-qa", "--qf", $QueryFormat) -TimeoutSeconds 60 -AsLines

            foreach ($Line in @($RpmOutput)) {
                $Parts = $Line -split $FieldSeparator
                if ($Parts.Count -lt 5) { continue }

                $InstallDate = ""
                $InstallEpoch = $Parts[4].Trim() -as [long]
                if ($InstallEpoch) {
                    try {
                        $InstallDate = [System.DateTimeOffset]::FromUnixTimeSeconds($InstallEpoch).UtcDateTime.ToString("yyyyMMdd")
                    }
                    catch { $InstallDate = "" }
                }

                $Packages.Add([pscustomobject]@{
                        Name         = $Parts[0].Trim()
                        Version      = $Parts[1].Trim()
                        Publisher    = $Parts[2].Trim()
                        InstallDate  = $InstallDate
                        PackageType  = "rpm"
                        Architecture = $Parts[3].Trim()
                    })
            }
        }

        default {
            Write-Verbose -Message "Get-LinuxPackage: unrecognised package family '$($OsRelease.PackageFamily)' - skipping native packages."
        }
    }

    # --- snap ------------------------------------------------------------------
    # "snap list" has no machine-readable output mode, so the fixed-width table is
    # parsed: Name Version Rev Tracking Publisher Notes. The header row is dropped.
    $SnapOutput = Invoke-NativeCommand -FilePath "snap" -ArgumentList @("list") -TimeoutSeconds 30 -AsLines
    foreach ($Line in @($SnapOutput)) {
        $Parts = $Line -split "\s+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($Parts.Count -lt 2 -or $Parts[0] -eq "Name") { continue }

        $Packages.Add([pscustomobject]@{
                Name         = $Parts[0]
                Version      = $Parts[1]
                Publisher    = if ($Parts.Count -ge 5) { $Parts[4] } else { "" }
                InstallDate  = ""
                PackageType  = "snap"
                Architecture = ""
            })
    }

    # --- flatpak ---------------------------------------------------------------
    $FlatpakOutput = Invoke-NativeCommand -FilePath "flatpak" `
        -ArgumentList @("list", "--columns=application,version,origin,arch") -TimeoutSeconds 30 -AsLines
    foreach ($Line in @($FlatpakOutput)) {
        $Parts = $Line -split "`t"
        if ($Parts.Count -lt 1 -or [string]::IsNullOrWhiteSpace($Parts[0])) { continue }

        $Packages.Add([pscustomobject]@{
                Name         = $Parts[0].Trim()
                Version      = if ($Parts.Count -ge 2) { $Parts[1].Trim() } else { "" }
                Publisher    = if ($Parts.Count -ge 3) { $Parts[2].Trim() } else { "" }
                InstallDate  = ""
                PackageType  = "flatpak"
                Architecture = if ($Parts.Count -ge 4) { $Parts[3].Trim() } else { "" }
            })
    }

    return $Packages.ToArray()
}

