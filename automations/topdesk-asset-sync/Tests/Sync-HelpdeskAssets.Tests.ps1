<#
.SYNOPSIS
    Pester tests for Runbooks\Sync-HelpdeskAssets.ps1. No live dependencies.

.DESCRIPTION
    The runbook is one script that connects to Graph, Azure and TopDesk as soon as it runs, so it
    is never executed here. Instead its AST is parsed and only the pieces under test are loaded:
    the $laptopModelPatterns table and the helper functions. TopDesk is replaced by an in-memory
    fake of the Asset Management API (Invoke-TdApi), which also enforces the behaviours the real
    API has: archived assets reject edits, updates need the current @etag, and templates cannot
    be changed.

    Covered:
      Configuration       the shipped example is refused until its placeholders are replaced.
      Model patterns      which models count as laptops when no chassis data exists. Every
                          change to $laptopModelPatterns should add a row here.
      Correction gate     which template conflicts may be corrected on the fly.
      -OLD naming         first free <serial>-OLD, -OLD2 ...
      Repair              the rename / archive / create / copy sequence, and that a failure part
                          way leaves the state it reached and never throws.

.EXAMPLE
    Invoke-Pester '.\Tests\Sync-HelpdeskAssets.Tests.ps1' -Output Detailed
#>

BeforeAll {
    $runbookPath = Join-Path $PSScriptRoot "..\Runbooks\Sync-HelpdeskAssets.ps1"
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $runbookPath), [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "Runbook does not parse: $($parseErrors[0].Message)" }

    $patternAssignment = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$laptopModelPatterns'
    }, $true)
    $script:laptopModelPatterns = & ([scriptblock]::Create($patternAssignment.Right.Extent.Text))

    function Test-LaptopModel {
        # Same expression the runbook uses to pick the bucket.
        param([string] $Model)
        [bool]($script:laptopModelPatterns | Where-Object { $Model -match $_ })
    }

    $wanted = @(
        "ConvertTo-TdWireValue", "Get-TdTemplateFieldName", "Get-TdArchivingReasonId", "Set-TdAssetArchived",
        "Save-TdAsset", "Get-TemplateCorrectionBlocker", "Get-OldAssetName", "Find-TdAssetByName",
        "Repair-TdAssetTemplate", "Format-RepairStep", "Get-ConfigPlaceholder", "ConvertTo-SyncConfig",
        "Test-ExcludedServerName"
    )
    $functions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    foreach ($name in $wanted) {
        $definition = $functions | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if (-not $definition) { throw "Function '$name' not found in the runbook." }
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    # Script-level values the runbook functions read.
    $script:WhatIfMode = $false
    $script:protectedFields = @("asset-tag", "purchase-order", "purchase-date", "purchase-price", "warranty-date", "warranty-type", "category", "specification")
    $script:fillOnlyIfEmptyFields = @("site")
    $script:financialFields = @("asset-tag", "purchase-order", "purchase-date", "purchase-price", "warranty-date", "warranty-type", "site")
    $script:templateIds = @{
        Laptop = "T-LAPTOP"; Workstation = "T-WORKSTATION"; MobileDevice = "T-MOBILE"; Server = "T-SERVER"
    }
    $script:templateNameById = @{}
    foreach ($entry in $script:templateIds.GetEnumerator()) { $script:templateNameById[$entry.Value] = $entry.Key }

    $commonFields = @("name", "name-1", "serial-number", "model", "manufacturer", "device-type")
    $script:templateFields = @{
        "T-LAPTOP"      = $commonFields + $script:financialFields
        "T-WORKSTATION" = $commonFields + $script:financialFields
        # Mobile Device has no asset-tag or site.
        "T-MOBILE"      = $commonFields + @("purchase-order", "purchase-date", "purchase-price", "warranty-date", "warranty-type", "jailbroken")
    }

    function Reset-FakeTopDesk {
        $script:assets = @{}
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:failOn = $null
        $script:throwOn = $null
        $script:nextId = 1
        $script:templateFieldCache = @{}
        $script:archivingReasons = $null
    }

    function Add-FakeAsset {
        param([string] $Unid, [string] $Name, [string] $TypeId, [bool] $Archived, [hashtable] $Fields = @{})
        $asset = @{ unid = $Unid; name = $Name; type_id = $TypeId; archived = $Archived; "@etag" = "etag-$Unid-0" }
        foreach ($key in $Fields.Keys) { $asset[$key] = $Fields[$key] }
        $script:assets[$Unid] = $asset
        return [pscustomobject]@{ unid = $Unid; name = $Name; type_id = $TypeId; archived = $Archived }
    }

    function New-FakeResponse {
        param([int] $StatusCode, $Data, [string] $Text = "")
        [pscustomobject]@{ StatusCode = $StatusCode; Text = $Text; Data = $Data }
    }

    function Invoke-TdApi {
        # In-memory TopDesk Asset Management API.
        param([string] $Method = "GET", [string] $Path, $Body, [string] $ContentType = "application/json", [int] $MaxAttempts = 4)
        $call = "$Method $Path"
        $script:calls.Add($call)
        if ($script:throwOn -and $call -like $script:throwOn) { throw "simulated network failure" }
        if ($script:failOn -and $call -like $script:failOn) { return New-FakeResponse 500 $null "simulated failure" }

        if ($Method -eq "GET" -and $Path -eq "/tas/api/archiving-reasons") {
            return New-FakeResponse 200 @([pscustomobject]@{ id = "reason-1"; name = "No longer valid" })
        }
        if ($Method -eq "GET" -and $Path -match "^/tas/api/assetmgmt/templates/(.+)$") {
            $fields = [ordered]@{}
            foreach ($field in $script:templateFields[$Matches[1]]) { $fields[$field] = @{} }
            return New-FakeResponse 200 ([pscustomobject]@{ fields = [pscustomobject]$fields })
        }
        if ($Method -eq "GET" -and $Path -match "^/tas/api/assetmgmt/assets\?\`$filter=name eq '(.+)'$") {
            $name = $Matches[1].Replace("''", "'")
            $rows = @($script:assets.Values | Where-Object { $_.name -eq $name } |
                ForEach-Object { [pscustomobject]@{ id = $_.unid; name = $_.name; archived = $_.archived } })
            return New-FakeResponse 200 ([pscustomobject]@{ dataSet = $rows })
        }
        if ($Method -eq "GET" -and $Path -match "^/tas/api/assetmgmt/assets/([^/?]+)$") {
            $asset = $script:assets[$Matches[1]]
            if (-not $asset) { return New-FakeResponse 404 $null }
            return New-FakeResponse 200 ([pscustomobject]@{ data = [pscustomobject]$asset.Clone() })
        }
        if ($Method -eq "POST" -and $Path -match "^/tas/api/assetmgmt/assets/([^/]+)/(archive|unarchive)$") {
            $asset = $script:assets[$Matches[1]]
            if ($Matches[2] -eq "archive") {
                if (-not ($Body | ConvertFrom-Json).reasonId) { return New-FakeResponse 400 $null "reasonId is missing" }
                $asset.archived = $true
            }
            else { $asset.archived = $false }
            $asset["@etag"] = "etag-$($asset.unid)-$([guid]::NewGuid())"
            return New-FakeResponse 200 $null
        }
        if ($Method -eq "POST" -and $Path -eq "/tas/api/assetmgmt/assets") {
            $payload = $Body | ConvertFrom-Json -AsHashtable
            if (@($script:assets.Values | Where-Object { $_.name -eq $payload.name }).Count) { return New-FakeResponse 400 $null "Asset ID already exists" }
            $unid = "new-$($script:nextId)"; $script:nextId++
            $asset = @{ unid = $unid; archived = $false; "@etag" = "etag-$unid-0" }
            foreach ($key in $payload.Keys) { $asset[$key] = $payload[$key] }
            $script:assets[$unid] = $asset
            return New-FakeResponse 201 ([pscustomobject]@{ data = [pscustomobject]@{ unid = $unid } })
        }
        if ($Method -eq "POST" -and $Path -match "^/tas/api/assetmgmt/assets/([^/]+)$") {
            $asset = $script:assets[$Matches[1]]
            $payload = $Body | ConvertFrom-Json -AsHashtable
            if ($asset.archived) { return New-FakeResponse 409 $null "Concurrency error (archived)" }
            if ($payload["@etag"] -ne $asset["@etag"]) { return New-FakeResponse 409 $null "Concurrency error" }
            if ($payload.type_id -ne $asset.type_id) { return New-FakeResponse 400 $null "different template" }
            foreach ($key in $payload.Keys) { if ($key -ne "@etag") { $asset[$key] = $payload[$key] } }
            $asset["@etag"] = "etag-$($asset.unid)-$([guid]::NewGuid())"
            return New-FakeResponse 200 $null
        }
        throw "Fake TopDesk has no route for $call"
    }

    function New-SyncItem {
        param([string] $AssetId = "SERIAL01", [string] $Template = "Laptop")
        [pscustomobject]@{
            AssetId = $AssetId; DeviceName = "LAPTOP-01"; Bucket = "Laptops"; BucketSource = "Inventory"
            Template = $Template; TemplateId = $script:templateIds[$Template]; Upn = ""
            Fields = @{ "name-1" = "LAPTOP-01"; "serial-number" = $AssetId; "model" = "Dell Pro 5 16 P516260"; "device-type" = "Laptops" }
        }
    }

    $script:financialValues = @{
        "asset-tag" = "TAG-01234"; "purchase-order" = "PO-5555"; "purchase-date" = "2026-10-01T00:00:00.000"
        "purchase-price" = "1499.00"; "warranty-date" = "2029-10-01T00:00:00.000"
        "warranty-type" = "00000000-0000-0000-0000-0000000000a1"; "site" = "00000000-0000-0000-0000-0000000000a2"
    }
}

