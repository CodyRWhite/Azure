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
