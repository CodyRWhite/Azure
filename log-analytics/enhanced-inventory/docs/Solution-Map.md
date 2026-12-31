# Solution Map

Which parts depend on each other, and what to check when you change one. Most mismatches do not raise an
error: the data just stops arriving or a column stays empty.

## The Parts

| Folder | Role |
|---|---|
| [module](../module/README.md) | The agent. Collects the inventory and sends it |
| [deployment](../deployment/README.md) | Installers and Intune remediations that download the module package and run the module daily. `New-ModulePackage.ps1` makes the package |
| [function-app](../function-app/README.md) | Checks uploads and stores them. Also holds the table schemas and Azure deployment scripts |
| [template](../template/README.md) | The template behind the Deploy to Azure button |
| [workbooks](../workbooks/README.md) | Azure Monitor workbooks that show the data |
| [docs](Deployment.md) | These guides |

Devices download the module as a zip file from your web server
([step 6](Deployment.md#6-publish-the-module-package)). That package is what runs, not the `module` folder of
this solution.

```
deployment  --downloads-->  module package (from your web server)
     |  runs Start-EnhancedInventory -CustomLogs <Prefix>
     v
function-app collector  --stream Custom-<Prefix>_<Type>-->  DCR  -->  <Prefix>_<Type>_v2_CL
                                                                              |
                                                                              v
                                                                  workbooks, your reports
```

## What Must Match

### 1. Prefix

`Workstations` or `Servers`. The same value is needed in:

- `-CustomLogs` in the deployment scripts
- `-SitePrefixes` when you run `Deploy-EndpointDcr.ps1`
- the table names in the workbooks and in your own reports
- `AllowedEndpointLogNames` and `AllowedServerLogNames`, if you use them

`OemBiosCatalogCollector` reads `Workstations_DeviceInventory_v2_CL` by name, so change that query too if you
use another workstation prefix.

### 2. Log Type Names

A type is named in `Start-EnhancedInventory.ps1` and as `name` in the `dcr-config` file. To add one: write the
collector, add it to `Start-EnhancedInventory.ps1`, add the type to the config, and run
`Deploy-EndpointDcr.ps1`. The collectors also have a list of the names they accept, `$DefaultLogNames` in their
`run.ps1`: add the name there and publish the code again, or put the complete list in `AllowedEndpointLogNames` or
`AllowedServerLogNames`. A log with another name is refused.

The Deploy to Azure template holds a copy of the schemas and the workbooks. After a change to a `dcr-config` file or a
`workbook.json`, run `python3 template/update_template.py`. The template tests fail until you do.

### 3. Columns

The property names a collector returns must be in the `dcr-config` file, with the same casing.

- A property that is missing there is dropped without an error.
- If a log type has `streamColumns`, add the column there and in `columns`. If the types differ, convert it in
  `transformKql`.
- Without `streamColumns`, the agent must send the exact type in `columns`: a real number for `int`, a real
  Boolean for `boolean`.
- Update the schema first, wait about 30 minutes, then roll out the new module package.
- Before you rename or remove a column, search the `workbook.json` files for it. A query that uses a missing
  column fails.

### 4. Windows and Linux Columns

For servers, both platforms write to the same tables. If you add a column on one platform, add it to
`dcr-config.ServerInventory.json`, and return it from the other platform as well, empty if it does not apply.
`module/tests/EnhancedInventory.Linux.Tests.ps1` checks that the Linux collectors return all Windows columns.

The `Platform` column exists in the server tables only.

### 5. Endpoints and Trust Checks

| Devices | Endpoint | App settings |
|---|---|---|
| Workstations | `/api/EndpointLogCollector` | `TenantID`, `EndpointDcrImmutableId` |
| Servers | `/api/ServerLogCollector` | `TenantID`, `ServerDcrImmutableId`, `AllowedServerSubscriptions` |

If you rename the Function App, change the URL in every deployment script. If you add a server subscription, run
`Set-ServerCollectorConfig.ps1` with the complete list, and add the policy there. If you recreate the Function App,
its managed identity is new: grant all permissions again.

### 6. Company Folder, Registry and Task Names

The installers, detection, cleanup and uninstall scripts find each other through the company name, the task name
`AzureDeviceInventory` and the product code. Use the same values in all of them.

| Windows | Folder |
|---|---|
| Module, task script, uninstaller | `%ProgramFiles%\YourCompany\Enhanced Inventory` |
| Logs | `%APPDATA%\YourCompany\EnhancedInventory` of the account that runs the agent |

The module has its own company folder setting for the log, in `Private/Core/Write-Log.ps1`. The Linux
paths are in [Linux-Deployment.md](Linux-Deployment.md).

### 7. Installer Files and Policy

Upload `ScheduledTask.ps1` as `ServerScheduledTask.ps1`, and `LinuxServerBootstrap.sh` under its own name,
because the Linux policy definitions run it by that name. The Windows definitions download the installer to
`%ProgramFiles%\EnhancedInventoryBootstrap`, run it and delete it. The extension names for Windows and Linux
must stay different. The policy does not update servers that already have the extension.

#### Module Package

Each deployment script holds the address and SHA-256 value of one package:

| Value | Windows scripts | Linux installer |
|---|---|---|
| Company name | `$CompanyName` | `COMPANY_NAME`, `COMPANY_FOLDER` |
| Collector address | `$AzureFunctionURL` | `FUNCTION_URL` |
| Package address | `$ModulePackageUrl` | `MODULE_PACKAGE_URL` |
| SHA-256 value | `$ModulePackageSha256` | `MODULE_PACKAGE_SHA256` |
| Support link | `$urlInfo` (scheduled tasks) | `COMPANY_SUPPORT_URL` |

A new module version reaches devices only when you make a package with `New-ModulePackage.ps1`, upload it,
change both values in the scripts and deploy them again. Raise `$appVersion` in the scheduled-task
installers with every such change.

### 8. BIOS Catalog

`OEMBIOSInformation_v2_CL` has no prefix. Join it on `SystemSKU` for HP and `SystemSkuNumber` for the other vendors, as
shown in [OemBios-Catalog.md](../function-app/Deploy/OemBios-Catalog.md#compare-with-installed-firmware).

### 9. Workbooks

The workbooks read the `Workstations_` and `Servers_` tables by name. `Deploy-Workbooks.ps1` finds them through
`workbooks.manifest.json`: keep each `guid` after the first deployment, because a new one creates a second copy. For
workbooks that the button created, use the names of those resources. If
the workspace changes, update `defaultSourceId` there and deploy again.
