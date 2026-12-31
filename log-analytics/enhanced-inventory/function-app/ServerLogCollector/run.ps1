##############################
## ServerLogCollector
##  Server / infrastructure inventory collector. Handles BOTH Azure Arc-connected
##  machines (ArcResourceId) and native Azure VMs (AzureResourceId) - neither is an
##  Entra-joined device, so there is no Graph device object to verify; instead the
##  inbound ARM resourceId is validated against ARM via the Managed Identity.
##  Authorization stages:
##    1. Tenant ID must match ours (enforced when the payload carries one; Arc
##       always does, native VMs only when they have a managed identity).
##    2. The resourceId's subscription must be in the allow-list.
##    3. The resourceId must resolve via ARM to a healthy resource:
##         - Arc machine     -> properties.status == Connected
##         - Azure VM        -> properties.provisioningState == Succeeded
##    4. properties.vmId of that resource must be the machine ID in the payload.
##       All of these are values in the request body: a check of identifiers, not
##       proof of the sender (see README.md, "What the trust gates prove").
##  The MI must have read on every subscription servers/VMs may live in:
##    Microsoft.HybridCompute/machines/read  (Arc)
##    Microsoft.Compute/virtualMachines/read (Azure VMs)
##  (grant at Management Group level or per-sub). Ingestion logic is shared via
##  the EnhancedAnalytics module.
##############################
using namespace System.Net

param($Request, $TriggerMetadata)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\Modules\EnhancedAnalytics\EnhancedAnalytics.psm1') -Force

#region initialize
$CorrelationId = if ($TriggerMetadata.InvocationId) { $TriggerMetadata.InvocationId } else { [guid]::NewGuid().ToString() }
Set-EAContext -CorrelationId $CorrelationId
Write-EALog -Level INFO -Message "ServerLogCollector received a request."

$StatusCode = [HttpStatusCode]::OK
$ResponseArray = @()

# Configuration from app settings.
$TenantId        = $env:TenantID
$DcrEndpoint     = $env:DataCollectionEndpoint        # shared DCE ingestion URI
$DcrImmutableId  = $env:ServerDcrImmutableId           # server-specific DCR
$StreamPrefix    = if ($env:DcrStreamNamePrefix) { $env:DcrStreamNamePrefix } else { 'Custom-' }

# Allowed subscription IDs (comma-separated). The Arc resourceId's subscriptionId
# must be in this list so servers from unknown subscriptions are rejected.
[string[]]$AllowedSubscriptions = ($env:AllowedServerSubscriptions -split ',').Trim() | Where-Object { $_ }

# Log names this collector accepts. They match dcr-config.ServerInventory.json (a test compares them).
# The app settings ServerLogControl = "false" and AllowedServerLogNames change the list.
$DefaultLogNames = @(
    'Servers_DeviceInventory',
    'Servers_AppInventory',
    'Servers_ServicesInventory',
    'Servers_PlatformSecurityInventory',
    'Servers_SystemConfigInventory',
    'Servers_CollectionMetadata'
)
$LogControl = Get-EALogControl -Control $env:ServerLogControl -AllowedNames $env:AllowedServerLogNames -DefaultNames $DefaultLogNames

# Inbound payload. Servers/VMs send an ARM resourceId instead of relying on a
# Graph device object (they are not Entra-joined). Arc machines populate
# ArcResourceId; native Azure VMs populate AzureResourceId. Parse the RAW body
# ourselves: the Functions worker's pre-parsed $Request.Body collapses
# single-element nested arrays into objects, which then land in Log Analytics as
# dictionaries instead of arrays and break mv-expand. ConvertFrom-Json
# -AsHashtable preserves array shape and keeps .Keys.
$ParsedBody = try {
    if ($Request.RawBody) { $Request.RawBody | ConvertFrom-Json -AsHashtable -Depth 50 -ErrorAction Stop } else { $Request.Body }
}
catch { $null }
$BodyIsValid = $ParsedBody -is [System.Collections.IDictionary] -and $ParsedBody.LogPayloads -is [System.Collections.IDictionary]
if (-not $BodyIsValid) { $ParsedBody = @{ LogPayloads = @{} } }
$MainPayLoad      = $ParsedBody.LogPayloads
$InboundArcId     = $ParsedBody.ArcResourceId         # .../Microsoft.HybridCompute/machines/{name}
$InboundVmResId   = $ParsedBody.AzureResourceId       # .../Microsoft.Compute/virtualMachines/{name}
$InboundTenantID  = $ParsedBody.AzureADTenantID
$InboundVmId      = $ParsedBody.AzureADDeviceID        # IMDS/Arc vmId, compared with the vmId that ARM reports

