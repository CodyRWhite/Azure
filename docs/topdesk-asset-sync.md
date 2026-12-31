# TOPdesk Asset Sync

Nobody enjoys typing serial numbers into a service desk. This runbook brings your Intune devices and your servers into
TOPdesk as assets, and keeps them up to date. This guide takes you from a button to a nightly run.

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/sync-flow-phone-dark.svg">
  <source media="(max-width: 600px)" srcset="images/guides/sync-flow-phone-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/sync-flow-dark.svg">
  <img alt="The asset sync takes devices from Intune, hardware details from Log Analytics and servers from Azure. It matches them to their assets, and creates, updates or archives assets in TOPdesk." src="images/guides/sync-flow-light.svg">
</picture>

> [!WARNING]
> **This automation changes and archives assets.** An asset on one of its templates that a run does not see is archived, up to
> a limit per template. Use a TOPdesk test environment first if you have one, and do **not** skip the dry run.

> [!NOTE]
> **Not tried on a live environment yet.** The tests use made-up data. This version of the runbook, the button and the steps
> below haven't been run against a real Azure, Intune or TOPdesk environment.

## What You Need First

| Where | What |
|---|---|
| Azure | A subscription where you are Owner, or Contributor together with User Access Administrator |
| Entra | Somebody with at least the Privileged Role Administrator role, once, for the Intune permission |
| TOPdesk | An asset template each for laptops, workstations, mobile devices and servers |
| TOPdesk | An operator for this tool only, with an application password |
| Inventory | An agent that writes hardware details of your devices to Log Analytics. [Enhanced Inventory](enhanced-inventory.md) is one that fits |
| Your computer | Git, and PowerShell 7.4 or newer with the modules `Az.Accounts`, `Az.Resources` and `Az.Automation`, or PowerShell in the Azure portal's Cloud Shell |

The [README of the automation](../automations/topdesk-asset-sync/README.md) lists the inventory columns, the template fields and
the operator's permissions. Compare the fields before you start: one that your template doesn't have is dropped **without** an
error.

## What the Button Creates

| Resource | What it's for |
|---|---|
| Resource group | Holds everything below |
| Automation account | Runs the sync, with an identity of its own, PowerShell 7.4 and the module it needs |
| Key Vault | Keeps the TOPdesk sign-in |
| Log Analytics workspace | Holds the inventory. It's only created if you don't name one that you have |
| Azure roles | The identity may read the secrets, the workspace, and the resources in this subscription |
| Runbook and settings | The sync itself, and your answers from the form |

It doesn't start or schedule anything. Azure bills for the job minutes, the data in Log Analytics and the Key Vault requests.

## 1. Press the Button

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-asset-sync%2FDeployment%2Fazuredeploy.json)

The Azure portal opens a form. Choose your subscription and a region, and fill in the rest. These need some care:

- **Existing Workspace Resource Id:** if your inventory is in Log Analytics already, paste the workspace's Resource ID. You find
  it in the workspace under Properties. A **new** workspace is empty, and the sync stops until an agent fills it.
- **Top Desk Login Name** and **Top Desk Application Password:** the operator's login name, and its **application password**. A
  normal sign-in password does not work.
