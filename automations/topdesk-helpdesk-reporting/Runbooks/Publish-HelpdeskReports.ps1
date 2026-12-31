<#
.SYNOPSIS
    Azure Automation runbook: publishes the Service Desk performance archive to SharePoint.

.DESCRIPTION
    A plain start is a DRY RUN: it reads TOPdesk and generates the reports, but publishes nothing
    and sends no mail. A schedule has to pass WhatIfMode = false.

    Meant to run on the first of each month, it produces whatever that particular first means:

        every month                 the month that just ended
        a fiscal quarter boundary   the quarter that just ended, as well
        the fiscal year start       the year that just ended, as well

    One schedule rather than three. Three would drift out of step with each other and would
    each need their own failure handling; one that asks "what is due today" cannot.

    The runbook itself is deliberately thin. Everything it does lives in the HelpdeskReporting
    module, which is flattened into this file by tools/Build-Runbook.ps1 so that the whole job
    is a single artifact with no module imports to keep in step with the Az rollup.

.PARAMETER ReferenceDate
    Report as though it were this day. Leave empty for today. Accepts a date string because
    Automation passes every parameter as a string.

.PARAMETER Force
    Regenerate periods that are already published, replacing their stored figures. Off by
    default: published figures are what the readers saw and should not move on their own.

.PARAMETER WhatIfMode
    On by default: generate everything and list it, without contacting SharePoint or sending mail.
    Only false, no, 0 or off turns it off, so a typing mistake cannot publish anything.

.PARAMETER SkipNotify
    Publish without sending the notice.

.PARAMETER Backfill
    Rebuild the WHOLE archive: every period since the data starts, each regenerated, and the facts
    store rebuilt from what comes out rather than merged into what is there. For the first fill of
    the archive, or a change in its shape such as another fiscal year start. The normal monthly run
    does not use it.

.NOTES
    Settings   The Automation variable HelpdeskReporting-Config, as JSON text.

    Identity   The managed identity of the Automation account. It needs Key Vault Secrets User for
               the two TOPdesk secrets, Sites.Selected plus a write grant on the reporting site, and
               a send role when mail is used.

    Runtime    PowerShell 7.4. Only Az.Accounts is used, for the token; Key Vault, Graph and
               TOPdesk are all called over REST.
#>

param(
    [string]$WhatIfMode = "true",
    [string]$ReferenceDate,
    [string]$Force = "false",
    [string]$SkipNotify = "false",
    [string]$Backfill = "false"
)

# ============================================================================================
# GENERATED FILE - do not edit here.
#
# Built from the HelpdeskReporting module by tools\Build-Runbook.ps1.
# Edit the module and rebuild; edits made to this file will be lost on the next build.
# ============================================================================================

<#
.SYNOPSIS
    HelpdeskReporting - generates the Service Desk performance archive from TOPdesk and
    publishes it to SharePoint.

.DESCRIPTION
    Root module. The pipeline has four stages:

      Fetch      Get-HelpdeskTicket pulls incidents from /tas/api/incidents for a date window,
                 plus every still-open ticket regardless of age, because aged-stock measures are
                 taken at period end against all open work rather than against the window.
                 Get-HelpdeskPerson pulls the person register, which supplies the per-head
                 denominators.

      Generate   New-HelpdeskPanel turns a window of tickets into one self-contained report.
                 The period is a parameter, so a month, a quarter and a year are the same code
                 over different windows and can never drift apart.

      Index      New-HelpdeskIndex builds the year indexes and the top index from a facts store
                 rather than by scraping the generated HTML, so an index cannot disagree with a
                 report and published figures do not move once written.

      Publish    Publish-HelpdeskReport uploads the tree to a SharePoint document library over
                 Microsoft Graph, using the managed identity.

    Invoke-HelpdeskReportRun ties the four together and decides which periods are due.

    Nothing about a tenant is compiled in. Credentials come from Key Vault by way of the
    managed identity. Every other value comes from the settings: an Automation variable in Azure,
    config\HelpdeskReporting.settings.json on a workstation.

.NOTES
    Written for Azure Automation on PowerShell 7.4. The module can also be imported and run
    interactively on a workstation, where Connect-AzAccount supplies the token instead of the
    managed identity.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# $PSScriptRoot is EMPTY in an Azure Automation sandbox - a runbook is not run from a file on
# disk. Join-Path then refuses the empty path and the job dies at load with "Cannot bind argument
# to parameter 'Path'", before a single line of the runbook has run and with no output stream to
# explain it. The flattened runbook never reads config\ anyway, because the assets are inlined,
# but the paths are still computed at load, so they have to be computable.
$script:ModuleRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $PWD.Path }
$script:ConfigRoot = Join-Path $script:ModuleRoot "config"

# Cached per-session state.
$script:Config       = $null
$script:TopDeskAuth  = $null    # the Basic header value, resolved once
$script:TopDeskBase  = $null    # https://host, no trailing slash
$script:GraphToken   = $null    # @{ Token; Expires }
$script:SiteId       = $null    # resolved Graph site id
$script:DriveId      = $null    # resolved document library id

# Set by Invoke-HelpdeskReportRun when publishing to disk instead of Graph.
$script:LocalRoot = $null

# Populated only by the runbook build, which inlines the stylesheet assets because a runbook is
# a single script with no companion files. Declared here so that reading it under strict mode
# is a null rather than an error. A value also tells the code that it runs as the runbook.
$script:EmbeddedStyles = $null

# The Automation variable that holds the settings, as JSON text.
$script:SettingsVariable = "HelpdeskReporting-Config"

# The incidents endpoint accepts creation_date_start and creation_date_end as DATE ONLY.
# Any time component is a 400 ("Invalid date parameter"), and order_by is rejected outright.
#
# More importantly: this API SILENTLY IGNORES parameters it does not recognise. A completely
# invented parameter returns 206 and the unfiltered feed, and so does a FIQL "query=" filter.
# So no query parameter may be trusted unless it has been proven to change the result. These
# two have been.
$script:IncidentDateFormat = "yyyy-MM-dd"

# 206 means a partial page and more to come; 200 means this was the last page; 204 means past
# the end of the feed entirely. Treating 204 as an error makes an extract look truncated.
$script:PageSize = 1000

# Index page names. These are NOT "index.html": SharePoint builds its breadcrumb from file names, so
# an archive whose every index is called index.html would read "index > index > 2026 Q1". The names
# are distinct and readable on their own, because that is the only thing the reader sees.
$script:HomePageName = "Home.html"
$script:YearPageFormat = "Year {0}.html"

# Stylesheet assets, inlined because a runbook has no companion files.
$script:EmbeddedStyles = @{}
$script:EmbeddedStyles['panel.css'] = @'
/* The palette and the fonts are the variables below. The accent colours are normally set in the
     settings file, which replaces the default values here and in the other stylesheets. */
  :root {
    --ground: #f5f5f6; --surface: #ffffff; --surface-alt: #ececef;
    --ink: #1f2328; --ink-soft: #4b5563; --ink-faint: #646b78;
    --rule: #d9dce1; --rule-strong: #b4b9c2;
    --accent: #475569; --accent-soft: #e2e8f0;
    --good: #2e7d32; --good-soft: #e6f2e6;
    --warn: #8f5b00; --warn-soft: #fbf0da;
    --bad: #b3261e; --bad-soft: #f9e5e4;
    --font-heading: "Segoe UI", ui-sans-serif, system-ui, sans-serif;
    --font-body: "Segoe UI", ui-sans-serif, system-ui, sans-serif;
    --font-mono: Consolas, ui-monospace, Menlo, monospace;
  }
  @media (prefers-color-scheme: dark) {
    :root:not([data-theme="light"]) {
      --ground: #111417; --surface: #1a1e23; --surface-alt: #23282e;
      --ink: #e8eaed; --ink-soft: #b0b7c0; --ink-faint: #8a929c;
      --rule: #2e343b; --rule-strong: #454d57;
      --accent: #a9b8cc; --accent-soft: #26313d;
      --good: #81c784; --good-soft: #1b2b1c;
      --warn: #e6b450; --warn-soft: #2f2612;
      --bad: #f08a84; --bad-soft: #331a1a;
    }
  }
  :root[data-theme="dark"] {
    --ground: #111417; --surface: #1a1e23; --surface-alt: #23282e;
    --ink: #e8eaed; --ink-soft: #b0b7c0; --ink-faint: #8a929c;
    --rule: #2e343b; --rule-strong: #454d57;
    --accent: #a9b8cc; --accent-soft: #26313d;
    --good: #81c784; --good-soft: #1b2b1c;
    --warn: #e6b450; --warn-soft: #2f2612;
    --bad: #f08a84; --bad-soft: #331a1a;
  }

  body {
    background: var(--ground); color: var(--ink);
    font-family: var(--font-body);
    font-size: 16px; line-height: 1.6;
    padding-inline: 20px; padding-block: 0 72px;
  }
  .wrap { max-width: 900px; margin-inline: auto; }

  h1, h2, h3 { font-family: var(--font-heading); text-wrap: balance; margin: 0; }
  h1 { font-size: clamp(1.9rem, 5vw, 2.6rem); font-weight: 700; letter-spacing: -0.02em; line-height: 1.12; }
  h2 { font-size: 1.3rem; font-weight: 600; letter-spacing: -0.01em; }
  h3 { font-size: 1rem; font-weight: 600; }
  p  { margin: 0; max-width: 70ch; }
  ul { margin: 0; padding-left: 1.15em; max-width: 70ch; }
  li { margin-block: 0.3em; }
  code, .mono { font-family: var(--font-mono); font-size: 0.86em; }

  .eyebrow {
    font-family: var(--font-heading); font-size: 0.72rem; font-weight: 600;
    letter-spacing: 0.12em; text-transform: uppercase; color: var(--ink-faint);
  }

  header.masthead {
    display: flex; flex-direction: column; gap: 10px;
    padding-block: 44px 26px; border-bottom: 2px solid var(--accent);
  }
  header.masthead a { color: var(--accent); }
  .lede { font-size: 1.06rem; color: var(--ink-soft); }

  .kpis {
    display: grid; gap: 1px; grid-template-columns: repeat(auto-fit, minmax(max(140px, 30%), 1fr));
    background: var(--surface); border: 1px solid var(--rule); margin-block: 26px 0;
  }
  .kpi { background: var(--surface); box-shadow: 0 0 0 1px var(--rule); padding: 16px 18px; display: flex; flex-direction: column; gap: 3px; }
  .kpi .n {
    font-family: var(--font-heading); font-weight: 700; font-size: 2rem;
    line-height: 1; letter-spacing: -0.02em; font-variant-numeric: tabular-nums;
  }
  .kpi .k { font-size: 0.82rem; color: var(--ink-soft); }
  .kpi .sub { font-size: 0.74rem; color: var(--ink-faint); }
  .kpi.good .n { color: var(--good); }
  .kpi.warn .n { color: var(--warn); }

  section { margin-block: 48px 0; display: flex; flex-direction: column; gap: 16px; }
  section > .eyebrow { margin-bottom: -10px; }

  .panel {
    background: var(--surface); border: 1px solid var(--rule); border-left: 4px solid var(--rule-strong);
    padding: 18px 20px; display: flex; flex-direction: column; gap: 12px;
  }
  .panel.good { border-left-color: var(--good); }
  .panel.warn { border-left-color: var(--warn); }
  .panel.bad  { border-left-color: var(--bad); }

  .chip {
    display: inline-block; align-self: flex-start;
    font-family: var(--font-heading); font-size: 0.68rem; font-weight: 600;
    letter-spacing: 0.09em; text-transform: uppercase; padding: 3px 8px; border-radius: 2px;
  }
  .chip.good { background: var(--good-soft); color: var(--good); }
  .chip.warn { background: var(--warn-soft); color: var(--warn); }
  .chip.bad  { background: var(--bad-soft);  color: var(--bad); }

  .scroll { overflow-x: auto; border: 1px solid var(--rule); background: var(--surface); }
  table { border-collapse: collapse; width: 100%; font-size: 0.9rem; }
  th, td { padding: 9px 12px; text-align: left; vertical-align: top; border-bottom: 1px solid var(--rule); }
  thead th {
    font-family: var(--font-heading); font-size: 0.7rem; font-weight: 600; letter-spacing: 0.08em;
    text-transform: uppercase; color: var(--ink-faint); background: var(--surface-alt); white-space: nowrap;
  }
  thead th.num { text-align: right; }
  tbody tr:last-child td { border-bottom: none; }
  tbody tr.highlight td { background: var(--accent-soft); font-weight: 600; }
  td.num { font-variant-numeric: tabular-nums; text-align: right; white-space: nowrap; font-family: var(--font-mono); font-size: 0.84rem; }
  .ok { color: var(--good); } .mid { color: var(--warn); } .low { color: var(--bad); }

  /* Daily volume. One scale, weekends marked, so near-empty days read as weekends rather
     than as an outage. */
  .chart { background: var(--surface); border: 1px solid var(--rule); padding: 20px 14px 12px; }
  .bars { display: flex; align-items: flex-end; gap: 3px; height: 150px; }
  .bar { flex: 1; display: flex; flex-direction: column; justify-content: flex-end; height: 100%; }
  .bar .col { width: 100%; background: var(--accent); border-radius: 1px 1px 0 0; min-height: 2px; }
  .bar.weekend .col { background: var(--rule-strong); }
  .bar.zero .col { min-height: 0; }
  .axis { display: flex; gap: 3px; margin-top: 7px; border-top: 1px solid var(--rule); padding-top: 6px; }
  .axis span { flex: 1; min-width: 0; overflow-wrap: anywhere; text-align: center; line-height: 1.3; font-size: 0.6rem; color: var(--ink-faint); font-family: var(--font-mono); }
  /* A month has 31 days. On a phone they fit because a two-digit day stacks in its narrow slot. */
  @media (max-width: 600px) {
    .bars, .axis { gap: 1px; }
  }
  .legend { margin-top: 10px; font-size: 0.78rem; color: var(--ink-faint); }

  .asks { display: flex; flex-direction: column; gap: 1px; background: var(--rule); border: 1px solid var(--rule); }
  .ask { background: var(--surface); padding: 14px 18px; display: flex; flex-direction: column; gap: 4px; }
  .ask .q { font-weight: 600; }
  .ask .a { color: var(--ink-soft); font-size: 0.93rem; }

  footer { margin-top: 52px; padding-top: 18px; border-top: 1px solid var(--rule); color: var(--ink-faint); font-size: 0.85rem; }
  :focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
