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
