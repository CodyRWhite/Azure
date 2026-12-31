function New-HelpdeskIndex {
    <#
    .SYNOPSIS
        Builds the year indexes and the top index from the facts store.

    .DESCRIPTION
        The indexes are built from a facts store rather than by rereading every report. Two
        reasons, and the second is the important one:

          A monthly run would otherwise have to download every published report just to
          rebuild a set of cards.

          Published figures must not move. Once a month is published its numbers are what the
          readers saw. Rereading and recomputing would let a late ticket edit in TOPdesk silently
          change a figure in a report that has already been presented.

        Links are RELATIVE. A web part that loads the target of a relative link in place keeps the
        archive browsable once it is embedded in a page.

    .PARAMETER Facts
        Every period known to the archive, as produced by Invoke-HelpdeskReportRun.

    .PARAMETER Folder
        Build the index for one fiscal year, named by its folder such as "FY2026". Omit to build
        the top index instead.

    .PARAMETER CssHref
        Relative path to the shared stylesheet.

    .PARAMETER ExtraSections
        Optional cards that do not belong to a year, such as a written-up review. Top index only.

    .OUTPUTS
        The complete HTML document, as a string.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Facts,
        [string]$Folder,
        [string]$CssHref,
        [object[]]$ExtraSections
    )

    $exclusionItems = @(Get-HelpdeskExclusionNote | ForEach-Object {
        '        <li><strong>' + $_.Title + '</strong> ' + [System.Net.WebUtility]::HtmlEncode($_.Text) + '</li>'
    }) -join "`n"
    $organization = [System.Net.WebUtility]::HtmlEncode([string](Get-HelpdeskOption -Name "OrganizationName" -Default "Service Desk"))
    $fiscalSpan = Get-HelpdeskFiscalSpan

    $conventions = @"
  <section>
    <span class="eyebrow">How to read these</span>
    <h2>The conventions, once</h2>
    <div class="panel">
      <ul>
$exclusionItems
        <li><strong>SLA is measured on completion, not closure.</strong> A finished ticket can wait days to be closed, and counting on closure would inflate breach counts.</li>
        <li><strong>Hold time does not count.</strong> TOPdesk moves the target date while a ticket is on hold, so time waiting on the user is never counted against the Helpdesk.</li>
        <li><strong>Timings are medians.</strong> A handful of long-running tickets drags an average into uselessness.</li>
        <li><strong>Some channels cannot be timed.</strong> Where a ticket is written up after the work, its response predates the ticket. A report marks a channel not timeable when fewer than half of its tickets have a first response recorded at or after the time the ticket was created.</li>
      </ul>
    </div>
  </section>
"@

    if ($PSBoundParameters.ContainsKey("Folder")) {
        if (-not $CssHref) { $CssHref = "../assets/panel.css" }
        $yearFacts = @($Facts | Where-Object { $_.Folder -eq $Folder })
        if (-not $yearFacts.Count) { throw "No periods known for $Folder." }

        $sections = [System.Collections.Generic.List[string]]::new()
        foreach ($kind in @("Annual", "Quarterly", "Monthly")) {
            $entries = @($yearFacts | Where-Object { $_.Kind -eq $kind } | Sort-Object { [int]$_.Sort })
            if (-not $entries.Count) { continue }
            $cards = foreach ($entry in $entries) {
                New-HelpdeskIndexCard -Href $entry.File -Label $entry.Label -Note $entry.Period -Fact $entry
            }
            $sections.Add('  <section>' + "`n" + '    <span class="eyebrow">' + $kind + '</span>' + "`n" +
                          '    <div class="cards">' + "`n" + ($cards -join "`n") + "`n" + '    </div>' + "`n" + '  </section>')
        }

        $annual = @($yearFacts | Where-Object { $_.Kind -eq "Annual" }) | Select-Object -First 1
        $lede = ""
        if ($annual) {
            $lede = "$($annual.Tickets) requests from $($annual.People) people, resolved in a median of $($annual.Resolve), with $($annual.Sla) inside target."
        }

        $body = @"
<div class="wrap">
  <header class="masthead">
    <span class="eyebrow"><a href="../$($script:HomePageName)">All years</a> &middot; $organization</span>
    <h1>Helpdesk $Folder</h1>
    <p class="lede">$lede</p>
  </header>

$($sections -join "`n`n")
</div>
"@
        return (New-HelpdeskDocument -Title "Helpdesk $Folder" -CssHref $CssHref -Body $body)
    }

    # --- top index ---------------------------------------------------------------------------
    if (-not $CssHref) { $CssHref = "assets/panel.css" }
    # Newest fiscal year first. Sorted on the numeric part so FY2026 beats FY2025 rather than
    # being compared as text.
    $years = @($Facts | Group-Object Folder | Sort-Object { [int]($_.Name -replace "\D", "") } -Descending)
    $currentFiscal = (Get-HelpdeskFiscalPeriod -Date (Get-Date) -StartMonth (Get-HelpdeskFiscalStartMonth)).Label
    $yearCards = foreach ($group in $years) {
        $folderName = [string]$group.Name
        $annual = @($group.Group | Where-Object { $_.Kind -eq "Annual" }) | Select-Object -First 1
        $months = @($group.Group | Where-Object { $_.Kind -eq "Monthly" }).Count
        $note = if ($folderName -eq $currentFiscal) { "Year to date" }
                elseif ($months -lt 12) { "Part year - $months months of data" }
                else { $fiscalSpan }
        New-HelpdeskIndexCard -Href "$folderName/$(Get-HelpdeskYearPageName -Label $folderName)" -Label $folderName -Note $note -Fact $annual
    }

    $extraHtml = ""
    if ($ExtraSections) {
        $extraCards = foreach ($extra in $ExtraSections) {
            New-HelpdeskIndexCard -Href $extra.File -Label $extra.Label -Note $extra.Note -Fact $extra
        }
        $extraHtml = '  <section>' + "`n" + '    <span class="eyebrow">In depth</span>' + "`n" +
                     '    <div class="cards">' + "`n" + ($extraCards -join "`n") + "`n" + '    </div>' + "`n" + '  </section>'
    }

    $topBody = @"
<div class="wrap">
  <header class="masthead">
    <span class="eyebrow">$organization &middot; Service Desk reporting</span>
    <h1>Helpdesk Reports</h1>
    <p class="lede">Every performance panel for the Service Desk, drawn from TOPdesk. Grouped by <strong>fiscal year</strong>, which runs $fiscalSpan and is named for the year it ends in. Pick a year to see its annual, quarterly and monthly reports.</p>
  </header>

  <section>
    <span class="eyebrow">By year</span>
    <div class="cards">
$($yearCards -join "`n")
    </div>
  </section>

$extraHtml

$conventions
</div>
"@
    return (New-HelpdeskDocument -Title "Helpdesk Reports" -CssHref $CssHref -Body $topBody)
}
