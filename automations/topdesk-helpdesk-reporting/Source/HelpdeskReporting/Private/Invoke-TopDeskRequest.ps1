function Invoke-TopDeskRequest {
    <#
    .SYNOPSIS
        One GET against the TOPdesk API, with the status codes this API actually uses.

    .DESCRIPTION
        Three response codes matter and only one of them is obvious:

            200  the last page of a result set
            206  a partial page, so there is more to come
            204  past the end of the feed entirely, with NO body

        The 204 is the trap. Both the incidents and the persons endpoints answer 204 rather
        than an empty array once the offset runs past the end, and treating that as an error
        makes an extract look truncated. It is returned here as $null, which
        the paging loops read as "stop".

        Returns the deserialised body, or $null at end of feed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$PassThruStatus
    )

    if (-not $script:TopDeskAuth) { throw "Not connected. Call Connect-HelpdeskReporting first." }

    $uri = $script:TopDeskBase + $Path
    $headers = @{
        Authorization = $script:TopDeskAuth
        Accept        = "application/json"
    }

    try {
        $response = Invoke-WebRequest -Uri $uri -Headers $headers -Method Get -ErrorAction Stop
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $detail = $failure.Detail
        switch ($status) {
            401 { throw "TOPdesk rejected the credentials (401). The application password is wrong or expired." }
            403 { throw "TOPdesk accepted the credentials but refused the call (403). The operator lacks the API permission for $Path." }
            400 { throw "TOPdesk rejected the request (400) for $Path. $detail" }
            default { throw "TOPdesk returned $status for $Path. $detail" }
        }
    }

    $statusCode = [int]$response.StatusCode
    if ($statusCode -eq 204) { return $null }

    $body = $null
    if ($response.Content) { $body = $response.Content | ConvertFrom-Json }

    if ($PassThruStatus) {
        return [pscustomobject]@{ Status = $statusCode; Body = $body }
    }
    return $body
}
