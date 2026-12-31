<#
.SYNOPSIS
    Shared helpers for the Enhanced Analytics log collectors.
.DESCRIPTION
    Common logic for the Logs Ingestion API path (Managed Identity token, DCR
    POST with retry, structured logging, and the per-log ingestion loop) used by
    every collector function. Each function file keeps only its own
    authorization gate and then calls Invoke-EADcrIngestion.

    Auto-imported because it lives under the Function App's Modules/ folder.
#>

# Module-scoped correlation id, set per request by Set-EAContext.
$script:CorrelationId = '-'

function Set-EAContext {
    <# Set the per-request correlation id used by Write-EALog. #>
    param([Parameter(Mandatory)] [string]$CorrelationId)
    $script:CorrelationId = $CorrelationId
}

function Write-EALog {
    <# Emit a structured, correlated log line to the Functions log stream. #>
    param(
        [Parameter(Mandatory)] [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')] [string]$Level = 'INFO'
    )
    # Part of a message can come from the request: a line break in it must not start a new log line.
    $Message = $Message -replace '[\r\n]+', ' | '
    $line = "[{0}] [{1}] [{2}] {3}" -f ([DateTime]::UtcNow.ToString('o')), $Level, $script:CorrelationId, $Message
    switch ($Level) {
        'WARN' { Write-Warning $line }
        'ERROR' { Write-Error $line -ErrorAction Continue }
        'DEBUG' { Write-Debug $line }
        default { Write-Information $line }
    }
}

function Invoke-EAWithRetry {
    <# Invoke a scriptblock with exponential backoff on transient (429/5xx) failures. #>
    param(
        [Parameter(Mandatory)] [scriptblock]$ScriptBlock,
        [int]$MaxRetries = 4,
        [double]$BaseDelaySeconds = 2,
        [string]$OperationName = 'operation'
    )
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            return & $ScriptBlock
        }
        catch {
            $status = $null
            $retryAfter = $null
            if ($_.Exception.Response) {
                try { $status = [int]$_.Exception.Response.StatusCode } catch { }
                try { $retryAfter = $_.Exception.Response.Headers['Retry-After'] | Select-Object -First 1 } catch { }
            }
            # The response body (ErrorDetails.Message) carries the real reason for 4xx
            # errors (e.g. unknown stream, schema mismatch) - surface it in the log.
            $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            $retryable = $status -in 429, 500, 502, 503, 504
            if (-not $retryable -or $attempt -gt $MaxRetries) {
                Write-EALog -Level ERROR -Message "$OperationName failed on attempt $attempt (status $status): $detail"
                throw
            }
            $delay = $BaseDelaySeconds * [math]::Pow(2, $attempt - 1)
            if ($retryAfter -and [double]::TryParse($retryAfter, [ref]([double]0))) { $delay = [double]$retryAfter }
            Write-EALog -Level WARN -Message "$OperationName attempt $attempt failed (status $status): $detail. Retrying in $delay s (max $MaxRetries)."
            Start-Sleep -Seconds $delay
        }
    }
}

function Get-EAAuthToken {
    <#
   .SYNOPSIS
       Retrieve an access token using the Function App's Managed Identity.
   .DESCRIPTION
       The managed identity must be granted the relevant permissions for the
       requested resource:
         - https://graph.microsoft.com  -> device verification
         - https://monitor.azure.com     -> "Monitoring Metrics Publisher" on the target DCR
   #>
    param(
        [Parameter(Mandatory = $false)] [string]$Resource = "https://graph.microsoft.com"
    )
    $tokenUri = "$($env:IDENTITY_ENDPOINT)?resource=$Resource&api-version=2019-08-01"
    Write-EALog -Level INFO -Message "Requesting Managed Identity token for resource '$Resource'."
    try {
        $tokenRequest = Invoke-EAWithRetry -OperationName "Token($Resource)" -ScriptBlock {
            Invoke-RestMethod -Method Get -Uri $tokenUri -Headers @{ "X-IDENTITY-HEADER" = $env:IDENTITY_HEADER } -ErrorAction Stop
        }
    }
    catch {
        Write-EALog -Level ERROR -Message "Unable to obtain access token for '$Resource': $($_.Exception.Message)"
        return $null
    }
    Write-EALog -Level INFO -Message "Token acquired for resource '$Resource'."
    return @{
        'Content-Type'  = 'application/json'
        'Authorization' = "Bearer $($tokenRequest.access_token)"
    }
}

