# TOPdesk Asset Sync

Nobody enjoys typing serial numbers into a service desk. This runbook brings your Intune devices and your servers into
TOPdesk as assets, and keeps them up to date. This guide takes you from a button to a nightly run.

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
| Inventory | An agent that writes hardware details of your devices to Log Analytics. It is **not** included |
| Your computer | PowerShell 7.4 or newer with the modules `Az.Accounts`, `Az.Resources` and `Az.Automation`, or the Cloud Shell in the Azure portal |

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

This permission belongs to Microsoft Graph and not to a resource, so the button leaves it to you. Sign in as somebody with at
least the Privileged Role Administrator role:

```powershell
Connect-AzAccount
Set-AzContext -Subscription "YOUR-SUBSCRIPTION"

$account  = Get-AzResource -ResourceGroupName "YOUR-GROUP" -ResourceType "Microsoft.Automation/automationAccounts" -Name "YOUR-ACCOUNT"
$identity = $account.Identity.PrincipalId
$graph    = (Invoke-AzRestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals(appId='00000003-0000-0000-c000-000000000000')").Content | ConvertFrom-Json
$role     = $graph.appRoles | Where-Object value -eq "DeviceManagementManagedDevices.Read.All"
$body     = @{ principalId = $identity; resourceId = $graph.id; appRoleId = $role.id } | ConvertTo-Json
Invoke-AzRestMethod -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$identity/appRoleAssignments" -Payload $body
```

The last command answers with status code 201 when it worked.

## 3. Add Your Other Subscriptions

Servers in more than one subscription? The button covers only the one you deployed to. Repeat this for each of the others, or
their servers count as gone:

```powershell
New-AzRoleAssignment -ObjectId $identity -RoleDefinitionName "Reader" -Scope "/subscriptions/OTHER-SUBSCRIPTION-ID"
```

## 4. Do a Dry Run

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

## 5. Go Live in Stages

Start small, and look at some assets in TOPdesk after each run. The first real run leaves servers, corrections and archiving out:

```powershell
$first = @{ WhatIfMode = $false; SkipServers = $true; SkipArchivePass = $true; MaxTemplateCorrections = 0 }
Start-AzAutomationRunbook @target -Name "Sync-HelpdeskAssets" -Parameters $first
```

Then turn these on **one at a time**, with a dry run before each:

1. **Servers:** leave out `SkipServers`.
2. **Corrections:** leave out `MaxTemplateCorrections`. Assets on the wrong template are then replaced, 10 per run at most.
3. **Archiving:** leave out `SkipArchivePass`. Keep it for as long as you use `SkipServers`, or your servers count as gone.

## 6. Run It Every Night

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
