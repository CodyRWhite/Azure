<#
.SYNOPSIS
    Configure the ServerLogCollector app settings and managed identity permissions
    for Arc-connected servers and native Azure VMs.

.DESCRIPTION
    Handles the two server settings that depend on decisions you must make:

      Step 1 - App settings
        Sets AllowedServerSubscriptions and ServerDcrImmutableId on the Function App.
        AllowedServerSubscriptions is a security gate: only resources in these Azure
        subscriptions may submit server inventory.

      Step 2 - Managed identity RBAC
        Lets the Function App's managed identity read the calling machine in Azure
        Resource Manager. Without it the server check (Arc: status = Connected; Azure VM:
        provisioningState = Succeeded) cannot run, and every server upload is rejected
        with 403.

    Read CONFIGURATION DECISIONS below before you run this script.

    PREREQUISITES:
      - Azure CLI installed and 'az login' completed with an account that has:
          * Contributor on the Function App
          * User Access Administrator (or Owner) at the scope where you assign RBAC
      - The server DCR is already deployed (Deploy-EndpointDcr.ps1 with
        -ConfigPath dcr-config.ServerInventory.json), which prints the immutable ID to
        pass here.

    Add -WhatIf to preview without making changes.

.PARAMETER FunctionAppName
    The Function App name.

.PARAMETER FunctionAppResourceGroup
    Resource group of the Function App.

.PARAMETER ServerDcrImmutableId
    The immutable ID of the server DCR (e.g. dcr-xxxxxxxxxxxxxxxx). Returned by
    Deploy-EndpointDcr.ps1 after deploying dcr-config.ServerInventory.json.

.PARAMETER AllowedSubscriptions
    Comma-separated list of subscription IDs whose Arc machines and Azure VMs may
    submit server inventory. ServerLogCollector rejects any resource whose subscription
    is not in this list. See CONFIGURATION DECISIONS - Step 1.

.PARAMETER RbacScope
    The ARM scope at which the managed identity gets read permission. See
    CONFIGURATION DECISIONS - Step 2:
      ManagementGroup  - one assignment covers all child subscriptions
      Subscription     - one assignment per subscription in -AllowedSubscriptions
      ResourceGroup    - one assignment per resource group (most restrictive)

.PARAMETER ManagementGroupId
    Required when -RbacScope is ManagementGroup: the management group ID (not its
    display name). Ignored for other scopes.

.PARAMETER ArcResourceGroups
    Required when -RbacScope is ResourceGroup. Hashtable mapping subscription ID
    to an array of resource group names containing Arc machines:
      @{ 'sub-id-1' = @('rg-servers','rg-infra'); 'sub-id-2' = @('rg-dc') }

.PARAMETER RbacRole
    The role to assign. See CONFIGURATION DECISIONS - Step 2:
      ServerReader     - custom role 'Enhanced Inventory Server Reader': reads Arc
                         machines and native Azure VMs, and nothing else. Create it
                         first with New-ServerReaderRole.ps1.
      Reader (default) - built-in role, reads every resource in scope.

.PARAMETER Subscription
    Subscription ID of the Function App. Becomes the active Azure CLI subscription.

.EXAMPLE
    # One assignment per allowed subscription. Remove -WhatIf to apply.
    ./Set-ServerCollectorConfig.ps1 `
        -Subscription '00000000-0000-0000-0000-000000000002' `
        -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
        -ServerDcrImmutableId 'dcr-00000000000000000000000000000000' `
        -AllowedSubscriptions '00000000-0000-0000-0000-000000000002' `
        -RbacScope Subscription -RbacRole Reader -WhatIf

.EXAMPLE
    # Management group scope: one assignment covers all child subscriptions.
    ./Set-ServerCollectorConfig.ps1 `
        -Subscription '00000000-0000-0000-0000-000000000002' `
        -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
        -ServerDcrImmutableId 'dcr-00000000000000000000000000000000' `
        -AllowedSubscriptions '00000000-0000-0000-0000-000000000002' `
        -RbacScope ManagementGroup -ManagementGroupId 'your-management-group' -RbacRole Reader