'@

# --- Private\ConvertTo-HelpdeskTicket.ps1 ----------------------------------------------------

function ConvertTo-HelpdeskTicket {
    <#
    .SYNOPSIS
        Flattens one TOPdesk incident into the row shape the reports consume.

    .DESCRIPTION
        Every lookup field on an incident arrives as an object rather than a string, and the
        property holding the readable value is not consistent: some carry dynamicName, some
        only name. Get-HelpdeskName tries both.

        Resolution is measured to COMPLETED where it exists and falls back to closed. An
        incident can sit closed but not completed, and completion is the moment the caller
        stopped waiting. This also matters for SLA: TOPdesk extends targetDate by any hold
        duration, so measuring against completedDate already excludes time spent waiting on
        the user. Measuring on closure instead inflates the breach count, because a finished
        ticket can wait days to be closed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Incident
    )

    if (-not $Incident.creationDate) { return $null }

    $created   = [datetime]$Incident.creationDate
    $closed    = if ($Incident.closedDate)    { [datetime]$Incident.closedDate }    else { $null }
    $completed = if ($Incident.completedDate) { [datetime]$Incident.completedDate } else { $null }
    $responded = if ($Incident.responseDate)  { [datetime]$Incident.responseDate }  else { $null }
    $target    = if ($Incident.targetDate)    { [datetime]$Incident.targetDate }    else { $null }
    $resolvedAt = if ($completed) { $completed } elseif ($closed) { $closed } else { $null }

    [pscustomobject]@{
        Number          = [string]$Incident.number
        Created         = $created
        Resolved        = $resolvedAt
        CompletedOn     = $completed
        ClosedOn        = $closed
        Responded       = $responded
        Target          = $target
        ResponseHours   = if ($responded)  { [Math]::Round(($responded  - $created).TotalHours, 2) } else { $null }
        ResolutionHours = if ($resolvedAt) { [Math]::Round(($resolvedAt - $created).TotalHours, 2) } else { $null }
        MetTarget       = if ($target -and $resolvedAt) { $resolvedAt -le $target } else { $null }
        Open            = (-not $resolvedAt)
        Caller          = Get-HelpdeskName $Incident.caller
        Branch          = Get-HelpdeskName $Incident.callerBranch
        Category        = Get-HelpdeskName $Incident.category
        Subcategory     = Get-HelpdeskName $Incident.subcategory
        CallType        = Get-HelpdeskName $Incident.callType
        EntryType       = Get-HelpdeskName $Incident.entryType
        Priority        = Get-HelpdeskName $Incident.priority
        Operator        = Get-HelpdeskName $Incident.operator
        OperatorGroup   = Get-HelpdeskName $Incident.operatorGroup
        ClosureCode     = Get-HelpdeskName $Incident.closureCode
        Status          = [string]$Incident.status
        Processing      = [string]$Incident.processingStatus
        OnHold          = [bool]$Incident.onHold
        OnHoldDuration  = if ($null -ne $Incident.onHoldDuration) { $Incident.onHoldDuration } else { $null }
        Feedback        = if ($null -ne $Incident.feedbackRating) { $Incident.feedbackRating } else { $null }
        TimeSpentMin    = if ($null -ne $Incident.timeSpent) { $Incident.timeSpent } else { $null }
        Escalation      = [string]$Incident.escalationStatus
        MajorCall       = [bool]$Incident.majorCall
        Subject         = [string]$Incident.briefDescription
    }
}

function Get-HelpdeskName {
    <#
    .SYNOPSIS
        Reads the readable value out of a TOPdesk lookup object.
    #>
    [CmdletBinding()]
    param([object]$Value)

    if (-not $Value) { return "" }
    if ($Value -is [string]) { return $Value }
    foreach ($property in @("dynamicName", "name")) {
        $names = @($Value.PSObject.Properties | ForEach-Object { $_.Name })
        if ($names -contains $property -and $Value.$property) {
            return [string]$Value.$property
        }
    }
    return ""
}

function Get-HelpdeskProperty {
    <#
    .SYNOPSIS
        Reads a property that may not be present on the object at all.

    .DESCRIPTION
        TOPdesk omits properties rather than returning them null: a person record with no
        archive state simply has no "archived" property. Under Set-StrictMode that is a
        terminating error, not a null, so every optional field has to be asked for this way.
        The persons endpoint is where this bites; incidents happen to return a full shape.
    #>
    [CmdletBinding()]
    param(
        [object]$Object,
        [Parameter(Mandatory)][string]$Name,
        [object]$Default = $null
    )

    if ($null -eq $Object) { return $Default }
    $names = @($Object.PSObject.Properties | ForEach-Object { $_.Name })
    if ($names -notcontains $Name) { return $Default }
    $value = $Object.$Name
    if ($null -eq $value) { return $Default }
    return $value
}

# --- Private\ConvertTo-HelpdeskWebPartFragment.ps1 -------------------------------------------

function ConvertTo-HelpdeskWebPartFragment {
    <#
    .SYNOPSIS
        Strips a report down to the markup an HTML web part on a SharePoint page wants.

    .DESCRIPTION
        A web part that renders HTML inline puts it straight into the page. With a whole
        <!doctype html> document the box-sizing reset, the body rules and the :root colour
        variables would apply to SharePoint's own chrome as well as to the report.

        So the fragment carries no doctype, no head and no body, and everything is wrapped in
        .helpdesk-report to give the scoped stylesheet something to bind to.

        The shell test looks for "<head" followed by a space or a close bracket. Matching
        "<head" alone also matches "<header", which every report has.

        The wrapper carries no theme attribute. Colour comes from --theme-* variables that the
        host page can set, so there is nothing here to pin.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Html
    )

    $match = [regex]::Match($Html, '(?s)<body>(?<b>.*)</body>')
    $markup = if ($match.Success) { $match.Groups["b"].Value.Trim() } else { $Html.Trim() }
    $fragment = '<div class="helpdesk-report">' + "`n" + $markup + "`n" + '</div>'

    $problems = @()
    if ([regex]::IsMatch($fragment, '(?i)<!doctype|<html[\s>]|<head[\s>]|<body[\s>]')) { $problems += "document shell" }
    if ([regex]::IsMatch($fragment, '(?i)<style[\s>]|<link[\s>]'))                     { $problems += "styles of its own" }
    if ($problems) {
        throw "Web part fragment still contains $($problems -join ' and '). It would leak into the SharePoint page."
    }

    return ($fragment -replace "`r`n", "`n")
}

# --- Private\Get-HelpdeskFiscalPeriod.ps1 ----------------------------------------------------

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

# --- Private\Get-HelpdeskHttpFailure.ps1 -----------------------------------------------------

function Get-HelpdeskHttpFailure {
    <#
    .SYNOPSIS
        Reads the status code and the detail out of a failed web request.

    .DESCRIPTION
        A failure without a response (unknown host, refused connection) has no Response property,
        and one with an empty body has no ErrorDetails. Reading either directly is a terminating
        error under Set-StrictMode, which would hide the real cause.

    .OUTPUTS
        Status, the HTTP status code or $null, and Detail, the response body or the error message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $response = Get-HelpdeskProperty -Object $ErrorRecord.Exception -Name "Response"
    [pscustomobject]@{
        Status = if ($response) { [int]$response.StatusCode } else { $null }
        Detail = if ($ErrorRecord.ErrorDetails) { $ErrorRecord.ErrorDetails.Message } else { $ErrorRecord.Exception.Message }
    }
}

