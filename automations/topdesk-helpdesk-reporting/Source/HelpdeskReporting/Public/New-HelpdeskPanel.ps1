function New-HelpdeskPanel {
    <#
    .SYNOPSIS
        Builds one Helpdesk performance panel for a date range and returns it as HTML.

    .DESCRIPTION
        The period is a parameter, so a month, a quarter and a year are the same code over
        different windows, and the definitions and exclusions cannot diverge between them.

        Measurement rules, which are the same in every period and are stated on the page:

          SLA is measured on COMPLETION, not closure. A finished ticket can wait days to be
          closed, and measuring on closure inflates the breach count.

          Hold time does not count. TOPdesk extends the target date by any time a ticket spends
          on hold, so time spent waiting on the caller is never counted against
          the Helpdesk.

          Timings are medians. A handful of long-running tickets drags an average into
          uselessness; the median says what a typical caller experienced.

          Aged stock is a position at period END across all open work, not a count drawn from
          the window. A ticket raised in March is still aged stock in August.

    .PARAMETER Tickets
        Every ticket the panel may consider: the window itself plus everything that was open at
        the end of it. Exclusions are expected to have been applied already by Get-HelpdeskTicket.

    .PARAMETER Persons
        The person register, used for the per-head denominators. Optional; the site table drops
        its per-head columns when it is absent rather than inventing a headcount.

    .PARAMETER Start
        Inclusive start of the period.

    .PARAMETER End
        EXCLUSIVE end of the period.

    .PARAMETER Name
        How the period is named on the page, such as "August 2026" or "FY2026 Q2".

    .PARAMETER CssHref
        Relative path from the report to the shared stylesheet.

    .OUTPUTS
        The complete HTML document, as a string.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Tickets,
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End,
        [Parameter(Mandatory)][string]$Name,
        [object[]]$Persons,
        [string]$CssHref = "../assets/panel.css"
    )

# The body below is deliberately left at column zero. It contains a here-string whose closing
# "@ must start at the beginning of a line, so indenting the body to match the function would
# break it.

$basis  = @($Tickets)
$period = @($basis | Where-Object { $_.Created -ge $Start -and $_.Created -lt $End })
if (-not $period.Count) { throw "no tickets between $Start and $End" }

function Get-Median {
    param([double[]]$Values)
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    # Wrapped in @(): a single-value set comes back from the pipeline as a bare double, and
    # asking a bare double for .Count is an error under Set-StrictMode.
    $sorted = @($Values | Sort-Object)
    $middle = [int][Math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2) { return $sorted[$middle] }
    return ($sorted[$middle - 1] + $sorted[$middle]) / 2
}
function Show-Hours {
    param($Hours)
    if ($null -eq $Hours) { return "n/a" }
    if ($Hours -lt 1)  { return "{0:N0} min" -f ($Hours * 60) }
    if ($Hours -lt 48) { return "{0:N1} h" -f $Hours }
    return "{0:N1} days" -f ($Hours / 24)
}
function Show-Pct { param($Value) if ($null -eq $Value) { "n/a" } else { "{0:P0}" -f $Value } }
function Esc { param($Text) [System.Net.WebUtility]::HtmlEncode([string]$Text) }
function Or-Default { param($Value, [string]$Fallback) if ([string]::IsNullOrWhiteSpace([string]$Value)) { $Fallback } else { [string]$Value } }

# ---------- settings ---------------------------------------------------------------------------
$organizationEsc = Esc (Get-HelpdeskOption -Name "OrganizationName" -Default "Service Desk")
$hostEsc         = Esc (Get-HelpdeskOption -Name "TopDeskHost" -Default "TOPdesk")
$exclusionEsc    = Esc (Get-HelpdeskExclusionSummary)
$hasCallerFilter = @(Get-HelpdeskOption -Name "ExcludedCallers" | Where-Object { $_ }).Count -gt 0
# The planned number of incidents open more than a month. Shown as the plan, and the variance is
# measured against it.
$agedPlan        = [int](Get-HelpdeskOption -Name "AgedIncidentPlan" -Default 10)
# One category of specialist work that would distort the general figures. Empty for none; the
# "excluding" tables are then left out and the requestor table covers everything.
$specialist      = [string](Get-HelpdeskOption -Name "SpecialistCategory" -Default "")
$specialistEsc   = Esc $specialist