# Prefer Arc, then native Azure VM. Classify the resource type from the provider
# segment so the right ARM api-version and health check are applied below.
# The caller controls this value and it becomes part of the ARM request URL, which carries
# the managed identity token. Only a complete, well-formed resource ID is accepted: anything
# before the leading slash, or any extra segment or query, could change where the token goes.
# The [string] cast matters too: -match on a JSON array would filter it instead of testing it.
[string]$InboundResourceId = if (-not [string]::IsNullOrWhiteSpace($InboundArcId)) { $InboundArcId }
                             elseif (-not [string]::IsNullOrWhiteSpace($InboundVmResId)) { $InboundVmResId }
                             else { "" }
$ResourceIdPrefix = '\A/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[-\w.()]*[-\w()]/providers/'
$ResourceType = switch -Regex ($InboundResourceId) {
    ($ResourceIdPrefix + 'Microsoft\.HybridCompute/machines/[-\w.]*[-\w]\z')  { "Arc"; break }
    ($ResourceIdPrefix + 'Microsoft\.Compute/virtualMachines/[-\w.]*[-\w]\z') { "AzureVM"; break }
    default { "Unknown" }
}

$LogsReceived = New-Object System.Collections.ArrayList
foreach ($Key in $MainPayLoad.Keys) { $LogsReceived.Add($Key) | Out-Null }
Write-EALog -Level INFO -Message "Logs received: $($LogsReceived -join ', ')"
Write-EALog -Level INFO -Message "Inbound ResourceId: $InboundResourceId | Type: $ResourceType | Inbound TenantID: $InboundTenantID | Environment TenantID: $TenantId"
#endregion initialize

