# Software Inventory Workbook

Installed applications: version compliance, application search, device lookup, required software gaps and recent installs.

## Tables

| Table | Created by this package |
|---|---|
| `Workstations_AppInventory_v2_CL` | Yes |
| `Servers_AppInventory_v2_CL` | Yes |

No other table is needed.

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| Time Range | 7 days | The agent runs once a day, so 7 days also covers devices that missed a run. |
| Log Analytics Workspace | Placeholder | Set at deployment. |
| Inventory Table (`TableName`) | `Workstations_AppInventory_v2_CL` | Lists every table whose name ends in `AppInventory_v2_CL` and that has data. |
| Identifiers | Hide | See the [workbooks README](../README.md). |

Tabs have their own filters for computer, application, publisher and application type.

## Change Before Use

The Required Software Gaps tab ships with example application names, so every device shows gaps. Edit the `RequiredApps` array in **both** queries of that tab. An installed application counts when its name **starts with** the listed name; case is ignored.

## Notes

- Queries keep the newest record per device and application: `arg_max(TimeGenerated, ...) by ComputerName, AppName`. An application that was removed still shows until its last record is outside the time range.
- Version comparison is numeric and handles up to four segments. Keep each segment after the first below 1000 for a reliable result; larger build numbers can carry over into the segment before.
