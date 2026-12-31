# Deployment With Scripts

How to set up Enhanced Inventory with the scripts in this folder, from an empty workspace to reporting
devices, how to check it, and how to remove it. The shorter way is the Deploy to Azure button in the
[guide](../../../docs/enhanced-inventory.md): it does steps 1, 2, 4 and 10 and most of step 5. Use this page
when you can't use the button, or to change one part later. **Do not** mix the two for a first setup. For what the parts do, start with [Module-Overview.md](Module-Overview.md).

The order matters. Tables must exist before devices report, and the managed identity needs its
permissions before the collectors can accept anything.

| Step | Result |
|---|---|
| [1. Workspace](#1-create-the-workspace) | A place for the data |
| [2. Function App](#2-deploy-the-function-app) | The upload endpoints |
| [3. Permissions](#3-grant-the-graph-permission) | The app can check workstations |
| [4. Tables, DCE and DCRs](#4-create-the-tables-and-data-collection-rules) | Data can be stored |
| [5. Server access](#5-allow-your-server-subscriptions) | The app can check servers |
| [6. Module package](#6-publish-the-module-package) | Devices can download the agent |
| [7. Workstations](#7-roll-out-to-workstations) | Workstations report |
| [8. Servers](#8-roll-out-to-servers) | Servers report |
| [9. Verify](#9-verify) | Proof that it works |
| [10. Workbooks](#10-deploy-the-workbooks) | Dashboards for the data |

## Before You Start

You need:

- An Azure subscription and a Microsoft Entra tenant.
- The tools and roles listed in
  [function-app/Deploy/README.md](../function-app/Deploy/README.md#before-you-start).
- For workstations: Microsoft Intune with Remediations, and Entra-joined Windows devices.
- For servers: Azure VMs, or machines connected to Azure Arc.
- An HTTPS server that devices can read without signing in, for the module package. A blob in Azure
  Storage will do. See [step 6](#6-publish-the-module-package).

Read [What the trust gates prove](../function-app/README.md#what-the-trust-gates-prove) before you
make the endpoints reachable. They filter uploads but do not authenticate devices.

The inventory contains user names, local administrators, installed software and the names of
environment variables. Limit who can read the workspace.

### Set Your Values

Run all commands in one PowerShell 7 session, from the root of this package. Set your own values
here first. The scripts stop if a placeholder is left.

```powershell
$subscription  = '00000000-0000-0000-0000-000000000002'
$tenant        = '00000000-0000-0000-0000-000000000001'
$location      = 'eastus'
$app           = 'your-function-app'             # globally unique
$appGroup      = 'rg-your-function-app'
$workspace     = 'your-log-analytics-workspace'
$workspaceGroup = 'rg-your-monitoring'
$dataGroup     = 'rg-your-data-collection'       # holds the DCE and DCRs
$endpoint      = 'dce-your-endpoint'

az login --tenant $tenant
az account set --subscription $subscription
```

## 1. Create the Workspace

Skip the workspace command if you already have one. The two resource groups must exist.

```powershell
az group create -n $workspaceGroup -l $location --output none
az group create -n $dataGroup -l $location --output none
az monitor log-analytics workspace create -g $workspaceGroup -n $workspace -l $location --output none

$workspaceId = az monitor log-analytics workspace show -g $workspaceGroup -n $workspace `
    --query customerId -o tsv
```

## 2. Deploy the Function App

```powershell
./function-app/Deploy/Deploy-FunctionApp.ps1 -Subscription $subscription -TenantID $tenant `
    -Location $location -ResourceGroup $appGroup -FunctionAppName $app `
    -LogAnalyticsWorkspaceId $workspaceId
```

Do not add `-WhatIf` for a new app: the preview works only when the app already exists. The script
creates the app with a managed identity and
publishes the code. The collectors answer with HTTP 500 until steps 3 to 5 are done.

## 3. Grant the Graph Permission

```powershell
./function-app/Deploy/Add-MSIGraphPermissions.ps1 -TenantID $tenant -FunctionAppName $app
```

This grants `Device.Read.All`, the only Graph permission the app uses. It can take some hours
before the app's token contains it.

## 4. Create the Tables and Data Collection Rules

One Data Collection Endpoint (DCE) serves everything. Each table set gets its own Data Collection
Rule (DCR). Run each command with `-WhatIf` added first.

```powershell
$common = @{
    Subscription             = $subscription
    ResourceGroup            = $dataGroup
    WorkspaceName            = $workspace
    WorkspaceResourceGroup   = $workspaceGroup
    FunctionAppName          = $app
    FunctionAppResourceGroup = $appGroup
    DceName                  = $endpoint
}

# Workstations: 9 tables, Workstations_<Type>_v2_CL
./function-app/Deploy/Deploy-EndpointDcr.ps1 @common -SitePrefixes Workstations `
    -ConfigPath ./function-app/Deploy/dcr-config.Inventory.json `
    -DcrName 'dcr-enhanced-workstation-inventory'

# Servers: 6 tables, Servers_<Type>_v2_CL
./function-app/Deploy/Deploy-EndpointDcr.ps1 @common -SitePrefixes Servers `
    -ConfigPath ./function-app/Deploy/dcr-config.ServerInventory.json `
    -DcrName 'dcr-enhanced-server-inventory' -ImmutableIdAppSetting ServerDcrImmutableId

# OEM BIOS catalog: 1 table without a prefix
./function-app/Deploy/Deploy-EndpointDcr.ps1 @common `
    -ConfigPath ./function-app/Deploy/dcr-config.OemBios.json `
    -DcrName 'dcr-enhanced-oembios' -ImmutableIdAppSetting OemBiosDcrImmutableId
```

The script also gives the managed identity Monitoring Metrics Publisher on each DCR and writes the
app settings. The BIOS catalog needs one more role assignment: do step 2 of
[OemBios-Catalog.md](../function-app/Deploy/OemBios-Catalog.md).

Wait about 30 minutes before the first device reports. Until a new or changed DCR is active
everywhere, uploads can fail, or values for new columns can be dropped without an error.

## 5. Allow Your Server Subscriptions

Skip this step if you only inventory workstations.

```powershell
$serverDcr = az functionapp config appsettings list -g $appGroup -n $app `
    --query "[?name=='ServerDcrImmutableId'].value" -o tsv

./function-app/Deploy/Set-ServerCollectorConfig.ps1 -Subscription $subscription `
    -FunctionAppName $app -FunctionAppResourceGroup $appGroup `
    -ServerDcrImmutableId $serverDcr -AllowedSubscriptions $subscription `
    -RbacScope Subscription -RbacRole ServerReader -WhatIf
```

`ServerReader` is a custom role that reads Arc machines and Azure VMs only. Create it first with
`New-ServerReaderRole.ps1`, or use `-RbacRole Reader`, which reads everything in the scope. For more than one subscription, pass a comma-separated list to `-AllowedSubscriptions`. Run it again
without `-WhatIf` to apply.

## 6. Publish the Module Package

Devices get the module as one zip file from your HTTPS server. They use it only when it has the SHA-256
value that is written in their script, so a new file on the server alone changes nothing.

1. Change the company name in the module as described in
   [module/README.md](../module/README.md#change-these-names).
2. Make the package. It writes `EnhancedInventory-<version>.zip` and shows the SHA-256 value:

   ```powershell
   ./deployment/New-ModulePackage.ps1 -OutputFolder C:\Temp
   ```

3. Upload the zip so that devices can download it over HTTPS without signing in, for example as a blob
   with public read access or with a read-only SAS URL for this one file.
4. Keep the address and the SHA-256 value for steps 7 and 8.

Keep secrets and company data out of the module: whoever has the address can read the package. Devices run
the module as SYSTEM or root, so limit who can change the deployment scripts, which hold the address and
the value. Details, also on how to update:
[deployment/README.md](../deployment/README.md#before-you-start-make-and-host-the-module-package).

## 7. Roll Out to Workstations

1. Fill in the configuration block at the top of the scripts in
   `deployment/workstations/proactive-remediation`: `$CompanyName` in both, and `$AzureFunctionURL`,
   `$ModulePackageUrl` and `$ModulePackageSha256` in `Remediation.ps1`. The collector URL is
   `https://<your function app>.azurewebsites.net/api/EndpointLogCollector`.
2. In Intune, create a remediation with `Detection.ps1` and `Remediation.ps1`. Run it as SYSTEM, in
   64-bit PowerShell, once a day.
3. Assign it to a small pilot group. Check the results with the queries in [step 9](#9-verify), then
   widen the assignment.

Details: [proactive-remediation/README.md](../deployment/workstations/proactive-remediation/README.md).
There is also a scheduled-task installer in `deployment/workstations/scheduled-task`. Use one or the
other on a device, not both.

A device that joined Entra ID less than a day ago skips collection until that day has passed.

## 8. Roll Out to Servers

1. Fill in the configuration block at the top of both installers in
   [deployment/servers](../deployment/servers/README.md). The collector URL ends in
   `/api/ServerLogCollector`.

   | File | Values |
   |---|---|
   | `ScheduledTask.ps1` (Windows) | `$CompanyName`, `$AzureFunctionURL`, `$ModulePackageUrl`, `$ModulePackageSha256` |
   | `LinuxServerBootstrap.sh` (Linux) | `COMPANY_NAME`, `COMPANY_FOLDER`, `FUNCTION_URL`, `MODULE_PACKAGE_URL`, `MODULE_PACKAGE_SHA256`, `COMPANY_SUPPORT_URL` |

2. Test each installer on one server.
3. Upload both, the Windows one as `ServerScheduledTask.ps1`, and create the SAS URLs as described in
   [Host the server installers](../function-app/Deploy/README.md#host-the-server-installers).
4. Deploy the policy:

```powershell
./function-app/Deploy/Deploy-ServerInventoryPolicy.ps1 -ScriptUri $urls[0] -ScriptUriLinux $urls[1] `
    -Scope Subscription -SubscriptionId $subscription -AssignmentLocation $location `
    -CreateRemediation -WhatIf
```

The policy does not update servers that already have the extension. See
[Update](../deployment/servers/README.md#update).

Without `-CreateRemediation` only new and changed machines get the agent. For several
subscriptions, run it once per subscription or use a management group. For Linux, also read
[Linux-Deployment.md](Linux-Deployment.md).

On a native Azure VM, the first run right after the install can be rejected with HTTP 403, because
the VM still reports `Updating`. Linux tries again after 10 minutes. Windows reports at its next
daily run.

## 9. Verify

Run these queries in the workspace. New data usually appears within a few minutes. A query on a
table you did not create returns an error.

Which tables receive data:

```kusto
union withsource=TableName Workstations_*_v2_CL, Servers_*_v2_CL
| where TimeGenerated > ago(1d)
| summarize Rows = count(), Computers = dcount(ComputerName), Latest = max(TimeGenerated) by TableName
| order by TableName asc
```

Last report and agent version per device (use `Servers_...` for servers):

```kusto
Workstations_CollectionMetadata_v2_CL
| summarize arg_max(TimeGenerated, AgentVersion, IsElevated, RunElapsedSeconds) by ComputerName
| order by TimeGenerated asc
```

Collectors that failed on a device:

```kusto
union Workstations_CollectionMetadata_v2_CL, Servers_CollectionMetadata_v2_CL
| where TimeGenerated > ago(1d)
| mv-expand Collector = CollectorResults
| where tostring(Collector.Status) == "Failed"
| project TimeGenerated, ComputerName, Collector = tostring(Collector.Name), Error = tostring(Collector.Error)
```

Servers by platform:

```kusto
Servers_DeviceInventory_v2_CL
| summarize arg_max(TimeGenerated, Platform, OSName) by ComputerName
| summarize Servers = count() by Platform, OSName
```

BIOS catalog, after its timer has run:

```kusto
OEMBIOSInformation_v2_CL
| summarize Models = dcount(SKU), Latest = max(TimeGenerated) by OEM
```

If a device does not show up, look at these first:

| Symptom | Likely cause |
|---|---|
| HTTP 403, workstation | The device is missing or disabled in Entra ID, `TenantID` is wrong, or the device sent no device ID |
| HTTP 403, server | The subscription is not in the allow-list, the Arc agent is not connected, the managed identity has no read access, or the machine ID in the upload is not the one Azure knows |
| HTTP 500 | A missing app setting, the Graph permission is not active yet, or a log has no matching stream. The function log names the cause |
| Uploads succeed, a column is empty | The column is not in the DCR config, or the DCR change is not active yet |
| No request at all | The device cannot download the module package (address, sign-in, expired SAS or wrong SHA-256 value) or cannot reach the Function App. Check the log on the device |

Device logs, with your own company folder name:

- Windows: `%APPDATA%\YourCompany\EnhancedInventory\` of the account that runs the agent. For the daily
  run as SYSTEM that is
  `C:\Windows\System32\config\systemprofile\AppData\Roaming\YourCompany\EnhancedInventory`.

  | File | Content |
  |---|---|
  | `enhancedinventory_<stamp>_<pid>.log` | The agent's log in CMTrace format, one file per run |
  | `inventoryrun_*.log` | Transcript of a run |
  | `install_*.log` | Transcript of an install |

  Old files are removed: up to 30 files and 30 days are kept.
- Linux: `/var/log/yourcompany/enhancedinventory/`.

## 10. Deploy the Workbooks

Three Azure Monitor workbooks show the data: device inventory, software inventory and device reporting
coverage. Most of device reporting coverage needs data that this package does not collect. See [workbooks/README.md](../workbooks/README.md).

Set your subscription, workspace, resource groups and new GUIDs in `workbooks/Deploy/workbooks.manifest.json`, and
remove the workbooks you do not want. Then:

```powershell
./workbooks/Deploy/Deploy-Workbooks.ps1 -WhatIf
./workbooks/Deploy/Deploy-Workbooks.ps1
```

## Change the Schema Later

1. Add the column to the `dcr-config` file: in `columns`, and in `streamColumns` if that log type has
   it.
2. Run `Deploy-EndpointDcr.ps1` again with the same parameters as in step 4, **without** `-Force`.
3. Wait about 30 minutes, then make a package of the module version that sends the new value (step 6) and
   deploy the scripts again with its address and SHA-256 value.

## Roll Back

Stop new installs first, then remove the agent, and the Azure parts last.

**Stop uploads at once.** Stop the Function App. Devices keep trying daily, but nothing is stored:

```powershell
az functionapp stop -g $appGroup -n $app
```

**Servers.** Remove the policy assignment, so that no more machines get the agent. Its managed
identity goes with it. Then delete the role assignments it leaves behind, shown as
*Identity not found* on the scope's **Access control (IAM)** page.

```powershell
az policy assignment delete --name ei-server-inventory --scope "/subscriptions/$subscription"
```

Deleting the assignment or the extension does not remove the agent. On each server:

- Windows: run the uninstaller as administrator. It removes the scheduled task, the scripts, the
  registry key and the Installed apps entry.

  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramFiles\YourCompany\Enhanced Inventory\EI-Uninstall.ps1"
  ```

- Linux: see [Remove the agent](Linux-Deployment.md#remove-the-agent).

**Workstations.** Remove the remediation's assignment in Intune. That stops collection. The scripts in
[cleanup-remediation](../deployment/workstations/cleanup-remediation/README.md) remove what the
scheduled-task version installed.

**Azure.** Delete the workbooks, the Function App, the DCRs and the DCE when no device reports any more. Keep the
tables if you still need the history: **deleting a table deletes its data.**
