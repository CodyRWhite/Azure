<p align="center"><img src="docs/images/wiki/banner.svg" alt="Azure: Automations and Log Analytics, kept as code in one place." width="720"></p>

<p align="center">
  <a href="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml"><img src="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml/badge.svg" alt="Checks"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-2F519A" alt="MIT license"></a>
</p>

One repository for Azure work, so there's a single place to look. Each piece stands on its own: it comes with its own notes
and tests, and you deploy only what you need.

> [!NOTE]
> **The repository is new.** Nothing here has been tried on a live environment yet. The first queries are planned.

## What Goes Where

| Folder | What it's for |
|---|---|
| [`automations/`](automations/README.md) | Runbooks, functions, logic apps and scheduled scripts |
| [`log-analytics/`](log-analytics/README.md) | Enhanced Inventory, KQL queries, alert rules and workbooks |
| [`docs/`](docs/getting-started.md) | The guides, which the wiki is made from |

## Guides

- **[Getting Started](docs/getting-started.md):** the tools you need, and how to try something safely
- **[Automations](docs/automations.md):** how an automation is built, tested and deployed
- **[TOPdesk Asset Sync](docs/topdesk-asset-sync.md):** how to keep TOPdesk assets in step with Intune and Azure
- **[TOPdesk Helpdesk Reporting](docs/topdesk-helpdesk-reporting.md):** how to publish monthly service desk reports to SharePoint
- **[Enhanced Inventory](docs/enhanced-inventory.md):** how to collect hardware, software and security details of your devices
- **[Log Analytics](docs/log-analytics.md):** how queries, alert rules and workbooks are kept
- **[Working Safely](docs/working-safely.md):** what never gets committed, and the checks on each change

## Taking Part

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT License](LICENSE)
