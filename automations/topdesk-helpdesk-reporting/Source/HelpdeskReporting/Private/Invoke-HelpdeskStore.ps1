<#
    Where published files actually go.

    Two destinations, chosen by $script:LocalRoot:

      unset   Microsoft Graph, into the SharePoint document library. What the runbook does.

      set     a folder on disk. Used to preview a run without publishing anything, or for a
              manual rebuild from a workstation, pointed at the synced copy of the same library so
              OneDrive carries the result up. A person's token is a DIFFERENT identity from the
              managed identity and usually has no grant on the site through Graph.

    Everything above this layer is written once and works either way.
#>

function Get-HelpdeskStoredFile {
    <#
    .SYNOPSIS
        Reads one published file back, or $null when it does not exist.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )

    if ($script:LocalRoot) {
        $full = Join-Path $script:LocalRoot ($Path -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full)) { return $null }
        return (Get-Content -LiteralPath $full -Raw | ConvertFrom-Json)
    }
    return Get-HelpdeskPublishedFile -Path $Path
}

function Save-HelpdeskStoredFile {
    <#
    .SYNOPSIS
        Writes a set of library-relative paths to whichever destination is configured.

    .DESCRIPTION
        Always UTF-8 WITHOUT a byte order mark. A BOM at the head of an HTML file shows up as a
        stray character in some viewers and breaks a strict parser.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Files,
        [Parameter(Mandatory)][string]$RootFolder
    )

    if (-not $script:LocalRoot) {
        return Publish-HelpdeskReport -Files $Files -RootFolder $RootFolder -Confirm:$false
    }

    $written = [System.Collections.Generic.List[object]]::new()
    $encoding = [System.Text.UTF8Encoding]::new($false)
    foreach ($key in @($Files.Keys)) {
        $relative = ($RootFolder.Trim("/") + "/" + $key.TrimStart("/")) -replace "/", "\"
        $full = Join-Path $script:LocalRoot $relative
        # .NET writes the file below, and .NET knows nothing of -WhatIf.
        if (-not $PSCmdlet.ShouldProcess($full, "write")) {
            $written.Add([pscustomobject]@{ Path = ($relative -replace "\\", "/"); Bytes = 0; Status = "skipped"; WebUrl = $null })
            continue
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
        $bytes = $encoding.GetBytes([string]$Files[$key])
        [System.IO.File]::WriteAllBytes($full, $bytes)
        $written.Add([pscustomobject]@{ Path = ($relative -replace "\\", "/"); Bytes = $bytes.Length; Status = "written"; WebUrl = $null })
    }
    return $written.ToArray()
}

function Get-HelpdeskStoredYear {
    <#
    .SYNOPSIS
        The fiscal year folders already present in the archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootFolder
    )

    if ($script:LocalRoot) {
        $full = Join-Path $script:LocalRoot $RootFolder
        if (-not (Test-Path -LiteralPath $full)) { return @() }
        return @(Get-ChildItem -LiteralPath $full -Directory | Where-Object { $_.Name -match '^FY\d{4}$' } | ForEach-Object { $_.Name } | Sort-Object)
    }
    return Get-HelpdeskPublishedYear -RootFolder $RootFolder
}

function Remove-HelpdeskStoredFolder {
    <#
    .SYNOPSIS
        Deletes one year folder, for retention.

    .DESCRIPTION
        Retention is the only thing in this module that deletes anything, so it refuses any name
        that is not a fiscal year folder. An off-by-one in a retention window should cost a year
        of reports at worst, not the library.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$RootFolder,
        [Parameter(Mandatory)][string]$FolderName
    )

    if ($FolderName -notmatch '^FY\d{4}$') {
        throw "Retention will only remove a fiscal year folder such as FY2026, and was asked to remove '$FolderName'."
    }
    if ($script:LocalRoot) {
        $full = Join-Path (Join-Path $script:LocalRoot $RootFolder) $FolderName
        if ((Test-Path -LiteralPath $full) -and $PSCmdlet.ShouldProcess($full, "delete folder and all reports in it")) { [System.IO.Directory]::Delete($full, $true) }
        return
    }
    Remove-HelpdeskPublishedFolder -RootFolder $RootFolder -FolderName $FolderName -Confirm:$false
}
