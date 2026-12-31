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
