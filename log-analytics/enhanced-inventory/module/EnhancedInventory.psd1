#
# Module manifest for module 'EnhancedInventory'
#

@{

    # Script module or binary module file associated with this manifest.
    RootModule           = 'EnhancedInventory.psm1'

    # Version number of this module.
    ModuleVersion        = '1.3.0'

    # Supported PSEditions. Desktop (Windows PowerShell 5.1) is the primary target
    # for endpoints; Core is supported for PowerShell 7 on servers. All WMI access
    # uses Get-CimInstance (not Get-WmiObject) so the collectors run under Core.
    CompatiblePSEditions = @("Desktop", "Core")

    # ID used to uniquely identify this module
    GUID                 = 'af9fc2dc-6d65-4585-bbed-ea64a5026c7a'

    # Author of this module
    Author               = 'Enhanced Inventory contributors'

    # Company or vendor of this module
    CompanyName          = 'Enhanced Inventory contributors'

    # Copyright statement for this module
    Copyright            = '(c) 2023-2026 Enhanced Inventory contributors. MIT License - see the LICENSE file.'

    # Description of the functionality provided by this module
    Description          = @'
Enhanced Inventory collects detailed device, application, service and OEM hardware
inventory from Windows endpoints (laptops/desktops), Windows and LINUX servers - whether
Azure Arc-enabled, on-prem or native Azure VMs - then uploads it to a Log Analytics
ingestion Azure Function (the "Enhanced Analytics" Function App).

The module detects the device context (platform + form factor + management plane) and
adapts: HP and Dell hardware collectors run only on matching physical Windows client
hardware and are skipped automatically on VMs, servers and Linux. On Linux the same
collectors dispatch to implementations reading /sys, /proc, systemd and the distribution
package database, emitting the SAME record schema so both platforms feed one Data
Collection Rule. All collection is wrapped with CMTrace-format logging and per-collector
error isolation.

Based on MSEndpointMgr's "Enhanced Inventory"; HP collectors derive from Gary Blok's
(HP Inc.) work. See README.md for usage and the data each collector gathers.
'@

    # Minimum version of the PowerShell engine required by this module
    PowerShellVersion    = '5.1'

    # Functions to export from this module. Keep this list in sync with the Public\
    # folder. (Do not use wildcards; an explicit list is fastest and clearest.)
    FunctionsToExport    = @(
        # Orchestrator
        "Start-EnhancedInventory",
        # Core collectors
        "Get-DeviceInventory",
        "Get-AppInventory",
        "Get-SvcInventory",
        "Get-SystemConfigInventory",
        # Cross-vendor collectors (single table each; enrich per vendor internally)
        "Get-BatteryHealthInventory",
        "Get-DockHealthInventory",
        "Get-PlatformSecurityInventory",
        "Get-BIOSSettingInventory"
    )

    # Cmdlets to export from this module.
    CmdletsToExport      = @()

    # Variables to export from this module.
    VariablesToExport    = @()

    # Aliases to export from this module.
    AliasesToExport      = @()

    # Private data to pass to the module specified in RootModule/ModuleToProcess.
    PrivateData          = @{

        PSData = @{

            # Tags applied to this module. These help with module discovery in online galleries.
            Tags         = @("EnhancedInventory", "IntuneInventory", "IntuneEnhancedInventory", "Intune", "AzureArc", "LogAnalytics", "Inventory", "HP", "Dell", "Lenovo", "Surface", "Linux")

            ProjectUri   = 'https://github.com/CodyRWhite/Azure'
            LicenseUri   = 'https://github.com/CodyRWhite/Azure/blob/main/log-analytics/enhanced-inventory/module/LICENSE'

            # ReleaseNotes of this module
            ReleaseNotes = @'
1.3.0
  - Environment variables are recorded by name only. Start-EnhancedInventory
    -IncludeEnvironmentValues records the values too.
  - Nothing is installed from the PowerShell Gallery or downloaded from a vendor, unless
    Start-EnhancedInventory runs with -AllowVendorDownloads. The trust setting of the
    gallery is never changed.
  - A stopped firewalld is reported as Disabled.
  - New built-in download addresses for HP dock firmware packages.

1.2
  - Linux servers: the collectors return the same record schema as on Windows.
  - Vendor collectors return nothing on Linux, virtual machines and servers.

1.1
  - CollectionMetadata record, system configuration collector, Microsoft Surface support.
  - Only transient upload failures are tried again, with a random delay.

1.0
  - First version.
'@
        } # End of PSData hashtable

    } # End of PrivateData hashtable

}

