<#
.SYNOPSIS
    Create or update the Enhanced Analytics Function App and its immediate
    infrastructure (resource group, storage account, Windows PowerShell plan,
    system-assigned managed identity, app settings), then publish the code with the
    Azure Functions Core Tools (func).

.DESCRIPTION
    Idempotent, parameterized deployment of the Function App ITSELF. Every step uses
    create-or-update / "create if missing" semantics, so the script is safe to re-run.
    It performs, in order:

      1. Ensure the resource group exists.
      2. Ensure a Standard_LRS storage account exists (the Functions runtime backing
         store: AzureWebJobsStorage + the content file share on Consumption).
      3. Ensure the Windows hosting plan exists. The default is a Consumption (Y1) plan,
         which Azure creates and names together with the app. Switch to an Elastic
         Premium plan with -PlanSku and -PlanName if you need VNet / no cold start.
      4. Create the Function App if missing: Windows, PowerShell 7.6 runtime,
         FUNCTIONS_WORKER_RUNTIME=powershell, HTTPS-only, with a SYSTEM-assigned
         managed identity (the identity all the collectors authenticate with).
      5. Set the app settings the collectors require (see PARAMETERS). The three
         collectors use the managed identity for everything, so there are no secrets.
      6. Publish the code:  func azure functionapp publish <FunctionAppName>
         (run from the function app project root, the parent of this Deploy folder).

    What this script does NOT do (handled by the sibling Deploy scripts):
      * DCE / DCR / custom table provisioning and the *DcrImmutableId values
          -> Deploy-EndpointDcr.ps1 (run once per dcr-config.*.json). It also sets
             DataCollectionEndpoint, the matching *DcrImmutableId, and DcrStreamNamePrefix.
      * Server collector gates (AllowedServerSubscriptions, ServerDcrImmutableId) and
        the read permission on Arc machines and VMs for the managed identity
          -> Set-ServerCollectorConfig.ps1
      * Custom role for the server check      -> New-ServerReaderRole.ps1
      * Microsoft Graph application role on the managed identity (Device.Read.All)
          -> Add-MSIGraphPermissions.ps1   (run AFTER this script, so the managed
             identity's service principal exists)
      * Log Analytics Reader on the workspace, for OemBiosCatalogCollector
          -> manual, see OemBios-Catalog.md
      * Server inventory policy               -> Deploy-ServerInventoryPolicy.ps1

    Because the *DcrImmutableId / DataCollectionEndpoint / AllowedServerSubscriptions
    settings are owned by those scripts, this script only sets them when you explicitly
    pass a value; otherwise existing values are left intact on re-runs.

.PARAMETER FunctionAppName
    Function App name. Must be globally unique (it becomes <name>.azurewebsites.net).

.PARAMETER ResourceGroup
    Resource group for all resources. Created if it does not exist.

.PARAMETER Location
    Azure region, for example eastus.

.PARAMETER StorageAccountName
    Storage account backing the Functions runtime. Must be 3-24 lowercase
    alphanumeric chars and globally unique. Default: derived from the app name.

.PARAMETER PlanName
    Hosting plan name. Required for EP1/EP2/EP3. Ignored for Y1, where Azure names
    the plan itself.

.PARAMETER PlanSku
    Plan SKU. 'Y1' = Consumption (default). 'EP1'/'EP2'/'EP3' = Elastic Premium.
    Any of these is created as a Windows plan.

.PARAMETER PowerShellVersion
    PowerShell worker version. Default: 7.6.

.PARAMETER TenantID
    Entra tenant ID that callers must match (TenantID app setting, read by
    EndpointLogCollector and ServerLogCollector).

.PARAMETER LogAnalyticsWorkspaceId
    Workspace GUID (customer ID, not the ARM resource ID) that OemBiosCatalogCollector
    queries for the device models you own.

.PARAMETER EndpointLogControl, ServerLogControl
    'false' turns the allow-list of log names off. With any other value, or no value, the
    collector accepts only the names in the matching list below.

.PARAMETER AllowedEndpointLogNames, AllowedServerLogNames
    Comma-separated log names, prefix included, for example
    'Workstations_DeviceInventory,Workstations_CollectionMetadata'. Without a value, the
    collector accepts the log names of the dcr-config files.

.PARAMETER DcrStreamNamePrefix
    Stream name prefix shared with the DCRs. Default: 'Custom-'. Also set by
    Deploy-EndpointDcr.ps1; included here so a fresh app has a sane default.

.PARAMETER DataCollectionEndpoint, EndpointDcrImmutableId, ServerDcrImmutableId, OemBiosDcrImmutableId, AllowedServerSubscriptions
    Normally set by Deploy-EndpointDcr.ps1 and Set-ServerCollectorConfig.ps1. Pass them
    only to set the values by hand.

.PARAMETER Subscription
    Subscription ID to deploy to. Becomes the active Azure CLI subscription.

.PARAMETER SkipPublish
    Provision/configure only; skip the 'func azure functionapp publish' step.

.NOTES
    PREREQUISITES
      * Azure CLI ('az'), logged in:  az login
        The signed-in principal needs Contributor on the subscription, or on
        -ResourceGroup when the group already exists.
      * Azure Functions Core Tools v4 ('func') on PATH for the publish step
        (npm i -g azure-functions-core-tools@4). Not needed with -SkipPublish.
      * Run from anywhere; the script locates the project root as this file's
        parent's parent (the folder containing host.json).

    Honors -WhatIf / -Confirm via SupportsShouldProcess. All az calls here are
    create/update or read; nothing is deleted.

.EXAMPLE
    # Create everything, then publish the code
    ./Deploy-FunctionApp.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
        -TenantID '00000000-0000-0000-0000-000000000001' -Location eastus `
        -ResourceGroup 'rg-your-function-app' -FunctionAppName 'your-function-app' `
        -LogAnalyticsWorkspaceId '<workspace-guid>'

.EXAMPLE
    # Provision only (no publish), preview every change first
    ./Deploy-FunctionApp.ps1 -Subscription '00000000-0000-0000-0000-000000000002' `
        -TenantID '00000000-0000-0000-0000-000000000001' -Location eastus `
        -ResourceGroup 'rg-your-function-app' -FunctionAppName 'your-function-app' `
        -SkipPublish -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [Parameter(Mandatory)] [string]$TenantID,
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$Location,
    [Parameter(Mandatory)] [string]$FunctionAppName,

    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string]$StorageAccountName,

    [string]$PlanName,

    [ValidateSet('Y1', 'EP1', 'EP2', 'EP3')]
    [string]$PlanSku = 'Y1',

    [string]$PowerShellVersion = '7.6',

    # --- Application settings (no secrets) ---
    [string]$LogAnalyticsWorkspaceId,
    [string]$AllowedEndpointLogNames,
    [string]$AllowedServerLogNames,
    [string]$EndpointLogControl,
    [string]$ServerLogControl,
    [string]$DcrStreamNamePrefix = 'Custom-',

    # DCR/server settings are normally owned by the sibling deploy scripts; only
    # written here when explicitly supplied (otherwise left to those scripts).
    [string]$DataCollectionEndpoint,
    [string]$EndpointDcrImmutableId,
    [string]$ServerDcrImmutableId,
    [string]$OemBiosDcrImmutableId,
    [string]$AllowedServerSubscriptions,

    [switch]$SkipPublish
)

$ErrorActionPreference = 'Stop'

# Project root = the folder containing host.json (this file lives in Deploy/).
$ProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not $StorageAccountName) {
    # Default to a deterministic, schema-valid name derived from the app name.
    $StorageAccountName = (($FunctionAppName -replace '[^a-z0-9]', '').ToLower())
    if ($StorageAccountName.Length -gt 24) { $StorageAccountName = $StorageAccountName.Substring(0, 24) }
}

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

function Invoke-Az {
    <# Run az, returning parsed JSON from stdout. stderr is captured separately so
       warnings never pollute the JSON; a non-zero exit throws the captured stderr. #>
    param([Parameter(Mandatory)][string[]]$Args, [switch]$Raw)
    $errFile = New-TemporaryFile -WhatIf:$false
    try {
        $stdout = & az @Args 2>$errFile.FullName
        $exit = $LASTEXITCODE
        if ($exit -ne 0) {
            $errText = (Get-Content $errFile.FullName -Raw)
            throw "az $($Args -join ' ') failed (exit $exit):`n$errText"
        }
        $joined = ($stdout -join "`n")
        if ($Raw) { return $joined }
        if ([string]::IsNullOrWhiteSpace($joined)) { return $null }
        return $joined | ConvertFrom-Json
    }
    finally { Remove-Item $errFile.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
}

