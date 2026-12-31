<#
.SYNOPSIS
    Builds the facts store from an archive that already exists.

.DESCRIPTION
    For an archive whose facts store was lost. The runbook builds its indexes from the store, so it
    refuses to run when year folders exist without one: every earlier year would silently disappear
    from the indexes.

    This reads the published reports themselves and writes the store they imply. Figures are
    taken from each report rather than recomputed, so the store agrees with what was published
    even where a late ticket edit would now produce a different number.

    Run once, then upload the result as data\facts.json in the archive folder. A new archive does
    not need this: the first run creates the store.

    Reports of a period still in progress are recorded as finished ones. Run the runbook with Force
    once after that period closes.

.PARAMETER ArchiveRoot
    The existing archive (the StyledFolder of the library), as a local path.

.PARAMETER OutputPath
    Where to write facts.json.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ArchiveRoot,
    [string]$OutputPath
)

$ErrorActionPreference = "Stop"

$moduleRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $moduleRoot "HelpdeskReporting.psd1") -Force
if (-not $OutputPath) { $OutputPath = Join-Path $PSScriptRoot "facts.json" }

if (-not (Test-Path -LiteralPath $ArchiveRoot)) { throw "Archive not found at $ArchiveRoot" }

$monthNames = [System.Globalization.CultureInfo]::InvariantCulture.DateTimeFormat.MonthNames
$facts = [System.Collections.Generic.List[object]]::new()

foreach ($yearFolder in (Get-ChildItem -LiteralPath $ArchiveRoot -Directory | Where-Object { $_.Name -match '^FY\d{4}$' } | Sort-Object Name)) {
    $folder = $yearFolder.Name
    $year = [int]($folder -replace '\D', '')

    foreach ($file in (Get-ChildItem -LiteralPath $yearFolder.FullName -Filter "*.html" -File | Sort-Object Name)) {
        if ($file.Name -eq "index.html" -or $file.Name -like "Year *.html") { continue }

        # The file name carries the period, and it is the same name the runbook will generate,
        # so parsing it here is what keeps a regenerated period replacing the right entry
        # rather than sitting alongside it.
        $kind = $null; $label = $null; $name = $null; $sort = 0
        if ($file.Name -match '^Annual FY(?<y>\d{4})\.html$') {
            $kind = "Annual"; $label = $folder; $name = $folder; $sort = 0
        }
        elseif ($file.Name -match '^FY(?<y>\d{4}) Q(?<q>[1-4])\.html$') {
            $kind = "Quarterly"; $label = "Q$($Matches.q)"; $name = "FY$($Matches.y) Q$($Matches.q)"; $sort = [int]$Matches.q
        }
        elseif ($file.Name -match '^(?<y>\d{4})-(?<m>\d{2}) (?<mon>\w+)\.html$') {
            # Sort is the position within the FISCAL year, not the calendar month.
            $kind = "Monthly"
            $label = "$($Matches.mon) $($Matches.y)"
            $name = "$($Matches.mon) $($Matches.y)"
            $sort = (& (Get-Module HelpdeskReporting) { param($D) (Get-HelpdeskFiscalPeriod -Date $D -StartMonth (Get-HelpdeskFiscalStartMonth)).FiscalMonth } ([datetime]"$($Matches.y)-$($Matches.m)-01"))
        }
        else {
            Write-Warning "skipping $($file.Name): the name does not match any known period pattern"
            continue
        }

        $html = [System.IO.File]::ReadAllText($file.FullName)
        $fact = & (Get-Module HelpdeskReporting) { param($Html) Get-HelpdeskPanelFact -Html $Html } $html

        $facts.Add([pscustomobject]@{
            Kind        = $kind
            Year        = $year
            Folder      = $folder
            Name        = $name
            Label       = $label
            File        = $file.Name
            Sort        = $sort
            Period      = $fact.Period
            Tickets     = $fact.Tickets
            Sla         = $fact.Sla
            Resolve     = $fact.Resolve
            Open        = $fact.Open
            People      = $fact.People
            PublishedOn = $file.LastWriteTime.ToString("yyyy-MM-dd")
        })
    }
}

$store = @{
    generated = (Get-Date).ToString("o")
    note      = "Backfilled from the published archive by tools\Initialize-HelpdeskFactsStore.ps1. Figures are as published, not recomputed."
    periods   = $facts.ToArray()
}
[System.IO.File]::WriteAllText($OutputPath, ($store | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))

"read {0} reports from {1}" -f $facts.Count, $ArchiveRoot
foreach ($group in ($facts | Group-Object Year | Sort-Object Name)) {
    $kinds = @($group.Group | Group-Object Kind | ForEach-Object { "$($_.Count) $($_.Name.ToLower())" }) -join ", "
    "  {0}  {1}" -f $group.Name, $kinds
}

$missing = @($facts | Where-Object { -not $_.Tickets })
if ($missing.Count) {
    "`n{0} report(s) yielded no headline figures:" -f $missing.Count
    $missing | ForEach-Object { "  $($_.Year)\$($_.File)" }
}
else { "`nevery report yielded headline figures" }

"`nwritten: {0} ({1:N0} KB)" -f $OutputPath, ((Get-Item -LiteralPath $OutputPath).Length / 1KB)
