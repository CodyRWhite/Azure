# Servers

Two installers that set up the daily inventory on servers. They are not Intune remediations: there is no detection
script and nothing to upload to Intune.

| File | Platform | What it installs |
|---|---|---|
| `ScheduledTask.ps1` | Windows Server | Scheduled task `AzureDeviceInventory` (daily 12:00 with up to 30 minutes random delay, SYSTEM), the inventory script and `EI-Uninstall.ps1` under `%ProgramFiles%\<company name>\Enhanced Inventory`, an Add/Remove Programs entry `<company name> Device Inventory`; starts the task once |
| `LinuxServerBootstrap.sh` | Ubuntu, RHEL and compatible | PowerShell 7 if missing, the runner under `/opt/<company folder>/enhancedinventory`, the systemd service and daily timer `enhanced-inventory` (12:00 with up to 30 minutes random delay, root); one run at once and a second one after 10 minutes |

Both install the `EnhancedInventory` module package that is configured in the script, then call
`Start-EnhancedInventory -CollectAll -CustomLogs "Servers"` against `ServerLogCollector`. The package is downloaded once and
used only when its SHA-256 value is the configured one. How to make and host it, the configuration values and the security
notes are in [../README.md](../README.md).

The collector only accepts Azure VMs and Azure Arc machines in subscriptions on its allowed list. A server that is
neither is rejected.

## Install By Hand

**Windows.** Fill in the `CONFIGURATION` block. The script must run as SYSTEM; as an administrator it does nothing. Use
your management tool, or the Run Command feature of Azure VMs and Arc machines, which runs as SYSTEM.

**Linux.** Fill in the `CONFIGURATION` block, copy the file to the server and run:

```bash
sudo bash LinuxServerBootstrap.sh
```

Keep the file in LF format. A copy with Windows line endings does not run.

Both installers can be run again; they update what is there. On Windows, a task from an older version is replaced.

## Install with Azure Policy

`..\..\function-app\Deploy\Deploy-ServerInventoryPolicy.ps1` creates a policy initiative that puts the installers on every
Azure VM and Arc machine in scope through the Custom Script Extension, also on machines that are added later.

1. Fill in the `CONFIGURATION` block of the installers. A file that still holds a placeholder makes the extension fail.
2. Upload them to a private blob container:
   - `ScheduledTask.ps1` as `ServerScheduledTask.ps1` (the name the policy documentation uses)
   - `LinuxServerBootstrap.sh` under **exactly this name** (the policy runs `bash LinuxServerBootstrap.sh`)
3. Create a read-only SAS URL for each file. Note when they expire: new machines cannot install after that date.
4. Run the deploy script, first with `-WhatIf`. Leave out `-ScriptUriLinux` for Windows only:

   ```powershell
   .\Deploy-ServerInventoryPolicy.ps1 -ScriptUri "<SAS URL Windows>" -ScriptUriLinux "<SAS URL Linux>" `
       -Scope Subscription -SubscriptionId "<subscription ID>" -AssignmentLocation "<region>" -CreateRemediation -WhatIf
   ```

Whoever can write to that container can also run code as SYSTEM or root on your servers: the installers carry the SHA-256
value of the module package, so they must themselves be trusted. The module package can be in another container. Prerequisites and permissions are in `..\..\function-app\Deploy\README.md`; Linux details are in
`..\..\docs\Linux-Deployment.md`.

The optional [policy-remediation-runbook](policy-remediation-runbook/README.md) starts a remediation every day for servers
that are not compliant.

## Update

A new module version needs a new address and SHA-256 value in the `CONFIGURATION` block (and a higher `$appVersion` on Windows),
and the installer must run again on every server:

- **By hand:** run the changed installer in the same way as the first time.
- **Azure Policy:** upload the changed installers. New servers get them, but the policy treats a server as compliant as soon as
  the extension has succeeded once, so **servers that already have it do not change by themselves.** Run the installer there
  with Run Command, or remove the Custom Script Extension from them; the next remediation task then installs it again.

## Verify

- **Windows:** `Get-ScheduledTask -TaskName AzureDeviceInventory`, the newest `inventoryrun_*.log` in
  `C:\Windows\System32\config\systemprofile\AppData\Roaming\<company name>\EnhancedInventory` (`install_*.log` in the same
  folder is the installer's log; a 32-bit process is redirected to `SysWOW64`, so use 64-bit PowerShell) and the value
  `LastSuccess` in `HKLM:\SOFTWARE\<company name>\EnhancedInventory\Server`.
- **Linux:** `systemctl list-timers enhanced-inventory.timer`, `/var/log/<company folder>/enhancedinventory/InventoryRun.log`
  (`bootstrap.log` in the same folder is the installer's log) and
  `/var/lib/<company folder>/enhancedinventory/last-success`.

On an Azure VM, the first run inside the policy deployment is rejected with 403, because the VM reports `Updating` until
the extension has finished. Linux tries again after 10 minutes. Windows tries again at the next daily run; to see data
sooner, start the task by hand.

## Uninstall

Remove the policy assignment first, or the installer comes back.

**Windows:** uninstall `<company name> Device Inventory` as an administrator, or run `EI-Uninstall.ps1` from an elevated
prompt. It also removes the logs and the files of older versions.

**Linux:** there is no uninstaller. As root:

```bash
systemctl disable --now enhanced-inventory.timer
systemctl stop enhanced-inventory-firstrun.timer 2>/dev/null
rm -f /etc/systemd/system/enhanced-inventory.service /etc/systemd/system/enhanced-inventory.timer
systemctl daemon-reload
rm -rf /opt/<company folder>/enhancedinventory /var/lib/<company folder>/enhancedinventory /var/log/<company folder>/enhancedinventory
```

PowerShell 7 and the Microsoft package repository stay installed.

## Notes

- Raise `$appVersion` in `ScheduledTask.ps1` with every change. It is shown in Add/Remove Programs, so you can see which
  servers have the new script; the policy does not compare it.
- Linux: the script registers the package repository for Ubuntu or RHEL. On Debian, Fedora and other distributions, install
  PowerShell 7 first; the script then skips that step.
- How the parts depend on each other: `..\..\docs\Solution-Map.md`.
