# TOPdesk Helpdesk Reporting

An Azure Automation runbook (PowerShell 7.4) that reads tickets from the TOPdesk API and publishes service desk reports to a
SharePoint document library: one HTML page per month, fiscal quarter and fiscal year, with index pages that link them. It can
send a mail when reports were published. It only reads from TOPdesk.

| Path | What it is |
|---|---|
| `Source/HelpdeskReporting/` | The PowerShell module. This is what you edit |
| `Source/HelpdeskReporting/config/HelpdeskReporting.settings.example.json` | Every setting, with placeholders |
| `Source/HelpdeskReporting/config/panel.css` | Page layout, palette and fonts |
| `Source/HelpdeskReporting/tools/Build-Runbook.ps1` | Turns the module into the one runbook file |
| `Source/HelpdeskReporting/tools/Initialize-HelpdeskFactsStore.ps1` | Recovery tool, for a lost facts store |
| `Runbooks/Publish-HelpdeskReports.ps1` | The built runbook, which the button loads. Do not edit it |
| `Deployment/azuredeploy.json` | The template behind the Deploy to Azure button |
| `Tests/` | Pester 5+ tests; no live calls |

> **The reports are built from personal data.** Names of people are hidden unless you turn them on, but hiding names is not
> anonymising. Read [Privacy](#privacy) before you publish anything.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-helpdesk-reporting%2FDeployment%2Fazuredeploy.json)

Read the [deployment guide](../../docs/topdesk-helpdesk-reporting.md) before you press it.

## How It Works

```
Key Vault --> TOPdesk sign-in
TOPdesk   --> tickets and persons
                    |
              one HTML report per period
                    |
              facts.json: the headline figures of every published period
                    |
              year pages and home page
                    |
SharePoint <-- upload  -->  optional mail
```

One monthly schedule drives everything. Each run publishes the month that just ended, the fiscal quarter or year that closed
with it, and the quarter and year in progress "to date". A run part way through a month also reports that month to date. A
to-date page is replaced when its period closes. A period without tickets is skipped and named in the job output.

**Published figures are frozen.** A closed period is not generated again unless you use `Force`, so a late ticket edit does not
change a report that people have read. The figures live in `<StyledFolder>/data/facts.json`, and the index pages are built from
it. If that file is missing while year folders exist, the run stops instead of dropping those years from the indexes.

**Old years are deleted.** Each run removes the `FY####` folders older than `RetentionYears` before the current fiscal year.

Two sets of the same reports are written:

| Folder setting | Content |
|---|---|
| `StyledFolder` | Complete pages with a linked stylesheet, for opening from the library or a synced folder |
| `WebPartFolder` | Fragments and a scoped `report.css`, for a web part that shows HTML inside a SharePoint page. No web part is included |

## How the Figures Are Defined

- SLA is measured on completion, not closure, against the TOPdesk target date. TOPdesk moves that date while a ticket is on
  hold, so waiting for the caller does not count.
- Timings are medians.
- Aged work is the position at the end of the period over all open tickets, not only those raised in it.
- Staff per site counts people with both a site and a network login in TOPdesk.

The code expects these TOPdesk values, in `New-HelpdeskPanel.ps1`. Tickets with other values are left out of those tables
**without** a warning, so change them there if yours differ.

| Field | Values |
|---|---|
| Priority | `P1`, `P2`, `P3`, `P4` |
| Call type | `Incident`, `Request`, `Question`, `Feedback` |
| Entry type | `Email` |

## Permissions

The button assigns the Key Vault role. The rest stays with you, and the guide has the steps.

| Who | Needs | Why |
|---|---|---|
| Managed identity | `Key Vault Secrets User` on the vault, which holds only the two TOPdesk secrets | Read the TOPdesk sign-in |
| | Graph application permission `Sites.Selected` | Gives no access on its own |
| | `write` on the one site | Read and write the reports, delete expired years |
| | Only with mail: a role that can send on the Communication Services resource | Send the mail |
| TOPdesk operator | API access, and read on incidents and persons. No write rights | `GET /tas/api/incidents`, `GET /tas/api/persons` |

Use an Automation account for this job only: any runbook in an account can use the account's identity.

## Configuration

The button writes the settings from its form into the Automation variable `HelpdeskReporting-Config`, as JSON text. The runbook
reads them when it starts, and holds none itself. For a preview on your computer, the module reads the same JSON from
`Source/HelpdeskReporting/config/HelpdeskReporting.settings.json`, a filled-in copy of the example. Git ignores that file.

A run stops with the list of problems, before it contacts anything, while a placeholder remains or a value is missing or not
valid. Keep every key, also the empty ones.

| Setting | Meaning |
|---|---|
| `TopDeskHost` | Host name only, no path |
| `KeyVaultName`, `TopDeskUserSecret`, `TopDeskPasswordSecret` | The vault, and the **names** of the two secrets |
| `ManagedIdentityClientId` | `""` for the identity of the Automation account. The client ID of a user-assigned identity if you use one |
| `SiteHostName`, `SitePath`, `LibraryName` | The SharePoint site and library. If no library has that name, the site's first library is used |
| `StyledFolder`, `WebPartFolder` | Two different output folders in the library. Use folders that hold nothing else |
| `RetentionYears` | Fiscal years kept besides the current one, 1 or more |
| `HistoryStartsOn` | First day with usable tickets, `YYYY-MM-DD`. Used by a backfill |
| `FiscalYearStartMonth` | `1` for January. A fiscal year is named for the year it ends in |
| `OrganizationName` | Shown at the top of every page |
| `AccentColor`, `AccentSoftColor`, `AccentColorDark`, `AccentSoftColorDark` | Accent colours as `#rrggbb`, for light and dark mode |
| `AgedIncidentPlan` | Planned number of incidents open for more than a month |
| `SpecialistCategory` | One ticket category to show the operator tables without, and to leave out of the requestor table. `""` for none |
| `ImportDate` | Leave out all tickets created on this day, for a bulk import from an older system. `""` for none |
| `ExcludedSubcategories`, `ExcludedCallers` | Exact names to leave out, such as monitoring alerts and mail daemons. `[]` for none |
| `ShowPersonNames` | `true` names operators and requestors. Default `false`, also when missing. See [Privacy](#privacy) |
| `NotifyTo` | Mail recipients. `[]` sends no mail |
| `NotifyFrom`, `AcsEndpoint` | Sender address and `https://` endpoint of the Communication Services resource. Required once `NotifyTo` has a value |
| `ReportLandingUrl`, `ReportDocParameter` | A page whose web part opens the fragment named in this query parameter. With `""`, the mail links to the files |

In the form, `Accent Colors` and `Mail` are objects that hold the settings of those names. The parts of `Mail` are `recipients`,
`sender`, `endpoint`, `landingUrl` and `landingParameter`.

**Look.** The rest of the palette and the fonts are variables at the top of `panel.css`; the print and web part colours are in
`Get-HelpdeskReportStyle.ps1`. No fonts are included. To embed your own, put the `@font-face` rules in
`config/fonts-embedded.css`, name the fonts in `panel.css`, and [build your own runbook](#changing-the-code). In the web part
version, a host page can set the `--theme-*` variables listed in `Get-HelpdeskReportStyle.ps1`.

## Runbook Parameters

> **A plain start is a dry run.** It reads TOPdesk and generates the reports, but publishes nothing and sends no mail. To
> publish, set `WhatIfMode` to `false`, on the schedule too.

| Parameter | Default | Purpose |
|---|---|---|
| `WhatIfMode` | `true` | Generate only; no SharePoint, no mail. Only `false`, `no`, `0` or `off` publishes, so a typing mistake stays a dry run |
| `ReferenceDate` | today | Run as if it were this day |
| `SkipNotify` | `false` | Publish without mail |
| `Force` | `false` | Generate closed periods again and replace their figures |
| `Backfill` | `false` | Generate every period since `HistoryStartsOn` and rebuild the facts store. Ignores `ReferenceDate` |

A dry run doesn't contact SharePoint. It can't know what is published already, so it lists every period that is due.

## Preview on Your Computer

This reads TOPdesk and writes the pages to a folder on your computer, so you can look at them before anybody else does. It
doesn't use SharePoint and sends no mail. You need PowerShell 7.4 or newer and the settings file described under
[Configuration](#configuration).

```powershell
Import-Module ./Source/HelpdeskReporting/HelpdeskReporting.psd1
Connect-AzAccount

# Asks for the login name and the application password of the TOPdesk operator.
Connect-HelpdeskReporting -TopDeskCredential (Get-Credential)

$result = Invoke-HelpdeskReportRun -LocalRoot "C:\Temp\helpdesk-preview"
```

Without `-TopDeskCredential`, the two secrets are read from Key Vault as you, which needs the `Key Vault Secrets User` role.
With `-WhatIf`, nothing is written to the folder either. **Delete the folder afterwards:** it holds real data.

## Optional Mail

The mail goes through Azure Communication Services, with a verified sender domain. **Microsoft retires its Email service on
30 September 2028** and advises against building new things on it. New resources can still use it for now, and that may change at
any time. Without a resource that you already have, leave mail off.

The identity needs a role on that resource that allows sending. The built-in role works, but can also read the keys of the
resource, so the button doesn't assign it:

```powershell
New-AzRoleAssignment -ObjectId $identity -RoleDefinitionName "Communication and Email Service Owner" -Scope "RESOURCE-ID-OF-COMMUNICATION-SERVICES"
```

A custom role with only `Microsoft.Communication/CommunicationServices/read` and `/write` is narrower. The mail holds totals and
no names of people. A failed mail doesn't fail the job, because the reports are published by then.

## Privacy

`ShowPersonNames` is `false` unless set to `true`, and only `true` turns it on. While it is off:

- Operators appear as `Operator 1`, `Operator 2` and so on, and the 25 top requestors as `Requester 1` onwards, numbered by rank
  within each report. The same number can mean another person in another report. Tickets without an operator stay `Unassigned`.
- The job output doesn't show the TOPdesk login name, the Azure sign-in name or the mail recipients.

With `true`, reports name each **operator** with ticket count, resolution time and SLA result, and the **25 people who raised the
most tickets**, with their site and most common subcategory (the category where a ticket has none).

**Hiding names is not anonymising.** A reader who knows the team or can search TOPdesk may work out who a number is from the
counts, site and subcategory, above all in small teams and at small sites. This can still count as performance monitoring of
employees. Before the first real run:

- Check whether you need a legal basis, a notice to staff or agreement from employee representatives.
- Limit the site to people who need the reports. Its permissions are the only access control.
- Set `RetentionYears` to what you may keep. Deleted folders stay in the SharePoint recycle bin for a while.

**What the setting does not cover:**

- Reports already published keep their names. Closed periods are not generated again on their own; run a backfill (or `Force`)
  after turning names off, and check the SharePoint version history, which keeps the earlier files.
- Category, subcategory, site, channel and organisation names, and the sender address in the mail, are printed as entered. Do
  **not** put people's names in them.
- `Get-HelpdeskTicket` and `Get-HelpdeskPerson` return the TOPdesk data, names included, to whoever calls them.
- Error messages quote what TOPdesk, Graph, Azure or the mail service answered, unfiltered.

`data/facts.json` holds totals per period and no names. Ticket subjects and descriptions are read but not published.

## Changing the Code

1. Edit the module in `Source/HelpdeskReporting/`.
2. Run `./Source/HelpdeskReporting/tools/Build-Runbook.ps1`, which writes the runbook. A test fails while the two differ.
3. Run `Invoke-Pester ./Tests` with Pester 5 or later. The tests need no settings file and contact nothing.

To run your own version, import the built file into the Automation account, or give its address as `Runbook Uri` in the form.

## Known Limits

- **This version has changes that were only tested offline**, and the Deploy to Azure button is new. The tool itself runs in a
  live environment. The tests use made-up tickets. Sign-in, the permissions and the live TOPdesk, Graph and mail calls are not covered.
- A closed period that was skipped because it had no tickets is not tried again by itself. Run once with `ReferenceDate` set to
  a day in the month after it.
- Days are cut in the time zone of the computer that runs the code. An Automation job uses UTC, so a preview on your computer
  can differ slightly around midnight.
- A run part way through the first month of a fiscal year makes no year-to-date page for the new year.
- After rebuilding the facts store with `Initialize-HelpdeskFactsStore.ps1`, periods still in progress count as finished. Run
  once with `Force` when they close.
- The TOPdesk API ignores query parameters it does not know and then returns everything. Test any filter you add.
- The code uses the public Azure and Graph endpoints; sovereign clouds need changes.