function Test-AzResource {
    <# Returns the parsed resource if a 'show'-style az command succeeds, else $null.
       Used for "create if missing" idempotency without throwing on NotFound. #>
    param([Parameter(Mandatory)][string[]]$Args)
    try { return Invoke-Az -Args $Args }
    catch {
        if ("$_" -match '(?i)not ?found|ResourceNotFound|does not exist|ResourceGroupNotFound') { return $null }
        throw
    }
}

function Confirm-Tooling {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw "Azure CLI ('az') was not found on PATH. Install it and run 'az login' first."
    }
    try { $null = Invoke-Az -Args @('account', 'show') }
    catch { throw "Not logged in to Azure CLI. Run 'az login' first." }
    if (-not $SkipPublish -and -not (Get-Command func -ErrorAction SilentlyContinue)) {
        throw "Azure Functions Core Tools ('func') was not found on PATH. Install it (npm i -g azure-functions-core-tools@4) or re-run with -SkipPublish."
    }
}
#endregion helpers

# --- Validate inputs --------------------------------------------------------
Assert-NoPlaceholder -Values ([ordered]@{
        Subscription = $Subscription; TenantID = $TenantID; ResourceGroup = $ResourceGroup
        FunctionAppName = $FunctionAppName; StorageAccountName = $StorageAccountName; PlanName = $PlanName
        LogAnalyticsWorkspaceId = $LogAnalyticsWorkspaceId; DataCollectionEndpoint = $DataCollectionEndpoint
        EndpointDcrImmutableId = $EndpointDcrImmutableId; ServerDcrImmutableId = $ServerDcrImmutableId
        OemBiosDcrImmutableId = $OemBiosDcrImmutableId; AllowedServerSubscriptions = $AllowedServerSubscriptions
    })
