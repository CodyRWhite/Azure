#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the request checks of ServerLogCollector.

    Run from the function-app folder:
        Invoke-Pester -Path .\test

    run.ps1 is copied below $TestDrive next to a stub of the shared module, so no token is
    requested and nothing is called. The "test" folder is not published (.funcignore).
#>

BeforeAll {
    $script:AppRoot = Split-Path -Path $PSScriptRoot -Parent
    $null = New-Item -ItemType Directory -Force -Path "$TestDrive/ServerLogCollector", "$TestDrive/Modules/EnhancedAnalytics"
    Copy-Item -LiteralPath (Join-Path $script:AppRoot "ServerLogCollector/run.ps1") -Destination "$TestDrive/ServerLogCollector/run.ps1"
    $script:RunPath = "$TestDrive/ServerLogCollector/run.ps1"

    Set-Content -LiteralPath "$TestDrive/Modules/EnhancedAnalytics/EnhancedAnalytics.psm1" -Value @'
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

    $script:TenantId = "11111111-1111-1111-1111-111111111111"
    $script:SubscriptionId = "22222222-2222-2222-2222-222222222222"
    $script:VmId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    $script:ArcId = "/subscriptions/$($script:SubscriptionId)/resourceGroups/rg-test/providers/Microsoft.HybridCompute/machines/server1"
    $script:AzureId = "/subscriptions/$($script:SubscriptionId)/resourceGroups/rg-test/providers/Microsoft.Compute/virtualMachines/server1"

    $script:SavedEnvironment = @{}
    $settings = @{
        TenantID = $script:TenantId; DataCollectionEndpoint = "https://dce.invalid"; ServerDcrImmutableId = "dcr-test"
        AllowedServerSubscriptions = $script:SubscriptionId
    }
    foreach ($name in $settings.Keys) {
        $script:SavedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $settings[$name])
    }

    function global:Invoke-RestMethod {
        param($Method, $Uri, $Headers, $ErrorAction)
        $global:EIArmRequests.Add("$Uri")
        [pscustomobject]@{ name = "server1"; properties = $global:EIArmProperties }
    }
    function global:Push-OutputBinding { param($Name, $Value) $global:EIResponse = $Value }

    function Invoke-Collector {
        param([Parameter(Mandatory)] [string] $Body, [hashtable] $Arm = @{ status = "Connected"; provisioningState = "Succeeded"; vmId = $script:VmId })
        $global:EITokenRequests = [System.Collections.Generic.List[string]]::new()
        $global:EIArmRequests = [System.Collections.Generic.List[string]]::new()
        $global:EIArmProperties = [pscustomobject]$Arm
        $global:EIIngestions = 0
        $global:EIResponse = $null
        & $script:RunPath -Request ([pscustomobject]@{ RawBody = $Body; Body = $null }) -TriggerMetadata @{ InvocationId = "test" }
    }

    function Get-RequestBody {
        # $MachineIdJson is the JSON text of the AzureADDeviceID value; empty leaves it out.
        param([ValidateSet("Arc", "AzureVM")] [string] $Type = "Arc", [string] $MachineIdJson = "`"$($script:VmId)`"", [string] $ResourceId, [string] $Tenant = $script:TenantId)
        $property = if ($Type -eq "Arc") { "ArcResourceId" } else { "AzureResourceId" }
        if (-not $ResourceId) { $ResourceId = if ($Type -eq "Arc") { $script:ArcId } else { $script:AzureId } }
        $machine = if ($MachineIdJson) { "`"AzureADDeviceID`": $MachineIdJson, " }
        "{ $machine`"$property`": `"$ResourceId`", `"AzureADTenantID`": `"$Tenant`", `"LogPayloads`": { `"Servers_DeviceInventory`": [ { `"A`": 1 } ] } }"
    }
}

AfterAll {
    foreach ($name in $script:SavedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $script:SavedEnvironment[$name]) }
    Remove-Item -Path Function:\Invoke-RestMethod, Function:\Push-OutputBinding -ErrorAction SilentlyContinue
    Remove-Variable -Name EITokenRequests, EIArmRequests, EIArmProperties, EIIngestions, EIResponse, EILogControl -Scope Global -ErrorAction SilentlyContinue
    Remove-Module EnhancedAnalytics -Force -ErrorAction SilentlyContinue
}

Describe "ServerLogCollector machine ID" {
    It "accepts <Type> when the machine ID is the vmId that ARM reports" -ForEach @(@{ Type = "Arc" }, @{ Type = "AzureVM" }) {
        Invoke-Collector -Body (Get-RequestBody -Type $Type)
        [int]$global:EIResponse.StatusCode | Should -Be 200
        $global:EIArmRequests.Count | Should -Be 1
        $global:EIIngestions | Should -Be 1
    }

    It "answers 403 for <Type> with <Name>" -ForEach @(
        foreach ($type in "Arc", "AzureVM") {
            @{ Type = $type; Name = "the machine ID of another machine"; Json = '"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"' }
            @{ Type = $type; Name = "no machine ID"; Json = '' }
            @{ Type = $type; Name = "an empty machine ID"; Json = '""' }
            @{ Type = $type; Name = "null as machine ID"; Json = 'null' }
            @{ Type = $type; Name = "a list of machine IDs"; Json = '["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "x"]' }
        }
    ) {
        Invoke-Collector -Body (Get-RequestBody -Type $Type -MachineIdJson $Json)
        [int]$global:EIResponse.StatusCode | Should -Be 403
        $global:EIIngestions | Should -Be 0
        $global:EITokenRequests | Should -Not -Contain "https://monitor.azure.com"
    }

    It "answers 403 for <Type> when ARM reports no vmId, also for an empty machine ID" -ForEach @(@{ Type = "Arc" }, @{ Type = "AzureVM" }) {
        Invoke-Collector -Body (Get-RequestBody -Type $Type -MachineIdJson '""') -Arm @{ status = "Connected"; provisioningState = "Succeeded" }
        [int]$global:EIResponse.StatusCode | Should -Be 403
        $global:EIIngestions | Should -Be 0
    }
}

Describe "ServerLogCollector resource checks" {
    It "answers 403 for an Arc machine that is not connected" {
        Invoke-Collector -Body (Get-RequestBody) -Arm @{ status = "Disconnected"; vmId = $script:VmId }
        [int]$global:EIResponse.StatusCode | Should -Be 403
    }

    It "answers 403 without any request for <Name>" -ForEach @(
        @{ Name = "another subscription"; Id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/rg/providers/Microsoft.HybridCompute/machines/server1" }
        @{ Name = "another resource type"; Id = "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/x" }
        @{ Name = "a host in front of the ID"; Id = "@example.com/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg/providers/Microsoft.HybridCompute/machines/server1" }
        @{ Name = "a query behind the ID"; Id = "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg/providers/Microsoft.HybridCompute/machines/server1?x=" }
    ) {
        Invoke-Collector -Body (Get-RequestBody -ResourceId $Id)
        [int]$global:EIResponse.StatusCode | Should -Be 403
        $global:EITokenRequests.Count | Should -Be 0
        $global:EIArmRequests.Count | Should -Be 0
    }

    It "answers 403 for another tenant" {
        Invoke-Collector -Body (Get-RequestBody -Tenant "44444444-4444-4444-4444-444444444444")
        [int]$global:EIResponse.StatusCode | Should -Be 403
        $global:EITokenRequests.Count | Should -Be 0
    }

    It "answers 400 for a body that is not a JSON object with LogPayloads" {
        Invoke-Collector -Body "not json"
        [int]$global:EIResponse.StatusCode | Should -Be 400
    }

    It "accepts exactly the log names of dcr-config.ServerInventory.json by default" {
        Invoke-Collector -Body (Get-RequestBody)
        $config = Get-Content -Raw -LiteralPath (Join-Path $script:AppRoot "Deploy/dcr-config.ServerInventory.json") | ConvertFrom-Json
        $global:EILogControl.Enabled | Should -BeTrue
        @($global:EILogControl.Names | Sort-Object) | Should -Be @($config.logTypes.name | ForEach-Object { "Servers_$_" } | Sort-Object)
    }

    It "takes POST requests only" {
        $binding = (Get-Content -Raw -LiteralPath (Join-Path $script:AppRoot "ServerLogCollector/function.json") | ConvertFrom-Json).bindings
        @($binding[0].methods) | Should -Be @("post")
    }
}
