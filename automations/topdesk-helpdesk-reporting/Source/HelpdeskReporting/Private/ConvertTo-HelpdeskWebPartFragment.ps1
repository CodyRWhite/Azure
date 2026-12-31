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
