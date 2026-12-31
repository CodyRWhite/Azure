function Publish-HelpdeskReport {
    <#
    .SYNOPSIS
        Uploads generated files to the SharePoint document library.

    .DESCRIPTION
        Takes an ordered map of library-relative path to content and writes each one. Folders
        are created implicitly by the path-addressed upload, so the tree does not have to be
        walked or pre-created.

        Everything published here is small, so a simple content PUT is enough and no upload session
        is needed.

        Content is written as UTF-8 WITHOUT a byte order mark. A BOM at the start of an HTML
        file is rendered as a stray character by some viewers and breaks a strict parser.

    .PARAMETER Files
        Hashtable or ordered dictionary of library-relative path to string content.

    .PARAMETER RootFolder
        Folder inside the library that all paths are relative to.

    .PARAMETER WhatIf
        Report what would be written without writing it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Files,
        [Parameter(Mandatory)][string]$RootFolder
    )

    $drive = Resolve-HelpdeskDrive
    $written = [System.Collections.Generic.List[object]]::new()
    $encoding = [System.Text.UTF8Encoding]::new($false)

    foreach ($key in @($Files.Keys)) {
        $relativePath = ($RootFolder.Trim("/") + "/" + $key.TrimStart("/")) -replace "\\", "/"
        $encodedPath = (($relativePath -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
        $uri = "/drives/$($drive.DriveId)/root:/$($encodedPath):/content"

        if (-not $PSCmdlet.ShouldProcess($relativePath, "upload")) {
            $written.Add([pscustomobject]@{ Path = $relativePath; Bytes = 0; Status = "skipped" })
            continue
        }

        $bytes = $encoding.GetBytes([string]$Files[$key])
        $contentType = if ($key -like "*.css") { "text/css" } elseif ($key -like "*.json") { "application/json" } else { "text/html" }
        $result = Invoke-HelpdeskGraph -Uri $uri -Method "PUT" -Content $bytes -ContentType $contentType
        $written.Add([pscustomobject]@{ Path = $relativePath; Bytes = $bytes.Length; Status = "written"; WebUrl = $result.webUrl })
        Write-Verbose ("wrote {0} ({1:N0} bytes)" -f $relativePath, $bytes.Length)
    }

    return $written.ToArray()
}

function Get-HelpdeskPublishedFile {
    <#
    .SYNOPSIS
        Reads one file back out of the library, or $null when it does not exist.

    .DESCRIPTION
        Used for the facts store. A missing store is the normal state on a first run, so a 404
        is an answer rather than an error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )

    $drive = Resolve-HelpdeskDrive
    $encodedPath = (($Path.Trim("/") -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
    try {
        return Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath):/content"
    }
    catch {
        if ($_.Exception.Message -match "\(404\)") { return $null }
        throw
    }
}

function Get-HelpdeskPublishedYear {
    <#
    .SYNOPSIS
        Lists the year folders already present in the archive.

    .DESCRIPTION
        Used to tell "the archive is empty" apart from "the facts store is missing". Those
        need opposite responses and look identical from the store alone.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootFolder
    )

    $drive = Resolve-HelpdeskDrive
    $encodedPath = (($RootFolder.Trim("/") -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"
    try {
        $children = Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath):/children?`$select=name,folder&`$top=200"
    }
    catch {
        if ($_.Exception.Message -match "\(404\)") { return @() }
        throw
    }
    return @($children.value | Where-Object { $_.name -match '^FY\d{4}$' } | ForEach-Object { $_.name } | Sort-Object)
}

function Remove-HelpdeskPublishedFolder {
    <#
    .SYNOPSIS
        Deletes a folder from the library, for retention.

    .DESCRIPTION
        Retention is the only thing in this module that deletes anything, so it names exactly
        what it is deleting and refuses anything that is not a year folder. An off-by-one in a
        retention window should cost a year of reports at worst, not the library.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = "High")]
    param(
        [Parameter(Mandatory)][string]$RootFolder,
        [Parameter(Mandatory)][string]$FolderName
    )

    if ($FolderName -notmatch '^FY\d{4}$') {
        throw "Retention will only remove a fiscal year folder such as FY2026, and was asked to remove '$FolderName'."
    }

    $drive = Resolve-HelpdeskDrive
    $relativePath = $RootFolder.Trim("/") + "/" + $FolderName
    $encodedPath = (($relativePath -split "/") | ForEach-Object { [uri]::EscapeDataString($_) }) -join "/"

    if (-not $PSCmdlet.ShouldProcess($relativePath, "delete folder and all reports in it")) { return }
    Invoke-HelpdeskGraph -Uri "/drives/$($drive.DriveId)/root:/$($encodedPath)" -Method "DELETE" | Out-Null
    Write-Verbose "removed $relativePath"
}