# --- Private\Get-HelpdeskOption.ps1 ----------------------------------------------------------

function Get-HelpdeskOption {
    <#
    .SYNOPSIS
        One optional setting, or its default when the settings do not hold it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [object]$Default = $null
    )

    $settings = $script:Config
    if (-not $settings) { $settings = Get-HelpdeskReportingSetting }
    return Get-HelpdeskProperty -Object $settings -Name $Name -Default $Default
}

function Test-HelpdeskShowPersonName {
    <#
    .SYNOPSIS
        Whether people may be named in output. Only an explicit true turns this on.

    .DESCRIPTION
        The settings are JSON that people edit by hand, and any non-empty text casts to true, so
        the value is compared as text. A missing or unrecognised value keeps names hidden.
    #>
    [CmdletBinding()]
    param([object]$Settings)

    $value = if ($Settings) { Get-HelpdeskProperty -Object $Settings -Name "ShowPersonNames" } else { Get-HelpdeskOption -Name "ShowPersonNames" }
    return "$value".Trim() -eq "true"
}

function Get-HelpdeskExclusionNote {
    <#
    .SYNOPSIS
        Describes the configured exclusions, so every page states what was left out.

    .OUTPUTS
        One object per exclusion in use, with Title and Text (a sentence each, for the index) and
        Short (a few words, for a footer). Nothing when no exclusion is configured.
    #>
    [CmdletBinding()]
    param()

    $importDate = [string](Get-HelpdeskOption -Name "ImportDate")
    if ($importDate) {
        [pscustomobject]@{
            Title = "Imported tickets are excluded."
            Text  = "Tickets created on $(([datetime]$importDate).ToString("d MMMM yyyy")) came from a bulk import and carry the import moment as their creation date, so every timing derived from them would be meaningless."
            Short = "imported tickets"
        }
    }

    $subcategories = @(Get-HelpdeskOption -Name "ExcludedSubcategories" | Where-Object { $_ })
    if ($subcategories.Count) {
        [pscustomobject]@{
            Title = "Some subcategories are excluded."
            Text  = "They are alerts, not people asking for help: $($subcategories -join ", ")."
            Short = "tickets in $($subcategories -join ", ")"
        }
    }

    $callers = @(Get-HelpdeskOption -Name "ExcludedCallers" | Where-Object { $_ })
    if ($callers.Count) {
        [pscustomobject]@{
            Title = "Machine accounts are excluded."
            Text  = "Tickets raised by mailer daemons, postmaster and other automatic senders are left out."
            Short = "machine-generated tickets"
        }
    }
}

function Get-HelpdeskExclusionSummary {
    <#
    .SYNOPSIS
        The configured exclusions as one sentence, or an empty string when there are none.
    #>
    [CmdletBinding()]
    param()

    $short = @(Get-HelpdeskExclusionNote | ForEach-Object { $_.Short })
    if (-not $short.Count) { return "" }
    return "Excluded throughout: " + ($short -join "; ") + "."
}

function Get-HelpdeskFiscalSpan {
    <#
    .SYNOPSIS
        The months a fiscal year covers, such as "January to December".
    #>
    [CmdletBinding()]
    param()

    $first = [datetime]::new(2000, (Get-HelpdeskFiscalStartMonth), 1)
    return "{0} to {1}" -f $first.ToString("MMMM"), $first.AddMonths(11).ToString("MMMM")
}

function Set-HelpdeskAccentColor {
    <#
    .SYNOPSIS
        Swaps the default accent colours for the configured ones.

    .DESCRIPTION
        The stylesheets are written with the four default values below, so they stay valid CSS that
        can be opened and edited on their own.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Css
    )

    $defaults = [ordered]@{
        AccentColor         = "#475569"
        AccentSoftColor     = "#e2e8f0"
        AccentColorDark     = "#a9b8cc"
        AccentSoftColorDark = "#26313d"
    }
    foreach ($name in $defaults.Keys) {
        $color = [string](Get-HelpdeskOption -Name $name -Default $defaults[$name])
        if ($color -notmatch '^#[0-9a-fA-F]{6}$') { throw "$name must be a colour such as #475569, not '$color'." }
        $Css = $Css.Replace($defaults[$name], $color)
    }
    return $Css
}

function Assert-HelpdeskSetting {
    <#
    .SYNOPSIS
        Stops with the list of settings that are missing, invalid or still a placeholder.

    .DESCRIPTION
        Runs before anything is contacted. All problems are reported at once rather than one per
        attempt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Settings
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $placeholder = 'yourcompany|Your Company|\byour-|YYYY-MM-DD|00000000-0000-0000-0000-'

    foreach ($property in $Settings.PSObject.Properties) {
        foreach ($value in @($property.Value)) {
            if ("$value" -match $placeholder) { $problems.Add("$($property.Name) still holds a placeholder: $value") }
        }
    }

    foreach ($name in @("TopDeskHost", "KeyVaultName", "TopDeskUserSecret", "TopDeskPasswordSecret", "SiteHostName",
                        "SitePath", "LibraryName", "StyledFolder", "WebPartFolder", "HistoryStartsOn")) {
        if (-not "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()) { $problems.Add("$name is missing") }
    }

    # The two sets hold different pages under the same names.
    $folders = @(foreach ($name in "StyledFolder", "WebPartFolder") { "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim(" /") })
    if ($folders[0] -and $folders[0] -eq $folders[1]) { $problems.Add("WebPartFolder must not be the same folder as StyledFolder") }

    # Retention deletes year folders, so a nonsense value must not get that far.
    $retention = 0
    if (-not [int]::TryParse("$(Get-HelpdeskProperty -Object $Settings -Name "RetentionYears")", [ref]$retention) -or $retention -lt 1) {
        $problems.Add("RetentionYears must be a whole number of 1 or more")
    }

    # These would otherwise fail part way through a run, after the first reports are published.
    foreach ($name in @("HistoryStartsOn", "ImportDate")) {
        $value = "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()
        $date = [datetime]::MinValue
        if ($value -and $value -ne "YYYY-MM-DD" -and -not [datetime]::TryParseExact($value, "yyyy-MM-dd",
                [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$date)) {
            $problems.Add("$name must be a date such as 2024-01-31, not '$value'")
        }
    }
    foreach ($name in @("AccentColor", "AccentSoftColor", "AccentColorDark", "AccentSoftColorDark")) {
        $value = Get-HelpdeskProperty -Object $Settings -Name $name
        if ($null -ne $value -and "$value" -notmatch '^#[0-9a-fA-F]{6}$') { $problems.Add("$name must be a colour such as #475569, not '$value'") }
    }

    if (@(Get-HelpdeskProperty -Object $Settings -Name "NotifyTo" | Where-Object { $_ }).Count) {
        foreach ($name in @("AcsEndpoint", "NotifyFrom")) {
            if (-not "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()) { $problems.Add("$name is missing, and NotifyTo has recipients") }
        }
    }

    if ($problems.Count) {
        throw "The settings are not complete, so nothing was contacted:`n  - " + ($problems -join "`n  - ")
    }
}

# --- Private\Get-HelpdeskPanelFact.ps1 -------------------------------------------------------

function Get-HelpdeskPanelFact {
    <#
    .SYNOPSIS
        Reads the headline figures back out of a generated panel.

    .DESCRIPTION
        The index quotes figures from each report it links to. Those figures are taken from the
        report itself rather than recomputed, so an index can never disagree with what it links
        to - which it would eventually do if the two were derived separately.

        Matching is on a SUBSTRING of the tile label, not the whole label, so a label can be
        reworded without emptying the index cards.

        The period is the last part of the masthead line. It is found by position, not by the
        organisation name in front of it, so renaming the organisation does not lose it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Html
    )

    $tiles = @{}
    foreach ($match in [regex]::Matches($Html, '(?s)<span class="n">(?<v>[^<]*)</span><span class="k">(?<k>[^<]*)</span>')) {
        $tiles[$match.Groups["k"].Value] = $match.Groups["v"].Value
    }

    function Find-Tile {
        param([string]$Needle)
        foreach ($key in $tiles.Keys) { if ($key -like "*$Needle*") { return $tiles[$key] } }
        return ""
    }

    [pscustomobject]@{
        Tickets = Find-Tile "requests handled"
        Sla     = Find-Tile "target"
        Resolve = Find-Tile "time to resolve"
        Open    = Find-Tile "still open"
        People  = Find-Tile "people served"
        Period  = ([regex]::Match($Html, '(?s)<span class="eyebrow">(?:(?!</span>).)*&middot; (?<p>[^<&]+)</span>')).Groups["p"].Value.Trim()
    }
}

# --- Private\Get-HelpdeskSecretValue.ps1 -----------------------------------------------------

function Get-HelpdeskSecretValue {
    <#
    .SYNOPSIS
        Reads one Key Vault secret as plain text, over REST.

    .DESCRIPTION
        REST rather than Get-AzKeyVaultSecret, deliberately. The only module this module needs
        is then Az.Accounts, for the token and nothing else: no Az.KeyVault, no
        Microsoft.Graph.Authentication, no version pinning against whatever rollup happens to
        be imported into the Automation account. It also behaves identically on a workstation
        that has never had Az.KeyVault installed.

        A 403 on a freshly granted identity is usually not a missing role. A newly assigned
        role can take hours to reach a managed identity's token, so the message says so rather
        than sending the reader to re-check a grant that is already correct.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    $token = Get-HelpdeskAccessToken -Resource "https://vault.azure.net"
    $uri = "https://{0}.vault.azure.net/secrets/{1}?api-version=7.4" -f $VaultName, [uri]::EscapeDataString($SecretName)

    try {
        $response = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $token" } -Method Get -ErrorAction Stop
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $hint = switch ($status) {
            403 { "The identity has no Key Vault Secrets User role on this secret, or the role was assigned too recently to be in the token yet - that can take hours." }
            404 { "The vault or the secret does not exist under that name." }
            401 { "The token was rejected. Check that the right identity is signed in." }
            default { $failure.Detail }
        }
        throw "Could not read secret '$SecretName' from vault '$VaultName' (HTTP $status). $hint"
    }

    if (-not $response.value) { throw "Secret '$SecretName' returned no value." }
    return [string]$response.value
}

function Get-HelpdeskAccessToken {
    <#
    .SYNOPSIS
        Gets an access token for a resource from the current Azure context.

    .DESCRIPTION
        Get-AzAccessToken changed its return shape: up to Az.Accounts 2.x the token is a plain
        string on .Token, from 3.x onward it is a SecureString unless -AsPlainText is passed,
        and -AsPlainText does not exist on the older builds. Both are handled because the
        bundled rollup in Automation and whatever is on a workstation are rarely the same.

        Tokens are cached per resource until two minutes before expiry. A long backfill can
        otherwise ask for a Graph token hundreds of times.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Resource
    )

    if (-not $script:GraphToken) { $script:GraphToken = @{} }
    $cached = $script:GraphToken[$Resource]
    if ($cached -and $cached.Expires -gt (Get-Date).AddMinutes(2)) {
        return $cached.Token
    }

    $raw = Get-AzAccessToken -ResourceUrl $Resource -ErrorAction Stop
    $value = $raw.Token
    if ($value -is [System.Security.SecureString]) {
        $value = [System.Net.NetworkCredential]::new("", $value).Password
    }

    $expires = (Get-Date).AddMinutes(50)
    if ($raw.PSObject.Properties.Name -contains "ExpiresOn" -and $raw.ExpiresOn) {
        $expires = ([datetimeoffset]$raw.ExpiresOn).LocalDateTime
    }
    $script:GraphToken[$Resource] = @{ Token = [string]$value; Expires = $expires }
    return [string]$value
}

# --- Private\Get-HelpdeskStyleAsset.ps1 ------------------------------------------------------

function Get-HelpdeskStyleAsset {
    <#
    .SYNOPSIS
        Returns one stylesheet asset by name.

    .DESCRIPTION
        The assets are ordinary .css files under config\ so they can be edited as CSS with
        syntax highlighting and diffed sensibly.

        An Automation runbook has no companion files, though: it is a single script. So the
        build step that flattens this module into a runbook writes the same assets into
        $script:EmbeddedStyles first, and this function prefers that when it is populated. The
        module therefore behaves identically whether it was imported from disk or flattened,
        without the CSS having to live inside a PowerShell string during development.

        Line endings are normalised to LF, because the callers look for blocks by pattern and a
        Windows checkout would otherwise not match.

    .PARAMETER Optional
        Return an empty string instead of failing when the asset does not exist.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [switch]$Optional
    )

    if ($script:EmbeddedStyles -and $script:EmbeddedStyles.ContainsKey($Name)) {
        return ([string]$script:EmbeddedStyles[$Name] -replace "`r`n", "`n")
    }

    $assetPath = Join-Path $script:ConfigRoot $Name
    if (-not (Test-Path -LiteralPath $assetPath)) {
        if ($Optional) { return "" }
        throw "Stylesheet asset '$Name' was not found at $assetPath and is not embedded."
    }
    return ([System.IO.File]::ReadAllText($assetPath) -replace "`r`n", "`n")
}

function Remove-HelpdeskCssBlock {
    <#
    .SYNOPSIS
        Removes a CSS at-rule or selector block, including nested braces.

    .DESCRIPTION
        Brace counting rather than a regular expression. A regex that assumes a particular
        amount of leading whitespace can silently leave an entire dark palette in place.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Css,
        [Parameter(Mandatory)][string]$Marker
    )

    while ($true) {
        $start = $Css.IndexOf($Marker)
        if ($start -lt 0) { return $Css }
        $open = $Css.IndexOf("{", $start)
        if ($open -lt 0) { return $Css }

        $depth = 0
        $closed = $false
        for ($index = $open; $index -lt $Css.Length; $index++) {
            if ($Css[$index] -eq "{") { $depth++ }
            elseif ($Css[$index] -eq "}") {
                $depth--
                if ($depth -eq 0) {
                    $Css = $Css.Remove($start, $index - $start + 1)
                    $closed = $true
                    break
                }
            }
        }
        if (-not $closed) { return $Css }
    }
}

# --- Private\Invoke-HelpdeskGraph.ps1 --------------------------------------------------------

function Invoke-HelpdeskGraph {
    <#
    .SYNOPSIS
        One Microsoft Graph call using the current Azure identity.

    .DESCRIPTION
        Plain REST with a token from the Azure context. No Microsoft.Graph.Authentication, and
        therefore no module to import into the Automation account, no version to pin, and
        nothing to drift against the bundled Az rollup.

        A 403 from a site endpoint almost always means one of two things, and the message says
        which to check: the identity has no Sites.Selected application permission, or it has
        the permission but no grant on this particular site. The two are separate steps and
        having only the first is the usual state.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Method = "GET",
        [object]$Body,
        [byte[]]$Content,
        [string]$ContentType = "application/json"
    )

    if ($Uri -notmatch '^https://') { $Uri = "https://graph.microsoft.com/v1.0" + $Uri }
    $token = Get-HelpdeskAccessToken -Resource "https://graph.microsoft.com"
    $headers = @{ Authorization = "Bearer $token" }

    $arguments = @{
        Uri         = $Uri
        Method      = $Method
        Headers     = $headers
        ErrorAction = "Stop"
    }
    if ($Content) {
        $arguments.Body = $Content
        $arguments.ContentType = $ContentType
    }
    elseif ($null -ne $Body) {
        $arguments.Body = ($Body | ConvertTo-Json -Depth 10)
        $arguments.ContentType = "application/json"
    }

    try {
        return Invoke-RestMethod @arguments
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $detail = $failure.Detail
        if ($status -eq 403) {
            throw "Graph refused $Method $Uri (403). Either the identity has no Sites.Selected application permission, or it has the permission but no write grant on this specific site. A grant made in the last few hours may also simply not be in the token yet. $detail"
        }
        if ($status -eq 404) {
            throw "Graph could not find $Uri (404). Check the site path and library name. $detail"
        }
        throw "Graph returned $status for $Method $Uri. $detail"
    }
}

