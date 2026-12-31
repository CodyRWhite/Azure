#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for where the HP dock engine downloads, extracts and runs firmware
    tools. Download, process start, WMI and the administrator check are mocked, and
    $env:SystemDrive points at $TestDrive, so nothing is downloaded or run and nothing
    is written outside $TestDrive.

    They need Windows (permissions, junctions and .exe names) and are skipped elsewhere.
#>

BeforeDiscovery { $script:NotWindows = [bool]($IsLinux -or $IsMacOS) }

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:ModuleRoot "EnhancedInventory.psd1") -Force -ErrorAction Stop
    if ($IsLinux -or $IsMacOS) { return }
    $script:CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $script:IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

AfterAll {
    Remove-Module EnhancedInventory -Force -ErrorAction SilentlyContinue
}

Describe "New-ProtectedFolder" -Skip:$script:NotWindows {
    It "defaults to a protected list for SYSTEM and Administrators only, owned by Administrators" {
        $sddl = InModuleScope EnhancedInventory {
            $parameter = (Get-Command New-ProtectedFolder).ScriptBlock.Ast.Body.ParamBlock.Parameters |
                Where-Object { $_.Name.VariablePath.UserPath -eq "Sddl" }
            $parameter.DefaultValue.Value
        }
        $descriptor = New-Object -TypeName System.Security.AccessControl.RawSecurityDescriptor -ArgumentList $sddl

        $descriptor.Owner.Value | Should -Be "S-1-5-32-544"
        $descriptor.ControlFlags.HasFlag([System.Security.AccessControl.ControlFlags]::DiscretionaryAclProtected) | Should -BeTrue
        @($descriptor.DiscretionaryAcl | ForEach-Object { $_.SecurityIdentifier.Value } | Sort-Object) | Should -Be @("S-1-5-18", "S-1-5-32-544")
    }

    It "sets the given permissions when it creates the folder, with nothing inherited" {
        # A test account without elevation cannot make Administrators the owner, so this
        # list names the test account instead.
        $folder = InModuleScope EnhancedInventory -Parameters @{ Parent = "$TestDrive"; User = $script:CurrentUser } {
            param($Parent, $User)
            New-ProtectedFolder -Parent $Parent -Sddl "D:P(A;OICI;FA;;;$User)"
        }

        $acl = Get-Acl -LiteralPath $folder
        $acl.AreAccessRulesProtected | Should -BeTrue
        $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        $rules.Count | Should -Be 1
        $rules[0].IdentityReference.Value | Should -Be $script:CurrentUser
        $rules[0].IsInherited | Should -BeFalse
    }

    It "makes a new folder with a random name each time" {
        $folders = InModuleScope EnhancedInventory -Parameters @{ Parent = "$TestDrive"; User = $script:CurrentUser } {
            param($Parent, $User)
            New-ProtectedFolder -Parent $Parent -Sddl "D:P(A;OICI;FA;;;$User)"
            New-ProtectedFolder -Parent $Parent -Sddl "D:P(A;OICI;FA;;;$User)"
        }

        $folders[0] | Should -Not -Be $folders[1]
        foreach ($folder in $folders) {
            Split-Path -Path $folder -Parent | Should -Be "$TestDrive"
            Split-Path -Path $folder -Leaf | Should -Match "^EnhancedInventory-[0-9a-f]{32}$"
        }
    }

    It "creates the folder with the default list (needs elevation)" {
        if (-not $script:IsElevated) { Set-ItResult -Skipped -Because "only an elevated process can make Administrators the owner"; return }
        $folder = InModuleScope EnhancedInventory -Parameters @{ Parent = "$TestDrive" } {
            param($Parent)
            New-ProtectedFolder -Parent $Parent
        }
        (Get-Acl -LiteralPath $folder).GetOwner([System.Security.Principal.SecurityIdentifier]).Value | Should -Be "S-1-5-32-544"
        (Get-Acl -LiteralPath $folder).AreAccessRulesProtected | Should -BeTrue
    }
}