if ($PlanSku -ne 'Y1' -and [string]::IsNullOrWhiteSpace($PlanName)) {
    throw "-PlanName is required when -PlanSku is $PlanSku."
}
Confirm-Tooling
Write-Step "Selecting subscription $Subscription"
$null = Invoke-Az -Args @('account', 'set', '--subscription', $Subscription)
if (-not (Test-Path (Join-Path $ProjectRoot 'host.json'))) {
    throw "Could not locate the function app project root (no host.json at '$ProjectRoot')."
}

Write-Step "Target: $FunctionAppName  (rg '$ResourceGroup', $Location, plan $PlanSku, PowerShell $PowerShellVersion)"

# --- 1. Resource group ------------------------------------------------------
Write-Step "Ensuring resource group '$ResourceGroup'"
if (Test-AzResource -Args @('group', 'show', '-n', $ResourceGroup)) {
    Write-Info "Resource group exists."
}
elseif ($PSCmdlet.ShouldProcess($ResourceGroup, "Create resource group in $Location")) {
    $null = Invoke-Az -Args @('group', 'create', '-n', $ResourceGroup, '-l', $Location)
    Write-Info "Created."
}

# --- 2. Storage account -----------------------------------------------------
Write-Step "Ensuring storage account '$StorageAccountName'"
if (Test-AzResource -Args @('storage', 'account', 'show', '-g', $ResourceGroup, '-n', $StorageAccountName)) {
    Write-Info "Storage account exists."
}
elseif ($PSCmdlet.ShouldProcess($StorageAccountName, "Create Standard_LRS storage account")) {
    $null = Invoke-Az -Args @('storage', 'account', 'create', '-g', $ResourceGroup, '-n', $StorageAccountName,
        '-l', $Location, '--sku', 'Standard_LRS', '--kind', 'StorageV2', '--min-tls-version', 'TLS1_2',
        '--allow-blob-public-access', 'false')
    Write-Info "Created."
}

