#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the request checks of EndpointLogCollector.

    Run from the function-app folder:
        Invoke-Pester -Path .\test

    run.ps1 is copied below $TestDrive next to a stub of the shared module, so no token is
    requested and nothing is called. The "test" folder is not published (.funcignore).
#>

BeforeAll {
    $appRoot = Split-Path -Path $PSScriptRoot -Parent
    $null = New-Item -ItemType Directory -Force -Path "$TestDrive\EndpointLogCollector", "$TestDrive\Modules\EnhancedAnalytics"
    Copy-Item -LiteralPath (Join-Path $appRoot "EndpointLogCollector\run.ps1") -Destination "$TestDrive\EndpointLogCollector\run.ps1"
    $script:RunPath = "$TestDrive\EndpointLogCollector\run.ps1"

    Set-Content -LiteralPath "$TestDrive\Modules\EnhancedAnalytics\EnhancedAnalytics.psm1" -Value @'
function Set-EAContext { param($CorrelationId) }
function Get-EALogControl { param($Control, $AllowedNames, $DefaultNames) [pscustomobject]@{ Enabled = $true; AllowedLogNames = $DefaultNames } }
function Write-EALog { param($Message, $Level) }
function Invoke-EAWithRetry { param([scriptblock]$ScriptBlock, $OperationName) & $ScriptBlock }
function Get-EAAuthToken { param($Resource) $global:EITokenRequests.Add($Resource); @{ Authorization = "stub" } }
function Invoke-EADcrIngestion {
    param($MainPayLoad, $LogsReceived, $MonitorToken, $DcrEndpoint, $DcrImmutableId, $StreamNamePrefix, $LogControlEnabled, $AllowedLogNames)
    $global:EIIngestions++
    $global:EILogControl = [pscustomobject]@{ Enabled = $LogControlEnabled; Names = $AllowedLogNames }
    [pscustomobject]@{ Responses = @(); HadError = $false }
}
'@

    if (-not ("HttpResponseContext" -as [type])) {
        Add-Type -TypeDefinition "public class HttpResponseContext { public System.Net.HttpStatusCode StatusCode; public string Body; }"
    }

    # The device that the Graph stub knows.
    $script:KnownId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    $script:TenantId = "11111111-1111-1111-1111-111111111111"

    $script:SavedEnvironment = @{}
    $settings = @{ TenantID = $script:TenantId; DataCollectionEndpoint = "https://dce.invalid"; EndpointDcrImmutableId = "dcr-test" }
    foreach ($name in $settings.Keys) {
        $script:SavedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $settings[$name])
    }

    function global:Invoke-RestMethod {
        param($Method, $Uri, $ContentType, $Headers, $ErrorAction)
        $global:EIGraphRequests.Add("$Uri")
        [pscustomobject]@{ value = @([pscustomobject]@{ deviceId = $global:EIKnownId; accountEnabled = $true }) }
    }
    function global:Push-OutputBinding { param($Name, $Value) $global:EIResponse = $Value }

    function Invoke-Collector {
        param([Parameter(Mandatory)] [string] $Body)
        $global:EITokenRequests = [System.Collections.Generic.List[string]]::new()
        $global:EIGraphRequests = [System.Collections.Generic.List[string]]::new()
        $global:EIIngestions = 0
        $global:EIResponse = $null
        $global:EIKnownId = $script:KnownId
        & $script:RunPath -Request ([pscustomobject]@{ RawBody = $Body; Body = $null }) -TriggerMetadata @{ InvocationId = "test" }
    }

    function Get-RequestBody {
        # $DeviceIdJson is the JSON text of the AzureADDeviceID value.
        param([string] $DeviceIdJson)
        $device = if ($DeviceIdJson) { "`"AzureADDeviceID`": $DeviceIdJson, " }
        "{ $device`"AzureADTenantID`": `"$($script:TenantId)`", `"LogPayloads`": { `"Workstations_Test`": [ { `"A`": 1 } ] } }"
    }
}

AfterAll {
    foreach ($name in $script:SavedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $script:SavedEnvironment[$name]) }
    Remove-Item -Path Function:\Invoke-RestMethod, Function:\Push-OutputBinding -ErrorAction SilentlyContinue
    Remove-Variable -Name EITokenRequests, EIGraphRequests, EIIngestions, EIResponse, EIKnownId, EILogControl -Scope Global -ErrorAction SilentlyContinue
    Remove-Module EnhancedAnalytics -Force -ErrorAction SilentlyContinue
}

Describe "EndpointLogCollector device ID" {
    It "accepts <Name> and puts the normalised GUID in the Graph filter" -ForEach @(
        @{ Name = "a lower case GUID"; Json = '"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"' }
        @{ Name = "an upper case GUID"; Json = '"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"' }
    ) {
        Invoke-Collector -Body (Get-RequestBody -DeviceIdJson $Json)

        [int]$global:EIResponse.StatusCode | Should -Be 200
        $global:EIGraphRequests.Count | Should -Be 1
        $global:EIGraphRequests[0] | Should -BeExactly "https://graph.microsoft.com/v1.0/devices?`$filter=deviceId eq 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'"
        $global:EIIngestions | Should -Be 1
    }

    It "answers 403 without any token or Graph request for <Name>" -ForEach @(
        @{ Name = "a quote and an or clause"; Json = '"x'' or deviceId ne ''x"' }
        @{ Name = "a GUID followed by an or clause"; Json = '"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'' or accountEnabled eq true or ''a'' eq ''a"' }
        @{ Name = "an array with one GUID"; Json = '["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]' }
        @{ Name = "an array with two values"; Json = '["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "x"]' }
        @{ Name = "an object"; Json = '{ "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" }' }
        @{ Name = "a number"; Json = '5' }
        @{ Name = "null"; Json = 'null' }
        @{ Name = "an empty string"; Json = '""' }
        @{ Name = "no device ID"; Json = '' }
        @{ Name = "a GUID in braces"; Json = '"{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}"' }
        @{ Name = "a GUID without hyphens"; Json = '"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' }
        @{ Name = "a leading space"; Json = '" aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"' }
        @{ Name = "a trailing space"; Json = '"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa "' }
        @{ Name = "a trailing line break"; Json = '"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\n"' }
        @{ Name = "a placeholder text"; Json = '"NotJoinedToTenant"' }
    ) {
        Invoke-Collector -Body (Get-RequestBody -DeviceIdJson $Json)

        [int]$global:EIResponse.StatusCode | Should -Be 403
        $global:EITokenRequests.Count | Should -Be 0
        $global:EIGraphRequests.Count | Should -Be 0
        $global:EIIngestions | Should -Be 0
    }
}

Describe "EndpointLogCollector request body and log names" {
    It "answers 400 for <Name>" -ForEach @(
        @{ Name = "text that is not JSON"; Body = "not json" }
        @{ Name = "a JSON array"; Body = "[1, 2]" }
        @{ Name = "no LogPayloads"; Body = '{ "AzureADDeviceID": "x" }' }
        @{ Name = "LogPayloads as text"; Body = '{ "LogPayloads": "x" }' }
    ) {
        Invoke-Collector -Body $Body
        [int]$global:EIResponse.StatusCode | Should -Be 400
        $global:EITokenRequests.Count | Should -Be 0
        $global:EIIngestions | Should -Be 0
    }

    It "accepts exactly the log names of dcr-config.Inventory.json by default" {
        Invoke-Collector -Body (Get-RequestBody -DeviceIdJson '"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"')
        $config = Get-Content -Raw -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) "Deploy/dcr-config.Inventory.json") | ConvertFrom-Json
        $global:EILogControl.Enabled | Should -BeTrue
        @($global:EILogControl.Names | Sort-Object) | Should -Be @($config.logTypes.name | ForEach-Object { "Workstations_$_" } | Sort-Object)
    }

    It "takes POST requests only" {
        $binding = (Get-Content -Raw -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) "EndpointLogCollector/function.json") | ConvertFrom-Json).bindings
        @($binding[0].methods) | Should -Be @("post")
    }
}