Describe "Defaults" {
    It "is a dry run unless a run that writes is asked for" {
        $parameter = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "WhatIfMode" }
        $parameter.DefaultValue.Extent.Text | Should -Be '$true'
    }
}

Describe "Configuration" {
    BeforeAll {
        $script:examplePath = Join-Path $PSScriptRoot "..\Deployment\sync-config.example.json"
        function New-ValidConfig {
            $config = Get-Content -LiteralPath $script:examplePath -Raw | ConvertFrom-Json
            $config.topDeskUrl = "https://helpdesk.contoso.com"
            $config.keyVaultName = "kv-contoso"
            $config.logAnalytics.workspaceId = "11111111-1111-1111-1111-111111111111"
            $config.logAnalytics.subscriptionId = "22222222-2222-2222-2222-222222222222"
            $config.logAnalytics.workstationTable = "WorkstationInventory_CL"
            $config.logAnalytics.serverTable = "ServerInventory_CL"
            foreach ($name in "Laptop", "Workstation", "MobileDevice", "Server") { $config.templateIds.$name = "33333333-3333-3333-3333-333333333333" }
            $config.templateIds.VirtualServer = ""
            $config.excludedSubscriptionIds = @()
            $config.excludedServerNamePatterns = @()
            $config.sites.azureVmSite = ""
            $config.sites.aliases = [pscustomobject]@{}
            $config.sites.hostnamePrefixes = [pscustomobject]@{}
            $config
        }
    }
    It "refuses the shipped example and names the placeholders" {
        $text = Get-Content -LiteralPath $script:examplePath -Raw
        { ConvertTo-SyncConfig $text } | Should -Throw "*placeholders*topDeskUrl*templateIds.Laptop*hostnamePrefixes*"
    }
    It "accepts a completed configuration as text or as an object" {
        (ConvertTo-SyncConfig (New-ValidConfig | ConvertTo-Json -Depth 8)).keyVaultName | Should -Be "kv-contoso"
        (ConvertTo-SyncConfig (New-ValidConfig)).keyVaultName | Should -Be "kv-contoso"
    }
    It "refuses one leftover placeholder" {
        $config = New-ValidConfig; $config.excludedSubscriptionIds = @("00000000-0000-0000-0000-000000000009")
        { ConvertTo-SyncConfig $config } | Should -Throw "*excludedSubscriptionIds*"
    }
    It "names a missing required value" {
        $config = New-ValidConfig; $config.templateIds.Server = ""
        { ConvertTo-SyncConfig $config } | Should -Throw "*missing*templateIds.Server*"
    }
    It "refuses <value>" -ForEach @(
        @{ value = ""; message = "*empty*" }
        @{ value = "{ not json"; message = "*not valid JSON*" }
    ) {
        { ConvertTo-SyncConfig $value } | Should -Throw $message
    }
    It "refuses a URL that is not https or has a path" {
        foreach ($url in "http://helpdesk.contoso.com", "https://helpdesk.contoso.com/tas") {
            $config = New-ValidConfig; $config.topDeskUrl = $url
            { ConvertTo-SyncConfig $config } | Should -Throw "*topDeskUrl*"
        }
    }
    It "uses the same configuration functions in the runbook and TopDeskCommon.ps1" {
        $read = {
            param($path, $name)
            $tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $path), [ref]$null, [ref]$null)
            $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $false).Extent.Text
        }
        foreach ($name in "Get-ConfigPlaceholder", "ConvertTo-SyncConfig") {
            $runbookText = & $read (Join-Path $PSScriptRoot "..\Runbooks\Sync-HelpdeskAssets.ps1") $name
            $runbookText | Should -Not -BeNullOrEmpty
            & $read (Join-Path $PSScriptRoot "..\Migration\TopDeskCommon.ps1") $name | Should -BeExactly $runbookText
        }
    }
}