$showNames       = Test-HelpdeskShowPersonName

# ---------- headline ---------------------------------------------------------------------------
$resolved   = @($period | Where-Object { $_.Resolved })
$respHours  = @($period   | Where-Object { $null -ne $_.ResponseHours -and [double]$_.ResponseHours -ge 0 } | ForEach-Object { [double]$_.ResponseHours })
$resHours   = @($resolved | Where-Object { $null -ne $_.ResolutionHours } | ForEach-Object { [double]$_.ResolutionHours })
$withTarget = @($period | Where-Object { $null -ne $_.MetTarget })
$metTarget  = @($withTarget | Where-Object { $_.MetTarget -eq $true })
$people     = @($period | Group-Object Caller).Count
$openNow    = @($period | Where-Object { -not $_.Resolved }).Count
$operators  = $period | Group-Object Operator | Sort-Object Count -Descending

$workingDays = 0
for ($day = $Start; $day -lt $End; $day = $day.AddDays(1)) { if ([int]$day.DayOfWeek -notin 0, 6) { $workingDays++ } }

$slaPct      = if ($withTarget.Count) { $metTarget.Count / $withTarget.Count } else { $null }
$medResponse = Show-Hours (Get-Median $respHours)
$medResolve  = Show-Hours (Get-Median $resHours)
$withinHour  = if ($respHours.Count) { @($respHours | Where-Object { $_ -le 1 }).Count / $respHours.Count } else { $null }
$sameDay     = if ($resHours.Count) { @($resHours | Where-Object { $_ -le 24 }).Count / $resHours.Count } else { $null }
$perDay      = "{0:N1}" -f ($period.Count / [Math]::Max(1, $workingDays))

# ---------- volume -----------------------------------------------------------------------------
$daily = ($End - $Start).TotalDays -le 45
# One bar for every day or month from Start up to End, also those without a ticket, so the axis has no
# gaps. End is exclusive and is today for a period in progress, so no bar stands for the future.
$counts = @{}
$keyFormat = if ($daily) { "yyyy-MM-dd" } else { "yyyy-MM" }
foreach ($ticket in $period) { $key = $ticket.Created.ToString($keyFormat); $counts[$key] = 1 + [int]$counts[$key] }
$cursor = if ($daily) { $Start.Date } else { [datetime]::new($Start.Year, $Start.Month, 1) }
$buckets = while ($cursor -lt $End) {
    [pscustomobject]@{
        Label   = if ($daily) { $cursor.Day } else { $cursor.ToString("MMM") }
        Count   = [int]$counts[$cursor.ToString($keyFormat)]
        Weekend = ($daily -and [int]$cursor.DayOfWeek -in 0, 6)
    }
    $cursor = if ($daily) { $cursor.AddDays(1) } else { $cursor.AddMonths(1) }
}
$peak = ($buckets | Measure-Object Count -Maximum).Maximum
$barHtml = ($buckets | ForEach-Object {
    $height = [int](100 * $_.Count / $peak)
    $class = if ($_.Weekend) { "bar weekend" } else { "bar" }
    if (-not $_.Count) { $class += " zero" }
    # The tooltip is on the full-height slot: a short or missing column is too small to point at.
    '<div class="' + $class + '" title="' + $_.Label + ': ' + $_.Count + '"><div class="col" style="height:' + $height + '%"></div></div>'
}) -join ""
$axisHtml = ($buckets | ForEach-Object { "<span>$($_.Label)</span>" }) -join ""
$volumeNote = if ($daily) { "Peak $peak in a day, grey bars are weekends." } else { "Peak $peak in a month." }

# ---------- age and breach ----------------------------------------------------------------------
$incidents = @($period | Where-Object { $_.CallType -eq "Incident" })
$breached  = @($incidents | Where-Object { $_.CompletedOn -and $_.Target -and $_.CompletedOn -gt $_.Target })
# Aged stock is taken at period END against the WHOLE history - a ticket raised in March is still
# aged stock in August, so it cannot be counted from this window alone.
$agedIncidents = @($basis | Where-Object { $_.CallType -eq "Incident" -and $_.Created -lt $End.AddDays(-30) -and ($null -eq $_.Resolved -or $_.Resolved -ge $End) }).Count
$agedRequests  = @($basis | Where-Object { $_.CallType -eq "Request"  -and $_.Created -lt $End.AddDays(-90) -and ($null -eq $_.Resolved -or $_.Resolved -ge $End) }).Count
$variance = if ($agedPlan -gt 0) { 100 * ($agedIncidents - $agedPlan) / $agedPlan } else { $null }
$agedClass    = if ($agedIncidents -le $agedPlan) { "ok" } else { "low" }
$varClass     = $agedClass
$reqClass     = if ($agedRequests -eq 0) { "ok" } else { "low" }
$breachClass  = if ($breached.Count -eq 0) { "ok" } else { "low" }
$breachRate   = if ($incidents.Count) { Show-Pct ($breached.Count / $incidents.Count) } else { "n/a" }

