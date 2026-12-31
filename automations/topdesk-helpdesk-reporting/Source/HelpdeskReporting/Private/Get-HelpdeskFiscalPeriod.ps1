function Get-HelpdeskFiscalPeriod {
    <#
    .SYNOPSIS
        Works out which fiscal year, quarter and fiscal month position a date falls in.

    .DESCRIPTION
        The fiscal year starts in the configured month and is named for the year it ENDS in. With
        a January start that is the calendar year. With an April start, April 2025 through March
        2026 is FY2026.

        When the start month is January, April, July or October, fiscal quarters fall on exactly
        the same boundaries as calendar quarters. Only the numbering and the year a quarter
        belongs to change.

        FiscalMonth is the position within the fiscal year, not the calendar month. Sorting on the
        calendar month would list January first inside a fiscal year that begins in April.

    .PARAMETER Date
        Any date inside the period.

    .PARAMETER StartMonth
        The month the fiscal year starts in. 1 for January.

    .OUTPUTS
        Year, Quarter, FiscalMonth, YearStart, YearEnd, QuarterStart, QuarterEnd, Label.
        End dates are EXCLUSIVE, matching every other period in this module.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Date,
        [int]$StartMonth = 1
    )

    $startYear = if ($Date.Month -ge $StartMonth) { $Date.Year } else { $Date.Year - 1 }
    $yearStart = [datetime]::new($startYear, $StartMonth, 1)
    $yearEnd   = $yearStart.AddYears(1)

    # Named for the year of its last day, which for a January start is the year it began in.
    $fiscalYear = $yearEnd.AddDays(-1).Year

    # 1 for the first month of the fiscal year, 12 for the last.
    $fiscalMonth = ((($Date.Month - $StartMonth) + 12) % 12) + 1
    $quarter = [int][Math]::Floor(($fiscalMonth - 1) / 3) + 1
    $quarterStart = $yearStart.AddMonths(($quarter - 1) * 3)

    [pscustomobject]@{
        Year         = $fiscalYear
        Quarter      = $quarter
        FiscalMonth  = $fiscalMonth
        YearStart    = $yearStart
        YearEnd      = $yearEnd
        QuarterStart = $quarterStart
        QuarterEnd   = $quarterStart.AddMonths(3)
        Label        = "FY$fiscalYear"
    }
}

function Get-HelpdeskFiscalStartMonth {
    <#
    .SYNOPSIS
        The configured first month of the fiscal year, defaulting to January.
    #>
    [CmdletBinding()]
    param()

    $month = [int](Get-HelpdeskOption -Name "FiscalYearStartMonth" -Default 1)
    if ($month -lt 1 -or $month -gt 12) { throw "FiscalYearStartMonth must be 1 to 12, not $month." }
    return $month
}