- **Template IDs:** `GET /tas/api/assetmgmt/templates` on your TOPdesk lists them.
- **Workstation Device Categories:** a list such as `["Laptops", "Desktops"]`. Windows devices in other categories are left out.
- **Sites** and the **excluded** lists are optional. The
  [settings table](../automations/topdesk-asset-sync/README.md#configuration) explains them.

Then select **Review + create**, look at what it says, and create it.

## 2. Allow It to Read Intune

This permission belongs to Microsoft Graph and not to a resource, so the button leaves it to you. A script does it. Sign in as
somebody with at least the Privileged Role Administrator role:

```powershell
git clone https://github.com/CodyRWhite/Azure.git
cd Azure/automations/topdesk-asset-sync/Deployment

Connect-AzAccount
Set-AzContext -Subscription "YOUR-SUBSCRIPTION"

$account  = Get-AzResource -ResourceGroupName "YOUR-GROUP" -ResourceType "Microsoft.Automation/automationAccounts" -Name "YOUR-ACCOUNT"
$identity = $account.Identity.PrincipalId

./Grant-AssetSyncPermissions.ps1 -PrincipalId $identity
```

It answers with `Granted`, or `Present` if the permission was there already. Running it again is safe.

## 3. Add Your Other Subscriptions

Servers in more than one subscription? The button covers only the one you deployed to. Name **all** the others, or their
servers count as gone. Run it with `-WhatIf` first to see what it would grant, then without:

```powershell
./Grant-AssetSyncPermissions.ps1 -PrincipalId $identity -ServerSubscriptionId "OTHER-SUBSCRIPTION-ID", "ANOTHER-ID" -WhatIf
```

This needs Owner, User Access Administrator or Role Based Access Control Administrator on each of those subscriptions.

## 4. Tag Your ESXi Hosts (Optional)

Only for a vCenter that's connected through Azure Arc. Azure doesn't know the serial number of an ESXi host, so you add it as
a tag. Do this **before** you turn on servers: a host without a serial counts as gone, and its asset in TOPdesk can be archived.

```powershell
Copy-Item esxi-host-tags.example.json esxi-host-tags.json
# Fill in your hosts, then look at the report:
./Set-EsxiHostTags.ps1 -SubscriptionId "YOUR-SUBSCRIPTION-ID"
# Happy with it? Write the tags:
./Set-EsxiHostTags.ps1 -SubscriptionId "YOUR-SUBSCRIPTION-ID" -Apply
```

Take each serial from the server itself, not from TOPdesk. The
[notes on host tags](../automations/topdesk-asset-sync/README.md#esxi-host-tags) say where to look and what goes in the file.

## 5. Do a Dry Run

```powershell
$target = @{ ResourceGroupName = "YOUR-GROUP"; AutomationAccountName = "YOUR-ACCOUNT" }
$job = Start-AzAutomationRunbook @target -Name "Sync-HelpdeskAssets" -Parameters @{ WhatIfMode = $true }
Get-AzAutomationJob @target -Id $job.JobId | Select-Object Status
```

A plain start is a dry run too, but giving `WhatIfMode` yourself makes it clear which kind of run you start. When the status is `Completed`, open the job in the Azure
portal and check these:

- **The numbers per template** look like what you own.
- **The archive list** holds only devices that are really gone.
- **The warnings** about conflicts and laptop models make sense. Windows calls some laptops `Mobile`, which the runbook doesn't
  know: see the [note on chassis values](../automations/topdesk-asset-sync/README.md#log-analytics-columns).

## 6. Go Live in Stages

Start small, and look at some assets in TOPdesk after each run. The first real run leaves servers, corrections and archiving out:

```powershell
$first = @{ WhatIfMode = $false; SkipServers = $true; SkipArchivePass = $true; MaxTemplateCorrections = 0 }
Start-AzAutomationRunbook @target -Name "Sync-HelpdeskAssets" -Parameters $first
```

Then turn these on **one at a time**, with a dry run before each:

1. **Servers:** leave out `SkipServers`. ESXi hosts need their [tags](#4-tag-your-esxi-hosts-optional) first.
2. **Corrections:** leave out `MaxTemplateCorrections`. Assets on the wrong template are then replaced, 10 per run at most.
3. **Archiving:** leave out `SkipArchivePass`. Keep it for as long as you use `SkipServers`, or your servers count as gone.

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/sync-stages-phone-dark.svg">
  <source media="(max-width: 600px)" srcset="images/guides/sync-stages-phone-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/sync-stages-dark.svg">
  <img alt="The dry run looks at everything. The first run writes devices only. Servers, corrections and archiving follow one at a time, and the nightly run does all of it." src="images/guides/sync-stages-light.svg">
</picture>

## 7. Run It Every Night

Do this last, when a full run does what you expect:

```powershell
New-AzAutomationSchedule @target -Name "HelpdeskSync-Nightly" -StartTime (Get-Date).Date.AddDays(1).AddHours(2) -DayInterval 1 -TimeZone "Etc/UTC"
Register-AzAutomationScheduledRunbook @target -RunbookName "Sync-HelpdeskAssets" -ScheduleName "HelpdeskSync-Nightly" -Parameters @{ WhatIfMode = $false }
```

Set an alert for failed jobs too, so that a broken night doesn't go unnoticed. Azure stops a job after three hours and gives it
400 MB of memory. If your environment needs more, a Hybrid Runbook Worker runs the job on a machine of your own.

## When Something Goes Wrong

| What you see | What to do |
|---|---|
| `Sync configuration still holds example placeholders` | Correct the settings it names, as described under [Change It Later](#change-it-later) |
| `TopDesk rejected the API credentials` | Check that the first secret is the login name, and the second an application password |
| `returned no rows` from the workstation table | Check the table name, and that devices reported in the last 45 days |
| `No servers returned from ANY agentless source` | Give the identity Reader on the subscriptions that hold servers |
| `exceeds the ...% cap` | Nothing was archived for that template. Find out why so many devices are missing before you raise the limit |
| `Forbidden` for Intune, right after step 2 | A new permission can take a while. Wait, and start the dry run again |

## Change It Later

**Settings:** press the button again with the same names, and fill in the form again. Leave the login name and password empty to
keep the ones that are stored. This also brings the newest runbook, and a schedule uses it from its next run on, so do a dry run
afterwards.

**One setting only:** edit the variable `HelpdeskSync-Config` in the Automation account. It holds the settings as JSON text.

## Remove It

1. **Stop the schedule** first: delete `HelpdeskSync-Nightly`.
2. **Take away** the identity's Reader role on your subscriptions, and its role on a workspace you had already.
3. **Delete the resource group**, if it holds nothing else. A workspace that the button created goes with it, **with its data**.

Azure keeps a deleted Key Vault for a while, and its name stays taken until then. The assets in TOPdesk stay as they are.
