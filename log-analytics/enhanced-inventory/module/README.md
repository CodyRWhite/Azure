# Enhanced Inventory (Module)

Enhanced Inventory is a cross-platform PowerShell module that collects device, application,
service, security and OEM-hardware inventory and sends it as JSON to an Azure Function App.
The Function App forwards each part to an Azure Monitor Data Collection Rule (DCR), which writes
it to custom Log Analytics tables named `<Prefix>_<Type>_v2_CL`.

This folder is the **agent**. The other parts of the solution are:

| Folder | Content |
|--------|---------|
| [..\function-app](../function-app) | The receiving Function App and the scripts that create the tables and DCRs |
| [..\deployment](../deployment) | Intune remediations, scheduled-task installers and the Linux bootstrap that run this module |
| [..\docs](../docs) | Guides (see [Documentation](#documentation)) |

> Based on MSEndpointMgr's [Enhanced Inventory](https://msendpointmgr.com/2022/01/17/securing-intune-enhanced-inventory-with-azure-function/).
> The HP collectors derive from work by Gary Blok and Dan Felman (HP Inc.). See [License](#license-and-attribution).

---

## Supported Platforms

| Target | Where the device identity comes from | HP / Dell / Lenovo / Surface collectors |
|--------|--------------------------------------|------------------------------------------|
| Intune / Entra-joined laptops and desktops | CloudDomainJoin and Intune enrollment registry keys | run on matching physical hardware |
| Azure Arc-enabled Windows servers | `azcmagent` | skipped |
| Linux servers (Azure Arc or native Azure VM) | `azcmagent` or the Azure Instance Metadata Service (IMDS) | skipped |
| Virtual machines | Entra, Arc or IMDS, as applicable | skipped |

The module detects the platform, the form factor and the management plane first, then adapts what
it collects. On Linux the collectors read `/sys`, `/proc`, systemd and the package database
(Debian/Ubuntu, RHEL/Rocky/Oracle and SUSE families) and return the same property names plus
a few Linux-only ones, so Windows and Linux rows share one table. Linux device and security rows
carry `Platform = Linux`.

A device that has no identity from any of these sources still runs, but it is sent as
`NotJoinedToTenant`, and the shipped Function App collectors validate the caller.

---

## Change These Names

The module does **not** check for placeholders: if you leave them, it works and simply logs to a
folder called `YourCompany`. Replace the company name before you deploy. Use the same name as the
`CompanyName` / `COMPANY_NAME` value in the scripts under [..\deployment](../deployment).

| File and line | Value | Used for |
|---------------|-------|----------|
| `Private\Core\Write-Log.ps1:10` | `YourCompany` | Comment only |
| `Private\Core\Write-Log.ps1:12` | `yourcompany` | Comment only |
| `Private\Core\Write-Log.ps1:13` | `yourcompany` | Comment only |
| `Private\Core\Write-Log.ps1:46` | `YourCompany` | Windows log folder |
| `Private\Core\Write-Log.ps1:49` | `yourcompany` | Linux log folder (root) |
| `Private\Core\Write-Log.ps1:52` | `yourcompany` | Linux log folder (other users) |

`tests\EnhancedInventory.Logging.Tests.ps1` (lines 39, 75, 76 and 84) checks these folder names, so change
them there as well. `README.md` mentions them under [Logs](#logs).

If you sign the module, make these changes first: an edit after signing breaks the signature.

The endpoint address and the table prefix are not stored in the module. The caller passes them with
`-Uri` and `-CustomLogs`.

---

## Usage

```powershell
Import-Module "<path>\EnhancedInventory\EnhancedInventory.psd1" -Force

# Workstation: collect everything
$FunctionUri = "https://your-function-app.azurewebsites.net/api/EndpointLogCollector"
Start-EnhancedInventory -Uri $FunctionUri -CollectAll -CustomLogs "Workstations"

# Server: same call, server endpoint and prefix
$FunctionUri = "https://your-function-app.azurewebsites.net/api/ServerLogCollector"
Start-EnhancedInventory -Uri $FunctionUri -CollectAll -CustomLogs "Servers"

# Only some collectors (device inventory always runs)
Start-EnhancedInventory -Uri $FunctionUri -CollectAppInventory -CustomLogs "Workstations"
```

`Start-EnhancedInventory` always sends what it collects; there is no "collect only" switch. To look
at the data without sending it, call one collector directly:

```powershell
$identity = @{
    ManagedDeviceName = "test"; ManagedDeviceID = "test"; AzureADDeviceID = "test"
    AzureADDeviceJoinDate = "test"; AzureADTenantID = "test"
}
Get-DeviceInventory @identity | ConvertTo-Json -Depth 20
Get-SystemConfigInventory @identity -ComputerName "test" | ConvertTo-Json -Depth 20
```

### Parameters of `Start-EnhancedInventory`

| Parameter | Meaning |
|-----------|---------|
| `-Uri` (required) | Address of the Function App collector that receives the payload |
| `-CollectAll` | Runs every collector below |
| `-CollectAppInventory` | Installed applications |
| `-CollectServicesInventory` | Services |
| `-CollectSystemConfigInventory` | Printers, startup items, scheduled tasks, local groups, names of environment variables |
| `-IncludeEnvironmentValues` | Also sends the values of environment variables. Off by default, because values can hold passwords and keys |
| `-AllowVendorDownloads` | Lets the Dell and HP dock collectors install a vendor module and download HP's firmware package. Off by default, also with `-CollectAll`. See [below](#changes-the-module-makes-on-a-device) |
| `-CollectPlatformSecurityInventory` | Security posture |
| `-CollectBIOSSettingInventory` | BIOS settings (physical HP, Dell, Lenovo and Surface clients) |
| `-CollectBatteryHealthInventory` | Battery health |
| `-CollectDockHealthInventory` | Docking stations |
| `-CustomLogs` | Table prefix: `Workstations` or `Servers`. It must match the prefix used to deploy the DCR, otherwise ingestion fails. There is no default |
| `-CustomSite` | Optional free-form label, sent as `SiteID` |
| `-RandomizeCollection` | Waits a random time before collecting, to spread the load on the Function App |
| `-RandomizeMinutes` | Longest random wait, 1-50 minutes (default 30) |

An Entra-joined device is skipped during its first day after joining, so that it is not inventoried
while it is still being set up.

---

## What Is Collected

Each collector writes one table. "Personal or sensitive data" lists what to consider in a privacy
review; it is a guide, not a legal assessment.

| Collector (table type) | What it gathers | Personal or sensitive data |
|------------------------|-----------------|----------------------------|
| `Get-DeviceInventory` (`DeviceInventory`), always runs | Manufacturer, model, serial number, SMBIOS UUID, asset tag, BIOS, CPU, memory, OS version and support state, activation state, update state, pending reboot, Windows 11 readiness, network adapters, disks, volumes, monitors, user profiles | **User names**: last logged-on user, primary user, and every user profile with account name, SID (UID on Linux) and last use time. IP and MAC addresses, gateway, DNS servers, network profile name (can be a Wi-Fi name). Serial numbers of the device and monitors |
| `Get-AppInventory` (`AppInventory`) | Win32/MSI, Store/MSIX apps; on Linux deb, rpm, snap and flatpak packages. Name, version, publisher, install date, uninstall command | Per-user apps of the signed-in user, and Store apps of all users when elevated. The registry path of a per-user app contains the user's SID; an uninstall command can contain a profile path |
| `Get-SvcInventory` (`ServicesInventory`) | Windows services or systemd units: name, state, type, dependencies | None expected |
| `Get-SystemConfigInventory` (`SystemConfigInventory`) | Printers, startup items, enabled scheduled tasks outside `\Microsoft\` (timers and cron on Linux), local groups with members, names of environment variables | **Account names** in group members, startup items, task authors and crontab names. **The values of environment variables are only sent with `-IncludeEnvironmentValues`; then any password, key or token stored in one is uploaded.** Startup commands can contain arguments, also secret ones, and are always sent |
| `Get-PlatformSecurityInventory` (`PlatformSecurityInventory`) | Secure Boot, TPM, VBS, memory integrity, Credential Guard, BitLocker or LUKS state, Microsoft Defender state, certificates that expire within 90 days or have expired, management state, vendor security settings; on Linux also SELinux, AppArmor, firewall, SSH settings, pending security updates | **Names of local administrators** (sudo/wheel members on Linux) and certificate subjects. The table shows which devices are weakly protected, so restrict who can read it. On HP devices the vendor settings include the last 15 characters of the Secure Platform keys. No BitLocker recovery keys are collected |
| `Get-BIOSSettingInventory` (`BIOSSettingInventory`) | A common set of BIOS settings plus the full vendor list. Not on servers, VMs or Linux | Free-text BIOS fields such as asset or ownership tags. Whether an administrator password is set, not the password |
| `Get-BatteryHealthInventory` (`BatteryHealthInventory`) | Capacity, wear, cycle count, chemistry. Not on Linux | Battery serial number |
| `Get-DockHealthInventory` (`DockHealthInventory`) | Dock model, driver and firmware version, update state. Not on Linux | Device IDs of the dock |
| Built by `Start-EnhancedInventory` (`CollectionMetadata`), always sent | Agent version, run time, and for each collector the result, the duration and a note when it left something out | Name of the account that ran the agent (normally SYSTEM or root) |

Every record also carries the computer name, the Intune or Arc device name and ID, and the Entra
device ID, so all rows can be linked to a device and, through the user fields, to a person. The
payload header holds the tenant ID, the device ID and, for servers, the Azure resource ID.

To send less, leave out `-CollectAll` and list only the collectors you need. To drop single fields,
remove the column in the DCR transformation, or remove the property from the collector together with
its DCR column.

---

## Prerequisites

| Requirement | Needed for |
|-------------|------------|
| Windows PowerShell 5.1 or PowerShell 7 | Windows |
| PowerShell 7 and systemd | Linux |
| Administrator / SYSTEM, or root | Full data. Without it, TPM, BitLocker, BIOS, SSH and all-user application data is missing or `Unknown` |
| HTTPS access to the Function App | Upload |
| `azcmagent` (Azure Arc agent) | Identity of servers that are not Azure VMs |
| Internet access to the PowerShell Gallery and HP's download site | Only with `-AllowVendorDownloads`, for Dell clients (BIOS settings) and attached HP docks |
| `smartmontools`, `mokutil`, `cryptsetup` (optional) | Linux disk health, Secure Boot and encryption details |

### Changes the Module Makes on a Device

By default the module installs nothing, downloads nothing from a vendor and doesn't contact the PowerShell Gallery. That costs some
data:

| Device | Without `-AllowVendorDownloads` | Where it says so |
|---|---|---|
| Dell | No `BIOSSettingInventory` row, unless `DellBIOSProvider` is already installed. It's then used as it is, without an update | `NoData` with a note |
| HP with an HP dock | The dock's name and driver version, but `NA` for its firmware, the latest firmware and the update state. That also goes for a device with `HPCMSL`, because the version is read with a tool from HP's firmware package | `DetailSource` of the dock, and a note |
| HP without a dock, Lenovo, Surface | Nothing is missing | |

The notes are in the log, and in the `Note` field of `CollectorResults` in the `CollectionMetadata` table.

With `-AllowVendorDownloads`, these collectors do more than read, so test them before a broad deployment:

- **Dell (BIOS collector)** installs or updates the `DellBIOSProvider` module from the PowerShell Gallery.
- **HP dock attached (dock collector)** installs or updates the `HPCMSL` module, downloads the dock
  firmware package from HP on every run, extracts it and runs HP's installer in check mode, and writes
  status values for some dock models under `HKLM\SOFTWARE\HP\HP Firmware Installer`. It does not update
  firmware. The files are kept in a new folder under `%SystemRoot%\Temp` that only SYSTEM and Administrators
  can access, and are removed afterwards. This needs administrator rights. The download uses HTTPS, and the
  package is run only if it has a valid signature from HP Inc. The script also has built-in download
  addresses, for when `HPCMSL` cannot supply a current one. HP removes old packages from time to time; a dock
  then reports nothing until the address in `Get-HPDockUpdateDetails.ps1` is changed.
- Both installs also install the NuGet provider if it is missing. The trust setting of the PowerShell Gallery
  (`PSGallery`) stays as it is.

The switch makes no difference to this one:

- **Dell dock attached (dock collector)** runs a Dell Command | Update scan (at most two minutes) if
  that tool is installed. Dell's tool may fetch its own list of updates for that.

---

## Logs

Every run writes its own CMTrace-format log, which you can open with CMTrace or OneTrace:

```
Windows : %APPDATA%\YourCompany\EnhancedInventory\enhancedinventory_<yyyyMMdd_HHmmss>_<pid>.log
Linux   : /var/log/yourcompany/enhancedinventory/enhancedinventory_<yyyyMMdd_HHmmss>_<pid>.log            (as root)
          $HOME/.local/state/yourcompany/enhancedinventory/enhancedinventory_<yyyyMMdd_HHmmss>_<pid>.log  (otherwise)
```

`%APPDATA%` belongs to the account that runs the agent. For scheduled runs that is SYSTEM, so look in
`C:\Windows\System32\config\systemprofile\AppData\Roaming\YourCompany\EnhancedInventory` (under
`C:\Windows\SysWOW64` instead of `System32` if a 32-bit PowerShell ran it). You need administrator
rights to open that folder.

- The file is UTF-8 without a BOM. The first lines give the module version, user, machine, OS, process
  ID, PowerShell version and log path. Line breaks in a message are written as ` | `.
- Each import of the module deletes `enhancedinventory_*.log` files beyond the newest 30 or older than
  30 days. Locked files are skipped.
- A logging error never stops the collection. If the folder cannot be found, no file is written.
- The logs contain account and device names.

---

## Tests

The tests need Pester 5 or later:

```powershell
Invoke-Pester -Path .\tests
Test-ModuleManifest -Path .\EnhancedInventory.psd1
Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1   # if PSScriptAnalyzer is installed
```

The tests are written to run on Windows and Linux; those for permissions and the HP dock folder need Windows
and are skipped elsewhere. They send no inventory. The Linux
parsers are tested with sample command output; the names, addresses and dates in it are examples.
On a virtual machine one test asks the local Azure metadata address (169.254.169.254) whether it is
an Azure VM.

---

## Folder Layout

```
EnhancedInventory.psd1            Module manifest and release notes
EnhancedInventory.psm1            Loader: imports Private and Public, exports Public
PSScriptAnalyzerSettings.psd1     Analyzer rules
LICENSE                           MIT license and third-party attributions
Public\
  Start-EnhancedInventory.ps1     Entry point
  Collections\                    One file per collector
Private\
  Core\                           Logging, device detection, upload and other shared helpers
  Identity\                       Entra and Intune identity lookups
  Linux\                          Linux version of each collector
  Modules\                        HP, Dell, Lenovo and Surface helpers
tests\                            Pester tests
```

## Documentation

- [Module overview](../docs/Module-Overview.md): design, data flow and device detection
- [Deployment](../docs/Deployment.md): client deployment and the Azure side
- [Linux deployment](../docs/Linux-Deployment.md): Linux rollout, checks and troubleshooting
- [Solution map](../docs/Solution-Map.md): how the parts depend on each other

## Changing the Module

- Keep the payload **key names and property names** stable: they map to DCR streams and table
  columns. A new collector or property also needs its table column and DCR entry in
  [..\function-app](../function-app).
- A property added on one platform belongs in the other platform's collector too; the tests compare
  the Linux records with lists of the Windows columns, so update those lists as well.
- Keep the attribution headers in the files.

## License and Attribution

MIT, see [LICENSE](LICENSE). Third-party parts stay under their own MIT licenses, which are in that file and in the
[third-party notices](../THIRD-PARTY-NOTICES.txt):

- **MSEndpointMgr**, "Enhanced Inventory", including helper functions by Nickolaj Andersen and
  Jan Ketil Skanke: `Private\Identity\Get-AzureADDeviceID.ps1`, `Get-AzureADJoinDate.ps1`, the pattern in
  `Get-AzureADTenantID.ps1`, and the base of the device, application, service and upload functions.
- **Gary Blok and Dan Felman (HP Inc.)**: `Private\Modules\HP\Get-HPDockUpdateDetails.ps1`, and the logic
  of the HP battery, BIOS and security helpers.

`HPCMSL` (HP), `DellBIOSProvider` (Dell) and Dell Command | Update are not included. They have their own
license terms.