# ---------- tables -------------------------------------------------------------------------------
$priorityRows = foreach ($priorityName in @("P1", "P2", "P3", "P4")) {
    $group = @($period | Where-Object { $_.Priority -eq $priorityName })
    if (-not $group.Count) { continue }
    $target = @($group | Where-Object { $null -ne $_.MetTarget })
    $ok = @($target | Where-Object { $_.MetTarget -eq $true })
    $hours = @($group | Where-Object { $null -ne $_.ResolutionHours } | ForEach-Object { [double]$_.ResolutionHours })
    $pct = if ($target.Count) { Show-Pct ($ok.Count / $target.Count) } else { "n/a" }
    '          <tr><td>' + $priorityName + '</td><td class="num">' + $group.Count + '</td><td class="num">' + $pct + '</td><td class="num">' + (Show-Hours (Get-Median $hours)) + '</td></tr>'
}

$channelRows = foreach ($group in ($period | Group-Object EntryType | Sort-Object Count -Descending)) {
    $timeable = @($group.Group | Where-Object { $null -ne $_.ResponseHours -and [double]$_.ResponseHours -ge 0 })
    $hours = @($group.Group | Where-Object { $_.ResolutionHours -and [double]$_.ResolutionHours -gt 0 } | ForEach-Object { [double]$_.ResolutionHours })
    $requests = @($group.Group | Where-Object { $_.CallType -eq "Request" })
    $show = if (($timeable.Count / $group.Count) -lt 0.5) { "not timeable" } else { Show-Hours (Get-Median $hours) }
    '          <tr><td>' + (Esc (Or-Default $group.Name "Not recorded")) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / $period.Count)) + '</td><td class="num">' + (Show-Pct ($requests.Count / $group.Count)) + '</td><td class="num">' + $show + '</td></tr>'
}

$categoryRows = foreach ($group in ($period | Group-Object Category | Sort-Object Count -Descending | Select-Object -First 10)) {
    '          <tr><td>' + (Esc (Or-Default $group.Name "Not categorised")) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / $period.Count)) + '</td></tr>'
}

# Site headcount, so volume can be shown per head of staff rather than per requester. Only people
# with a network login are staff - the register can also hold external contacts, who have neither a
# login nor a site, and counting them would understate load per head.
$staffBySite = @{}
if ($Persons) {
    foreach ($group in ($Persons | Where-Object { $_.Branch -and $_.Login } | Group-Object Branch)) {
        $staffBySite[$group.Name] = $group.Count
    }
}
$branchRows = foreach ($group in ($period | Group-Object Branch | Sort-Object Count -Descending | Select-Object -First 8)) {
    $callers = @($group.Group | Group-Object Caller).Count
    $staff = if ($staffBySite.ContainsKey([string]$group.Name)) { [int]$staffBySite[[string]$group.Name] } else { 0 }
    $staffCell   = if ($staff) { $staff } else { "&mdash;" }
    $engagedCell = if ($staff) { Show-Pct ($callers / $staff) } else { "&mdash;" }
    $perHeadCell = if ($staff) { "{0:N1}" -f ($group.Count / $staff) } else { "&mdash;" }
    '          <tr><td>' + (Esc (Or-Default $group.Name "Not recorded")) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / $period.Count)) + '</td><td class="num">' + $staffCell + '</td><td class="num">' + $callers + '</td><td class="num">' + $engagedCell + '</td><td class="num">' + $perHeadCell + '</td></tr>'
}

