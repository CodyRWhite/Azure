# How Enhanced Inventory Works

Enhanced Inventory is a PowerShell module that collects hardware, software, service and security data
from Windows and Linux machines and sends it to Log Analytics. This page explains the design. To install
it, go to [Deployment.md](Deployment.md). For the module itself, see
[module/README.md](../module/README.md).

```
 Workstation or server              Function App                  Log Analytics
+--------------------------+      +------------------------+      +----------------------+
| Start-EnhancedInventory  | POST | EndpointLogCollector   | DCR  | Workstations_<Type>  |
|  - detect the machine    |----->|   (workstations)       |----->|   _v2_CL             |
|  - run the collectors    | JSON | ServerLogCollector     |      | Servers_<Type>_v2_CL |
|  - send one payload      |<-----|   (servers)            |      |                      |
+--------------------------+ result +----------------------+      +----------------------+
                             per log
```

A timer function, `OemBiosCatalogCollector`, adds the latest vendor BIOS versions to
`OEMBIOSInformation_v2_CL`.

## What Happens in a Run

1. **Detect the machine.** `Get-DeviceContext` finds the platform, form factor, manufacturer, whether it
   is virtual, how it is managed, and whether the run is elevated. It runs once, and everything after it
   uses the result.
2. **Work out the identity.** From the Azure Arc agent if the machine is Arc-connected, from Azure
   Instance Metadata on an Azure VM, or from the Entra and Intune registry keys on a workstation.
3. **Skip new devices.** A workstation that joined Entra ID less than a day ago is skipped, so a device is
   not inventoried halfway through its setup.
4. **Collect.** `Get-DeviceInventory` always runs first, because the others need its computer name. Each
   collector runs on its own: if one fails, the rest still run.
5. **Record the run.** `CollectionMetadata` gets the agent version, duration, and the status, row count,
   error and note of every collector. It is sent on every run, so you can see what went wrong without logs from the
   device.
6. **Send.** Everything goes out as one JSON document. Temporary failures are retried with a growing delay.

## Collectors

| Log type | Content | Workstations | Servers |
|---|---|---|---|
| `DeviceInventory` | Hardware, OS, patch state, disks, network, users | Yes | Yes |
| `AppInventory` | Installed software | Yes | Yes |
| `ServicesInventory` | Services and their dependencies | Yes | Yes |
| `SystemConfigInventory` | Printers, startup items, scheduled tasks, local groups, names of environment variables | Yes | Yes |
| `PlatformSecurityInventory` | Secure Boot, TPM, disk encryption, antivirus, firewall, local administrators | Yes | Yes |
| `BIOSSettingInventory` | BIOS settings for HP, Dell, Lenovo and Surface | Yes | No |
| `BatteryHealthInventory` | Battery wear and capacity | Yes | No |
| `DockHealthInventory` | Docks and their firmware | Yes | No |
| `CollectionMetadata` | Result of the run | Yes | Yes |

The hardware collectors decide for themselves whether they apply, and return nothing if not. There is one
table per subject, not one per vendor.

The Dell BIOS settings and the firmware of HP docks need a module or package from the vendor. The agent only installs or
downloads those with [`-AllowVendorDownloads`](../module/README.md#changes-the-module-makes-on-a-device), which is off by default.

## Windows and Linux

Both platforms use the same module and the same command. PowerShell on Linux has no WMI, so each collector
that supports Linux hands over to a `Get-Linux*` function that reads `/sys`, `/proc`, systemd and the package
database.

Both return the same columns, because they share tables. A value that does not exist on a platform is left
empty, not set to `False`: "not applicable" and "switched off" are different answers. See
[Linux-Deployment.md](Linux-Deployment.md).

`Memory` in `DeviceInventory` is in whole GB on both platforms.

## Names

Every log is sent under the key `<Prefix>_<Type>`. The prefix is the `-CustomLogs` value the agent is started
with: `Workstations` or `Servers`.

| Step | Example |
|---|---|
| Key sent by the agent | `Workstations_AppInventory` |
| DCR stream | `Custom-Workstations_AppInventory` |
| Table | `Workstations_AppInventory_v2_CL` |

- The services collector is `Get-SvcInventory`, but its log type is `ServicesInventory`.
- Without `-CustomLogs` the key starts with an underscore, which the collector removes. The provided schemas
  have no stream for that, so always set the prefix.

[Solution-Map.md](Solution-Map.md) lists what else must match when you change a name or a column.

## Main Fields of the Device Context

| Field | Meaning |
|---|---|
| `Platform` | `Windows` or `Linux` |
| `FormFactor` | `Laptop`, `Desktop`, `Server`, `VirtualMachine` or `Unknown` |
| `IsVirtual`, `Hypervisor` | Whether it is a virtual machine, and on what |
| `IsServerOS` | Server or client operating system |
| `Manufacturer`, `Model` | Vendor and model |
| `IsArcConnected`, `IsAzureVm` | How a server is identified |
| `IsEntraJoined`, `IsDomainJoined` | Join state |
| `SupportsOEMHardware` | Whether the vendor hardware collectors can run |
| `IsElevated` | Whether it runs as administrator, SYSTEM or root. Without it, TPM, encryption and BIOS data are incomplete |
