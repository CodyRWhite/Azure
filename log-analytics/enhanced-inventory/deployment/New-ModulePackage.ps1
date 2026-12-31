<#
.SYNOPSIS
    Builds the module package (zip file) that the Enhanced Inventory deployment scripts download.
.DESCRIPTION
    Puts the module files (EnhancedInventory.psd1 at the top level, EnhancedInventory.psm1,
    LICENSE, Private and Public) into EnhancedInventory-<version>.zip and shows the version, the
    file name and the SHA-256 value. Tests and documentation are left out. The version comes
    from EnhancedInventory.psd1. Nothing but the zip file is written.

    The same module files give the same SHA-256 value on every run in the same PowerShell
    version. Windows PowerShell 5.1 and PowerShell 7 can compress differently, so always
    configure the value of the file that you upload.
.PARAMETER ModulePath
    Folder that holds EnhancedInventory.psd1. Default: ..\module next to this script.
.PARAMETER OutputFolder
    Existing folder for the zip file. Default: the current folder.
.PARAMETER Force
    Replace a zip file with the same name.
.EXAMPLE
    .\New-ModulePackage.ps1 -OutputFolder C:\Temp
#>
[CmdletBinding()]
param (
    [string] $ModulePath,
    [string] $OutputFolder = (Get-Location -PSProvider FileSystem).ProviderPath,
    [switch] $Force
)

$ErrorActionPreference = "Stop"
if (-not $ModulePath) { $ModulePath = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath "module" }
$ModulePath = (Resolve-Path -LiteralPath $ModulePath).ProviderPath.TrimEnd("\", "/")
$OutputFolder = (Resolve-Path -LiteralPath $OutputFolder).ProviderPath

$version = [string](Import-PowerShellDataFile -LiteralPath (Join-Path -Path $ModulePath -ChildPath "EnhancedInventory.psd1")).ModuleVersion
if ($version -notmatch "^\d+(\.\d+){1,3}$") { throw "EnhancedInventory.psd1 has no valid ModuleVersion." }

$files = foreach ($name in "EnhancedInventory.psd1", "EnhancedInventory.psm1", "LICENSE", "Private", "Public") {
    $path = Join-Path -Path $ModulePath -ChildPath $name
    if ($name -eq "LICENSE" -and -not (Test-Path -LiteralPath $path)) { continue }
    if (Test-Path -LiteralPath $path -PathType Container) { Get-ChildItem -LiteralPath $path -Recurse -File } else { Get-Item -LiteralPath $path }
}
$entries = @{}
foreach ($file in $files) { $entries[$file.FullName.Substring($ModulePath.Length + 1).Replace("\", "/")] = $file.FullName }
$names = [string[]]@($entries.Keys)
[System.Array]::Sort($names, [System.StringComparer]::Ordinal)

if ($files | Select-String -Pattern "your-?company" -List) {
    Write-Warning -Message "The module still contains the placeholder company name. Its logs then go to a folder with that name."
}

$packageFile = Join-Path -Path $OutputFolder -ChildPath "EnhancedInventory-$version.zip"
if ((Test-Path -LiteralPath $packageFile) -and -not $Force) { throw "'$packageFile' already exists. Use -Force to replace it." }

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$stream = [System.IO.File]::Open($packageFile, [System.IO.FileMode]::Create)
try {
    $zip = New-Object -TypeName System.IO.Compression.ZipArchive -ArgumentList $stream, ([System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $names) {
            $entry = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
            # A fixed time, so that the SHA-256 value depends on the contents only.
            $entry.LastWriteTime = New-Object -TypeName System.DateTimeOffset -ArgumentList 2000, 1, 1, 0, 0, 0, ([System.TimeSpan]::Zero)
            $target = $entry.Open()
            try {
                $source = [System.IO.File]::OpenRead($entries[$name])
                try { $source.CopyTo($target) } finally { $source.Dispose() }
            }
            finally { $target.Dispose() }
        }
    }
    finally { $zip.Dispose() }
}
finally { $stream.Dispose() }

[pscustomobject]@{
    Version = $version
    File    = Split-Path -Path $packageFile -Leaf
    Sha256  = (Get-FileHash -LiteralPath $packageFile -Algorithm SHA256).Hash
} | Format-List