function Send-EADcrLogData {
    <#
   .SYNOPSIS
       Send log data to Azure Monitor via the Logs Ingestion API (DCE + DCR).
   #>
    param(
        [Parameter(Mandatory)] [string]$DcrEndpoint,
        [Parameter(Mandatory)] [string]$DcrImmutableId,
        [Parameter(Mandatory)] [string]$StreamName,
        [Parameter(Mandatory)] [hashtable]$AuthHeader,
        [Parameter(Mandatory)] [byte[]]$Body
    )
    # Logs Ingestion API caps a single call at 1 MB.
    $sizeKb = [math]::Round($Body.Length / 1KB, 1)
    if ($Body.Length -gt 1MB) {
        throw "Payload for stream '$StreamName' is $sizeKb KB, exceeding the 1 MB Logs Ingestion API limit. Reduce the payload size."
    }

    $uri = "$($DcrEndpoint.TrimEnd('/'))/dataCollectionRules/$DcrImmutableId/streams/$StreamName`?api-version=2023-01-01"
    $headers = $AuthHeader.Clone()
    $headers['Content-Type'] = 'application/json'

    Write-EALog -Level INFO -Message "Posting $sizeKb KB to stream '$StreamName'."
    $response = Invoke-EAWithRetry -OperationName "Ingest($StreamName)" -ScriptBlock {
        Invoke-WebRequest -Uri $uri -Method Post -Headers $headers -Body $Body -UseBasicParsing -ErrorAction Stop
    }
    return "$([int]$response.StatusCode):Uploaded $sizeKb KB to $StreamName"
}

function Send-EADcrLogRecords {
    <#
   .SYNOPSIS
       Send an array of records to one DCR stream, automatically splitting into
       sub-1 MB batches so a large log never trips the Logs Ingestion API limit.
   .DESCRIPTION
       Serializes the batch and, if it still exceeds 1 MB, halves the record count
       and recurses.
       A single record that alone exceeds 1 MB cannot be split - Send-EADcrLogData
       throws and the caller records the per-log failure. Returns a combined
       per-batch result string.
   #>
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Records,
        [Parameter(Mandatory)] [string]$DcrEndpoint,
        [Parameter(Mandatory)] [string]$DcrImmutableId,
        [Parameter(Mandatory)] [string]$StreamName,
        [Parameter(Mandatory)] [hashtable]$AuthHeader,
        [int]$BatchSize = 0
    )
    $total = $Records.Count
    if ($total -eq 0) { return "200:Log does not contain data" }
    if ($BatchSize -le 0) { $BatchSize = $total }   # first pass: attempt the whole log in one call
    $results = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $total; $i += $BatchSize) {
        $end = [math]::Min($i + $BatchSize, $total) - 1
        $batch = @($Records[$i..$end])
        $Json = $batch | ConvertTo-Json -Depth 20 -AsArray
        $Body = [System.Text.Encoding]::UTF8.GetBytes($Json)
        if ($Body.Length -gt 1MB -and $batch.Count -gt 1) {
            $half = [math]::Ceiling($batch.Count / 2)
            Write-EALog -Level WARN -Message "Stream '$StreamName' batch of $($batch.Count) is $([math]::Round($Body.Length / 1KB, 1)) KB (>1 MB); splitting into halves of $half."
            $results.Add((Send-EADcrLogRecords -Records $batch -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId -StreamName $StreamName -AuthHeader $AuthHeader -BatchSize $half)) | Out-Null
            continue
        }
        $results.Add((Send-EADcrLogData -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId -StreamName $StreamName -AuthHeader $AuthHeader -Body $Body)) | Out-Null
    }
    return ($results -join '; ')
}

function Test-EALogName {
    <#
   .SYNOPSIS
       True for a plain log name: letters, digits and underscores, as in Workstations_AppInventory.
   .DESCRIPTION
       The caller chooses the log name, and it becomes part of the ingestion URL that carries the
       managed identity token. Characters such as "/", "?" or ".." must never get there.
   #>
    param([Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] $LogName)
    return ($LogName -is [string] -and $LogName -match '\A_?[A-Za-z][A-Za-z0-9_]{0,99}\z')
}

function Get-EALogControl {
    <#
   .SYNOPSIS
       Decide which log names a collector accepts, from its app settings.
   .DESCRIPTION
       The allow-list is on unless the control setting is exactly "false". An empty list means
       the names that this solution creates tables for. Test-EALogName applies in every case.
   #>
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [string]$Control,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [string]$AllowedNames,
        [Parameter(Mandatory)] [string[]]$DefaultNames
    )
    [string[]]$names = "$AllowedNames".Split(',').Trim() | Where-Object { $_ }
    if (-not $names) { $names = $DefaultNames }
    return [pscustomobject]@{ Enabled = "$Control".Trim() -ne 'false'; AllowedLogNames = $names }
}

