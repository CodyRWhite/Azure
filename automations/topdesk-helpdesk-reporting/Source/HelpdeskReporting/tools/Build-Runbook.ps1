<#
.SYNOPSIS
    Flattens the HelpdeskReporting module into a single Azure Automation runbook.

.DESCRIPTION
    An Automation runbook is one script with no companion files, so shared code normally means
    publishing a module: hosting a zip somewhere reachable, importing it, and waiting several
    minutes for every change to take effect.

    Flattening avoids all of that. The module stays a proper module in the repository - with
    Public and Private folders, a manifest and tests - and the runbook is a build artifact.
    Publishing a change is then a single runbook import rather than a module import plus a
    runbook import that have to stay in step with each other.

    Three things are assembled, in order:

      1. the module preamble, minus its file loader, which has nothing to load
      2. the stylesheet assets, inlined because config\ will not exist at run time.
         config\fonts-embedded.css is optional
      3. every Private then Public function, then the entry script

    The settings are NOT inlined: the runbook reads them from an Automation variable. That is what
    lets the result be committed, and the Deploy to Azure button load it for everybody. The same
    source always gives the same file, and a test compares it with the committed one.

    The generated file is checked for parse errors and for anything that still expects the
    module layout before it is written.

.PARAMETER OutputPath
    Where to write the runbook. Defaults to Runbooks\Publish-HelpdeskReports.ps1 beside the
    Source folder, the file that Deployment\azuredeploy.json points to.
#>

[CmdletBinding()]
param(
    [string]$OutputPath
)

$ErrorActionPreference = "Stop"

$moduleRoot = Split-Path -Parent $PSScriptRoot

if (-not $OutputPath) {
    $packageRoot = Split-Path -Parent (Split-Path -Parent $moduleRoot)
    $OutputPath = Join-Path $packageRoot "Runbooks/Publish-HelpdeskReports.ps1"
}

$sections = [System.Collections.Generic.List[string]]::new()

# --- 1. preamble -------------------------------------------------------------------------------
$psm1 = [System.IO.File]::ReadAllText((Join-Path $moduleRoot "HelpdeskReporting.psm1"))
# Everything from the loader onward describes a module on disk and means nothing here.
$loaderStart = $psm1.IndexOf('foreach ($folder in "Private", "Public")')
if ($loaderStart -lt 0) { throw "Could not find the function loader in the module file." }
$preamble = $psm1.Substring(0, $loaderStart)

$sections.Add(@"
# ============================================================================================
# GENERATED FILE - do not edit here.
#
# Built from the HelpdeskReporting module by tools\Build-Runbook.ps1.
# Edit the module and rebuild; edits made to this file will be lost on the next build.
# ============================================================================================
"@)
$sections.Add($preamble.Trim())

# --- 2. stylesheet assets ------------------------------------------------------------------------
$assetLines = [System.Collections.Generic.List[string]]::new()
$assetLines.Add('# Stylesheet assets, inlined because a runbook has no companion files.')
$assetLines.Add('$script:EmbeddedStyles = @{}')
foreach ($asset in @("panel.css", "fonts-embedded.css")) {
    $assetPath = Join-Path $moduleRoot "config/$asset"
    if (-not (Test-Path -LiteralPath $assetPath)) {
        if ($asset -eq "fonts-embedded.css") { continue }
        throw "Missing stylesheet asset: $assetPath"
    }
    $content = [System.IO.File]::ReadAllText($assetPath) -replace "`r`n", "`n"
    # A single-quoted here-string: the CSS contains $ and backtick sequences inside the embedded
    # font data, and an expandable here-string would try to interpret them.
    if ($content -match "(?m)^'@") { throw "$asset contains a line starting with '@ and cannot be embedded as a here-string." }
    $assetLines.Add("`$script:EmbeddedStyles['$asset'] = @'")
    $assetLines.Add($content)
    $assetLines.Add("'@")
}

$sections.Add(($assetLines -join "`n"))

# --- 3. functions and entry point ------------------------------------------------------------------
$functionCount = 0
foreach ($folder in @("Private", "Public")) {
    # Ordinal order, because the order of a culture differs between computers.
    $files = @{}
    Get-ChildItem -Path (Join-Path $moduleRoot $folder) -Filter "*.ps1" -File | ForEach-Object { $files[$_.Name] = $_ }
    $names = [string[]]$files.Keys
    [array]::Sort($names, [System.StringComparer]::Ordinal)
    foreach ($name in $names) {
        $file = $files[$name]
        $sections.Add("# --- $folder\$($file.Name) " + ("-" * [Math]::Max(0, 80 - $file.Name.Length)))
        $sections.Add(([System.IO.File]::ReadAllText($file.FullName) -replace "`r`n", "`n").Trim())
        $functionCount++
    }
}

$entryPath = Join-Path $moduleRoot "runbook/Publish-HelpdeskReports.entry.ps1"
$entry = [System.IO.File]::ReadAllText($entryPath) -replace "`r`n", "`n"
# The entry script's param block has to be the first statement in the runbook, so it is hoisted
# to the top and the rest of the entry follows the function definitions.
$parameterMatch = [regex]::Match($entry, '(?s)^(?<help><#.*?#>\s*)?(?<param>param\s*\((?:[^()]|\([^()]*\))*\)\s*)')
if (-not $parameterMatch.Success) { throw "Could not isolate the param block in the entry script." }
$entryHead = $parameterMatch.Value
$entryBody = $entry.Substring($parameterMatch.Length)

$sections.Add("# --- entry point " + ("-" * 76))
$sections.Add($entryBody.Trim())

$runbook = $entryHead.TrimEnd() + "`n`n" + (($sections -join "`n`n") -replace "`r`n", "`n") + "`n"

# --- verification ------------------------------------------------------------------------------------
$parseErrors = $null
[System.Management.Automation.Language.Parser]::ParseInput($runbook, [ref]$null, [ref]$parseErrors) | Out-Null
if ($parseErrors) {
    "PARSE ERRORS in the generated runbook:"
    $parseErrors | ForEach-Object { "  line $($_.Extent.StartLineNumber): $($_.Message)" }
    throw "The generated runbook does not parse."
}

# Anything that would only work with the module laid out on disk. The config-folder reads are
# fine because they are fallbacks behind the embedded copies, so they are checked by proving
# the embedded copies are present rather than by banning the fallback.
foreach ($forbidden in @('Export-ModuleMember')) {
    if ($runbook.Contains($forbidden)) { Write-Warning "generated runbook still contains: $forbidden" }
}
if (-not $runbook.Contains("`$script:EmbeddedStyles['panel.css'] = @'")) { throw "the generated runbook is missing panel.css" }

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutputPath) | Out-Null
[System.IO.File]::WriteAllText($OutputPath, $runbook, [System.Text.UTF8Encoding]::new($false))

"built {0}" -f $OutputPath
"  {0} function files" -f $functionCount
"  {0:N0} lines, {1:N0} KB" -f ($runbook -split "`n").Count, ($runbook.Length / 1KB)
"  parses clean"
