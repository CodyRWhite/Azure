<#
.SYNOPSIS
    Daily remediation of non-compliant servers for the Enhanced Inventory (server) policy,
    across every subscription the Automation identity can see.

.DESCRIPTION
    Runs as the Automation account's system-assigned managed identity. Enumerates all enabled
    subscriptions visible to that identity and, in each one that has the "ei-server-inventory"
    initiative assignment, reads compliance state. If any resources are non-compliant it starts
    a policy remediation task per policy reference (arc / azurevm / arc-linux / azurevm-linux;
    references absent from the initiative have no non-compliant records and are skipped).
    Subscriptions without the assignment, or with nothing non-compliant, are skipped.

    The assignment is looked up at SUBSCRIPTION scope only. An assignment made at a management
    group is not found, and its subscriptions are skipped.

    Fully dynamic: a newly onboarded subscription is covered automatically as soon as the
    Automation managed identity has rights there (grant it Resource Policy Contributor at a
    management group that covers your subscriptions so no runbook change is ever needed).

    The remediation DEPLOYMENT runs under each assignment's OWN managed identity (which holds
    Virtual Machine Contributor + Azure Connected Machine Resource Administrator in its sub),
    not this Automation identity. This runbook only needs to read policy state and create
    remediations, i.e. the "Resource Policy Contributor" role.

    Discovery mode is ExistingNonCompliant: it acts on resources the latest compliance scan has
    already flagged. New/updated servers are remediated automatically by the DINE policy on
    resource create/update; this runbook is the backstop for pre-existing and drifted ones.
#>
param(
    [string]   $PolicyAssignmentName = "ei-server-inventory",
    [string[]] $PolicyReferenceIds   = @("arc", "azurevm", "arc-linux", "azurevm-linux")
)

$ErrorActionPreference = "Stop"

Write-Output "[$(Get-Date -Format o)] Connecting with system-assigned managed identity..."
Connect-AzAccount -Identity | Out-Null

$subscriptions = Get-AzSubscription | Where-Object { $_.State -eq "Enabled" }
Write-Output "Enabled subscriptions visible to this identity: $($subscriptions.Count)"

$totalCreated = 0

foreach ($sub in $subscriptions) {
    Set-AzContext -SubscriptionId $sub.Id | Out-Null
    $scope = "/subscriptions/$($sub.Id)"

    # Skip subscriptions that don't have the server-inventory assignment.
    $assignment = $null
    try {
        $assignment = Get-AzPolicyAssignment -Name $PolicyAssignmentName -Scope $scope -ErrorAction Stop
    }
    catch {
        $assignment = $null
    }
    if (-not $assignment) { continue }

    $assignmentId = "$scope/providers/Microsoft.Authorization/policyAssignments/$PolicyAssignmentName"
    Write-Output "----- [$($sub.Name)] $($sub.Id): assignment present -----"

    $nonCompliant = Get-AzPolicyState -PolicyAssignmentName $PolicyAssignmentName -Filter "ComplianceState eq 'NonCompliant'"
    $total = ($nonCompliant | Measure-Object).Count
    Write-Output "[$($sub.Name)] non-compliant records: $total"
    if ($total -eq 0) {
        Write-Output "[$($sub.Name)] nothing to remediate - skipping."
        continue
    }

    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss")

    foreach ($ref in $PolicyReferenceIds) {
        $refCount = (@($nonCompliant | Where-Object { $_.PolicyDefinitionReferenceId -eq $ref })).Count
        if ($refCount -eq 0) {
            Write-Output "[$($sub.Name)][$ref] no non-compliant resources - skipping."
            continue
        }

        $remediationName = "ei-server-$ref-auto-$stamp"
        Write-Output "[$($sub.Name)][$ref] $refCount non-compliant - starting remediation '$remediationName'..."
        try {
            $remediation = Start-AzPolicyRemediation `
                -Name $remediationName `
                -PolicyAssignmentId $assignmentId `
                -PolicyDefinitionReferenceId $ref `
                -ResourceDiscoveryMode ExistingNonCompliant
            Write-Output "[$($sub.Name)][$ref] remediation '$($remediation.Name)' provisioning state: $($remediation.ProvisioningState)"
            $totalCreated++
        }
        catch {
            Write-Error "[$($sub.Name)][$ref] failed to start remediation: $($_.Exception.Message)"
        }
    }
}

Write-Output "[$(Get-Date -Format o)] Done. Total remediation tasks created: $totalCreated"