Describe "Test-ExcludedServerName" {
    It "matches the configured wildcards, and nothing when none are set" {
        $script:excludedServerNamePatterns = @("pool-*", "TEST??")
        Test-ExcludedServerName "POOL-01" | Should -BeTrue
        Test-ExcludedServerName "test01"  | Should -BeTrue
        Test-ExcludedServerName "SRV-01"  | Should -BeFalse
        $script:excludedServerNamePatterns = @()
        Test-ExcludedServerName "POOL-01" | Should -BeFalse
    }
}

Describe "Laptop model patterns" {
    It "classifies '<model>' as a laptop" -ForEach @(
        @{ model = "Dell Pro 5 16 P516260" }
        @{ model = "Dell Pro 5 14 P514260" }
        @{ model = "Dell Pro 7 13 P713260" }
        @{ model = "Dell Pro 14 PC14250" }
        @{ model = "Dell Pro 14 Plus PB14250" }
        @{ model = "Dell Pro 13 Plus PB13250" }
        @{ model = "Dell Pro 16 Plus PB16250" }
        @{ model = "Dell Pro 14 Premium PA14250" }
        @{ model = "Dell Pro Max 16 MC16250" }
        @{ model = "Dell Pro Max 14 Premium MA14250" }
        @{ model = "Dell Pro Max 18 Plus MB18250" }
        @{ model = "Dell Pro Rugged 14 RB14250" }
        @{ model = "PB14250" }
        @{ model = "Latitude 5450" }
        @{ model = "Precision 5690" }
        @{ model = "MacBook Pro" }
    ) {
        Test-LaptopModel $model | Should -BeTrue
    }

    It "does not classify the desktop '<model>' as a laptop" -ForEach @(
        @{ model = "Dell Pro Micro QCM1250" }
        @{ model = "Dell Pro Slim QCS1250" }
        @{ model = "Dell Pro Tower QCT1250" }
        @{ model = "Dell Pro Plus Tower QBT1250" }
        @{ model = "Dell Pro Plus Micro QBM1250" }
        @{ model = "Dell Pro Max Tower T2 FCT2250" }
        @{ model = "Dell Pro Max Micro FCM2250" }
        @{ model = "Dell Pro Max Slim FCS1250" }
        @{ model = "Dell Pro 24 All-in-One QC24250" }
        @{ model = "Dell Pro 27 All-in-One QC27250" }
        @{ model = "Dell Pro 5 Micro" }
        @{ model = "Dell Pro 7 Tower" }
        @{ model = "Dell Pro 5 Tower P5T1260" }
        @{ model = "OptiPlex 7010" }
        @{ model = "Precision 3680" }
        @{ model = "Mac mini" }
    ) {
        Test-LaptopModel $model | Should -BeFalse
    }
}

