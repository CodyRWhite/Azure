# Workstations: Cleanup

Removes everything the **scheduled-task** versions of Enhanced Inventory left on a device, so that it can move to the
Proactive Remediation.

> **Do not assign Cleanup to devices that run the inventory Proactive Remediation.** Both use the same registry
> marker, the same program folder and the same log folder. Cleanup would delete them, and the inventory would be sent
> again every cycle.

| | |
|---|---|
| **Detection** | `Detection.ps1`: exit 0 when the device is clean, exit 1 when anything is found (the output lists it) |
| **Remediation** | `Remediation.ps1`: removes it and checks again; exit 0 clean, exit 1 when something is left (Intune tries again) |
| **Run as** | SYSTEM (logged-on credentials: No) |
| **64-bit PowerShell** | Yes |
| **Schedule** | Once, or daily until all devices are clean |
| **Assignment** | Only devices that had the scheduled task and do not have the Proactive Remediation yet |

## Configure

Set `$CompanyName` in both scripts to the value used in the scheduled-task installer. While the placeholder is left,
both scripts exit 1 with a message and remove nothing.

## What It Removes

1. The `AzureDeviceInventory` scheduled task, and any task whose action refers to `AzureDeviceInventory` or
   `Enhanced Inventory`.
2. The folder `%ProgramFiles%\<company name>\Enhanced Inventory` (scripts and module).
3. The log folder `%APPDATA%\<company name>\EnhancedInventory` **of the account that runs Cleanup.** As SYSTEM this is the
   SYSTEM profile only. Logs in a user's profile, from a run by hand, stay there.
4. What older versions left under `%ProgramData%\<company name>`:
   - the folders `Enhanced Inventory v2`, `Enhanced Inventory` and `cache\Modules\EnhancedInventory` in `Powershell\Scripts`
   - the folder `EnhancedInventory\logs`
   - these files anywhere under `Powershell\Scripts`: `AzureDeviceInventory.ps1`, `AzureDeviceInventory-VBSHelper.vbs`,
     `EI-Uninstall.ps1`, `InventoryRun.log`. Other scripts are left alone.
5. The registry key `HKLM:\SOFTWARE\<company name>\EnhancedInventory` with its sub-keys.
6. The Add/Remove Programs entry (product code with and without braces, 64-bit and 32-bit registry).
7. The old installer log `AzureDeviceInventoryLoggingScheduledTask.log` in `%TEMP%` and `%windir%\Temp`.

Company folders under `%ProgramFiles%` and `%APPDATA%` are removed only when they are empty.

## Notes

- An icon downloaded by the installer (`%SystemRoot%\System32\<company name>.ico`) stays.
- Detection and Remediation use the same lists, so a device is reported as clean exactly when nothing is left. Cleanup
  writes no log on the device, because Detection would find it; read the output in Intune.
- A junction or symbolic link is removed itself, never what it points to. When the company folder itself is a link, nothing
  behind it is removed and the result stays "incomplete" until someone has looked at it.
- The names in these scripts match the installers. If you change a task, folder or product code there, change it here
  as well.
- The scripts also recognize the server installer's footprint, but Intune remediations do not reach servers. Use the
  uninstaller there.