.EXAMPLE
    # Resource group scope (most restrictive).
    ./Set-ServerCollectorConfig.ps1 `
        -Subscription '00000000-0000-0000-0000-000000000002' `
        -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
        -ServerDcrImmutableId 'dcr-00000000000000000000000000000000' `
        -AllowedSubscriptions '00000000-0000-0000-0000-000000000002' `
        -RbacScope ResourceGroup `
        -ArcResourceGroups @{ '00000000-0000-0000-0000-000000000002' = @('rg-your-servers') } `
        -RbacRole Reader

.NOTES
    CONFIGURATION DECISIONS

    STEP 1 - AllowedSubscriptions
      ServerLogCollector reads the subscription ID from the ARM resource ID the client
      sends. List every subscription that hosts Arc machines or Azure VMs you want to
      inventory, and no others. Remove a subscription and re-run this script to stop
      accepting payloads from it. The script replaces the whole list, so always pass
      every subscription.

    STEP 2 - RBAC scope
      ManagementGroup: least upkeep, new child subscriptions are covered automatically.
        Reader then exposes the configuration of everything in the group to the
        managed identity.
      Subscription: a good balance. Limits what a compromised identity can read.
      ResourceGroup: least access, but you must list every resource group, and moving a
        server to another group breaks its uploads until you add the assignment.

    STEP 2 - RBAC role
      ServerReader is the least access that works. It is a custom role, so somebody with
      the right to create roles has to run New-ServerReaderRole.ps1 once.
      Reader is a built-in role and reads every resource type in scope.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$Subscription,

    [Parameter(Mandatory)]
    [string]$FunctionAppName,

    [Parameter(Mandatory)]
    [string]$FunctionAppResourceGroup,

    [Parameter(Mandatory)]
    [string]$ServerDcrImmutableId,

    [Parameter(Mandatory)]
    [string]$AllowedSubscriptions,

    [Parameter(Mandatory)]
    [ValidateSet('ManagementGroup', 'Subscription', 'ResourceGroup')]
    [string]$RbacScope,

    [string]$ManagementGroupId,

    [hashtable]$ArcResourceGroups,

    [ValidateSet('Reader', 'ServerReader')]
    [string]$RbacRole = 'Reader'
)

$ErrorActionPreference = 'Stop'

#region helpers
function Assert-NoPlaceholder {
    <# Stops the script while a value is still a placeholder from the documentation.
       Runs before the first Azure call, also under -WhatIf. Only parameter names are
       reported, never values (a value can be a SAS URL). #>
    param([Parameter(Mandatory)] [System.Collections.IDictionary]$Values)
    $pattern = '(?i)(?<![a-z])your-|yourcompany|yourstorageaccount|example\.com|<[^>]*>|00000000-0000-0000-0000-0{9}|dcr-0{32}'
    $found = foreach ($name in $Values.Keys) {
        if (@($Values[$name]) -match $pattern) { "-$name" }
    }
    if ($found) { throw "Placeholder value found in: $($found -join ', '). Replace it with your own value and run the script again." }
}

function Write-Step { param([string]$Message) Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" -ForegroundColor DarkGray }
function Write-Decision { param([string]$Message) Write-Host "    [DECISION] $Message" -ForegroundColor Yellow }

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$Args)
    $errFile = New-TemporaryFile -WhatIf:$false
    try {
        $stdout = & az @Args 2>$errFile.FullName
        $exit = $LASTEXITCODE
        if ($exit -ne 0) {
            $errText = (Get-Content $errFile.FullName -Raw)
            throw "az $($Args -join ' ') failed (exit $exit):`n$errText"
        }
        $joined = ($stdout -join "`n")
        if ([string]::IsNullOrWhiteSpace($joined)) { return $null }
        return $joined | ConvertFrom-Json
    }
    finally { Remove-Item $errFile.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
}
#endregion helpers

