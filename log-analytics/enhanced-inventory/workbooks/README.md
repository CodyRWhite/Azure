# Workbooks

Three Azure Monitor workbooks for the data that Enhanced Inventory sends to Log Analytics. The [Deploy to Azure button](../../../docs/enhanced-inventory.md) creates them; this page is for changing them or installing them by hand.

| Folder | Gallery name | Works with this package alone? |
|---|---|---|
| [device-inventory](device-inventory/README.md) | Device Inventory Dashboard | Yes. The BIOS Compliance tab needs the OEM BIOS collector (included in the Function App). |
| [software-inventory](software-inventory/README.md) | Software Inventory Dashboard | Yes |
| [device-reporting-coverage](device-reporting-coverage/README.md) | Device Reporting & Coverage | Partly. The Linux Servers tab works; most other panels need `IntuneDevices`, and some need directory tables that this package does not create. |

For Windows update compliance, see the [dashboard by MSEndpointMgr](https://msendpointmgr.com/2022/09/14/windows-update-compliance-dashboard-v8-0/) and the later version by [Timothy Gruber](https://timothygruber.com); it isn't part of this package.

Tables are named `<Prefix>_<Type>_v2_CL`, where the prefix is `Workstations` or `Servers`.

## Install

Scripted: fill in `Deploy/workbooks.manifest.json` and run `Deploy/Deploy-Workbooks.ps1`. See [Deploy/README.md](Deploy/README.md).

By hand:

1. In `workbook.json`, replace every occurrence of the placeholder below with the resource ID of your workspace.
2. Azure portal > **Monitor** > **Workbooks** > **+ New** > **Advanced Editor** (`</>`).
3. Paste the file, select **Apply**, then **Save**.

```text
/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-your-monitoring/providers/Microsoft.OperationalInsights/workspaces/your-log-analytics-workspace
```

## Example Values to Change

| Workbook | Where | What |
|---|---|---|
| Device Inventory | Local Groups tab, two queries | `ApprovedAdmins` and `IgnoredAdmins` |
| Software Inventory | Required Software Gaps tab, two queries | `RequiredApps` |

## Identifiers Are Hidden By Default

Each workbook opens with **Identifiers** set to **Hide Identifiers**, which replaces device names with `DEV-` and a hash in the main grids. Set it to **Show Identifiers** for normal work. It is a display aid for demos and screenshots, not a security control: some columns (for example last logon name, managed device name and Intune or Entra device IDs) and the device pickers are not covered.
