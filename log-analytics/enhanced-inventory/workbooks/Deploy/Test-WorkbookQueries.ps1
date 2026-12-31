<#
.SYNOPSIS
    Run every KQL query in a workbook against the live workspace and report which panels fail.

.DESCRIPTION
    Workbook panels fail SILENTLY in the portal - a broken query renders as an empty or errored
    tile that is easy to scroll past while reviewing a dashboard. Typical KQL mistakes this
    catches, none of which look broken in the portal:

      * KQL has NO '<' operator for strings - use strcmp(a, b) < 0.
      * mv-expand CONSUMES its source column, so expanding the same array twice (to build
        pairs) needs 'extend Copy = Arr' first.
      * KQL floor() is floor(value, roundTo) - the single-argument floor of most other
        languages is a semantic error.

    Parameters are resolved the way the workbook resolves them: a parameter with a static
    value uses it; a query-backed parameter (a dropdown) has its query run and the first
    row's 'value' column taken, which is what the workbook auto-selects. Parameters declared
    inside a tab group are picked up as well as the global pill row.

    GOTCHA when editing this script: the az CLI on Windows truncates an argument at its first
    newline, so multi-line KQL must be flattened before it is passed (done below). Without
    that every query "fails" identically and the run is meaningless.

    CONFIGURATION: pass -WorkspaceId (the workspace CUSTOMER ID, a GUID, not its resource ID)
    or set its default below. The script stops before any Azure call while it is a placeholder.
    Needs PowerShell 7, the Azure CLI, 'az login' and Log Analytics Reader on the workspace.

.EXAMPLE
    ./Test-WorkbookQueries.ps1 -WorkspaceId '<workspace customer ID>'

.EXAMPLE
    ./Test-WorkbookQueries.ps1 -WorkspaceId '<workspace customer ID>' -WorkbookPath '..\software-inventory\workbook.json'
#>
param(
    [string]$WorkbookPath = (Join-Path $PSScriptRoot '..\device-inventory\workbook.json'),
    [string]$WorkspaceId  = "00000000-0000-0000-0000-000000000000",   # CHANGE THIS: workspace customer ID
    [hashtable]$ParameterOverrides = @{}
)

$ErrorActionPreference = 'Stop'

function Test-PlaceholderWorkspaceId {
    # True while the workspace customer ID is not a real GUID.
    param([string]$Value)
    $parsed = [guid]::Empty
    return (-not [guid]::TryParse($Value, [ref]$parsed)) -or $Value -like '00000000-0000-0000-0000-*'
}

if (Test-PlaceholderWorkspaceId -Value $WorkspaceId) {
    throw "WorkspaceId is still a placeholder ('$WorkspaceId'). Pass -WorkspaceId with your workspace customer ID; nothing was contacted."
}

$wb = Get-Content $WorkbookPath -Raw | ConvertFrom-Json -Depth 40

function Invoke-Kql {
    param([string]$Query, [string]$Workspace = $WorkspaceId)
    # Two Windows limits bite here, and both look like a broken panel if you do not handle them:
    #   * the az CLI truncates an argument at its first newline, so the query is flattened; and
    #   * a command line over ~8191 characters is rejected outright ("The command line is too
    #     long"), which a workbook using a large shared-KQL prelude parameter will exceed.
    # Passing the query as a file with az's @file syntax sidesteps the length limit entirely.
    $flat = ($Query -replace "`r`n", ' ') -replace "`n", ' '
    $queryFile = Join-Path ([System.IO.Path]::GetTempPath()) ("wbq-" + [guid]::NewGuid().ToString('N') + '.kql')
    try {
        [System.IO.File]::WriteAllText($queryFile, $flat, (New-Object System.Text.UTF8Encoding $false))
        $raw = (az monitor log-analytics query -w $Workspace --analytics-query "@$queryFile" -o json 2>&1 | Out-String)
    }
    finally { Remove-Item $queryFile -ErrorAction SilentlyContinue }
    $i = $raw.IndexOf('[')
    if ($i -lt 0 -or $raw -match 'ERROR:') {
        $msg = ($raw -split "`n" | Where-Object { $_ -match 'Message|Semantic|SyntaxError|ERROR:' } | Select-Object -First 2) -join ' / '
        if (-not $msg) { $msg = ($raw -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) }
        return @{ Ok = $false; Error = ($msg -replace '^\s+', '') }
    }
    try { return @{ Ok = $true; Rows = @($raw.Substring($i) | ConvertFrom-Json) } }
    catch { return @{ Ok = $false; Error = 'unparseable response: ' + $raw.Substring($i, [Math]::Min(200, $raw.Length - $i)) } }
}

# ---- collect every parameter, including ones declared inside a tab group ----
$paramItems = [System.Collections.Generic.List[object]]::new()
function FindParams($node) {
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        if ($node.type -eq 9 -and $node.content.parameters) { foreach ($p in $node.content.parameters) { $paramItems.Add($p) } }
        foreach ($pr in $node.PSObject.Properties) { FindParams $pr.Value }
    }
    elseif ($node -is [System.Object[]]) { foreach ($x in $node) { FindParams $x } }
}
FindParams $wb