#region script
try {
    if (-not $BodyIsValid) {
        Write-EALog -Level WARN -Message "The body is not a JSON object with LogPayloads - Bad Request."
        $StatusCode = [HttpStatusCode]::BadRequest
    }
    elseif ([string]::IsNullOrWhiteSpace($DcrEndpoint) -or [string]::IsNullOrWhiteSpace($DcrImmutableId)) {
        Write-EALog -Level ERROR -Message "DataCollectionEndpoint and/or ServerDcrImmutableId app settings are not configured."
        $StatusCode = [HttpStatusCode]::InternalServerError
    }
    elseif ([string]::IsNullOrWhiteSpace($InboundResourceId)) {
        Write-EALog -Level WARN -Message "No ArcResourceId or AzureResourceId in payload - Forbidden."
        $StatusCode = [HttpStatusCode]::Forbidden
    }
    elseif ($ResourceType -eq "Unknown") {
        Write-EALog -Level WARN -Message "ResourceId '$InboundResourceId' is neither an Arc machine nor an Azure VM - Forbidden."
        $StatusCode = [HttpStatusCode]::Forbidden
    }
    # Authorization gate part 1: tenant must match ours. Arc always sends a tenant;
    # native Azure VMs only do when they have a managed identity, so this is enforced
    # only when a tenant is supplied (the subscription allow-list + ARM lookup below
    # otherwise prove the resource lives in our tenant).
    elseif (-not [string]::IsNullOrWhiteSpace($InboundTenantID) -and $TenantId -ne $InboundTenantID) {
        Write-EALog -Level WARN -Message "Tenant '$InboundTenantID' is not allowed - Forbidden."
        $StatusCode = [HttpStatusCode]::Forbidden
    }
    else {
        # Authorization gate part 2: subscription must be in the allow-list.
        # resourceId format: /subscriptions/{sub}/resourceGroups/{rg}/providers/{provider}/{type}/{name}
        $segments = $InboundResourceId.TrimStart('/') -split '/'
        $InboundSubscriptionId = if ($segments.Count -ge 2) { $segments[1] } else { '' }
        Write-EALog -Level INFO -Message "Parsed SubscriptionId: '$InboundSubscriptionId'"

        if ([string]::IsNullOrWhiteSpace($InboundSubscriptionId)) {
            Write-EALog -Level WARN -Message "Could not parse subscriptionId from resourceId - Forbidden."
            $StatusCode = [HttpStatusCode]::Forbidden
        }
        elseif ($AllowedSubscriptions.Count -eq 0) {
            Write-EALog -Level ERROR -Message "AllowedServerSubscriptions app setting is not configured."
            $StatusCode = [HttpStatusCode]::InternalServerError
        }
        elseif ($AllowedSubscriptions -notcontains $InboundSubscriptionId) {
            Write-EALog -Level WARN -Message "SubscriptionId '$InboundSubscriptionId' is not in AllowedServerSubscriptions - Forbidden."
            $StatusCode = [HttpStatusCode]::Forbidden
        }
        else {
            Write-EALog -Level INFO -Message "SubscriptionId '$InboundSubscriptionId' is allowed."

            # Authorization gate part 3: verify the resource exists and is healthy via
            # the ARM API. The MI needs read on the resource type:
            #   Arc     -> Microsoft.HybridCompute/machines/read (status == Connected)
            #   AzureVM -> Microsoft.Compute/virtualMachines/read (provisioningState == Succeeded)
            # In both cases properties.vmId must be the machine ID in the payload.
            $ArmToken = Get-EAAuthToken -Resource "https://management.azure.com"
            if (-not $ArmToken) {
                Write-EALog -Level ERROR -Message "Could not acquire ARM token - aborting."
                $StatusCode = [HttpStatusCode]::InternalServerError
            }
            else {
                $ArmApiVersion = if ($ResourceType -eq "Arc") { "2022-12-27" } else { "2023-07-01" }
                $ArmUri = "https://management.azure.com$($InboundResourceId)?api-version=$ArmApiVersion"
                $ArmResource = $null
                try {
                    $ArmResource = Invoke-EAWithRetry -OperationName "$ResourceType`Lookup" -ScriptBlock {
                        Invoke-RestMethod -Method Get -Uri $ArmUri -Headers $ArmToken -ErrorAction Stop
                    }
                }
                catch {
                    Write-EALog -Level WARN -Message "$ResourceType resource lookup failed: $($_.Exception.Message)"
                }

                # Evaluate resource health per type; $ResourceVerified gates ingestion.
                $ResourceVerified = $false
                if (-not $ArmResource) {
                    Write-EALog -Level WARN -Message "$ResourceType resource '$InboundResourceId' not found - Forbidden."
                }
                elseif ($ResourceType -eq "Arc") {
                    $ArcStatus = $ArmResource.properties.status
                    Write-EALog -Level INFO -Message "Arc machine '$($ArmResource.name)' status: '$ArcStatus'."
                    if ($ArcStatus -ne 'Connected') {
                        Write-EALog -Level WARN -Message "Arc machine '$($ArmResource.name)' is '$ArcStatus' (not Connected) - Forbidden."
                    }
                    else { $ResourceVerified = $true }
                }
                else {
                    $ProvState = $ArmResource.properties.provisioningState
                    Write-EALog -Level INFO -Message "Azure VM '$($ArmResource.name)' provisioningState: '$ProvState'."
                    if ($ProvState -ne 'Succeeded') {
                        Write-EALog -Level WARN -Message "Azure VM '$($ArmResource.name)' provisioningState '$ProvState' (not Succeeded) - Forbidden."
                    }
                    else { $ResourceVerified = $true }
                }

                # The machine reads its own vmId from the Arc agent or IMDS; ARM knows the same value.
                # The type test matters: -eq on a JSON array filters it instead of comparing.
                if ($ResourceVerified) {
                    $ArmVmId = "$($ArmResource.properties.vmId)"
                    if ($InboundVmId -isnot [string] -or [string]::IsNullOrWhiteSpace($ArmVmId) -or $ArmVmId -ne $InboundVmId) {
                        Write-EALog -Level WARN -Message "The machine ID in the payload is missing or is not the vmId of '$($ArmResource.name)' - Forbidden."
                        $ResourceVerified = $false
                    }
                }

                if (-not $ResourceVerified) {
                    $StatusCode = [HttpStatusCode]::Forbidden
                }
                else {
                    Write-EALog -Level INFO -Message "$ResourceType resource verified. Acquiring ingestion token."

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
