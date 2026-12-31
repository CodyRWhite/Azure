<#
.SYNOPSIS
    Provision the Azure Monitor Logs Ingestion infrastructure (custom tables,
    Data Collection Endpoint, Data Collection Rule, RBAC and Function App
    settings) for the Enhanced Analytics log collectors.

.DESCRIPTION
    Idempotent, config-driven deployment. Reads one or more log-type
    definitions (name + column schema) from a JSON config file and:

      1. Creates/updates a custom table  (<LogName>_CL) per log type.
      2. Creates the Data Collection Endpoint (DCE) if missing.
      3. Creates/updates a single Data Collection Rule (DCR) containing one
         stream (Custom-<LogName>) and dataFlow per log type.
      4. Grants the Function App's managed identity "Monitoring Metrics
         Publisher" on the DCR.
      5. Sets the DataCollectionEndpoint / <ImmutableIdAppSetting> /
         DcrStreamNamePrefix app settings on the Function App.

    Re-running is safe: every step uses create-or-update (PUT) semantics and
    the role assignment is only created when absent.

    Requires the Azure CLI (az), logged in with rights to the resource group,
    workspace and Function App.

.PARAMETER ConfigPath
    Path to the JSON config describing the log types. One of the
    dcr-config.*.json files in this folder.

.PARAMETER ResourceGroup
    Resource group for the DCE and DCR. Also the default location of the
    workspace unless -WorkspaceResourceGroup is given.

.PARAMETER WorkspaceName
    Log Analytics workspace name (destination for the custom tables).

.PARAMETER WorkspaceResourceGroup
    Resource group of the Log Analytics workspace, if different from
    -ResourceGroup. Defaults to -ResourceGroup. Use this when the workspace
    lives in a separate RG from the data-collection resources (e.g. a shared
    workspace with the DCE/DCRs in their own RG).

.PARAMETER FunctionAppName
    Function App whose system-assigned managed identity ingests the data.

.PARAMETER FunctionAppResourceGroup
    Resource group of the Function App, if different from -ResourceGroup.
    Defaults to -ResourceGroup.

.PARAMETER DceName
    Data Collection Endpoint name (created if it does not exist).

.PARAMETER DcrName
    Data Collection Rule name (created or updated).

.PARAMETER ImmutableIdAppSetting
    App-setting name to receive the DCR immutable id. Defaults to
    'EndpointDcrImmutableId' (EndpointLogCollector). Use 'ServerDcrImmutableId' for
    dcr-config.ServerInventory.json and 'OemBiosDcrImmutableId' for
    dcr-config.OemBios.json. Running either of those with the default value would
    point the workstation collector at the wrong DCR.

.PARAMETER StreamNamePrefix
    Prefix used to build stream names (Custom-<LogName>). Must match the
    DcrStreamNamePrefix app setting consumed by run.ps1. Default 'Custom-'.

.PARAMETER SitePrefixes
    Audience prefix(es). Must equal the -CustomLogs value the agent runs with:
    'Workstations' for dcr-config.Inventory.json, 'Servers' for
    dcr-config.ServerInventory.json. Each prefix <P> produces streams
    Custom-<P>_<LogName> and tables <P>_<LogName>_v2_CL from the same schema. Omit it
    for dcr-config.OemBios.json, whose table has no prefix.

.PARAMETER Force
    Rebuild mode. Before (re)creating each target table and the DCR, DELETE the
    existing one first, then recreate it from the config. Use this when an in-place
    update is blocked - e.g. a column type changed, columns were dropped, or a stale
    DCR has conflicting stream declarations. DESTRUCTIVE: deleting a table drops its
    data, and deleting the DCR mints a NEW immutable id (the app setting is updated in
    step 5, and the role assignment is re-created in step 4). The Data Collection
    Endpoint is never deleted (it is safely reusable). Honors -WhatIf, so you can
    preview exactly what would be deleted. Does NOT delete tables that are not in the
    config.

.PARAMETER Subscription
    Subscription ID to deploy to. Becomes the active Azure CLI subscription.