$paramValues = @{}
foreach ($p in $paramItems) {
    if ($ParameterOverrides.ContainsKey($p.name)) { $paramValues[$p.name] = $ParameterOverrides[$p.name]; continue }
    if ($p.value -is [string]) { $paramValues[$p.name] = $p.value; continue }
    if ($p.query) {
        # A dropdown: the workbook auto-selects the first row. Do the same.
        $r = Invoke-Kql $p.query
        if ($r.Ok -and $r.Rows.Count -gt 0 -and $r.Rows[0].PSObject.Properties.Name -contains 'value') {
            $paramValues[$p.name] = [string]$r.Rows[0].value
            continue
        }
        Write-Host "  WARN parameter '$($p.name)' query returned nothing; using empty string" -ForegroundColor Yellow
    }
    $paramValues[$p.name] = ''
}
# A type-5 (resource) parameter holds a workspace RESOURCE ID. Panels reference it only from
# crossComponentResources, so the token itself is blanked in query text - but the resource id is
# kept here so each panel can be validated against the workspace it actually targets. Without
# this, a workbook that spans two workspaces reports every cross-workspace panel as a failure.
$workspaceResourceIds = @{}
foreach ($p in $paramItems) {
    # The shipped placeholder workspace is skipped, so those panels run against -WorkspaceId.
    if ($p.type -eq 5 -and $p.value -is [string] -and $p.value -like '/subscriptions/*/workspaces/*' -and $p.value -notlike '/subscriptions/00000000-0000-0000-0000-*') {
        $workspaceResourceIds[$p.name] = $p.value
        $paramValues[$p.name] = ''
    }
}
$paramValues['Workspace'] = ''

$customerIdCache = @{}
function Resolve-Workspace {
    param([string]$Token)
    if (-not $Token) { return $WorkspaceId }
    $name = ($Token -replace '^\{', '') -replace '\}$', ''
    if (-not $workspaceResourceIds.ContainsKey($name)) { return $WorkspaceId }
    $resourceId = $workspaceResourceIds[$name]
    if (-not $customerIdCache.ContainsKey($resourceId)) {
        $customerIdCache[$resourceId] = (az monitor log-analytics workspace show --ids $resourceId --query customerId -o tsv 2>$null | Out-String).Trim()
    }
    if ($customerIdCache[$resourceId]) { return $customerIdCache[$resourceId] }
    return $WorkspaceId
}

# Overrides for tokens that are NOT declared parameters. A time-range parameter also exposes
# sub-tokens - {TimeRange:start}, {TimeRange:end}, {TimeRange:seconds} - and a query may reference
# one directly. Those are not parameter names, so the loop above never sees them and the token
# would survive substitution and reach KQL verbatim, failing the panel for a reason that does not
# exist in the portal. Anything the caller passes that was not matched is merged in here.
foreach ($k in $ParameterOverrides.Keys) {
    if (-not $paramValues.ContainsKey($k)) { $paramValues[$k] = $ParameterOverrides[$k] }
}

# ---- a parameter value must not itself contain parameter tokens ----
# Azure Workbooks resolves {Param} in QUERY text only. A token inside a parameter's VALUE - the
# classic case being a shared-KQL prelude that carries {Policies} or {TimeRange} - is inserted
# verbatim and reaches KQL as a literal brace. Every panel using it then fails in the portal
# while looking perfectly fine here. Flag it before running anything.
$nested = @()
foreach ($p in $paramItems) {
    if ($p.value -isnot [string]) { continue }
    foreach ($m in [regex]::Matches($p.value, '\{[A-Za-z][A-Za-z0-9_:]*\}')) {
        if ($paramValues.ContainsKey($m.Value.Trim('{', '}'))) { $nested += "$($p.name) -> $($m.Value)" }
    }
}
if ($nested.Count -gt 0) {
    Write-Host "  NESTED PARAMETER TOKENS - these will NOT resolve in the portal:" -ForegroundColor Red
    foreach ($n in ($nested | Select-Object -Unique)) { Write-Host "    $n" -ForegroundColor Red }
    Write-Host "  Move the clause out of the parameter and append it to each panel query.`
" -ForegroundColor Red
}

# ---- collect every panel query, tagged with its tab ----
$panels = [System.Collections.Generic.List[object]]::new()
function Walk($node, $tab) {
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        if ($node.conditionalVisibility.parameterName -eq 'SelectedTab') { $tab = $node.conditionalVisibility.value }
        # Skip parameter items - their queries were already run above.
        if ($node.type -ne 9 -and $node.PSObject.Properties.Name -contains 'query' -and $node.query) {
            $ccr = $null
            if ($node.PSObject.Properties.Name -contains 'crossComponentResources' -and $node.crossComponentResources) {
                $ccr = [string]$node.crossComponentResources[0]
            }
            $panels.Add([pscustomobject]@{ Tab = $tab; Title = $node.title; Query = $node.query; Workspace = $ccr })
        }
        foreach ($pr in $node.PSObject.Properties) { Walk $pr.Value $tab }
    }
    elseif ($node -is [System.Object[]]) { foreach ($x in $node) { Walk $x $tab } }
}
Walk $wb '(global)'

"Testing $($panels.Count) panel queries against workspace $WorkspaceId"
"Parameters: $((($paramValues.GetEnumerator() | Where-Object { $_.Value } | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '))`n"

$fail = 0
foreach ($p in $panels) {
    $q = $p.Query
    # ONE pass, deliberately. The portal substitutes each parameter's value verbatim and does
    # NOT then resolve tokens inside that value, so substituting repeatedly here would resolve
    # a nested token the portal leaves as a literal '{' - reporting a panel OK that fails in
    # the portal with "Query could not be parsed at '{'". The nested-token scan below catches
    # that case up front instead.
    foreach ($k in $paramValues.Keys) { $q = $q.Replace("{$k}", $paramValues[$k]) }
    $ws = Resolve-Workspace $p.Workspace
    $r = Invoke-Kql $q $ws
    if ($r.Ok) { "  OK   [{0,-9}] {1,-62} {2} row(s)" -f $p.Tab, $p.Title, $r.Rows.Count }
    else {
        $fail++
        "  FAIL [{0,-9}] {1}" -f $p.Tab, $p.Title
        "         $($r.Error)"
    }
}
"`n$fail of $($panels.Count) panel queries failed."
if ($fail -gt 0) { exit 1 }
