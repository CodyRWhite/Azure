##############################
## EndpointLogCollector
##  Workstation inventory collector.
##  Authorization: the request's tenant must match the TenantID app setting AND the
##  device must exist and be enabled in that Entra tenant (Graph lookup). The device ID
##  must be a plain GUID, because it becomes part of the Graph $filter. Both values
##  are claims in the request body, so this is an identifier check, not proof that the
##  request came from that device (see README.md, "What the trust gates prove").
##  Ingestion logic is shared via the EnhancedAnalytics module.
##############################
using namespace System.Net

param($Request, $TriggerMetadata)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\Modules\EnhancedAnalytics\EnhancedAnalytics.psm1') -Force

#region initialize
$CorrelationId = if ($TriggerMetadata.InvocationId) { $TriggerMetadata.InvocationId } else { [guid]::NewGuid().ToString() }
Set-EAContext -CorrelationId $CorrelationId
Write-EALog -Level INFO -Message "EndpointLogCollector received a request."

$StatusCode = [HttpStatusCode]::OK
$ResponseArray = @()

# Configuration from app settings.
$TenantId       = $env:TenantID
$DcrEndpoint    = $env:DataCollectionEndpoint        # shared DCE ingestion URI
$DcrImmutableId = $env:EndpointDcrImmutableId         # workstation DCR
$StreamPrefix   = if ($env:DcrStreamNamePrefix) { $env:DcrStreamNamePrefix } else { 'Custom-' }

# Log names this collector accepts. They match dcr-config.Inventory.json (a test compares them).
# The app settings EndpointLogControl = "false" and AllowedEndpointLogNames change the list.
$DefaultLogNames = @(
    'Workstations_DeviceInventory',
    'Workstations_AppInventory',
    'Workstations_ServicesInventory',
    'Workstations_PlatformSecurityInventory',
    'Workstations_SystemConfigInventory',
    'Workstations_BatteryHealthInventory',
    'Workstations_DockHealthInventory',
    'Workstations_BIOSSettingInventory',
    'Workstations_CollectionMetadata'
)
$LogControl = Get-EALogControl -Control $env:EndpointLogControl -AllowedNames $env:AllowedEndpointLogNames -DefaultNames $DefaultLogNames

# Inbound payload. Parse the RAW body ourselves: the Functions worker's pre-parsed
# $Request.Body collapses single-element nested arrays (e.g. a 1-monitor Monitors
# array) into objects, which then land in Log Analytics as dictionaries instead of
# arrays and break mv-expand. ConvertFrom-Json -AsHashtable preserves array shape
# and keeps the .Keys enumeration used below.
$ParsedBody = try {
    if ($Request.RawBody) { $Request.RawBody | ConvertFrom-Json -AsHashtable -Depth 50 -ErrorAction Stop } else { $Request.Body }
}
catch { $null }
$BodyIsValid = $ParsedBody -is [System.Collections.IDictionary] -and $ParsedBody.LogPayloads -is [System.Collections.IDictionary]
if (-not $BodyIsValid) { $ParsedBody = @{ LogPayloads = @{} } }
$MainPayLoad     = $ParsedBody.LogPayloads
$InboundDeviceID = $ParsedBody.AzureADDeviceID
$InboundTenantID = $ParsedBody.AzureADTenantID

$LogsReceived = New-Object System.Collections.ArrayList
foreach ($Key in $MainPayLoad.Keys) { $LogsReceived.Add($Key) | Out-Null }
Write-EALog -Level INFO -Message "Logs received: $($LogsReceived -join ', ')"
Write-EALog -Level INFO -Message "Inbound DeviceID: $InboundDeviceID | Inbound TenantID: $InboundTenantID | Environment TenantID: $TenantId"
#endregion initialize