# With names hidden an operator is a number, taken from the rank over the whole period so that it
# means the same person in every table of this report. No name, so no person: "Unassigned" stays.
$operatorLabels = @{}
foreach ($group in $operators) {
    if (-not [string]::IsNullOrWhiteSpace($group.Name)) { $operatorLabels[$group.Name] = "Operator $($operatorLabels.Count + 1)" }
}
function Show-Operator {
    param([string]$Person)
    if ([string]::IsNullOrWhiteSpace($Person)) { return "Unassigned" }
    if ($showNames) { return Esc $Person }
    return $operatorLabels[$Person]
}

$operatorRows = foreach ($group in $operators) {
    $hours = @($group.Group | Where-Object { $null -ne $_.ResolutionHours } | ForEach-Object { [double]$_.ResolutionHours })
    $target = @($group.Group | Where-Object { $null -ne $_.MetTarget })
    $ok = @($target | Where-Object { $_.MetTarget -eq $true })
    $pct = if ($target.Count) { Show-Pct ($ok.Count / $target.Count) } else { "n/a" }
    '          <tr><td>' + (Show-Operator $group.Name) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / $period.Count)) + '</td><td class="num">' + (Show-Hours (Get-Median $hours)) + '</td><td class="num">' + $pct + '</td></tr>'
}

$general = if ($specialist) { @($period | Where-Object { $_.Category -ne $specialist }) } else { $period }
$generalOperatorRows = foreach ($group in ($general | Group-Object Operator | Sort-Object Count -Descending)) {
    $hours = @($group.Group | Where-Object { $null -ne $_.ResolutionHours } | ForEach-Object { [double]$_.ResolutionHours })
    $target = @($group.Group | Where-Object { $null -ne $_.MetTarget })
    $ok = @($target | Where-Object { $_.MetTarget -eq $true })
    $pct = if ($target.Count) { Show-Pct ($ok.Count / $target.Count) } else { "n/a" }
    '          <tr><td>' + (Show-Operator $group.Name) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / [Math]::Max(1,$general.Count))) + '</td><td class="num">' + (Show-Hours (Get-Median $hours)) + '</td><td class="num">' + $pct + '</td></tr>'
}
$callTypes = @("Incident", "Request", "Question", "Feedback")
function Get-TypeSplitRows {
    param($Set)
    foreach ($group in ($Set | Group-Object Operator | Sort-Object Count -Descending)) {
        $cells = foreach ($callType in $callTypes) { @($group.Group | Where-Object { $_.CallType -eq $callType }).Count }
        $incidentShare = if ($group.Count) { Show-Pct ($cells[0] / $group.Count) } else { "n/a" }
        '          <tr><td>' + (Show-Operator $group.Name) + '</td><td class="num">' + $cells[0] + '</td><td class="num">' + $cells[1] + '</td><td class="num">' + $cells[2] + '</td><td class="num">' + $cells[3] + '</td><td class="num">' + $group.Count + '</td><td class="num">' + $incidentShare + '</td></tr>'
    }
}
$typeSplitRows      = Get-TypeSplitRows -Set $period
$generalTypeSplitRows = Get-TypeSplitRows -Set $general
# What each operator actually works on. The category matrix shows specialisation; the subcategory
# list shows the specific recurring jobs behind it.
function Get-CategoryMatrix {
    param($Set)
    $topCategories = @($Set | Group-Object Category | Sort-Object Count -Descending | Select-Object -First 7 | ForEach-Object { $_.Name })
    $header = '          <tr><th>Operator</th>'
    foreach ($category in $topCategories) { $header += '<th class="num">' + (Esc (Or-Default $category "Not categorised")) + '</th>' }
    $header += '<th class="num">Other</th><th class="num">Total</th></tr>'
    $body = foreach ($group in ($Set | Group-Object Operator | Sort-Object Count -Descending)) {
        $line = '          <tr><td>' + (Show-Operator $group.Name) + '</td>'
        $counted = 0
        foreach ($category in $topCategories) {
            $n = @($group.Group | Where-Object { $_.Category -eq $category }).Count
            $counted += $n
            $line += '<td class="num">' + $(if ($n) { $n } else { "&middot;" }) + '</td>'
        }
        $other = $group.Count - $counted
        $line += '<td class="num">' + $(if ($other) { $other } else { "&middot;" }) + '</td><td class="num"><strong>' + $group.Count + '</strong></td></tr>'
        $line
    }
    return @{ Header = $header; Body = ($body -join [Environment]::NewLine) }
}
function Get-SubcategoryRows {
    param($Set)
    foreach ($group in ($Set | Group-Object Operator | Sort-Object Count -Descending)) {
        if ($group.Count -lt 20) { continue }
        # As a list: the Count of a single group is its tickets, which would stretch the name cell too far.
        $top = @($group.Group | Group-Object { "{0} / {1}" -f (Or-Default $_.Category "Not categorised"), (Or-Default $_.Subcategory "Not recorded") } |
            Sort-Object Count -Descending | Select-Object -First 5)
        $first = $true
        foreach ($item in $top) {
            $nameCell = if ($first) { '<td rowspan="' + $top.Count + '"><strong>' + (Show-Operator $group.Name) + '</strong><br><span class="mono">' + $group.Count + ' total</span></td>' } else { '' }
            '          <tr>' + $nameCell + '<td>' + (Esc $item.Name) + '</td><td class="num">' + $item.Count + '</td><td class="num">' + (Show-Pct ($item.Count / $group.Count)) + '</td></tr>'
            $first = $false
        }
    }
}
$categoryMatrix        = Get-CategoryMatrix -Set $period
$generalCategoryMatrix  = Get-CategoryMatrix -Set $general
$noSubcategoryRows     = '          <tr><td colspan="4">No operator has 20 tickets or more in this period.</td></tr>'
$subcategoryHtml       = Or-Default ((Get-SubcategoryRows -Set $period) -join [Environment]::NewLine) $noSubcategoryRows
$generalSubcategoryHtml = Or-Default ((Get-SubcategoryRows -Set $general) -join [Environment]::NewLine) $noSubcategoryRows
$categoryHeader        = $categoryMatrix.Header
$categoryBody          = $categoryMatrix.Body
$generalCategoryHeader  = $generalCategoryMatrix.Header
$generalCategoryBody    = $generalCategoryMatrix.Body
# Specialist work is left out of the requestor table, which it could otherwise fill with the same few
# names raising routine requests.
$requestorBasis = $general
$requestorPeople = @($requestorBasis | Group-Object Caller).Count
$rank = 0
$requestorRows = foreach ($group in ($requestorBasis | Group-Object Caller | Sort-Object Count -Descending | Select-Object -First 25)) {
    $rank++
    $requestor = if ($showNames) { Esc $group.Name } else { "Requester $rank" }
    $branch = ($group.Group | Group-Object Branch | Sort-Object Count -Descending | Select-Object -First 1).Name
    # A ticket without a subcategory counts under its category.
    $top = ($group.Group | Group-Object { Or-Default $_.Subcategory (Or-Default $_.Category "Not categorised") } |
        Sort-Object Count -Descending | Select-Object -First 1)
    '          <tr><td class="num">' + $rank + '</td><td>' + $requestor + '</td><td>' + (Esc (Or-Default $branch "-")) + '</td><td class="num">' + $group.Count + '</td><td class="num">' + (Show-Pct ($group.Count / $requestorBasis.Count)) + '</td><td>' + (Esc $top.Name) + ' &middot; ' + $top.Count + '</td></tr>'
}