.EXAMPLE
    # Workstation tables. Remove -WhatIf once the plan looks right.
    ./Deploy-EndpointDcr.ps1 -ConfigPath ./dcr-config.Inventory.json -SitePrefixes Workstations `
        -Subscription '00000000-0000-0000-0000-000000000002' `
        -ResourceGroup 'rg-your-data-collection' `
        -WorkspaceName 'your-log-analytics-workspace' -WorkspaceResourceGroup 'rg-your-monitoring' `
        -FunctionAppName 'your-function-app' -FunctionAppResourceGroup 'rg-your-function-app' `
        -DceName 'dce-your-endpoint' -DcrName 'dcr-enhanced-workstation-inventory' -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [Parameter(Mandatory)] [string]$ConfigPath,
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$WorkspaceName,
    [string]$WorkspaceResourceGroup,
    [Parameter(Mandatory)] [string]$FunctionAppName,
    [string]$FunctionAppResourceGroup,
    [Parameter(Mandatory)] [string]$DceName,
    [Parameter(Mandatory)] [string]$DcrName,
    [string]$ImmutableIdAppSetting = 'EndpointDcrImmutableId',
    [string]$StreamNamePrefix = 'Custom-',
    [string[]]$SitePrefixes = @(),
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($FunctionAppResourceGroup)) { $FunctionAppResourceGroup = $ResourceGroup }
if ([string]::IsNullOrWhiteSpace($WorkspaceResourceGroup)) { $WorkspaceResourceGroup = $ResourceGroup }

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

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" -ForegroundColor DarkGray }

function Invoke-Az {
    <# Run az, returning parsed JSON from stdout. stderr (warnings/errors) is
       captured separately so warnings never pollute the JSON; a non-zero exit
       throws with the captured stderr text. #>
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

function Confirm-Az {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw "Azure CLI ('az') was not found on PATH. Install it and run 'az login' first."
    }
    try { $null = Invoke-Az -Args @('account', 'show') }
    catch { throw "Not logged in to Azure CLI. Run 'az login' first." }
}

function Remove-AzRestTolerant {
    <# DELETE a resource via az rest, tolerating a missing resource (404/NotFound).
       Used by -Force to clear an existing table/DCR before recreating it. #>
    param([Parameter(Mandatory)][string]$Url)
    try { $null = Invoke-Az -Args @('rest', '--method', 'delete', '--url', $Url) }
    catch { if ("$_" -notmatch '404|NotFound|ResourceNotFound') { throw } }
}
#endregion helpers

# --- Validate inputs --------------------------------------------------------
Assert-NoPlaceholder -Values ([ordered]@{
        Subscription = $Subscription; ResourceGroup = $ResourceGroup
        WorkspaceName = $WorkspaceName; WorkspaceResourceGroup = $WorkspaceResourceGroup
        FunctionAppName = $FunctionAppName; FunctionAppResourceGroup = $FunctionAppResourceGroup
        DceName = $DceName; DcrName = $DcrName
    })
Confirm-Az
Write-Step "Selecting subscription $Subscription"
$null = Invoke-Az -Args @('account', 'set', '--subscription', $Subscription)

if (-not (Test-Path $ConfigPath)) { throw "Config file not found: $ConfigPath" }
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
if (-not $config.logTypes -or $config.logTypes.Count -eq 0) {
    throw "Config '$ConfigPath' contains no 'logTypes'."
}
Write-Info "Loaded $($config.logTypes.Count) log type(s) from $ConfigPath"
if ($Force) {
    Write-Step "FORCE mode: each target table and the DCR will be DELETED then recreated."
    Write-Host "    WARNING: table data is lost and the DCR immutable id is regenerated. The DCE is preserved." -ForegroundColor Yellow
}

# --- Resolve workspace ------------------------------------------------------
Write-Step "Resolving workspace '$WorkspaceName' (rg '$WorkspaceResourceGroup')"
$ws = Invoke-Az -Args @('monitor', 'log-analytics', 'workspace', 'show', '-g', $WorkspaceResourceGroup, '-n', $WorkspaceName)
$WorkspaceId = $ws.id
$Location = $ws.location
$SubId = ($WorkspaceId -split '/')[2]
Write-Info "Workspace id : $WorkspaceId"
Write-Info "Location     : $Location"
Write-Info "Subscription : $SubId"

# --- Build column sets per log type (TimeGenerated guaranteed) --------------
function ConvertTo-ColumnArray {
    param([Parameter(Mandatory)]$ColumnMap)
    $cols = [System.Collections.Generic.List[object]]::new()
    $hasTime = $false
    foreach ($prop in $ColumnMap.PSObject.Properties) {
        if ($prop.Name -eq 'TimeGenerated') { $hasTime = $true }
        $cols.Add(@{ name = $prop.Name; type = $prop.Value })
    }
    if (-not $hasTime) {
        $cols.Insert(0, @{ name = 'TimeGenerated'; type = 'datetime' })
    }
    return , $cols.ToArray()
}

# Each audience prefix yields its own streams and tables from the same schema.
# Empty list = single, unprefixed deployment (the OEM BIOS catalog).
$prefixes = if ($SitePrefixes.Count -gt 0) { $SitePrefixes } else { @('') }

$logTypePlans = foreach ($prefix in $prefixes) {
    foreach ($lt in $config.logTypes) {
        if ([string]::IsNullOrWhiteSpace($lt.name)) { throw "A logType entry is missing 'name'." }
        if (-not $lt.columns) { throw "Log type '$($lt.name)' has no 'columns'." }
        $baseTable = if ($lt.tableName) { $lt.tableName } else { "$($lt.name)_CL" }
        if ($prefix) {
            $effName  = "${prefix}_$($lt.name)"
            $effTable = "${prefix}_$baseTable"
        }
        else {
            $effName  = $lt.name
            $effTable = $baseTable
        }
        if ($effTable -notmatch '_CL$') { throw "tableName '$effTable' for log type '$effName' must end in '_CL'." }
        # 'columns' is the TABLE (output) schema. 'streamColumns' is the optional
        # stream (input/wire) schema; when promoting types, the wire stays string
        # and transformKql casts to the typed table columns. Falls back to 'columns'.
        [pscustomobject]@{
            Name          = $effName
            TableName     = $effTable
            StreamName    = "$StreamNamePrefix$effName"
            Columns       = ConvertTo-ColumnArray -ColumnMap $lt.columns
            StreamColumns = if ($lt.streamColumns) { ConvertTo-ColumnArray -ColumnMap $lt.streamColumns } else { ConvertTo-ColumnArray -ColumnMap $lt.columns }
            TransformKql  = if ($lt.transformKql) { $lt.transformKql } else { 'source | extend TimeGenerated = now()' }
        }
    }
}

# --- Step 1: custom tables --------------------------------------------------
foreach ($plan in $logTypePlans) {
    Write-Step "Table $($plan.TableName) ($($plan.Columns.Count) columns)"
    $tableProps = @{ schema = @{ name = $plan.TableName; columns = $plan.Columns } }
    # Optional per-config retention (top-level 'retentionInDays' / 'totalRetentionInDays').
    # Used for snapshot/reference tables (the OEM BIOS catalog) that accumulate a
    # full snapshot per run but are only ever read latest-first - keep them short so they
    # don't grow unbounded. Configs without it keep the workspace default. Re-stating it
    # here (not just a one-off az update) means a -Force rebuild preserves the retention.
    if ($null -ne $config.retentionInDays) {
        $tableProps.retentionInDays = [int]$config.retentionInDays
        $tableProps.totalRetentionInDays = if ($null -ne $config.totalRetentionInDays) { [int]$config.totalRetentionInDays } else { [int]$config.retentionInDays }
        Write-Info "Retention: $($tableProps.retentionInDays)d (total $($tableProps.totalRetentionInDays)d)"
    }
    $tableBody = @{ properties = $tableProps } | ConvertTo-Json -Depth 12
    # Temp file is scaffolding for the az call, not the operation being previewed,
    # so exempt it from -WhatIf (otherwise New-TemporaryFile returns $null).
    $tmp = New-TemporaryFile -WhatIf:$false
    try {
        $tableBody | Out-File $tmp.FullName -Encoding utf8
        $url = "https://management.azure.com$WorkspaceId/tables/$($plan.TableName)?api-version=2022-10-01"
        if ($Force -and $PSCmdlet.ShouldProcess($plan.TableName, 'DELETE existing table then recreate (force rebuild - data lost)')) {
            Remove-AzRestTolerant -Url $url
            Write-Info "Existing table deleted (force)."
        }
        if ($PSCmdlet.ShouldProcess($plan.TableName, 'Create/Update Log Analytics table')) {
            $null = Invoke-Az -Args @('rest', '--method', 'put', '--url', $url, '--body', "@$($tmp.FullName)")
            Write-Info "Table upserted."
        }
    }
    finally { Remove-Item $tmp.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
}

# --- Step 2: Data Collection Endpoint ---------------------------------------
Write-Step "Data Collection Endpoint '$DceName'"
$dce = $null
try { $dce = Invoke-Az -Args @('monitor', 'data-collection', 'endpoint', 'show', '-g', $ResourceGroup, '-n', $DceName) } catch { }
if (-not $dce) {
    if ($PSCmdlet.ShouldProcess($DceName, 'Create Data Collection Endpoint')) {
        $dce = Invoke-Az -Args @('monitor', 'data-collection', 'endpoint', 'create',
            '-g', $ResourceGroup, '-n', $DceName, '-l', $Location, '--public-network-access', 'Enabled')
        Write-Info "DCE created."
    }
}
else { Write-Info "DCE already exists." }
$DceId = $dce.id
$DceIngestUri = $dce.logsIngestion.endpoint
Write-Info "Ingestion URI: $DceIngestUri"

# --- Step 3: Data Collection Rule -------------------------------------------
Write-Step "Data Collection Rule '$DcrName'"
$streamDeclarations = @{}
$dataFlows = [System.Collections.Generic.List[object]]::new()
foreach ($plan in $logTypePlans) {
    $streamDeclarations[$plan.StreamName] = @{ columns = $plan.StreamColumns }
    $dataFlows.Add(@{
            streams      = @($plan.StreamName)
            destinations = @('laDest')
            transformKql = $plan.TransformKql
            outputStream = "Custom-$($plan.TableName)"
        })
}
$dcrBody = @{
    location   = $Location
    properties = @{
        dataCollectionEndpointId = $DceId
        streamDeclarations       = $streamDeclarations
        destinations             = @{ logAnalytics = @(@{ workspaceResourceId = $WorkspaceId; name = 'laDest' }) }
        dataFlows                = $dataFlows.ToArray()
    }
} | ConvertTo-Json -Depth 30

# PUT straight to ARM (like the tables) for a predictable payload shape; the
# 'az monitor data-collection rule' extension's --rule-file format varies by version.
$DcrUrl = "https://management.azure.com/subscriptions/$SubId/resourceGroups/$ResourceGroup/providers/Microsoft.Insights/dataCollectionRules/$DcrName`?api-version=2022-06-01"
$tmpDcr = New-TemporaryFile -WhatIf:$false
try {
    $dcrBody | Out-File $tmpDcr.FullName -Encoding utf8
    if ($Force -and $PSCmdlet.ShouldProcess($DcrName, 'DELETE existing DCR then recreate (force rebuild - new immutable id)')) {
        Remove-AzRestTolerant -Url $DcrUrl
        Write-Info "Existing DCR deleted (force)."
    }
    if ($PSCmdlet.ShouldProcess($DcrName, 'Create/Update Data Collection Rule')) {
        $dcr = Invoke-Az -Args @('rest', '--method', 'put', '--url', $DcrUrl, '--body', "@$($tmpDcr.FullName)")
        Write-Info "DCR upserted with $($logTypePlans.Count) stream(s)."
    }
    else {
        # -WhatIf path: read the existing DCR if present; tolerate greenfield (not yet created).
        try { $dcr = Invoke-Az -Args @('rest', '--method', 'get', '--url', $DcrUrl) }
        catch { $dcr = $null }
    }
}
finally { Remove-Item $tmpDcr.FullName -ErrorAction SilentlyContinue -WhatIf:$false }
$DcrId = if ($dcr) { $dcr.id } else { $null }
$DcrImmutableId = if ($dcr) { $dcr.properties.immutableId } else { '(created on apply)' }
Write-Info "DCR id        : $(if ($DcrId) { $DcrId } else { '(created on apply)' })"
Write-Info "Immutable id  : $DcrImmutableId"