function Resolve-HelpdeskDrive {
    <#
    .SYNOPSIS
        Resolves the site and document library once per session.

    .DESCRIPTION
        If the target is a Teams PRIVATE CHANNEL site, use that site's own path: a private channel
        gets its own site collection, separate from the parent team's. A permission grant on the
        parent does not reach it, and neither does a site lookup by the parent's path.
    #>
    [CmdletBinding()]
    param()

    if ($script:SiteId -and $script:DriveId) {
        return [pscustomobject]@{ SiteId = $script:SiteId; DriveId = $script:DriveId }
    }
    if (-not $script:Config) { throw "Not connected. Call Connect-HelpdeskReporting first." }

    $sitePath = $script:Config.SitePath.Trim("/")
    $site = Invoke-HelpdeskGraph -Uri "/sites/$($script:Config.SiteHostName):/$($sitePath)"
    $script:SiteId = $site.id
    Write-Verbose "site: $($site.displayName) ($($site.id))"

    $drives = Invoke-HelpdeskGraph -Uri "/sites/$($script:SiteId)/drives"
    $wanted = $script:Config.LibraryName
    $drive = @($drives.value | Where-Object { $_.name -eq $wanted }) | Select-Object -First 1
    if (-not $drive) {
        # "Documents" and "Shared Documents" are the same library under two names depending on
        # where you look, so fall back to the site's default document library rather than
        # failing on a naming difference.
        $drive = @($drives.value | Where-Object { $_.driveType -eq "documentLibrary" }) | Select-Object -First 1
    }
    if (-not $drive) { throw "No document library found on $($script:Config.SitePath)." }

    $script:DriveId = $drive.id
    Write-Verbose "library: $($drive.name) ($($drive.id))"
    return [pscustomobject]@{ SiteId = $script:SiteId; DriveId = $script:DriveId }
}

# --- Private\Invoke-HelpdeskStore.ps1 --------------------------------------------------------

<#
    Where published files actually go.

    Two destinations, chosen by $script:LocalRoot:

      unset   Microsoft Graph, into the SharePoint document library. What the runbook does.

      set     a folder on disk. Used to preview a run without publishing anything, or for a
              manual rebuild from a workstation, pointed at the synced copy of the same library so
              OneDrive carries the result up. A person's token is a DIFFERENT identity from the
              managed identity and usually has no grant on the site through Graph.

    Everything above this layer is written once and works either way.
#>

function Get-HelpdeskStoredFile {
    <#
    .SYNOPSIS
        Reads one published file back, or $null when it does not exist.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )

    if ($script:LocalRoot) {
        $full = Join-Path $script:LocalRoot ($Path -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full)) { return $null }
        return (Get-Content -LiteralPath $full -Raw | ConvertFrom-Json)
    }
    return Get-HelpdeskPublishedFile -Path $Path
}

function Save-HelpdeskStoredFile {
    <#
    .SYNOPSIS
        Writes a set of library-relative paths to whichever destination is configured.

    .DESCRIPTION
        Always UTF-8 WITHOUT a byte order mark. A BOM at the head of an HTML file shows up as a
        stray character in some viewers and breaks a strict parser.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Files,
        [Parameter(Mandatory)][string]$RootFolder
    )

    if (-not $script:LocalRoot) {
        return Publish-HelpdeskReport -Files $Files -RootFolder $RootFolder -Confirm:$false
    }

    $written = [System.Collections.Generic.List[object]]::new()
    $encoding = [System.Text.UTF8Encoding]::new($false)
    foreach ($key in @($Files.Keys)) {
        $relative = ($RootFolder.Trim("/") + "/" + $key.TrimStart("/")) -replace "/", "\"
        $full = Join-Path $script:LocalRoot $relative
        # .NET writes the file below, and .NET knows nothing of -WhatIf.
        if (-not $PSCmdlet.ShouldProcess($full, "write")) {
            $written.Add([pscustomobject]@{ Path = ($relative -replace "\\", "/"); Bytes = 0; Status = "skipped"; WebUrl = $null })
            continue
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
        $bytes = $encoding.GetBytes([string]$Files[$key])
        [System.IO.File]::WriteAllBytes($full, $bytes)
        $written.Add([pscustomobject]@{ Path = ($relative -replace "\\", "/"); Bytes = $bytes.Length; Status = "written"; WebUrl = $null })
    }
    return $written.ToArray()
}

function Get-HelpdeskStoredYear {
    <#
    .SYNOPSIS
        The fiscal year folders already present in the archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootFolder
    )

    if ($script:LocalRoot) {
        $full = Join-Path $script:LocalRoot $RootFolder
        if (-not (Test-Path -LiteralPath $full)) { return @() }
        return @(Get-ChildItem -LiteralPath $full -Directory | Where-Object { $_.Name -match '^FY\d{4}$' } | ForEach-Object { $_.Name } | Sort-Object)
    }
    return Get-HelpdeskPublishedYear -RootFolder $RootFolder
}

function Remove-HelpdeskStoredFolder {
    <#
    .SYNOPSIS
        Deletes one year folder, for retention.

    .DESCRIPTION
        Retention is the only thing in this module that deletes anything, so it refuses any name
        that is not a fiscal year folder. An off-by-one in a retention window should cost a year
        of reports at worst, not the library.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$RootFolder,
        [Parameter(Mandatory)][string]$FolderName
    )

    if ($FolderName -notmatch '^FY\d{4}$') {
        throw "Retention will only remove a fiscal year folder such as FY2026, and was asked to remove '$FolderName'."
    }
    if ($script:LocalRoot) {
        $full = Join-Path (Join-Path $script:LocalRoot $RootFolder) $FolderName
        if ((Test-Path -LiteralPath $full) -and $PSCmdlet.ShouldProcess($full, "delete folder and all reports in it")) { [System.IO.Directory]::Delete($full, $true) }
        return
    }
    Remove-HelpdeskPublishedFolder -RootFolder $RootFolder -FolderName $FolderName -Confirm:$false
}

