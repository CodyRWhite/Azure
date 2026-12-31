<#
.SYNOPSIS
    Phase 1 of a template migration: frees Asset IDs held by assets sitting on
    the wrong TopDesk template, by renaming them to "<serial>-OLD".

.DESCRIPTION
    Background. TopDesk's Asset ID ("name") is unique across every template AND across archived
    assets, and TopDesk does not support moving an asset between templates - the API answers a
    template change with "The asset to be updated has a different template than the one specified
    in 'type_id' body param", and the UI offers no equivalent. So an asset created under the wrong
    template can only be replaced, never converted.

    A typical case: laptops were first registered as desktops, on the Workstation template. The
    wrong asset, even when archived, keeps the Asset ID and blocks the correct one.

    This script renames those blocking assets so the next sync can create them correctly. It
    does NOT delete anything: the old asset keeps its serial-number field, its history and its
    manually-entered Financial values, and stays archived. Phase 2 (Copy-TopDeskAssetFields.ps1)
    copies those Financial values onto the newly created asset.

    A manifest is written for phase 2 and for rollback, with full pre-change snapshots alongside.

.PARAMETER SerialList
    File containing the Asset IDs (serial numbers) the target template SHOULD own, one per line - i.e. the
    devices the runbook classifies as laptops. Any asset holding one of these IDs on a
    template other than -TargetTemplate is a blocker.

.PARAMETER TargetTemplate
    The template the serials in -SerialList belong to. Assets already on it are left alone.

.PARAMETER ConfigPath
    The filled-in configuration file. Defaults to Deployment\sync-config.json.

.PARAMETER Execute
    Perform the renames. Without it the script reports what it would do and changes nothing.

.PARAMETER Limit
    Process at most this many blockers. Use -Limit 1 for a first cautious run.

.EXAMPLE
    .\Rename-TopDeskDuplicateAssets.ps1 -SerialList laptop-serials.txt
    Dry run: lists every blocker and the Financial data at stake.

.EXAMPLE
    .\Rename-TopDeskDuplicateAssets.ps1 -SerialList laptop-serials.txt -Limit 1 -Execute
    Renames a single blocker so the outcome can be checked in TopDesk before the full batch.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $SerialList,
    [ValidateSet("Laptop", "Workstation", "Server", "VirtualServer")][string] $TargetTemplate = "Laptop",
    [string] $ConfigPath = (Join-Path $PSScriptRoot "..\Deployment\sync-config.json"),
    [string] $Suffix     = "-OLD",
    [string] $OutputPath = ".",
    [switch] $Execute,
    [int]    $Limit = 0
)

. "$PSScriptRoot\TopDeskCommon.ps1"
Connect-TopDesk -ConfigPath $ConfigPath

$serials = @(Get-Content -Path $SerialList | ForEach-Object { $_.Trim() } | Where-Object { $_ })
Write-Host "Serials to reconcile against the '$TargetTemplate' template: $($serials.Count)"
$targetTemplateId = $script:TdTemplates[$TargetTemplate]
if (-not $targetTemplateId) { throw "templateIds.$TargetTemplate is not set in the configuration file." }

# --- Classify every serial: already correct, absent, or blocked by the wrong template ----------
$blockers = [System.Collections.Generic.List[object]]::new()
$strays   = [System.Collections.Generic.List[object]]::new()
$onTarget = 0
$absent   = 0
$snapshotDir = Join-Path $OutputPath "snapshots"

foreach ($serial in $serials) {
    $row = Get-TdAssetByName -Name $serial
    if (-not $row) {
        $absent++
        # Self-healing: a previous partial run may have renamed the blocker but failed to restore
        # its archived state, leaving an active "<serial>-OLD" cluttering the estate.
        $previous = Get-TdAssetByName -Name "$serial$Suffix"
        if ($previous -and -not $previous.archived) {
            $strays.Add([pscustomobject]@{ Name = "$serial$Suffix"; Unid = [string]$previous.id })
        }
        continue
    }

    $asset = Get-TdAsset -Unid $row.id
    $templateId = [string]$asset.data.type_id
    if ($templateId -eq $targetTemplateId) { $onTarget++; continue }

    $record = [ordered]@{
        Serial       = [string]$asset.data.name
        Unid         = [string]$asset.data.unid
        DeviceName   = [string]$asset.data.'name-1'
        Model        = [string]$asset.data.model
        TemplateId   = $templateId
        TemplateName = [string]$asset.metadata.templateName
        Archived     = [bool]$asset.data.archived
        NewName      = "$serial$Suffix"
    }
    foreach ($field in $script:TdFinancialFields) {
        $record[$field] = ConvertTo-TdFieldValue $asset.data.$field
    }
    $blockers.Add([pscustomobject]$record)

    # Full snapshot, so a rename can be reversed exactly.
    if (-not (Test-Path $snapshotDir)) { New-Item -ItemType Directory -Path $snapshotDir | Out-Null }
    $asset | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $snapshotDir "$serial.json") -Encoding utf8
}