function Invoke-EADcrIngestion {
    <#
   .SYNOPSIS
       Process every log in the payload and send it to the DCR. Shared by all collectors.
   .DESCRIPTION
       Handles the log-name check and allow-list, empty-log skipping, per-log
       error isolation, and stream-name normalization. Returns the per-log
       response objects plus an overall HadError flag the caller maps to a status code.
   #>
    param(
        [Parameter(Mandatory)] $MainPayLoad,
        [Parameter(Mandatory)] [System.Collections.IEnumerable]$LogsReceived,
        [Parameter(Mandatory)] [hashtable]$MonitorToken,
        [Parameter(Mandatory)] [string]$DcrEndpoint,
        [Parameter(Mandatory)] [string]$DcrImmutableId,
        [string]$StreamNamePrefix = 'Custom-',
        [bool]$LogControlEnabled = $true,
        [string[]]$AllowedLogNames = @()
    )
    $responses = [System.Collections.Generic.List[object]]::new()
    $hadError = $false

    if ($LogControlEnabled) {
        if ($AllowedLogNames.Count -eq 0) {
            Write-EALog -Level WARN -Message "Log control is enabled but no allowed log names supplied - all logs will be rejected."
        }
        else {
            Write-EALog -Level INFO -Message "Log control enabled. Allowed: $($AllowedLogNames -join ', ')"
        }
    }
    else {
        Write-EALog -Level INFO -Message "Log control is off - every well-formed log name is accepted."
    }

    foreach ($LogName in $LogsReceived) {
        if (-not (Test-EALogName -LogName $LogName)) {
            Write-EALog -Level WARN -Message "A log name with characters that are not allowed was skipped."
            $responses.Add([pscustomobject]@{ LogName = "invalid"; Response = "Logtype is not allowed" }) | Out-Null
            continue
        }
        Write-EALog -Level INFO -Message "Processing log '$LogName'."

        if ($LogControlEnabled -and ($AllowedLogNames -notcontains $LogName)) {
            Write-EALog -Level WARN -Message "Log '$LogName' is not allowed - skipping."
            $responses.Add([pscustomobject]@{ LogName = $LogName; Response = "Logtype is not allowed" }) | Out-Null
            continue
        }

        $Records = @($MainPayLoad.$LogName)
        if ($Records.Count -eq 0) {
            Write-EALog -Level INFO -Message "Log '$LogName' has no content - skipping."
            $responses.Add([pscustomobject]@{ LogName = $LogName; Response = "200:Log does not contain data" }) | Out-Null
            continue
        }

        # DCR custom stream names must be 'Custom-' + a LETTER, so strip any leading
        # underscore from the log name (the client prepends one when CustomLogs is empty).
        $StreamLogName = $LogName.TrimStart('_')
        $StreamName = "$StreamNamePrefix$StreamLogName"
        Write-EALog -Level INFO -Message "Log '$LogName' has $($Records.Count) record(s). Sending to stream '$StreamName' (auto-chunked under 1 MB)."

        try {
            # Send-EADcrLogRecords splits the records into sub-1 MB batches so a large
            # log (e.g. a big AppInventory) no longer fails the whole upload.
            $sendResult = Send-EADcrLogRecords -Records $Records -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId `
                -StreamName $StreamName -AuthHeader $MonitorToken
            Write-EALog -Level INFO -Message "Log '$LogName' sent: $sendResult"
            $responses.Add([pscustomobject]@{ LogName = $LogName; Response = $sendResult }) | Out-Null
        }
        catch {
            # One failed log type must not abort the rest of the batch.
            Write-EALog -Level ERROR -Message "Failed to send log '$LogName': $($_.Exception.Message)"
            $responses.Add([pscustomobject]@{ LogName = $LogName; Response = "500:$($_.Exception.Message)" }) | Out-Null
            $hadError = $true
        }
    }

    return [pscustomobject]@{
        Responses = $responses.ToArray()
        HadError  = $hadError
    }
}

Export-ModuleMember -Function Set-EAContext, Write-EALog, Invoke-EAWithRetry, Get-EAAuthToken, Send-EADcrLogData, Test-EALogName, Get-EALogControl, Invoke-EADcrIngestion
