function Get-LinuxAppInventory {
    <#
    .SYNOPSIS
        Projects the installed Linux packages onto the shared AppInventory schema.

    .DESCRIPTION
        The Linux implementation behind Get-AppInventory's platform dispatch.
        Get-LinuxPackage does the collection; this function is the projection onto
        the exact property names and order of the Windows AppInventory record, so
        both platforms feed one Log Analytics stream.

        Column mapping:
            AppName              package name
            AppVersion           package version (RPM includes the release)
            AppInstallDate       RPM install time as yyyyMMdd; empty for dpkg,
                                 which records no install date at all
            AppPublisher         maintainer (dpkg) or vendor (rpm)
            AppType              deb | rpm | snap | flatpak - the Linux counterpart
                                 of the Windows Win32/UWP discriminator
            AppUninstallString   the command that would remove the package, matching
                                 how the Windows record carries the uninstall string
            AppUninstallRegPath  reused to carry the package architecture, which has
                                 no other home in the schema and matters for
                                 distinguishing multi-arch installs (x86_64 vs i686
                                 of the same package co-exist on RPM systems)

    .PARAMETER ManagedDeviceName
        Arc resource name or Azure VM name.

    .PARAMETER ManagedDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceJoinDate
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER AzureADTenantID
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER ComputerName
        Resolved host name, supplied by the orchestrator.

    .EXAMPLE
        Get-LinuxAppInventory @ManagedDeviceInfo

    .OUTPUTS
        System.Collections.Generic.List[PSObject], one record per package.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()] [string] $ManagedDeviceName,
        [Parameter()] [string] $ManagedDeviceID,
        [Parameter()] [string] $AzureADDeviceID,
        [Parameter()] [string] $AzureADDeviceJoinDate,
        [Parameter()] [string] $AzureADTenantID,
        [Parameter()] [string] $ComputerName
    )

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        $ComputerName = try { "$(Get-Content -LiteralPath '/proc/sys/kernel/hostname' -Raw -ErrorAction Stop)".Trim() }
        catch { [System.Environment]::MachineName }
    }

    $OsRelease = Get-LinuxOsRelease
    $Packages = Get-LinuxPackage -OsRelease $OsRelease

    # The uninstall command depends on the package manager, not on the package.
    $RemoveCommandPrefix = switch ($OsRelease.PackageFamily) {
        "Debian" { "apt-get remove -y" }
        "RedHat" { "dnf remove -y" }
        "SUSE" { "zypper remove -y" }
        default { "" }
    }

    $AppInventory = [System.Collections.Generic.List[PSObject]]::new()
    # Null-filtered for the same reason as the service collector: @($null) is an
    # array of one null, which would otherwise become a row of empty columns.
    foreach ($Package in @($Packages | Where-Object { $null -ne $_ })) {
        $UninstallString = switch ($Package.PackageType) {
            "snap" { "snap remove $($Package.Name)" }
            "flatpak" { "flatpak uninstall -y $($Package.Name)" }
            default { if ($RemoveCommandPrefix) { "$RemoveCommandPrefix $($Package.Name)" } else { "" } }
        }

        $AppInventory.Add([pscustomobject]@{
                "ComputerName"        = "$ComputerName"
                "ManagedDeviceName"   = "$ManagedDeviceName"
                "ManagedDeviceID"     = "$ManagedDeviceID"
                "AzureADDeviceID"     = "$AzureADDeviceID"
                "AppName"             = $Package.Name
                "AppVersion"          = $Package.Version
                "AppInstallDate"      = $Package.InstallDate
                "AppPublisher"        = $Package.Publisher
                "AppType"             = $Package.PackageType
                "AppUninstallString"  = $UninstallString
                "AppUninstallRegPath" = $Package.Architecture
            })
    }

    return $AppInventory
}