Describe "Get-TemplateCorrectionBlocker" {
    It "allows <new> over <existing> from <source>" -ForEach @(
        @{ new = "Laptop";       existing = "Workstation";  source = "Inventory" }
        @{ new = "Workstation";  existing = "Laptop";       source = "Inventory" }
        @{ new = "Laptop";       existing = "Workstation";  source = "Graph" }
        @{ new = "MobileDevice"; existing = "Laptop";       source = "Platform" }
    ) {
        Get-TemplateCorrectionBlocker -NewTemplateName $new -ExistingTemplateName $existing -BucketSource $source -CorrectionsSoFar 0 -MaxCorrections 10 |
            Should -BeNullOrEmpty
    }

    It "blocks <case>" -ForEach @(
        @{ case = "a model-pattern classification"; new = "Laptop"; existing = "Workstation"; source = "ModelPattern"; done = 0; max = 10; reason = "*ModelPattern*" }
        @{ case = "an existing Server asset";      new = "Laptop"; existing = "Server";      source = "Inventory";    done = 0; max = 10; reason = "*not an Intune device template*" }
        @{ case = "a Server target";               new = "Server"; existing = "Workstation"; source = "Inventory";    done = 0; max = 10; reason = "*not an Intune device template*" }
        @{ case = "an unknown template id";        new = "Laptop"; existing = "UNKNOWN-ID";  source = "Inventory";    done = 0; max = 10; reason = "*not an Intune device template*" }
        @{ case = "the cap being reached";         new = "Laptop"; existing = "Workstation"; source = "Inventory";    done = 10; max = 10; reason = "*cap of 10*" }
        @{ case = "a cap of 0";                    new = "Laptop"; existing = "Workstation"; source = "Inventory";    done = 0; max = 0; reason = "*off*" }
        @{ case = "a missing source";              new = "Laptop"; existing = "Workstation"; source = "";             done = 0; max = 10; reason = "*not chassis data*" }
    ) {
        Get-TemplateCorrectionBlocker -NewTemplateName $new -ExistingTemplateName $existing -BucketSource $source -CorrectionsSoFar $done -MaxCorrections $max |
            Should -BeLike $reason
    }
}

