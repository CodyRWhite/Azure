function Get-LinuxOsRelease {
    <#
    .SYNOPSIS
        Parses /etc/os-release into an object describing the running distribution.

    .DESCRIPTION
        /etc/os-release is the one distribution-identification interface that every
        modern Linux distribution implements (it is part of the systemd/freedesktop
        specification), which makes it the correct thing to branch on rather than
        probing for /etc/debian_version, /etc/redhat-release and friends.

        The file is a set of KEY=VALUE lines whose values may be single- or
        double-quoted and may contain "=" characters, so the split is deliberately
        limited to the first separator.

        The returned object exposes the fields the collectors need plus a derived
        PackageFamily, which is what Get-LinuxPackage and the security collector
        dispatch on:

            Debian  - Ubuntu, Debian and derivatives      (dpkg / apt)
            RedHat  - Rocky, Oracle, RHEL, CentOS, Fedora (rpm / dnf)
            SUSE    - openSUSE, SLES                      (rpm / zypper)
            Unknown - anything else; package inventory is skipped

        ID_LIKE is consulted as well as ID, so a derivative that is not named
        explicitly (for example Linux Mint, which is ID=linuxmint ID_LIKE=ubuntu)
        still resolves to the right family.

    .EXAMPLE
        $OsRelease = Get-LinuxOsRelease
        if ($OsRelease.PackageFamily -eq "Debian") { ... }

    .OUTPUTS
        System.Management.Automation.PSCustomObject with the properties Id, IdLike,
        Name, PrettyName, Version, VersionId, VersionCodename, PackageFamily and
        SupportEndDate.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter()]
        [string]
        $Path = "/etc/os-release"
    )

    $Fields = @{}
    try {
        if (Test-Path -LiteralPath $Path) {
            foreach ($Line in (Get-Content -LiteralPath $Path -ErrorAction Stop)) {
                $Trimmed = "$Line".Trim()
                if ([string]::IsNullOrWhiteSpace($Trimmed) -or $Trimmed.StartsWith("#")) { continue }

                # Split on the FIRST "=" only - values such as
                # HOME_URL="https://example.com/?a=b" legitimately contain more.
                $SeparatorIndex = $Trimmed.IndexOf("=")
                if ($SeparatorIndex -lt 1) { continue }

                $Key = $Trimmed.Substring(0, $SeparatorIndex).Trim()
                $Value = $Trimmed.Substring($SeparatorIndex + 1).Trim().Trim('"', "'")
                $Fields[$Key] = $Value
            }
        }
    }
    catch {
        Write-Verbose -Message "Get-LinuxOsRelease: could not read '$Path': $($_.Exception.Message)"
    }

    $DistributionId = "$($Fields['ID'])".ToLowerInvariant()
    $DistributionIdLike = "$($Fields['ID_LIKE'])".ToLowerInvariant()
    $FamilySignature = "$DistributionId $DistributionIdLike"

    $PackageFamily = switch -Wildcard ($FamilySignature) {
        "*debian*" { "Debian"; break }
        "*ubuntu*" { "Debian"; break }
        "*rhel*" { "RedHat"; break }
        "*fedora*" { "RedHat"; break }
        "*centos*" { "RedHat"; break }
        "*rocky*" { "RedHat"; break }
        "*almalinux*" { "RedHat"; break }
        "*ol*" { "RedHat"; break }          # Oracle Linux reports ID=ol
        "*suse*" { "SUSE"; break }
        "*sles*" { "SUSE"; break }
        default { "Unknown" }
    }

    [pscustomobject]@{
        Id              = $DistributionId
        IdLike          = $DistributionIdLike
        Name            = "$($Fields['NAME'])"
        PrettyName      = if ($Fields["PRETTY_NAME"]) { "$($Fields['PRETTY_NAME'])" } else { "$($Fields['NAME']) $($Fields['VERSION_ID'])".Trim() }
        Version         = "$($Fields['VERSION'])"
        VersionId       = "$($Fields['VERSION_ID'])"
        VersionCodename = "$($Fields['VERSION_CODENAME'])"
        PackageFamily   = $PackageFamily
        # SUPPORT_END is emitted by Ubuntu 22.04+ and a few others as YYYY-MM-DD.
        # It is the distribution's own EOL claim and feeds OSSupportStatus, which is
        # the Linux stand-in for the Windows OS lifecycle lookup.
        SupportEndDate  = "$($Fields['SUPPORT_END'])"
    }
}

