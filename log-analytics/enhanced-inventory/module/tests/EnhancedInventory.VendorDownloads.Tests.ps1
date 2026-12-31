#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for -AllowVendorDownloads. Without it, nothing may be installed, downloaded or
    trusted; with it, the vendor modules are installed and the gallery's trust setting stays as it is.

    Everything that could install or download is mocked. The tests run on Windows and Linux.
#>

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:ModuleRoot "EnhancedInventory.psd1") -Force -ErrorAction Stop

    # Doesn't exist on Linux, and a command must exist before it can be mocked.
    if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) {
        function global:Get-CimInstance { param([string] $ClassName) }
        $script:FakeCim = $true
    }

    function Assert-NothingDownloaded {
        foreach ($command in "Find-Module", "Install-Module", "Get-PackageProvider", "Install-PackageProvider", "Import-PackageProvider", "Set-PSRepository", "Register-PSRepository", "Invoke-WebRequest", "Start-Process") {
            Should -Invoke $command -ModuleName EnhancedInventory -Times 0 -Exactly -Because $command
        }
    }
}

AfterAll {
    Remove-Module EnhancedInventory -Force -ErrorAction SilentlyContinue
    if ($script:FakeCim) { Remove-Item -Path "Function:\Get-CimInstance" -ErrorAction SilentlyContinue }
}

