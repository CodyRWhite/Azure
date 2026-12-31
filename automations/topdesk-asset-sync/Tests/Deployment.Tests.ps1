<#
.SYNOPSIS
    Pester tests for the scripts in Deployment\. No live dependencies.

.DESCRIPTION
    The scripts are run as they are, but every command that would reach Azure or Microsoft Graph is
    replaced by a function here that records the call in $fake and answers from memory. The fakes
    show that the scripts make the intended calls in the intended order; they do not prove that
    Azure accepts them.
#>

BeforeAll {
    $deployment = (Resolve-Path (Join-Path $PSScriptRoot "..\Deployment")).ProviderPath
    $runbookPath = (Resolve-Path (Join-Path $PSScriptRoot "..\Runbooks\Sync-HelpdeskAssets.ps1")).ProviderPath
    $grantScript  = Join-Path $deployment "Grant-AssetSyncPermissions.ps1"
    $esxiScript   = Join-Path $deployment "Set-EsxiHostTags.ps1"
    $subscription = "22222222-2222-2222-2222-222222222222"

    function New-Fake {
        @{ SignedIn = $true; Calls = [System.Collections.Generic.List[string]]::new()
           Hosts = @(); Bodies = @{}; Roles = @(); GraphAssignments = @(); FailRole = "" }
    }
    function New-FakeAzResponse {
        param([int] $StatusCode, $Data)
        [pscustomobject]@{ StatusCode = $StatusCode; Content = $(if ($Data -is [string]) { $Data } else { $Data | ConvertTo-Json -Depth 10 }) }
    }

    function Get-AzContext { if ($fake.SignedIn) { [pscustomobject]@{ Name = "fake" } } }
    function Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = "not-a-token" } }

    function Invoke-AzRestMethod {
        param([string] $Method, [string] $Uri, [string] $Path, [string] $Payload, [switch] $WhatIf)
        $address = "$Uri$Path" -replace '\?.*$', ''
        $fake.Calls.Add("$Method $address")
        if ($Payload) { $fake.Bodies["$Method $address"] = $Payload | ConvertFrom-Json }

        if ($address -like "*Microsoft.ResourceGraph/resources") { return New-FakeAzResponse 200 @{ data = @($fake.Hosts | ForEach-Object { @{ id = $_.id; moName = $_.moName } }) } }
        if ($address -like "*/hosts/*") {
            $resource = $fake.Hosts | Where-Object { $_.id -eq $address }
            if ($Method -eq "PATCH") { $resource.tags = ($Payload | ConvertFrom-Json -AsHashtable).tags }
            return New-FakeAzResponse 200 @{ id = $resource.id; tags = $resource.tags }
        }
        return New-FakeAzResponse 404 "not found"
    }

    function Invoke-RestMethod {
        param($Method, $Uri, $ContentType, $Authentication, $Token, $Body)
        $fake.Calls.Add("$Method $($Uri -replace '\?.*$', '')")
        if ($Uri -like "*/servicePrincipals[?]*") {
            return [pscustomobject]@{ value = @([pscustomobject]@{ id = "graph-sp"; appRoles = @(
                [pscustomobject]@{ id = "role-1"; value = "DeviceManagementManagedDevices.Read.All"; allowedMemberTypes = @("Application") }) }) }
        }
        if ($Method -eq "POST") { $fake.GraphAssignments += ($Body | ConvertFrom-Json); return }
        return [pscustomobject]@{ value = @($fake.GraphAssignments) }
    }

    function Get-AzRoleAssignment {
        param($ObjectId, $RoleDefinitionName, $Scope)
        $fake.Calls.Add("GET role $RoleDefinitionName")
        $fake.Roles | Where-Object { $_.Role -eq $RoleDefinitionName }
    }
    function New-AzRoleAssignment {
        param($ObjectId, $ObjectType, $RoleDefinitionName, $Scope)
        if ($RoleDefinitionName -eq $fake.FailRole) { throw "forbidden" }
        $fake.Calls.Add("NEW role $RoleDefinitionName")
        $fake.Roles += [pscustomobject]@{ Role = $RoleDefinitionName; Scope = $Scope }
    }

    function Get-FakeWrite { @($fake.Calls | Where-Object { $_ -match '^(PUT|POST|PATCH|DELETE|NEW) ' -and $_ -notlike "*ResourceGraph*" }) }
}

