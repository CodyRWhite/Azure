<#
.SYNOPSIS
    Grants Microsoft Graph application permissions to the Function App's managed identity.

.DESCRIPTION
    EndpointLogCollector looks up the calling device in Microsoft Graph with the Function
    App's system-assigned managed identity instead of an app registration secret. It is
    the only collector that calls Graph, and Device.Read.All is the only role it needs.
    Managed identities cannot be granted Graph app roles through the portal, so this script
    assigns them directly to the managed identity's service principal.

    The script is idempotent: scopes that are already assigned are skipped, and a
    validation summary is printed at the end confirming the final state.

.PARAMETER TenantID
    Entra tenant ID that hosts the Function App's managed identity.

.PARAMETER FunctionAppName
    Function App name. The system-assigned managed identity has the same display name.

.PARAMETER UseDeviceCode
    Sign in with a code in a browser of your own. Needed where no browser can open, such as Cloud Shell.

.EXAMPLE
    ./Add-MSIGraphPermissions.ps1 -TenantID '00000000-0000-0000-0000-000000000001' -FunctionAppName 'your-function-app'

.NOTES
    Run as a Global Administrator (or Privileged Role Administrator).
    Requires the Microsoft.Graph PowerShell module:  Install-Module Microsoft.Graph
    Based on : MSEndpointMgr "Enhanced Inventory", Add-MSIGraphPermissions.ps1.
#>

#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Applications

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$TenantID,
    [Parameter(Mandatory)] [string]$FunctionAppName,
    [switch]$UseDeviceCode
)

#region Configuration
# The system-assigned managed identity has the same display name as the Function App.
$ServicePrincipalAppDisplayName = $FunctionAppName

# Microsoft Graph service principal (AppId 00000003-0000-0000-c000-000000000000)
$GraphAPIAppName = "Microsoft Graph"

# Application scopes the managed identity needs:
#   Device.Read.All - EndpointLogCollector: check that the calling device exists and is enabled
$Scopes = @(
    "Device.Read.All"
)
#endregion Configuration

#region Helpers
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

function Write-Section {
    param([string]$Title)
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkCyan
    Write-Host " $Title" -ForegroundColor Cyan
    Write-Host ("=" * 60) -ForegroundColor DarkCyan
}

function Write-Status {
    param(
        [string]$Message,
        [ValidateSet("Info", "Success", "Warning", "Error")]
        [string]$Level = "Info"
    )
    $prefix = @{ Info = "[ ] "; Success = "[+] "; Warning = "[!] "; Error = "[x] " }[$Level]
    $color = @{ Info = "Gray"; Success = "Green"; Warning = "Yellow"; Error = "Red" }[$Level]
    Write-Host "$prefix$Message" -ForegroundColor $color
}
#endregion Helpers

Assert-NoPlaceholder -Values @{ TenantID = $TenantID; FunctionAppName = $FunctionAppName }

#region Connect
Write-Section "Connecting to Microsoft Graph"
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop

try {
    Connect-MgGraph -Scopes "Application.Read.All", "AppRoleAssignment.ReadWrite.All" -TenantId $TenantID -UseDeviceCode:$UseDeviceCode -ErrorAction Stop
    $context = Get-MgContext
    Write-Status "Connected to tenant '$($context.TenantId)' as '$($context.Account)'." -Level Success
}
catch {
    Write-Status "Failed to connect to Microsoft Graph: $($_.Exception.Message)" -Level Error
    return
}
#endregion Connect

#region Resolve service principals
Write-Section "Resolving service principals"

$ServicePrincipal = Get-MgServicePrincipal -Filter "displayName eq '$ServicePrincipalAppDisplayName'" -All
if ($null -eq $ServicePrincipal) {
    Write-Status "Managed identity '$ServicePrincipalAppDisplayName' not found. Is the system-assigned identity enabled on the Function App?" -Level Error
    return
}
if ($ServicePrincipal -is [array]) {
    Write-Status "Multiple service principals named '$ServicePrincipalAppDisplayName' were found. Resolve the ambiguity and re-run." -Level Error
    return
}
Write-Status "Managed identity found (Id $($ServicePrincipal.Id))." -Level Success

$ApiServicePrincipal = Get-MgServicePrincipal -Filter "displayName eq '$GraphAPIAppName'" -All |
Where-Object { $_.AppId -eq "00000003-0000-0000-c000-000000000000" }
if ($null -eq $ApiServicePrincipal) {
    Write-Status "Microsoft Graph service principal not found in this tenant." -Level Error
    return
}
Write-Status "Microsoft Graph service principal found (Id $($ApiServicePrincipal.Id))." -Level Success
#endregion Resolve service principals

#region Apply permissions
Write-Section "Assigning app roles"

# Read existing assignments once so we don't query per-scope inside the loop
$ExistingAssignments = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ServicePrincipal.Id -All

foreach ($Scope in $Scopes) {
    $AppRole = $ApiServicePrincipal.AppRoles |
    Where-Object { $_.Value -eq $Scope -and $_.AllowedMemberTypes -contains "Application" }

    if ($null -eq $AppRole) {
        Write-Status "$Scope - no matching application app role on Microsoft Graph; skipping." -Level Error
        continue
    }
    if ($AppRole -is [array]) {
        Write-Status "$Scope - multiple matching app roles found; skipping." -Level Error
        continue
    }

    if ($ExistingAssignments | Where-Object { $_.AppRoleId -eq $AppRole.Id }) {
        Write-Status "$Scope - already assigned; skipping." -Level Info
        continue
    }

    try {
        New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ServicePrincipal.Id `
            -PrincipalId $ServicePrincipal.Id -ResourceId $ApiServicePrincipal.Id -AppRoleId $AppRole.Id -ErrorAction Stop | Out-Null
        Write-Status "$Scope - assigned." -Level Success
    }
    catch {
        Write-Status "$Scope - assignment failed: $($_.Exception.Message)" -Level Error
    }
}
#endregion Apply permissions

#region Validate
Write-Section "Validation"

# Re-read the live assignments so the summary reflects the actual post-run state
$CurrentAssignments = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ServicePrincipal.Id -All
$AssignedScopes = foreach ($Assignment in $CurrentAssignments) {
    ($ApiServicePrincipal.AppRoles | Where-Object { $_.Id -eq $Assignment.AppRoleId }).Value
}

$ValidationResults = foreach ($Scope in $Scopes) {
    [PSCustomObject]@{
        Scope    = $Scope
        Assigned = $AssignedScopes -contains $Scope
    }
}

$ValidationResults | Format-Table -AutoSize

$Missing = $ValidationResults | Where-Object { -not $_.Assigned }
if ($Missing) {
    Write-Status "Missing scope(s) on '$ServicePrincipalAppDisplayName': $($Missing.Scope -join ', ')" -Level Error
}
else {
    Write-Status "All $($Scopes.Count) scope(s) are assigned to '$ServicePrincipalAppDisplayName'." -Level Success
}
#endregion Validate
