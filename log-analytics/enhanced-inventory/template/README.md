# Template

`azuredeploy.json` is the template behind the Deploy to Azure button in the [guide](../../../docs/enhanced-inventory.md). It is a
subscription deployment, so it can create its own resource group.

| Nested deployment | What it creates |
|---|---|
| `ei-workspace` | The Log Analytics workspace, unless you gave an existing one |
| `ei-tables` | The 16 tables, in the workspace's own resource group and subscription |
| `ei-data` | The data collection endpoint and the three data collection rules |
| `ei-app` | Two storage accounts, the plan, the Function App, Application Insights, and Monitoring Metrics Publisher on the three rules |
| `ei-workspace-reader` | Log Analytics Reader on the workspace, only with `enableBiosCatalog` |
| `ei-workbooks` | The three workbooks |

With `allowServersInThisSubscription`, the template also creates the custom role *Enhanced Inventory Server Reader* and assigns it
on the subscription.

## Schemas and Workbooks

The tables, the rules and the workbooks have one source each: the `dcr-config` files in
[`function-app/Deploy`](../function-app/Deploy/README.md) and the `workbook.json` files. A script copies them into the template.
Run it after every change to one of those files:

```bash
python3 update_template.py          # write the template
python3 update_template.py --check  # only say whether it is up to date
```

Everything else in the template is written by hand. The script leaves it alone.

## Tests

The tests need Pester 5 or later and no connection:

```powershell
Invoke-Pester -Path .\tests
```

They compare the template with the schemas and workbooks, check that it has every setting the function code reads, and check that
it returns no keys and starts nothing. They don't replace a real deployment.