#region script
try {
    if (-not $BodyIsValid) {
        Write-EALog -Level WARN -Message "The body is not a JSON object with LogPayloads - Bad Request."
        $StatusCode = [HttpStatusCode]::BadRequest
    }
    elseif ([string]::IsNullOrWhiteSpace($DcrEndpoint) -or [string]::IsNullOrWhiteSpace($DcrImmutableId)) {
        Write-EALog -Level ERROR -Message "DataCollectionEndpoint and/or EndpointDcrImmutableId app settings are not configured."
        $StatusCode = [HttpStatusCode]::InternalServerError
    }
    # Authorization gate part 1: tenant must match ours.
    elseif ($TenantId -ne $InboundTenantID) {
        Write-EALog -Level WARN -Message "Tenant '$InboundTenantID' is not allowed - Forbidden."
        $StatusCode = [HttpStatusCode]::Forbidden
    }
    # The device ID goes into a Graph $filter: accept one string that is a plain GUID and
    # nothing else. The type test matters: -notmatch on a JSON array filters it instead.
    elseif ($InboundDeviceID -isnot [string] -or $InboundDeviceID -notmatch '\A[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}\z') {
        Write-EALog -Level WARN -Message "AzureADDeviceID is not a GUID - Forbidden."
        $StatusCode = [HttpStatusCode]::Forbidden
    }
    else {
        Write-EALog -Level INFO -Message "Request is from the correct tenant."
        $DeviceKey = [guid]::Parse($InboundDeviceID).ToString()

        # Authorization gate part 2: device must exist and be enabled in our Entra tenant.
        $GraphToken = Get-EAAuthToken -Resource "https://graph.microsoft.com"
        if (-not $GraphToken) {
            Write-EALog -Level ERROR -Message "Could not acquire Graph token - aborting."
            $StatusCode = [HttpStatusCode]::InternalServerError
        }
        else {
            $DeviceURI = "https://graph.microsoft.com/v1.0/devices?`$filter=deviceId eq '$DeviceKey'"
            $DeviceIDResponse = (Invoke-EAWithRetry -OperationName "GraphDeviceLookup" -ScriptBlock {
                    Invoke-RestMethod -Method Get -Uri $DeviceURI -ContentType "application/json" -Headers $GraphToken -ErrorAction Stop
                }).value

            $DeviceID = $DeviceIDResponse.deviceId
            $DeviceEnabled = $DeviceIDResponse.accountEnabled
            Write-EALog -Level INFO -Message "Graph device lookup returned DeviceID '$DeviceID' (enabled: $DeviceEnabled)."

            if (-not $DeviceIDResponse) {
                Write-EALog -Level WARN -Message "Device '$InboundDeviceID' not found in tenant - Forbidden."
                $StatusCode = [HttpStatusCode]::Forbidden
            }
            elseif ($DeviceID -ne $DeviceKey) {
                Write-EALog -Level WARN -Message "Returned device does not match inbound device - Forbidden."
                $StatusCode = [HttpStatusCode]::Forbidden
            }
            elseif (-not $DeviceEnabled) {
                Write-EALog -Level WARN -Message "Device '$DeviceID' is disabled in Entra ID - Forbidden."
                $StatusCode = [HttpStatusCode]::Forbidden
            }
            else {
                Write-EALog -Level INFO -Message "Device '$DeviceID' is valid and enabled. Acquiring ingestion token."

                $MonitorToken = Get-EAAuthToken -Resource "https://monitor.azure.com"
                if (-not $MonitorToken) {
                    Write-EALog -Level ERROR -Message "Could not acquire Azure Monitor token - aborting."
                    $StatusCode = [HttpStatusCode]::InternalServerError
                }
                else {
                    $result = Invoke-EADcrIngestion -MainPayLoad $MainPayLoad -LogsReceived $LogsReceived `
                        -MonitorToken $MonitorToken -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId `
                        -StreamNamePrefix $StreamPrefix -LogControlEnabled $LogControl.Enabled -AllowedLogNames $LogControl.AllowedLogNames

                    $ResponseArray = $result.Responses
                    if ($result.HadError) { $StatusCode = [HttpStatusCode]::InternalServerError }
                }
            }
        }
    }
}
catch {
    Write-EALog -Level ERROR -Message "Unhandled error: $($_.Exception.Message)"
    Write-EALog -Level ERROR -Message "$($_.ScriptStackTrace)"
    $StatusCode = [HttpStatusCode]::InternalServerError
    $ResponseArray = @([pscustomobject]@{ LogName = "Function"; Response = "500:Unhandled error - see logs (correlation $CorrelationId)" })
}
#endregion script

$body = $ResponseArray | ConvertTo-Json -Depth 5
Write-EALog -Level INFO -Message "Request complete. StatusCode: $([int]$StatusCode)."

Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $StatusCode
        Body       = $body
    })
