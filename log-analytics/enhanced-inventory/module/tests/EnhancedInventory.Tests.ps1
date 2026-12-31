#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the EnhancedInventory module.

    Run from the module root:
        Invoke-Pester -Path .\tests

    These are static/structural tests (manifest, parsing, exports, help, schema).
    They do not invoke collectors, so they are safe to run on any machine/CI agent.
#>

BeforeDiscovery {
    # -ForEach data is evaluated at discovery time, before BeforeAll runs.
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:PublicFiles = Get-ChildItem -Path (Join-Path $script:ModuleRoot "Public") -Recurse -Filter *.ps1 -ErrorAction SilentlyContinue
    $script:PrivateFiles = Get-ChildItem -Path (Join-Path $script:ModuleRoot "Private") -Recurse -Filter *.ps1 -ErrorAction SilentlyContinue
    $script:AllFunctionFiles = @($script:PublicFiles) + @($script:PrivateFiles)
}

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:ManifestPath = Join-Path $script:ModuleRoot "EnhancedInventory.psd1"

    # Public function files (auto-loaded + exported); exclude the quarantine folder.
    $script:PublicFiles = Get-ChildItem -Path (Join-Path $script:ModuleRoot "Public") -Recurse -Filter *.ps1 -ErrorAction SilentlyContinue
    $script:PrivateFiles = Get-ChildItem -Path (Join-Path $script:ModuleRoot "Private") -Recurse -Filter *.ps1 -ErrorAction SilentlyContinue
    $script:AllFunctionFiles = @($script:PublicFiles) + @($script:PrivateFiles)

    Import-Module $script:ManifestPath -Force -ErrorAction Stop
}

AfterAll {
    Remove-Module EnhancedInventory -Force -ErrorAction SilentlyContinue
}

Describe "Module manifest" {
    It "is a valid module manifest" {
        { Test-ModuleManifest -Path $script:ManifestPath -ErrorAction Stop } | Should -Not -Throw
    }

    It "exports exactly the Public function files" {
        $manifest = Import-PowerShellDataFile -Path $script:ManifestPath
        $exported = $manifest.FunctionsToExport | Sort-Object
        $expected = $script:PublicFiles.BaseName | Sort-Object
        $exported | Should -Be $expected
    }
}

Describe "Script parsing" {
    It "parses <_> without errors" -ForEach $script:AllFunctionFiles {
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$parseErrors) | Out-Null
        $parseErrors | Should -BeNullOrEmpty
    }
}

Describe "Exports" {
    It "exports the expected number of public functions" {
        $commands = Get-Command -Module EnhancedInventory -CommandType Function
        $commands.Count | Should -Be $script:PublicFiles.Count
    }

    It "exports <_>" -ForEach ($script:PublicFiles.BaseName) {
        Get-Command -Module EnhancedInventory -Name $_ -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "does NOT export private helper <_>" -ForEach @("Write-Log", "Get-DeviceContext", "Send-Logs", "Initialize-HPCMSL", "Initialize-DellBIOSProvider", "Initialize-VendorModule") {
        Get-Command -Module EnhancedInventory -Name $_ -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe "Comment-based help" {
    It "<_> has a Synopsis" -ForEach ($script:PublicFiles.BaseName) {
        $help = Get-Help -Name $_ -ErrorAction SilentlyContinue
        $help.Synopsis | Should -Not -BeNullOrEmpty
    }
}

Describe "Quote style" {
    # Lightweight guard for the project preference: no obvious single-quoted literals in
    # hashtable keys/values (allowing required-single-quote cases the rule documents).
    It "<_> uses double quotes for collector hashtable keys" -ForEach ($script:PublicFiles) {
        $content = Get-Content -LiteralPath $_.FullName -Raw
        # Single-quoted hashtable keys like  'Foo' =  would violate the preference.
        ($content -match "(?m)^\s*'[A-Za-z0-9 _]+'\s*=") | Should -BeFalse
    }
}

