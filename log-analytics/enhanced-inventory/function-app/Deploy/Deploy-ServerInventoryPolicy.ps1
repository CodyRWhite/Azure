<#
.SYNOPSIS
    Deploy the Azure Policy initiative that installs Enhanced Inventory (server)
    on every Azure VM and Arc-connected machine in scope, and keeps newly
    onboarded machines compliant automatically.

.DESCRIPTION
    Creates custom DeployIfNotExists policy definitions and bundles them into one
    initiative, then assigns it with a system-assigned managed identity:

      policy-config.AzureVM.json        -> Microsoft.Compute/virtualMachines (Windows)
      policy-config.Arc.json            -> Microsoft.HybridCompute/machines  (Windows)
      policy-config.AzureVM.Linux.json  -> Microsoft.Compute/virtualMachines (Linux)
      policy-config.Arc.Linux.json      -> Microsoft.HybridCompute/machines  (Linux)

    The Linux members are only added when -ScriptUriLinux is supplied. Windows and Linux need SEPARATE
    installers (ServerScheduledTask.ps1 vs LinuxServerBootstrap.sh) and separate
    extension names, because the Linux Custom Script Extension is a different
    publisher and type (Microsoft.Azure.Extensions/CustomScript rather than
    Microsoft.Compute/CustomScriptExtension).

    The Windows definitions deploy the Custom Script Extension (CSE), which downloads
    ServerScheduledTask.ps1 (deployment/servers/ScheduledTask.ps1 under that blob name)
    from blob storage, via the SAS URL you pass in, to %ProgramFiles%\EnhancedInventoryBootstrap
    and runs it as LocalSystem. That installer registers the daily 'AzureDeviceInventory'
    scheduled task, which downloads the EnhancedInventory module package, checks its
    SHA-256 value and uploads to ServerLogCollector with -CustomLogs 'Servers'.

    Because the effect is DeployIfNotExists:
      * Newly created VMs / newly onboarded Arc machines are evaluated on the
        ~30-minute policy cycle and get the extension automatically.
      * Existing machines are brought into compliance by the remediation tasks
        this script can create (-CreateRemediation).

    The policy does NOT update servers that already have the extension. A new module
    package needs a new address and SHA-256 value in the installer; to apply it (or any
    other installer change), upload the new script to the same URL and remove the
    extension from the machines; the policy then installs it
    again. Changing -ExtensionName alone fails on machines that still have the old
    extension, because a machine holds only one Custom Script Extension of each type.

    *** DECISIONS REQUIRED BEFORE RUNNING ***  (see CONFIGURATION DECISIONS below)
      1. -ScriptUri        the blob SAS URL for ServerScheduledTask.ps1
      2. -Scope            ManagementGroup (recommended) or Subscription
      3. Assignment scope  the MG or subscription that contains your VMs/Arc machines

    PREREQUISITES:
      - Azure CLI installed and 'az login' completed with an account that has:
          * Resource Policy Contributor at the target scope (create defs/assignments)
          * User Access Administrator or Owner at the target scope (the MI needs
            Virtual Machine Contributor + Azure Connected Machine Resource Admin so
            DeployIfNotExists can create extensions)
      - The installers from deployment/servers, with their configuration blocks filled
        in, uploaded to blob storage, and a read-only SAS URL for each (see README.md,
        "Host the server installers").
      - Target machines have outbound access to the storage account, the server that holds
        the module package and the Function App.

    Add -WhatIf to preview every change without making it.

.PARAMETER ScriptUri
    Full HTTPS blob URL INCLUDING the SAS token for ServerScheduledTask.ps1.
    Passed to the extension's protectedSettings (encrypted at rest on the machine).
    It is also stored as a plain assignment parameter, so anyone who can read the
    policy assignment can read the SAS. Keep the SAS read-only and per file.

.PARAMETER Scope
    ManagementGroup (recommended when all target subscriptions sit under one MG)
    or Subscription. Drives where the definitions, initiative and assignment live.

.PARAMETER ManagementGroupId
    Required when -Scope ManagementGroup. The MG name/ID (not its display name).

.PARAMETER SubscriptionId
    Required when -Scope Subscription. The subscription to target. Re-run once per
    subscription if you are not using a management group.

.PARAMETER AssignmentLocation
    Azure region for the assignment's system-assigned managed identity (any region,
    e.g. 'eastus'). Required by Azure for DeployIfNotExists assignments.

.PARAMETER Effect
    deployIfNotExists (default), auditIfNotExists (report only), or disabled.