Describe "Get-OldAssetName" {
    It "uses -OLD when it is free" {
        Get-OldAssetName -AssetId "SERIAL01" -IsTaken { param($n) $false } | Should -Be "SERIAL01-OLD"
    }
    It "moves on to -OLD2, -OLD3 when taken" {
        $taken = @("SERIAL01-OLD", "SERIAL01-OLD2")
        Get-OldAssetName -AssetId "SERIAL01" -IsTaken { param($n) $n -in $taken } | Should -Be "SERIAL01-OLD3"
    }
    It "returns nothing when every suffix is taken" {
        Get-OldAssetName -AssetId "SERIAL01" -IsTaken { param($n) $true } | Should -BeNullOrEmpty
    }
}

Describe "Repair-TdAssetTemplate" {
    BeforeEach { Reset-FakeTopDesk }

    It "retemplates an archived Workstation asset and carries the Financial fields" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $true -Fields $script:financialValues
        $result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD"

        $result.Ok | Should -BeTrue
        $result.Renamed | Should -BeTrue
        $result.Created | Should -BeTrue
        $script:assets["old-1"].name | Should -Be "SERIAL01-OLD"
        $script:assets["old-1"].archived | Should -BeTrue
        $new = $script:assets.Values | Where-Object { $_.name -eq "SERIAL01" }
        $new.type_id | Should -Be "T-LAPTOP"
        $new.unid | Should -Not -Be "old-1"
        # ConvertFrom-Json turns the dates into [datetime], as it does for real TopDesk responses.
        foreach ($field in $script:financialValues.Keys) { ConvertTo-TdWireValue $new[$field] | Should -Be $script:financialValues[$field] }
        $result.CopiedFields.Count | Should -Be 7
        $result.Steps.CopyFields | Should -Be "ok"
    }

    It "archives an old asset that was still active" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $false -Fields @{ "asset-tag" = "TAG-1" }
        $result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD"

        $result.Ok | Should -BeTrue
        $result.Steps.Unarchive | Should -Be "n/a"
        $script:assets["old-1"].archived | Should -BeTrue
        $script:assets["old-1"].name | Should -Be "SERIAL01-OLD"
    }

    It "copies only fields the new template has" {
        $row = Add-FakeAsset -Unid "old-1" -Name "IMEI1" -TypeId "T-LAPTOP" -Archived $true -Fields $script:financialValues
        $result = Repair-TdAssetTemplate -Item (New-SyncItem -AssetId "IMEI1" -Template "MobileDevice") -ExistingRow $row -OldName "IMEI1-OLD"

        $result.Ok | Should -BeTrue
        $result.CopiedFields | Should -Not -Contain "asset-tag"
        $result.CopiedFields | Should -Not -Contain "site"
        $result.CopiedFields | Should -Contain "purchase-order"
    }

    It "leaves the old asset as it was when the rename fails" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $true
        # The rename is the first plain POST to the old asset.
        $script:failOn = "POST /tas/api/assetmgmt/assets/old-1"
        $result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD"

        $result.Ok | Should -BeFalse
        $result.Renamed | Should -BeFalse
        $result.Detail | Should -BeLike "rename failed*"
        $script:assets["old-1"].name | Should -Be "SERIAL01"
        $script:assets["old-1"].archived | Should -BeTrue
        @($script:assets.Values | Where-Object { $_.type_id -eq "T-LAPTOP" }).Count | Should -Be 0
    }

    It "reports the state reached when the create fails after the rename" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $true
        $script:failOn = "POST /tas/api/assetmgmt/assets"
        $result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD"

        $result.Ok | Should -BeFalse
        $result.Renamed | Should -BeTrue
        $result.Created | Should -BeFalse
        $result.Detail | Should -BeLike "*renamed to 'SERIAL01-OLD'*NOT created*"
        $script:assets["old-1"].name | Should -Be "SERIAL01-OLD"
        $script:assets["old-1"].archived | Should -BeTrue
    }

    It "still counts as retemplated when only the field copy fails" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $true -Fields $script:financialValues
        $script:failOn = "POST /tas/api/assetmgmt/assets/new-*"
        $result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD"

        $result.Ok | Should -BeTrue
        $result.Steps.CopyFields | Should -Be "HTTP 500"
        $result.CopiedFields.Count | Should -Be 0
    }

    It "never throws, and reports where it stopped" {
        $row = Add-FakeAsset -Unid "old-1" -Name "SERIAL01" -TypeId "T-WORKSTATION" -Archived $true
        $script:throwOn = "POST /tas/api/assetmgmt/assets/old-1/unarchive"
        { $script:result = Repair-TdAssetTemplate -Item (New-SyncItem) -ExistingRow $row -OldName "SERIAL01-OLD" } | Should -Not -Throw
        $script:result.Ok | Should -BeFalse
        $script:result.Renamed | Should -BeFalse
        $script:result.Detail | Should -BeLike "stopped by an error*"
        $script:assets["old-1"].name | Should -Be "SERIAL01"
    }
}

