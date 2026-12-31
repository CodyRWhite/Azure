# Workstations: Proactive Remediation

Collects the inventory of an Intune-managed workstation and uploads it to the workstation collector. The
remediation installs the configured `EnhancedInventory` module package when it is not there yet, runs
`Start-EnhancedInventory -CollectAll` and records the time of the last successful upload.

Set-up steps, configuration values and the security notes are in [../../README.md](../../README.md).

| | |
|---|---|
| **Detection** | `Detection.ps1`: exit 0 when the last upload is less than 20 hours old, exit 1 when an upload is due (also when there is no marker yet) |
| **Remediation** | `Remediation.ps1`: install the module package if needed, collect, upload; exit 0 success (or nothing to send yet), exit 1 failure |
| **Table prefix** | `-CustomLogs "Workstations"` (must match the `-SitePrefixes` value of the tables and your reports) |
| **Collector** | `EndpointLogCollector` |
| **Run as** | SYSTEM (logged-on credentials: No). The inventory needs elevated WMI, TPM and BitLocker access and HKLM |
| **64-bit PowerShell** | Yes |
| **Schedule** | Daily; the 20-hour threshold (`$IntervalHours`) assumes a daily run |
| **Assignment** | A group of workstation devices |

## Configure

- `Detection.ps1`: `$CompanyName`, `$IntervalHours`
- `Remediation.ps1`: `$CompanyName`, `$AzureFunctionURL`, `$ModulePackageUrl`, `$ModulePackageSha256`, and `$AllowVendorDownloads` if you
  want Dell BIOS settings and HP dock firmware (see [what it changes](../../../module/README.md#changes-the-module-makes-on-a-device))

`$CompanyName` must be the same in both. While a placeholder is left, both scripts exit 1 with a message that names
the value; the remediation then changes nothing.

## What It Leaves on the Device

- Module: `%ProgramFiles%\<company name>\Enhanced Inventory\Module\<version>-<start of the SHA-256 value>`. It is
  downloaded once, checked against `$ModulePackageSha256`, and removed after a newer version has been installed.
- Module log: `%APPDATA%\<company name>\EnhancedInventory`, in the SYSTEM profile
  (`C:\Windows\System32\config\systemprofile\AppData\Roaming`). A 32-bit process is redirected to `SysWOW64`, so keep
  **64-bit PowerShell: Yes**. The remediation itself writes no log; its output is in Intune.
- Success marker: `HKLM:\SOFTWARE\<company name>\EnhancedInventory\LastSuccess` (ISO time stamp). Detection only
  reads this value and makes no network calls.

An empty result (the device joined the tenant less than a day ago) exits 0 without a marker, so it is tried again
in the next cycle. A result that contains `FAIL` exits 1.

The run stops before the module is loaded when a file or folder in the program folder is a junction or symbolic link or does
not belong to SYSTEM, Administrators or TrustedInstaller.

## Notes

- Upload the scripts to Intune again after you change them, also for a new module version.
- Older versions kept the module under `%ProgramData%\<company name>\Powershell\Scripts\Enhanced Inventory v2`. That folder is
  not used any more and can be deleted.
- Do not run the scheduled task on the same devices. To move a device from the scheduled task to this remediation,
  run [Cleanup](../cleanup-remediation/README.md) first, **remove its assignment**, then assign this one.
