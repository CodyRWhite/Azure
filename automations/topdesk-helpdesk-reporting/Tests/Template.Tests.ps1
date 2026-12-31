<#
.SYNOPSIS
    Pester tests for Deployment\azuredeploy.json. They read the file only; Azure itself checks the
    template when you review a deployment.
#>

BeforeDiscovery {
    $text = Get-Content (Join-Path $PSScriptRoot "../Deployment/azuredeploy.json") -Raw
    $template = $text | ConvertFrom-Json -AsHashtable
    $nested = $template.resources | Where-Object { $_.properties.template }
    $parts = @(@{ name = "the whole template"; part = $template }) + @($nested | ForEach-Object { @{ name = $_.name; part = $_.properties.template } })
}

BeforeAll {
    $script:text = Get-Content (Join-Path $PSScriptRoot "../Deployment/azuredeploy.json") -Raw
    $script:template = $script:text | ConvertFrom-Json -AsHashtable
    $script:main = ($script:template.resources | Where-Object name -eq "topdesk-helpdesk-reporting").properties
    $script:config = ($script:main.template.resources | Where-Object type -like "*/variables").properties.value
    $script:settings = $script:main.template.variables.settings
    $script:runbook = Get-Content (Join-Path $PSScriptRoot "../Runbooks/Publish-HelpdeskReports.ps1") -Raw
}

Describe "Azure template" {
    It "declares and uses every parameter and variable: <name>" -ForEach $parts {
        $own = $part | ConvertTo-Json -Depth 60 | ConvertFrom-Json -AsHashtable
        foreach ($resource in $own.resources) { if ($resource.properties.template) { $resource.properties.Remove("template") } }
        $body = $own.resources, $own.outputs, $own.variables, @($own.parameters.Values.defaultValue) | ConvertTo-Json -Depth 60 -EscapeHandling Default
        foreach ($kind in "parameters", "variables") {
            $used = [regex]::Matches($body, "$kind\('([^']+)'\)") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            $used | Should -Be @($part[$kind].Keys | Sort-Object)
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

    It "passes on every parameter the inner template asks for" {
        @($script:main.parameters.Keys | Sort-Object) | Should -Be @($script:main.template.parameters.Keys | Sort-Object)
    }

    It "writes every setting that the example has" {
        $example = Get-Content (Join-Path $PSScriptRoot "../Source/HelpdeskReporting/config/HelpdeskReporting.settings.example.json") -Raw | ConvertFrom-Json -AsHashtable
        $written = [regex]::Matches($script:settings, "'([A-Z]\w+)', (?:parameters\('\w+'\)(?:\.\w+)?|'\w*')") | ForEach-Object { $_.Groups[1].Value } | Sort-Object
        $written | Should -Be @($example.Keys | Sort-Object)
        $script:config | Should -Match "variables\('settings'\)"
    }

    It "fills in the same defaults as the example" {
        $example = Get-Content (Join-Path $PSScriptRoot "../Source/HelpdeskReporting/config/HelpdeskReporting.settings.example.json") -Raw | ConvertFrom-Json -AsHashtable
        $given = $script:template.parameters
        foreach ($pair in @(
            @("retentionYears", "RetentionYears"), @("fiscalYearStartMonth", "FiscalYearStartMonth"), @("agedIncidentPlan", "AgedIncidentPlan")
            @("libraryName", "LibraryName"), @("reportFolder", "StyledFolder"), @("webPartFolder", "WebPartFolder"), @("excludedCallers", "ExcludedCallers")
        )) { $given[$pair[0]].defaultValue | Should -Be $example[$pair[1]] -Because $pair[0] }
        $given.accentColors.defaultValue.light | Should -Be $example.AccentColor
        $given.accentColors.defaultValue.lightSoft | Should -Be $example.AccentSoftColor
        $given.accentColors.defaultValue.dark | Should -Be $example.AccentColorDark
        $given.accentColors.defaultValue.darkSoft | Should -Be $example.AccentSoftColorDark
    }

    It "hides names and sends no mail unless asked" {
        $script:template.parameters.showPersonNames.defaultValue | Should -BeFalse
        $script:template.parameters.mail.defaultValue.recipients | Should -HaveCount 0
        $script:runbook | Should -Match '\[string\]\$WhatIfMode = "true"'
    }

    It "stores the secrets under the names in the settings, as secure parameters" {
        $script:template.parameters.topDeskLoginName.type | Should -Be "securestring"
        $script:template.parameters.topDeskApplicationPassword.type | Should -Be "securestring"
        $script:main.template.parameters.topDeskApplicationPassword.type | Should -Be "securestring"
        foreach ($name in "TopDeskApiUserName", "TopDeskApiPassword") {
            $script:settings | Should -Match "'$name'"
            @($script:main.template.resources | Where-Object { $_.type -like "*/secrets" -and $_.name -match $name }).Count | Should -Be 1
        }
        $script:text | Should -Not -Match '"outputs"[^}]*Password'
    }

    It "names the runbook file and the variable that exist" {
        $script:template.parameters.runbookUri.defaultValue | Should -Match "/automations/topdesk-helpdesk-reporting/Runbooks/Publish-HelpdeskReports\.ps1$"
        $script:runbook | Should -Match '\$script:SettingsVariable = "HelpdeskReporting-Config"'
        $script:text | Should -Match "HelpdeskReporting-Config"
    }

    It "starts and schedules nothing" {
        $script:text | Should -Not -Match "automationAccounts/(jobs|schedules|jobSchedules|webhooks)"
    }
}