# --- Validate inputs ---------------------------------------------------------
Assert-NoPlaceholder -Values ([ordered]@{
        Subscription = $Subscription; FunctionAppName = $FunctionAppName
        FunctionAppResourceGroup = $FunctionAppResourceGroup; ServerDcrImmutableId = $ServerDcrImmutableId
        AllowedSubscriptions = $AllowedSubscriptions; ManagementGroupId = $ManagementGroupId
        ArcResourceGroups = @(if ($ArcResourceGroups) { $ArcResourceGroups.Keys; $ArcResourceGroups.Values | ForEach-Object { $_ } })
    })
if ($RbacScope -eq 'ManagementGroup' -and [string]::IsNullOrWhiteSpace($ManagementGroupId)) {
    throw "-ManagementGroupId is required when -RbacScope is ManagementGroup."
}
if ($RbacScope -eq 'ResourceGroup' -and (-not $ArcResourceGroups -or $ArcResourceGroups.Count -eq 0)) {
    throw "-ArcResourceGroups is required when -RbacScope is ResourceGroup."
}

[string[]]$SubIds = ($AllowedSubscriptions -split ',').Trim() | Where-Object { $_ }
if ($SubIds.Count -eq 0) { throw "-AllowedSubscriptions must contain at least one subscription ID." }

Write-Step "Selecting subscription $Subscription"
$null = Invoke-Az -Args @('account', 'set', '--subscription', $Subscription)

$RoleName = if ($RbacRole -eq 'ServerReader') { 'Enhanced Inventory Server Reader' } else { 'Reader' }

# --- Resolve the MI principal ID --------------------------------------------
Write-Step "Resolving Function App Managed Identity"
$MiPrincipalId = (Invoke-Az -Args @('functionapp', 'identity', 'show',
    '-g', $FunctionAppResourceGroup, '-n', $FunctionAppName)).principalId
if ([string]::IsNullOrWhiteSpace($MiPrincipalId)) {
    throw "Managed identity not enabled on '$FunctionAppName'. Enable it first: az functionapp identity assign."
}
Write-Info "MI principalId: $MiPrincipalId"

# --- Summary of what will be applied ----------------------------------------
Write-Host ""
Write-Host "======================================================================" -ForegroundColor White
Write-Host " Configuration plan" -ForegroundColor White
Write-Host "======================================================================" -ForegroundColor White
Write-Decision "AllowedSubscriptions  = $($SubIds -join ', ')"
Write-Decision "ServerDcrImmutableId  = $ServerDcrImmutableId"
Write-Decision "RBAC scope            = $RbacScope$(if ($RbacScope -eq 'ManagementGroup') { " ($ManagementGroupId)" })"
Write-Decision "RBAC role             = $RoleName"
Write-Host ""
Write-Host "  Ensure the subscriptions listed above contain ALL servers you" -ForegroundColor Yellow
Write-Host "  intend to inventory. Payloads from unlisted subscriptions will be" -ForegroundColor Yellow
Write-Host "  rejected with 403 by ServerLogCollector." -ForegroundColor Yellow
Write-Host "======================================================================" -ForegroundColor White

# =============================================================================
# STEP 1 - App settings
# =============================================================================
Write-Step "Step 1: Setting Function App app settings"

Write-Info "AllowedServerSubscriptions = $($SubIds -join ',')"
Write-Info "ServerDcrImmutableId       = $ServerDcrImmutableId"

if ($PSCmdlet.ShouldProcess($FunctionAppName, "Set AllowedServerSubscriptions and ServerDcrImmutableId")) {
    $null = Invoke-Az -Args @('functionapp', 'config', 'appsettings', 'set',
        '-g', $FunctionAppResourceGroup, '-n', $FunctionAppName, '--settings',
        "AllowedServerSubscriptions=$($SubIds -join ',')",
        "ServerDcrImmutableId=$ServerDcrImmutableId")
    Write-Info "App settings updated."
}

