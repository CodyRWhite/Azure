# Getting started

What you need on your computer, and how to try something from this repository without changing your Azure account.

## Tools

- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), which can also install Bicep with `az bicep install`
- [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell), for automations written in it
- Python 3.10 or newer, for the check of this repository

## Sign in

```sh
az login
az account show --query name
```

The second command shows the subscription that is selected. Look at it each time before you deploy.

## Your own values

Real names and IDs don't belong in this repository. Copy an example file to one with `.local.` in its name, such as
`main.local.bicepparam`, and fill it in there. Git ignores those files.

## Look before you deploy

```sh
az deployment group what-if --resource-group YOUR-GROUP --template-file main.bicep --parameters main.local.bicepparam
```

This lists what would be created, changed or deleted, and does none of it. The folder of each piece names its real files.
