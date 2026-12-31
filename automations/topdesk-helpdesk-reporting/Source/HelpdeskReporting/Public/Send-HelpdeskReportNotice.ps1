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