Describe "Get-HPDockUpdateDetails working folder" -Skip:$script:NotWindows {
    BeforeAll {
        $script:SavedSystemDrive = $env:SystemDrive
    }

    AfterAll {
        $env:SystemDrive = $script:SavedSystemDrive
    }

    BeforeEach {
        $script:Root = Join-Path "$TestDrive" ([guid]::NewGuid().ToString("N"))
        $env:SystemDrive = $script:Root

        # What a local user could have put into the fixed folder under the system drive.
        $script:Planted = Join-Path $script:Root "swsetup\dockfirmware"
        $null = New-Item -ItemType Directory -Force -Path "$($script:Planted)\sp165907"
        Set-Content -LiteralPath "$($script:Planted)\sp165907.exe" -Value "planted"
        Set-Content -LiteralPath "$($script:Planted)\sp165907\HPFirmwareInstaller.exe" -Value "planted"

        InModuleScope EnhancedInventory -Parameters @{ Root = $script:Root } {
            param($Root)
            $script:TestRoot = $Root
            $script:MadeFolders = [System.Collections.Generic.List[string]]::new()
            $script:Started = [System.Collections.Generic.List[string]]::new()
            $script:Downloads = [System.Collections.Generic.List[string]]::new()
            $script:CheckExitCode = 0

            Mock Get-CimInstance { [pscustomobject]@{ DeviceID = "USB\VID_17E9&PID_046B\1" } } -ParameterFilter { $ClassName -eq "win32_PnpSignedDriver" }
            Mock Get-CimInstance { } -ParameterFilter { $ClassName -ne "win32_PnpSignedDriver" }
            $script:Uris = [System.Collections.Generic.List[string]]::new()
            Mock Get-AuthenticodeSignature {
                [pscustomobject]@{ Status = "Valid"; SignerCertificate = [pscustomobject]@{ Subject = "CN=HP Inc., OU=HP Cybersecurity, O=HP Inc., L=Palo Alto, S=California, C=US" } }
            }
            Mock Invoke-WebRequest {
                $script:Uris.Add("$Uri")
                $script:Downloads.Add($OutFile)
                Set-Content -LiteralPath $OutFile -Value "softpaq"
            }
            Mock Start-Process {
                $script:Started.Add("$FilePath")
                if ("$ArgumentList" -match "^/s /e /f (.+)$") {
                    $target = $Matches[1]
                    Set-Content -LiteralPath "$target\HPFirmwareInstaller.exe" -Value "tool"
                    Set-Content -LiteralPath "$target\HPFIConfig.xml" -Value "<FirmwareCollectionPackage><Name>HP USB-C Dock G5</Name><PackageVersion>1.0.18.0</PackageVersion></FirmwareCollectionPackage>"
                    return [pscustomobject]@{ ExitCode = 0 }
                }
                Set-Content -LiteralPath (Join-Path (Split-Path -Path "$FilePath" -Parent) "HPFI_Version_Check.txt") -Value "Package Version: 1.0.17.0"
                [pscustomobject]@{ ExitCode = $script:CheckExitCode }
            }
        }
    }

    Context "as administrator" {
        BeforeEach {
            InModuleScope EnhancedInventory {
                Mock Test-AdministratorRole { $true }
                Mock New-ProtectedFolder {
                    $folder = Join-Path $script:TestRoot "work-$([guid]::NewGuid().ToString('N'))"
                    $null = New-Item -ItemType Directory -Path $folder
                    $script:MadeFolders.Add($folder)
                    $folder
                }
            }
        }

        It "downloads, extracts and runs only inside a new folder, then removes it" {
            $run = InModuleScope EnhancedInventory {
                $result = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL
                [pscustomobject]@{ Result = $result; Made = $script:MadeFolders; Started = $script:Started; Downloads = $script:Downloads }
            }

            $run.Made.Count | Should -Be 1
            $work = $run.Made[0]
            $run.Downloads | Should -Be @("$work\sp165907.exe")
            $run.Started | Should -Be @("$work\sp165907.exe", "$work\sp165907\HPFirmwareInstaller.exe")
            Test-Path -LiteralPath $work | Should -BeFalse
            Get-Content -LiteralPath "$($script:Planted)\sp165907.exe" | Should -Be "planted"
        }

        It "returns the same values, for exit code <Code>" -ForEach @(
            @{ Code = 0; Required = $false }
            @{ Code = 105; Required = $true }
        ) {
            $result = InModuleScope EnhancedInventory -Parameters @{ Code = $Code } {
                param($Code)
                $script:CheckExitCode = $Code
                Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL
            }

            $result.Dock | Should -Be "HP USB-C Dock G5"
            "$($result.InstalledFirmware)".Trim() | Should -Be "1.0.17.0"
            $result.SoftpaqFirmware | Should -Be "1.0.18.0"
            $result.UpdateRequired | Should -Be $Required
            $result.SoftpaqNumber | Should -Be "sp165907"
        }

        It "downloads over HTTPS from HP" {
            $uris = InModuleScope EnhancedInventory {
                $null = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL
                $script:Uris
            }
            @($uris) | Should -Be @("https://ftp.hp.com/pub/softpaq/sp165501-166000/sp165907.exe")
        }

        It "runs nothing when the signature is <Case>" -ForEach @(
            @{ Case = "missing"; Status = "NotSigned"; Subject = $null }
            @{ Case = "broken"; Status = "HashMismatch"; Subject = "CN=HP Inc., O=HP Inc., C=US" }
            @{ Case = "from another company"; Status = "Valid"; Subject = "CN=Example, O=Example Ltd, C=US" }
            @{ Case = "from a look-alike name"; Status = "Valid"; Subject = 'CN="x, O=HP Inc., y", O=Example Ltd, C=US' }
        ) {
            $run = InModuleScope EnhancedInventory -Parameters @{ Status = $Status; Subject = $Subject } {
                param($Status, $Subject)
                $script:FakeSignature = [pscustomobject]@{ Status = $Status; SignerCertificate = $(if ($Subject) { [pscustomobject]@{ Subject = $Subject } }) }
                Mock Get-AuthenticodeSignature { $script:FakeSignature }
                $result = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL -ErrorAction SilentlyContinue
                [pscustomobject]@{ Result = $result; Made = $script:MadeFolders; Started = $script:Started }
            }
            $run.Result | Should -Be -1
            $run.Started.Count | Should -Be 0
            Test-Path -LiteralPath $run.Made[0] | Should -BeFalse
        }

        It "removes the folder when the download fails" {
            $run = InModuleScope EnhancedInventory {
                Mock Invoke-WebRequest { throw "offline" }
                $result = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL -ErrorAction SilentlyContinue
                [pscustomobject]@{ Result = $result; Made = $script:MadeFolders; Started = $script:Started }
            }

            $run.Result | Should -Be -1
            $run.Started.Count | Should -Be 0
            $run.Made.Count | Should -Be 1
            Test-Path -LiteralPath $run.Made[0] | Should -BeFalse
        }

        It "removes the folder when a tool cannot be started" {
            $made = InModuleScope EnhancedInventory {
                Mock Start-Process { throw "blocked" }
                try { $null = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL -ErrorAction SilentlyContinue } catch { Write-Verbose "expected: $_" }
                $script:MadeFolders
            }

            @($made).Count | Should -Be 1
            Test-Path -LiteralPath @($made)[0] | Should -BeFalse
        }
    }

    It "does nothing without administrator rights, also when tools are in the old folder" {
        $run = InModuleScope EnhancedInventory {
            Mock Test-AdministratorRole { $false }
            Mock New-ProtectedFolder { throw "not expected" }
            $result = Get-HPDockUpdateDetails -AllowVendorDownloads -BypassHPCMSL -ErrorAction SilentlyContinue
            [pscustomobject]@{ Result = $result; Started = $script:Started; Downloads = $script:Downloads }
        }

        $run.Result | Should -Be -1
        $run.Started.Count | Should -Be 0
        $run.Downloads.Count | Should -Be 0
    }
}

Describe "HP dock firmware addresses" {
    It "are complete softpaq addresses in the folder that belongs to the number" {
        $source = Get-Content -Raw -LiteralPath (Join-Path (Split-Path -Path $PSScriptRoot -Parent) "Private/Modules/HP/Get-HPDockUpdateDetails.ps1")
        $addresses = @([regex]::Matches($source, "(?m)^\s*\`$Url_\w+ = '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $addresses.Count | Should -Be 7
        foreach ($address in $addresses) {
            $address | Should -Match "^ftp\.hp\.com/pub/softpaq/sp(\d+)-(\d+)/sp(\d+)\.exe$"
            $null = $address -match "sp(\d+)-(\d+)/sp(\d+)\.exe$"
            [int]$Matches[3] | Should -BeGreaterOrEqual ([int]$Matches[1])
            [int]$Matches[3] | Should -BeLessOrEqual ([int]$Matches[2])
        }
    }
}
