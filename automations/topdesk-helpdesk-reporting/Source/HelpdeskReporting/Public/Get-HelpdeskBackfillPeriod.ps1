function Get-HelpdeskBackfillPeriod {
    <#
    .SYNOPSIS
        Every reporting period between two dates, for rebuilding the whole archive.

    .DESCRIPTION
        Walks month by month and asks Get-HelpdeskDuePeriod what each first-of-the-month would
        have produced, then removes the duplicates. Deriving the list from the same function the
        schedule uses means a backfilled archive and an incrementally built one cannot disagree
        about what a period is called or where it belongs - which they would if this reimplemented
        the fiscal arithmetic.

        The month in progress is not returned. The fiscal quarter and year in progress are, as "to
        date" periods that end on the last first-of-the-month.

    .PARAMETER From
        Earliest date to consider. Periods that start before this are still included when they
        end after it, so a part month at the start of the data is reported rather than dropped.

    .PARAMETER To
        Latest date to consider, exclusive. Defaults to the first of the current month, so the
        month in progress is not reported as though it were finished.

    .OUTPUTS
        The same period objects Get-HelpdeskDuePeriod returns, oldest first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$From,
        [datetime]$To = ([datetime]::new((Get-Date).Year, (Get-Date).Month, 1))
    )

    # Keyed by destination file, so the same period seen from several months collapses to one.
    $byFile = [ordered]@{}

    # One pass per month, asking what the first of THAT month would have closed.
    $cursor = [datetime]::new($From.Year, $From.Month, 1).AddMonths(1)
    while ($cursor -le $To) {
        foreach ($period in (Get-HelpdeskDuePeriod -ReferenceDate $cursor)) {
            # A period that ended before the data starts has nothing to report.
            if ($period.End -le $From) { continue }
            $key = "{0}/{1}" -f $period.Folder, $period.FileName

            # A year-to-date annual is emitted every month and grows each time, so the LAST one
            # seen is the complete one. Keeping the first would publish a one-month "year to
            # date" and call it the year. Every other period is identical however often it is
            # seen, so first or last makes no difference to them.
            $existing = $byFile[$key]
            if ($null -eq $existing -or $period.End -gt $existing.End) { $byFile[$key] = $period }
        }
        $cursor = $cursor.AddMonths(1)
    }

    return @($byFile.Values | Sort-Object Start, Kind)
}