# --- Step 4: RBAC for the Function App managed identity ---------------------
Write-Step "Granting 'Monitoring Metrics Publisher' to $FunctionAppName MI"
$MiPrincipal = (Invoke-Az -Args @('functionapp', 'identity', 'show', '-g', $FunctionAppResourceGroup, '-n', $FunctionAppName)).principalId
if ([string]::IsNullOrWhiteSpace($MiPrincipal)) {
    if ($PSCmdlet.ShouldProcess($FunctionAppName, 'Enable system-assigned managed identity')) {
        $MiPrincipal = (Invoke-Az -Args @('functionapp', 'identity', 'assign', '-g', $FunctionAppResourceGroup, '-n', $FunctionAppName)).principalId
        Write-Info "Managed identity enabled."
    }
}
Write-Info "MI principalId: $(if ($MiPrincipal) { $MiPrincipal } else { '(identity enabled on apply)' })"

if (-not $DcrId -or [string]::IsNullOrWhiteSpace($MiPrincipal)) {
    # -WhatIf greenfield: the DCR and/or identity don't exist yet, so there is
    # no scope to query. Report the intended assignment instead.
    $null = $PSCmdlet.ShouldProcess($DcrName, "Assign Monitoring Metrics Publisher to the Function App identity")
}
else {
    $existing = Invoke-Az -Args @('role', 'assignment', 'list', '--assignee', $MiPrincipal,
        '--scope', $DcrId, '--role', 'Monitoring Metrics Publisher')
    if ($existing) {
        Write-Info "Role assignment already present."
    }
    elseif ($PSCmdlet.ShouldProcess($DcrName, "Assign Monitoring Metrics Publisher to $MiPrincipal")) {
        $null = Invoke-Az -Args @('role', 'assignment', 'create', '--assignee', $MiPrincipal,
            '--role', 'Monitoring Metrics Publisher', '--scope', $DcrId)
        Write-Info "Role assigned (allow a few minutes to propagate)."
    }
}

