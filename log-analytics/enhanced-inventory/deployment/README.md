# Deployment

Everything that puts the `EnhancedInventory` module on a device and runs it once a day.

## Which Option to Use

| Devices | Use | Folder |
|---|---|---|
| Intune-managed Windows workstations | **Proactive Remediation** (recommended): Intune reports the result of every run | [workstations/proactive-remediation](workstations/proactive-remediation/README.md) |
| Windows workstations without Intune remediations | **Scheduled task**: Intune only installs it, Windows runs it | `workstations/scheduled-task/ScheduledTask.ps1` |
| Workstations that move from the scheduled task to the Proactive Remediation | **Cleanup**, once, before the change | [workstations/cleanup-remediation](workstations/cleanup-remediation/README.md) |
| Windows servers (Azure VM or Azure Arc) | **Scheduled task (servers)**, by hand or by Azure Policy | [servers](servers/README.md) |
| Linux servers (Azure VM or Azure Arc) | **systemd timer**, by hand or by Azure Policy | [servers](servers/README.md) |

Use one option per device. **Never assign Cleanup to devices that run the Proactive Remediation:** both use the
same registry marker and the same folders, so Cleanup would delete them and the inventory would be sent again
every cycle.

Deploy the Function App and the tables first (`..\function-app\Deploy\README.md`). A device that runs before
that only gets errors back.

## Before You Start: Make and Host the Module Package

The scripts do not contain the module. They download it as one zip file from a web server that you choose, check it,
and keep it on the device. It is downloaded again only when you configure another package.

1. Prepare `..\module` (its README lists what to change, such as the company name in the log path).
2. Make the package, after you've finished changing the module:

   ```powershell
   .\New-ModulePackage.ps1 -OutputFolder C:\Temp
   ```

   It writes `EnhancedInventory-<version>.zip` and shows the version, the file name and the SHA-256 value. The version
   comes from `ModuleVersion` in `EnhancedInventory.psd1`. The zip holds `EnhancedInventory.psd1` at the top level,
   `EnhancedInventory.psm1`, `LICENSE`, `Private` and `Public`; tests and documentation are left out. It works in
   Windows PowerShell 5.1 and PowerShell 7, but the two can give different SHA-256 values for the same module: use the
   value of the file that you upload.
3. Upload the zip to any **HTTPS** server that devices can read **without signing in**, for example a blob in Azure
   Storage, with public read access or with a read-only SAS address for this one file. An `http://` address is refused.
4. Put the address and the SHA-256 value into the scripts (`$ModulePackageUrl` and `$ModulePackageSha256`).
5. Check it from a device or a private browser window: the address must download the zip, not show a sign-in page.

Devices need outbound HTTPS access to that server and to your Function App. Linux servers also need
`packages.microsoft.com` when PowerShell 7 is not installed yet.

### Update the Module

1. Raise `ModuleVersion` in `EnhancedInventory.psd1`, make a new package and upload it under its new name. Leave the old
   file in place until all devices have changed.
2. Change `$ModulePackageUrl` and `$ModulePackageSha256` in the scripts, and raise `$appVersion` in the scheduled-task
   scripts.
3. **Deploy the scripts again.** The values are written into the script on the device, so a new file on the server alone
   changes nothing.

