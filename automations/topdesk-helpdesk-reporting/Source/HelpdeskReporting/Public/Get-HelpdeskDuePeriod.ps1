function Get-HelpdeskDuePeriod {
    <#
    .SYNOPSIS
        Works out which reporting periods are due on a given day, on the FISCAL calendar.

    .DESCRIPTION
        One schedule drives everything: the runbook runs on the first of each month. What it
        produces depends on which first of the month it is.

            every month                 the month that just ended
            a fiscal quarter boundary   the fiscal quarter that just ended, as well
            the fiscal year start       the fiscal year that just ended, as well

        Three separate schedules would drift out of step with each other and would each need
        their own failure handling. One schedule that asks "what is due today" cannot.

        The fiscal year starts in the month set by FiscalYearStartMonth and is named for the year
        it ENDS in. With an April start, FY2026 is April 2025 to March 2026.

        End dates are EXCLUSIVE, so a period is [Start, End).

    .PARAMETER ReferenceDate
        The day being asked about. Defaults to today. Any day of the month is accepted so the
        run can be repeated by hand: what is due is derived from the month, not from the
        reference day being the first.

    .PARAMETER Force
        Return every period type regardless of the month, for a backfill or a rebuild.

    .EXAMPLE
        Get-HelpdeskDuePeriod -ReferenceDate "2026-04-01"

        With a fiscal year that starts in April, returns three periods: March 2026,
        FY2026 Q4, and the year FY2026.

    .OUTPUTS
        One object per due period with Kind, Name, Label, Start, End, Year, Folder, Sort and
        FileName. Year is the FISCAL year and Folder is the fiscal year folder it belongs in.
    #>
    [CmdletBinding()]
    param(
        [datetime]$ReferenceDate = (Get-Date),
        [switch]$Force
    )

    $startMonth = Get-HelpdeskFiscalStartMonth

    # Anchor on the first of the reference month, so the prior period is always unambiguous
    # whether the runbook fires on the 1st at 03:00 or is rerun by hand on the 14th.
    $thisMonthStart = [datetime]::new($ReferenceDate.Year, $ReferenceDate.Month, 1)
    $due = [System.Collections.Generic.List[object]]::new()

    # --- the month that just ended -------------------------------------------------------
    $monthStart = $thisMonthStart.AddMonths(-1)
    $monthFiscal = Get-HelpdeskFiscalPeriod -Date $monthStart -StartMonth $startMonth
    $due.Add([pscustomobject]@{
        Kind     = "Monthly"
        Name     = $monthStart.ToString("MMMM yyyy")
        Label    = $monthStart.ToString("MMMM yyyy")
        Start    = $monthStart
        End      = $thisMonthStart
        Year     = $monthFiscal.Year
        Folder   = $monthFiscal.Label
        # Position within the fiscal year, so its first month sorts first rather than January.
        Sort     = $monthFiscal.FiscalMonth
        FileName = ("{0}-{1:00} {2}.html" -f $monthStart.Year, $monthStart.Month, $monthStart.ToString("MMMM"))
        AlwaysRegenerate = $false
    })

    # --- the fiscal quarter that just ended ----------------------------------------------
    if ($Force -or (($thisMonthStart.Month - $startMonth + 12) % 3) -eq 0) {
        $quarterFiscal = Get-HelpdeskFiscalPeriod -Date $thisMonthStart.AddMonths(-1) -StartMonth $startMonth
        $due.Add([pscustomobject]@{
            Kind     = "Quarterly"
            Name     = ("FY{0} Q{1}" -f $quarterFiscal.Year, $quarterFiscal.Quarter)
            Label    = ("Q{0}" -f $quarterFiscal.Quarter)
            Start    = $quarterFiscal.QuarterStart
            End      = $quarterFiscal.QuarterEnd
            Year     = $quarterFiscal.Year
            Folder   = $quarterFiscal.Label
            Sort     = $quarterFiscal.Quarter
            FileName = ("FY{0} Q{1}.html" -f $quarterFiscal.Year, $quarterFiscal.Quarter)
            AlwaysRegenerate = $false
        })
    }

    # --- the month IN PROGRESS, to date ----------------------------------------------------
    # The scheduled run happens on the 1st, when the month in progress is one day old, so this
    # produces nothing then - Start and End are the same day and the window is empty. It exists
    # for a run made PART WAY through a month, where the current month would otherwise be absent
    # from the archive entirely: on the 21st there are three weeks of tickets that nothing reports.
    #
    # Written to the same file the finished month will occupy, so the complete report replaces it.
    $today = $ReferenceDate.Date
    if (-not $Force -and $today -gt $thisMonthStart) {
        $currentFiscal = Get-HelpdeskFiscalPeriod -Date $thisMonthStart -StartMonth $startMonth
        $due.Add([pscustomobject]@{
            Kind     = "Monthly"
            Name     = ("{0} to date" -f $thisMonthStart.ToString("MMMM yyyy"))
            Label    = $thisMonthStart.ToString("MMMM yyyy")
            Start    = $thisMonthStart
            End      = $today
            Year     = $currentFiscal.Year
            Folder   = $currentFiscal.Label
            Sort     = $currentFiscal.FiscalMonth
            FileName = ("{0}-{1:00} {2}.html" -f $thisMonthStart.Year, $thisMonthStart.Month, $thisMonthStart.ToString("MMMM"))
            AlwaysRegenerate = $true
        })
    }

    # --- the fiscal quarter IN PROGRESS, to date -------------------------------------------
    # Keyed off TODAY rather than the month just ended, so on a boundary - when a quarter closes and
    # a new one begins the same day - the new quarter is one day old and correctly produces
    # nothing, while the quarter that ended is published in full by the block above.
    if (-not $Force) {
        $quarterNow = Get-HelpdeskFiscalPeriod -Date $today -StartMonth $startMonth
        if ($today -gt $quarterNow.QuarterStart) {
            $due.Add([pscustomobject]@{
                Kind     = "Quarterly"
                Name     = ("FY{0} Q{1} to date" -f $quarterNow.Year, $quarterNow.Quarter)
                Label    = ("Q{0}" -f $quarterNow.Quarter)
                Start    = $quarterNow.QuarterStart
                End      = $today
                Year     = $quarterNow.Year
                Folder   = $quarterNow.Label
                Sort     = $quarterNow.Quarter
                FileName = ("FY{0} Q{1}.html" -f $quarterNow.Year, $quarterNow.Quarter)
                AlwaysRegenerate = $true
            })
        }
    }

    # --- the fiscal year IN PROGRESS, to date ----------------------------------------------
    # Without this the current year's card on the home page carries no figures at all until the
    # year closes. A year-to-date annual is the same generator over a shorter window, and it is regenerated every
    # month rather than frozen - that is the one report whose figures are SUPPOSED to move, and it
    # is replaced by the real one the moment the year ends.
    if (-not $Force -and $thisMonthStart.Month -ne $startMonth) {
        $inProgress = Get-HelpdeskFiscalPeriod -Date $monthStart -StartMonth $startMonth
        $due.Add([pscustomobject]@{
            Kind     = "Annual"
            Name     = ("{0} to date" -f $inProgress.Label)
            Label    = $inProgress.Label
            Start    = $inProgress.YearStart
            End      = $today
            Year     = $inProgress.Year
            Folder   = $inProgress.Label
            Sort     = 0
            FileName = ("Annual {0}.html" -f $inProgress.Label)
            # Never skipped as "already published": it is a moving figure by definition.
            AlwaysRegenerate = $true
        })
    }

    # --- the fiscal year that just ended --------------------------------------------------
    if ($Force -or $thisMonthStart.Month -eq $startMonth) {
        $yearFiscal = Get-HelpdeskFiscalPeriod -Date $thisMonthStart.AddMonths(-1) -StartMonth $startMonth
        $due.Add([pscustomobject]@{
            Kind     = "Annual"
            Name     = $yearFiscal.Label
            Label    = $yearFiscal.Label
            Start    = $yearFiscal.YearStart
            End      = $yearFiscal.YearEnd
            Year     = $yearFiscal.Year
            Folder   = $yearFiscal.Label
            Sort     = 0
            FileName = ("Annual {0}.html" -f $yearFiscal.Label)
            AlwaysRegenerate = $false
        })
    }

    return $due.ToArray()
}
