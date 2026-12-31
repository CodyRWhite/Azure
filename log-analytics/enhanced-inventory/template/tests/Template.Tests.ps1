<#
.SYNOPSIS
    Pester tests for template\azuredeploy.json. They read files only; Azure itself checks the
    template when you review a deployment.
#>

BeforeDiscovery {
    $template = Get-Content (Join-Path $PSScriptRoot "../azuredeploy.json") -Raw | ConvertFrom-Json -AsHashtable
    $nested = @($template.resources | Where-Object { $_.properties.template })
    $inner = @($nested | ForEach-Object { @{ name = $_.name; resource = $_; part = $_.properties.template } })
    $parts = @(@{ name = "the whole template"; part = $template }) + $inner

    $logTypes = foreach ($rule in @(
            @{ file = "dcr-config.Inventory.json"; prefix = "Workstations_"; rule = "dcr-enhanced-inventory-workstations" }
            @{ file = "dcr-config.ServerInventory.json"; prefix = "Servers_"; rule = "dcr-enhanced-inventory-servers" }
            @{ file = "dcr-config.OemBios.json"; prefix = ""; rule = "dcr-enhanced-inventory-oembios" })) {
        $config = Get-Content (Join-Path $PSScriptRoot "../../function-app/Deploy/$($rule.file)") -Raw | ConvertFrom-Json -AsHashtable
        foreach ($log in $config.logTypes) {
            @{ table = $rule.prefix + $log.tableName; stream = "Custom-$($rule.prefix)$($log.name)"; rule = $rule.rule; log = $log; config = $config }
        }
    }
    $manifest = Get-Content (Join-Path $PSScriptRoot "../../workbooks/Deploy/workbooks.manifest.json") -Raw | ConvertFrom-Json -AsHashtable
    $books = @($manifest.workbooks | ForEach-Object { @{ folder = $_.folder; title = $_.displayName } })
}

BeforeAll {
    $script:package = Join-Path $PSScriptRoot "../.."
    $script:text = Get-Content (Join-Path $PSScriptRoot "../azuredeploy.json") -Raw
    $script:template = $script:text | ConvertFrom-Json -AsHashtable
    $script:part = @{}
    foreach ($item in $script:template.resources | Where-Object { $_.properties.template }) { $script:part[$item.name] = $item.properties.template }
    $script:tables = $script:part["ei-tables"].variables.tables
    $script:rules = $script:part["ei-data"].variables.rules
    $script:books = $script:part["ei-workbooks"].variables.workbooks
    $script:app = $script:part["ei-app"].resources
    $script:site = $script:app | Where-Object type -eq "Microsoft.Web/sites"
    $script:settings = @{}
    foreach ($item in $script:site.properties.siteConfig.appSettings) { $script:settings[$item.name] = $item.value }

    # The columns that a table or stream must have: those of the config, and TimeGenerated.
    function Get-Wanted($columns) {
        $all = @($columns.Keys | ForEach-Object { "$_ $($columns[$_])" })
        if (-not $columns.ContainsKey("TimeGenerated")) { $all += "TimeGenerated datetime" }
        $all | Sort-Object
    }
}

