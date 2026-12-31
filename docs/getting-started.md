# Getting Started

You can try something from this repository without changing your Azure account. Here's what you need on your computer, and how
to look before you leap.

## Tools

- **[Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli)** signs you in and deploys. It can also install Bicep
  with `az bicep install`.
- **[PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell)** is only for automations
  written in it.
- **Python 3.10 or newer** runs the check of this repository.

## Sign In

```sh
az login
az account show --query name
```

The second command shows the subscription that's selected. Look at it each time before you deploy, because that's where
everything ends up.

## Your Own Values

Real names and IDs do **not** belong in this repository. Copy an example file to one with `.local.` in its name, such as
`main.local.bicepparam`, and fill it in there. Git ignores those files.

## Look Before You Deploy

```sh
az deployment group what-if --resource-group YOUR-GROUP --template-file main.bicep --parameters main.local.bicepparam
```

This lists what would be created, changed or deleted, and does none of it. The file names here are examples: the folder of
each piece names its real ones.
