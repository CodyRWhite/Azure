# Enhanced Analytics Function App

PowerShell Function App that receives Enhanced Inventory uploads. Two HTTP collectors check
the caller and forward each log to an Azure Monitor **Logs Ingestion** Data Collection Rule
(DCR). A timer collector publishes the latest BIOS version per device model. Everything the
app calls in Azure uses its **system-assigned managed identity**: there are no app
registrations and no stored secrets.

| Function | Trigger | What it does | Writes to |
|---|---|---|---|
| `EndpointLogCollector` | HTTP POST | Receives workstation inventory | `Workstations_*_v2_CL` |
| `ServerLogCollector` | HTTP POST | Receives server inventory (Azure Arc machines and native Azure VMs, Windows and Linux) | `Servers_*_v2_CL` |
| `OemBiosCatalogCollector` | Timer, Sundays 03:00 UTC | Looks up the latest BIOS/UEFI version for the Dell, HP, Lenovo and Surface models in your inventory | `OEMBIOSInformation_v2_CL` |

Runtime: Functions v4, PowerShell 7.6, Windows plan. `OemBiosCatalogCollector` needs Windows,
because it unpacks the Dell catalog with `expand.exe`.

To set everything up, follow the [guide](../../../docs/enhanced-inventory.md), or
[docs/Deployment.md](../docs/Deployment.md) to do it with scripts.
[Deploy/README.md](Deploy/README.md) describes each script and setting.

## What the Trust Gates Prove

Both HTTP collectors use the `anonymous` auth level. There is no function key, client
certificate or signed token, so anyone who can reach the URL can send a request. The
collectors decide what to accept from identifiers in the request body.

### EndpointLogCollector

| Check | What it proves | What it does not prove |
|---|---|---|
| Tenant ID in the request equals the `TenantID` app setting | The caller knows your tenant ID | Anything secret. Tenant IDs are easy to look up |
| Device ID in the request is a plain GUID (anything else gets 403 before any token or Graph request) | The value cannot change the Graph query | Anything about the device |
| Device ID in the request exists and is enabled in Microsoft Entra ID (Graph lookup) | The device ID belongs to a real, enabled device in your tenant | That the request came from that device, or that the inventory is true |

### ServerLogCollector

| Check | What it proves | What it does not prove |
|---|---|---|
| Tenant ID equals `TenantID`, **only when the request contains one** | The caller knows your tenant ID | Anything when the field is empty. An Azure VM without a managed identity sends no tenant ID, so an empty value is accepted |
| Subscription in the resource ID is in `AllowedServerSubscriptions` | The caller named a subscription you listed | That the caller has any access to it |
| Arc machine: Azure Resource Manager reports it as `Connected` | A machine with that resource ID exists and its agent is online | That the request came from that machine |
| Azure VM: Azure Resource Manager reports `provisioningState` as `Succeeded` | A VM with that resource ID exists | That the request came from that VM |
| Both: the machine ID in the request is the `vmId` that Azure Resource Manager reports. A request without one is refused | The caller knows the machine ID, a random value that isn't part of the resource ID | That the caller is that machine. Whoever can read the resource in Azure, or the inventory, can read the ID too |

In practice, someone who knows the right identifiers can write false rows to your inventory
tables. The collectors never return inventory data. Treat the tables as reporting data, not as
evidence for access decisions. If you need stronger proof, limit who can reach the app
(App Service access restrictions, or a gateway that checks client certificates).

A request body that isn't a JSON object with `LogPayloads` gets HTTP 400, and only POST is accepted.

Set `TenantID` before the app receives traffic: without it, the tenant check has nothing to
compare against.

## App Settings

These are all the settings the three collectors read.

