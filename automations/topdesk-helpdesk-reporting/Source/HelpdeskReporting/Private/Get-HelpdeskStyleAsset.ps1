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
