function Get-AppInventory {
    <#
    .SYNOPSIS
        Collects installed applications - both Win32/MSI ("Add or Remove Programs")
        and UWP/Store (Appx/MSIX) packages - for the machine and current user.

    .DESCRIPTION
        Merges two application sources into one list:

            * Win32 / MSI applications from the uninstall registry hives
              (via Get-InstalledApplications), de-duplicated to the newest version
              of each DisplayName.
            * UWP / Microsoft Store / MSIX packages (via Get-AppxPackage). When the
              session is elevated, packages for all users are enumerated; otherwise
              only the current user's packages are returned. Framework and resource
              packages are excluded as they are not user-facing applications.

        Each record carries an AppType column ("Win32" or "UWP") and a best-effort
        AppInstallDate (yyyy-MM-dd). For Win32 apps the date comes from the registry
        InstallDate value, falling back to the uninstall key's last-write time. For
        UWP apps it is derived from the package InstallLocation folder creation time.
        This addresses the previously blank AppInstallDate column.

        Runs unchanged on endpoints, servers and VMs. On servers with no interactive
        session only machine-scoped apps are returned.

    .PARAMETER ManagedDeviceName
        Intune managed device name (or Arc resource name on servers).
    .PARAMETER ManagedDeviceID
        Intune managed device id (or Arc vmId on servers).
    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id, or Arc vmId.
    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601).
    .PARAMETER AzureADTenantID
        Entra tenant id.
    .PARAMETER ComputerName
        Local computer name (supplied by the orchestrator).

    .OUTPUTS
        System.Collections.ArrayList of per-application PSObjects.

    .NOTES
        Author   : Enhanced Inventory contributors
        Based on : MSEndpointMgr "Enhanced Inventory" application collector.
    #>
    [CmdletBinding(DefaultParameterSetName = "Endpoint")]
    param (
        [Parameter(ParameterSetName = "Endpoint", Position = 0)]
        [string]
        $ManagedDeviceName,

        [Parameter(ParameterSetName = "Endpoint", Position = 1)]
        [string]
        $ManagedDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 2)]
        [string]
        $AzureADDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 3)]
        [string]
        $AzureADDeviceJoinDate,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 4)]
        [string]
        $AzureADTenantID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 5)]
        [string]
        $ComputerName,

        # By default OS-shipped UWP system components are excluded to keep the payload
        # focused on user-facing apps and control payload size. Pass this to include them.
        [Parameter()]
        [switch]
        $IncludeSystemApps
    )

    # --- Platform dispatch -----------------------------------------------------
    # The Windows path reads the uninstall registry hives; on Linux the equivalent
    # source is the distribution package database (dpkg/rpm) plus snap and flatpak.
    # Both emit the same AppInventory columns.
    if ($IsLinux) {
        return Get-LinuxAppInventory -ManagedDeviceName $ManagedDeviceName -ManagedDeviceID $ManagedDeviceID `
            -AzureADDeviceID $AzureADDeviceID -AzureADDeviceJoinDate $AzureADDeviceJoinDate `
            -AzureADTenantID $AzureADTenantID -ComputerName $ComputerName
    }


    $AppArray = [System.Collections.ArrayList]::new()

    # --- Win32 / MSI applications --------------------------------------------
    # Resolve the SID of the current interactive user so we can read their HKU hive.
    $CurrentLoggedOnUser = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
    $UserSid = $null
    if (-not ([string]::IsNullOrEmpty($CurrentLoggedOnUser))) {
        try {
            $ntAccount = New-Object System.Security.Principal.NTAccount($CurrentLoggedOnUser)
            $UserSid = $ntAccount.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch { $UserSid = $null }
    }

    $MyApps = Get-InstalledApplications -UserSid $UserSid
    # Keep the newest version of any duplicated DisplayName.
    $UniqueApps = ($MyApps | Group-Object DisplayName | Where-Object { $_.Count -eq 1 }).Group
    $DuplicatedApps = ($MyApps | Group-Object DisplayName | Where-Object { $_.Count -gt 1 }).Group
    $NewestDuplicateApp = ($DuplicatedApps | Group-Object DisplayName) | ForEach-Object {
        $_.Group | Sort-Object -Property @{ Expression = { try { [version]$_.DisplayVersion } catch { $_.DisplayVersion } } } -Descending |
            Select-Object -First 1
    }
    $CleanAppList = @($UniqueApps) + @($NewestDuplicateApp) | Sort-Object DisplayName

    foreach ($App in $CleanAppList) {
        if (-not $App) { continue }
        [void]$AppArray.Add([pscustomobject] @{
                "ComputerName"        = "$ComputerName"
                "ManagedDeviceName"   = "$ManagedDeviceName"
                "ManagedDeviceID"     = "$ManagedDeviceID"
                "AzureADDeviceID"     = "$AzureADDeviceID"
                "AppName"             = $App.DisplayName
                "AppVersion"          = $App.DisplayVersion
                "AppInstallDate"      = $App.InstallDate
                "AppPublisher"        = $App.Publisher
                "AppType"             = $App.AppType
                "AppUninstallString"  = $App.UninstallString
                "AppUninstallRegPath" = $App.PSPath
            })
    }

    # --- UWP / Store / MSIX packages -----------------------------------------
    try {
        # All-users enumeration needs elevation; fall back to current user.
        $isElevated = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
        $appxPackages = if ($isElevated) {
            Get-AppxPackage -AllUsers -ErrorAction Stop
        }
        else {
            Get-AppxPackage -ErrorAction Stop
        }

        # Exclude frameworks/resource packages - not user-facing applications.
        $appxPackages = $appxPackages | Where-Object { -not $_.IsFramework -and -not $_.IsResourcePackage }

        # Unless asked otherwise, drop OS-shipped system components to control payload
        # size: packages signed as 'System' or installed under Windows\SystemApps.
        if (-not $IncludeSystemApps) {
            $systemAppsRoot = Join-Path -Path $env:SystemRoot -ChildPath "SystemApps"
            $appxPackages = $appxPackages | Where-Object {
                ($_.SignatureKind -ne "System") -and
                ("$($_.InstallLocation)" -notlike "$systemAppsRoot*")
            }
        }

        $uwpCount = @($appxPackages).Count
        Write-Log -Message "UWP packages to record: $uwpCount (IncludeSystemApps=$IncludeSystemApps)" -Component "Get-AppInventory"

        foreach ($appxPackage in $appxPackages) {
            # Derive install date from the package folder creation time.
            $appxInstallDate = ""
            if ($appxPackage.InstallLocation -and (Test-Path -LiteralPath $appxPackage.InstallLocation)) {
                try {
                    $appxInstallDate = (Get-Item -LiteralPath $appxPackage.InstallLocation -ErrorAction Stop).CreationTime.ToString("yyyy-MM-dd")
                }
                catch { $appxInstallDate = "" }
            }

            # Normalise the publisher (strip the CN= prefix when present).
            $appxPublisher = "$($appxPackage.Publisher)" -replace "^CN=", "" -replace ",.*$", ""

            [void]$AppArray.Add([pscustomobject] @{
                    "ComputerName"        = "$ComputerName"
                    "ManagedDeviceName"   = "$ManagedDeviceName"
                    "ManagedDeviceID"     = "$ManagedDeviceID"
                    "AzureADDeviceID"     = "$AzureADDeviceID"
                    "AppName"             = $appxPackage.Name
                    "AppVersion"          = "$($appxPackage.Version)"
                    "AppInstallDate"      = $appxInstallDate
                    "AppPublisher"        = $appxPublisher
                    "AppType"             = "UWP"
                    "AppUninstallString"  = "Remove-AppxPackage -Package `"$($appxPackage.PackageFullName)`""
                    "AppUninstallRegPath" = $appxPackage.PackageFamilyName
                })
        }
    }
    catch {
        Write-Log -Message "UWP/Appx enumeration failed: $($_.Exception.Message)" -Severity Warning -Component "Get-AppInventory"
    }

    return $AppArray
}

