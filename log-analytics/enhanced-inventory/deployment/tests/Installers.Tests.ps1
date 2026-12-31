#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the installers. Nothing is installed: the scheduled task commands are
    stubs, and the installers run only as far as a failure that the tests cause.

    Run from the deployment folder:
        Invoke-Pester -Path ./tests
#>

BeforeDiscovery {
    $root = Split-Path -Path $PSScriptRoot -Parent
    $script:Scripts = @(Get-ChildItem -Path $root -Recurse -Filter *.ps1 | Where-Object { $_.FullName -notlike "*Tests.ps1" } | ForEach-Object { @{ Name = $_.FullName.Substring($root.Length + 1); Path = $_.FullName } })
    $script:Installers = @(
        @{ Name = "servers"; Path = Join-Path $root "servers/ScheduledTask.ps1" }
        @{ Name = "workstations"; Path = Join-Path $root "workstations/scheduled-task/ScheduledTask.ps1" }
    )
}

BeforeAll {
    $script:Root = Split-Path -Path $PSScriptRoot -Parent

    function Get-InstallerCall {
        # Positions of the calls of a command in the installer itself, not in the scripts it writes.
        param([string] $Path, [string] $Command)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $main = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] } | Select-Object -Last 1
        @($main.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq $Command }, $true) | ForEach-Object { $_.Extent.StartOffset })
    }
}

Describe "Scripts" {
    It "<Name> has no syntax errors" -ForEach $script:Scripts {
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
    }

    It "LinuxServerBootstrap.sh has no syntax errors and no Windows line endings" {
        $path = Join-Path $script:Root "servers/LinuxServerBootstrap.sh"
        [System.IO.File]::ReadAllText($path).Contains("`r") | Should -BeFalse
        if (-not (Get-Command bash -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because "bash is not installed"; return }
        bash -n $path
        $LASTEXITCODE | Should -Be 0
    }

    It "the installers and Cleanup use the same product code" {
        $codes = foreach ($file in "servers/ScheduledTask.ps1", "workstations/scheduled-task/ScheduledTask.ps1", "workstations/cleanup-remediation/Detection.ps1", "workstations/cleanup-remediation/Remediation.ps1") {
            $found = @([regex]::Matches((Get-Content -Raw -LiteralPath (Join-Path $script:Root $file)), "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}") | ForEach-Object { $_.Value })
            $found.Count | Should -BeGreaterThan 0 -Because $file
            $found
        }
        @($codes | Sort-Object -Unique).Count | Should -Be 1
    }
}

Describe "A failed upgrade on <Name>" -ForEach $script:Installers {
    It "registers the new task before it removes an old one" {
        $register = Get-InstallerCall -Path $Path -Command "Register-ScheduledTask"
        $unregister = Get-InstallerCall -Path $Path -Command "Unregister-ScheduledTask"
        $register.Count | Should -Be 1
        $unregister.Count | Should -Be 1
        $unregister[0] | Should -BeGreaterThan $register[0]
        (Get-InstallerCall -Path $Path -Command "Set-Content")[-1] | Should -BeLessThan $register[0]
    }

    It "leaves the old task alone when the installation stops early" {
        $global:EIUnregistered = 0
        $global:EIRegistered = 0
        $source = (Get-Content -Raw -LiteralPath $Path) -replace '(?m)^\$CompanyName = .*$', '$CompanyName = "Contoso"' -replace 'your-function-app', 'func-test' -replace 'yourstorageaccount', 'sttest' -replace '<version>', '1.0.0' -replace '"0{64}"', ('"' + "a" * 64 + '"')
        $copy = Join-Path $TestDrive "$Name.ps1"
        Set-Content -LiteralPath $copy -Value $source
        $savedProgramFiles = $env:ProgramFiles, $env:ProgramW6432, $env:APPDATA
        try {
            $env:ProgramFiles = "$TestDrive"; $env:ProgramW6432 = "$TestDrive"; $env:APPDATA = "$TestDrive"
            {
                & {
                    function whoami { "S-1-5-18" }
                    function Get-ScheduledTask { [pscustomobject]@{ TaskName = "AzureDeviceInventory"; TaskPath = "\"; Actions = @() } }
                    function Stop-ScheduledTask { }
                    function Unregister-ScheduledTask { $global:EIUnregistered++ }
                    function Register-ScheduledTask { $global:EIRegistered++; throw "registration failed" }
                    function New-ScheduledTaskAction { }
                    function New-ScheduledTaskTrigger { }
                    function New-ScheduledTaskPrincipal { }
                    function New-ScheduledTaskSettingsSet { }
                    & $copy
                } *> $null
            } | Should -Throw
        }
        finally { $env:ProgramFiles, $env:ProgramW6432, $env:APPDATA = $savedProgramFiles }
        $global:EIUnregistered | Should -Be 0
    }
}

Describe "Vendor downloads in <Name>" -ForEach @(
    @{ Name = "the remediation"; File = "workstations/proactive-remediation/Remediation.ps1" }
    @{ Name = "the scheduled task"; File = "workstations/scheduled-task/ScheduledTask.ps1" }
) {
    BeforeAll {
        $script:Source = Get-Content -Raw -LiteralPath (Join-Path $script:Root $File)
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseInput($script:Source, [ref]$null, [ref]$null)

        function Get-PassedValue {
            # What Start-EnhancedInventory gets for a value in the CONFIGURATION block.
            param($Value)
            $call = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq "Start-EnhancedInventory" }, $true))
            $call.Count | Should -Be 1
            $expand = $script:Ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Expand-PayloadToken" }, $true)
            $text = $call[0].Extent.Text
            if ($expand) {
                . ([scriptblock]::Create($expand.Extent.Text))
                $tokens = $script:Ast.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and "$($node.Left)" -eq '$payloadTokens' }, $true)
                $AllowVendorDownloads = $Value
                $payloadTokens = $null
                . ([scriptblock]::Create($tokens.Extent.Text))
                $text = Expand-PayloadToken -Text $text -Token $payloadTokens
                Remove-Variable -Name AllowVendorDownloads
            }
            else { $AllowVendorDownloads = $Value }
            function Start-EnhancedInventory { param($Uri, [switch]$CollectAll, $CustomLogs, [switch]$AllowVendorDownloads) [bool]$AllowVendorDownloads }
            & ([scriptblock]::Create($text))
        }
    }

    It "are off in the CONFIGURATION block" {
        $block = [regex]::Match($script:Source, "(?s)#region CONFIGURATION.*?#endregion CONFIGURATION").Value
        $block | Should -Match '(?m)^\$AllowVendorDownloads = \$false$'
    }

    It "reach the agent as <Expected> for the value <Value>" -ForEach @(
        @{ Value = $false; Expected = $false }
        @{ Value = $true; Expected = $true }
        @{ Value = "false"; Expected = $false }
        @{ Value = ""; Expected = $false }
    ) {
        Get-PassedValue -Value $Value | Should -Be $Expected
    }
}

AfterAll { Remove-Variable -Name EIUnregistered, EIRegistered -Scope Global -ErrorAction SilentlyContinue }
