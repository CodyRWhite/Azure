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

foreach ($folder in "Private", "Public") {
    $functionDirectory = Join-Path $script:ModuleRoot $folder
    if (Test-Path $functionDirectory) {
        Get-ChildItem -Path $functionDirectory -Filter "*.ps1" -File | ForEach-Object {
            . $_.FullName
        }
    }
}

Export-ModuleMember -Function @(
    "Get-HelpdeskReportingSetting"
    "Connect-HelpdeskReporting"
    "Get-HelpdeskTicket"
    "Get-HelpdeskPerson"
    "New-HelpdeskPanel"
    "New-HelpdeskIndex"
    "Get-HelpdeskReportStyle"
    "Publish-HelpdeskReport"
    "Send-HelpdeskReportNotice"
    "Invoke-HelpdeskReportRun"
    "Get-HelpdeskDuePeriod"
    "Get-HelpdeskBackfillPeriod"
)
