# Automations

An automation is easier to trust when you can read it, test it, deploy it and remove it on its own. This is how each one is
built here. Two examples are the
[TOPdesk Asset Sync](topdesk-asset-sync.md) and the [TOPdesk Helpdesk Reporting](topdesk-helpdesk-reporting.md).

## What's in a Folder

- **`README.md`** says what it does, when it runs, the permissions it needs, what it costs, and how to remove it.
- **The code**, with its tests.
- **The files that deploy it**, with an example of the settings that has no real values in it.

## Permissions

- **Use a managed identity**, so there's no password to look after.
- **Give it the smallest role that works**, on the smallest scope that works: a resource group rather than a subscription.
- **Keep no passwords or keys in settings.** If a key can't be avoided, read it from Key Vault when the automation runs.

## Changing or Deleting Things

An automation that changes or deletes something has a dry-run mode, which lists what it would do. That mode is the default,
and you have to ask for the real run. Running it twice does no harm.

## Before It Goes Live

1. **Test it:** the tests pass without a connection to Azure.
2. **Try it dry:** a dry run in a test resource group shows what you expect.
3. **Check the deployment:** `what-if` shows nothing surprising.
4. **Plan for a bad day:** a failed run gets noticed, for example by an alert rule.