# --- Step 5: Function App settings ------------------------------------------
Write-Step "Setting Function App configuration"
if ($PSCmdlet.ShouldProcess($FunctionAppName, 'Set app settings')) {
    $null = Invoke-Az -Args @('functionapp', 'config', 'appsettings', 'set',
        '-g', $FunctionAppResourceGroup, '-n', $FunctionAppName, '--settings',
        "DataCollectionEndpoint=$DceIngestUri",
        "$ImmutableIdAppSetting=$DcrImmutableId",
        "DcrStreamNamePrefix=$StreamNamePrefix")
    Write-Info "App settings updated."
}

Write-Host ""
Write-Host "Deployment complete." -ForegroundColor Green
Write-Host "  DataCollectionEndpoint   = $(if ($DceIngestUri) { $DceIngestUri } else { '(created on apply)' })"
Write-Host "  $ImmutableIdAppSetting = $DcrImmutableId"
Write-Host "  DcrStreamNamePrefix      = $StreamNamePrefix"
Write-Host "  Streams                  = $(( $logTypePlans.StreamName ) -join ', ')"
Write-Host ""
Write-Host "Verify in the workspace (data appears within ~1-5 min):" -ForegroundColor Yellow
foreach ($plan in $logTypePlans) { Write-Host "  $($plan.TableName) | sort by TimeGenerated desc | take 20" }