.PARAMETER ScriptUriLinux
    Full HTTPS blob URL (with SAS) to LinuxServerBootstrap.sh. Supply this to include
    the two Linux members in the initiative; omit it for a Windows-only deployment.
    The blob name must stay LinuxServerBootstrap.sh: the extension runs the downloaded
    file by that name.

.PARAMETER ExtensionName
    The CSE name the policy looks for / deploys. Default EnhancedInventoryServerInstall.

.PARAMETER ExtensionNameLinux
    The Linux CSE name. Default EnhancedInventoryServerInstallLinux. It MUST differ
    from -ExtensionName: extension names are unique per machine, and reusing one
    across the two publishers would make each policy see the other's extension as
    satisfying its existence condition.

.PARAMETER CreateRemediation
    Also create remediation tasks so EXISTING machines are brought into compliance
    immediately (otherwise only new/changed machines remediate on the policy cycle).

.EXAMPLE
    # One assignment at a management group that covers all target subscriptions
    ./Deploy-ServerInventoryPolicy.ps1 `
        -ScriptUri 'https://yourstorageaccount.blob.core.windows.net/installers/ServerScheduledTask.ps1?<SAS>' `
        -ScriptUriLinux 'https://yourstorageaccount.blob.core.windows.net/installers/LinuxServerBootstrap.sh?<SAS>' `
        -Scope ManagementGroup -ManagementGroupId 'your-management-group' `
        -AssignmentLocation eastus -CreateRemediation

