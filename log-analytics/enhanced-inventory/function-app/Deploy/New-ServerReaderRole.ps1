<#
.SYNOPSIS
    Create the custom role that lets the Function App check servers and read nothing else.

.DESCRIPTION
    Only needed for -RbacRole ServerReader in Set-ServerCollectorConfig.ps1.

    Creates a custom Azure role named 'Enhanced Inventory Server Reader' with two actions:
      Microsoft.HybridCompute/machines/read   Azure Arc machines
      Microsoft.Compute/virtualMachines/read  native Azure VMs
    That is the minimum ServerLogCollector's managed identity needs to check that a server
    exists, is healthy and has the machine ID from the upload. The built-in role Reader also
    works, but it reads the configuration of everything in its scope.

    DECISION: the assignable scopes. They control where the role can be ASSIGNED.
    They do not grant access themselves; Set-ServerCollectorConfig.ps1 does that.
      * One management group: assignable in that group and all child subscriptions.
      * One or more subscriptions: assignable only there.
    Azure does not accept the root scope '/' for a custom role, and accepts only one
    management group per custom role.

    Create the role once per tenant, then use it by name through
    Set-ServerCollectorConfig.ps1.

    PREREQUISITES:
      - Azure CLI installed and 'az login' completed.
      - Microsoft.Authorization/roleDefinitions/write at every chosen scope
        (typically Owner or User Access Administrator).

.PARAMETER AssignableScopes
    One or more ARM paths where the role will be assignable, for example
      '/providers/Microsoft.Management/managementGroups/your-management-group'
      '/subscriptions/00000000-0000-0000-0000-000000000002'

.PARAMETER Subscription
    Subscription ID to use as the active Azure CLI subscription. It decides which
    tenant the role is created in.

.EXAMPLE
    # Assignable under a management group.
    ./New-ServerReaderRole.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
        -AssignableScopes '/providers/Microsoft.Management/managementGroups/your-management-group'

.EXAMPLE
    # Assignable in one subscription.
    ./New-ServerReaderRole.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
        -AssignableScopes '/subscriptions/00000000-0000-0000-0000-000000000002'
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string[]]$AssignableScopes,
    [Parameter(Mandatory)] [string]$Subscription
)

$ErrorActionPreference = 'Stop'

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

function Write-Step { param([string]$m) Write-Host "`n==> $m" -ForegroundColor Cyan }
function Write-Info { param([string]$m) Write-Host "    $m" -ForegroundColor DarkGray }
function Write-Decision { param([string]$m) Write-Host "    [DECISION] $m" -ForegroundColor Yellow }

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$Args)
    $errFile = New-TemporaryFile -WhatIf:$false
    try {
        $stdout = & az @Args 2>$errFile.FullName
        $exit = $LASTEXITCODE
        if ($exit -ne 0) { throw "az $($Args -join ' ') failed:`n$(Get-Content $errFile.FullName -Raw)" }
        $joined = ($stdout -join "`n")
        if ([string]::IsNullOrWhiteSpace($joined)) { return $null }
        return $joined | ConvertFrom-Json
    }
    finally { Remove-Item $errFile.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
}

Assert-NoPlaceholder -Values ([ordered]@{ Subscription = $Subscription; AssignableScopes = $AssignableScopes })

$null = Invoke-Az -Args @('account', 'set', '--subscription', $Subscription)

$RoleName = 'Enhanced Inventory Server Reader'

Write-Step "Checking if custom role '$RoleName' already exists"
$existing = $null
try { $existing = Invoke-Az -Args @('role', 'definition', 'list', '--name', $RoleName) } catch {}

if ($existing) {
    Write-Info "Role '$RoleName' already exists - no changes needed."
    Write-Info "Current assignable scopes: $(($existing.assignableScopes) -join ', ')"
    Write-Host ""
    Write-Host "To update assignable scopes on an existing role, use:" -ForegroundColor Yellow
    Write-Host "  az role definition update --role-definition <json>" -ForegroundColor Yellow
    exit 0
}

Write-Host ""
Write-Host "======================================================================" -ForegroundColor White
Write-Host " Creating custom role: $RoleName" -ForegroundColor White
Write-Host "======================================================================" -ForegroundColor White
Write-Decision "Assignable scopes: $($AssignableScopes -join ', ')"
Write-Host ""
Write-Host "  This role reads Azure Arc machines and Azure VMs, and nothing else." -ForegroundColor Yellow
Write-Host "  It is a tenant-wide resource - create it once, then reference it" -ForegroundColor Yellow
Write-Host "  by name in Set-ServerCollectorConfig.ps1 (-RbacRole ServerReader)." -ForegroundColor Yellow
Write-Host "======================================================================" -ForegroundColor White

$roleDefinition = [ordered]@{
    Name             = $RoleName
    Description      = "Reads Azure Arc machines and Azure VMs only. The Enhanced Inventory Function App uses it to check a server before it accepts an upload."
    Actions          = @("Microsoft.HybridCompute/machines/read", "Microsoft.Compute/virtualMachines/read")
    NotActions       = @()
    DataActions      = @()
    NotDataActions   = @()
    AssignableScopes = $AssignableScopes
}

$tmp = New-TemporaryFile -WhatIf:$false
try {
    $roleDefinition | ConvertTo-Json -Depth 5 | Out-File $tmp.FullName -Encoding utf8

    if ($PSCmdlet.ShouldProcess($RoleName, 'Create custom role definition')) {
        $result = Invoke-Az -Args @('role', 'definition', 'create', '--role-definition', "@$($tmp.FullName)")
        Write-Host ""
        Write-Host "Custom role created." -ForegroundColor Green
        Write-Info "Name : $($result.roleName)"
        Write-Info "Id   : $($result.name)"
        Write-Info "Scope: $($result.assignableScopes -join ', ')"
        Write-Host ""
        Write-Host "You can now use -RbacRole ServerReader in Set-ServerCollectorConfig.ps1." -ForegroundColor White
    }
}
finally { Remove-Item $tmp.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
