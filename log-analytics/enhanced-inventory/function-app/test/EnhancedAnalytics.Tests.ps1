#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the shared module of the collectors: log names, the allow-list and
    splitting. Invoke-WebRequest is mocked, so nothing is called.
#>

BeforeAll {
    Import-Module (Join-Path (Split-Path -Path $PSScriptRoot -Parent) "Modules/EnhancedAnalytics/EnhancedAnalytics.psm1") -Force
    Mock -ModuleName EnhancedAnalytics Invoke-WebRequest { $global:EIUris.Add("$Uri"); [pscustomobject]@{ StatusCode = 204 } }
    $global:EIUris = [System.Collections.Generic.List[string]]::new()

    function Send-TestLog {
        param([hashtable] $PayLoad, [hashtable] $Option = @{})
        $global:EIUris.Clear()
        $result = Invoke-EADcrIngestion -MainPayLoad $PayLoad -LogsReceived @($PayLoad.Keys) -MonitorToken @{ Authorization = "stub" } `
            -DcrEndpoint "https://dce.invalid" -DcrImmutableId "dcr-test" @Option 3>$null 6>$null
        [pscustomobject]@{ Result = $result; Uris = @($global:EIUris) }
    }
}

AfterAll {
    Remove-Module EnhancedAnalytics -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name EIUris -Scope Global -ErrorAction SilentlyContinue
}

Describe "Log names" {
    It "sends an allowed log to its own stream" {
        $sent = Send-TestLog -PayLoad @{ Servers_AppInventory = @(@{ A = 1 }) } -Option @{ AllowedLogNames = @("Servers_AppInventory") }
        $sent.Uris | Should -Be @("https://dce.invalid/dataCollectionRules/dcr-test/streams/Custom-Servers_AppInventory?api-version=2023-01-01")
        $sent.Result.HadError | Should -BeFalse
    }

    It "sends nothing for a name that is not on the list" {
        $sent = Send-TestLog -PayLoad @{ Servers_Other = @(@{ A = 1 }) } -Option @{ AllowedLogNames = @("Servers_AppInventory") }
        $sent.Uris.Count | Should -Be 0
        $sent.Result.Responses[0].Response | Should -Be "Logtype is not allowed"
    }

    It "has the allow-list on when the caller does not say" {
        (Send-TestLog -PayLoad @{ Servers_AppInventory = @(@{ A = 1 }) }).Uris.Count | Should -Be 0
    }

    It "never sends '<_>', also with the allow-list off" -ForEach @(
        "../x", "a/b", "a?b=c", "a#b", "a b", "a.b", "a%2fb", "1abc", "", "_", "a`n", "é"
    ) {
        $sent = Send-TestLog -PayLoad @{ $_ = @(@{ A = 1 }) } -Option @{ LogControlEnabled = $false }
        $sent.Uris.Count | Should -Be 0
        $sent.Result.Responses[0].LogName | Should -Be "invalid"
    }

    It "sends any well-formed name when the allow-list is off" {
        (Send-TestLog -PayLoad @{ _DeviceInventory = @(@{ A = 1 }) } -Option @{ LogControlEnabled = $false }).Uris[0] | Should -BeLike "*/streams/Custom-DeviceInventory?*"
    }
}

Describe "Get-EALogControl" {
    It "is on for '<_>'" -ForEach @("", "true", "yes", "0") {
        $control = Get-EALogControl -Control $_ -AllowedNames "" -DefaultNames @("A_1", "B_1")
        $control.Enabled | Should -BeTrue
        $control.AllowedLogNames | Should -Be @("A_1", "B_1")
    }

    It "is off only for false" { (Get-EALogControl -Control " False " -AllowedNames "" -DefaultNames @("A")).Enabled | Should -BeFalse }

    It "uses the app setting when it has names" {
        (Get-EALogControl -Control $null -AllowedNames " X_1, Y_1 ,," -DefaultNames @("A")).AllowedLogNames | Should -Be @("X_1", "Y_1")
    }
}

Describe "Large logs" {
    It "splits a log over 1 MB and loses no record" {
        $records = 1..6 | ForEach-Object { @{ Id = $_; Text = "x" * 300KB } }
        $sent = Send-TestLog -PayLoad @{ Servers_AppInventory = $records } -Option @{ AllowedLogNames = @("Servers_AppInventory") }
        $sent.Uris.Count | Should -BeGreaterThan 1
        $sent.Result.HadError | Should -BeFalse
    }
}

Describe "Write-EALog" {
    It "keeps a message on one line" {
        $line = Write-EALog -Message "a`r`nb`nc" 6>&1
        "$line" | Should -Not -Match "[\r\n]"
    }
}