.EXAMPLE
    # Single subscription, Windows only, preview only
    ./Deploy-ServerInventoryPolicy.ps1 `
        -ScriptUri 'https://yourstorageaccount.blob.core.windows.net/installers/ServerScheduledTask.ps1?<SAS>' `
        -Scope Subscription -SubscriptionId '00000000-0000-0000-0000-000000000002' `
        -AssignmentLocation eastus -WhatIf

.NOTES
    CONFIGURATION DECISIONS
    -----------------------
    Scope: A management group assignment covers all child subscriptions with one
    assignment and one MI role grant. Subscription scope means one run (and one MI grant) per
    subscription.

    SAS lifetime: The SAS in -ScriptUri expires. Track its expiry and rotate before
    then (re-run with a fresh URL). Consider a stored-access-policy-backed SAS so it
    can be revoked without rotating the storage account key.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^https://')]
    [string] $ScriptUri,

    [Parameter()]
    [ValidateSet('ManagementGroup', 'Subscription')]
    [string] $Scope = 'ManagementGroup',

    [Parameter()]
    [string] $ManagementGroupId,

    [Parameter()]
    [string] $SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string] $AssignmentLocation,

    [Parameter()]
    [ValidateSet('deployIfNotExists', 'auditIfNotExists', 'disabled')]
    [string] $Effect = 'deployIfNotExists',

    [Parameter()]
    [ValidatePattern('^https://')]
    [string] $ScriptUriLinux,

    [Parameter()]
    [string] $ExtensionName = 'EnhancedInventoryServerInstall',

    [Parameter()]
    [string] $ExtensionNameLinux = 'EnhancedInventoryServerInstallLinux',

    [Parameter()]
    [switch] $CreateRemediation
)

$ErrorActionPreference = 'Stop'

# Built-in role definition IDs the managed identity needs so DeployIfNotExists can
# create the extension resources.
$RoleVmContributor  = '9980e02c-c2be-4d73-94e8-173b1dc7cf3c'  # Virtual Machine Contributor
$RoleArcResourceAdm = 'cd570a14-e51a-42ad-bac8-bafd67325302'  # Azure Connected Machine Resource Administrator

$NameVm         = 'ei-server-cse-azurevm'
$NameArc        = 'ei-server-cse-arc'
$NameVmLinux    = 'ei-server-cse-azurevm-linux'
$NameArcLinux   = 'ei-server-cse-arc-linux'
$NameInitiative = 'ei-server-inventory'
$NameAssignment = 'ei-server-inventory'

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

Assert-NoPlaceholder -Values ([ordered]@{
        ScriptUri = $ScriptUri; ScriptUriLinux = $ScriptUriLinux
        ManagementGroupId = $ManagementGroupId; SubscriptionId = $SubscriptionId
    })

# --- Resolve scope --------------------------------------------------------------
switch ($Scope) {
    'ManagementGroup' {
        if (-not $ManagementGroupId) { throw "-ManagementGroupId is required when -Scope is ManagementGroup." }
        $scopeArgs = @('--management-group', $ManagementGroupId)
        $assignmentScope = "/providers/Microsoft.Management/managementGroups/$ManagementGroupId"
    }
    'Subscription' {
        if (-not $SubscriptionId) { throw "-SubscriptionId is required when -Scope is Subscription." }
        $scopeArgs = @('--subscription', $SubscriptionId)
        $assignmentScope = "/subscriptions/$SubscriptionId"
        # Pin the CLI context so scope-dependent calls (remediation) target this sub.
        az account set --subscription $SubscriptionId | Out-Null
    }
}

function Get-AzErrorText {
    <# Extracts genuine ERROR: lines from captured az output. Matching the line
       PREFIX matters: the embedded policy rule contains the substring
       'ErrorActionPreference', so a bare -match 'ERROR' returns the payload. #>
    param([string]$AzOutput)
    $lines = @($AzOutput -split "`r?`n" | Where-Object { $_ -match '^\s*ERROR:' })
    if ($lines.Count -eq 0) { return "(no ERROR line captured)" }
    return ($lines -join ' | ')
}

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }

# --- Helper: create/update a policy definition from a full-definition JSON file --
function Set-PolicyDefinitionFromFile {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string]$Name, [string]$JsonPath)

    $def = Get-Content -LiteralPath $JsonPath -Raw | ConvertFrom-Json
    $props = $def.properties

    # -WhatIf:$false so the temp scaffolding files are always created; only the az
    # calls below should be gated by ShouldProcess/WhatIf.
    $rulesFile  = New-TemporaryFile -WhatIf:$false
    $paramsFile = New-TemporaryFile -WhatIf:$false
    $metaFile   = New-TemporaryFile -WhatIf:$false
    ($props.policyRule  | ConvertTo-Json -Depth 50) | Set-Content -LiteralPath $rulesFile  -Encoding utf8 -WhatIf:$false
    ($props.parameters  | ConvertTo-Json -Depth 50) | Set-Content -LiteralPath $paramsFile -Encoding utf8 -WhatIf:$false
    # Metadata goes through a file like the rules and params: the Azure CLI rejects the inline
    # form ("category='Guest Configuration'") because the value contains a space.
    ($props.metadata | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $metaFile -Encoding utf8 -WhatIf:$false

    $cmdArgs = @(
        'policy', 'definition', 'create',
        '--name', $Name,
        '--display-name', $props.displayName,
        '--description', $props.description,
        '--mode', $props.mode,
        '--metadata', "@$metaFile",
        '--rules', "@$rulesFile",
        '--params', "@$paramsFile"
    ) + $scopeArgs

    if ($PSCmdlet.ShouldProcess($Name, "az policy definition create")) {
        # Keep the az output: "exit 1" alone does not say what went wrong. Only genuine ERROR
        # lines are surfaced - the policy rule itself contains the substring
        # "ErrorActionPreference", so match the line prefix, not the word.
        $azOutput = az @cmdArgs 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $azErrors = @($azOutput -split "`r?`n" | Where-Object { $_ -match '^\s*ERROR:' }) -join " | "
            throw "az policy definition create failed for '$Name' (exit $LASTEXITCODE): $azErrors"
        }
        Write-Step "Policy definition '$Name' created/updated."
    }
    else { Write-Step "[WhatIf] would create/update policy definition '$Name'." }

    Remove-Item $rulesFile, $paramsFile, $metaFile -Force -ErrorAction SilentlyContinue

    # Return the definition resource id for the initiative reference.
    if ($Scope -eq 'ManagementGroup') {
        return "/providers/Microsoft.Management/managementGroups/$ManagementGroupId/providers/Microsoft.Authorization/policyDefinitions/$Name"
    }
    else {
        return "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/policyDefinitions/$Name"
    }
}

Write-Step "Scope: $Scope ($assignmentScope)"
Write-Step "Effect: $Effect | Extension: $ExtensionName"

# --- 1. Policy definitions ------------------------------------------------------
$vmDefId  = Set-PolicyDefinitionFromFile -Name $NameVm  -JsonPath (Join-Path $PSScriptRoot 'policy-config.AzureVM.json')
$arcDefId = Set-PolicyDefinitionFromFile -Name $NameArc -JsonPath (Join-Path $PSScriptRoot 'policy-config.Arc.json')

$IncludeLinux = -not [string]::IsNullOrWhiteSpace($ScriptUriLinux)
if ($IncludeLinux) {
    $vmLinuxDefId  = Set-PolicyDefinitionFromFile -Name $NameVmLinux  -JsonPath (Join-Path $PSScriptRoot 'policy-config.AzureVM.Linux.json')
    $arcLinuxDefId = Set-PolicyDefinitionFromFile -Name $NameArcLinux -JsonPath (Join-Path $PSScriptRoot 'policy-config.Arc.Linux.json')
    Write-Step "Linux members included (-ScriptUriLinux supplied)."
}
else {
    Write-Step "Linux members SKIPPED - pass -ScriptUriLinux to deploy them."
}

# --- 2. Initiative (policy set) -------------------------------------------------
# Initiative parameters are passed straight down to both member definitions.
$initiativeParams = [ordered]@{
    scriptUri     = @{ type = 'String'; metadata = @{ displayName = 'Installer SAS URL' } }
    effect        = @{ type = 'String'; defaultValue = $Effect; allowedValues = @('deployIfNotExists', 'auditIfNotExists', 'disabled') }
    extensionName = @{ type = 'String'; defaultValue = $ExtensionName }
}
$initiativeDefs = [System.Collections.Generic.List[hashtable]]::new()
$initiativeDefs.Add(@{ policyDefinitionId = $vmDefId;  policyDefinitionReferenceId = 'azurevm'; parameters = @{ scriptUri = @{ value = "[parameters('scriptUri')]" }; effect = @{ value = "[parameters('effect')]" }; extensionName = @{ value = "[parameters('extensionName')]" } } })
$initiativeDefs.Add(@{ policyDefinitionId = $arcDefId; policyDefinitionReferenceId = 'arc';     parameters = @{ scriptUri = @{ value = "[parameters('scriptUri')]" }; effect = @{ value = "[parameters('effect')]" }; extensionName = @{ value = "[parameters('extensionName')]" } } })

if ($IncludeLinux) {
    # The Linux members take their OWN scriptUri / extensionName parameters: a
    # different installer, and an extension name that must not collide with the
    # Windows one on the same machine.
    # defaultValue is REQUIRED, not cosmetic: Azure rejects adding a new parameter
    # to an EXISTING initiative unless it has one (InvalidPolicySetParameterUpdate).
    # It is deliberately EMPTY rather than the real SAS - a default would embed the
    # token in the initiative definition, where it is readable by anyone who can read
    # the policy. The assignment always supplies the real value.
    $initiativeParams['scriptUriLinux'] = @{
        type         = 'String'
        defaultValue = ''
        metadata     = @{ displayName = 'Linux installer SAS URL'; description = 'Supplied by the assignment; the empty default exists only so the parameter can be added to an existing initiative.' }
    }
    $initiativeParams['extensionNameLinux'] = @{ type = 'String'; defaultValue = $ExtensionNameLinux }

    $initiativeDefs.Add(@{ policyDefinitionId = $vmLinuxDefId;  policyDefinitionReferenceId = 'azurevm-linux'; parameters = @{ scriptUri = @{ value = "[parameters('scriptUriLinux')]" }; effect = @{ value = "[parameters('effect')]" }; extensionName = @{ value = "[parameters('extensionNameLinux')]" } } })
    $initiativeDefs.Add(@{ policyDefinitionId = $arcLinuxDefId; policyDefinitionReferenceId = 'arc-linux';     parameters = @{ scriptUri = @{ value = "[parameters('scriptUriLinux')]" }; effect = @{ value = "[parameters('effect')]" }; extensionName = @{ value = "[parameters('extensionNameLinux')]" } } })
}
$defsFile    = New-TemporaryFile -WhatIf:$false
$iparamsFile = New-TemporaryFile -WhatIf:$false
($initiativeDefs   | ConvertTo-Json -Depth 50) | Set-Content -LiteralPath $defsFile   -Encoding utf8 -WhatIf:$false
($initiativeParams | ConvertTo-Json -Depth 50) | Set-Content -LiteralPath $iparamsFile -Encoding utf8 -WhatIf:$false

if ($PSCmdlet.ShouldProcess($NameInitiative, "az policy set-definition create")) {
    az policy set-definition create --name $NameInitiative `
        --display-name "Enhanced Inventory (server) - deploy on Azure VMs and Arc machines (Windows + Linux)" `
        --definitions "@$defsFile" --params "@$iparamsFile" @scopeArgs 2>&1 | Out-String -OutVariable azSetOutput | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "az policy set-definition create failed for '$NameInitiative' (exit $LASTEXITCODE): $(Get-AzErrorText -AzOutput $azSetOutput)" }
    Write-Step "Initiative '$NameInitiative' created/updated."
}
else { Write-Step "[WhatIf] would create/update initiative '$NameInitiative'." }
Remove-Item $defsFile, $iparamsFile -Force -ErrorAction SilentlyContinue

if ($Scope -eq 'ManagementGroup') {
    $initiativeId = "/providers/Microsoft.Management/managementGroups/$ManagementGroupId/providers/Microsoft.Authorization/policySetDefinitions/$NameInitiative"
}
else {
    $initiativeId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/policySetDefinitions/$NameInitiative"
}

# --- 3. Assignment with system-assigned managed identity ------------------------
$assignParamsFile = New-TemporaryFile -WhatIf:$false
$assignmentValues = @{
    scriptUri     = @{ value = $ScriptUri }
    effect        = @{ value = $Effect }
    extensionName = @{ value = $ExtensionName }
}
if ($IncludeLinux) {
    # The initiative declares scriptUriLinux with an EMPTY default (required so the
    # parameter could be added to an existing initiative). The assignment is what
    # supplies the real value - without this the Linux members would run with an
    # empty URL and every Linux machine would fail its extension deployment.
    $assignmentValues['scriptUriLinux'] = @{ value = $ScriptUriLinux }
    $assignmentValues['extensionNameLinux'] = @{ value = $ExtensionNameLinux }
}
($assignmentValues | ConvertTo-Json -Depth 10) |
    Set-Content -LiteralPath $assignParamsFile -Encoding utf8 -WhatIf:$false

if ($PSCmdlet.ShouldProcess($NameAssignment, "az policy assignment create (+ system-assigned MI)")) {
    az policy assignment create --name $NameAssignment `
        --display-name "Enhanced Inventory (server) deployment" `
        --policy-set-definition $initiativeId `
        --scope $assignmentScope `
        --mi-system-assigned --location $AssignmentLocation `
        --params "@$assignParamsFile" 2>&1 | Out-String -OutVariable azAssignOutput | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "az policy assignment create failed for '$NameAssignment' (exit $LASTEXITCODE): $(Get-AzErrorText -AzOutput $azAssignOutput)" }
    Write-Step "Assignment '$NameAssignment' created with system-assigned identity."
}
else { Write-Step "[WhatIf] would create assignment '$NameAssignment' with system-assigned identity." }
Remove-Item $assignParamsFile -Force -ErrorAction SilentlyContinue

