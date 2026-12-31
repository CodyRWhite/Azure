# Policy Remediation Runbook

`Remediate-EIServerInventory.ps1` is an optional Azure Automation runbook. Once a day it starts remediation tasks for
servers that are not compliant with the Enhanced Inventory server policy (`ei-server-inventory`). Azure Policy handles new
and changed servers by itself, but not servers that existed before the assignment or lost the extension later.

## What It Does

- Signs in as the system-assigned managed identity of the Automation account.
- Goes through every enabled subscription the identity can see and skips those without the `ei-server-inventory`
  assignment **at subscription scope**.
- Reads the compliance state. When everything is compliant, it creates nothing.
- Starts one remediation task (mode `ExistingNonCompliant`) for each policy reference with non-compliant servers:
  `arc`, `azurevm`, `arc-linux`, `azurevm-linux`. The task name is `ei-server-<reference>-auto-<UTC time>`.
- Writes an error when a task cannot be started and continues with the next one. The last line of the output is
  `Total remediation tasks created: N`.

**It does not find an assignment made at a management group** (`Deploy-ServerInventoryPolicy.ps1 -Scope ManagementGroup`,
the default there). Use it with `-Scope Subscription`, or adapt the lookup.

## Set-up

1. Use an Azure Automation account with a system-assigned managed identity.
2. Give the identity the role **Resource Policy Contributor** on each target subscription, or on a management group above
   them. With the management group, new subscriptions are covered without a change.
3. Import the script as a PowerShell 7 runbook. It uses `Az.Accounts`, `Az.Resources` and `Az.PolicyInsights`; check that
   the runtime contains all three.
4. Start it once by hand and read the output. Then publish it and link a daily schedule.

There is no configuration block and nothing to replace. The deployment of the extension runs under the policy assignment's
own managed identity, not under this one.

## Parameters

| Parameter | Default |
|---|---|
| `-PolicyAssignmentName` | `ei-server-inventory` |
| `-PolicyReferenceIds` | `@("arc", "azurevm", "arc-linux", "azurevm-linux")` |

## Expected Failures

A remediation task shows `Failed` when its scope contains stopped or deallocated VMs ("Cannot modify extensions in the VM
when the VM is not running"). Those VMs are picked up by a later run, once they are running. Look into a failed task only
when a running VM failed.