Write-Host ""
Write-Host "Already on '$TargetTemplate' (no action) : $onTarget"
Write-Host "No asset holds the Asset ID (will create): $absent"
Write-Host "BLOCKERS on the wrong template           : $($blockers.Count)"
if (-not $blockers.Count) { Write-Host "Nothing to do."; return }

Write-Host ""
Write-Host "Blockers by template:"
$blockers | Group-Object TemplateName | ForEach-Object { Write-Host ("  {0,-16} {1}" -f $_.Name, $_.Count) }
Write-Host "Financial values phase 2 must carry across:"
foreach ($field in $script:TdFinancialFields) {
    $populated = @($blockers | Where-Object { -not [string]::IsNullOrWhiteSpace($_.$field) }).Count
    Write-Host ("  {0,-16} {1,3} / {2}" -f $field, $populated, $blockers.Count)
}

$queue = if ($Limit -gt 0) { @($blockers | Select-Object -First $Limit) } else { @($blockers) }
Write-Host ""
Write-Host ("Renaming {0} asset(s){1}" -f $queue.Count, $(if ($Execute) { "" } else { " -- DRY RUN, nothing will change" }))

$results = [System.Collections.Generic.List[object]]::new()
foreach ($blocker in $queue) {
    if (-not $Execute) {
        Write-Host ("  [dry-run] {0,-22} '{1}' -> '{2}'  ({3}{4})" -f $blocker.DeviceName, $blocker.Serial,
            $blocker.NewName, $blocker.TemplateName, $(if ($blocker.Archived) { ", archived" } else { "" }))
        $results.Add([pscustomobject]@{ Serial = $blocker.Serial; Unid = $blocker.Unid; NewName = $blocker.NewName; Status = "dry-run" })
        continue
    }

    # Set-TdAssetName handles the whole protocol: archived assets reject edits, so it unarchives,
    # renames with the asset's current @etag, and restores the archived state afterwards.
    $outcome = Set-TdAssetName -Unid $blocker.Unid -NewName $blocker.NewName -Confirm:$false

    if ($outcome.Success) {
        # Only claim success once the Asset ID is genuinely free for the sync to reuse.
        $stillTaken = Get-TdAssetByName -Name $blocker.Serial
        $status = if ($stillTaken) { "renamed-but-id-still-taken" } else { "renamed" }
        Write-Host ("  [ok]      {0,-22} '{1}' -> '{2}'  ({3}; unarchive {4}, rename {5}, re-archive {6})" -f `
            $blocker.DeviceName, $blocker.Serial, $blocker.NewName, $status,
            $outcome.Steps.Unarchive, $outcome.Steps.Rename, $outcome.Steps.Rearchive)
    }
    else {
        $status = "FAILED"
        Write-Warning ("  {0,-22} '{1}': {2} (unarchive {3}, rename {4}, re-archive {5}) {6}" -f `
            $blocker.DeviceName, $blocker.Serial, $status,
            $outcome.Steps.Unarchive, $outcome.Steps.Rename, $outcome.Steps.Rearchive, $outcome.Detail)
    }
    $results.Add([pscustomobject]@{
        Serial = $blocker.Serial; Unid = $blocker.Unid; NewName = $blocker.NewName
        Status = $status; Steps = $outcome.Steps
    })
}

# --- Tidy up any "<serial>-OLD" left active by an earlier partial run ---------------------------
if ($strays.Count) {
    Write-Host ""
    Write-Host ("{0} previously renamed asset(s) are still active and should be archived:" -f $strays.Count)
    foreach ($stray in $strays) {
        if (-not $Execute) {
            Write-Host ("  [dry-run] archive '{0}'" -f $stray.Name)
            continue
        }
        $archiveResult = Set-TdAssetArchived -Unid $stray.Unid -Archived $true -Description $stray.Name -Confirm:$false
        if ($archiveResult.StatusCode -ge 200 -and $archiveResult.StatusCode -lt 300) {
            Write-Host ("  [ok]      archived '{0}'" -f $stray.Name)
        } else {
            Write-Warning ("  archiving '{0}' failed: HTTP {1} {2}" -f $stray.Name, $archiveResult.StatusCode, ($archiveResult.Text -replace '\s+', ' '))
        }
    }
}

# --- Manifest: phase 2 input, and the rollback record ------------------------------------------
$manifestPath = Join-Path $OutputPath "topdesk-migration-manifest.json"
[pscustomobject]@{
    GeneratedUtc   = (Get-Date).ToUniversalTime().ToString("o")
    TargetTemplate = $TargetTemplate
    Suffix         = $Suffix
    Executed       = [bool]$Execute
    Blockers       = $blockers
    Results        = $results
} | ConvertTo-Json -Depth 8 | Set-Content $manifestPath -Encoding utf8

Write-Host ""
Write-Host "Manifest : $manifestPath"
Write-Host "Snapshots: $snapshotDir"
if (-not $Execute) {
    Write-Host "Dry run only. Re-run with -Execute (try -Limit 1 first) to apply."
}
else {
    Write-Host "Next: re-run Sync-HelpdeskAssets so the freed Asset IDs are created on the '$TargetTemplate' template,"
    Write-Host "      then run Copy-TopDeskAssetFields.ps1 -Manifest '$manifestPath' to carry the Financial values across."
}