$noCategory   = @($period | Where-Object { -not $_.Category }).Count
$noCatEmail   = @($period | Where-Object { -not $_.Category -and $_.EntryType -eq "Email" }).Count
$everHeld     = @($period | Where-Object { $_.OnHoldDuration -and [double]$_.OnHoldDuration -gt 0 })
$heldMinutes  = @($everHeld | ForEach-Object { [double]$_.OnHoldDuration } | Sort-Object)
$medianHold   = if ($heldMinutes.Count) { Show-Hours ($heldMinutes[[int][Math]::Floor($heldMinutes.Count/2)] / 60) } else { "n/a" }
$withCode     = @($period | Where-Object { $_.ClosureCode }).Count
$withFeed     = @($period | Where-Object { $_.Feedback }).Count


$periodLabel = $Start.ToString("d MMMM yyyy") + " to " + $End.AddDays(-1).ToString("d MMMM yyyy")
# The report sits inside its year folder, so "up" is that year's index page. Named rather than
# called index.html: SharePoint builds its breadcrumb from file names, and a tree where every
# index is index.html would read "index > index > 2026 Q1".
$periodFiscal = Get-HelpdeskFiscalPeriod -Date $Start -StartMonth (Get-HelpdeskFiscalStartMonth)
$periodYear   = $periodFiscal.Label
$yearPageName = Get-HelpdeskYearPageName -Label $periodFiscal.Label
$asAt = $End.AddDays(-1).ToString("d MMM yyyy")

