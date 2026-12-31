# Device Reporting & Coverage Workbook

Compares the devices you should have with the devices that report. Shows which devices never reported, which are stale, and the state of Linux servers.

**Part of this workbook needs tables that this package does not create.** Panels that read a missing table return an error; the rest of the workbook still works.

## What Works

| Tab | Panel | Needs |
|---|---|---|
| Linux Servers | All | This package only |
| Overview | Intune Windows Coverage, Reporting Status Breakdown | This package + `IntuneDevices` |
| Overview | Server Reporting Status | **`AzureServers_v2_CL`** |
| Device Reporting | Intune Windows Device Reporting Status | This package + `IntuneDevices` |
| Device Reporting | Azure VM and Arc Server Reporting Status | **`AzureServers_v2_CL`** |
| Device Compliance | Compliance State Breakdown | `IntuneDevices` |
| Device Compliance | Non-Compliant Devices and Failing Settings | **`IntuneDevices_v2_CL`** |
| Stale Devices | Stale Cleanup Candidates | This package + `IntuneDevices` |
| Autopilot Coverage | Autopilot Identities vs Intune | `IntuneDevices` + **`AutopilotDevices_v2_CL`** |
| Entra Coverage | Entra Windows Devices vs Intune Management | `IntuneDevices` + **`EntraDevices_v2_CL`** |

Tables in bold are not created by this package.

## Tables

| Table | Source |
|---|---|
| `Workstations_DeviceInventory_v2_CL`, `Servers_DeviceInventory_v2_CL`, `Servers_PlatformSecurityInventory_v2_CL` | This package |
| `IntuneDevices` | Microsoft: [Intune diagnostic settings](https://learn.microsoft.com/en-us/mem/intune/fundamentals/review-logs-using-azure-monitor), sent to the same workspace |
| `AzureServers_v2_CL`, `AutopilotDevices_v2_CL`, `EntraDevices_v2_CL`, `IntuneDevices_v2_CL` | Not included. Supply them with your own scheduled job, or delete the panels in edit mode |

To supply the missing tables, write one row per object per run (daily is enough). The queries keep the newest row per key and use these columns:

| Table | Key | Other columns used |
|---|---|---|
| `AzureServers_v2_CL` (Azure Resource Graph: VMs and Arc machines) | `ResourceId` | `Name`, `ResourceType`, `Status`, `PowerState`, `OSName`, `SubscriptionId`, `ResourceGroup` |
| `AutopilotDevices_v2_CL` (Microsoft Graph: Windows Autopilot device identities) | `Id` | `ManagedDeviceId`, `SerialNumber`, `Model`, `Manufacturer`, `GroupTag`, `EnrollmentState`, `DeploymentProfileAssignmentStatus`, `LastContactedDateTime` (datetime), `AzureADDeviceID` |
| `EntraDevices_v2_CL` (Microsoft Graph: Windows devices) | `AzureADDeviceID` | `DisplayName`, `TrustType`, `AccountEnabled` (boolean), `IsManaged` (boolean), `IsCompliant` (boolean), `ApproximateLastSignInDateTime` (datetime), `RegistrationDateTime` (datetime), `OperatingSystemVersion` |
| `IntuneDevices_v2_CL` (Microsoft Graph: managed devices) | `ManagedDeviceId` | `DeviceName`, `UserPrincipalName`, `ComplianceState`, `ComplianceFailedSettings` (dynamic array of `Policy`, `Setting`, `State`), `LastSyncDateTime` (datetime), `ComplianceGracePeriodExpiration` (datetime), `AzureADDeviceID` |

Columns without a type are strings. Every table also needs `TimeGenerated`.

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| Report window | 90 days | A device with no inventory record in this window counts as **Never reported**. |
| Stale (days) | 14 | Used on every tab. |
| Device filter | Empty | Partial match on device name, display name or serial number. |
| Identifiers | Hide | See the [workbooks README](../README.md). |
| Workspace | Placeholder | Edit mode only. Set at deployment. |
| New-enrollment grace (days) | 14 | Edit mode only. Devices enrolled within this period count as **New**, not as failing. |

## Notes

- Devices are matched by **name**: Intune `DeviceName`, Entra `DisplayName` or server `Name` against the inventory `ComputerName`. The text at the top of the workbook names `AzureADDeviceID` as the join key; the queries do not use it for that. Autopilot is matched on `ManagedDeviceId`.
- Linux servers need the `Platform` column, which the agent writes from version 1.2.0.
