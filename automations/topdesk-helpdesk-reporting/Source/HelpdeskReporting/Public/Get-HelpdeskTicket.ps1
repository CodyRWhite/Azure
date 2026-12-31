function Get-HelpdeskTicket {
    <#
    .SYNOPSIS
        Pulls TOPdesk incidents and flattens them into the shape the reports work on.

    .DESCRIPTION
        Two pulls, because a report needs two different things:

          the window        every ticket raised between Start and End, which is what the
                            period's own figures are computed from

          all open work     every ticket still open at the moment of the run, whenever it was
                            raised. Aged stock is a position at period end across ALL open
                            work: a ticket raised in March is still aged stock in August, so
                            it cannot be counted from the window alone.

        The window filter is done server side. That is worth stating carefully, because this
        API silently ignores parameters it does not recognise: an invented parameter and a
        FIQL "query=" filter both return 206 and the complete unfiltered feed. The two
        parameters used here have been proven, and they only accept a DATE, never a timestamp.

        New-HelpdeskPanel applies the window again. That is not redundancy for its own sake: if a
        future TOPdesk release quietly drops these parameters the way it drops unknown ones, the
        reports would otherwise silently widen to the whole history rather than fail.

    .PARAMETER Start
        Inclusive start of the window.

    .PARAMETER End
        EXCLUSIVE end of the window, matching New-HelpdeskPanel.

    .PARAMETER IncludeOpen
        Also pull everything that was still open at the END of the window, regardless of when
        it was raised, for the aged-stock measures.

        Reconstructing that set for a period that has since moved on takes two pulls, not one:

            closed=false              everything not closed now, which covers tickets still
                                      open and tickets completed but not yet closed
            closed_date_start=<End>   everything closed on or after the period end, which is
                                      everything that WAS open at the end but has since been
                                      closed

        Their union is every ticket that was not closed before the period end. That matters
        for rebuilding a historic period: using "open now" alone would silently understate
        aged stock for any month that has since been cleaned up, and the report would look
        better the longer you left it.

        Over-fetching here is harmless because the report applies its own test (resolved is
        null, or resolved on or after the period end). Under-fetching would be invisible.

    .PARAMETER ExcludeNoise
        Drop the tickets named by the ImportDate, ExcludedSubcategories and ExcludedCallers
        settings. On by default; these exclusions are the stated basis of every published figure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End,
        [switch]$IncludeOpen,
        [bool]$ExcludeNoise = $true
    )

    $collected = [System.Collections.Generic.Dictionary[string, object]]::new()

    # --- the window ------------------------------------------------------------------------
    # End is exclusive but creation_date_end is inclusive of the day, so the last day asked
    # for is the day before End.
    $fromDate = $Start.ToString($script:IncidentDateFormat)
    $toDate   = $End.AddDays(-1).ToString($script:IncidentDateFormat)
    $windowPath = "/tas/api/incidents?page_size={0}&start={1}&creation_date_start=$fromDate&creation_date_end=$toDate"
    $windowCount = Add-HelpdeskTicketPage -PathTemplate $windowPath -Into $collected
    Write-Verbose "window $fromDate to $toDate : $windowCount incidents"

    # --- everything that was open at the end of the window ------------------------------------
    if ($IncludeOpen) {
        # BOTH pulls are bounded by creation date as well. A ticket cannot be aged stock at the
        # end of a period it was raised after, so anything created later is of no use here - and
        # fetching it is not merely wasteful, it is the difference between working and not.
        #
        # Unbounded, closed_date_start on an old period means "everything closed since", which is
        # most of the history. Asking for that once per period during a whole-archive rebuild can
        # exhaust the memory of an Automation sandbox.
        $createdBefore = "&creation_date_end=" + $End.AddDays(-1).ToString($script:IncidentDateFormat)

        $notClosedPath = "/tas/api/incidents?page_size={0}&start={1}&closed=false" + $createdBefore
        $notClosedCount = Add-HelpdeskTicketPage -PathTemplate $notClosedPath -Into $collected
        Write-Verbose "not closed now, raised before the period end : $notClosedCount incidents"

        # Only proven parameters are used here. completed_date_start and
        # modification_date_start were both tried and both returned the unfiltered feed,
        # which this API does instead of rejecting a name it does not know.
        $closedSincePath = "/tas/api/incidents?page_size={0}&start={1}&closed_date_start=" +
                           $End.ToString($script:IncidentDateFormat) + $createdBefore
        $closedSinceCount = Add-HelpdeskTicketPage -PathTemplate $closedSincePath -Into $collected
        Write-Verbose "closed on or after $($End.ToString($script:IncidentDateFormat)) : $closedSinceCount incidents"
    }

    $rows = foreach ($incident in $collected.Values) {
        $row = ConvertTo-HelpdeskTicket -Incident $incident
        if ($null -ne $row) { $row }
    }
    $rows = @($rows)

    if ($ExcludeNoise) {
        $importDate = [string](Get-HelpdeskOption -Name "ImportDate")
        $importDay = if ($importDate) { ([datetime]$importDate).Date } else { $null }
        $excludedSubcategories = @(Get-HelpdeskOption -Name "ExcludedSubcategories" | Where-Object { $_ })
        $excludedCallers = @(Get-HelpdeskOption -Name "ExcludedCallers" | Where-Object { $_ })
        $rows = @($rows | Where-Object {
            ($null -eq $importDay -or $_.Created.Date -ne $importDay) -and
            $excludedSubcategories -notcontains $_.Subcategory -and
            $excludedCallers -notcontains $_.Caller
        })
    }

    Write-Verbose "usable tickets after exclusions: $($rows.Count)"
    return $rows
}

function Add-HelpdeskTicketPage {
    <#
    .SYNOPSIS
        Pages one incident query to exhaustion, de-duplicating into a shared dictionary.

    .DESCRIPTION
        The window pull and the open pull overlap: a ticket raised this month and still open
        appears in both. Keying on the incident id rather than concatenating means the overlap
        costs nothing and cannot double count.

        Paging stops on the first of three signals: HTTP 200 (this was the final page), HTTP
        204 (past the end of the feed), or an empty page. 206 alone means keep going.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PathTemplate,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Into
    )

    $added = 0
    $offset = 0
    while ($true) {
        $path = $PathTemplate -f $script:PageSize, $offset
        $result = Invoke-TopDeskRequest -Path $path -PassThruStatus
        if ($null -eq $result) { break }

        $batch = @($result.Body)
        if ($batch.Count -eq 0) { break }

        foreach ($incident in $batch) {
            $key = [string]$incident.id
            if (-not $key) { $key = [string]$incident.number }
            if (-not $Into.ContainsKey($key)) {
                $Into[$key] = $incident
                $added++
            }
        }

        if ($result.Status -eq 200) { break }
        $offset += $script:PageSize

        # A runaway guard. One period is far smaller than this, so anything past it means the
        # filter stopped being honoured and the pull should fail loudly.
        if ($offset -gt 200000) {
            throw "Paged past 200,000 incidents on $PathTemplate. The server-side filter is no longer being applied."
        }
    }
    return $added
}