# Everything the template interpolates is reduced to a plain scalar first. Subexpressions inside a
# here-string, above all ones with quoted strings of their own, are easy to get wrong and hard to
# read, so the template has none.
$nameEsc        = Esc $Name
$ticketCount    = $period.Count
$slaText        = Show-Pct $slaPct
$metCount       = $metTarget.Count
$targetCount    = $withTarget.Count
$withinHourText = Show-Pct $withinHour
$sameDayText    = Show-Pct $sameDay
$operatorCount  = $operators.Count
$varianceText   = if ($null -eq $variance) { "&mdash;" } else { "{0:+0;-0;0}%" -f $variance }
$breachCount    = $breached.Count
$incidentCount  = $incidents.Count
$priorityHtml   = $priorityRows  -join [Environment]::NewLine
$channelHtml    = $channelRows   -join [Environment]::NewLine
$categoryHtml   = $categoryRows  -join [Environment]::NewLine
$branchHtml     = $branchRows    -join [Environment]::NewLine
$operatorHtml   = $operatorRows  -join [Environment]::NewLine
$generalOperatorHtml = $generalOperatorRows -join [Environment]::NewLine
$generalCount    = $general.Count
$typeSplitHtml      = $typeSplitRows -join [Environment]::NewLine
$generalTypeSplitHtml = $generalTypeSplitRows -join [Environment]::NewLine
$specialistCount = $period.Count - $general.Count
$requestorHtml  = $requestorRows -join [Environment]::NewLine
$requestorCount = $requestorBasis.Count
$noCategoryPct  = Show-Pct ($noCategory / $period.Count)
$everHeldCount  = $everHeld.Count
$everHeldPct    = Show-Pct ($everHeld.Count / $period.Count)
$openPct        = Show-Pct ($openNow / $period.Count)
$withCodePct    = Show-Pct ($withCode / $period.Count)
$withFeedPct    = Show-Pct ($withFeed / $period.Count)
$generatedOn    = Get-Date -Format "d MMMM yyyy"
$requestorNote  = if ($specialist) { "Excluding $specialistEsc, which is specialist work. " } else { "" }
if ($hasCallerFilter) { $requestorNote += "System and notification accounts are left out. " }

# The same operator tables again without the specialist category, when one is configured.
$specialistOperators = $specialistTypes = $specialistCategories = $specialistSubcategories = ""
if ($specialist) {
$specialistOperators = @"
    <h3>Excluding $specialistEsc</h3>
    <p>$specialistEsc is specialist work. Removing it - $specialistCount tickets, leaving $generalCount - shows each operator's general-support load on its own.</p>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th class="num">Tickets</th><th class="num">Share</th><th class="num">Median resolve</th><th class="num">Within target</th></tr></thead>
        <tbody>
$generalOperatorHtml
        </tbody>
      </table>
    </div>
"@
$specialistTypes = @"
    <h3>What kind of work, excluding $specialistEsc</h3>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th class="num">Incident</th><th class="num">Request</th><th class="num">Question</th><th class="num">Feedback</th><th class="num">Total</th><th class="num">Incident share</th></tr></thead>
        <tbody>
$generalTypeSplitHtml
        </tbody>
      </table>
    </div>
"@
$specialistCategories = @"
    <h3>Categories, excluding $specialistEsc</h3>
    <div class="scroll">
      <table>
        <thead>
$generalCategoryHeader
        </thead>
        <tbody>
$generalCategoryBody
        </tbody>
      </table>
    </div>
"@
$specialistSubcategories = @"
    <h3>The five things each operator does most, excluding $specialistEsc</h3>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th>Category / subcategory</th><th class="num">Tickets</th><th class="num">Of their work</th></tr></thead>
        <tbody>
$generalSubcategoryHtml
        </tbody>
      </table>
    </div>
"@
}
$html = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>Helpdesk $nameEsc</title>
<link rel="stylesheet" href="$CssHref">
</head>
<body>

