# OEM BIOS Catalog

`OemBiosCatalogCollector` is a timer function that writes the latest published BIOS/UEFI version
for each device model in your inventory to `OEMBIOSInformation_v2_CL`. Join that table to
`Workstations_DeviceInventory_v2_CL` to find devices with out-of-date firmware.

It is optional. The rest of the solution works without it.

## Before You Start

- The Function App is deployed ([README.md](README.md)).
- `Workstations_DeviceInventory_v2_CL` exists. The function reads your device models from it, so
  it writes nothing until workstations have reported.
- The app can reach `downloads.dell.com`, `ftp.ext.hp.com`, `download.lenovo.com` and
  `support.microsoft.com`.

Run the commands below from the `function-app/Deploy` folder. Replace every `your-...` value and
the subscription ID first: `Deploy-EndpointDcr.ps1` stops if one is left.

## 1. Create the Table and DCR

The catalog is the same for every device, so the table has no prefix. Do not pass
`-SitePrefixes`.

```powershell
./Deploy-EndpointDcr.ps1 -ConfigPath ./dcr-config.OemBios.json `
    -ImmutableIdAppSetting OemBiosDcrImmutableId `
    -Subscription '00000000-0000-0000-0000-000000000002' `
    -ResourceGroup 'rg-your-data-collection' `
    -WorkspaceName 'your-log-analytics-workspace' -WorkspaceResourceGroup 'rg-your-monitoring' `
    -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
    -DceName 'dce-your-endpoint' -DcrName 'dcr-enhanced-oembios' -WhatIf
```

Remove `-WhatIf` once the plan looks right. The script also grants the managed identity
Monitoring Metrics Publisher on the DCR and sets `OemBiosDcrImmutableId`,
`DataCollectionEndpoint` and `DcrStreamNamePrefix`.

## 2. Let the Function Read the Workspace

The function queries the workspace for your device models, so its managed identity needs Log
Analytics Reader there. It also needs the workspace GUID (not the resource ID) as an app setting.

```powershell
$subscription = '00000000-0000-0000-0000-000000000002'
$identity = az functionapp identity show --subscription $subscription `
    -g 'rg-your-function-app' -n 'your-function-app' --query principalId -o tsv
$workspace = az monitor log-analytics workspace show --subscription $subscription `
    -g 'rg-your-monitoring' -n 'your-log-analytics-workspace' | ConvertFrom-Json

az role assignment create --assignee-object-id $identity --assignee-principal-type ServicePrincipal `
    --role 'Log Analytics Reader' --scope $workspace.id
az functionapp config appsettings set --subscription $subscription `
    -g 'rg-your-function-app' -n 'your-function-app' `
    --settings "LogAnalyticsWorkspaceId=$($workspace.customerId)" --output none
```

Role assignments can take a few minutes to work.

## 3. Run It and Check the Result

The schedule in `OemBiosCatalogCollector/function.json` is `0 0 3 * * 0`: Sundays at 03:00 UTC.
To run it now, open the function in the Azure portal and select **Code + Test**, then **Test/Run**.

```kusto
OEMBIOSInformation_v2_CL
| summarize arg_max(TimeGenerated, *) by OEM, SKU
| project OEM, SKU, Model, OEMVersion, OEMDate, CatalogSource
```

## Compare with Installed Firmware

The key that matches a device to the catalog depends on the vendor: HP uses `SystemSKU` (the
board ID), the others use `SystemSkuNumber`.

```kusto
let Latest = OEMBIOSInformation_v2_CL
    | summarize arg_max(TimeGenerated, OEMVersion, OEMDate) by SKU
    | project SKU, OEMVersion, OEMDate;
Workstations_DeviceInventory_v2_CL
| summarize arg_max(TimeGenerated, *) by ComputerName
| extend SKU = iff(Manufacturer has "HP" or Manufacturer has "Hewlett", SystemSKU, SystemSkuNumber)
| join kind=leftouter Latest on SKU
| project ComputerName, Manufacturer, Model, BiosVersion, BiosDate, OEMVersion, OEMDate
```

Vendors write versions differently in the catalog and on the device, so compare the two columns
by eye before you build a rule on them.

## Where the Data Comes From

| Vendor | Source | `CatalogSource` |
|---|---|---|
| Dell | `CatalogPC.cab`, matched on the system ID | `DellCatalog` |
| HP | One XML file per board ID | `HPCatalog` |
| Lenovo | `<SKU>_Win10.xml`, then the BIOS package it points to | `LenovoCatalog` |
| Surface | Surface update history pages on support.microsoft.com, matched on the model name | `SurfaceUpdateHistory` |

## Limits

- A model the vendor does not list gets no row. The function logs a warning for HP, Lenovo and
  Surface, and nothing for Dell.
- The Lenovo file name is built from `SystemSkuNumber`. A device that reports anything other than
  the name Lenovo uses for its catalog file gets no row.
- Surface data is read from web pages. If Microsoft changes the layout, Surface rows stop and the
  function logs a warning or an error. The other vendors are not affected.
- A Surface page that covers two variants, such as Surface Pro 9 and Surface Pro 9 with 5G, gives
  the highest version of the two.
- Rows are kept for 10 days. Change `retentionInDays` and `totalRetentionInDays` in
  `dcr-config.OemBios.json` and run step 1 again to keep them longer.
