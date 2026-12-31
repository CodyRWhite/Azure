#Requires -Version 7.0
<#
.SYNOPSIS
    Gives the Automation account's managed identity the permissions Sync-HelpdeskAssets needs.

.DESCRIPTION
    Safe to run again: a permission that is already there is left alone. It grants:

      Graph application role   DeviceManagementManagedDevices.Read.All (always)
      Reader                   on each subscription in -ServerSubscriptionId
      Log Analytics Reader     on the workspace in -WorkspaceResourceId
      Key Vault Secrets User   on the vault in -KeyVaultResourceId

    The Deploy to Azure button (azuredeploy.json) already grants the three Azure roles for the
    workspace, the vault and the subscription it deploys to, but not the Graph role. After the button,
    run this with -PrincipalId alone, and add -ServerSubscriptionId for your other subscriptions.
    Press the button before you grant a role that it creates too: a later deployment fails on a role
    that was already assigned another way.

    The managed identity belongs to the whole Automation account, so every runbook in that account
    gets these permissions.

    Sign in with Connect-AzAccount first, in the tenant of the managed identity. The Azure roles need Owner, User Access Administrator or
    Role Based Access Control Administrator on each scope. The Graph role needs Privileged Role
    Administrator. If two people hold these, both can run the script: a grant that fails does not
    stop the others, and the script ends with an error that lists the ones still missing.

    Key Vault Secrets User only has effect on a vault that uses the Azure RBAC permission model. The
    identity can keep an old token for hours, so a new Graph role may not work immediately.

    -WhatIf changes nothing. It also works without signing in, but then cannot tell what is present.

.PARAMETER PrincipalId
    Object (principal) ID of the managed identity, not its application ID. The portal shows it under
    Identity on the Automation account.
.PARAMETER WorkspaceResourceId
    Full resource ID of the Log Analytics workspace. Leave it out if the role is there already.
.PARAMETER KeyVaultResourceId
    Full resource ID of the Key Vault. Leave it out if the role is there already.
.PARAMETER ServerSubscriptionId
    Subscriptions that hold Azure VMs, Arc machines, Azure Local clusters or Arc-connected vCenters.
    After the button, only the ones besides the subscription you deployed to.

.EXAMPLE
    .\Grant-AssetSyncPermissions.ps1 -PrincipalId "<object-id>" -ServerSubscriptionId "<id>", "<id>" -WhatIf

