# Workbook Deployment

| File | Purpose |
|---|---|
| `workbooks.manifest.json` | **All values to change.** Maps each workbook folder to an Azure resource. |
| `Deploy-Workbooks.ps1` | Creates or updates the workbooks. Supports `-WhatIf` and `-Name`. |
| `Test-WorkbookQueries.ps1` | Runs every query of one workbook against your workspace and lists the panels that fail. Read-only. |

## Prerequisites

- PowerShell 7 and the Azure CLI, signed in with `az login`.
- To deploy: **Workbook Contributor** on the target resource group and read access to the workspace.
- To test: **Log Analytics Reader** on the workspace.

## Configure

In `workbooks.manifest.json`, set:

1. `subscriptionId`: the subscription for the workbook resources.
2. `defaultSourceId`: the full resource ID of your Log Analytics workspace.
3. `resourceGroup` and `guid` of each workbook. The `guid` is the resource name: take the name of the workbook that the Deploy to Azure button created, or make a new one with `[guid]::NewGuid()`.

Remove the entries you do not want. Both scripts stop before any Azure call while a placeholder remains.

Keep the `guid` values after that: a new GUID creates a second copy.

## Deploy

```powershell
# Preview
./Deploy-Workbooks.ps1 -WhatIf

# Create or update all workbooks
./Deploy-Workbooks.ps1

# One workbook (folder or display name, wildcards allowed)
./Deploy-Workbooks.ps1 -Name "software-inventory"
```

The script puts your workspace resource ID in place of the placeholder in the published copy. It does not change `workbook.json`. A new run overwrites edits made in the portal.

The workspace gallery filters by `category`. The manifest uses `workbook` for all entries; a workbook with another category does not appear in the same list.

## Test

`-WorkspaceId` is the workspace **customer ID** (a GUID), not the resource ID.

```powershell
./Test-WorkbookQueries.ps1 -WorkspaceId "<workspace customer ID>" -WorkbookPath "../software-inventory/workbook.json"
```

Known limits of the test:

- It joins each query into one line, so everything after a `//` comment is ignored. Most queries have a comment only before the last step (hiding identifiers), so that step is not tested.
- A panel that reads a table you do not have fails. See the README of each workbook.