# --- 4. Grant the assignment's MI the roles DeployIfNotExists needs -------------
if ($PSCmdlet.ShouldProcess($NameAssignment, "grant MI Virtual Machine Contributor + Arc Resource Administrator")) {
    $principalId = az policy assignment show --name $NameAssignment --scope $assignmentScope --query "identity.principalId" -o tsv
    if (-not $principalId) { throw "Could not read the assignment's managed identity principalId. If you used -WhatIf for the assignment, skip role grant." }
    foreach ($roleId in @($RoleVmContributor, $RoleArcResourceAdm)) {
        az role assignment create --assignee-object-id $principalId --assignee-principal-type ServicePrincipal `
            --role $roleId --scope $assignmentScope | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "az role assignment create failed for role '$roleId' (exit $LASTEXITCODE). The account likely lacks User Access Administrator/Owner at this scope." }
    }
    Write-Step "Granted the managed identity the required deployment roles at scope."
}
else { Write-Step "[WhatIf] would grant the MI Virtual Machine Contributor + Arc Resource Administrator at scope." }

# --- 5. Remediation for existing machines (optional) ----------------------------
if ($CreateRemediation) {
    $remediationRefs = if ($IncludeLinux) { @('azurevm', 'arc', 'azurevm-linux', 'arc-linux') } else { @('azurevm', 'arc') }
    foreach ($ref in $remediationRefs) {
        $remName = "ei-server-$ref-remediation"
        if ($PSCmdlet.ShouldProcess($remName, "az policy remediation create")) {
            # Subscription scope: the CLI context (set above) resolves the assignment.
            # Management-group scope: the assignment is resolved via --management-group.
            $remArgs = @('policy', 'remediation', 'create', '--name', $remName,
                '--policy-assignment', $NameAssignment, '--definition-reference-id', $ref)
            if ($Scope -eq 'ManagementGroup') { $remArgs += @('--management-group', $ManagementGroupId) }
            az @remArgs 2>&1 | Out-String -OutVariable azRemOutput | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "az policy remediation create failed for '$remName' (exit $LASTEXITCODE): $(Get-AzErrorText -AzOutput $azRemOutput)" }
            Write-Step "Remediation task '$remName' created."
        }
        else { Write-Step "[WhatIf] would create remediation task '$remName'." }
    }
}
else {
    Write-Step "Skipped remediation tasks (new/changed machines remediate on the policy cycle). Use -CreateRemediation to backfill existing machines."
}

Write-Step "Done. Allow ~30 min for policy evaluation; check Compliance in the portal or 'az policy state summarize'."
