# Enhanced Inventory

Intune tells you what a device is. This tells you what's in it: hardware, software, services, security settings, batteries and
docks, in tables that you can query. It covers Windows workstations, and Windows and Linux servers in Azure or Azure Arc.

> [!NOTE]
> **In use, with recent changes.** This tool runs in a live environment. This version has changes that were only tested offline, and the
> Deploy to Azure button is new. Start with one test device.

**[Follow the guide](../../docs/enhanced-inventory.md)** to deploy it with the Deploy to Azure button.

## How It Works

1. A PowerShell module on the device collects the inventory once a day and sends it as one JSON document.
2. A Function App checks who the sender claims to be, and passes the data on.
3. Data collection rules write it to tables in Log Analytics.
4. Workbooks show it.

## What's in This Folder

| Folder | What it holds |
|---|---|
| [`module/`](module/README.md) | The agent, and the full list of what it collects |
| [`deployment/`](deployment/README.md) | Installers and Intune remediations for devices and servers |
| [`function-app/`](function-app/README.md) | The Function App, the table schemas, the policy, and scripts for a setup without the button |
| [`template/`](template/README.md) | The template behind the button |
| [`workbooks/`](workbooks/README.md) | Three Azure Monitor workbooks |
| [`docs/`](docs/Module-Overview.md) | How it works, [deployment with scripts](docs/Deployment.md), [Linux servers](docs/Linux-Deployment.md) and [what must match](docs/Solution-Map.md) |

## Know Before You Start

- **The upload address is open to the internet, and the sender isn't proven.** The Function App accepts data from anybody who knows
  the right IDs. It never returns inventory. See [What the Trust Gates Prove](function-app/README.md#what-the-trust-gates-prove).
- **The agent runs as SYSTEM or root.** It only loads a module package with the SHA-256 value that you configured.
- **It collects personal data:** account names, last sign-ins, serial numbers, and IP and MAC addresses.
- **Vendor downloads are off.** Dell BIOS settings and HP dock firmware need a vendor module or package that the agent only fetches
  when you allow it. See [Changes the Module Makes on a Device](module/README.md#changes-the-module-makes-on-a-device).

## Tests

They need PowerShell 7 and Pester 5 or later, and no connection to Azure:

```powershell
Invoke-Pester -Path .\module\tests, .\function-app\test, .\deployment\tests, .\template\tests
```

## Credits

Enhanced Inventory builds on [IntuneEnhancedInventory](https://github.com/MSEndpointMgr/IntuneEnhancedInventory) by MSEndpointMgr.
The HP parts come from Gary Blok and Dan Felman, in [garytown](https://github.com/gwblok/garytown). Both are under the MIT license:
see the [third-party notices](THIRD-PARTY-NOTICES.txt).