<div class="wrap">

  <header class="masthead">
    <span class="eyebrow"><a href="$yearPageName">All $periodYear reports</a> &middot; $organizationEsc &middot; $periodLabel</span>
    <h1>Helpdesk $nameEsc</h1>
    <p class="lede">$ticketCount requests from $people people, answered in a median of $medResponse and resolved in a median of $medResolve, with $slaText inside target.</p>
  </header>

  <div class="kpis">
    <div class="kpi"><span class="n">$ticketCount</span><span class="k">requests handled</span><span class="sub">$perDay per working day</span></div>
    <div class="kpi good"><span class="n">$slaText</span><span class="k">within target</span><span class="sub">$metCount of $targetCount</span></div>
    <div class="kpi good"><span class="n">$medResponse</span><span class="k">median first response</span><span class="sub">$withinHourText inside the hour</span></div>
    <div class="kpi good"><span class="n">$medResolve</span><span class="k">median time to resolve</span><span class="sub">$sameDayText same day</span></div>
    <div class="kpi"><span class="n">$openNow</span><span class="k">still open</span><span class="sub">of $ticketCount raised</span></div>
    <div class="kpi"><span class="n">$people</span><span class="k">people served</span><span class="sub">$operatorCount operators</span></div>
  </div>

  <section>
    <span class="eyebrow">Volume</span>
    <h2>Tickets raised</h2>
    <div class="chart">
      <div class="bars">$barHtml</div>
      <div class="axis">$axisHtml</div>
      <p class="legend">$volumeNote $ticketCount tickets across $workingDays working days.</p>
    </div>
  </section>

  <section>
    <span class="eyebrow">Performance</span>
    <h2>By priority</h2>
    <div class="scroll">
      <table>
        <thead><tr><th>Priority</th><th class="num">Tickets</th><th class="num">Within target</th><th class="num">Median resolve</th></tr></thead>
        <tbody>
$priorityHtml
        </tbody>
      </table>
    </div>
    <h3>Age and breach, at $asAt</h3>
    <div class="scroll">
      <table>
        <thead><tr><th>Measure</th><th class="num">Plan</th><th class="num">Actual</th><th class="num">Variance</th></tr></thead>
        <tbody>
          <tr><td>Incidents open more than a month</td><td class="num">$agedPlan</td><td class="num $agedClass">$agedIncidents</td><td class="num $varClass">$varianceText</td></tr>
          <tr><td>Requests breaching 90 days</td><td class="num">0</td><td class="num $reqClass">$agedRequests</td><td class="num">&mdash;</td></tr>
          <tr><td>Incidents raised this period that missed SLA</td><td class="num">0</td><td class="num $breachClass">$breachCount</td><td class="num">$breachRate of $incidentCount</td></tr>
        </tbody>
      </table>
    </div>
    <p class="legend">SLA is measured on <strong>completion, not closure</strong>, and hold time is excluded - TOPdesk pauses the target while a ticket waits on the user. Aged counts are the position at period end across all open work, not only tickets raised in this period.</p>
  </section>

  <section>
    <span class="eyebrow">Channels</span>
    <h2>How the work arrived</h2>
    <div class="scroll">
      <table>
        <thead><tr><th>Channel</th><th class="num">Tickets</th><th class="num">Share</th><th class="num">Requests</th><th class="num">Median resolve</th></tr></thead>
        <tbody>
$channelHtml
        </tbody>
      </table>
    </div>
    <p class="legend">A channel is marked not timeable when fewer than half of its tickets have a first response recorded at or after the time the ticket was created. That is usual where the operator helps the person first and writes the ticket up afterwards: the time from ticket to completion then does not measure the work.</p>
  </section>

  <section>
    <span class="eyebrow">Demand</span>
    <h2>Where the work came from</h2>
    <div class="scroll">
      <table>
        <thead><tr><th>Category</th><th class="num">Tickets</th><th class="num">Share</th></tr></thead>
        <tbody>
$categoryHtml
        </tbody>
      </table>
    </div>
    <div class="scroll">
      <table>
        <thead><tr><th>Site</th><th class="num">Tickets</th><th class="num">Share</th><th class="num">Staff</th><th class="num">Raised one</th><th class="num">Engaged</th><th class="num">Per head</th></tr></thead>
        <tbody>
$branchHtml
        </tbody>
      </table>
    </div>
    <p class="legend"><strong>Staff</strong> is the number of people registered to that site holding a network login; external contacts are excluded. <strong>Raised one</strong> is how many of them opened at least one ticket in the period, and <strong>per head</strong> is tickets divided by staff, not by requesters.</p>
  </section>

  <section>
    <span class="eyebrow">Operators</span>
    <h2>Tickets by operator</h2>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th class="num">Tickets</th><th class="num">Share</th><th class="num">Median resolve</th><th class="num">Within target</th></tr></thead>
        <tbody>
