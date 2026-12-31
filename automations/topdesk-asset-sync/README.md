# TOPdesk Asset Sync

An Azure Automation runbook (PowerShell 7.4) that keeps TOPdesk assets in step with Microsoft
Intune (laptops, desktops, Macs, phones) and with server platforms (Azure VMs, Azure Arc, Azure
Local, Arc-connected vCenter). It uses the TOPdesk Asset Management REST API, not CSV import, so
every device has a visible outcome in the job output. Two manual scripts fix assets that sit on the
wrong template.

| Path | What it is |
|---|---|
| `Runbooks/Sync-HelpdeskAssets.ps1` | The sync |
| `Migration/` | Manual scripts for assets on the wrong template, with their own README |
| `Deployment/azuredeploy.json` | The template behind the Deploy to Azure button |
| `Deployment/sync-config.example.json` | The one configuration file; every environment value is here |
| `Deployment/HelpdeskSync-ServerExclusions.example.json` | Optional server lists |
| `Deployment/Grant-AssetSyncPermissions.ps1` | Gives the managed identity its permissions |
| `Deployment/Set-EsxiHostTags.ps1`, `esxi-host-tags.example.json` | Tags Arc-connected ESXi hosts with their serial and hardware; only needed if you have such hosts |
| `Tests/` | Pester 5+ tests; no live calls |
| `docs/Sync-HelpdeskAssets.md` | How the sync decides things, and API behaviours to know |

> **This tool archives assets.** Any active asset on one of the four configured templates that a run
> does not see is archived, within a per-template cap. If those templates also hold assets that
> Intune or Azure does not know, run with `SkipArchivePass` until you have dealt with them.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-asset-sync%2FDeployment%2Fazuredeploy.json)

Read the [deployment guide](../../docs/topdesk-asset-sync.md) before you press it.

## Prerequisites

The button creates the Azure resources and roles in this list. The rest stays with you.

- An Azure Automation account with a system-assigned managed identity and the PowerShell 7.4 runtime.
  Azure no longer supports 7.2, which the runbook was written for.
- Modules in that runtime: `Microsoft.Graph.Authentication`, plus the bundled Az modules
  (`Az.Accounts`, `Az.OperationalInsights`, `Az.KeyVault`). Importing newer standalone Az modules on
  top of the bundled set can break `Connect-AzAccount`.
- A Log Analytics workspace with hardware inventory tables (columns below).
- A Key Vault with two secrets: the TOPdesk operator's **login name** and its **application password**.
- TOPdesk Asset Management with a template each for laptops, workstations, mobile devices and servers.

## Permissions

`Deployment/Grant-AssetSyncPermissions.ps1` grants the managed identity its permissions and leaves those
it already has. The button grants the workspace, vault and subscription roles, so after the button you
only need it for the Graph role and for other subscriptions. Add `-WhatIf` to see what it would do. The
vault must use the Azure RBAC permission model.

```powershell
.\Grant-AssetSyncPermissions.ps1 -PrincipalId "<object-id>" -ServerSubscriptionId "<subscription-id>", "<subscription-id>"
```

Without the button, also give it `-WorkspaceResourceId` and `-KeyVaultResourceId`. Do not grant a role
that way before you press the button: the deployment then fails on the role that exists already.

| Who | Needs |
|---|---|
| Managed identity | Graph application role `DeviceManagementManagedDevices.Read.All`, with admin consent |
| | `Log Analytics Reader` on the workspace |
| | `Key Vault Secrets User` on the vault |
| | `Reader` on every subscription holding server resources |
| TOPdesk operator | Asset Management read, write, create and archive on every template used |
| | Persons read (without it, devices sync but no user is linked) |
| Person running `Migration/` | Read access to the two Key Vault secrets |
| Person granting | `User Access Administrator` or `Owner` on each scope, and `Privileged Role Administrator` for the Graph role |
| Person tagging ESXi hosts | Write access to the host resources |

## Configuration

The Deploy to Azure button writes these settings from its form. To write them by hand instead, copy
`Deployment/sync-config.example.json`, replace every placeholder, and store the JSON text in an
Automation variable named `HelpdeskSync-Config`. The migration scripts read the same JSON from
`Deployment/sync-config.json` (or `-ConfigPath`); do not commit that file. Both stop with the list of
offending settings while a value is missing or a placeholder remains.

