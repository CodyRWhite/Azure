function Invoke-HelpdeskReportRun {
    <#
    .SYNOPSIS
        Runs one reporting cycle: works out what is due, generates it, rebuilds the indexes and
        publishes the lot.

    .DESCRIPTION
        This is what the runbook calls. A single monthly schedule drives everything, and this
        function decides what that particular first-of-the-month means: the prior month always,
        and the prior quarter and year on the months that close them.

        A facts store travels with the archive, at data\facts.json. It holds the headline
        figures for every period ever published. Two things depend on it:

          The indexes are built from it, so a monthly run does not have to download every
          published report to rebuild a set of cards.

          Published figures are frozen. Once a month is published, its numbers are what the
          readers saw. A late edit to an old ticket in TOPdesk will change what a regenerated
          report would say, and the store means the archive does not silently rewrite itself.

        Both output sets are maintained together: the browsable archive with its linked
        stylesheet, and the web part fragments with their scoped one.

    .PARAMETER ReferenceDate
        The day being reported on behalf of. Defaults to today.

    .PARAMETER Period
        Explicit periods to generate, from Get-HelpdeskDuePeriod, instead of deriving them.
        For backfills and reruns.

    .PARAMETER SkipPublish
        Generate everything and report what would be written, without touching SharePoint. The
        reports themselves are not kept; use LocalRoot to look at them.

    .PARAMETER Force
        Regenerate a period that is already in the facts store, replacing its figures.

    .PARAMETER AllowEmptyFactsStore
        Start a new facts store even though the archive already holds year folders. Every year not
        generated in this run then disappears from the indexes.

    .PARAMETER Backfill
        Regenerate every period since HistoryStartsOn and rebuild the facts store from the result.

    .PARAMETER WhatIf
        Generate everything, but write and delete nothing, in SharePoint or under LocalRoot.

    .PARAMETER LocalRoot
        Read and write under this folder instead of SharePoint. An empty folder gives a full preview
        that publishes nothing.

    .OUTPUTS
        Generated, Skipped (names of the periods without tickets), Published, Removed, Facts and
        Elapsed. An entry of Published was really written only when its Status is "written".
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [datetime]$ReferenceDate = (Get-Date),
        [object[]]$Period,
        [switch]$SkipPublish,
        [switch]$Force,
        [switch]$AllowEmptyFactsStore,
        [switch]$Backfill,
        [string]$LocalRoot
    )

    $startedAt = Get-Date
    # A local root redirects every read and write to disk instead of Graph. Used for a manual
    # rebuild from a workstation, pointed at the synced copy of the library.
    $script:LocalRoot = $LocalRoot
    if (-not $script:Config) { $null = Connect-HelpdeskReporting }
    $settings = $script:Config

    # A backfill rebuilds the whole archive: every period from the first day of data, each one
    # regenerated, and the facts store rebuilt from what comes out rather than merged into what
    # is already there. Used when the shape of the archive changes, such as another fiscal year start, where an incremental run would leave the two mixed.
    $periods = if ($Period) { @($Period) }
               elseif ($Backfill) {
                   $Force = $true
                   @(Get-HelpdeskBackfillPeriod -From ([datetime]$settings.HistoryStartsOn))
               }
               else { @(Get-HelpdeskDuePeriod -ReferenceDate $ReferenceDate) }
    Write-Verbose ("due: {0}" -f (($periods | ForEach-Object { $_.Name }) -join ", "))

    # --- the facts store ---------------------------------------------------------------------
    $factsPath = "$($settings.StyledFolder)/data/facts.json"
    $facts = [System.Collections.Generic.List[object]]::new()
    if (-not $SkipPublish -and -not $Backfill) {
        $existing = Get-HelpdeskStoredFile -Path $factsPath
        if ($existing -and $existing.periods) {
            foreach ($entry in $existing.periods) { $facts.Add($entry) }
            Write-Verbose "facts store: $($facts.Count) periods already published"
        }
        else {
            # An empty store plus an archive that already has years in it is the one
            # combination that does real damage: the indexes would be rebuilt from the two
            # periods generated in this run and every earlier year would vanish from them. The
            # reports themselves would survive, but nothing would link to them.
            #
            # tools/Initialize-HelpdeskFactsStore.ps1 builds the store from an existing archive.
            $archiveYears = @(Get-HelpdeskStoredYear -RootFolder $settings.StyledFolder)
            if ($archiveYears.Count -and -not $AllowEmptyFactsStore) {
                throw ("No facts store was found at {0}, but the archive already contains {1}. " -f $factsPath, ($archiveYears -join ", ")) +
                      "Rebuilding the indexes now would drop those years from them. Run tools/Initialize-HelpdeskFactsStore.ps1 and upload the result, or pass -AllowEmptyFactsStore if the archive really is being started over."
            }
            Write-Verbose "facts store: none found, starting a new one"
        }
    }

    $persons = Get-HelpdeskPerson
    $generated = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $published = [System.Collections.Generic.List[object]]::new()

    foreach ($due in $periods) {
        $alreadyKnown = @($facts | Where-Object { $_.File -eq $due.FileName -and [int]$_.Year -eq [int]$due.Year })
        $alwaysRegenerate = [bool](Get-HelpdeskProperty -Object $due -Name "AlwaysRegenerate" -Default $false)
        # A "to date" report occupies the same file as the finished period it previews, so it
        # matches on File and Year - but it is a placeholder, not a published figure. Counting it
        # as published would freeze the period at its partial figures. Only a complete period blocks
        # regeneration. The name is checked as well, for records without the Partial flag.
        $alreadyFinal = @($alreadyKnown | Where-Object {
            -not [bool](Get-HelpdeskProperty -Object $_ -Name "Partial" -Default $false) -and
            "$($_.Name)" -notlike "* to date"
        })
        if ($alreadyFinal.Count -and -not $Force -and -not $alwaysRegenerate) {
            Write-Verbose "$($due.Name) is already published; use -Force to regenerate it"
            continue
        }

        # A run for a past ReferenceDate also asks for the quarter and year "to date" of that day.
        # That must not replace a page that covers more, above all not a closed year.
        $dueEnd = $due.End.ToString("yyyy-MM-dd")
        $coversMore = @($alreadyKnown | Where-Object {
            [string]::CompareOrdinal([string](Get-HelpdeskProperty -Object $_ -Name "End" -Default ""), $dueEnd) -gt 0
        })
        if ($alwaysRegenerate -and $coversMore.Count) {
            Write-Verbose "$($due.Name) as of $dueEnd is older than what is published; left alone"
            continue
        }

        Write-Verbose "generating $($due.Name)"
        $tickets = @(Get-HelpdeskTicket -Start $due.Start -End $due.End -IncludeOpen)
        # A period without tickets has nothing to report, and must not keep the others from being
        # published. It is normal for a period that has only just begun.
        if (-not @($tickets | Where-Object { $_.Created -ge $due.Start -and $_.Created -lt $due.End }).Count) {
            Write-Verbose "$($due.Name) has no tickets; skipped"
            $skipped.Add($due.Name)
            continue
        }
        $html = New-HelpdeskPanel -Tickets $tickets -Persons $persons -Start $due.Start -End $due.End -Name $due.Name

        # Written NOW, not accumulated. Holding every report of a whole-archive rebuild until the
        # end can exhaust the memory of an Automation sandbox. Publishing as it goes also means a
        # failure part way through leaves the finished periods published rather than nothing at all.
        $periodKey = "$($due.Folder)/$($due.FileName)"
        if (-not $SkipPublish) {
            foreach ($target in @(
                @{ Files = [ordered]@{ $periodKey = $html }; Root = $settings.StyledFolder }
                @{ Files = [ordered]@{ $periodKey = (ConvertTo-HelpdeskWebPartFragment -Html $html) }; Root = $settings.WebPartFolder }
            )) {
                foreach ($entry in (Save-HelpdeskStoredFile -Files $target.Files -RootFolder $target.Root)) { $published.Add($entry) }
            }
        }
        else {
            $published.Add([pscustomobject]@{ Path = $periodKey; Status = "not published" })
        }

        # Figures are read back out of the report that was just built, never recomputed, so the
        # index and the report cannot disagree.
        $fact = Get-HelpdeskPanelFact -Html $html
        $record = [pscustomobject]@{
            Kind        = $due.Kind
            Year        = [int]$due.Year
            Name        = $due.Name
            Label       = $due.Label
            File        = $due.FileName
            Folder      = $due.Folder
            Sort        = [int]$due.Sort
            End         = $dueEnd
            Period      = $fact.Period
            Tickets     = $fact.Tickets
            Sla         = $fact.Sla
            Resolve     = $fact.Resolve
            Open        = $fact.Open
            People      = $fact.People
            Partial     = $alwaysRegenerate
            PublishedOn = (Get-Date).ToString("yyyy-MM-dd")
        }
        foreach ($stale in $alreadyKnown) { $facts.Remove($stale) | Out-Null }
        $facts.Add($record)
        $generated.Add($record)

        # The raw ticket objects are by far the largest thing here and are of no further use once
        # the report is built. Dropping the references and collecting keeps peak memory to roughly
        # one period rather than the whole archive.
        $tickets = $null
        $html = $null
        [System.GC]::Collect()
    }

    if (-not $generated.Count) {
        Write-Verbose "nothing to generate"
        # Same shape as the full return, including Facts. An early return that omitted a property
        # the caller reads is a strict-mode failure in the caller, which reads as the whole job
        # failing after it has already done everything correctly.
        return [pscustomobject]@{
            Generated = @()
            Skipped   = $skipped.ToArray()
            Published = @()
            Removed   = @()
            Facts     = $facts.Count
            Elapsed   = ((Get-Date) - $startedAt)
        }
    }

    # --- retention ----------------------------------------------------------------------------
    $removed = @()
    # Retention counts FISCAL years. On the first day of a fiscal year it has already rolled, so the
    # reference date's own fiscal year is the one about to be reported on.
    $keepFrom = [int](Get-HelpdeskFiscalPeriod -Date $ReferenceDate -StartMonth (Get-HelpdeskFiscalStartMonth)).Year - [int]$settings.RetentionYears
    $expired = @($facts | Where-Object { [int]$_.Year -lt $keepFrom } | Group-Object Folder)
    foreach ($group in $expired) {
        if ($PSCmdlet.ShouldProcess("$($group.Name)", "remove from the archive, outside the $($settings.RetentionYears) year window")) {
            if (-not $SkipPublish) {
                Remove-HelpdeskStoredFolder -RootFolder $settings.StyledFolder  -FolderName $group.Name
                Remove-HelpdeskStoredFolder -RootFolder $settings.WebPartFolder -FolderName $group.Name
            }
            foreach ($entry in @($group.Group)) { $facts.Remove($entry) | Out-Null }
            $removed += $group.Name
        }
    }

    # --- indexes ------------------------------------------------------------------------------
    # Built as a set because they are small - one page per fiscal year plus the home page - and
    # every one of them has to agree with the same facts store.
    $styledFiles  = [ordered]@{}
    $webPartFiles = [ordered]@{}
    $allFacts = $facts.ToArray()
    foreach ($folder in @($allFacts | Group-Object Folder | ForEach-Object { $_.Name } | Sort-Object)) {
        $yearPage = Get-HelpdeskYearPageName -Label $folder
        $styledFiles["$folder/$yearPage"]  = New-HelpdeskIndex -Facts $allFacts -Folder $folder -CssHref "../assets/panel.css"
        $webPartFiles["$folder/$yearPage"] = ConvertTo-HelpdeskWebPartFragment -Html (New-HelpdeskIndex -Facts $allFacts -Folder $folder -CssHref "../report.css")
    }
    $styledFiles[$script:HomePageName]  = New-HelpdeskIndex -Facts $allFacts -CssHref "assets/panel.css"
    $webPartFiles[$script:HomePageName] = ConvertTo-HelpdeskWebPartFragment -Html (New-HelpdeskIndex -Facts $allFacts -CssHref "report.css")

    # --- stylesheets and the store -------------------------------------------------------------
    $styledFiles["assets/panel.css"] = Get-HelpdeskReportStyle -Variant "Archive"
    $webPartFiles["report.css"]      = Get-HelpdeskReportStyle -Variant "WebPart"
    $styledFiles["data/facts.json"]  = (@{
        generated = (Get-Date).ToString("o")
        periods   = $allFacts
    } | ConvertTo-Json -Depth 6)

    # --- publish the indexes -----------------------------------------------------------------
    if ($SkipPublish) {
        Write-Verbose "publish skipped; $($styledFiles.Count) index files were built"
        foreach ($key in $styledFiles.Keys) { $published.Add([pscustomobject]@{ Path = $key; Status = "not published" }) }
    }
    else {
        foreach ($entry in (Save-HelpdeskStoredFile -Files $styledFiles  -RootFolder $settings.StyledFolder))  { $published.Add($entry) }
        foreach ($entry in (Save-HelpdeskStoredFile -Files $webPartFiles -RootFolder $settings.WebPartFolder)) { $published.Add($entry) }
    }

    return [pscustomobject]@{
        Generated = $generated.ToArray()
        Skipped   = $skipped.ToArray()
        Published = $published.ToArray()
        Removed   = $removed
        Facts     = $allFacts.Count
        Elapsed   = ((Get-Date) - $startedAt)
    }
}