| Setting | Read by | Set by |
|---|---|---|
| `TenantID` | EndpointLogCollector, ServerLogCollector | `Deploy-FunctionApp.ps1` |
| `DataCollectionEndpoint` | all three | `Deploy-EndpointDcr.ps1` |
| `DcrStreamNamePrefix` (default `Custom-`) | all three | `Deploy-EndpointDcr.ps1` |
| `EndpointDcrImmutableId` | EndpointLogCollector | `Deploy-EndpointDcr.ps1` |
| `ServerDcrImmutableId` | ServerLogCollector | `Deploy-EndpointDcr.ps1` |
| `OemBiosDcrImmutableId` | OemBiosCatalogCollector | `Deploy-EndpointDcr.ps1` |
| `AllowedServerSubscriptions` | ServerLogCollector | `Set-ServerCollectorConfig.ps1` |
| `LogAnalyticsWorkspaceId` (workspace GUID) | OemBiosCatalogCollector | `Deploy-FunctionApp.ps1` |
| `EndpointLogControl`, `AllowedEndpointLogNames` (optional) | EndpointLogCollector | `Deploy-FunctionApp.ps1` |
| `ServerLogControl`, `AllowedServerLogNames` (optional) | ServerLogCollector | `Deploy-FunctionApp.ps1` |

**Log names are checked.** The caller chooses them, and they become part of the ingestion address. Each
collector therefore accepts only the names of its own `dcr-config` file. `AllowedEndpointLogNames` and
`AllowedServerLogNames` replace that list: give the full names, prefix included, such as
`Workstations_DeviceInventory`, separated by commas. Setting `EndpointLogControl` or `ServerLogControl`
to `false` turns the list off; names with anything but letters, digits and underscores are refused even
then.

## Managed Identity Permissions

| Permission | Scope | Used by | Granted by |
|---|---|---|---|
| Microsoft Graph application role `Device.Read.All` | Tenant | EndpointLogCollector | `Add-MSIGraphPermissions.ps1` |
| Monitoring Metrics Publisher | Each DCR | all three | `Deploy-EndpointDcr.ps1` |
| The custom role *Enhanced Inventory Server Reader*, or Reader | Your server subscriptions | ServerLogCollector | `Set-ServerCollectorConfig.ps1` |
| Log Analytics Reader | The workspace | OemBiosCatalogCollector | By hand, see [OemBios-Catalog.md](Deploy/OemBios-Catalog.md) |

## How Ingestion Works

The agent sends one JSON document with a `LogPayloads` object. Each key in it is one log, named
`<Prefix>_<Type>`, for example `Workstations_AppInventory`. After the trust checks, the shared
module [EnhancedAnalytics.psm1](Modules/EnhancedAnalytics/EnhancedAnalytics.psm1) sends each log
to the DCR stream `Custom-<Prefix>_<Type>`.

- Logs over 1 MB are split into smaller batches, because the Logs Ingestion API accepts at most
  1 MB per call.
- One failed log does not stop the others. The response lists a result per log, and the HTTP
  status is 500 if any log failed.
- A new log type needs a table and a stream, and its name in the list of allowed log names: in the app
  setting, or in the `run.ps1` of the collector.
- A log that isn't on the list is skipped, and the response says `Logtype is not allowed`.

## Update the Code

`Deploy-FunctionApp.ps1` publishes the code. To publish again after a change, run this from the
`function-app` folder:

```powershell
func azure functionapp publish your-function-app --powershell
```

`.funcignore` keeps the `Deploy` folder out of the published app.

## Files

| Path | Content |
|---|---|
| `EndpointLogCollector/`, `ServerLogCollector/`, `OemBiosCatalogCollector/` | One folder per function: `function.json` (trigger) and `run.ps1` |
| `Modules/EnhancedAnalytics/` | Shared token, ingestion, retry and logging code |
| `host.json` | Host settings. The 10-minute timeout is there for the vendor catalog downloads |
| `profile.ps1` | Empty. No extra modules are loaded, and the automatic module download of Functions is off |
| `Deploy/` | Deployment scripts, table schemas and policy definitions |
| `test/` | Pester tests for the collectors and the shared module: `Invoke-Pester -Path .\test`. Not published |