Describe "Find-TdAssetByName" {
    BeforeEach { Reset-FakeTopDesk }

    It "returns nothing for a free name" {
        Find-TdAssetByName -Name "SERIAL01-OLD" | Should -BeNullOrEmpty
    }
    It "finds an archived asset" {
        Add-FakeAsset -Unid "old-1" -Name "SERIAL01-OLD" -TypeId "T-WORKSTATION" -Archived $true | Out-Null
        (Find-TdAssetByName -Name "SERIAL01-OLD").id | Should -Be "old-1"
    }
    It "throws on an API error so a failed lookup never reads as free" {
        $script:failOn = "GET *"
        { Find-TdAssetByName -Name "SERIAL01-OLD" } | Should -Throw
    }
}

Describe "Inventory memory units" {
    # Runs the runbook's own two memory-gb mappings. A Windows agent sends whole GB, a Linux agent bytes.
    BeforeAll {
        $path = (Resolve-Path (Join-Path $PSScriptRoot "..\Runbooks\Sync-HelpdeskAssets.ps1")).Path
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        foreach ($name in "ConvertTo-InventoryMemoryGb", "Get-Attribute") {
            $definition = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
            if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
        }
        $script:workstationMapping = [scriptblock]::Create($tree.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$memoryGb'
        }, $true).Extent.Text + "; `$memoryGb")
        $pair = $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true) |
            ForEach-Object { $_.KeyValuePairs } | Where-Object { $_.Item1.Extent.Text -eq '"memory-gb"' }
        $script:serverMapping = [scriptblock]::Create($pair.Item2.Extent.Text)
    }

    It "maps inventory Memory '<memory>' to '<expected>' GB" -ForEach @(
        @{ memory = "16";          expected = "16" }
        @{ memory = "512";         expected = "512" }
        @{ memory = "6144";        expected = "6144" }
        @{ memory = "16624000000"; expected = "15" }   # Linux bytes, 15.48 GB
        @{ memory = "4026531840";  expected = "4" }    # Linux bytes, 3.75 GB
        @{ memory = "2684354560";  expected = "2" }    # 2.5 GB: to even, as the Windows collector rounds
        @{ memory = "1099511627776"; expected = "1024" }
    ) {
        $device = [pscustomobject]@{}; $arcData = $null; $vsMemGb = ""; $azMemGb = ""
        $inventory = [pscustomobject]@{ Memory = $memory }
        & $script:serverMapping | Should -BeExactly $expected
        [string](& $script:workstationMapping) | Should -BeExactly $expected
    }

    It "falls through to the next source when Memory is '<memory>'" -ForEach @(
        @{ memory = "" }
        @{ memory = "0" }
        @{ memory = "abc" }
        @{ memory = "-16" }
        @{ memory = "NaN" }
        @{ memory = "Infinity" }
        @{ memory = "1e30" }
        @{ memory = "9223372036854775807" }
    ) {
        # A bad value must also never throw: one row would stop the whole sync.
        $device = [pscustomobject]@{}; $arcData = [pscustomobject]@{ memoryGb = "32" }; $vsMemGb = ""; $azMemGb = ""
        $inventory = [pscustomobject]@{ Memory = $memory }
        & $script:serverMapping | Should -BeExactly "32"
        & $script:workstationMapping | Should -BeIn @($null, 0)
    }
}

