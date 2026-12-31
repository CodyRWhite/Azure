# Device Inventory Workbook

Hardware, OS, TPM, BitLocker, disk, monitor, dock and configuration details for every device that reports, plus collection health and data freshness.

## Tables

| Table | Created by this package | Used by |
|---|---|---|
| `<Prefix>_DeviceInventory_v2_CL` | Yes | Overview, Inventory, Hard Drive Health, BIOS Compliance, Monitors, Data Freshness, and joins on the TPM tab |
| `<Prefix>_PlatformSecurityInventory_v2_CL` | Yes | TPM & Secure Boot, BitLocker, Security Rollup, Data Freshness |
| `<Prefix>_SystemConfigInventory_v2_CL` | Yes | Local Groups, Environment, System Config, Data Freshness |
| `<Prefix>_DockHealthInventory_v2_CL` | Yes, workstations only | Docks, Data Freshness |
| `<Prefix>_CollectionMetadata_v2_CL` | Yes | Collection Health, Data Freshness |
| `<Prefix>_AppInventory_v2_CL`, `<Prefix>_ServicesInventory_v2_CL` | Yes | Data Freshness |
| `<Prefix>_BatteryHealthInventory_v2_CL`, `<Prefix>_BIOSSettingInventory_v2_CL` | Yes, workstations only | Data Freshness |
| `OEMBIOSInformation_v2_CL` | Yes, by the OEM BIOS catalog collector | BIOS Compliance |
| `Usage` | Built in | Inventory Scope list, scope comparison |

With the `Servers_` scope, the Docks tab returns an error because servers have no dock table. The Data Freshness tab lists such tables as **Not provisioned**.

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| Time Range | 7 days | The agent runs once a day, so 7 days also covers devices that missed a run. |
| Log Analytics Workspace | Placeholder | Set at deployment. |
| Inventory Scope (`TablePrefix`) | `Workstations_` | Every query builds its table name from this one value. |
| Seeded Scopes (`SeededPrefixes`) | `"Servers_","Workstations_"` | Edit mode only. Scopes that must always be selectable, also before they receive data. Scopes with data are found automatically. |
| Device Name Filter | Empty | Partial match. |
| Stale After (hours) | 48 | Data Freshness tab. |
| Identifiers | Hide | See the [workbooks README](../README.md). |

## Change Before Use

The Local Administrator Compliance section ships with example names and example SIDs, so every device shows as non-compliant. Set your own values in **both** queries (Admin Compliance Summary and Non-Compliant Devices):

- `ApprovedAdmins`: accounts that must be, and may be, in the local Administrators group.
- `IgnoredAdmins`: groups and Entra role SIDs (`S-1-12-1-...`) to leave out of the check. Copy the SIDs from the Administrators Group Membership grid.

## Notes

- Queries keep the newest record per device: `arg_max(TimeGenerated, *) by ComputerName`.
- Start with the Data Freshness tab. It shows whether each table is receiving data.
- `Memory` is in whole GB on Windows and Linux.
- The environment variables show names only. Values stay empty unless the agent runs with `-IncludeEnvironmentValues`.
- The **RunAs** (Scheduled Tasks) and **Default** (Printers) columns stay empty: the agent does not collect them.