$operatorHtml
        </tbody>
      </table>
    </div>
    <p class="legend">Counted by the operator the ticket is assigned to at the time of extract - where it finished, not everyone who touched it.</p>
$specialistOperators

    <h3>What kind of work each operator handles</h3>
    <p>An incident is something broken; a request is something wanted. They behave differently, because a request often waits on other people, so the mix an operator carries affects their resolution times.</p>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th class="num">Incident</th><th class="num">Request</th><th class="num">Question</th><th class="num">Feedback</th><th class="num">Total</th><th class="num">Incident share</th></tr></thead>
        <tbody>
$typeSplitHtml
        </tbody>
      </table>
    </div>
$specialistTypes

    <h3>Which categories each operator works in</h3>
    <div class="scroll">
      <table>
        <thead>
$categoryHeader
        </thead>
        <tbody>
$categoryBody
        </tbody>
      </table>
    </div>
$specialistCategories

    <h3>The five things each operator does most</h3>
    <div class="scroll">
      <table>
        <thead><tr><th>Operator</th><th>Category / subcategory</th><th class="num">Tickets</th><th class="num">Of their work</th></tr></thead>
        <tbody>
$subcategoryHtml
        </tbody>
      </table>
    </div>
$specialistSubcategories
    <p class="legend">Operators with fewer than 20 tickets in the period are omitted from the subcategory tables - a top five drawn from a handful of tickets says nothing.</p>
  </section>

  <section>
    <span class="eyebrow">Requestors</span>
    <h2>Top 25 requestors</h2>
    <p>$requestorNote$requestorCount tickets from $requestorPeople people.</p>
    <div class="scroll">
      <table>
        <thead><tr><th class="num">#</th><th>Requestor</th><th>Site</th><th class="num">Tickets</th><th class="num">Share</th><th>Most common request</th></tr></thead>
        <tbody>
$requestorHtml
        </tbody>
      </table>
    </div>
  </section>

  <section>
    <span class="eyebrow">Quality</span>
    <h2>Request and record quality</h2>
    <div class="scroll">
      <table>
        <thead><tr><th>Measure</th><th class="num">Count</th><th class="num">Share</th></tr></thead>
        <tbody>
          <tr><td><strong>Never categorised</strong> &mdash; still has no category</td><td class="num">$noCategory</td><td class="num">$noCategoryPct</td></tr>
          <tr><td>&nbsp;&nbsp;of which arrived by email</td><td class="num">$noCatEmail</td><td class="num">&mdash;</td></tr>
          <tr><td><strong>Spent time on hold</strong> &mdash; waiting on the user</td><td class="num">$everHeldCount</td><td class="num">$everHeldPct</td></tr>
          <tr><td>&nbsp;&nbsp;median time on hold</td><td class="num">$medianHold</td><td class="num">&mdash;</td></tr>
          <tr><td>Still open</td><td class="num">$openNow</td><td class="num">$openPct</td></tr>
          <tr><td><strong>Closure code recorded</strong></td><td class="num">$withCode</td><td class="num">$withCodePct</td></tr>
          <tr><td>Satisfaction responses</td><td class="num">$withFeed</td><td class="num">$withFeedPct</td></tr>
        </tbody>
      </table>
    </div>
    <p class="legend"><strong>Never categorised</strong> is the state at extract, not at arrival. Tickets that arrive by email routinely have no category and are classified by the agent afterwards, so this counts only the ones that were never classified at all. TOPdesk exposes no history endpoint for incidents, so the category a ticket arrived with cannot be recovered.</p>
    <p class="legend"><strong>Spent time on hold</strong> means the ticket was on hold at some point, pausing the SLA clock while the caller was asked for something. <strong>Closure code</strong> is the classification an operator sets when closing - fixed, no fault found, duplicate and so on. It is the field that would give a first-time-fix rate and a root-cause view.</p>
  </section>

  <footer>
    Source: TOPdesk incidents raised $periodLabel, <span class="mono">$hostEsc</span>. $exclusionEsc Timings are medians. Generated $generatedOn.
  </footer>

</div>
</body>
</html>
"@


return $html
}
