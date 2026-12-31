# Linux Servers

What Enhanced Inventory installs on a Linux server, how to check it, and how to fix common
problems. The Azure setup and the rollout itself are in [Deployment.md](Deployment.md).

Linux servers run the same module as Windows servers, use the same `ServerLogCollector` endpoint and
write to the same `Servers_*_v2_CL` tables. The `Platform` column tells them apart.

## Requirements

- An Azure VM, or a machine connected to Azure Arc, in a subscription you allowed in
  [step 5](Deployment.md#5-allow-your-server-subscriptions).
- systemd.
- PowerShell 7. The installer adds it on Ubuntu (`apt`) and on RHEL-compatible distributions (`dnf`
  or `yum`). On any other distribution, including Debian, install `pwsh` yourself first. The
  installer then skips that step.
- Outbound HTTPS to the server that holds the module package, `packages.microsoft.com` and the Function
  App. With Azure Policy, also to the storage account that holds the installer.

The server identifies itself in one of two ways:

| Machine | Where the identity comes from |
|---|---|
| Azure Arc | `azcmagent show` |
| Azure VM | Azure Instance Metadata Service (IMDS) |

## What the Installer Does

Set every value in the `CONFIGURATION` block first. The script stops before it changes anything while a
placeholder is left.

| Value | Meaning |
|---|---|
| `COMPANY_NAME` | Company name, used in the description of the systemd units |
| `COMPANY_FOLDER` | Folder name under `/opt`, `/var/lib` and `/var/log`: lower case, no spaces |
| `FUNCTION_URL` | `https://<your function app>.azurewebsites.net/api/ServerLogCollector` |
| `MODULE_PACKAGE_URL` | Address of the [module package](Deployment.md#6-publish-the-module-package) |
| `MODULE_PACKAGE_SHA256` | Its SHA-256 value |
| `COMPANY_SUPPORT_URL` | Shown as `Documentation=` in the systemd service |

`deployment/servers/LinuxServerBootstrap.sh` runs as root and can be run again safely:

1. Installs PowerShell 7 if `pwsh` is missing.
2. Writes the runner script.
3. Creates a systemd service and a daily timer.
4. Runs the inventory once, and schedules one more run 10 minutes later.

| What | Path |
|---|---|
| Runner | `/opt/yourcompany/enhancedinventory/Invoke-EnhancedInventory.ps1` |
| Module | `/opt/yourcompany/enhancedinventory/module/<version>-<start of the SHA-256 value>` |
| Logs | `/var/log/yourcompany/enhancedinventory/` |
| Time of last success | `/var/lib/yourcompany/enhancedinventory/last-success` |
| systemd units | `/etc/systemd/system/enhanced-inventory.service` and `.timer` |

`yourcompany` stands for the company folder name you set in the configuration block.

The timer runs daily at 12:00 local time with up to 30 minutes of random delay. If the server was off,
it runs after the next start. A run downloads the module package only when the configured one is not
installed yet, checks its SHA-256 value before anything is extracted, and removes other versions after
the new one has loaded. A run stops after one hour.

## Install

For one server, copy the installer over and run it:

```bash
sudo bash LinuxServerBootstrap.sh
```

For many servers, use Azure Policy: pass `-ScriptUriLinux` to `Deploy-ServerInventoryPolicy.ps1` as
shown in [step 8](Deployment.md#8-roll-out-to-servers).

Keep the file's LF line endings. With Windows line endings the script fails to start.

A new module version or a changed value reaches a server only when the installer runs there again. Azure
Policy does not update servers that already have the extension. See
[Update](../deployment/servers/README.md#update).

## Check a Server

```bash
systemctl list-timers enhanced-inventory.timer
journalctl -u enhanced-inventory.service -n 50
tail -50 /var/log/yourcompany/enhancedinventory/InventoryRun.log
cat /var/lib/yourcompany/enhancedinventory/last-success
```

A successful run logs a line with `OK: Servers_DeviceInventory 204:...` and one `OK` for each other
log.

In Log Analytics, this shows every Linux server and the collectors that returned nothing or failed:

```kusto
Servers_CollectionMetadata_v2_CL
| where Platform == "Linux"
| summarize arg_max(TimeGenerated, *) by ComputerName
| mv-expand Collector = CollectorResults
| where tostring(Collector.Status) != "Collected"
| project TimeGenerated, ComputerName, AgentVersion, IsElevated,
          Name = tostring(Collector.Name), Status = tostring(Collector.Status), Error = tostring(Collector.Error)
```

`NoData` is normal for `BIOSSettingInventory`, `BatteryHealthInventory` and `DockHealthInventory`.

## What Is Collected

| Collector | On Linux |
|---|---|
| `DeviceInventory`, `AppInventory`, `ServicesInventory`, `SystemConfigInventory`, `PlatformSecurityInventory` | Yes |
| `CollectionMetadata` | Yes, on every run |
| `BIOSSettingInventory`, `BatteryHealthInventory`, `DockHealthInventory` | No. They need Windows vendor providers |

- Columns that make no sense on Linux are empty, not `False`: for example `Win11Ready`,
  `CredentialGuard`, `OSActivationStatus` and `Monitors`. `ExpiringCertificates` is empty too, because
  Linux has no single machine certificate store.
- LUKS volumes are reported in `BitLockerVolumes`, so one query covers disk encryption on both
  platforms.
- `Memory` in `Servers_DeviceInventory_v2_CL` is in whole GB, as on Windows.

## Troubleshooting

**HTTP 403 on an Azure VM right after the install.** Expected. The collector accepts a VM only when
its `provisioningState` is `Succeeded`, and the VM reports `Updating` while the extension installs. The
extra run after 10 minutes fixes it. `az vm run-command` has the same effect, so do not use it to test.
Schedule a run instead:

```bash
systemd-run --on-active=120s --unit=ei-test systemctl start enhanced-inventory.service
```

**HTTP 403 at any other time.** The server sent no resource ID, or the collector refused it.

- Arc: `azcmagent show` must report `Connected`.
- Azure VM: IMDS must answer:
  `curl -H Metadata:true "http://169.254.169.254/metadata/instance?api-version=2021-02-01"`
- The subscription must be in `AllowedServerSubscriptions`, and the managed identity must be able to
  read the machine.
- The machine ID in the upload must be the `vmId` that Azure has for the machine.

**PowerShell does not install.** Read `bootstrap.log` in the log folder. On Ubuntu the installer waits
up to 10 minutes for another package operation to finish.

**The module package cannot be downloaded, or has the wrong SHA-256 value.** The run stops and names the
reason in `InventoryRun.log`. Check `MODULE_PACKAGE_URL` (a SAS token expires) and
`MODULE_PACKAGE_SHA256`, then run the installer again.

**The run was accepted but new columns are empty.** The DCR change is probably not active yet. Wait 30
minutes and run it again.

**Fields say `Unknown`, or collectors return less than expected.** Check `IsElevated` in
`Servers_CollectionMetadata_v2_CL`. Several checks need root.

**A run takes very long.** Each external command has a time limit, set in
[Invoke-NativeCommand.ps1](../module/Private/Core/Invoke-NativeCommand.ps1), so one stuck command cannot
block a run. Usual causes are an unreachable NFS mount or a locked package database.

## Remove the Agent

Remove the policy assignment first, so that the agent is not installed again. Then, as root:

```bash
systemctl disable --now enhanced-inventory.timer
systemctl stop enhanced-inventory-firstrun.timer 2>/dev/null
rm -f /etc/systemd/system/enhanced-inventory.service /etc/systemd/system/enhanced-inventory.timer
systemctl daemon-reload
rm -rf /opt/yourcompany/enhancedinventory /var/lib/yourcompany/enhancedinventory /var/log/yourcompany/enhancedinventory
```

PowerShell 7 and the Microsoft package repository stay installed. Remove them separately if nothing
else uses them.
