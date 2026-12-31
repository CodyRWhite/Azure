function Get-HelpdeskHttpFailure {
    <#
    .SYNOPSIS
        Reads the status code and the detail out of a failed web request.

    .DESCRIPTION
        A failure without a response (unknown host, refused connection) has no Response property,
        and one with an empty body has no ErrorDetails. Reading either directly is a terminating
        error under Set-StrictMode, which would hide the real cause.

    .OUTPUTS
        Status, the HTTP status code or $null, and Detail, the response body or the error message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $response = Get-HelpdeskProperty -Object $ErrorRecord.Exception -Name "Response"
    [pscustomobject]@{
        Status = if ($response) { [int]$response.StatusCode } else { $null }
        Detail = if ($ErrorRecord.ErrorDetails) { $ErrorRecord.ErrorDetails.Message } else { $ErrorRecord.Exception.Message }
    }
}