Describe "Vendor downloads" {
    BeforeEach {
        InModuleScope EnhancedInventory {
            $script:Logged = [System.Collections.Generic.List[string]]::new()
            $script:Installed = @()
            $script:EnhancedInventoryCollectorNote = ""
            Mock Write-Log { $script:Logged.Add("$Severity|$Message") }
            Mock Find-Module { [pscustomobject]@{ Version = [version]"2.0" } }
            Mock Install-Module { $script:Installed += $Name }
            Mock Get-PackageProvider { }
            Mock Install-PackageProvider { }
            Mock Import-PackageProvider { }
            Mock Set-PSRepository { }
            Mock Register-PSRepository { }
            Mock Invoke-WebRequest { throw "offline" }
            Mock Start-Process { throw "not expected" }
            Mock Import-Module { }
            Mock Get-Module { if ($ListAvailable -and $script:Installed -contains "$Name") { [pscustomobject]@{ Name = "$Name"; Version = [version]"1.0" } } }
        }
    }

    Context "<Module>" -ForEach @(
        @{ Module = "HPCMSL"; Command = "Initialize-HPCMSL" }
        @{ Module = "DellBIOSProvider"; Command = "Initialize-DellBIOSProvider" }
    ) {
        It "is not installed by default, and the log says why" {
            $run = InModuleScope EnhancedInventory -Parameters @{ Command = $Command } {
                param($Command)
                [pscustomobject]@{ Ready = & $Command; Logged = $script:Logged; Note = $script:EnhancedInventoryCollectorNote }
            }
            $run.Ready | Should -BeFalse
            $run.Note | Should -Match "$Module is not installed, and vendor downloads are not allowed"
            @($run.Logged) -join "`n" | Should -Match "not allowed"
            @($run.Logged) -join "`n" | Should -Not -Match "(?m)^(Warning|Error)\|"
            Assert-NothingDownloaded
        }

        It "is used by default when it is already installed, and not updated" {
            $ready = InModuleScope EnhancedInventory -Parameters @{ Command = $Command; Module = $Module } {
                param($Command, $Module)
                $script:Installed = @($Module)
                & $Command
            }
            $ready | Should -BeTrue
            Should -Invoke Import-Module -ModuleName EnhancedInventory -Times 1 -Exactly
            Assert-NothingDownloaded
        }

        It "is installed with the switch, and the trust setting of the gallery is not touched" {
            $ready = InModuleScope EnhancedInventory -Parameters @{ Command = $Command } { param($Command) & $Command -AllowVendorDownloads }
            $ready | Should -BeTrue
            Should -Invoke Install-PackageProvider -ModuleName EnhancedInventory -Times 1 -Exactly
            Should -Invoke Install-Module -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { $Name -eq $Module -and $Force -and $Repository -eq "PSGallery" }
            Should -Invoke Set-PSRepository -ModuleName EnhancedInventory -Times 0 -Exactly
            Should -Invoke Register-PSRepository -ModuleName EnhancedInventory -Times 0 -Exactly
        }

        It "does not stop the run when the installation fails" {
            $ready = InModuleScope EnhancedInventory -Parameters @{ Command = $Command } {
                param($Command)
                Mock Install-Module { throw "blocked" }
                & $Command -AllowVendorDownloads
            }
            $ready | Should -BeFalse
        }
    }

    It "no file of the module changes the trust setting or registers a gallery" {
        foreach ($file in Get-ChildItem -Path (Join-Path $script:ModuleRoot "Public"), (Join-Path $script:ModuleRoot "Private") -Recurse -Filter *.ps1) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            $names = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
            $names | Should -Not -Contain "Set-PSRepository" -Because $file.Name
            $names | Should -Not -Contain "Register-PSRepository" -Because $file.Name
            if ($file.Name -ne "Initialize-VendorModule.ps1") { $names | Should -Not -Contain "Install-Module" -Because $file.Name }
        }
    }

    Context "HP dock engine" {
        BeforeEach {
            InModuleScope EnhancedInventory -Parameters @{ Root = "$TestDrive" } {
                param($Root)
                $script:WorkFolder = Join-Path $Root "work"
                Mock Get-CimInstance { [pscustomobject]@{ DeviceID = "USB\VID_17E9&PID_046B\1" } }
                Mock Test-AdministratorRole { $true }
                Mock New-ProtectedFolder { $script:WorkFolder }
            }
        }

        It "does nothing by default, also when HPCMSL is installed" {
            $result = InModuleScope EnhancedInventory {
                $script:Installed = @("HPCMSL")
                Get-HPDockUpdateDetails
            }
            $result | Should -BeNullOrEmpty
            Should -Invoke New-ProtectedFolder -ModuleName EnhancedInventory -Times 0 -Exactly
            Assert-NothingDownloaded
        }

        It "downloads with the switch" {
            $savedRoot = $env:SystemRoot
            try {
                if (-not $savedRoot) { $env:SystemRoot = "$TestDrive" }
                $null = InModuleScope EnhancedInventory { Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL -ErrorAction SilentlyContinue }
            }
            finally { $env:SystemRoot = $savedRoot }
            Should -Invoke Invoke-WebRequest -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { "$Uri" -like "https://ftp.hp.com/*" }
        }
    }

    Context "collectors" {
        BeforeAll {
            $script:Identity = @{ ManagedDeviceName = "PC"; ManagedDeviceID = "1"; AzureADDeviceID = "2"; AzureADDeviceJoinDate = "3"; AzureADTenantID = "4"; ComputerName = "PC" }
        }

        BeforeEach {
            InModuleScope EnhancedInventory {
                # The collectors stop at once on Linux. Everything they call here is mocked, so the
                # tests run copies without that line.
                $guard = 'if ($IsLinux) { return $null }'
                foreach ($name in "Get-DockHealthInventory", "Get-BIOSSettingInventory") {
                    $body = (Get-Command $name).ScriptBlock.ToString()
                    if (-not $body.Contains($guard)) { throw "$name has no platform guard any more; change this test." }
                    Set-Item -Path "Function:script:Test-$($name.Split('-')[1])" -Value ([scriptblock]::Create($body.Replace($guard, "")))
                }
                Mock Get-CimInstance {
                    switch ($ClassName) {
                        "Win32_PnPEntity" { [pscustomobject]@{ DeviceID = "USB\VID_03F0&PID_046B\1"; Name = "HP USB-C Dock G5"; Manufacturer = "HP" } }
                        "Win32_PnpSignedDriver" { [pscustomobject]@{ DeviceID = "USB\VID_03F0&PID_046B\1"; DriverVersion = "10.0.1" } }
                        "Win32_ComputerSystem" { [pscustomobject]@{ Manufacturer = "Dell Inc."; Model = "Latitude" } }
                        "Win32_OperatingSystem" { [pscustomobject]@{ ProductType = 1 } }
                    }
                }
            }
        }

        It "an HP dock is still reported by default, without its firmware" {
            $run = InModuleScope EnhancedInventory -Parameters @{ Identity = $script:Identity } {
                param($Identity)
                $results = [System.Collections.ArrayList]::new()
                $payload = New-Object -TypeName PSObject
                Invoke-Collector -Name "DockHealthInventory" -LogName "Dock" -PayLoad $payload -Results $results -Collector { Test-DockHealthInventory @Identity }
                [pscustomobject]@{ Dock = @($payload.Dock)[0]; Status = $results[0] }
            }
            $run.Dock.ProductName | Should -Be "HP USB-C Dock G5"
            $run.Dock.DriverVersion | Should -Be "10.0.1"
            $run.Dock.FirmwareVersion | Should -Be "NA"
            $run.Dock.LatestFirmware | Should -Be "NA"
            $run.Dock.DetailSource | Should -Match "not allowed"
            $run.Status.Status | Should -Be "Collected"
            $run.Status.Error | Should -BeNullOrEmpty
            $run.Status.Note | Should -Match "not allowed"
            Assert-NothingDownloaded
        }

        It "Dell BIOS settings are NoData with a note by default, not an error" {
            $status = InModuleScope EnhancedInventory -Parameters @{ Identity = $script:Identity } {
                param($Identity)
                $results = [System.Collections.ArrayList]::new()
                Invoke-Collector -Name "BIOSSettingInventory" -LogName "BIOS" -PayLoad (New-Object -TypeName PSObject) -Results $results -Collector { Test-BIOSSettingInventory @Identity }
                Invoke-Collector -Name "Next" -LogName "Next" -PayLoad (New-Object -TypeName PSObject) -Results $results -Collector { }
                $results
            }
            $status[0].Status | Should -Be "NoData"
            $status[0].Error | Should -BeNullOrEmpty
            $status[0].Note | Should -Match "DellBIOSProvider is not installed"
            $status[1].Note | Should -BeNullOrEmpty
            Assert-NothingDownloaded
        }

        It "the switch reaches the HP and Dell helpers" {
            InModuleScope EnhancedInventory -Parameters @{ Identity = $script:Identity } {
                param($Identity)
                Mock Get-HPDockUpdateDetails { [pscustomobject]@{ Dock = "HP USB-C Dock G5"; InstalledFirmware = "1.0.17.0"; SoftpaqFirmware = "1.0.18.0"; UpdateRequired = $true; SoftpaqNumber = "sp1" } }
                $dock = Test-DockHealthInventory @Identity -AllowVendorDownloads
                @($dock)[0].FirmwareVersion | Should -Be "1.0.17.0"
                $null = Test-BIOSSettingInventory @Identity -AllowVendorDownloads
            }
            Should -Invoke Get-HPDockUpdateDetails -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { $AllowVendorDownloads }
            Should -Invoke Install-Module -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { $Name -eq "HPCMSL" }
            Should -Invoke Install-Module -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { $Name -eq "DellBIOSProvider" }
        }
    }

    Context "Start-EnhancedInventory" {
        BeforeEach {
            InModuleScope EnhancedInventory {
                Mock Get-DeviceContext { [pscustomobject]@{ Platform = "Windows"; FormFactor = "Laptop"; IsElevated = $true; IsArcConnected = $false; IsAzureVm = $false } }
                foreach ($name in "Get-ManagedDeviceName", "Get-ManagedDeviceID", "Get-AzureADDeviceID", "Get-AzureADTenantID") { Mock $name { "x" } }
                Mock Get-AzureADJoinDate { (Get-Date).AddDays(-5).ToString("o") }
                Mock Get-DeviceInventory { [pscustomobject]@{ ComputerName = "PC" } }
                foreach ($name in "Get-AppInventory", "Get-SvcInventory", "Get-SystemConfigInventory", "Get-BatteryHealthInventory", "Get-PlatformSecurityInventory", "Get-DockHealthInventory", "Get-BIOSSettingInventory") { Mock $name { } }
                Mock Send-Logs { "OK" }
            }
        }

        It "passes <Expected> to the collectors with -CollectAll and -AllowVendorDownloads:<Expected>" -ForEach @(@{ Expected = $false }, @{ Expected = $true }) {
            $parameters = @{ Uri = "https://example.invalid"; CollectAll = $true; CustomLogs = "Workstations" }
            if ($Expected) { $parameters["AllowVendorDownloads"] = $true }
            Start-EnhancedInventory @parameters | Should -Be "OK"
            foreach ($name in "Get-DockHealthInventory", "Get-BIOSSettingInventory") {
                Should -Invoke $name -ModuleName EnhancedInventory -Times 1 -Exactly -ParameterFilter { [bool]$AllowVendorDownloads -eq $Expected }
            }
        }
    }
}
