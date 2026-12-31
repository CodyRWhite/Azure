function Invoke-HelpdeskGraph {
    <#
    .SYNOPSIS
        One Microsoft Graph call using the current Azure identity.

    .DESCRIPTION
        Plain REST with a token from the Azure context. No Microsoft.Graph.Authentication, and
        therefore no module to import into the Automation account, no version to pin, and
        nothing to drift against the bundled Az rollup.

        A 403 from a site endpoint almost always means one of two things, and the message says
        which to check: the identity has no Sites.Selected application permission, or it has
        the permission but no grant on this particular site. The two are separate steps and
        having only the first is the usual state.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Method = "GET",
        [object]$Body,
        [byte[]]$Content,
        [string]$ContentType = "application/json"
    )

    if ($Uri -notmatch '^https://') { $Uri = "https://graph.microsoft.com/v1.0" + $Uri }
    $token = Get-HelpdeskAccessToken -Resource "https://graph.microsoft.com"
    $headers = @{ Authorization = "Bearer $token" }

    $arguments = @{
        Uri         = $Uri
        Method      = $Method
        Headers     = $headers
        ErrorAction = "Stop"
    }
    if ($Content) {
        $arguments.Body = $Content
        $arguments.ContentType = $ContentType
    }
    elseif ($null -ne $Body) {
        $arguments.Body = ($Body | ConvertTo-Json -Depth 10)
        $arguments.ContentType = "application/json"
    }

    try {
        return Invoke-RestMethod @arguments
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $detail = $failure.Detail
        if ($status -eq 403) {
            throw "Graph refused $Method $Uri (403). Either the identity has no Sites.Selected application permission, or it has the permission but no write grant on this specific site. A grant made in the last few hours may also simply not be in the token yet. $detail"
        }
        if ($status -eq 404) {
            throw "Graph could not find $Uri (404). Check the site path and library name. $detail"
        }
        throw "Graph returned $status for $Method $Uri. $detail"
    }
}

function Resolve-HelpdeskDrive {
    <#
    .SYNOPSIS
        Resolves the site and document library once per session.

    .DESCRIPTION
        If the target is a Teams PRIVATE CHANNEL site, use that site's own path: a private channel
        gets its own site collection, separate from the parent team's. A permission grant on the
        parent does not reach it, and neither does a site lookup by the parent's path.
    #>
    [CmdletBinding()]
    param()

    if ($script:SiteId -and $script:DriveId) {
        return [pscustomobject]@{ SiteId = $script:SiteId; DriveId = $script:DriveId }
    }
    if (-not $script:Config) { throw "Not connected. Call Connect-HelpdeskReporting first." }

    $sitePath = $script:Config.SitePath.Trim("/")
    $site = Invoke-HelpdeskGraph -Uri "/sites/$($script:Config.SiteHostName):/$($sitePath)"
    $script:SiteId = $site.id
    Write-Verbose "site: $($site.displayName) ($($site.id))"

    $drives = Invoke-HelpdeskGraph -Uri "/sites/$($script:SiteId)/drives"
    $wanted = $script:Config.LibraryName
    $drive = @($drives.value | Where-Object { $_.name -eq $wanted }) | Select-Object -First 1
    if (-not $drive) {
        # "Documents" and "Shared Documents" are the same library under two names depending on
        # where you look, so fall back to the site's default document library rather than
        # failing on a naming difference.
        $drive = @($drives.value | Where-Object { $_.driveType -eq "documentLibrary" }) | Select-Object -First 1
    }
    if (-not $drive) { throw "No document library found on $($script:Config.SitePath)." }

    $script:DriveId = $drive.id
    Write-Verbose "library: $($drive.name) ($($drive.id))"
    return [pscustomobject]@{ SiteId = $script:SiteId; DriveId = $script:DriveId }
}
