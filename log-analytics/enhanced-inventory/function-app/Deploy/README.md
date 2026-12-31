# Deployment Scripts

Scripts, table schemas and policy definitions for the
[Enhanced Analytics Function App](../README.md). For the full order, including the agent rollout,
follow [docs/Deployment.md](../../docs/Deployment.md). This page is the reference for each script.

| File | Purpose |
|---|---|
| `Deploy-FunctionApp.ps1` | Creates the resource group, storage account, plan and Function App, sets app settings, publishes the code |
| `Add-MSIGraphPermissions.ps1` | Grants the managed identity `Device.Read.All` in Microsoft Graph |
| `Deploy-EndpointDcr.ps1` | Creates tables, Data Collection Endpoint (DCE) and Data Collection Rule (DCR) from a config file, grants ingestion rights, sets app settings |
| `dcr-config.Inventory.json` | Workstation schema: 9 log types |
| `dcr-config.ServerInventory.json` | Server schema: 6 log types, Windows and Linux |
| `dcr-config.OemBios.json` | BIOS catalog schema. See [OemBios-Catalog.md](OemBios-Catalog.md) |
| `Set-ServerCollectorConfig.ps1` | Sets the server subscription allow-list and grants read access to servers |
| `New-ServerReaderRole.ps1` | Creates the custom role that reads Arc machines and Azure VMs, and nothing else |
| `Deploy-ServerInventoryPolicy.ps1` | Installs the agent on Azure VMs and Arc machines through Azure Policy |
| `policy-config.*.json` | The four policy definitions the script above deploys |

## Before You Start

- PowerShell 7, and the Azure CLI signed in with `az login` to the right tenant.
- Azure Functions Core Tools v4 (`func`), to publish the code.
- The `Microsoft.Graph` PowerShell module, for `Add-MSIGraphPermissions.ps1` only.
- These roles:

| Task | Role you need |
|---|---|
| Function App, tables, DCE and DCR | Contributor on the resource groups and the workspace |
| Role assignments for the managed identity | User Access Administrator or Owner at the assignment scope |
| Graph permission | Privileged Role Administrator or Global Administrator |
| Policy | Resource Policy Contributor, plus User Access Administrator or Owner, at the policy scope |

All scripts can be run again safely. All of them except `Add-MSIGraphPermissions.ps1` support
`-WhatIf`.

**Placeholders.** The examples use placeholder values such as `your-function-app` and
`00000000-0000-0000-0000-000000000002`. Each script stops before it contacts Azure if one of
those is still in a parameter, also with `-WhatIf`.

**Active subscription.** The scripts that take `-Subscription` (or `-SubscriptionId`) make it the
active Azure CLI subscription, and it stays active afterwards.

## Deploy-FunctionApp.ps1

```powershell
./Deploy-FunctionApp.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
    -TenantID '00000000-0000-0000-0000-000000000001' -Location eastus `
    -ResourceGroup 'rg-your-function-app' -FunctionAppName 'your-function-app' `
    -LogAnalyticsWorkspaceId '<workspace-guid>'
```

`-WhatIf` works only for an app that already exists. For a new one it stops at the first missing
resource.

The default is a Consumption plan. For Elastic Premium add `-PlanSku EP1 -PlanName <name>`.
Settings you do not pass keep their current value.

## Add-MSIGraphPermissions.ps1

```powershell
./Add-MSIGraphPermissions.ps1 -TenantID '00000000-0000-0000-0000-000000000001' `
    -FunctionAppName 'your-function-app'
```

`Device.Read.All` is the only Graph role the app needs: `EndpointLogCollector` uses it to check
that a device exists and is enabled. In Cloud Shell, add `-UseDeviceCode`. Run the script once, and again if you recreate the managed
identity. A new role works only after the app's cached token is refreshed, which can take hours.
Until then `EndpointLogCollector` returns HTTP 500.

## Deploy-EndpointDcr.ps1

Run it once per config file.

| Config | `-SitePrefixes` | `-ImmutableIdAppSetting` | Suggested `-DcrName` |
|---|---|---|---|
| `dcr-config.Inventory.json` | `Workstations` | `EndpointDcrImmutableId` (default) | `dcr-enhanced-workstation-inventory` |
| `dcr-config.ServerInventory.json` | `Servers` | `ServerDcrImmutableId` | `dcr-enhanced-server-inventory` |
| `dcr-config.OemBios.json` | leave out | `OemBiosDcrImmutableId` | `dcr-enhanced-oembios` |

```powershell
./Deploy-EndpointDcr.ps1 -ConfigPath ./dcr-config.Inventory.json -SitePrefixes Workstations `
    -Subscription '00000000-0000-0000-0000-000000000002' `
    -ResourceGroup 'rg-your-data-collection' `
    -WorkspaceName 'your-log-analytics-workspace' -WorkspaceResourceGroup 'rg-your-monitoring' `
    -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
    -DceName 'dce-your-endpoint' -DcrName 'dcr-enhanced-workstation-inventory' -WhatIf