# =============================================================================
# STEP 2 - RBAC: MI read permission on Arc machines and Azure VMs
# =============================================================================
Write-Step "Step 2: Granting '$RoleName' to the MI at scope '$RbacScope'"

if ($RbacRole -eq 'ServerReader') {
    Write-Host ""
    Write-Host "  NOTE: '$RoleName' is a CUSTOM ROLE. Verify it exists in your tenant" -ForegroundColor Yellow
    Write-Host "  before proceeding. If it does not exist, run New-ServerReaderRole.ps1 first." -ForegroundColor Yellow
}

# Build the list of scopes to assign based on the chosen strategy.
$scopes = [System.Collections.Generic.List[string]]::new()

switch ($RbacScope) {
    'ManagementGroup' {
        # One assignment covers all child subscriptions - easiest to maintain.
        $scopes.Add("/providers/Microsoft.Management/managementGroups/$ManagementGroupId")
        Write-Info "Scope: Management Group '$ManagementGroupId' (covers all child subscriptions)"
    }
    'Subscription' {
        # One assignment per allowed subscription - more assignments, limited blast radius.
        foreach ($s in $SubIds) {
            $scopes.Add("/subscriptions/$s")
            Write-Info "Scope: Subscription '$s'"
        }
    }
    'ResourceGroup' {
        # One assignment per resource group - most restrictive; maintain carefully.
        foreach ($s in $ArcResourceGroups.Keys) {
            foreach ($rg in $ArcResourceGroups[$s]) {
                $scopes.Add("/subscriptions/$s/resourceGroups/$rg")
                Write-Info "Scope: /subscriptions/$s/resourceGroups/$rg"
            }
        }
    }
}

foreach ($scope in $scopes) {
    $existing = Invoke-Az -Args @('role', 'assignment', 'list',
        '--assignee', $MiPrincipalId, '--scope', $scope, '--role', $RoleName)
    if ($existing) {
        Write-Info "Assignment already present at: $scope"
    }
    elseif ($PSCmdlet.ShouldProcess($scope, "Assign '$RoleName' to MI $MiPrincipalId")) {
        $null = Invoke-Az -Args @('role', 'assignment', 'create',
            '--assignee', $MiPrincipalId,
            '--role', $RoleName,
            '--scope', $scope)
        Write-Info "Assigned '$RoleName' at: $scope"
        Write-Info "(Allow 2-5 minutes for the role assignment to propagate before testing.)"
    }
}

# --- Completion summary ------------------------------------------------------
Write-Host ""
Write-Host "======================================================================" -ForegroundColor Green
Write-Host " Done." -ForegroundColor Green
Write-Host "======================================================================" -ForegroundColor Green
Write-Host ""
Write-Host "Next steps:" -ForegroundColor White
Write-Host "  1. If you haven't already, run Deploy-EndpointDcr.ps1 with" -ForegroundColor Gray
Write-Host "     -ConfigPath dcr-config.ServerInventory.json to provision the" -ForegroundColor Gray
Write-Host "     server tables and DCR streams." -ForegroundColor Gray
Write-Host "  2. Publish the function code if it is not there yet" -ForegroundColor Gray
Write-Host "     (func azure functionapp publish $FunctionAppName)." -ForegroundColor Gray
Write-Host "  3. Install the agent on servers (deployment/servers)." -ForegroundColor Gray
Write-Host "  4. Verify: on first server run, check function logs for:" -ForegroundColor Gray
Write-Host "     'resource verified' and '204:Uploaded'." -ForegroundColor Gray
Write-Host ""
Write-Host "  To add a new subscription later:" -ForegroundColor White
Write-Host "    Re-run this script with the updated -AllowedSubscriptions list." -ForegroundColor Gray
Write-Host "    Step 2 is idempotent (skips existing assignments, adds missing ones)." -ForegroundColor Gray