# --- 3. Hosting plan --------------------------------------------------------
Write-Step "Ensuring Windows hosting plan ($PlanSku)"
if ($PlanSku -eq 'Y1') {
    # Y1 (Consumption) cannot be created via 'functionapp plan create'; it is created
    # implicitly by 'functionapp create --consumption-plan-location'.
    Write-Info "Consumption (Y1) plan is created implicitly with the function app (step 4)."
}
elseif (Test-AzResource -Args @('functionapp', 'plan', 'show', '-g', $ResourceGroup, '-n', $PlanName)) {
    Write-Info "Plan '$PlanName' exists."
}
elseif ($PSCmdlet.ShouldProcess($PlanName, "Create Windows $PlanSku plan")) {
    $null = Invoke-Az -Args @('functionapp', 'plan', 'create', '-g', $ResourceGroup, '-n', $PlanName,
        '-l', $Location, '--sku', $PlanSku)
    Write-Info "Created."
}

# --- 4. Function App (with system-assigned identity) ------------------------
Write-Step "Ensuring Function App '$FunctionAppName' (PowerShell $PowerShellVersion, Windows)"
$existingApp = Test-AzResource -Args @('functionapp', 'show', '-g', $ResourceGroup, '-n', $FunctionAppName)
if ($existingApp) {
    Write-Info "Function App exists; ensuring runtime + identity are correct."
    if ($PSCmdlet.ShouldProcess($FunctionAppName, "Ensure PowerShell $PowerShellVersion + system-assigned identity")) {
        $null = Invoke-Az -Args @('functionapp', 'config', 'set', '-g', $ResourceGroup, '-n', $FunctionAppName,
            '--powershell-version', $PowerShellVersion)
        $null = Invoke-Az -Args @('functionapp', 'update', '-g', $ResourceGroup, '-n', $FunctionAppName,
            '--set', 'httpsOnly=true')
        $null = Invoke-Az -Args @('functionapp', 'identity', 'assign', '-g', $ResourceGroup, '-n', $FunctionAppName)
    }
}
elseif ($PSCmdlet.ShouldProcess($FunctionAppName, "Create Windows PowerShell $PowerShellVersion function app")) {
    $createArgs = @('functionapp', 'create', '-g', $ResourceGroup, '-n', $FunctionAppName,
        '--storage-account', $StorageAccountName,
        '--runtime', 'powershell', '--runtime-version', $PowerShellVersion,
        '--functions-version', '4', '--os-type', 'Windows',
        '--assign-identity', '[system]', '--https-only', 'true')
    if ($PlanSku -eq 'Y1') {
        $createArgs += @('--consumption-plan-location', $Location)
    }
    else {
        $createArgs += @('--plan', $PlanName)
    }
    $null = Invoke-Az -Args $createArgs
    Write-Info "Created with system-assigned managed identity."
}

# Report the MI principal id (used by the RBAC/Graph sibling scripts).
$miPrincipalId = $null
try {
    $idInfo = Invoke-Az -Args @('functionapp', 'identity', 'show', '-g', $ResourceGroup, '-n', $FunctionAppName)
    if ($idInfo) { $miPrincipalId = $idInfo.principalId }
}
catch { Write-Info "Could not read MI principalId yet (expected under -WhatIf on a fresh app)." }
if ($miPrincipalId) { Write-Info "MI principalId: $miPrincipalId" }