```

- `-ResourceGroup` is where the DCE and DCR are created. It must exist. Leave out
  `-WorkspaceResourceGroup` or `-FunctionAppResourceGroup` when they are the same group.
- **The prefix must match the agent.** Workstations send `Workstations_<Type>` and servers send
  `Servers_<Type>`. With another prefix, ingestion fails.
- **Always pass `-ImmutableIdAppSetting` for the server and BIOS configs.** The default would
  overwrite the workstation collector's setting.
- `-Force` deletes the tables and the DCR in the config and creates them again. **The data in those
  tables is lost.** Adding a column never needs it.

### Config Files

| Field | Meaning |
|---|---|
| `name` | Log type without prefix. Gives the stream `Custom-<Prefix>_<name>` |
| `tableName` | Table without prefix. Must end in `_CL` |
| `columns` | Table columns and types. `TimeGenerated` is added for you |
| `streamColumns` | Optional. Types as sent by the agent, when they differ from the table |
| `transformKql` | Runs on ingestion. Converts `streamColumns` types to `columns` types |
| `retentionInDays`, `totalRetentionInDays` | Optional, at the top level. Applies to every table in the file |

Column names and casing must match what the agent sends. A value without a matching column is
dropped without an error.

## Set-ServerCollectorConfig.ps1

```powershell
./Set-ServerCollectorConfig.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
    -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
    -ServerDcrImmutableId 'dcr-00000000000000000000000000000000' `
    -AllowedSubscriptions '00000000-0000-0000-0000-000000000002' `
    -RbacScope Subscription -RbacRole ServerReader -WhatIf
```

- `-AllowedSubscriptions` replaces the whole list. Pass every server subscription each time,
  separated by commas.
- `-RbacScope` is `ManagementGroup`, `Subscription` or `ResourceGroup`. The script help explains
  the trade-offs.
- `-RbacRole ServerReader` uses the custom role from `New-ServerReaderRole.ps1`, the least access that
  works. `-RbacRole Reader` needs no preparation, but the app can then read the configuration of
  everything in the scope.

```powershell
# Once, before -RbacRole ServerReader
./New-ServerReaderRole.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
    -AssignableScopes '/subscriptions/00000000-0000-0000-0000-000000000002'
```

## Host the Server Installers

Azure Policy installs the agent with the Custom Script Extension, which downloads the installer
from a URL. This example uses blob storage with a read-only SAS URL per file.

1. Fill in the configuration block at the top of both files in
   [deployment/servers](../../deployment/servers/README.md). It includes the address and SHA-256 value of
   the [module package](../../deployment/README.md#before-you-start-make-and-host-the-module-package).
2. Upload them: `ScheduledTask.ps1` as `ServerScheduledTask.ps1`, and `LinuxServerBootstrap.sh` under
   its own name, because the extension runs the Linux file by that name. Keep its LF line endings, or it
   will not start.

```powershell
$account = 'yourstorageaccount'
$container = 'installers'
$source = '../../deployment/servers'
$expiry = (Get-Date).ToUniversalTime().AddYears(1).ToString('yyyy-MM-ddTHH:mm:ssZ')
$key = az storage account keys list --account-name $account --query '[0].value' -o tsv

az storage container create --account-name $account --account-key $key --name $container
# Blob name = local file
$installers = [ordered]@{
    'ServerScheduledTask.ps1' = 'ScheduledTask.ps1'
    'LinuxServerBootstrap.sh' = 'LinuxServerBootstrap.sh'
}
$urls = foreach ($blob in $installers.Keys) {
    az storage blob upload --account-name $account --account-key $key --container-name $container `
        --name $blob --file "$source/$($installers[$blob])" --overwrite --output none
    az storage blob generate-sas --account-name $account --account-key $key --container-name $container `
        --name $blob --permissions r --https-only --expiry $expiry --full-uri -o tsv
}
```

`$urls[0]` is the Windows URL and `$urls[1]` the Linux URL.

Treat a SAS URL as readable by administrators of your environment: anyone who can read the policy
assignment can read it, and on Windows it is part of the extension's command line. It gives read
access to one installer, so put no secrets in the installers. Note the expiry date. After it,
new machines fail to install until you run the policy script with new URLs.

## Deploy-ServerInventoryPolicy.ps1

```powershell
./Deploy-ServerInventoryPolicy.ps1 -ScriptUri $urls[0] -ScriptUriLinux $urls[1] `
    -Scope Subscription -SubscriptionId '00000000-0000-0000-0000-000000000002' `
    -AssignmentLocation eastus -WhatIf
```

Leave out `-ScriptUriLinux` for Windows only. For a management group use
`-Scope ManagementGroup -ManagementGroupId <id>`.

The script creates the initiative `ei-server-inventory`, assigns it with its own managed identity,
and grants that identity Virtual Machine Contributor and Azure Connected Machine Resource
Administrator at the scope.

| Member | Machines | Extension |
|---|---|---|
| `azurevm` | Azure VMs, Windows | `Microsoft.Compute/CustomScriptExtension` |
| `arc` | Arc machines, Windows | `Microsoft.Compute/CustomScriptExtension` |
| `azurevm-linux` | Azure VMs, Linux | `Microsoft.Azure.Extensions/CustomScript` |
| `arc-linux` | Arc machines, Linux | `Microsoft.Azure.Extensions/CustomScript` |

- On Windows, the extension downloads the installer to `%ProgramFiles%\EnhancedInventoryBootstrap`, where
  only administrators can write, runs it and deletes it. It stops when that path is not a plain folder or
  does not belong to SYSTEM, Administrators or TrustedInstaller.
- The policy does not update servers that already have the extension, also not for a new module package.
- New machines get the agent after the next policy evaluation. Add `-CreateRemediation` to install
  it on existing machines as well.
- The policy checks that the extension succeeded, not that the agent still reports. Use the
  queries in [docs/Deployment.md](../../docs/Deployment.md#9-verify) for that.
- A machine holds only one Custom Script Extension of each type. If it already has one under
  another name, the install fails until you remove that extension.
- Changing the installer in storage does not reach machines that already have it. To install again,
  remove the extension from the machine. The policy then deploys it again.