| Setting | Meaning |
|---|---|
| `topDeskUrl` | `https://<host>`, no path |
| `keyVaultName`, `secretNames` | Vault, and the names of the two secrets in it (names, not values) |
| `logAnalytics` | Workspace ID, its subscription ID, and the two table names |
| `templateIds` | From `GET /tas/api/assetmgmt/templates`. `VirtualServer` is optional and only used by `Migration/` |
| `archivingReason` | Must match a name from `GET /tas/api/archiving-reasons` |
| `workstationDeviceCategories` | Intune device categories to sync; Windows devices in any other category are ignored |
| `excludedSubscriptionIds` | Subscriptions whose machines must not become assets; `[]` for none |
| `excludedServerNamePatterns` | Wildcards such as pooled virtual desktops; `[]` for none |
| `sites.azureVmSite` | Site option given to Azure VMs; `""` for none |
| `sites.aliases` | Tag spelling to site option name; `{}` for none |
| `sites.hostnamePrefixes` | Hostname prefix to site option name, for machines without a tag; `{}` for none |
| `sites.clusterPrefixLength` | Leading hostname characters that match an Azure Local guest to its cluster |

Settings that stay in the script, near the top: archive caps per template (`$archiveCapByTemplate`),
fields never written (`$protectedFields`) and laptop model patterns (`$laptopModelPatterns`).

### Optional Server Lists

An Automation variable `HelpdeskSync-ServerExclusions` holds two arrays of short host names. `exclude`:
servers managed elsewhere, neither synced nor archived. `acceptMissing`: synced, but left out of the
missing-field counts.

## Log Analytics Columns

The tables come from an inventory agent, such as [Enhanced Inventory](../../docs/enhanced-inventory.md). Column names are fixed in the script;
if yours differ, rename them in the two queries with `project-rename`. The newest row per device from
the last 45 days is used.

| Table | Column | Use |
|---|---|---|
| Workstation | `ManagedDeviceID` | Join key: the Intune managed device ID (required) |
| | `PCSystemTypeEx`, `PCSystemType` | Chassis role as text (`Desktop`, `Laptop` and so on); picks the template. See the note below |
| | `CPUName`, `SystemArchitecture`, `Memory` | Processor, architecture, memory in GB |
| Server | `ComputerName` | Join by host name (required) |
| | `SerialNumber`, `SMBIOSUUID` | Join by hardware key |
| | `Manufacturer`, `Model`, `CPUName`, `CPUCores`, `Memory` | Hardware; cores are physical, memory in GB |
| | `OSName`, `WindowsVersion`, `SystemArchitecture` | Operating system |
| | `NetworkAdapters` | JSON array with `MacAddress` and `NetIPv4Adress` (spelled this way) |
| | `Volumes` | JSON array with `Drive`, `SizeGB`, `FreeGB` |

`Memory` is read as GB. A value of 1048576 or more is taken to be bytes (Linux agents report bytes) and
is rounded to whole GB.

The chassis values recognised are the keys of `$chassisDeviceTypes` in the script. Windows' own value for a
laptop, `Mobile`, is not among them, and neither are the numeric codes. A value that is not listed carries no signal, and the device falls through to the model patterns. Check what your table
holds before the first run and add any missing value.

The runbook stops if the workstation table returns no rows. A missing server table only means less
detail on servers.

## Resource Tags

| Resource | Tags | Use |
|---|---|---|
| Azure VMs, Arc machines | `City`, `Datacenter` | Site |
| Arc-connected ESXi hosts | `SerialNumber`, `Make`, `Model`, `CpuModel`, `CpuCores`, `MemoryGB` | Hardware identity, which Azure does not report for these hosts. A host without `SerialNumber` is not synced |

### ESXi Host Tags

Skip this if you have no vCenter connected through Azure Arc. Otherwise tag the hosts **before** you turn
on the server sync: a host without a serial counts as absent, and its existing asset can be archived.

