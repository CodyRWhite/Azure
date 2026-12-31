<#
.SYNOPSIS
    Deploy (create or update) the Azure Monitor Workbooks in this folder into Azure,
    bound to a Log Analytics workspace. Manifest-driven so a re-run UPDATES the same
    workbook resources in place instead of creating duplicates.

.DESCRIPTION
    Each workbook lives as workbooks/<folder>/workbook.json. workbooks.manifest.json
    maps each <folder> to one Microsoft.Insights/workbooks resource (its GUID resource
    name, resource group and gallery display name). This script reads each workbook.json
    and PUTs it to that exact resource: the first run creates it, later runs push edits
    to the same workbook.

    CONFIGURATION: every value to change is in workbooks.manifest.json (subscriptionId,
    defaultSourceId and each resourceGroup). The script stops before any Azure call while
    one of them still holds a placeholder. The placeholder workspace resource ID inside
    each workbook.json is replaced with the workbook's sourceId in the published copy;
    the file on disk is not changed.

    Idempotent: same manifest GUID -> update in place. No Az.* modules - uses 'az rest'
    with your az login.

    PREREQUISITES
      - Azure CLI installed and 'az login' completed with an account that has
        Workbook Contributor (or Contributor) on the target resource group(s).

    Onboard a NEW workbook: add an entry to workbooks.manifest.json with a fresh GUID
    (e.g. [guid]::NewGuid()) and a display name; the first deploy creates it.

    Add -WhatIf to preview without publishing.

.PARAMETER ManifestPath
    Path to the workbook manifest. Defaults to workbooks.manifest.json beside this script.

.PARAMETER WorkbooksRoot
    Folder holding <folder>/workbook.json. Defaults to the parent folder.

.PARAMETER Name
    Optional. Deploy only entries whose folder or displayName matches (wildcards ok),
    e.g. -Name 'Software*'. Omit to deploy every workbook in the manifest.

.PARAMETER Location
    Azure region for the workbook resources. Defaults to the sourceId workspace's region.

.EXAMPLE
    ./Deploy-Workbooks.ps1 -WhatIf

.EXAMPLE
    ./Deploy-Workbooks.ps1 -Name 'Device Reporting & Coverage'
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter()] [string] $ManifestPath = (Join-Path $PSScriptRoot 'workbooks.manifest.json'),
    [Parameter()] [string] $WorkbooksRoot = (Join-Path $PSScriptRoot '..'),
    [Parameter()] [string] $Name,
    [Parameter()] [string] $Location
)

$ErrorActionPreference = 'Stop'
$ApiVersion = '2023-06-01'   # Microsoft.Insights/workbooks

# Workspace resource ID shipped in every workbook.json. Do not edit: it is the text that is
# replaced with the real workspace when a workbook is published.
$PlaceholderWorkspaceId = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-your-monitoring/providers/Microsoft.OperationalInsights/workspaces/your-log-analytics-workspace'

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" -ForegroundColor DarkGray }

function Get-ManifestPlaceholder {
    # Returns one line per manifest value that is still a shipped placeholder.
    param([Parameter(Mandatory)][object]$Manifest)
    $pattern = '00000000-0000-0000-0000-|rg-your-|your-log-analytics-workspace'
    $values = [ordered]@{ subscriptionId = $Manifest.subscriptionId; defaultSourceId = $Manifest.defaultSourceId }
    foreach ($workbook in $Manifest.workbooks) {
        foreach ($property in 'guid', 'resourceGroup', 'sourceId') { $values["$($workbook.folder).$property"] = $workbook.$property }
    }
    foreach ($key in $values.Keys) {
        if ([string]$values[$key] -match $pattern) { "$key = $($values[$key])" }
    }
}

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$AzArgs, [switch]$Raw)
    $errFile = New-TemporaryFile -WhatIf:$false
    try {
        $stdout = & az @AzArgs 2>$errFile.FullName
        if ($LASTEXITCODE -ne 0) {
            throw "az $($AzArgs -join ' ') failed (exit $LASTEXITCODE):`n$(Get-Content $errFile.FullName -Raw)"
        }
        $joined = ($stdout -join "`n")
        if ($Raw) { return $joined }
        if ([string]::IsNullOrWhiteSpace($joined)) { return $null }
        return $joined | ConvertFrom-Json
    }
    finally { Remove-Item $errFile.FullName -Force -ErrorAction SilentlyContinue -WhatIf:$false }
}

# --- Load manifest ----------------------------------------------------------
if (-not (Test-Path $ManifestPath)) { throw "Manifest not found: $ManifestPath" }
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
$SubId = $manifest.subscriptionId
$DefaultSourceId = $manifest.defaultSourceId
if (-not $SubId -or -not $DefaultSourceId) { throw "Manifest must define 'subscriptionId' and 'defaultSourceId'." }

