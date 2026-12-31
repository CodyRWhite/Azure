# TOPdesk Helpdesk Reporting

Somebody always asks how the service desk did last month. This runbook answers on the first of every month: it reads your
TOPdesk tickets and publishes monthly, quarterly and yearly report pages to a SharePoint site. This guide takes you from a
button to a monthly schedule.

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/report-page-phone-dark.png">
  <source media="(max-width: 600px)" srcset="images/guides/report-page-phone-light.png">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/report-page-dark.png">
  <img alt="The top of a monthly report: tickets handled, share within target, median first response and time to resolve, tickets still open, people served, and a bar for each day of the month." src="images/guides/report-page-light.png" width="800">
</picture>

*A monthly report with made-up tickets.*

> [!WARNING]
> **These reports are about people.** They show how much each operator handled and how fast. Names are hidden by default, but
> somebody who knows the team can often tell who is who. Read [Privacy First](#privacy-first) before you publish anything.

> [!NOTE]
> **Not tried on a live environment yet.** The tests use made-up tickets. This version of the runbook, the button and the steps
> below haven't been run against a real Azure, SharePoint or TOPdesk environment.

## Privacy First

- **Names are off.** People appear as `Operator 1` or `Requester 1`. That hides names, but does **not** make the reports
  anonymous.
- **Settle the rules.** Check whether you need a legal basis, a notice to staff or agreement from employee representatives.
- **Use a site of its own**, open only to the people who need the reports. The permissions of the site are the only access
  control.
- **Keep it as short as you may.** Each run deletes the fiscal years outside the number you choose.

The [README of the automation](../automations/topdesk-helpdesk-reporting/README.md#privacy) lists what the setting for names
covers, and what it doesn't.

## What You Need First

| Where | What |
|---|---|
| Azure | A subscription where you are Owner, or Contributor together with User Access Administrator |
| Entra | Somebody with at least the Privileged Role Administrator role, once, for the permission in step 2 |
| SharePoint | A site with a document library, and a SharePoint Administrator who is a member of that site, once, for step 3 |
| TOPdesk | An operator for this tool only, with an application password. It needs to read incidents and persons, and nothing else |
| Your computer | PowerShell 7.4 or newer with the modules `Az.Accounts`, `Az.Resources`, `Az.Automation` and `Microsoft.Graph.Authentication` |

The reports expect the priorities `P1` to `P4` and the call types `Incident`, `Request`, `Question` and `Feedback`. Tickets with
other values are missing from those tables **without** an error. The
[README](../automations/topdesk-helpdesk-reporting/README.md#how-the-figures-are-defined) says where to change them.

## What the Button Creates

| Resource | What it's for |
|---|---|
| Resource group | Holds everything below |
| Automation account | Runs the reports, with an identity of its own and PowerShell 7.4 |
| Key Vault | Keeps the TOPdesk sign-in |
| Azure role | The identity may read the secrets in that Key Vault |
| Runbook and settings | The reporting itself, and your answers from the form |

It doesn't start, schedule or publish anything. Azure bills for the job minutes and the Key Vault requests.

## 1. Press the Button

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-helpdesk-reporting%2FDeployment%2Fazuredeploy.json)

The Azure portal opens a form. Choose your subscription and a region, and fill in the rest. These need some care:

- **Top Desk Login Name** and **Top Desk Application Password:** the operator's login name, and its **application password**. A
  normal sign-in password does not work.
- **Share Point Host Name** and **Share Point Site Path:** for `https://yourcompany.sharepoint.com/sites/helpdesk-reports`, these
  are `yourcompany.sharepoint.com` and `/sites/helpdesk-reports`. A Teams private channel has a site of its own, so use that path.
- **Report Folder** and **Web Part Folder:** two folders that hold nothing else. The runbook deletes old years in them.
- **History Starts On:** the first day with usable tickets, such as `2024-01-01`.
- **Fiscal Year Start Month:** `1` for January. A fiscal year is named for the year it ends in.
- **Show Person Names:** leave it at `false` until you have settled the rules above.

The other fields have a default that works. The
[settings table](../automations/topdesk-helpdesk-reporting/README.md#configuration) explains each one. Then select
**Review + create**, look at what it says, and create it.

## 2. Let It Ask for a Site

This permission belongs to Microsoft Graph and not to a resource, so the button leaves it to you. It gives access to **no** site
by itself: that's step 3. Sign in as somebody with at least the Privileged Role Administrator role:

```powershell
Connect-AzAccount
Set-AzContext -Subscription "YOUR-SUBSCRIPTION"

$account  = Get-AzResource -ResourceGroupName "YOUR-GROUP" -ResourceType "Microsoft.Automation/automationAccounts" -Name "YOUR-ACCOUNT"
$identity = $account.Identity.PrincipalId
$graph    = (Invoke-AzRestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals(appId='00000003-0000-0000-c000-000000000000')").Content | ConvertFrom-Json
$role     = $graph.appRoles | Where-Object value -eq "Sites.Selected"
$body     = @{ principalId = $identity; resourceId = $graph.id; appRoleId = $role.id } | ConvertTo-Json
Invoke-AzRestMethod -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$identity/appRoleAssignments" -Payload $body
```

The last command answers with status code 201 when it worked. Then show the client ID of the identity, which step 3 needs:

```powershell
((Invoke-AzRestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$identity").Content | ConvertFrom-Json).appId
```

## 3. Give It the One Site

This lets the identity write to the site for the reports, and to no other. Use a **new** PowerShell window, because the Azure and
Graph modules don't always get along in one. Sign in as a SharePoint Administrator who is a member of the site:

```powershell
Connect-MgGraph -Scopes "Sites.FullControl.All"

$site = Invoke-MgGraphRequest -Uri "https://graph.microsoft.com/v1.0/sites/yourcompany.sharepoint.com:/sites/YOUR-SITE"
$site.webUrl   # check that this is the right one

$body = @{
    roles               = @("write")
    grantedToIdentities = @(@{ application = @{ id = "CLIENT-ID-FROM-STEP-2"; displayName = "Helpdesk reports" } })
} | ConvertTo-Json -Depth 5
Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/sites/$($site.id)/permissions" -Body $body
```

The sign-in asks an administrator to agree to a broad permission for the Microsoft Graph PowerShell app. It's needed for this one
command only. Agree for yourself and **not** for the whole organization, and take it back in Entra afterwards if you don't use
it for anything else.

## 4. Do a Dry Run

```powershell
$target = @{ ResourceGroupName = "YOUR-GROUP"; AutomationAccountName = "YOUR-ACCOUNT" }
$job = Start-AzAutomationRunbook @target -Name "Publish-HelpdeskReports" -Parameters @{ WhatIfMode = $true }
Get-AzAutomationJob @target -Id $job.JobId | Select-Object Status
```

A plain start is a dry run too, but giving `WhatIfMode` yourself makes it clear which kind of run you start. It reads TOPdesk,
generates the reports and throws them away. When the status is `Completed`, open the job in the Azure portal and compare the
ticket counts with TOPdesk.

A dry run does **not** contact SharePoint, so it can't tell you whether step 3 worked.

**Want to see the pages first?** You can
[make a preview on your own computer](../automations/topdesk-helpdesk-reporting/README.md#preview-on-your-computer), without
publishing anything.

## 5. Publish for the First Time

Make sure that **only you** can open the site. Then publish, without a mail:

```powershell
Start-AzAutomationRunbook @target -Name "Publish-HelpdeskReports" -Parameters @{ WhatIfMode = $false; SkipNotify = $true }
```

Open `Home.html` in the folder for the reports, and check these:

- **The figures** match what you know about last month.
- **Nobody is named**, unless you meant it.
- **The category and site names** are fit for the people who will read them.

To fill in the past as well, run it once with `Backfill`. It generates every period since the first day in your settings, and
replaces what's there:

```powershell
Start-AzAutomationRunbook @target -Name "Publish-HelpdeskReports" -Parameters @{ WhatIfMode = $false; SkipNotify = $true; Backfill = $true }
```

Happy with it? **Now** give your readers access to the site.

## 6. Run It Every Month

One schedule is enough: the runbook works out by itself whether a quarter or a year has closed. The first run is on the first of
next month.

```powershell
$now   = [DateTime]::UtcNow
$first = [DateTimeOffset]::new($now.Year, $now.Month, 1, 4, 0, 0, [TimeSpan]::Zero).AddMonths(1)

New-AzAutomationSchedule @target -Name "HelpdeskReports-Monthly" -StartTime $first -MonthInterval 1 -DaysOfMonth One -TimeZone "Etc/UTC"
Register-AzAutomationScheduledRunbook @target -RunbookName "Publish-HelpdeskReports" -ScheduleName "HelpdeskReports-Monthly" -Parameters @{ WhatIfMode = $false }
```

With a fiscal year that starts in January, the runs publish this:

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/report-calendar-phone-dark.svg">
  <source media="(max-width: 600px)" srcset="images/guides/report-calendar-phone-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/report-calendar-dark.svg">
  <img alt="Each run publishes the month before it. The runs of April, July, October and January also close a quarter, and the run of January closes the year. In between, the open quarter and year are published to date." src="images/guides/report-calendar-light.svg">
</picture>

Keep the schedule in UTC. The job takes its date from a clock in UTC, so another time zone can make it report the wrong month.

Set an alert for failed jobs too, so that a missing report doesn't go unnoticed. Azure stops a job after three hours and gives it
400 MB of memory. If a large backfill needs more, a Hybrid Runbook Worker runs it on a machine of your own.

**A mail after each run** is possible, through Azure Communication Services. Microsoft is retiring that mail service, so read
[Optional Mail](../automations/topdesk-helpdesk-reporting/README.md#optional-mail) first.

## When Something Goes Wrong

| What you see | What to do |
|---|---|
| `The settings are not complete, so nothing was contacted` | Correct the settings it names, as described under [Change It Later](#change-it-later) |
| `Could not read secret` with HTTP 403 | The role on the Key Vault is new. Wait, and try again |
| `TOPdesk rejected the credentials (401)` | Check that the first secret is the login name, and the second an application password |
| `TOPdesk accepted the credentials but refused the call (403)` | Give the operator API access, and read on incidents and persons |
| `Graph refused` with 403 | Check steps 2 and 3. A new permission can take **hours** to arrive, so wait before you change anything |
| `Graph could not find` with 404 | Check the path of the site |
| `Skipped, no tickets in the period` | Normal for a period that has just begun. For a full month, check what the operator may see in TOPdesk |
| `No facts store was found` | `data/facts.json` is gone. Restore it from the SharePoint recycle bin, or run once with `Backfill` |

## Change It Later

**Settings:** press the button again with the same names, and fill in the form again. Leave the login name and password empty to
keep the ones that are stored. This also brings the newest runbook, and the schedule uses it from its next run on, so do a dry
run afterwards.

**One setting only:** edit the variable `HelpdeskReporting-Config` in the Automation account. It holds the settings as JSON text.

**A closed period** keeps the figures it was published with. To generate one again, start the runbook with `Force = $true`,
`WhatIfMode = $false`, and `ReferenceDate` set to the first day after that period, such as `2026-04-01` for March 2026. Quarters
and years that close on that day are replaced too.

## Remove It

1. **Stop the schedule** first: delete `HelpdeskReports-Monthly`.
2. **Take away** the identity's role on a Communication Services resource, if you gave it one.
3. **Delete the resource group**, if it holds nothing else. The identity goes with it, and its access to the site ends.
4. **Delete the reports** in SharePoint, if nobody needs them. They stay until you do, also in the recycle bin and the version
   history.

Azure keeps a deleted Key Vault for a while, and its name stays taken until then. Nothing changes in TOPdesk.
