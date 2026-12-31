<p align="center"><img src="docs/images/wiki/banner.svg" alt="Azure: Automations and Log Analytics, kept as code in one place." width="720"></p>

<p align="center">
  <a href="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml"><img src="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml/badge.svg" alt="Checks"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-2F519A" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/PowerShell-7.4-2F519A" alt="PowerShell 7.4">
  <img src="https://img.shields.io/badge/Python-3.10%2B-2F519A" alt="Python 3.10 or newer">
</p>

One repository for Azure work, so there's a single place to look: two TOPdesk automations and an inventory of your devices.
Each piece stands on its own: it comes with its own notes and tests, and you deploy only what you need.

- **Deploy with a button.** Each of the three tools has a Deploy to Azure button that creates a resource group for it.
- **Nothing runs until you say so.** The button starts and schedules nothing, so the first run is yours to choose.
- **Look before it writes.** Both TOPdesk runbooks do a dry run unless you ask for the real one.
- **Sign-ins stay in Azure.** The tools run with managed identities, and the TOPdesk login is kept in Key Vault.
- **Test without Azure.** The tests run offline, with made-up data and without a sign-in.

<p align="center">
  <picture>
    <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="docs/images/guides/overview-phone-dark.svg">
    <source media="(max-width: 600px)" srcset="docs/images/guides/overview-phone-light.svg">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/guides/overview-dark.svg">
    <img alt="Enhanced Inventory collects details from your devices and servers and writes them to Log Analytics. The TOPdesk Asset Sync reads Log Analytics, Intune and Azure, and keeps the assets in TOPdesk up to date. TOPdesk Helpdesk Reporting reads TOPdesk tickets and publishes report pages to SharePoint." src="docs/images/guides/overview-light.svg" width="800">
  </picture>
</p>

## Status

> [!NOTE]
> **In use, with recent changes.** These tools run in a live environment. The versions published here have changes that were only
> tested offline, and the Deploy to Azure buttons are new. Start with the dry run or a test device.

KQL queries and alert rules are planned: the first query isn't written yet.

## What It Looks Like

<p align="center">
  <picture>
    <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="docs/images/guides/report-page-phone-dark.png">
    <source media="(max-width: 600px)" srcset="docs/images/guides/report-page-phone-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/guides/report-page-dark.png">
    <img alt="The top of a monthly report: tickets handled, share within target, median first response and time to resolve, tickets still open, people served, and a bar for each day of the month." src="docs/images/guides/report-page-light.png" width="800">
  </picture>
</p>

<p align="center"><em>A monthly report from TOPdesk Helpdesk Reporting, with made-up tickets.</em></p>

## What Is in It

| Tool | What it does |
|---|---|
| **[TOPdesk Asset Sync](docs/topdesk-asset-sync.md)**<br>[Folder](automations/topdesk-asset-sync/README.md)<br><a href="https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-asset-sync%2FDeployment%2Fazuredeploy.json"><img src="https://aka.ms/deploytoazurebutton" alt="Deploy to Azure" width="132"></a> | Brings Intune devices and servers into TOPdesk as assets, and keeps them up to date |
| **[TOPdesk Helpdesk Reporting](docs/topdesk-helpdesk-reporting.md)**<br>[Folder](automations/topdesk-helpdesk-reporting/README.md)<br><a href="https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Fautomations%2Ftopdesk-helpdesk-reporting%2FDeployment%2Fazuredeploy.json"><img src="https://aka.ms/deploytoazurebutton" alt="Deploy to Azure" width="132"></a> | Publishes monthly, quarterly and yearly service desk reports from TOPdesk to SharePoint |
| **[Enhanced Inventory](docs/enhanced-inventory.md)**<br>[Folder](log-analytics/enhanced-inventory/README.md)<br><a href="https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Flog-analytics%2Fenhanced-inventory%2Ftemplate%2Fazuredeploy.json"><img src="https://aka.ms/deploytoazurebutton" alt="Deploy to Azure" width="132"></a> | Collects hardware, software and security details of your devices into Log Analytics |

**Read the guide before you press.** The sync archives assets that a run doesn't see, the reports are about people, and the
inventory agent runs as SYSTEM or root and collects personal data.

Besides an Azure subscription, this is what each one works with:

| Tool | You also need |
|---|---|
| TOPdesk Asset Sync | TOPdesk, Intune, and an inventory of your devices in Log Analytics |
| TOPdesk Helpdesk Reporting | TOPdesk, and a SharePoint site for the reports |
| Enhanced Inventory | Windows devices joined to Entra ID with Intune Remediations, or servers in Azure or Azure Arc |

## How It Works

Here's the asset sync. It can use what Enhanced Inventory collects, or another inventory that writes to Log Analytics.

<p align="center">
  <picture>
    <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="docs/images/guides/sync-flow-phone-dark.svg">
    <source media="(max-width: 600px)" srcset="docs/images/guides/sync-flow-phone-light.svg">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/guides/sync-flow-dark.svg">
    <img alt="The asset sync takes devices from Intune, hardware details from Log Analytics and servers from Azure. It matches them to their assets, and creates, updates or archives assets in TOPdesk." src="docs/images/guides/sync-flow-light.svg" width="800">
  </picture>
</p>

## What Goes Where

| Folder | What it's for |
|---|---|
| [`automations/`](automations/README.md) | Runbooks, functions, logic apps and scheduled scripts |
| [`log-analytics/`](log-analytics/README.md) | Enhanced Inventory, KQL queries, alert rules and workbooks |
| [`docs/`](docs/INDEX.md) | The guides, which the wiki is made from |
| [`tools/`](tools) | The repository check, the test runner and the script that draws the diagrams |

## Quick Start

Start on your own computer, with nothing touched in Azure. You need Git and Python 3.10 or newer:

```sh
git clone https://github.com/CodyRWhite/Azure.git
cd Azure
python3 tools/check_repository.py
```

It ends with `no problems`. With PowerShell 7 and Pester 5, you can run the tests of all three tools too:

```sh
pwsh tools/run_powershell_tests.ps1
```

Ready to deploy one?

1. **Read its guide**, starting with what you need first.
2. **Press the button** and fill in the form.
3. **Finish the setup** as the guide says: the permissions that the button can't give, and for Enhanced Inventory also the
   function code and the agent.
4. **Start small:** a dry run for the TOPdesk tools, one test device for Enhanced Inventory.

[Getting Started](docs/getting-started.md) covers the tools you need and how to look before you deploy.

## Guides

| Guide | What it's for |
|---|---|
| [Getting Started](docs/getting-started.md) | The tools you need, and how to try something safely |
| [Automations](docs/automations.md) | How an automation is built, tested and deployed |
| [TOPdesk Asset Sync](docs/topdesk-asset-sync.md) | How to keep TOPdesk assets in step with Intune and Azure |
| [TOPdesk Helpdesk Reporting](docs/topdesk-helpdesk-reporting.md) | How to publish monthly service desk reports to SharePoint |
| [Enhanced Inventory](docs/enhanced-inventory.md) | How to collect hardware, software and security details of your devices |
| [Log Analytics](docs/log-analytics.md) | How queries, alert rules and workbooks are kept |
| [Working Safely](docs/working-safely.md) | What never gets committed, and the checks on each change |

## Taking Part

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT License](LICENSE)

Ideas and bug reports are welcome. Please report security problems **in private**, as [Security](SECURITY.md) says. Enhanced
Inventory builds on the work of others, whose licenses are kept in its
[third-party notices](log-analytics/enhanced-inventory/THIRD-PARTY-NOTICES.txt).

This is an independent project and is not affiliated with Microsoft.