# --- Stop while a placeholder remains (before any Azure call) ---------------
$placeholders = @(Get-ManifestPlaceholder -Manifest $manifest)
if ($placeholders.Count -gt 0) {
    throw "Placeholder values remain in ${ManifestPath}. Set them before deploying; nothing was contacted or changed:`n  $($placeholders -join "`n  ")"
}

# --- Validate az + login ----------------------------------------------------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw "Azure CLI ('az') not found on PATH. Install it and run 'az login'." }
try { $null = Invoke-Az -AzArgs @('account', 'show') } catch { throw "Not logged in to Azure CLI. Run 'az login' first." }

# The portal's workspace Workbooks gallery filters by 'category'. Default to one
# value ('workbook') so a deploy never moves a workbook into a different gallery
# bucket and makes it appear "missing". Override per-entry with an entry 'category'.
$DefaultCategory = if ($manifest.defaultCategory) { $manifest.defaultCategory } else { 'workbook' }
$WorkbooksRoot = (Resolve-Path $WorkbooksRoot).Path

$entries = $manifest.workbooks
if ($Name) { $entries = $entries | Where-Object { $_.folder -like $Name -or $_.displayName -like $Name } }
if (-not $entries) { throw "No manifest entries$(if ($Name) { " matching -Name '$Name'" })." }

# Default workbook-resource region to the source workspace's region.
if ([string]::IsNullOrWhiteSpace($Location)) {
    Write-Step "Resolving workspace region"
    $Location = (Invoke-Az -AzArgs @('resource', 'show', '--ids', $DefaultSourceId, '--query', 'location', '-o', 'tsv') -Raw).Trim()
    Write-Info "Location: $Location"
}

Write-Step "Subscription $SubId | $($entries.Count) workbook(s)"
$results = [System.Collections.Generic.List[object]]::new()

foreach ($e in $entries) {
    foreach ($req in 'folder', 'guid', 'resourceGroup', 'displayName') {
        if (-not $e.$req) { throw "Manifest entry is missing '$req': $($e | ConvertTo-Json -Compress)" }
    }
    $file = Join-Path $WorkbooksRoot (Join-Path $e.folder 'workbook.json')
    if (-not (Test-Path $file)) { Write-Warning "Skipping '$($e.folder)' - file not found: $file"; continue }

    $serialized = Get-Content -LiteralPath $file -Raw
    try { $null = $serialized | ConvertFrom-Json } catch { Write-Warning "Skipping '$($e.folder)' - workbook.json is not valid JSON: $($_.Exception.Message)"; continue }

    $sourceId = if ($e.sourceId) { $e.sourceId } else { $DefaultSourceId }
    $serialized = $serialized.Replace($PlaceholderWorkspaceId, $sourceId)
    $resourceId = "/subscriptions/$SubId/resourceGroups/$($e.resourceGroup)/providers/Microsoft.Insights/workbooks/$($e.guid)"
    $url = "https://management.azure.com$resourceId`?api-version=$ApiVersion"

    # Fetch the existing resource (if any) so we DON'T clobber gallery-affecting metadata.
    $existing = $null
    try { $existing = Invoke-Az -AzArgs @('rest', '--method', 'get', '--url', $url) } catch { $existing = $null }

    # category: explicit entry value wins; else the manifest default ('workbook'); else
    # whatever the live resource already has. Never silently flip it on update.
    $category = if ($e.category) { $e.category } elseif ($DefaultCategory) { $DefaultCategory } elseif ($existing.properties.category) { $existing.properties.category } else { 'workbook' }
    # location can't change on an existing resource - reuse the live one.
    $wbLocation = if ($existing.location) { $existing.location } else { $Location }

    $body = @{
        location   = $wbLocation
        kind       = 'shared'
        properties = @{
            displayName    = $e.displayName
            serializedData = $serialized
            category       = $category
            sourceId       = $sourceId
            version        = 'Notebook/1.0'
        }
    } | ConvertTo-Json -Depth 50

    Write-Step "'$($e.displayName)'  <- $($e.folder)  ($($e.guid))"
    if ($PSCmdlet.ShouldProcess($e.displayName, "PUT Microsoft.Insights/workbooks (update in place)")) {
        $tmp = New-TemporaryFile -WhatIf:$false
        try {
            Set-Content -LiteralPath $tmp -Value $body -Encoding utf8 -WhatIf:$false
            $null = Invoke-Az -AzArgs @('rest', '--method', 'put', '--url', $url, '--body', "@$($tmp.FullName)")
            Write-Info "Published ($([math]::Round($serialized.Length / 1KB, 0)) KB)."
            $results.Add([pscustomobject]@{ Workbook = $e.displayName; Status = 'Deployed'; Guid = $e.guid }) | Out-Null
        }
        finally { Remove-Item $tmp.FullName -Force -ErrorAction SilentlyContinue -WhatIf:$false }
    }
    else {
        Write-Info "[WhatIf] would PUT $resourceId"
        $results.Add([pscustomobject]@{ Workbook = $e.displayName; Status = 'WhatIf'; Guid = $e.guid }) | Out-Null
    }
}

Write-Step "Done."
$results | Format-Table -AutoSize | Out-String | Write-Host
Write-Info "Open: portal.azure.com -> Monitor -> Workbooks (or the workspace's Workbooks blade)."