Describe "Shipped scripts" {
    It "<_> parses and is plain ASCII" -ForEach @("Grant-AssetSyncPermissions.ps1", "Set-EsxiHostTags.ps1") {
        $path = Join-Path $deployment $_
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors) | Out-Null
        $parseErrors.Count | Should -Be 0
        @([IO.File]::ReadAllBytes($path) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
}

Describe "Set-EsxiHostTags" {
    BeforeEach { $fake = New-Fake }
    BeforeAll {
        $hostsFile = Join-Path $TestDrive "hosts.json"
        function New-HostEntry { [ordered]@{ HostName = "esx-a"; SerialNumber = "SN-0001"; Make = "Contoso"; Model = "Rack 1"; CpuModel = "CPU 1"; CpuCores = 16; MemoryGB = 256 } }
        function Set-HostsFile { param([object[]] $Entries) ConvertTo-Json -InputObject $Entries -Depth 4 | Set-Content -LiteralPath $hostsFile }
        function Invoke-EsxiScript { param([switch] $Apply) & $esxiScript -SubscriptionId $subscription -HostTagsPath $hostsFile -Apply:$Apply 3>$null 6>$null }
        $resourceId = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.ConnectedVMwarevSphere/hosts/h1"
    }

    It "writes exactly the tag names the runbook reads" {
        $query = @(Get-Content -LiteralPath $runbookPath | Where-Object { $_ -match "type =~ 'microsoft\.connectedvmwarevsphere/hosts'" })
        $query.Count | Should -Be 1
        $read = @([regex]::Matches($query[0], 'tags\.(\w+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($esxiScript, [ref]$null, [ref]$null)
        $assignment = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$esxiTagNames' }, $true)
        $written = @(& ([scriptblock]::Create($assignment.Right.Extent.Text)) | Sort-Object)
        $written | Should -BeExactly $read
        $example = Get-Content -LiteralPath (Join-Path $deployment "esxi-host-tags.example.json") -Raw | ConvertFrom-Json
        @($example[0].PSObject.Properties.Name | Where-Object { $_ -ne "HostName" } | Sort-Object) | Should -BeExactly $read
    }
    It "refuses the shipped example before contacting Azure" {
        { & $esxiScript -SubscriptionId $subscription -HostTagsPath (Join-Path $deployment "esxi-host-tags.example.json") } | Should -Throw "*placeholders*HostName*SerialNumber*"
        $fake.Calls.Count | Should -Be 0
    }
    It "refuses an angle-bracket subscription from the README" {
        { & $esxiScript -SubscriptionId "<subscription-id>" } | Should -Throw "*GUID*"
        $fake.Calls.Count | Should -Be 0
    }
    It "refuses a placeholder subscription" {
        Set-HostsFile (New-HostEntry)
        { & $esxiScript -SubscriptionId "00000000-0000-0000-0000-000000000002" -HostTagsPath $hostsFile } | Should -Throw "*placeholder*SubscriptionId*"
        $fake.Calls.Count | Should -Be 0
    }
    It "refuses <name>" -ForEach @(
        @{ name = "a tag the sync does not read"; change = { param($e) $e.Manufacturer = "Contoso" }; message = "*Manufacturer is not a tag the sync reads*" }
        @{ name = "a tag in the wrong case"; change = { param($e) $e.Remove("Make"); $e["make"] = "Contoso" }; message = "*make is not a tag the sync reads*" }
        @{ name = "a missing serial"; change = { param($e) $e.SerialNumber = " " }; message = "*no SerialNumber*" }
        @{ name = "a missing host name"; change = { param($e) $e.HostName = "" }; message = "*no HostName*" }
        @{ name = "cores that are not a number"; change = { param($e) $e.CpuCores = "2x8" }; message = "*CpuCores must be*" }
        @{ name = "a serial that is a list"; change = { param($e) $e.SerialNumber = @("SN-1", "SN-2") }; message = "*SerialNumber must be one value*" }
        @{ name = "a model that is an object"; change = { param($e) $e.Model = @{ a = "b" } }; message = "*Model must be one value*" }
        @{ name = "memory with a unit"; change = { param($e) $e.MemoryGB = "256 GB" }; message = "*MemoryGB must be*" }
    ) {
        $entry = New-HostEntry; & $change $entry; Set-HostsFile $entry
        { Invoke-EsxiScript } | Should -Throw $message
        $fake.Calls.Count | Should -Be 0
    }
    It "refuses two hosts with the same serial or the same short name" {
        $second = New-HostEntry; $second.HostName = "ESX-A.contoso.com"; $second.SerialNumber = "sn0001"
        Set-HostsFile (New-HostEntry), $second
        { Invoke-EsxiScript } | Should -Throw "*repeats the HostName*repeats the SerialNumber*"
    }
    It "changes nothing without -Apply" {
        Set-HostsFile (New-HostEntry)
        $fake.Hosts = @(@{ id = $resourceId; moName = "esx-a.contoso.com"; tags = @{} })
        Invoke-EsxiScript
        Get-FakeWrite | Should -BeNullOrEmpty
    }
    It "writes the tags with -Apply, keeps other tags, fixes the case and is then up to date" {
        Set-HostsFile (New-HostEntry)
        $fake.Hosts = @(@{ id = $resourceId; moName = "esx-a.contoso.com"; tags = @{ Owner = "team"; make = "Contoso" } })
        Invoke-EsxiScript -Apply
        $tags = $fake.Bodies["PATCH $resourceId"].tags
        @($tags.PSObject.Properties.Name | Sort-Object) | Should -BeExactly @("CpuCores", "CpuModel", "Make", "MemoryGB", "Model", "Owner", "SerialNumber")
        $tags.CpuCores | Should -BeExactly "16"
        $fake.Calls.Clear()
        Invoke-EsxiScript -Apply
        Get-FakeWrite | Should -BeNullOrEmpty
    }
    It "does not take one IP address for another" {
        $entry = New-HostEntry; $entry.HostName = "10.0.0.5"; Set-HostsFile $entry
        $fake.Hosts = @(@{ id = $resourceId; moName = "10.0.0.6"; tags = @{} })
        Invoke-EsxiScript -Apply
        Get-FakeWrite | Should -BeNullOrEmpty
    }
    It "tags two hosts that are named by IP address" {
        $first = New-HostEntry; $first.HostName = "10.0.0.5"
        $second = New-HostEntry; $second.HostName = "10.0.0.6"; $second.SerialNumber = "SN-0002"
        Set-HostsFile $first, $second
        $fake.Hosts = @(@{ id = "$resourceId-1"; moName = "10.0.0.5"; tags = @{} }, @{ id = "$resourceId-2"; moName = "10.0.0.6"; tags = @{} })
        Invoke-EsxiScript -Apply
        $fake.Bodies["PATCH $resourceId-1"].tags.SerialNumber | Should -BeExactly "SN-0001"
        $fake.Bodies["PATCH $resourceId-2"].tags.SerialNumber | Should -BeExactly "SN-0002"
    }
    It "skips a name that matches two resources" {
        Set-HostsFile (New-HostEntry)
        $fake.Hosts = @(@{ id = "$resourceId-1"; moName = "esx-a"; tags = @{} }, @{ id = "$resourceId-2"; moName = "esx-a"; tags = @{} })
        Invoke-EsxiScript -Apply
        Get-FakeWrite | Should -BeNullOrEmpty
    }
}

Describe "Grant-AssetSyncPermissions" {
    BeforeEach { $fake = New-Fake }
    BeforeAll {
        $grant = @{
            PrincipalId          = "44444444-4444-4444-4444-444444444444"
            WorkspaceResourceId  = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/law"
            KeyVaultResourceId   = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv"
            ServerSubscriptionId = @($subscription, "55555555-5555-5555-5555-555555555555")
        }
        function Invoke-Grant { param([hashtable] $Change = @{}) $arguments = $grant.Clone(); foreach ($key in $Change.Keys) { $arguments[$key] = $Change[$key] }; & $grantScript @arguments 3>$null 6>$null }
    }

    It "refuses a placeholder in <name> before contacting Azure" -ForEach @(
        @{ name = "PrincipalId"; value = "00000000-0000-0000-0000-000000000004" }
        @{ name = "WorkspaceResourceId"; value = "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/your-resource-group/providers/Microsoft.OperationalInsights/workspaces/law" }
        @{ name = "KeyVaultResourceId"; value = "/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv" }
        @{ name = "ServerSubscriptionId"; value = @("00000000-0000-0000-0000-000000000002") }
    ) {
        { Invoke-Grant @{ $name = $value } } | Should -Throw "*placeholder*$name*"
        $fake.Calls.Count | Should -Be 0
    }
    It "refuses a resource ID of the wrong kind" {
        { Invoke-Grant @{ KeyVaultResourceId = $grant.WorkspaceResourceId } } | Should -Throw "*Key Vault*"
    }
    It "grants only the Graph role when no scope is given" {
        & $grantScript -PrincipalId $grant.PrincipalId 6>$null
        $fake.Roles.Count | Should -Be 0
        $fake.GraphAssignments.Count | Should -Be 1
    }
    It "adds only what the Deploy to Azure button leaves out" {
        $other = "55555555-5555-5555-5555-555555555555"
        $fake.Roles = @([pscustomobject]@{ Role = "Reader"; Scope = "/subscriptions/$subscription" })
        & $grantScript -PrincipalId $grant.PrincipalId -ServerSubscriptionId $subscription, $other 6>$null
        @(Get-FakeWrite) | Should -Be @("NEW role Reader", "POST https://graph.microsoft.com/v1.0/servicePrincipals/$($grant.PrincipalId)/appRoleAssignments")
    }
    It "grants the four permissions once" {
        Invoke-Grant
        @($fake.Roles.Role) | Should -Be @("Log Analytics Reader", "Key Vault Secrets User", "Reader", "Reader")
        $fake.GraphAssignments.Count | Should -Be 1
        $fake.Calls.Clear()
        Invoke-Grant
        Get-FakeWrite | Should -BeNullOrEmpty
    }
    It "changes nothing with -WhatIf, signed in or not" {
        Invoke-Grant @{ WhatIf = $true }
        Get-FakeWrite | Should -BeNullOrEmpty
        $fake.Calls.Clear(); $fake.SignedIn = $false
        Invoke-Grant @{ WhatIf = $true }
        $fake.Calls.Count | Should -Be 0
    }
    It "carries on after a failed grant and ends with an error that names it" {
        $fake.FailRole = "Key Vault Secrets User"
        { Invoke-Grant } | Should -Throw "*Still missing: Key Vault Secrets User*"
        $fake.Roles.Count | Should -Be 3
        $fake.GraphAssignments.Count | Should -Be 1
    }
}
