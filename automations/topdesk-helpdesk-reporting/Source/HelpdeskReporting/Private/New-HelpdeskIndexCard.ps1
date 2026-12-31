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
