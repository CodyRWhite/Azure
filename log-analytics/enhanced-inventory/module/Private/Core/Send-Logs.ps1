function Send-Logs {
    <#
    .SYNOPSIS
        POSTs the composed inventory payload to the Log Analytics ingestion Azure Function.

    .DESCRIPTION
        Serialises the payload to JSON and sends it to the LogCollectorAPI function
        endpoint. The function app fans the payload out to one Logs Ingestion stream
        per LogPayloads key.

        Behaviour:
          * JSON depth is 20 - inventory payloads nest deeply (NetworkAdapters /
            DiskHealth / LocalGroups / BIOSStrings); the original depth of 9 silently
            truncated the outbound JSON.
          * Any 2xx response is treated as success. The Logs Ingestion API returns
            204; the legacy shared-key Data Collector API returned 200; empty logs
            return "200:...".
          * Only TRANSIENT failures are retried - retryable HTTP status (408, 429,
            500, 502, 503, 504) and connection/timeout errors where no status code
            comes back. 4xx auth/validation failures fail fast (a retry can't fix
            them). Retries use exponential back-off WITH random jitter so a fleet
            running on the same schedule does not retry in lockstep and re-saturate
            the same Consumption-plan instances (thundering herd).

        Requires functionapp version >= 1.2.

    .PARAMETER Uri
        The ingestion endpoint URL.

    .PARAMETER LogPayLoad
        The composed payload object (see Start-EnhancedInventory).

    .PARAMETER MaxRetries
        Number of additional attempts on transient failure. Default 5.

    .OUTPUTS
        System.String - a human-readable summary of per-log results.

    .NOTES
        Author   : Enhanced Inventory contributors
        Based on : MSEndpointMgr "Enhanced Inventory" upload routine.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "", Justification = "Established function name; renaming would break existing callers")]
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $Uri,

        [Parameter(Mandatory = $true)]
        [PSCustomObject[]]
        $LogPayLoad,

        [Parameter()]
        [int]
        $MaxRetries = 5
    )
    #region ingestion - NO NEED TO EDIT BELOW THIS LINE -----------------------
    $date = Get-Date -Format "dd-MM HH:mm"
    $OutputMessage = "InventoryDate:$date "

    $headers = New-Object "System.Collections.Generic.Dictionary[[String],[String]]"
    $headers.Add("Content-Type", "application/json")

    $LogPayLoadJson = $LogPayLoad | ConvertTo-Json -Depth 20

    # HTTP status codes worth retrying: request timeout, throttling, and the
    # transient 5xx the Consumption-plan scale controller returns when an instance
    # is cold or saturated. 4xx (auth/validation) are NOT retried - a retry can't
    # change the outcome.
    $RetryableStatus = @(408, 429, 500, 502, 503, 504)

    $attempt = 0
    $sent = $false
    while (-not $sent -and $attempt -le $MaxRetries) {
        $attempt++
        try {
            $ResponseInventory = Invoke-RestMethod -Uri $Uri -Method "POST" -Headers $headers -Body $LogPayLoadJson -ErrorAction Stop
            $sent = $true
            foreach ($response in $ResponseInventory) {
                # Treat any 2xx as success.
                $code = (($response.response -split ":")[0]) -as [int]
                if ($code -ge 200 -and $code -lt 300) {
                    $OutputMessage += "OK: $($response.logname) $($response.response) "
                }
                else {
                    $OutputMessage += "FAIL: $($response.logname) $($response.response) "
                }
            }
            if ($attempt -gt 1) {
                $OutputMessage += "(succeeded on attempt $attempt) "
                Write-Log -Message "Upload succeeded on attempt $attempt." -Severity Information -Component "Send-Logs"
            }
        }
        catch {
            # No status code on a connection reset / timeout - treat that as transient too.
            $statusCode = $null
            if ($_.Exception.Response) { $statusCode = [int]$_.Exception.Response.StatusCode.value__ }
            $ResponseMessage = $_.Exception.Message
            $isTransient = ($null -eq $statusCode) -or ($RetryableStatus -contains $statusCode)

            if (-not $isTransient) {
                # Non-transient (e.g. 400/401/403 validation): stop now, retrying won't help.
                $sent = $true
                $OutputMessage += "Inventory:FAIL (non-transient) Error Code: $statusCode $ResponseMessage"
                Write-Log -Message "Upload failed with non-transient HTTP ${statusCode}: $ResponseMessage. Not retrying." -Severity Error -Component "Send-Logs"
            }
            elseif ($attempt -le $MaxRetries) {
                # Exponential back-off with jitter: 2^attempt seconds (capped at 30) plus
                # 0-999 ms of random jitter. The jitter de-synchronises the fleet so
                # scheduled runs do not retry in lockstep and re-saturate the same instance.
                $backoffMs = [int]([math]::Min([math]::Pow(2, $attempt), 30) * 1000) + (Get-Random -Minimum 0 -Maximum 1000)
                Write-Log -Message "Upload attempt $attempt failed (HTTP $statusCode): $ResponseMessage. Retrying in $([math]::Round($backoffMs / 1000, 1))s..." -Severity Warning -Component "Send-Logs"
                Start-Sleep -Milliseconds $backoffMs
            }
            else {
                $OutputMessage += "Inventory:FAIL Error Code: $statusCode $ResponseMessage (after $attempt attempts)"
                Write-Log -Message "Upload failed after $attempt attempts (HTTP $statusCode): $ResponseMessage" -Severity Error -Component "Send-Logs"
            }
        }
    }

    return $OutputMessage
    #endregion ingestion
}

