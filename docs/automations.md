# Automations

How an automation is built here, so that each one can be read, tested, deployed and removed on its own.

## What is in a folder

- `README.md`: what it does, when it runs, the permissions it needs, what it costs, and how to remove it
- the code and its tests
- the files that deploy it, and an example of the settings without real values

## Permissions

Use a managed identity, and give it the smallest role that works on the smallest scope that works: a resource group rather
than a subscription. Keep no passwords or keys in settings. If a key can't be avoided, read it from Key Vault when it runs.

## Changing or deleting things

An automation that changes or deletes something has a dry-run mode, which lists what it would do. That mode is the default,
and the real run has to be asked for. Running it twice does no harm.

## Before it goes live

1. The tests pass without a connection to Azure.
2. A dry run in a test resource group shows what you expect.
3. `what-if` for the deployment shows nothing surprising.
4. A failed run is noticed, for example by an alert rule.
