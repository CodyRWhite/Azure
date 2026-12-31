<p align="center"><img src="docs/images/wiki/banner.svg" alt="Azure: Automations and Log Analytics, kept as code in one place." width="720"></p>

<p align="center">
  <a href="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml"><img src="https://github.com/CodyRWhite/Azure/actions/workflows/checks.yml/badge.svg" alt="Checks"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-2F519A" alt="MIT license"></a>
</p>

One repository for Azure work. Each piece stands on its own: it has its own notes and tests, and you deploy only what you need.

> [!NOTE]
> The repository is new. The layout and the checks are in place, and the first automations and queries are still to come.

| Folder | What is in it |
|---|---|
| [`automations/`](automations/README.md) | Runbooks, functions, logic apps and scheduled scripts |
| [`log-analytics/`](log-analytics/README.md) | KQL queries, alert rules and workbooks |
| [`docs/`](docs/getting-started.md) | The guides, which the wiki is made from |

## Guides

- [Getting started](docs/getting-started.md): the tools you need and how to try something safely
- [Automations](docs/automations.md): how an automation is built, tested and deployed
- [Log Analytics](docs/log-analytics.md): how queries, alerts and workbooks are kept
- [Working safely](docs/working-safely.md): what never gets committed, and the checks on each change

## Taking part

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT license](LICENSE)