# --- Private\Invoke-TopDeskRequest.ps1 -------------------------------------------------------

function Invoke-TopDeskRequest {
    <#
    .SYNOPSIS
        One GET against the TOPdesk API, with the status codes this API actually uses.

    .DESCRIPTION
        Three response codes matter and only one of them is obvious:

            200  the last page of a result set
            206  a partial page, so there is more to come
            204  past the end of the feed entirely, with NO body

        The 204 is the trap. Both the incidents and the persons endpoints answer 204 rather
        than an empty array once the offset runs past the end, and treating that as an error
        makes an extract look truncated. It is returned here as $null, which
        the paging loops read as "stop".

        Returns the deserialised body, or $null at end of feed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$PassThruStatus
    )

    if (-not $script:TopDeskAuth) { throw "Not connected. Call Connect-HelpdeskReporting first." }

    $uri = $script:TopDeskBase + $Path
    $headers = @{
        Authorization = $script:TopDeskAuth
        Accept        = "application/json"
    }

    try {
        $response = Invoke-WebRequest -Uri $uri -Headers $headers -Method Get -ErrorAction Stop
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $detail = $failure.Detail
        switch ($status) {
            401 { throw "TOPdesk rejected the credentials (401). The application password is wrong or expired." }
            403 { throw "TOPdesk accepted the credentials but refused the call (403). The operator lacks the API permission for $Path." }
            400 { throw "TOPdesk rejected the request (400) for $Path. $detail" }
            default { throw "TOPdesk returned $status for $Path. $detail" }
        }
    }

    $statusCode = [int]$response.StatusCode
    if ($statusCode -eq 204) { return $null }

    $body = $null
    if ($response.Content) { $body = $response.Content | ConvertFrom-Json }

    if ($PassThruStatus) {
        return [pscustomobject]@{ Status = $statusCode; Body = $body }
    }
    return $body
}

# --- Private\New-HelpdeskIndexCard.ps1 -------------------------------------------------------

function New-HelpdeskIndexCard {
    <#
    .SYNOPSIS
        One card on an index page.

    .DESCRIPTION
        Chips with no value are dropped rather than rendered empty. Rendering
        the chip anyway would leave a card that reads "open" with nothing in front of it.

        The href is escaped PER PATH SEGMENT. Escaping the whole path turns the separator into
        %2F and breaks every link into a subfolder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Href,
        [Parameter(Mandatory)][string]$Label,
        [string]$Note,
        [object]$Fact
    )

    $chips = @()
    if ($Fact) {
        $properties = @($Fact.PSObject.Properties.Name)
        if ($properties -contains "Tickets" -and $Fact.Tickets) { $chips += "<span><b>$($Fact.Tickets)</b> tickets</span>" }
        if ($properties -contains "Sla"     -and $Fact.Sla)     { $chips += "<span><b>$($Fact.Sla)</b> in target</span>" }
        if ($properties -contains "Resolve" -and $Fact.Resolve) { $chips += "<span><b>$($Fact.Resolve)</b> to resolve</span>" }
        if ($properties -contains "Open"    -and $Fact.Open)    { $chips += "<span><b>$($Fact.Open)</b> open</span>" }
    }

    $escapedHref = (($Href -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $noteHtml = if ($Note) { '<p class="note">' + [System.Net.WebUtility]::HtmlEncode($Note) + '</p>' } else { "" }

    '      <a class="card" href="' + $escapedHref + '">' + "`n" +
    '        <span class="card-label">' + [System.Net.WebUtility]::HtmlEncode($Label) + '</span>' + "`n" +
    "        $noteHtml" + "`n" +
    '        <span class="card-figures">' + ($chips -join "") + '</span>' + "`n" +
    '      </a>'
}

function Get-HelpdeskYearPageName {
    <#
    .SYNOPSIS
        The file name of a year's index page.

    .DESCRIPTION
        "Year 2026.html", not "index.html". SharePoint builds its breadcrumb from file names, so
        an archive where the top index and every year index are called index.html would read
        "index > index > 2026 Q1". Naming them for what they are fixes the trail without any
        SharePoint configuration.

        Not "2026.html" either: inside a folder already called 2026, that reads as a duplicate and
        sorts next to the reports rather than above them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label
    )
    return ($script:YearPageFormat -f $Label)
}

function New-HelpdeskDocument {
    <#
    .SYNOPSIS
        Wraps body markup in the document shell the archive uses.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$CssHref,
        [Parameter(Mandatory)][string]$Body
    )

    $document = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>$Title</title>
<link rel="stylesheet" href="$CssHref">
</head>
<body>
$Body
</body>
</html>
"@
    return ($document -replace "`r`n", "`n")
}

# --- Public\Connect-HelpdeskReporting.ps1 ---------------------------------------------------

function Connect-HelpdeskReporting {
    <#
    .SYNOPSIS
        Establishes the TOPdesk and Microsoft Graph credentials for the session.

    .DESCRIPTION
        Two identities are involved and they are not interchangeable:

          TOPdesk   an operator login plus an application password, held in Key Vault. TOPdesk
                    has no support for federated or managed identity sign-in, so a secret is
                    unavoidable; keeping it in Key Vault means it is never in the runbook.

          Graph     the managed identity itself, used to read Key Vault and to write to
                    SharePoint. Nothing is stored for this one.

        The runbook signs in with Connect-AzAccount -Identity. That is the system-assigned identity
        of the Automation account, or the user-assigned one whose client id is in
        ManagedIdentityClientId.

        Interactively, an existing Az context is reused, so the module can be driven from a
        workstation for a backfill without any of the Automation plumbing.

    .PARAMETER Settings
        Settings object from Get-HelpdeskReportingSetting. Read from config when omitted.

    .PARAMETER ManagedIdentity
        Sign in as the managed identity. The runbook does.

    .PARAMETER TopDeskCredential
        Supplies the TOPdesk operator and application password directly, bypassing Key Vault.
        For local testing only.
    #>
    [CmdletBinding()]
    param(
        [psobject]$Settings,
        [pscredential]$TopDeskCredential,
        [switch]$ManagedIdentity
    )

    if (-not $Settings) { $Settings = Get-HelpdeskReportingSetting }
    Assert-HelpdeskSetting -Settings $Settings
    $script:Config = $Settings

    # --- Azure context --------------------------------------------------------------------
    $clientId = "$(Get-HelpdeskProperty -Object $Settings -Name "ManagedIdentityClientId")".Trim()
    $context = if ($ManagedIdentity) { $null } else { Get-AzContext -ErrorAction SilentlyContinue }
    if (-not $context) {
        if (-not $ManagedIdentity) { throw "Not signed in to Azure. Run Connect-AzAccount first." }
        $identity = if ($clientId) { @{ AccountId = $clientId } } else { @{} }
        Write-Verbose "Signing in with the $(if ($clientId) { "user-assigned" } else { "system-assigned" }) managed identity"
        $null = Connect-AzAccount -Identity @identity -ErrorAction Stop
        $context = Get-AzContext
    }
    # An identity without a role on a subscription signs in without one.
    $subscription = [string](Get-HelpdeskProperty -Object (Get-HelpdeskProperty -Object $context -Name "Subscription") -Name "Name")
    # A sign-in name can be a person's, here and in the TOPdesk login returned below.
    $showNames = Test-HelpdeskShowPersonName -Settings $Settings
    $account = if ($showNames) { $context.Account.Id } else { "(hidden)" }
    Write-Verbose "Azure context: $account in $subscription"

    # --- TOPdesk credentials ---------------------------------------------------------------
    if ($TopDeskCredential) {
        $operator = $TopDeskCredential.UserName
        $password = $TopDeskCredential.GetNetworkCredential().Password
    }
    else {
        $operator = Get-HelpdeskSecretValue -VaultName $Settings.KeyVaultName -SecretName $Settings.TopDeskUserSecret
        $password = Get-HelpdeskSecretValue -VaultName $Settings.KeyVaultName -SecretName $Settings.TopDeskPasswordSecret
    }
    if (-not $operator -or -not $password) {
        throw "TOPdesk credentials could not be read from Key Vault $($Settings.KeyVaultName)."
    }

    $pair = "{0}:{1}" -f $operator, $password
    $script:TopDeskAuth = "Basic " + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pair))
    $script:TopDeskBase = "https://" + $Settings.TopDeskHost.TrimEnd("/").Replace("https://", "").Replace("http://", "")

    # Prove the credential now rather than half way through a pull. A 401 here is a bad or
    # expired application password; a 403 is an operator without the reporting permission.
    $probe = Invoke-TopDeskRequest -Path "/tas/api/incidents?page_size=1"
    if ($null -eq $probe) {
        throw "TOPdesk returned no incidents at all for the probe request. Check the operator's filters."
    }

    [pscustomobject]@{
        TopDeskHost = $Settings.TopDeskHost
        Operator    = if ($showNames) { $operator } else { "(hidden)" }
        Account     = $account
        Subscription = $subscription
    }
}

# --- Public\Get-HelpdeskBackfillPeriod.ps1 --------------------------------------------------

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

# --- Public\Get-HelpdeskDuePeriod.ps1 -------------------------------------------------------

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

# --- Public\Get-HelpdeskPerson.ps1 ----------------------------------------------------------

function Get-HelpdeskPerson {
    <#
    .SYNOPSIS
        Pulls the TOPdesk person register, which supplies the per-head denominators.

    .DESCRIPTION
        The register can hold two populations that must not be added together: staff, who have
        both a site and a network login, and external contacts, who have neither. Dividing ticket
        volume by the whole register would understate load per head, so only people with a login
        AND a site count as staff.

        This endpoint answers 204 past the end of the feed exactly as the incidents endpoint
        does, so the same paging rules apply.
    #>
    [CmdletBinding()]
    param()

    $collected = [System.Collections.Generic.List[object]]::new()
    $offset = 0
    while ($true) {
        $path = "/tas/api/persons?page_size={0}&start={1}" -f $script:PageSize, $offset
        $result = Invoke-TopDeskRequest -Path $path -PassThruStatus
        if ($null -eq $result) { break }
        $batch = @($result.Body)
        if ($batch.Count -eq 0) { break }
        foreach ($person in $batch) { $collected.Add($person) }
        if ($result.Status -eq 200) { break }
        $offset += $script:PageSize
        if ($offset -gt 100000) { throw "Paged past 100,000 persons. The feed is not terminating." }
    }

    $rows = foreach ($person in $collected) {
        [pscustomobject]@{
            Name     = Get-HelpdeskName $person
            Branch   = Get-HelpdeskName (Get-HelpdeskProperty -Object $person -Name "branch")
            Login    = [string](Get-HelpdeskProperty -Object $person -Name "networkLoginName" -Default "")
            Email    = [string](Get-HelpdeskProperty -Object $person -Name "email" -Default "")
            Archived = [bool](Get-HelpdeskProperty -Object $person -Name "archived" -Default $false)
        }
    }
    $rows = @($rows)
    Write-Verbose ("persons: {0} total, {1} staff with a site and a login" -f $rows.Count,
        @($rows | Where-Object { $_.Branch -and $_.Login }).Count)
    return $rows
}