1. **List your hosts.** Copy `Deployment/esxi-host-tags.example.json` to `esxi-host-tags.json` and fill it
   in. Do not commit it. `HostName` and `SerialNumber` are required; `CpuCores` is physical cores and
   `MemoryGB` a number. The host name is the short one, or the whole IP address if vCenter knows the host
   by that. Tag names are case-sensitive, and the script refuses names the sync does not read.
2. **Check each serial at the source:** the server's management controller, the vSphere client or
   `esxcli hardware platform get`. Not TOPdesk, or a wrong serial there would confirm itself.
3. **Look at the report, then apply it.** Other tags on the hosts are kept.

```powershell
.\Set-EsxiHostTags.ps1 -SubscriptionId "<subscription-id>"
.\Set-EsxiHostTags.ps1 -SubscriptionId "<subscription-id>" -Apply
```

Run it again when a host is added, replaced or reconnected to Azure Arc.

## Template Fields

The script writes the field IDs below. **A field your template does not have is dropped silently**, so
compare this list with `GET /tas/api/assetmgmt/templates/{id}` first and rename keys in the two
`$fields` tables (and `$storageFields`) where yours differ.

| Field IDs | Used on |
|---|---|
| `name` (the Asset ID), `name-1` (device name, cut at 25 characters), `serial-number`, `manufacturer`, `model`, `device-type` | All |
| `processor`, `processor-architecture`, `memory-gb`, `storage-gb`, `free-storage-gb`, `tpm-version`, `operating-system`, `operating-system-version`, `mac-address`, `ip-address` | All |
| `operating-system-language`, `operating-system-edition`, `wi-fi-mac-address`, `wireless-connectivity`, `azure-ad-registered`, `compliance`, `eas-activated`, `supervised`, `encrypted`, `jailbroken` | Intune devices |
| `processor-cores`, `parent-host`, `site`, `secondary-storage-gb`, `free-secondary-storage-gb`, `third-storage-gb`, `free-third-storage-gb` | Servers |
| `asset-tag`, `purchase-order`, `purchase-date`, `purchase-price`, `warranty-date`, `warranty-type`, `category`, `specification` | Never written by the normal sync; kept by hand in TOPdesk |

`site` is only filled when empty. When an asset is replaced because it was on the wrong template, the
purchase, warranty, tag and site values are copied to the new one.

## First Run

Run the tests with `Invoke-Pester ./Tests`, then follow the [deployment guide](../../docs/topdesk-asset-sync.md). It takes you
from the prerequisites through a dry run to a nightly schedule.

> **A plain start is a dry run.** To write to TOPdesk, set `WhatIfMode` to `false`, on the schedule too. If you ran an older
> version, whose default was to write, add that to its schedule before you update.

## Parameters

| Parameter | Default | Purpose |
|---|---|---|
| `WhatIfMode` | `true` | Report only; write nothing. `false` writes |
| `StaleDeviceWarningDays` | `30` | Report devices Intune has not seen for this long (still synced) |
| `MaxArchivePercent` | `0` | `0` uses the caps per template; a positive value replaces them all for that run |
| `SkipArchivePass` | `false` | Archive nothing for being absent |
| `SkipServers` | `false` | Leave out the server sync. Every server then counts as absent and only the Server cap stops them being archived, so use `SkipArchivePass` with it |
| `MaxTemplateCorrections` | `10` | Wrong-template assets fixed per run; `0` turns this off |

## Known Limits

- Asset IDs are serial numbers. Devices with a placeholder serial are reported and skipped.
- Personally owned Android devices expose no serial, so they are keyed on the Intune device ID. A
  re-enrolled device becomes a new asset.
- If one server source fails while others answer, its live servers look absent. The 5% Server cap limits
  how many are archived, but a small source in a large estate can stay under it.
- If a person lookup returns someone without an exact email match, the first result is linked.
- `Migration/` and the runbook use public Azure endpoints; sovereign clouds need changes.
- The tool runs in a live environment, but this version has changes that were only tested offline, and the Deploy to Azure
  button is new.
- The tests cover the structure of the Azure template, configuration, model patterns, memory units,
  template correction, and the permission and tagging scripts, those last two against simulated Azure
  answers. Of the archive pass, only the handling of failed
  writes is tested. Collection and server matching have no automated tests.