Describe "Archive pass after a failed write" {
    # Runs the runbook's own sync loop and archive pass, with functions in place of TOPdesk.
    BeforeAll {
        $path = (Resolve-Path (Join-Path $PSScriptRoot "../Runbooks/Sync-HelpdeskAssets.ps1")).Path
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $loop = $tree.Find({
            param($node)
            $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Condition.Extent.Text -eq '$syncSet' -and $node.Body.Extent.Text -match 'Save-TdAsset'
        }, $true)
        $archive = $tree.Find({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -eq '$SkipArchivePass' -and $node.Extent.Text -match 'Reconciling'
        }, $true)
        $script:syncAndArchive = [scriptblock]::Create($loop.Extent.Text + "`n" + $archive.Extent.Text)

        function Invoke-SyncAndArchive {
            param([string]$Action, [bool]$Ok)
            function Save-TdAsset { param($AssetId, $TemplateId, $Fields, $ExistingRow) [pscustomobject]@{ Action = $Action; Ok = $Ok; Detail = "HTTP 500" } }
            function Set-TdAssetArchived { param($Unid, $Archived) $script:archivedUnids.Add($Unid); [pscustomobject]@{ StatusCode = 200; Text = "" } }
            $script:archivedUnids = [System.Collections.Generic.List[string]]::new()
            $syncSet = @([pscustomobject]@{ AssetId = "SERIAL01"; TemplateId = "t-laptop"; Template = "Laptop"; Fields = @{}; DeviceName = "device-01"; Upn = ""; BucketSource = "Inventory" })
            $assetIndex = @{
                SERIAL01 = [pscustomobject]@{ name = "SERIAL01"; unid = "u-seen"; archived = $false; type_id = "t-laptop"; "name-1" = "device-01" }
                SERIAL02 = [pscustomobject]@{ name = "SERIAL02"; unid = "u-gone"; archived = $false; type_id = "t-laptop"; "name-1" = "device-02" }
            }
            $templateIds = @{ Laptop = "t-laptop"; Workstation = "t-workstation"; MobileDevice = "t-mobile"; Server = "t-server" }
            $templateNameById = @{ "t-laptop" = "Laptop" }
            $serverLists = [pscustomobject]@{ Exclude = @() }; $protectedAssetNames = [System.Collections.Generic.HashSet[string]]::new()
            $counters = [ordered]@{ created = 0; updated = 0; unarchived = 0; retemplated = 0; conflict = 0; failed = 0; assigned = 0; assignFailed = 0 }
            $conflicts = [System.Collections.Generic.List[string]]::new(); $failures = [System.Collections.Generic.List[string]]::new()
            $unassigned = [System.Collections.Generic.List[string]]::new(); $syncedIds = @{}; $templateCorrections = 0
            $WhatIfMode = $false; $SkipArchivePass = $false; $canAssignPeople = $false
            $MaxArchivePercent = 100; $MaxTemplateCorrections = 0; $archiveCapByTemplate = @{}
            $null = . $script:syncAndArchive
            [pscustomobject]@{ Failed = $counters.failed; Archived = @($script:archivedUnids) }
        }
    }

    It "keeps the asset of a device whose '<action>' failed, and still archives an absent one" -ForEach @(
        @{ action = "update" }
        @{ action = "update+unarchive" }
        @{ action = "create" }
    ) {
        $result = Invoke-SyncAndArchive -Action $action -Ok $false
        $result.Failed | Should -Be 1
        $result.Archived | Should -Be @("u-gone")
    }

    It "archives only the absent asset when every write works" {
        $result = Invoke-SyncAndArchive -Action "update" -Ok $true
        $result.Failed | Should -Be 0
        $result.Archived | Should -Be @("u-gone")
    }
}
