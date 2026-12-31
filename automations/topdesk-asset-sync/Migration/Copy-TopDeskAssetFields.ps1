<#
.SYNOPSIS
    Phase 2 of a template migration: copies the manually-maintained "Financial"
    fields from each renamed "<serial>-OLD" asset onto the newly created asset.

.DESCRIPTION
    Run AFTER Rename-TopDeskDuplicateAssets.ps1 -Execute and AFTER Sync-HelpdeskAssets has run
    again to create the assets on the correct template.

    The Financial fieldset - asset-tag, purchase-order, purchase-date, purchase-price,
    warranty-date, warranty-type, site - exists nowhere except TopDesk. It is not in Intune, not
    in Log Analytics, and not reproducible from any automated source: somebody typed it in. So it
    has to be carried across by hand, from the values captured in the phase 1 manifest.

    Two of those fields are suggestFields whose stored value is a GUID referencing a TopDesk
    dataset (warranty-type, site), not display text. They are copied verbatim as GUIDs, which is
    exactly what the API expects.

    By default the script only fills fields that are EMPTY on the destination asset, so anything
    already populated - by the sync or by a person - is never trampled. Use -Overwrite to force.

.PARAMETER Manifest
    The topdesk-migration-manifest.json written by Rename-TopDeskDuplicateAssets.ps1.

.PARAMETER ConfigPath
    The filled-in configuration file. Defaults to Deployment\sync-config.json.

.PARAMETER Execute
    Apply the changes. Without it the script reports the exact per-field plan and changes nothing.

.PARAMETER Overwrite
    Replace values that are already present on the destination asset. Off by default.

.PARAMETER Fields
    Restrict the copy to specific field names. Defaults to the whole Financial fieldset.

.EXAMPLE
    .\Copy-TopDeskAssetFields.ps1 -Manifest .\topdesk-migration-manifest.json
    Dry run: shows every field it would set, per asset.

.EXAMPLE
    .\Copy-TopDeskAssetFields.ps1 -Manifest .\topdesk-migration-manifest.json -Execute
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $Manifest,
    [string[]] $Fields,
    [string]   $ConfigPath = (Join-Path $PSScriptRoot "..\Deployment\sync-config.json"),
    [switch]   $Execute,
    [switch]   $Overwrite,
    [int]      $Limit = 0
)

. "$PSScriptRoot\TopDeskCommon.ps1"
Connect-TopDesk -ConfigPath $ConfigPath

if (-not (Test-Path $Manifest)) { throw "Manifest not found: $Manifest" }
$migration = Get-Content -Path $Manifest -Raw | ConvertFrom-Json
if (-not $Fields) { $Fields = $script:TdFinancialFields }

$renamed = @($migration.Results | Where-Object { $_.Status -eq "renamed" })
Write-Host "Manifest generated : $($migration.GeneratedUtc)"
Write-Host "Assets renamed in phase 1: $($renamed.Count)"
Write-Host "Fields to copy     : $($Fields -join ', ')"
if (-not $renamed.Count) { Write-Host "Nothing to copy - phase 1 recorded no successful renames."; return }

$blockerBySerial = @{}
foreach ($blocker in $migration.Blockers) { $blockerBySerial[[string]$blocker.Serial] = $blocker }

$queue = if ($Limit -gt 0) { @($renamed | Select-Object -First $Limit) } else { $renamed }
$plans = [System.Collections.Generic.List[object]]::new()

foreach ($entry in $queue) {
    $serial = [string]$entry.Serial
    $source = $blockerBySerial[$serial]
    if (-not $source) { Write-Warning "  $serial : no captured values in the manifest, skipped."; continue }

    # The destination is whatever now holds the freed Asset ID - created by the sync.
    $row = Get-TdAssetByName -Name $serial
    if (-not $row) {
        Write-Warning "  $serial : no asset holds this Asset ID yet. Re-run Sync-HelpdeskAssets before phase 2."
        continue
    }
    $destination = Get-TdAsset -Unid $row.id
    $destinationTemplate = [string]$destination.metadata.templateName

    if ([string]$destination.data.unid -eq [string]$source.Unid) {
        Write-Warning "  $serial : still resolves to the ORIGINAL asset - the rename did not take effect. Skipped."
        continue
    }

    $toSet   = @{}
    $skipped = [System.Collections.Generic.List[string]]::new()
    foreach ($field in $Fields) {
        $sourceValue = ConvertTo-TdFieldValue $source.$field
        if ([string]::IsNullOrWhiteSpace($sourceValue)) { continue }

        $currentValue = ConvertTo-TdFieldValue $destination.data.$field
        if (-not [string]::IsNullOrWhiteSpace($currentValue) -and -not $Overwrite) {
            if ($currentValue -ne $sourceValue) { $skipped.Add("$field (has '$currentValue', source '$sourceValue')") }
            continue
        }
        if ($currentValue -eq $sourceValue) { continue }
        $toSet[$field] = $sourceValue
    }

    $plans.Add([pscustomobject]@{
        Serial      = $serial
        DeviceName  = [string]$source.DeviceName
        SourceUnid  = [string]$source.Unid
        TargetUnid  = [string]$destination.data.unid
        TargetTempl = $destinationTemplate
        TargetTypeId = [string]$destination.data.type_id
        Fields      = $toSet
        Skipped     = $skipped
    })
}

Write-Host ""
Write-Host ("Plan for {0} asset(s){1}:" -f $plans.Count, $(if ($Execute) { "" } else { " -- DRY RUN" }))
foreach ($plan in $plans) {
    if (-not $plan.Fields.Count) {
        Write-Host ("  {0,-16} {1,-20} nothing to copy" -f $plan.Serial, $plan.DeviceName)
    }
    else {
        Write-Host ("  {0,-16} {1,-20} [{2}] set: {3}" -f $plan.Serial, $plan.DeviceName, $plan.TargetTempl,
            (($plan.Fields.Keys | Sort-Object) -join ", "))
        foreach ($key in ($plan.Fields.Keys | Sort-Object)) {
            Write-Host ("      {0,-16} = '{1}'" -f $key, $plan.Fields[$key])
        }
    }
    foreach ($note in $plan.Skipped) { Write-Host ("      (kept existing) $note") }
}

if (-not $Execute) {
    Write-Host ""
    Write-Host "Dry run only. Re-run with -Execute to apply (add -Overwrite to replace existing values)."
    return
}

Write-Host ""
$applied = 0; $failed = 0
foreach ($plan in $plans) {
    if (-not $plan.Fields.Count) { continue }
    # Set-TdAssetField re-reads the asset to pick up its current @etag and template.
    $response = Set-TdAssetField -Unid $plan.TargetUnid `
        -Fields $plan.Fields -Description "copy Financial fields onto '$($plan.Serial)'" -Confirm:$false

    if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
        $applied++
        Write-Host ("  [ok]     {0,-16} {1} field(s)" -f $plan.Serial, $plan.Fields.Count)
    }
    else {
        $failed++
        Write-Warning ("  {0,-16} FAILED HTTP {1}: {2}" -f $plan.Serial, $response.StatusCode, ($response.Text -replace '\s+', ' '))
    }
}
Write-Host ""
Write-Host "Applied: $applied   Failed: $failed"