# --- Public\Get-HelpdeskReportStyle.ps1 -----------------------------------------------------

function Get-HelpdeskReportStyle {
    <#
    .SYNOPSIS
        Returns the shared stylesheet, either for the browsable archive or scoped for a
        SharePoint web part.

    .DESCRIPTION
        One stylesheet, held once. Embedding it in every report would repeat it once per file;
        linking one copy from assets\ leaves the folder just as portable as a unit.

        Two variants come out of the same source:

          Archive   the full sheet, light and dark palettes, and the font faces from
                    config\fonts-embedded.css when that optional file exists. For files opened
                    from the library or the filesystem.

          WebPart   scoped to .helpdesk-report, with no colour mode of its own. For an HTML web
                    part on a SharePoint page.

        In the web part variant every rule is confined to the report root, because a reset, body
        rules or :root variables would otherwise restyle SharePoint's own chrome. And
        prefers-color-scheme follows the reader's operating system, so a report embedded in a light
        SharePoint page would render dark for anyone whose machine is set that way.

    .PARAMETER Variant
        Archive or WebPart.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet("Archive", "WebPart")]
        [string]$Variant = "Archive"
    )

    $panel = Get-HelpdeskStyleAsset -Name "panel.css"

    if ($Variant -eq "Archive") {
        $reset = @'
/* Standalone reset - these pages are opened from a document library, not injected into a host page. */
*, *::before, *::after { box-sizing: border-box; }
html { color-scheme: light dark; -webkit-text-size-adjust: 100%; }
body { margin: 0; }
img { max-width: 100%; height: auto; }
'@
        $fonts = Get-HelpdeskStyleAsset -Name "fonts-embedded.css" -Optional
        $indexRules = @'

/* Index pages: the report cards and the year cards. */
.cards { display: grid; gap: 1px; grid-template-columns: repeat(auto-fill, minmax(250px, 1fr)); background: var(--surface); border: 1px solid var(--rule); }
.card { background: var(--surface); box-shadow: 0 0 0 1px var(--rule); padding: 15px 17px; display: flex; flex-direction: column; gap: 5px; text-decoration: none; color: inherit; }
.card:hover, .card:focus-visible { background: var(--accent-soft); }
.card-label { font-family: var(--font-heading); font-weight: 600; font-size: 1.02rem; color: var(--accent); }
.card .note { font-size: 0.82rem; color: var(--ink-soft); margin: 0; }
.card-figures { display: flex; flex-wrap: wrap; gap: 3px 13px; margin-top: 3px; font-size: 0.78rem; color: var(--ink-faint); }
.card-figures b { font-family: var(--font-mono); color: var(--ink); font-weight: 500; font-variant-numeric: tabular-nums; }
.crumb { font-size: 0.8rem; color: var(--ink-faint); }
.crumb a { color: var(--accent); }

/* Last, so that paper gets these rules and the light palette in either colour mode. */
@media print {
  :root, :root:not([data-theme="light"]), :root[data-theme="dark"] {
    --ground: #ffffff; --surface: #ffffff; --surface-alt: #f2f2f4;
    --ink: #1f2328; --ink-soft: #414a56; --ink-faint: #5f6875;
    --rule: #cdd2d9; --rule-strong: #a3abb6; --accent: #475569; --accent-soft: #e2e8f0;
    --good: #1f5c23; --good-soft: #e6f2e6; --warn: #6b4400; --warn-soft: #fbf0da;
    --bad: #8c1d18; --bad-soft: #f9e5e4;
  }
  body { padding-block: 0 0; font-size: 11pt; }
  .wrap { max-width: none; }
  .panel, .chart, .scroll, .kpis, .asks { break-inside: avoid; }
  h2, h3 { break-after: avoid; }
  .scroll { overflow: visible; }
  a { color: var(--ink); text-decoration: underline; }
  @page { margin: 14mm; }
}
'@
        return Set-HelpdeskAccentColor -Css (($reset + "`n" + $fonts + "`n" + $panel + "`n" + $indexRules) -replace "`r`n", "`n")
    }

    # --- web part variant --------------------------------------------------------------------
    # Two rules drive everything here:
    #
    #   1. Every colour comes from a --theme-* variable with a literal fallback. A host page or web
    #      part that sets those variables controls the colours, dark mode included. One that does
    #      not gets the light fallbacks.
    #
    #   2. prefers-color-scheme is not used, so both dark blocks are removed. It follows the
    #      operating system, which can disagree with the page the report is shown on.
    $panel = Remove-HelpdeskCssBlock -Css $panel -Marker "@media (prefers-color-scheme: dark)"
    $panel = Remove-HelpdeskCssBlock -Css $panel -Marker ':root[data-theme="dark"]'

    # The palette, rebuilt on tokens. Fallbacks are the light values, so a missing token degrades
    # to something readable rather than to nothing.
    #
    # The three "soft" fills have no token of their own, so they are mixed from the colour they
    # tint. color-mix resolves against whatever the token currently is, which means they follow
    # the mode too - a fixed pale green would glare on a dark background.
    $tokenPalette = @'
  :root {
    --ground: var(--theme-bg, #f5f5f6);
    --surface: var(--theme-bg-elevated, #ffffff);
    --surface-alt: var(--theme-table-header-bg, #ececef);
    --ink: var(--theme-text, #1f2328);
    --ink-soft: var(--theme-text-muted, #4b5563);
    --ink-faint: var(--theme-text-faint, #646b78);
    --rule: var(--theme-border, #d9dce1);
    --rule-strong: var(--theme-border-strong, #b4b9c2);
    --accent: var(--theme-link, #475569);
    --accent-soft: var(--theme-table-stripe-bg, #e2e8f0);
    --good: var(--theme-color-green, #2e7d32);
    --warn: var(--theme-color-orange, #8f5b00);
    --bad: var(--theme-color-red, #b3261e);
    --good-soft: color-mix(in srgb, var(--theme-color-green, #2e7d32) 14%, transparent);
    --warn-soft: color-mix(in srgb, var(--theme-color-orange, #8f5b00) 14%, transparent);
    --bad-soft: color-mix(in srgb, var(--theme-color-red, #b3261e) 14%, transparent);
    --font-heading: var(--theme-font-heading, 'Segoe UI', system-ui, sans-serif);
    --font-body: var(--theme-font-body, 'Segoe UI', system-ui, sans-serif);
    --font-mono: var(--theme-font-mono, Consolas, 'Courier New', monospace);
  }
'@
    $lightPalette = [regex]::Match($panel, '(?s)  :root \{.*?\n  \}\n')
    if (-not $lightPalette.Success) { throw "Could not find the light palette block to replace." }
    $panel = $panel.Remove($lightPalette.Index, $lightPalette.Length).Insert($lightPalette.Index, ($tokenPalette -replace "`r`n", "`n") + "`n")

    $panel += @'

  .cards { display: grid; gap: 1px; grid-template-columns: repeat(auto-fill, minmax(250px, 1fr)); background: var(--surface); border: 1px solid var(--rule); }
  .card { background: var(--surface); box-shadow: 0 0 0 1px var(--rule); padding: 15px 17px; display: flex; flex-direction: column; gap: 5px; text-decoration: none; color: inherit; }
  .card:hover, .card:focus-visible { background: var(--accent-soft); }
  .card-label { font-family: var(--font-heading); font-weight: 600; font-size: 1.02rem; color: var(--accent); }
  .card .note { font-size: 0.82rem; color: var(--ink-soft); margin: 0; }
  .card-figures { display: flex; flex-wrap: wrap; gap: 3px 13px; margin-top: 3px; font-size: 0.78rem; color: var(--ink-faint); }
  .card-figures b { font-family: var(--font-mono); color: var(--ink); font-weight: 500; }
'@

    $scoped = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($panel -split "`n")) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("/*") -or $trimmed.StartsWith("*") -or $trimmed -eq "}" -or $trimmed.StartsWith("@")) {
            $scoped.Add($line); continue
        }
        if ($trimmed -match '^\s*:root\b') { $scoped.Add(($line -replace ':root', '.helpdesk-report')); continue }
        if ($trimmed -match '^[^{]+\{') {
            $selectorPart = $line.Substring(0, $line.IndexOf('{'))
            $rest = $line.Substring($line.IndexOf('{'))
            $selectors = ($selectorPart -split ',' | ForEach-Object {
                $selector = $_.Trim()
                if (-not $selector) { return }
                if ($selector.StartsWith('.helpdesk-report')) { $selector } else { ".helpdesk-report $selector" }
            }) -join ', '
            $scoped.Add("$selectors $rest"); continue
        }
        $scoped.Add($line)
    }

    $header = "/* Helpdesk reports - one stylesheet for every page.`n" +
              "`n" +
              "   Every colour comes from a --theme-* variable with a literal fallback, so the page that`n" +
              "   hosts the report can set the colours. There is deliberately no prefers-color-scheme`n" +
              "   rule - that follows the operating system, which can disagree with the page. */`n`n"
    # background and color come from the variables, NOT from literals. This rule is emitted before the
    # palette and nothing later sets background on .helpdesk-report, so a literal here would win
    # permanently.
    $root = ".helpdesk-report { display: block; background: var(--ground); color: var(--ink); font-family: var(--theme-font-body, 'Segoe UI', system-ui, sans-serif); font-size: 16px; line-height: 1.6; padding: 4px 0 40px; }`n" +
            ".helpdesk-report *, .helpdesk-report *::before, .helpdesk-report *::after { box-sizing: border-box; }`n"
    return Set-HelpdeskAccentColor -Css (($header + $root + ($scoped -join "`n")) -replace "`r`n", "`n")
}

# --- Public\Get-HelpdeskReportingSetting.ps1 ------------------------------------------------

function Get-HelpdeskReportingSetting {
    <#
    .SYNOPSIS
        Reads the installation settings.

    .DESCRIPTION
        The runbook reads them from the Automation variable HelpdeskReporting-Config, which holds
        the JSON text of a filled-in HelpdeskReporting.settings.example.json. The Deploy to Azure
        button writes it. The runbook itself holds no settings, so one published file fits everybody.

        The module on a workstation reads the same JSON from
        config\HelpdeskReporting.settings.json.

    .PARAMETER Override
        A hashtable of settings to apply last, for tests and one-off runs.
    #>
    [CmdletBinding()]
    param(
        [hashtable]$Override
    )

    if ($script:EmbeddedStyles) {
        try { $value = Get-AutomationVariable -Name $script:SettingsVariable -ErrorAction Stop }
        catch { throw "The Automation variable $($script:SettingsVariable) could not be read. It holds the settings as JSON text. $($_.Exception.Message)" }
        # A variable that was created as an object comes back as one rather than as text.
        $text = if ($null -eq $value) { "" } elseif ($value -is [string]) { $value } else { ConvertTo-Json -InputObject $value -Depth 8 }
        $source = "The Automation variable $($script:SettingsVariable)"
    }
    else {
        $settingsPath = Join-Path $script:ConfigRoot "HelpdeskReporting.settings.json"
        if (-not (Test-Path -LiteralPath $settingsPath)) {
            throw "Settings file not found at $settingsPath. Copy HelpdeskReporting.settings.example.json to that name and fill it in."
        }
        $text = Get-Content -LiteralPath $settingsPath -Raw
        $source = "The settings file $settingsPath"
    }
    if ([string]::IsNullOrWhiteSpace($text)) { throw "$source is empty." }
    try { $settings = $text | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "$source is not valid JSON: $($_.Exception.Message)" }

    if ($Override) {
        foreach ($key in $Override.Keys) {
            if ($settings.PSObject.Properties.Name -contains $key) { $settings.$key = $Override[$key] }
            else { $settings | Add-Member -NotePropertyName $key -NotePropertyValue $Override[$key] -Force }
        }
    }

    return $settings
}

# --- Public\Get-HelpdeskTicket.ps1 ----------------------------------------------------------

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

# --- Public\Invoke-HelpdeskReportRun.ps1 ----------------------------------------------------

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

# --- Public\New-HelpdeskIndex.ps1 -----------------------------------------------------------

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

# --- Public\New-HelpdeskPanel.ps1 -----------------------------------------------------------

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

# --- Public\Publish-HelpdeskReport.ps1 ------------------------------------------------------

function Publish-HelpdeskReport {
    <#
    .SYNOPSIS
        Uploads generated files to the SharePoint document library.

    .DESCRIPTION
        Takes an ordered map of library-relative path to content and writes each one. Folders
        are created implicitly by the path-addressed upload, so the tree does not have to be
        walked or pre-created.

        Everything published here is small, so a simple content PUT is enough and no upload session
        is needed.

        Content is written as UTF-8 WITHOUT a byte order mark. A BOM at the start of an HTML
        file is rendered as a stray character by some viewers and breaks a strict parser.

    .PARAMETER Files
        Hashtable or ordered dictionary of library-relative path to string content.

    .PARAMETER RootFolder
        Folder inside the library that all paths are relative to.

    .PARAMETER WhatIf
        Report what would be written without writing it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Files,
        [Parameter(Mandatory)][string]$RootFolder
    )

    $drive = Resolve-HelpdeskDrive
    $written = [System.Collections.Generic.List[object]]::new()
    $encoding = [System.Text.UTF8Encoding]::new($false)

    foreach ($key in @($Files.Keys)) {
        $relativePath = ($RootFolder.Trim("/") + "/" + $key.TrimStart("/")) -replace "\\", "/"
        $encodedPath = (($relativePath -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
        $uri = "/drives/$($drive.DriveId)/root:/$($encodedPath):/content"

        if (-not $PSCmdlet.ShouldProcess($relativePath, "upload")) {
            $written.Add([pscustomobject]@{ Path = $relativePath; Bytes = 0; Status = "skipped" })
            continue
        }

        $bytes = $encoding.GetBytes([string]$Files[$key])
        $contentType = if ($key -like "*.css") { "text/css" } elseif ($key -like "*.json") { "application/json" } else { "text/html" }
        $result = Invoke-HelpdeskGraph -Uri $uri -Method "PUT" -Content $bytes -ContentType $contentType
        $written.Add([pscustomobject]@{ Path = $relativePath; Bytes = $bytes.Length; Status = "written"; WebUrl = $result.webUrl })
        Write-Verbose ("wrote {0} ({1:N0} bytes)" -f $relativePath, $bytes.Length)
    }

    return $written.ToArray()
}

function Get-HelpdeskPublishedFile {
    <#
    .SYNOPSIS
        Reads one file back out of the library, or $null when it does not exist.

    .DESCRIPTION
        Used for the facts store. A missing store is the normal state on a first run, so a 404
        is an answer rather than an error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )

    $drive = Resolve-HelpdeskDrive
    $encodedPath = (($Path.Trim("/") -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
    try {
        return Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath):/content"
    }
    catch {
        if ($_.Exception.Message -match "\(404\)") { return $null }
        throw
    }
}

function Get-HelpdeskPublishedYear {
    <#
    .SYNOPSIS
        Lists the year folders already present in the archive.

    .DESCRIPTION
        Used to tell "the archive is empty" apart from "the facts store is missing". Those
        need opposite responses and look identical from the store alone.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootFolder
    )

    $drive = Resolve-HelpdeskDrive
    $encodedPath = (($RootFolder.Trim("/") -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
    try {
        $children = Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath):/children?`$select=name,folder&`$top=200"
    }
    catch {
        if ($_.Exception.Message -match "\(404\)") { return @() }
        throw
    }
    return @($children.value | Where-Object { $_.name -match '^FY\d{4}$' } | ForEach-Object { $_.name } | Sort-Object)
}

function Remove-HelpdeskPublishedFolder {
    <#
    .SYNOPSIS
        Deletes a folder from the library, for retention.

    .DESCRIPTION
        Retention is the only thing in this module that deletes anything, so it names exactly
        what it is deleting and refuses anything that is not a year folder. An off-by-one in a
        retention window should cost a year of reports at worst, not the library.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = "High")]
    param(
        [Parameter(Mandatory)][string]$RootFolder,
        [Parameter(Mandatory)][string]$FolderName
    )

    if ($FolderName -notmatch '^FY\d{4}$') {
        throw "Retention will only remove a fiscal year folder such as FY2026, and was asked to remove '$FolderName'."
    }

    $drive = Resolve-HelpdeskDrive
    $relativePath = $RootFolder.Trim("/") + "/" + $FolderName
    $encodedPath = (($relativePath -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"

    if (-not $PSCmdlet.ShouldProcess($relativePath, "delete folder and all reports in it")) { return }
    Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath)" -Method "DELETE" | Out-Null
    Write-Verbose "removed $relativePath"
}

# --- Public\Send-HelpdeskReportNotice.ps1 ---------------------------------------------------

function Send-HelpdeskReportNotice {
    <#
    .SYNOPSIS
        Emails the configured recipients that a refresh has happened, with links to what changed.

    .DESCRIPTION
        Sent through Azure Communication Services. The sender must be a registered MailFrom on a
        verified domain or the send is rejected outright. No mail is sent while NotifyTo is empty.

        Only sent when something was actually generated. A run that finds nothing due is the
        normal state for a rerun, and a mail saying "nothing happened" trains people to ignore
        the ones that matter.

        With ReportLandingUrl set, every link goes through that page, which must host a web part that
        renders the fragment named by a query parameter, so one address reaches the whole archive:

            <page>                                     the home page
            <page>?doc=FY2026/2026-12%20December.html  one report

        Both halves are configurable: ReportLandingUrl is the page, ReportDocParameter is the
        query parameter it reads.

        With no landing page configured the mail falls back to the webUrl Graph returned for
        each uploaded file - correct, but the unstyled view.

    .PARAMETER Result
        The object returned by Invoke-HelpdeskReportRun.

    .PARAMETER Settings
        Settings object. Read from config when omitted.

    .PARAMETER WhatIf
        Build the message and report it without sending.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object]$Result,
        [psobject]$Settings
    )

    if (-not $Settings) { $Settings = $script:Config }
    if (-not $Settings) { $Settings = Get-HelpdeskReportingSetting }

    $recipients = @($Settings.NotifyTo | Where-Object { $_ })
    if (-not $recipients.Count) {
        Write-Verbose "no recipients configured; not sending"
        return $null
    }
    if (-not @($Result.Generated).Count) {
        Write-Verbose "nothing was generated; not sending"
        return $null
    }

    # A mail address names its owner, so the recipients are only counted back to the caller.
    $shownRecipients = if (Test-HelpdeskShowPersonName -Settings $Settings) { $recipients } else { "$($recipients.Count) recipient(s)" }

    # --- where to send people ---------------------------------------------------------------
    # A landing page takes the folder-relative path of a fragment as a query parameter and renders
    # it in place, so one page address plus a parameter reaches any report in the archive. Linking
    # to the raw file instead opens SharePoint's own file viewer.
    $landingUrl = [string]$Settings.ReportLandingUrl
    $docParameter = [string](Get-HelpdeskProperty -Object $Settings -Name "ReportDocParameter" -Default "doc")

    function Get-ReportLink {
        param([string]$RelativePath)
        if (-not $landingUrl) { return $null }
        # Per segment, so the separators survive: escaping the whole path turns "/" into %2F.
        $encoded = (($RelativePath -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        $separator = if ($landingUrl.Contains("?")) { "&" } else { "?" }
        return "{0}{1}{2}={3}" -f $landingUrl, $separator, $docParameter, $encoded
    }

    # --- what changed --------------------------------------------------------------------------
    $rows = foreach ($period in @($Result.Generated)) {
        $href = Get-ReportLink -RelativePath ("{0}/{1}" -f $period.Folder, $period.File)
        if (-not $href) {
            # No landing page configured, so fall back to the file Graph actually wrote.
            $published = @($Result.Published | Where-Object { $_.Path -like "*$($period.File)" }) | Select-Object -First 1
            if ($published -and $published.PSObject.Properties.Name -contains "WebUrl") { $href = [string]$published.WebUrl }
        }
        $label = [System.Net.WebUtility]::HtmlEncode($period.Name)
        $nameCell = if ($href) { '<a href="' + [System.Net.WebUtility]::HtmlEncode($href) + '">' + $label + '</a>' } else { $label }
        $window = [System.Net.WebUtility]::HtmlEncode([string]$period.Period)
        "<tr><td>$($period.Kind)</td><td><strong>$nameCell</strong></td><td>$window</td>" +
        "<td align=`"right`">$($period.Tickets)</td><td align=`"right`">$($period.Sla)</td>" +
        "<td align=`"right`">$($period.Resolve)</td><td align=`"right`">$($period.Open)</td></tr>"
    }

    # --- the banner ------------------------------------------------------------------------------
    # This runs only after a successful publish, so the verdict is always good.
    $statusColour = "#2e7d32"
    $status = "PUBLISHED"
    $periodCount = @($Result.Generated).Count
    $fileCount = @($Result.Published | Where-Object { $_.Status -eq "written" }).Count
    if (-not $fileCount) { $fileCount = @($Result.Published).Count }

    $inProgress = @($Result.Generated | Where-Object { $_.Name -like "* to date" })
    $subBanner = ""
    if ($inProgress.Count) {
        $names = [System.Net.WebUtility]::HtmlEncode((($inProgress | ForEach-Object { $_.Name }) -join ", "))
        $subBanner = @"
<div class="subbanner">
  <span class="tag">IN PROGRESS</span>
  <strong>$names</strong> cover a period that has not finished yet. Their figures will change on the
  next run and are replaced by the final report when the period closes.
</div>
"@
    }
    if (@($Result.Removed).Count) {
        $removedNames = [System.Net.WebUtility]::HtmlEncode(($Result.Removed -join ", "))
        $subBanner += @"
<div class="subbanner" style="border-left-color:#8f5b00">
  <span class="tag" style="background:#8f5b00">RETENTION</span>
  <strong>$removedNames</strong> removed from the archive, now outside the
  $($Settings.RetentionYears) year window.
</div>
"@
    }

    $landingBlock = ""
    if ($landingUrl) {
        $safeLanding = [System.Net.WebUtility]::HtmlEncode($landingUrl)
        $landingBlock = "<p><a href=`"$safeLanding`">Open the Service Desk archive</a></p>"
    }

    $periodNames = (@($Result.Generated) | ForEach-Object { $_.Name }) -join ", "
    $subject = "[$status] Service Desk archive - $periodNames"
    $generatedUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm")
    $siteLabel = [System.Net.WebUtility]::HtmlEncode([string]$Settings.SitePath)
    $hostLabel = [System.Net.WebUtility]::HtmlEncode([string]$Settings.TopDeskHost)
    $exclusionText = [System.Net.WebUtility]::HtmlEncode((Get-HelpdeskExclusionSummary))
    $fiscalSpan = Get-HelpdeskFiscalSpan

    $html = @"
<div style="font-family:Segoe UI,Helvetica,Arial,sans-serif;color:#1a1a1a;max-width:1100px">
<style>
  h1 { font-size:20px;margin:0 0 4px 0 }
  h2 { font-size:15px;margin:26px 0 8px 0;padding-bottom:4px;border-bottom:1px solid #d8d8d8 }
  p, li, td, th { font-size:13px }
  .banner { background:$statusColour;color:#fff;padding:12px 16px;border-radius:6px;margin:0 0 18px 0 }
  .banner .big { font-size:26px;font-weight:700;letter-spacing:.5px }
  .subbanner { border-left:5px solid #475569;background:#f7f7f7;padding:10px 14px;border-radius:4px;margin:0 0 18px 0 }
  .subbanner .tag { display:inline-block;background:#475569;color:#fff;font-size:11px;font-weight:700;
                    letter-spacing:.5px;padding:2px 8px;border-radius:3px;margin-right:8px }
  .kpi { display:inline-block;border:1px solid #d8d8d8;border-radius:6px;padding:10px 16px;margin:0 8px 8px 0;min-width:110px }
  .kpi .label { font-size:11px;text-transform:uppercase;color:#666;letter-spacing:.4px }
  .kpi .value { font-size:22px;font-weight:700 }
  .scroll { overflow-x:auto }
  table { border-collapse:collapse;width:100%;margin:0 0 6px 0 }
  th { background:#f2f2f2;text-align:left;padding:6px 9px;border:1px solid #ddd;white-space:nowrap }
  td { padding:5px 9px;border:1px solid #e6e6e6;vertical-align:top }
  .foot { color:#666;font-size:11px;margin-top:26px;border-top:1px solid #d8d8d8;padding-top:10px }
</style>

<div class="banner">
  <div class="big">$status</div>
  <div>Service Desk performance archive &mdash; <strong>$periodCount</strong> period(s) regenerated,
  <strong>$fileCount</strong> file(s) written, indexes rebuilt</div>
</div>

$subBanner

<h1>Service Desk performance archive</h1>
<p>Site <strong>$siteLabel</strong> &nbsp;|&nbsp; Generated $generatedUtc UTC
&nbsp;|&nbsp; Fiscal year runs $fiscalSpan, named for the year it ends in</p>

<div>
  <div class="kpi"><div class="label">Periods regenerated</div><div class="value">$periodCount</div></div>
  <div class="kpi"><div class="label">Files written</div><div class="value">$fileCount</div></div>
  <div class="kpi"><div class="label">Periods in archive</div><div class="value">$($Result.Facts)</div></div>
  <div class="kpi"><div class="label">Run time</div><div class="value">$([int]$Result.Elapsed.TotalSeconds)s</div></div>
</div>

<h2>What was regenerated</h2>
<p>Figures are as published &mdash; a closed period is not recomputed.</p>
<div class="scroll">
<table>
  <thead><tr><th>Period</th><th>Report</th><th>Window</th><th align="right">Tickets</th>
  <th align="right">In target</th><th align="right">Median resolve</th><th align="right">Still open</th></tr></thead>
  <tbody>
$($rows -join "`n")
  </tbody>
</table>
</div>
$landingBlock

<div class="foot">
SLA is measured on <strong>completion, not closure</strong>, and hold time is excluded &mdash; TOPdesk
pauses the target while a ticket waits on the user. $exclusionText Timings are medians.<br>
Runbook <strong>Publish-HelpdeskReports</strong> &middot; source TOPdesk
<span>$hostLabel</span> &middot; sent from $($Settings.NotifyFrom) via ACS.
</div>
</div>
"@

    if (-not $PSCmdlet.ShouldProcess(($shownRecipients -join ", "), "send the refresh notice")) {
        # The markup comes back on a dry run so it can be opened and looked at. Sending a real mail to
        # check a layout is a poor way to iterate on one.
        return [pscustomobject]@{ Sent = $false; Subject = $subject; To = $shownRecipients; Landing = $landingUrl; Html = $html }
    }

    Assert-HelpdeskSetting -Settings $Settings
    $token = Get-HelpdeskAccessToken -Resource "https://communication.azure.com"
    $payload = @{
        senderAddress = $Settings.NotifyFrom
        content       = @{ subject = $subject; html = $html }
        recipients    = @{ to = @($recipients | ForEach-Object { @{ address = $_ } }) }
    } | ConvertTo-Json -Depth 6

    # ACS answers 202 and delivers asynchronously, so a success here means accepted for delivery,
    # not delivered.
    $sendUri = "$(([string]$Settings.AcsEndpoint).TrimEnd('/'))/emails:send?api-version=2023-03-31"
    try {
        $response = Invoke-RestMethod -Method Post -Uri $sendUri -Headers @{ Authorization = "Bearer $token" } `
            -ContentType "application/json" -Body $payload -ErrorAction Stop
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        if ($status -eq 403) {
            throw "ACS refused the send (403). The identity needs a role that allows sending on the Communication Services resource. $($failure.Detail)"
        }
        if ($status -eq 400) {
            throw "ACS rejected the message (400). The sender '$($Settings.NotifyFrom)' must be a registered MailFrom on the verified domain. $($failure.Detail)"
        }
        throw "ACS send failed ($status). $($failure.Detail)"
    }

    Write-Verbose "notice accepted by ACS, operation $($response.id), status $($response.status)"
    return [pscustomobject]@{
        Sent      = $true
        Subject   = $subject
        To        = $shownRecipients
        Landing   = $landingUrl
        Operation = $response.id
        Status    = $response.status
    }
}

# --- entry point ----------------------------------------------------------------------------

$ErrorActionPreference = "Stop"
$VerbosePreference = "Continue"

# Automation passes booleans as strings, and a non-empty string is $true when cast, so "false"
# would switch the option ON. Parse explicitly rather than casting.
function ConvertTo-Boolean {
    param([string]$Value)
    return @("true", "yes", "1", "on") -contains ([string]$Value).Trim().ToLowerInvariant()
}

$asOf = if ([string]::IsNullOrWhiteSpace($ReferenceDate)) { Get-Date } else { [datetime]::Parse($ReferenceDate) }
$forceRegenerate = ConvertTo-Boolean -Value $Force
$dryRun = @("false", "no", "0", "off") -notcontains $WhatIfMode.Trim().ToLowerInvariant()
$rebuildAll = ConvertTo-Boolean -Value $Backfill

Write-Output "Helpdesk reporting run"
Write-Output ("  as of        : {0:yyyy-MM-dd}" -f $asOf)
Write-Output ("  force        : {0}" -f $forceRegenerate)
Write-Output ("  dry run      : {0}" -f $dryRun)
Write-Output ("  backfill     : {0}" -f $rebuildAll)

$connection = Connect-HelpdeskReporting -ManagedIdentity
Write-Output ("  TOPdesk      : {0} as {1}" -f $connection.TopDeskHost, $connection.Operator)
Write-Output ("  Azure        : {0}" -f $connection.Account)

$result = Invoke-HelpdeskReportRun -ReferenceDate $asOf -Force:$forceRegenerate -SkipPublish:$dryRun -Backfill:$rebuildAll -Confirm:$false

Write-Output ""
Write-Output "Generated:"
if ($result.Generated.Count) {
    foreach ($period in $result.Generated) {
        Write-Output ("  {0,-10} {1,-16} {2,6} tickets  {3,5} in target  {4,8} to resolve" -f
            $period.Kind, $period.Name, $period.Tickets, $period.Sla, $period.Resolve)
    }
}
else {
    Write-Output "  nothing"
}

if ($result.Skipped.Count) {
    Write-Output ""
    Write-Output ("Skipped, no tickets in the period: {0}" -f ($result.Skipped -join ", "))
}

if ($result.Removed.Count) {
    Write-Output ""
    Write-Output ("Removed, outside the retention window: {0}" -f ($result.Removed -join ", "))
}

Write-Output ""
$written = @($result.Published | Where-Object { $_.Status -eq "written" }).Count
if ($dryRun) {
    Write-Output ("Dry run finished in {0:N0}s. Nothing was published and no mail was sent." -f $result.Elapsed.TotalSeconds)
}
elseif ($written) {
    Write-Output ("Published {0} files, {1} periods now in the archive, in {2:N0}s." -f $written, $result.Facts, $result.Elapsed.TotalSeconds)
}
else {
    Write-Output ("Nothing new to publish, {0} periods in the archive, in {1:N0}s." -f $result.Facts, $result.Elapsed.TotalSeconds)
}

# --- the optional mail ---------------------------------------------------------------------------
# A mail failure must not fail the job. By this point the reports are published and correct, and
# marking the run Failed over an undelivered notice would send somebody looking for a problem with
# the reports that does not exist. It is reported loudly instead.
if (-not (ConvertTo-Boolean -Value $SkipNotify) -and -not $dryRun -and $result.Generated.Count) {
    try {
        $notice = Send-HelpdeskReportNotice -Result $result -Confirm:$false
        if ($notice -and $notice.Sent) {
            Write-Output ("Notice sent to {0} (ACS operation {1})." -f ($notice.To -join ", "), $notice.Operation)
        }
        else {
            Write-Output "Notice not sent: no recipients are configured."
        }
    }
    catch {
        Write-Warning "The reports published correctly, but the notification email failed: $($_.Exception.Message)"
    }
}
