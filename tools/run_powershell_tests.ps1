<#
.SYNOPSIS
    Runs every Pester test of the repository and fails if anything is wrong.

.DESCRIPTION
    Finds each folder that holds *.Tests.ps1 files, so a new tool is included by itself. Each folder runs in a PowerShell
    process of its own, so that the fakes of one tool can't reach another. It prints the counts per folder and the names
    of what failed. The exit code is 1 if a test, a block or a file fails, if a file holds no
    tests, or if no test ran.

    Needs PowerShell 7 and Pester 5. Nothing is installed.

.EXAMPLE
    pwsh tools/run_powershell_tests.ps1
#>
[CmdletBinding()]
param(
    # Used by the script itself: run one folder and write its result to a file.
    [string] $Folder,
    [string] $ResultPath
)

$ErrorActionPreference = "Stop"

function Import-Pester5 {
    try { Import-Module Pester -MinimumVersion 5.0.0 -MaximumVersion 5.99.999 }
    catch { throw "Pester 5 is needed, and version 6 or later is not supported. $($_.Exception.Message)" }
}

if ($Folder) {
    Import-Pester5
    $configuration = New-PesterConfiguration
    $configuration.Run.Path = $Folder
    $configuration.Run.PassThru = $true
    $configuration.Output.Verbosity = "None"
    $run = Invoke-Pester -Configuration $configuration

    # A file that leaves no test behind, for example after an early exit, would otherwise pass without a word.
    $empty = @($run.Containers | Where-Object { $_.TotalCount -eq 0 -and $_.Result -ne "Failed" })

    $failures = @(
        $empty | ForEach-Object { "File $(Split-Path -Leaf "$($_.Item)"): it has no tests" }
        $run.Failed | ForEach-Object { "$($_.ExpandedPath): $(@($_.ErrorRecord)[0])" }
        $run.FailedBlocks | ForEach-Object { "Block $($_.ExpandedPath): $(@($_.ErrorRecord)[0])" }
        $run.FailedContainers | ForEach-Object { "File $(Split-Path -Leaf "$($_.Item)"): $(@($_.ErrorRecord)[0])" }
    )
    @{
        Passed = $run.PassedCount; Failed = $run.FailedCount; Skipped = $run.SkippedCount
        Ok = ($run.Result -eq "Passed" -and -not $empty); Failures = $failures
    } | ConvertTo-Json | Set-Content -LiteralPath $ResultPath
    return
}

Import-Pester5  # fail here, once, rather than once for each folder
$root = Split-Path -Parent $PSScriptRoot
$folders = @(Get-ChildItem -Path $root -Recurse -File -Filter *.Tests.ps1 |
    ForEach-Object { $_.DirectoryName } | Sort-Object -Unique)
if (-not $folders) {
    Write-Output "No test files found."
    exit 1
}

$pwsh = (Get-Process -Id $PID).Path
$script = $PSCommandPath
$results = $folders | ForEach-Object -ThrottleLimit 4 -Parallel {
    $resultFile = [System.IO.Path]::GetTempFileName()
    $output = & $using:pwsh -NoProfile -NonInteractive -File $using:script -Folder $_ -ResultPath $resultFile *>&1
    $text = Get-Content -LiteralPath $resultFile -Raw
    Remove-Item -LiteralPath $resultFile
    [pscustomobject]@{
        Folder = [System.IO.Path]::GetRelativePath($using:root, $_) -replace '\\', '/'
        Result = if ($LASTEXITCODE -eq 0 -and $text) { $text | ConvertFrom-Json }
        Output = ($output | Out-String).Trim()
    }
}

$bad = $false
$total = @{ Passed = 0; Failed = 0; Skipped = 0 }
foreach ($entry in $results | Sort-Object Folder) {
    $result = $entry.Result
    if (-not $result) {
        $bad = $true
        Write-Output "$($entry.Folder): the tests did not finish"
        Write-Output $entry.Output
        continue
    }
    Write-Output "$($entry.Folder): $($result.Passed) passed, $($result.Failed) failed, $($result.Skipped) skipped"
    foreach ($failure in $result.Failures) { Write-Output "  FAILED $failure" }
    if (-not $result.Ok -or ($result.Passed + $result.Failed) -eq 0) { $bad = $true }
    foreach ($key in "Passed", "Failed", "Skipped") { $total[$key] += $result.$key }
}
Write-Output "Total: $($total.Passed) passed, $($total.Failed) failed, $($total.Skipped) skipped"
if ($bad) { exit 1 }
exit 0