.EXAMPLE
    .\Grant-AssetSyncPermissions.ps1 -PrincipalId "<object-id>" `
        -WorkspaceResourceId "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.OperationalInsights/workspaces/<name>" `
        -KeyVaultResourceId "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<name>" `
        -ServerSubscriptionId "<id>", "<id>" -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $PrincipalId,
    [string] $WorkspaceResourceId,
    [string] $KeyVaultResourceId,
    [AllowEmptyCollection()][string[]] $ServerSubscriptionId = @()
)

$ErrorActionPreference = "Stop"

# Get-ConfigPlaceholder. Dot-sourcing only defines functions; nothing is contacted.
. (Join-Path $PSScriptRoot "..\Migration\TopDeskCommon.ps1")

$graphAppId   = "00000003-0000-0000-c000-000000000000"   # Microsoft Graph, the same in every tenant
$graphAppRole = "DeviceManagementManagedDevices.Read.All"

function Assert-GrantParameter {
    # Resource IDs are checked per path segment, because a placeholder can sit inside one.
    $guid = '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
    $placeholders = @(
        Get-ConfigPlaceholder -Value $PrincipalId -Path "PrincipalId"
        Get-ConfigPlaceholder -Value $ServerSubscriptionId -Path "ServerSubscriptionId"
        if (Get-ConfigPlaceholder -Value ($WorkspaceResourceId -split '/')) { "WorkspaceResourceId" }
        if (Get-ConfigPlaceholder -Value ($KeyVaultResourceId -split '/')) { "KeyVaultResourceId" }
    )
    if ($placeholders.Count) { throw "Still an example placeholder: $($placeholders -join ', ')." }
    if ($PrincipalId -notmatch "^$guid$") { throw "-PrincipalId must be a GUID (the object ID of the managed identity)." }
    if ($WorkspaceResourceId -and $WorkspaceResourceId -notmatch "^/subscriptions/$guid/resourceGroups/[^/]+/providers/Microsoft\.OperationalInsights/workspaces/[^/]+$") {
        throw "-WorkspaceResourceId must be the full resource ID of a Log Analytics workspace."
    }
    if ($KeyVaultResourceId -and $KeyVaultResourceId -notmatch "^/subscriptions/$guid/resourceGroups/[^/]+/providers/Microsoft\.KeyVault/vaults/[^/]+$") {
        throw "-KeyVaultResourceId must be the full resource ID of a Key Vault."
    }
    foreach ($id in $ServerSubscriptionId) { if ($id -notmatch "^$guid$") { throw "-ServerSubscriptionId must hold subscription GUIDs; '$id' is not one." } }
}

function Invoke-Graph {
    param([string] $Method = "GET", [string] $Url, [object] $Body)
    $token = (Get-AzAccessToken -ResourceUrl "https://graph.microsoft.com").Token
    if ($token -isnot [securestring]) { $token = [System.Net.NetworkCredential]::new("", $token).SecurePassword }
    $request = @{ Method = $Method; Uri = $Url; Authentication = "Bearer"; Token = $token }
    if ($null -ne $Body) { $request.Body = ($Body | ConvertTo-Json -Depth 5); $request.ContentType = "application/json" }
    return Invoke-RestMethod @request
}

Assert-GrantParameter

$signedIn = [bool](Get-AzContext)
if (-not $signedIn) {
    if (-not $WhatIfPreference) { throw "No Azure context. Run Connect-AzAccount first." }
    Write-Warning "Not signed in: showing the plan without checking what is already granted."
}
$failures = [System.Collections.Generic.List[string]]::new()

# --- Azure roles -------------------------------------------------------------------------------
$grants = @(
    if ($WorkspaceResourceId) { @{ Role = "Log Analytics Reader"; Scope = $WorkspaceResourceId } }
    if ($KeyVaultResourceId) { @{ Role = "Key Vault Secrets User"; Scope = $KeyVaultResourceId } }
    foreach ($id in $ServerSubscriptionId) { @{ Role = "Reader"; Scope = "/subscriptions/$id" } }
)
foreach ($grant in $grants) {
    $label = "$($grant.Role) on $($grant.Scope)"
    try {
        # Only an assignment at exactly this scope counts; an inherited one can disappear unnoticed.
        $present = $signedIn -and @(Get-AzRoleAssignment -ObjectId $PrincipalId -RoleDefinitionName $grant.Role -Scope $grant.Scope -ErrorAction Stop |
            Where-Object { $_.Scope -eq $grant.Scope }).Count -gt 0
        if ($present) { Write-Host "Present: $label"; continue }
        if ($PSCmdlet.ShouldProcess($grant.Scope, "Grant '$($grant.Role)'")) {
            New-AzRoleAssignment -ObjectId $PrincipalId -ObjectType ServicePrincipal -RoleDefinitionName $grant.Role -Scope $grant.Scope -ErrorAction Stop | Out-Null
            Write-Host "Granted: $label"
        }
    }
    catch {
        Write-Warning "Failed: $label - $($_.Exception.Message)"
        $failures.Add($label)
    }
}

# --- Graph application role --------------------------------------------------------------------
$label = "Graph application role $graphAppRole"
try {
    $present = $false
    if ($signedIn) {
        $graphApp = (Invoke-Graph -Url "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$graphAppId'").value | Select-Object -First 1
        $role = $graphApp.appRoles | Where-Object { $_.value -eq $graphAppRole -and $_.allowedMemberTypes -contains "Application" }
        if (-not $role) { throw "The role was not found on the Microsoft Graph service principal." }
        $next = "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments"
        while ($next -and -not $present) {
            $page = Invoke-Graph -Url $next
            $present = @($page.value | Where-Object { $_.appRoleId -eq $role.id -and $_.resourceId -eq $graphApp.id }).Count -gt 0
            $next = $page.'@odata.nextLink'
        }
    }
    if ($present) { Write-Host "Present: $label" }
    elseif ($PSCmdlet.ShouldProcess($PrincipalId, "Grant Graph application role '$graphAppRole'")) {
        Invoke-Graph -Method POST -Url "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments" `
            -Body @{ principalId = $PrincipalId; resourceId = $graphApp.id; appRoleId = $role.id } | Out-Null
        Write-Host "Granted: $label"
    }
}
catch {
    Write-Warning "Failed: $label - $($_.Exception.Message)"
    $failures.Add($label)
}

if ($failures.Count) { throw "Still missing: $($failures -join '; ')." }