Describe "Azure template" {
    It "declares and uses every parameter and variable: <name>" -ForEach $parts {
        $own = $part | ConvertTo-Json -Depth 60 | ConvertFrom-Json -AsHashtable
        foreach ($resource in $own.resources) { if ($resource.properties.template) { $resource.properties.Remove("template") } }
        $body = @($own.resources; $own.outputs; $own.variables; @($own.parameters.Values.defaultValue)) | ConvertTo-Json -Depth 60 -EscapeHandling Default
        foreach ($kind in "parameters", "variables") {
            $used = [regex]::Matches($body, "(?<![\w])$kind\('([^']+)'\)") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            @($used) | Should -Be @($part[$kind].Keys | Sort-Object)
        }
    }

    It "has balanced brackets in every expression: <name>" -ForEach $parts {
        $strings = [regex]::Matches(($part | ConvertTo-Json -Depth 60), '"\[(?:[^"\\]|\\.)*\]"') | ForEach-Object Value
        $strings.Count | Should -BeGreaterThan 0
        foreach ($item in $strings) {
            $bare = $item -replace "'[^']*'"
            ([regex]::Matches($bare, "\(").Count) | Should -Be ([regex]::Matches($bare, "\)").Count) -Because $item
        }
    }

    It "passes on every parameter that the inner template asks for: <name>" -ForEach $inner {
        @($resource.properties.parameters.Keys | Sort-Object) | Should -Be @($part.parameters.Keys | Sort-Object)
        $resource.properties.expressionEvaluationOptions.scope | Should -Be "inner"
    }

    It "creates the resource group and only the resource types that the guide names" {
        $types = @($script:template.resources.type) + @($script:part.Values | ForEach-Object { $_.resources.type }) | Sort-Object -Unique
        $types | Should -Be @(
            "Microsoft.Authorization/roleAssignments"
            "Microsoft.Authorization/roleDefinitions"
            "Microsoft.Insights/components"
            "Microsoft.Insights/dataCollectionEndpoints"
            "Microsoft.Insights/dataCollectionRules"
            "Microsoft.Insights/workbooks"
            "Microsoft.OperationalInsights/workspaces"
            "Microsoft.OperationalInsights/workspaces/tables"
            "Microsoft.Resources/deployments"
            "Microsoft.Resources/resourceGroups"
            "Microsoft.Storage/storageAccounts"
            "Microsoft.Storage/storageAccounts/blobServices/containers"
            "Microsoft.Web/serverfarms"
            "Microsoft.Web/sites"
            "Microsoft.Web/sites/basicPublishingCredentialsPolicies"
        )
    }
}

Describe "Tables and rules match the dcr-config files" {
    It "table <table>" -ForEach $logTypes {
        $found = @($script:tables | Where-Object name -eq $table)
        $found.Count | Should -Be 1
        @($found[0].columns | ForEach-Object { "$($_.name) $($_.type)" } | Sort-Object) | Should -Be @(Get-Wanted $log.columns)
        $found[0].retentionInDays | Should -Be $config.retentionInDays
        foreach ($column in $found[0].columns) { $column.name.Length | Should -BeLessOrEqual 45 }
    }

    It "stream <stream>" -ForEach $logTypes {
        $dcr = $script:rules | Where-Object name -eq $rule
        $wanted = if ($log.streamColumns) { $log.streamColumns } else { $log.columns }
        @($dcr.streamDeclarations[$stream].columns | ForEach-Object { "$($_.name) $($_.type)" } | Sort-Object) | Should -Be @(Get-Wanted $wanted)
        $flow = @($dcr.dataFlows | Where-Object { $_.streams -contains $stream })
        $flow.Count | Should -Be 1
        $flow[0].outputStream | Should -Be "Custom-$table"
        $transform = if ($log.transformKql) { $log.transformKql } else { "source | extend TimeGenerated = now()" }
        $flow[0].transformKql | Should -Be $transform
    }

    It "has no other tables or streams" -TestCases @{ expected = $logTypes.Count } {
        $script:tables.Count | Should -Be $expected
        @($script:rules | ForEach-Object { $_.dataFlows }).Count | Should -Be $expected
        @($script:rules | ForEach-Object { $_.streamDeclarations.Keys }).Count | Should -Be $expected
    }
}

Describe "Workbooks match the workbook files" {
    It "<title>" -ForEach $books {
        $found = @($script:books | Where-Object folder -eq $folder)
        $found.Count | Should -Be 1
        $found[0].displayName | Should -Be $title
        $source = Get-Content (Join-Path $script:package "workbooks/$folder/workbook.json") -Raw | ConvertFrom-Json -AsHashtable | ConvertTo-Json -Depth 100 -Compress
        ($found[0].content -join "") | ConvertFrom-Json -AsHashtable | ConvertTo-Json -Depth 100 -Compress | Should -BeExactly $source
        foreach ($piece in $found[0].content) {
            $piece.Length | Should -BeLessThan 131072
            $piece | Should -Not -Match '^\['
        }
    }

    It "knows the placeholder that the workbooks use for the workspace" {
        $placeholder = $script:part["ei-workbooks"].variables.placeholderWorkspaceId
        foreach ($book in $script:books) {
            $rest = ($book.content -join "").Replace($placeholder, "")
            $rest | Should -Not -Match "your-log-analytics-workspace|rg-your-monitoring" -Because $book.folder
        }
    }

    It "has no other workbooks" -TestCases @{ expected = $books.Count } { $script:books.Count | Should -Be $expected }
}