| Option | How the new version gets to the device |
|---|---|
| Proactive Remediation | Upload the changed `Remediation.ps1` to Intune |
| Scheduled task, Intune platform script | Upload the changed script; Intune runs a changed script again |
| Scheduled task, Intune Win32 app | Upload the new package and set the detection rule to the new `$appVersion` |
| Servers | See [servers/README.md](servers/README.md#update) |

The next run installs the new version and then removes the old one. When the new package cannot be downloaded or does not
have the configured SHA-256 value, the run stops with an error; it does not use the old version.

### Security

- **What the SHA-256 value protects:** a device runs only the exact file that you configured. A file that was changed on
  the web server or on the way is refused before anything is extracted.
- **What it does not protect:** it says nothing about what is in the package, and it is only as trustworthy as the script
  that carries it. Whoever can change the script in Intune, in the policy's storage container or on the device can change
  the value too. Review module changes before you make a package, and keep the list of people who can change the scripts
  short.
- **Signing is an option.** You can sign the scripts and the module files with your own code-signing certificate and enforce
  signatures (Intune signature check, App Control for Business). Sign the module files before you make the package. The
  installers save the task script and the uninstaller unsigned on the device; sign or allow those separately.
- **On Windows, everything that is run is stored under `%ProgramFiles%\<company name>\Enhanced Inventory`, where only
  administrators can write.** Before the module is loaded, the scripts check that no file or folder there is a junction or
  symbolic link and that each one belongs to SYSTEM, Administrators or TrustedInstaller. If not, the run stops with a
  message that names the file. Do not give users write access to `%ProgramFiles%\<company name>`.
- **The configured address can be read on the device** by local users, and an SAS token is part of it. Use a token that only
  reads this one file, and keep secrets out of the module. The part after `?` is never written to a log.

## Configuration Values

Every script has one block marked `CONFIGURATION` at the top. Change the values only there; the installers write
them into the scripts they save on the device. A script that still holds a placeholder stops with a message
before it changes or contacts anything.

| Value | Windows scripts | Linux script | Example |
|---|---|---|---|
| Company name (folder and registry key) | `$CompanyName` | `COMPANY_NAME` | `Contoso` |
| Folder name on Linux, lower case, no spaces | - | `COMPANY_FOLDER` | `contoso` |
| Collector address | `$AzureFunctionURL` | `FUNCTION_URL` | `https://<function app>.azurewebsites.net/api/EndpointLogCollector` |
| Address of the module package | `$ModulePackageUrl` | `MODULE_PACKAGE_URL` | `https://<storage account>.blob.core.windows.net/packages/EnhancedInventory-1.0.0.zip` |
| SHA-256 value of the package, 64 hexadecimal characters | `$ModulePackageSha256` | `MODULE_PACKAGE_SHA256` | as shown by `New-ModulePackage.ps1` |
| Version of the installer, shown in Add/Remove Programs | `$appVersion` (scheduled tasks) | - | `1.3.0.0` |
| Support link | `$urlInfo` (scheduled tasks) | `COMPANY_SUPPORT_URL` | `https://support.contoso.com` |
| Icon for Add/Remove Programs, optional | `$iconURL` (scheduled tasks) | - | empty: no icon |
| Vendor downloads: install vendor modules, download HP dock firmware packages | `$AllowVendorDownloads` (workstations) | - | `$false`: off. See [what it changes](../module/README.md#changes-the-module-makes-on-a-device) |
| Hours before a new upload is due | `$IntervalHours` (`proactive-remediation\Detection.ps1`) | - | `20` |

- Use the **same company name in every script**, also in Detection and Cleanup. It must be valid as a Windows
  folder name. Use it in the module too: the module writes its log to a folder with the company name, and Cleanup and
  the uninstaller look for that folder.
- Workstations send to `EndpointLogCollector`, servers to `ServerLogCollector`.
- The table prefix (`Workstations` or `Servers`, parameter `-CustomLogs`) is fixed in the scripts. It must match
  the `-SitePrefixes` value used when the tables were created.
- The support link is not checked for a placeholder; it is only shown to people.

## Workstations: Proactive Remediation, Step By Step

Intune remediations need a Windows Enterprise (or equivalent) license; check Microsoft's current requirements.

1. Fill in the `CONFIGURATION` block of `Detection.ps1` and `Remediation.ps1` in
   `workstations\proactive-remediation`.
2. In the Intune admin center open **Devices > Scripts and remediations** and create a script package.
3. Upload `Detection.ps1` as the detection script and `Remediation.ps1` as the remediation script.
4. Set:
   - **Run this script using the logged-on credentials: No** (the scripts must run as SYSTEM)
   - **Enforce script signature check: No**, unless you sign the scripts yourself
   - **Run script in 64-bit PowerShell: Yes** (a 32-bit host reads and writes a different part of the registry)
5. Assign it to a small **device** group with a **daily** schedule. If you run it more or less often, change
   `$IntervalHours` so that it stays a few hours below the interval.
6. Check the result as described under [Verify](#verify), then widen the assignment.

After a change to one of the scripts, upload it to Intune again. The same goes for a new module version, because its
address and SHA-256 value are in `Remediation.ps1`.

## Workstations: Scheduled Task, Step By Step

`ScheduledTask.ps1` must run as SYSTEM in 64-bit PowerShell. Under another account it ends without doing anything
and without an error.

1. Fill in the `CONFIGURATION` block of `workstations\scheduled-task\ScheduledTask.ps1`.
2. Deploy it in one of these ways:
   - **Intune platform script** (**Devices > Scripts and remediations > Platform scripts**): logged-on credentials
     **No**, signature check **No**, 64-bit PowerShell host **Yes**. Assign it to a device group.
   - **Intune Win32 app**, install behavior **System**. The Intune agent starts 32-bit processes, so call the
     64-bit host explicitly:

     ```text
     Install:    %SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File ScheduledTask.ps1
     Uninstall:  %SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%ProgramW6432%\<company name>\Enhanced Inventory\EI-Uninstall.ps1"
     Detection:  registry key HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\43cf8454-8476-4f43-92c4-21bed3752e60
                 value DisplayVersion, version comparison, equal to $appVersion in the script
     ```
3. The installer creates the task `AzureDeviceInventory` (daily at 12:00 with up to 30 minutes random delay, as
   SYSTEM) and starts it once.

Raise `$appVersion` with every change in the script, also when only the module package changes. It is the value that the
detection rule compares, so a Win32 app installs again only when it is different.

**Update from an older version:** the installer replaces the old task. It first writes the files and registers the new
task; when any of that fails, the old task stays and keeps running. Older versions kept their files under
`%ProgramData%\<company name>\Powershell\Scripts\Enhanced Inventory v2`. Nothing there is used any more; the uninstaller and
Cleanup remove it. In a Win32 app, change the uninstall command to the one above.

## Servers

- **By hand:** fill in the `CONFIGURATION` block, then run `servers\ScheduledTask.ps1` as SYSTEM (Windows) or
  `bash LinuxServerBootstrap.sh` as root (Linux).
- **At scale:** Azure Policy installs it on all Azure VMs and Arc machines, with
  `..\function-app\Deploy\Deploy-ServerInventoryPolicy.ps1`.

Both routes, and the optional daily remediation runbook, are described in [servers/README.md](servers/README.md).

## Verify

| What | Workstation, Proactive Remediation | Workstation, scheduled task | Windows server | Linux server |
|---|---|---|---|---|
| Schedule | Intune, device status of the script package | task `AzureDeviceInventory` | task `AzureDeviceInventory` | `systemctl list-timers enhanced-inventory.timer` |
| Run log | Intune, remediation output | `<logs>\inventoryrun_*.log` | `<logs>\inventoryrun_*.log` | `/var/log/<company folder>/enhancedinventory/InventoryRun.log` |
| Installed module | `<folder>\Module\<version>-<start of the SHA-256 value>` | same | same | `/opt/<company folder>/enhancedinventory/module/<version>-<start of the SHA-256 value>` |
| Last successful upload | `LastSuccess` in `HKLM:\SOFTWARE\<company name>\EnhancedInventory` | same key | `LastSuccess` in `HKLM:\SOFTWARE\<company name>\EnhancedInventory\Server` | `/var/lib/<company folder>/enhancedinventory/last-success` |

- `<folder>` is `%ProgramFiles%\<company name>\Enhanced Inventory` (always the 64-bit Program Files folder).
- `<logs>` is `%APPDATA%\<company name>\EnhancedInventory` of the account that runs the script. For SYSTEM that is
  `C:\Windows\System32\config\systemprofile\AppData\Roaming\<company name>\EnhancedInventory`; open it as an administrator.
  Windows redirects a 32-bit process to `C:\Windows\SysWOW64\config\...` instead, so use 64-bit PowerShell everywhere.
- Each run writes its own file, named `<kind>_<yyyyMMdd_HHmmss>_<process ID>.log`: `install_*.log` for the installer and
  `inventoryrun_*.log` for the daily task. Of each kind, 30 files and 30 days are kept. A log that cannot be written never
  stops a run. The module writes its own log to the same folder; see `..\module\README.md`.

```powershell
Get-ScheduledTask -TaskName AzureDeviceInventory | Get-ScheduledTaskInfo
Get-ItemProperty "HKLM:\SOFTWARE\<company name>\EnhancedInventory"
```

A good run prints `OK:` for every table. Then look for the device in the `Workstations_DeviceInventory_v2_CL` or
`Servers_DeviceInventory_v2_CL` table. The first rows of a new table can take a while to appear.

### Exit Codes

| Script | 0 | 1 |
|---|---|---|
| `proactive-remediation\Detection.ps1` | last upload is recent enough | upload is due, no marker yet, or not configured |
| `proactive-remediation\Remediation.ps1` | uploaded, or nothing to send yet (device joined less than a day ago) | download, collection or upload failed, or not configured |
| `cleanup-remediation\Detection.ps1` | device is clean | something was found, or not configured |
| `cleanup-remediation\Remediation.ps1` | everything was removed | something is left, or not configured |
| `ScheduledTask.ps1` (both) | installed, **or not run as SYSTEM** | not configured, or the installation failed |
| `LinuxServerBootstrap.sh` | installed; the first upload may still have failed | installation failed or not configured (other non-zero values are possible) |

The Windows task itself ends with 0 even when an upload fails. Judge it by the log and the marker, not by its last
result.

### Common Problems

- **`The module package could not be downloaded`:** the address is wrong, needs a sign-in, or its SAS token has expired.
- **`does not have the configured SHA-256 value`:** the file is not the one that you configured, the download was cut short,
  or the server returned a sign-in page. Compare the value with `Get-FileHash` for the uploaded file.
- **`EnhancedInventory.psd1 is not at the top level`:** make the zip with `New-ModulePackage.ps1`, not by hand.
- **`is owned by ...` or `is a junction or symbolic link`:** something under `%ProgramFiles%\<company name>` was not created by
  SYSTEM or an administrator. Find out where it comes from, then remove it or correct the owner.
- **403 from the collector:** the device is not known or not enabled in your tenant, or the server's
  subscription is not in the allowed list of the Function App, or the server's machine ID is not the one that Azure knows.

## Uninstall

| Option | How |
|---|---|
| Proactive Remediation | Remove the assignment in Intune, then delete `<folder>`, `<logs>` and `HKLM:\SOFTWARE\<company name>\EnhancedInventory`. When the assignment is gone, the Cleanup remediation can do this for you. |
| Scheduled task (workstation or server) | Uninstall `<company name> Device Inventory` from Add/Remove Programs as an administrator, or run `EI-Uninstall.ps1` in `<folder>` from an elevated prompt. Without elevation it removes nothing and shows no error. For many workstations, use Cleanup. |
| Linux | See [servers/README.md](servers/README.md#uninstall) |

Remove the Intune assignment or the policy assignment first, or the installer comes back. The uninstaller also removes
the logs of SYSTEM and of the account that runs it, and the files of older versions. A downloaded icon stays on the
device. Data already in Log Analytics is not touched.