# --- 5. App settings --------------------------------------------------------
Write-Step "Setting application settings"

# Core runtime settings the PowerShell worker needs.
$settings = [ordered]@{
    FUNCTIONS_WORKER_RUNTIME      = 'powershell'
    FUNCTIONS_EXTENSION_VERSION   = '~4'
    FUNCTIONS_WORKER_RUNTIME_VERSION = $PowerShellVersion
}

# Non-secret application settings - only added when a value was supplied, so a
# re-run without a given value never clobbers an existing setting with a blank.
$optional = [ordered]@{
    TenantID                   = $TenantID
    LogAnalyticsWorkspaceId    = $LogAnalyticsWorkspaceId
    AllowedEndpointLogNames    = $AllowedEndpointLogNames
    AllowedServerLogNames      = $AllowedServerLogNames
    EndpointLogControl         = $EndpointLogControl
    ServerLogControl           = $ServerLogControl
    DcrStreamNamePrefix        = $DcrStreamNamePrefix
    # Owned by the DCR / server config scripts; written here only if passed.
    DataCollectionEndpoint     = $DataCollectionEndpoint
    EndpointDcrImmutableId     = $EndpointDcrImmutableId
    ServerDcrImmutableId       = $ServerDcrImmutableId
    OemBiosDcrImmutableId      = $OemBiosDcrImmutableId
    AllowedServerSubscriptions = $AllowedServerSubscriptions
}
foreach ($key in $optional.Keys) {
    if (-not [string]::IsNullOrWhiteSpace($optional[$key])) { $settings[$key] = $optional[$key] }
}

# az expects NAME=VALUE tokens. Pass as separate args to preserve values with commas.
$settingArgs = foreach ($key in $settings.Keys) { "$key=$($settings[$key])" }
Write-Info ("Applying {0} setting(s): {1}" -f $settings.Count, ($settings.Keys -join ', '))
if ($PSCmdlet.ShouldProcess($FunctionAppName, "Set $($settings.Count) app setting(s)")) {
    $null = Invoke-Az -Args (@('functionapp', 'config', 'appsettings', 'set',
            '-g', $ResourceGroup, '-n', $FunctionAppName, '--settings') + $settingArgs)
    Write-Info "App settings applied."
}

# --- 6. Publish the repo code -----------------------------------------------
if ($SkipPublish) {
    Write-Step "Skipping code publish (-SkipPublish)."
}
elseif ($PSCmdlet.ShouldProcess($FunctionAppName, "func azure functionapp publish")) {
    Write-Step "Publishing code from '$ProjectRoot'"
    Push-Location $ProjectRoot
    try {
        & func azure functionapp publish $FunctionAppName --powershell
        if ($LASTEXITCODE -ne 0) { throw "func publish failed (exit $LASTEXITCODE)." }
        Write-Info "Publish complete."
    }
    finally { Pop-Location }
}

Write-Step "Done."
Write-Host @"

NEXT STEPS (sibling scripts, not run here):
  * DCRs / tables + DataCollectionEndpoint + *DcrImmutableId + DcrStreamNamePrefix:
      Deploy-EndpointDcr.ps1  (once per dcr-config.*.json)
  * Server gates + Arc/VM read permission on the MI:
      Set-ServerCollectorConfig.ps1
  * Microsoft Graph app role on the MI (run as Privileged Role Administrator):
      Add-MSIGraphPermissions.ps1
  * Server inventory remediation policy:
      Deploy-ServerInventoryPolicy.ps1
  * Log Analytics Reader on the workspace for the OEM BIOS timer:
      see OemBios-Catalog.md
  NOTE: a new Graph role on the MI takes effect only after its cached token refreshes.
"@ -ForegroundColor DarkGray