Describe "Function App" {
    It "has a managed identity, HTTPS only, and no passwords for publishing" {
        $script:site.identity.type | Should -Be "SystemAssigned"
        $script:site.properties.httpsOnly | Should -BeTrue
        $script:site.properties.siteConfig.ftpsState | Should -Be "Disabled"
        $script:site.properties.siteConfig.minTlsVersion | Should -Be "1.2"
        $policies = @($script:app | Where-Object type -like "*/basicPublishingCredentialsPolicies")
        $policies.Count | Should -Be 2
        foreach ($policy in $policies) { $policy.properties.allow | Should -BeFalse }
    }

    It "has every setting that the code reads" {
        $files = Get-ChildItem (Join-Path $script:package "function-app") -Recurse -Include run.ps1, profile.ps1, *.psm1
        $names = $files | ForEach-Object { [regex]::Matches((Get-Content $_ -Raw), '\$env:(\w+)') } | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        # Windows and Azure set the first four; the others are optional and have a default in the code.
        $names = $names | Where-Object {
            $_ -notin "WINDIR", "IDENTITY_HEADER", "IDENTITY_ENDPOINT", "MSI_SECRET" -and
            $_ -notin "EndpointLogControl", "AllowedEndpointLogNames", "ServerLogControl", "AllowedServerLogNames"
        }
        $names.Count | Should -BeGreaterThan 5
        foreach ($name in $names) { $script:settings.ContainsKey($name) | Should -BeTrue -Because $name }
    }

    It "uses the rules in the order in which they are created" {
        $names = @($script:rules.name)
        $script:part["ei-app"].variables.ruleNames | Should -Be $names
        $script:settings.EndpointDcrImmutableId | Should -Match "\[0\]"
        $script:settings.ServerDcrImmutableId | Should -Match "\[1\]"
        $script:settings.OemBiosDcrImmutableId | Should -Match "\[2\]"
        $names[0] | Should -Match "workstations$"
        $names[1] | Should -Match "servers$"
        $names[2] | Should -Match "oembios$"
    }

    It "keeps the BIOS catalog and the servers off by default" {
        $script:template.parameters.enableBiosCatalog.defaultValue | Should -BeFalse
        $script:template.parameters.allowServersInThisSubscription.defaultValue | Should -BeFalse
        $script:settings["AzureWebJobs.OemBiosCatalogCollector.Disabled"] | Should -Be "[if(parameters('enableBiosCatalog'), 'false', 'true')]"
    }

    It "gives roles outside its own group only when they are asked for" {
        $outer = @($script:template.resources | Where-Object { $_.type -like "Microsoft.Authorization/*" -or $_.name -eq "ei-workspace-reader" })
        $outer.Count | Should -Be 3
        foreach ($item in $outer) { $item.condition | Should -Not -BeNullOrEmpty }
        $role = $outer | Where-Object type -like "*/roleDefinitions"
        $role.properties.permissions[0].actions | Should -Be @("Microsoft.HybridCompute/machines/read", "Microsoft.Compute/virtualMachines/read")
    }
}

Describe "Secrets" {
    It "keeps every storage account and container private" {
        foreach ($account in $script:app | Where-Object type -eq "Microsoft.Storage/storageAccounts") {
            $account.properties.allowBlobPublicAccess | Should -BeFalse
            $account.properties.supportsHttpsTrafficOnly | Should -BeTrue
        }
        ($script:app | Where-Object type -like "*/containers").properties.publicAccess | Should -Be "None"
    }

    It "returns no keys or connection strings" {
        foreach ($item in @($script:template) + @($script:part.Values)) {
            $item.outputs | ConvertTo-Json -Depth 20 | Should -Not -Match "(?i)listKeys|listSas|ConnectionString|secret|password"
        }
    }

    It "publishes, starts and assigns nothing on devices" {
        $script:text | Should -Not -Match "(?i)sourcecontrols|/extensions\b|deploymentScripts|policyAssignments|runCommands|packageUri"
    }
}
