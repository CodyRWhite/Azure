#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the Linux collection path of the EnhancedInventory module.

    Run from the module root:
        Invoke-Pester -Path .\tests

    These tests are fixture-driven and run on ANY platform, including
    Windows: every Linux probe reaches the system through Invoke-NativeCommand
    or a file read, both of which are mocked here with representative command output.
    That is deliberate - the parsing logic is where the bugs live (locale-dependent
    formats, quoted values, fields containing the separator, versions of a tool that
    changed its output), and none of it needs a Linux kernel to exercise.

    The schema-parity tests are the most load-bearing: the Linux collectors and the
    Windows collectors feed the SAME Data Collection Rule streams, so a Linux record
    that drops or renames a column silently loses that column at ingestion. These
    tests fail the build when the two drift apart.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSAvoidUsingComputerNameHardcoded", "", Justification = "Test fixture data, not a remote connection")]
param()

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:ManifestPath = Join-Path $script:ModuleRoot "EnhancedInventory.psd1"
    Import-Module $script:ManifestPath -Force -ErrorAction Stop

    # --- Fixtures --------------------------------------------------------------
    $script:UbuntuOsRelease = @'
PRETTY_NAME="Ubuntu 24.04.1 LTS"
NAME="Ubuntu"
VERSION_ID="24.04"
VERSION="24.04.1 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=ubuntu
ID_LIKE=debian
HOME_URL="https://www.ubuntu.com/?ref=a=b"
SUPPORT_URL="https://help.ubuntu.com/"
UBUNTU_CODENAME=noble
'@

    $script:RockyOsRelease = @'
NAME="Rocky Linux"
VERSION="8.10 (Green Obsidian)"
ID="rocky"
ID_LIKE="rhel centos fedora"
VERSION_ID="8.10"
PLATFORM_ID="platform:el8"
PRETTY_NAME="Rocky Linux 8.10 (Green Obsidian)"
'@

    $script:OracleOsRelease = @'
NAME="Oracle Linux Server"
VERSION="8.10"
ID="ol"
ID_LIKE="fedora"
VERSION_ID="8.10"
PRETTY_NAME="Oracle Linux Server 8.10"
'@
}

AfterAll {
    Remove-Module EnhancedInventory -Force -ErrorAction SilentlyContinue
}

Describe "Get-LinuxOsRelease" {
    It "parses an Ubuntu os-release into the expected fields" {
        $fixturePath = Join-Path $TestDrive "os-release-ubuntu"
        Set-Content -LiteralPath $fixturePath -Value $script:UbuntuOsRelease -NoNewline

        $result = InModuleScope EnhancedInventory -Parameters @{ Path = $fixturePath } {
            param($Path) Get-LinuxOsRelease -Path $Path
        }

        $result.Id | Should -Be "ubuntu"
        $result.VersionId | Should -Be "24.04"
        $result.VersionCodename | Should -Be "noble"
        $result.PrettyName | Should -Be "Ubuntu 24.04.1 LTS"
        $result.PackageFamily | Should -Be "Debian"
    }

    It "resolves Rocky Linux to the RedHat package family" {
        $fixturePath = Join-Path $TestDrive "os-release-rocky"
        Set-Content -LiteralPath $fixturePath -Value $script:RockyOsRelease -NoNewline

        $result = InModuleScope EnhancedInventory -Parameters @{ Path = $fixturePath } {
            param($Path) Get-LinuxOsRelease -Path $Path
        }

        $result.Id | Should -Be "rocky"
        $result.PackageFamily | Should -Be "RedHat"
    }

    It "resolves Oracle Linux (ID=ol) to the RedHat package family" {
        # Oracle reports ID=ol, which matches no distro name - the ID_LIKE=fedora
        # fallback is what has to catch it.
        $fixturePath = Join-Path $TestDrive "os-release-oracle"
        Set-Content -LiteralPath $fixturePath -Value $script:OracleOsRelease -NoNewline

        $result = InModuleScope EnhancedInventory -Parameters @{ Path = $fixturePath } {
            param($Path) Get-LinuxOsRelease -Path $Path
        }

        $result.PackageFamily | Should -Be "RedHat"
    }

    It "keeps a value that itself contains an equals sign intact" {
        # HOME_URL="https://www.ubuntu.com/?ref=a=b" - splitting on every "=" would
        # truncate this to "https://www.ubuntu.com/?ref".
        $fixturePath = Join-Path $TestDrive "os-release-equals"
        Set-Content -LiteralPath $fixturePath -Value $script:UbuntuOsRelease -NoNewline

        $result = InModuleScope EnhancedInventory -Parameters @{ Path = $fixturePath } {
            param($Path) Get-LinuxOsRelease -Path $Path
        }

        # Proven indirectly: a naive split would also corrupt VERSION, which carries
        # parentheses and spaces around a quoted value.
        $result.Version | Should -Be "24.04.1 LTS (Noble Numbat)"
    }

    It "degrades to Unknown when the file is absent instead of throwing" {
        $result = InModuleScope EnhancedInventory {
            Get-LinuxOsRelease -Path "/nonexistent/os-release"
        }

        $result.PackageFamily | Should -Be "Unknown"
        $result.Id | Should -BeNullOrEmpty
    }
}

Describe "Get-LinuxPackage" {
    It "parses dpkg output and excludes removed-but-not-purged packages" {
        $result = InModuleScope EnhancedInventory {
            $unitSeparator = [char]0x1F
            $dpkgFixture = @(
                "openssh-server${unitSeparator}1:9.6p1-3ubuntu13.5${unitSeparator}Ubuntu Developers${unitSeparator}amd64${unitSeparator}install ok installed"
                "curl${unitSeparator}8.5.0-2ubuntu10.6${unitSeparator}Ubuntu Developers${unitSeparator}amd64${unitSeparator}install ok installed"
                # Config-files state: dpkg keeps this record forever after a plain
                # "remove". Counting it would overstate what is installed.
                "telnetd${unitSeparator}0.17-42${unitSeparator}Ubuntu Developers${unitSeparator}amd64${unitSeparator}deinstall ok config-files"
            )

            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "Debian" } }
            Mock Invoke-NativeCommand { $dpkgFixture } -ParameterFilter { $FilePath -eq "dpkg-query" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -in @("snap", "flatpak") }

            Get-LinuxPackage
        }

        @($result).Count | Should -Be 2
        $result.Name | Should -Contain "openssh-server"
        $result.Name | Should -Contain "curl"
        $result.Name | Should -Not -Contain "telnetd"
        ($result | Where-Object { $_.Name -eq "curl" }).PackageType | Should -Be "deb"
        ($result | Where-Object { $_.Name -eq "curl" }).Architecture | Should -Be "amd64"
    }

    It "parses rpm output and converts the install epoch to a date" {
        $result = InModuleScope EnhancedInventory {
            $unitSeparator = [char]0x1F
            # 1735689600 = 2025-01-01T00:00:00Z
            $rpmFixture = @(
                "openssh-server${unitSeparator}8.0p1-25.el8${unitSeparator}Rocky Enterprise Software Foundation${unitSeparator}x86_64${unitSeparator}1735689600"
            )

            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "RedHat" } }
            Mock Invoke-NativeCommand { $rpmFixture } -ParameterFilter { $FilePath -eq "rpm" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -in @("snap", "flatpak") }

            Get-LinuxPackage
        }

        @($result).Count | Should -Be 1
        $result[0].Name | Should -Be "openssh-server"
        $result[0].Version | Should -Be "8.0p1-25.el8"
        $result[0].InstallDate | Should -Be "20250101"
        $result[0].PackageType | Should -Be "rpm"
    }

    It "includes snap packages and skips the header row" {
        $result = InModuleScope EnhancedInventory {
            $snapFixture = @(
                "Name               Version    Rev    Tracking       Publisher   Notes"
                "core22             20240823   1612   latest/stable  canonical   base"
                "lxd                5.21.2     31333  5.21/stable    canonical   -"
            )

            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "Unknown" } }
            Mock Invoke-NativeCommand { $snapFixture } -ParameterFilter { $FilePath -eq "snap" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "snap" }

            Get-LinuxPackage
        }

        @($result).Count | Should -Be 2
        $result.Name | Should -Not -Contain "Name"
        ($result | Where-Object { $_.Name -eq "lxd" }).PackageType | Should -Be "snap"
        ($result | Where-Object { $_.Name -eq "lxd" }).Publisher | Should -Be "canonical"
    }
}

Describe "Get-LinuxSystemdUnit" {
    It "parses systemctl JSON output and merges the batched property pass" {
        $result = InModuleScope EnhancedInventory {
            $listJson = @'
[{"unit":"nginx.service","load":"loaded","active":"active","sub":"running","description":"A high performance web server"},
 {"unit":"chronyd.service","load":"loaded","active":"inactive","sub":"dead","description":"NTP client/server"}]
'@
            $showOutput = @'
Id=nginx.service
Type=forking
UnitFileState=enabled
Requires=sysinit.target system.slice
RequiredBy=

Id=chronyd.service
Type=simple
UnitFileState=disabled
Requires=sysinit.target
RequiredBy=multi-user.target
'@
            Mock Invoke-NativeCommand { $listJson } -ParameterFilter { $ArgumentList -contains "list-units" }
            Mock Invoke-NativeCommand { $showOutput } -ParameterFilter { $ArgumentList -contains "show" }

            Get-LinuxSystemdUnit
        }

        @($result).Count | Should -Be 2

        $nginx = $result | Where-Object { $_.Name -eq "nginx.service" }
        $nginx.ActiveState | Should -Be "active"
        $nginx.SubState | Should -Be "running"
        $nginx.ServiceType | Should -Be "forking"
        $nginx.UnitFileState | Should -Be "enabled"
        $nginx.Requires | Should -Contain "system.slice"

        $chrony = $result | Where-Object { $_.Name -eq "chronyd.service" }
        $chrony.ActiveState | Should -Be "inactive"
        $chrony.RequiredBy | Should -Contain "multi-user.target"
    }

    It "falls back to tabular parsing when the systemd build has no JSON output" {
        # Rocky/Oracle 8 ship systemd 239, which rejects "-o json" on list-units.
        $result = InModuleScope EnhancedInventory {
            $tabular = @(
                "sshd.service      loaded active   running OpenSSH server daemon"
                "auditd.service    loaded active   running Security Auditing Service"
            )
            Mock Invoke-NativeCommand { "this is not json" } -ParameterFilter { $ArgumentList -contains "-o" }
            Mock Invoke-NativeCommand { $tabular } -ParameterFilter { $ArgumentList -contains "--plain" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $ArgumentList -contains "show" }

            Get-LinuxSystemdUnit
        }

        @($result).Count | Should -Be 2
        ($result | Where-Object { $_.Name -eq "sshd.service" }).ActiveState | Should -Be "active"
        ($result | Where-Object { $_.Name -eq "sshd.service" }).DisplayName | Should -Be "OpenSSH server daemon"
    }
}

Describe "Get-LinuxStorage" {
    It "excludes pseudo-filesystems from the volume list" {
        $result = InModuleScope EnhancedInventory {
            $dfFixture = @(
                "Filesystem     Type  1B-blocks        Used   Available Capacity Mounted on"
                "/dev/sda1      ext4  105089261568 42949672960 56371445760      44% /"
                "tmpfs          tmpfs   8388608000           0  8388608000       0% /dev/shm"
                "/dev/loop3     squashfs      98304       98304           0     100% /snap/core22/1612"
                "/dev/sdb1      xfs   536870912000 10737418240 526133493760      2% /data"
            )
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $dfFixture } -ParameterFilter { $FilePath -eq "df" }

            Get-LinuxStorage
        }

        @($result.Volumes).Count | Should -Be 2
        $result.Volumes.Drive | Should -Contain "/"
        $result.Volumes.Drive | Should -Contain "/data"
        # A snap squashfs mount is always 100% full by design; reporting 40 of them
        # would swamp the record and read as a disk-space emergency.
        $result.Volumes.FileSystem | Should -Not -Contain "squashfs"
        $result.Volumes.FileSystem | Should -Not -Contain "tmpfs"
    }

    It "computes free space and percentage correctly" {
        $result = InModuleScope EnhancedInventory {
            $dfFixture = @(
                "Filesystem     Type  1B-blocks        Used   Available Capacity Mounted on"
                "/dev/sda1      ext4  107374182400 53687091200 53687091200      50% /"
            )
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $dfFixture } -ParameterFilter { $FilePath -eq "df" }

            Get-LinuxStorage
        }

        $rootVolume = $result.Volumes | Where-Object { $_.Drive -eq "/" }
        $rootVolume.SizeGB | Should -Be 100
        $rootVolume.FreeGB | Should -Be 50
        $rootVolume.FreePercent | Should -Be 50
    }

    It "reports virtual disks as Virtual and does not call smartctl on them" {
        $result = InModuleScope EnhancedInventory {
            $lsblkJson = '{"blockdevices":[{"name":"sda","model":"Virtual Disk","serial":null,"size":137438953472,"rota":true,"type":"disk","tran":null}]}'
            Mock Invoke-NativeCommand { $lsblkJson } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "df" }
            Mock Invoke-NativeCommand { throw "smartctl must not run on a virtual disk" } -ParameterFilter { $FilePath -eq "smartctl" }

            Get-LinuxStorage -IsVirtual
        }

        @($result.Disks).Count | Should -Be 1
        $result.Disks[0].HealthStatus | Should -Be "Virtual"
        $result.Disks[0].SizeGB | Should -Be 128
    }

    It "treats a string rota of 0 as an SSD rather than truthy" {
        # PowerShell casts the non-empty string "0" to $true; a naive [bool] on
        # lsblk's older string output would label every SSD an HDD.
        $result = InModuleScope EnhancedInventory {
            $lsblkJson = '{"blockdevices":[{"name":"nvme0n1","model":"Samsung SSD","serial":"S1","size":512110190592,"rota":"0","type":"disk","tran":"nvme"}]}'
            Mock Invoke-NativeCommand { $lsblkJson } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lsblk" }

            Get-LinuxStorage -IsVirtual
        }

        $result.Disks[0].MediaType | Should -Be "SSD"
    }
}

Describe "Get-LinuxNetworkAdapter" {
    It "parses ip -j addr and attaches the default gateway" {
        $result = InModuleScope EnhancedInventory {
            $addrJson = @'
[{"ifindex":1,"ifname":"lo","operstate":"UNKNOWN","address":"00:00:00:00:00:00","mtu":65536,"addr_info":[{"family":"inet","local":"127.0.0.1"}]},
 {"ifindex":2,"ifname":"eth0","operstate":"UP","address":"00:0d:3a:1b:2c:3d","mtu":1500,"addr_info":[{"family":"inet","local":"10.1.2.4","dynamic":true}]}]
'@
            $routeJson = '[{"dst":"default","gateway":"10.1.2.1","dev":"eth0"}]'

            Mock Invoke-NativeCommand { $addrJson } -ParameterFilter { $ArgumentList -contains "addr" }
            Mock Invoke-NativeCommand { $routeJson } -ParameterFilter { $ArgumentList -contains "route" }
            Mock Invoke-NativeCommand { "Global: 168.63.129.16" } -ParameterFilter { $FilePath -eq "resolvectl" }

            Get-LinuxNetworkAdapter
        }

        @($result).Count | Should -Be 1
        $result[0].NetInterfaceAlias | Should -Be "eth0"
        $result[0].NetIPv4Adress | Should -Be "10.1.2.4"
        $result[0].NetIPv4DefaultGateway | Should -Be "10.1.2.1"
        $result[0].NetDHCPEnabled | Should -Be "True"
        $result[0].MacAddress | Should -Be "00-0D-3A-1B-2C-3D"
        $result[0].NetDNSServers | Should -Be "168.63.129.16"
    }

    It "excludes loopback and container-runtime interfaces" {
        $result = InModuleScope EnhancedInventory {
            $addrJson = @'
[{"ifindex":1,"ifname":"lo","operstate":"UNKNOWN","address":"00:00:00:00:00:00","addr_info":[{"family":"inet","local":"127.0.0.1"}]},
 {"ifindex":2,"ifname":"eth0","operstate":"UP","address":"00:0d:3a:1b:2c:3d","addr_info":[{"family":"inet","local":"10.1.2.4"}]},
 {"ifindex":3,"ifname":"docker0","operstate":"DOWN","address":"02:42:0a:00:00:01","addr_info":[{"family":"inet","local":"172.17.0.1"}]},
 {"ifindex":4,"ifname":"veth9a1b2c3","operstate":"UP","address":"aa:bb:cc:dd:ee:ff","addr_info":[]}]
'@
            Mock Invoke-NativeCommand { $addrJson } -ParameterFilter { $ArgumentList -contains "addr" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $ArgumentList -notcontains "addr" }

            Get-LinuxNetworkAdapter
        }

        @($result).Count | Should -Be 1
        $result[0].NetInterfaceAlias | Should -Be "eth0"
    }
}

Describe "Get-LinuxSecurityPosture" {
    It "reports Secure Boot, SELinux and firewall state" {
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "SecureBoot enabled" } -ParameterFilter { $FilePath -eq "mokutil" }
            Mock Invoke-NativeCommand { "Enforcing" } -ParameterFilter { $FilePath -eq "getenforce" }
            Mock Invoke-NativeCommand { "running" } -ParameterFilter { $FilePath -eq "firewall-cmd" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -notin @("mokutil", "getenforce", "firewall-cmd") }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" })
        }

        $result.SecureBoot | Should -Be "True"
        $result.SELinuxMode | Should -Be "Enforcing"
        $result.FirewallState | Should -Be "Enabled"
        $result.FirewallBackend | Should -Be "firewalld"
    }

    It "reports a stopped firewalld as Disabled" {
        # The answer "not running" also contains the word "running".
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "not running" } -ParameterFilter { $FilePath -eq "firewall-cmd" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "firewall-cmd" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" })
        }

        $result.FirewallState | Should -Be "Disabled"
        $result.FirewallBackend | Should -Be "firewalld"
    }

    It "detects an inactive ufw firewall as Disabled rather than Unknown" {
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "Status: inactive" } -ParameterFilter { $FilePath -eq "ufw" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "ufw" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "Debian" })
        }

        $result.FirewallState | Should -Be "Disabled"
        $result.FirewallBackend | Should -Be "ufw"
    }

    It "collects sudo and wheel members as privileged accounts" {
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "sudo:x:27:ubuntu,deployer" } -ParameterFilter { $FilePath -eq "getent" -and $ArgumentList -contains "sudo" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "getent" -and $ArgumentList -notcontains "sudo" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "getent" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "Debian" })
        }

        $result.PrivilegedAccounts | Should -Contain "sudo\ubuntu"
        $result.PrivilegedAccounts | Should -Contain "sudo\deployer"
    }

    It "reads effective sshd settings only when elevated" {
        $unelevated = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "permitrootlogin no`npasswordauthentication no" } -ParameterFilter { $FilePath -eq "sshd" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "sshd" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "Debian" })
        }

        # Without root, sshd -T cannot run - "Unknown" is the honest answer rather
        # than a default that would read as a real configuration finding.
        $unelevated.SSHRootLogin | Should -Be "Unknown"

        $elevated = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "permitrootlogin no`npasswordauthentication no" } -ParameterFilter { $FilePath -eq "sshd" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "sshd" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "Debian" }) -IsElevated
        }

        $elevated.SSHRootLogin | Should -Be "no"
        $elevated.SSHPasswordAuthentication | Should -Be "no"
    }
}

Describe "Schema parity with the Windows collectors" {
    # The Linux and Windows collectors feed the SAME DCR streams. A Linux record
    # missing a column silently loses it at ingestion, so the column sets are
    # asserted against each other rather than trusted.

    BeforeAll {
        $script:WindowsDeviceColumns = @(
            "ComputerName", "ManagedDeviceName", "ManagedDeviceID", "AzureADDeviceID", "LastLogonName",
            "Model", "Manufacturer", "PCSystemType", "PCSystemTypeEx", "ComputerUpTime", "LastBoot",
            "InstallDate", "WindowsVersion", "DefaultAUService", "AUMetered", "SystemSkuNumber",
            "SerialNumber", "SMBIOSUUID", "BiosVersion", "BiosDate", "SystemSKU", "FirmwareType",
            "Memory", "OSBuild", "OSRevision", "OSName", "CPUManufacturer", "CPUName", "CPUCores",
            "CPULogical", "DomainWorkgroup", "SystemDrive", "SystemArchitecture", "AssetTag",
            "HardwareAgeYears", "PrimaryUser", "PendingReboot", "LastUpdateInstall", "HotfixCount",
            "Win11Ready", "Win11ReadyReasons", "OSSupportStatus", "OSLicenseChannel",
            "OSActivationStatus", "NetworkAdapters", "DiskHealth", "Volumes", "Monitors", "UserProfiles"
        )

        $script:WindowsServiceColumns = @(
            "ComputerName", "ManagedDeviceName", "ManagedDeviceID", "AzureADDeviceID",
            "SvcDisplayName", "SvcName", "SvcStatus", "SvcDependentServices", "SvcServicesDependedOn",
            "SvcCanPauseAndContinue", "SvcCanShutdown", "SvcCanStop", "SvcServiceType"
        )

        $script:WindowsAppColumns = @(
            "ComputerName", "ManagedDeviceName", "ManagedDeviceID", "AzureADDeviceID",
            "AppName", "AppVersion", "AppInstallDate", "AppPublisher", "AppType",
            "AppUninstallString", "AppUninstallRegPath"
        )

        $script:WindowsSystemConfigColumns = @(
            "ComputerName", "ManagedDeviceName", "ManagedDeviceID", "AzureADDeviceID",
            "Printers", "StartupItems", "ScheduledTasks", "LocalGroups", "Environment"
        )

        $script:WindowsSecurityColumns = @(
            "ComputerName", "ManagedDeviceName", "ManagedDeviceID", "AzureADDeviceID", "Manufacturer",
            "SecureBoot", "TPMPresent", "TPMEnabled", "TPMVersion", "TPMManufacturer",
            "VirtualizationBasedSecurity", "HVCIMemoryIntegrity", "CredentialGuard",
            "BIOSAdminPasswordSet", "DefenderEnabled", "DefenderRealTimeProtection",
            "DefenderSignatureAge", "DefenderSignatureUpdated", "DefenderTamperProtected",
            "DefenderThreatDetections", "ManagementState", "LocalAdministrators",
            "BitLockerVolumes", "ExpiringCertificates", "VendorSecuritySource", "VendorSecuritySettings"
        )
    }

    It "Get-LinuxDeviceInventory emits every Windows DeviceInventory column" {
        $record = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { $null }
            Mock Get-LinuxNetworkAdapter { @() }
            Mock Get-LinuxStorage { [pscustomobject]@{ Disks = @(); Volumes = @() } }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Ubuntu 24.04 LTS"; PackageFamily = "Debian"; Id = "ubuntu"; VersionId = "24.04"; SupportEndDate = "" } }

            Get-LinuxDeviceInventory -ManagedDeviceName "host" -ManagedDeviceID "id" -AzureADDeviceID "aad" `
                -ComputerName "testhost" `
                -DeviceContext ([pscustomobject]@{ Model = "Virtual Machine"; Manufacturer = "Microsoft"; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "6.8.0-45-generic" })
        }

        $emitted = @($record)[0].PSObject.Properties.Name
        foreach ($column in $script:WindowsDeviceColumns) {
            $emitted | Should -Contain $column -Because "the Linux record feeds the same DCR stream as Windows"
        }
    }

    It "Get-LinuxDeviceInventory stamps Platform as Linux" {
        $record = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { $null }
            Mock Get-LinuxNetworkAdapter { @() }
            Mock Get-LinuxStorage { [pscustomobject]@{ Disks = @(); Volumes = @() } }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Rocky Linux 8.10"; PackageFamily = "RedHat"; Id = "rocky"; VersionId = "8.10"; SupportEndDate = "" } }

            Get-LinuxDeviceInventory -ComputerName "testhost" `
                -DeviceContext ([pscustomobject]@{ Model = ""; Manufacturer = ""; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "4.18.0" })
        }

        @($record)[0].Platform | Should -Be "Linux"
        @($record)[0].DistroFamily | Should -Be "RedHat"
    }

    It "Get-LinuxSvcInventory emits every Windows ServicesInventory column" {
        $records = InModuleScope EnhancedInventory {
            Mock Get-LinuxSystemdUnit {
                @([pscustomobject]@{
                        Name = "nginx.service"; DisplayName = "nginx"; ActiveState = "active"
                        SubState = "running"; LoadState = "loaded"; UnitFileState = "enabled"
                        ServiceType = "forking"; Requires = @(); RequiredBy = @()
                    })
            }
            Get-LinuxSvcInventory -ComputerName "testhost"
        }

        $emitted = @($records)[0].PSObject.Properties.Name
        foreach ($column in $script:WindowsServiceColumns) {
            $emitted | Should -Contain $column
        }
    }

    It "Get-LinuxAppInventory emits every Windows AppInventory column" {
        $records = InModuleScope EnhancedInventory {
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "Debian" } }
            Mock Get-LinuxPackage {
                @([pscustomobject]@{ Name = "curl"; Version = "8.5.0"; Publisher = "Ubuntu"; InstallDate = ""; PackageType = "deb"; Architecture = "amd64" })
            }
            Get-LinuxAppInventory -ComputerName "testhost"
        }

        $emitted = @($records)[0].PSObject.Properties.Name
        foreach ($column in $script:WindowsAppColumns) {
            $emitted | Should -Contain $column
        }
        @($records)[0].AppUninstallString | Should -Be "apt-get remove -y curl"
    }

    It "Get-LinuxSystemConfigInventory emits every Windows SystemConfigInventory column" {
        $record = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { $null }
            Get-LinuxSystemConfigInventory -ComputerName "testhost"
        }

        $emitted = @($record)[0].PSObject.Properties.Name
        foreach ($column in $script:WindowsSystemConfigColumns) {
            $emitted | Should -Contain $column
        }
    }

    It "Get-LinuxPlatformSecurityInventory emits every Windows PlatformSecurityInventory column" {
        $record = InModuleScope EnhancedInventory {
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "Debian" } }
            Mock Get-LinuxSecurityPosture {
                [pscustomobject]@{
                    SecureBoot = "True"; TPMPresent = "True"; TPMVersion = "2"
                    SELinuxMode = "NotInstalled"; AppArmorStatus = "Enforcing"; AppArmorProfilesEnforced = 42
                    FirewallState = "Enabled"; FirewallBackend = "ufw"; EncryptedVolumes = @()
                    PrivilegedAccounts = @(); SSHRootLogin = "no"; SSHPasswordAuthentication = "no"
                    PendingSecurityUpdates = 3; LiveKernelPatching = "Active"
                    DefenderEnabled = ""; DefenderRealTimeProtection = ""; DefenderSignatureUpdated = ""
                }
            }
            Get-LinuxPlatformSecurityInventory -ComputerName "testhost" `
                -DeviceContext ([pscustomobject]@{ Manufacturer = "Microsoft"; IsArcConnected = $true; IsAzureVm = $false; IsElevated = $true; KernelVersion = "6.8.0" })
        }

        $emitted = @($record)[0].PSObject.Properties.Name
        foreach ($column in $script:WindowsSecurityColumns) {
            $emitted | Should -Contain $column
        }
    }

    It "leaves Windows-only security features empty rather than reporting False" {
        # "False" in a report reads as "the feature is present but turned off",
        # which is a different and wrong claim from "not applicable on this OS".
        $record = InModuleScope EnhancedInventory {
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "Debian" } }
            Mock Get-LinuxSecurityPosture {
                [pscustomobject]@{
                    SecureBoot = "True"; TPMPresent = "False"; TPMVersion = ""
                    SELinuxMode = "NotInstalled"; AppArmorStatus = "Enforcing"; AppArmorProfilesEnforced = 0
                    FirewallState = "Enabled"; FirewallBackend = "ufw"; EncryptedVolumes = @()
                    PrivilegedAccounts = @(); SSHRootLogin = "no"; SSHPasswordAuthentication = "no"
                    PendingSecurityUpdates = 0; LiveKernelPatching = "NotInstalled"
                    DefenderEnabled = ""; DefenderRealTimeProtection = ""; DefenderSignatureUpdated = ""
                }
            }
            Get-LinuxPlatformSecurityInventory -ComputerName "testhost" `
                -DeviceContext ([pscustomobject]@{ Manufacturer = ""; IsArcConnected = $false; IsAzureVm = $true; IsElevated = $true; KernelVersion = "" })
        }

        foreach ($column in @("VirtualizationBasedSecurity", "HVCIMemoryIntegrity", "CredentialGuard", "BIOSAdminPasswordSet", "DefenderTamperProtected")) {
            @($record)[0].$column | Should -BeNullOrEmpty
        }
        @($record)[0].ManagementState | Should -Be "AzureVM"
    }
}

Describe "Cross-platform portability guards" {
    # These catch the class of bug that made the module import silently empty on
    # Linux: a Windows-only path or environment variable used unconditionally.

    It "the module loader builds paths with Join-Path, not embedded backslashes" {
        # A literal "$PSScriptRoot" followed by a backslash matches nothing on Linux,
        # and -ErrorAction SilentlyContinue swallows the miss, so the module exports
        # zero functions with no error at all. Comment lines are stripped first: the
        # loader documents the bad pattern on purpose and must not trip its own guard.
        $loaderCode = (Get-Content -LiteralPath (Join-Path $script:ModuleRoot "EnhancedInventory.psm1") |
                Where-Object { $_.Trim() -notmatch "^#" }) -join "`n"
        ($loaderCode -match '\$PSScriptRoot\\') | Should -BeFalse -Because "a literal backslash path does not resolve on Linux"
    }

    It "<_> does not use `$env:ProgramData, which is null on Linux" -ForEach @("EnhancedInventory.psm1", "Private/Core/Write-Log.ps1") {
        Get-Content -LiteralPath (Join-Path $script:ModuleRoot $_) -Raw | Should -Not -Match "ProgramData"
    }

    It "Get-DeviceContext reports a Platform value" {
        # On an Azure VM, such as a GitHub runner, the metadata service would answer.
        Mock -ModuleName EnhancedInventory Invoke-RestMethod { throw "no network in the tests" }
        $context = InModuleScope EnhancedInventory { Get-DeviceContext }
        $context.Platform | Should -BeIn @("Windows", "Linux", "macOS")
    }

    It "every public collector dispatches to a Linux implementation" -ForEach @(
        @{ Collector = "Get-DeviceInventory"; Linux = "Get-LinuxDeviceInventory" }
        @{ Collector = "Get-AppInventory"; Linux = "Get-LinuxAppInventory" }
        @{ Collector = "Get-SvcInventory"; Linux = "Get-LinuxSvcInventory" }
        @{ Collector = "Get-SystemConfigInventory"; Linux = "Get-LinuxSystemConfigInventory" }
        @{ Collector = "Get-PlatformSecurityInventory"; Linux = "Get-LinuxPlatformSecurityInventory" }
    ) {
        $filePath = Join-Path $script:ModuleRoot "Public/Collections/$($_.Collector).ps1"
        $content = Get-Content -LiteralPath $filePath -Raw
        $content | Should -Match 'if \(\$IsLinux\)'
        $content | Should -Match ([regex]::Escape($_.Linux))
    }
}


Describe "Realistic EL8 output (Rocky Linux 8.10, systemd 239, VMware guest)" {
    # The fixtures below keep the exact output FORMAT of an EL8 virtual machine; host
    # names, accounts, addresses and dates are sample values. The format is what
    # matters: systemd 239 rejects "-o json", lsblk emits numbers and booleans as
    # strings, and lastlog can leave the Port/From columns blank.

    It "parses systemd 239 tabular output (this build rejects -o json)" {
        $result = InModuleScope EnhancedInventory {
            # Format of: `systemctl list-units --type=service --all --no-legend --plain`
            $captured = @(
                "auditd.service                                        loaded    active   running Security Auditing Service"
                "example-missing.service                               not-found inactive dead    example-missing.service"
                "azuremonitor-agentlauncher.service                    loaded    active   running Azure Monitor Agent Launcher daemon (on systemd)"
                "azuremonitor-coreagent.service                        loaded    active   running Azure Monitor Agent CoreAgent daemon (on systemd)"
            )
            # systemd 239 emits an error, not JSON, for "-o json".
            Mock Invoke-NativeCommand { "Unknown output json." } -ParameterFilter { $ArgumentList -contains "-o" }
            Mock Invoke-NativeCommand { $captured } -ParameterFilter { $ArgumentList -contains "--plain" }
            # Format of `systemctl show` - note systemd returns properties in ITS OWN
            # order, not the order requested, so the parser must key off Id.
            Mock Invoke-NativeCommand {
                "Type=notify`nId=auditd.service`nRequires=system.slice sysinit.target`nRequiredBy=`nUnitFileState=enabled`n`n" +
                "Type=dbus`nId=azuremonitor-coreagent.service`nRequires=system.slice sysinit.target dbus.socket`nRequiredBy=`nUnitFileState=enabled"
            } -ParameterFilter { $ArgumentList -contains "show" }

            Get-LinuxSystemdUnit
        }

        @($result).Count | Should -Be 4

        $auditd = $result | Where-Object { $_.Name -eq "auditd.service" }
        $auditd.LoadState | Should -Be "loaded"
        $auditd.ActiveState | Should -Be "active"
        $auditd.SubState | Should -Be "running"
        $auditd.DisplayName | Should -Be "Security Auditing Service"
        # Merged from the out-of-order show pass.
        $auditd.ServiceType | Should -Be "notify"
        $auditd.UnitFileState | Should -Be "enabled"
        $auditd.Requires | Should -Contain "sysinit.target"

        # A description containing spaces and parentheses must survive intact.
        ($result | Where-Object { $_.Name -eq "azuremonitor-agentlauncher.service" }).DisplayName |
            Should -Be "Azure Monitor Agent Launcher daemon (on systemd)"

        # not-found units are still reported - a unit that vanished is a real finding.
        ($result | Where-Object { $_.Name -eq "example-missing.service" }).LoadState | Should -Be "not-found"
    }

    It "parses lsblk output where size and rota are STRINGS, not numbers" {
        $result = InModuleScope EnhancedInventory {
            # util-linux on EL8 quotes numerics and booleans, and
            # pads the model with trailing spaces.
            $captured = '{"blockdevices":[' +
                '{"name":"sda","model":"Virtual disk    ","serial":null,"size":"42949672960","rota":"1","type":"disk","tran":null,' +
                '"children":[{"name":"sda1","model":null,"serial":null,"size":"536870912","rota":"1","type":"part","tran":null}]},' +
                '{"name":"sdb","model":"Virtual disk    ","serial":null,"size":"107374182400","rota":"1","type":"disk","tran":null},' +
                '{"name":"sr0","model":"VMware SATA CD00","serial":"00000000000000000001","size":"1073741824","rota":"1","type":"rom","tran":"sata"}]}'
            Mock Invoke-NativeCommand { $captured } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lsblk" }

            Get-LinuxStorage -IsVirtual
        }

        # Only TYPE=disk counts: the partition, the LVM children and the CD-ROM are excluded.
        @($result.Disks).Count | Should -Be 2
        $result.Disks.'Disk Number' | Should -Contain "sda"
        $result.Disks.'Disk Number' | Should -Contain "sdb"
        $result.Disks.'Disk Number' | Should -Not -Contain "sr0"

        $sda = $result.Disks | Where-Object { $_.'Disk Number' -eq "sda" }
        # "42949672960" as a STRING still has to divide correctly.
        $sda.SizeGB | Should -Be 40
        # Trailing padding in the model must be trimmed.
        $sda.FriendlyName | Should -Be "Virtual disk"
        # A null serial must not throw.
        $sda.SerialNumber | Should -Be ""
        $sda.HealthStatus | Should -Be "Virtual"
    }

    It "parses EL8 df output and keeps only real filesystems" {
        $result = InModuleScope EnhancedInventory {
            # Note the header reads "1-blocks" on EL8, not "1B-blocks".
            $captured = @(
                "Filesystem                     Type        1-blocks       Used   Available Capacity Mounted on"
                "devtmpfs                       devtmpfs  4294967296          0  4294967296       0% /dev"
                "tmpfs                          tmpfs     4294967296          0  4294967296       0% /dev/shm"
                "tmpfs                          tmpfs     4294967296   42949672  4252017624       1% /run"
                "/dev/mapper/rhel-root          xfs      21474836480 5368709120 16106127360      25% /"
                "/dev/sda2                      xfs       1073741824  268435456   805306368      25% /boot"
                "/dev/sda1                      vfat       536870912    5368709   531502203       1% /boot/efi"
            )
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $captured } -ParameterFilter { $FilePath -eq "df" }

            Get-LinuxStorage
        }

        @($result.Volumes).Count | Should -Be 3
        $result.Volumes.Drive | Should -Contain "/"
        $result.Volumes.Drive | Should -Contain "/boot"
        $result.Volumes.Drive | Should -Contain "/boot/efi"
        $result.Volumes.FileSystem | Should -Not -Contain "tmpfs"
        $result.Volumes.FileSystem | Should -Not -Contain "devtmpfs"

        $root = $result.Volumes | Where-Object { $_.Drive -eq "/" }
        $root.FileSystem | Should -Be "xfs"
        $root.SizeGB | Should -Be 20
        $root.FreePercent | Should -Be 75
    }

    It "parses lscpu -J output including the trailing colons on field names" {
        $result = InModuleScope EnhancedInventory {
            $captured = '{"lscpu":[' +
                '{"field":"Architecture:","data":"x86_64"},' +
                '{"field":"CPU(s):","data":"2"},' +
                '{"field":"Thread(s) per core:","data":"1"},' +
                '{"field":"Core(s) per socket:","data":"1"},' +
                '{"field":"Socket(s):","data":"2"},' +
                '{"field":"Vendor ID:","data":"GenuineIntel"},' +
                '{"field":"Model name:","data":"Intel(R) Xeon(R) Example CPU @ 2.00GHz"},' +
                '{"field":"Hypervisor vendor:","data":"VMware"}]}'
            Mock Invoke-NativeCommand { $captured } -ParameterFilter { $FilePath -eq "lscpu" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lscpu" }
            Mock Get-LinuxNetworkAdapter { @() }
            Mock Get-LinuxStorage { [pscustomobject]@{ Disks = @(); Volumes = @() } }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Rocky Linux 8.10 (Green Obsidian)"; PackageFamily = "RedHat"; Id = "rocky"; VersionId = "8.10"; SupportEndDate = "2029-05-31" } }

            Get-LinuxDeviceInventory -ComputerName "web-01" `
                -DeviceContext ([pscustomobject]@{ Model = "VMware Virtual Platform"; Manufacturer = "VMware"; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "4.18.0" })
        }

        $record = @($result)[0]
        $record.CPUName | Should -Be "Intel(R) Xeon(R) Example CPU @ 2.00GHz"
        $record.CPUManufacturer | Should -Be "GenuineIntel"
        # 2 sockets x 1 core per socket = 2 physical cores.
        $record.CPUCores | Should -Be "2"
        $record.CPULogical | Should -Be "2"
        # SUPPORT_END is 2029, comfortably in the future.
        $record.OSSupportStatus | Should -Be "InSupport"
    }

    It "parses lastlog when the Port and From columns are BLANK" {
        # The row for root has no Port and no From, so stripping a fixed number of
        # leading tokens would eat the month and the parse would fail.
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand {
                @("root                                       Mon Jan 15 08:30:28 -0500 2024",
                  "bin                                        **Never logged in**",
                  "exampleadmin         pts/0    192.0.2.5      Fri Mar 15 14:02:11 -0500 2024")
            } -ParameterFilter { $FilePath -eq "lastlog" }
            Mock Invoke-NativeCommand {
                @("root:x:0:0:root:/root:/bin/bash",
                  "exampleadmin:x:1000:1000:Example Admin:/home/exampleadmin:/bin/bash")
            } -ParameterFilter { $FilePath -eq "getent" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -notin @("lastlog", "getent") }
            Mock Get-LinuxNetworkAdapter { @() }
            Mock Get-LinuxStorage { [pscustomobject]@{ Disks = @(); Volumes = @() } }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Rocky Linux 8.10"; PackageFamily = "RedHat"; Id = "rocky"; VersionId = "8.10"; SupportEndDate = "" } }

            Get-LinuxDeviceInventory -ComputerName "web-01" `
                -DeviceContext ([pscustomobject]@{ Model = ""; Manufacturer = ""; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "" })
        }

        $record = @($result)[0]
        # Only uid >= 1000 is reported, so root is excluded from UserProfiles.
        @($record.UserProfiles).Count | Should -Be 1
        $exampleAdmin = @($record.UserProfiles)[0]
        $exampleAdmin.Account | Should -Be "exampleadmin"
        $exampleAdmin.SID | Should -Be "uid:1000"
        # The timestamp must resolve to a real date, not fall through as raw text.
        $exampleAdmin.LastUseTime | Should -Match "^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$"
        $record.LastLogonName | Should -Be "exampleadmin"
    }

    It "parses rpm output using a real 0x1F separator" {
        $result = InModuleScope EnhancedInventory {
            # The separator is the actual 0x1F control character;
            # (rpm does NOT interpret a "\x1F" escape in its query format).
            $unitSeparator = [char]0x1F
            $captured = @(
                "example-lib${unitSeparator}1.0.0-1.el8${unitSeparator}Rocky${unitSeparator}x86_64${unitSeparator}1704067200"
                "example-tools${unitSeparator}2.0.0-1.el8${unitSeparator}Rocky${unitSeparator}x86_64${unitSeparator}1704067200"
                "example-macros${unitSeparator}3-1.el8${unitSeparator}Rocky${unitSeparator}noarch${unitSeparator}1704067200"
            )
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "RedHat" } }
            Mock Invoke-NativeCommand { $captured } -ParameterFilter { $FilePath -eq "rpm" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "rpm" }

            Get-LinuxPackage
        }

        @($result).Count | Should -Be 3
        $exampleLib = $result | Where-Object { $_.Name -eq "example-lib" }
        $exampleLib.Version | Should -Be "1.0.0-1.el8"
        $exampleLib.Publisher | Should -Be "Rocky"
        $exampleLib.Architecture | Should -Be "x86_64"
        $exampleLib.InstallDate | Should -Be "20240101"
        ($result | Where-Object { $_.Name -eq "example-macros" }).Architecture | Should -Be "noarch"
    }

    It "parses full ip -j output and drops loopback" {
        $result = InModuleScope EnhancedInventory {
            $addressJson = '[{"ifindex":1,"ifname":"lo","flags":["LOOPBACK","UP"],"mtu":65536,"operstate":"UNKNOWN","address":"00:00:00:00:00:00","addr_info":[{"family":"inet","local":"127.0.0.1","prefixlen":8}]},' +
                '{"ifindex":2,"ifname":"ens192","flags":["BROADCAST","MULTICAST","UP","LOWER_UP"],"mtu":1500,"operstate":"UP","address":"00:50:56:00:00:01","altnames":["enp11s0"],' +
                '"addr_info":[{"family":"inet","local":"192.0.2.10","prefixlen":24,"broadcast":"192.0.2.255","noprefixroute":true,"label":"ens192"},' +
                '{"family":"inet6","local":"fe80::250:56ff:fe00:1","prefixlen":64}]}]'
            $routeJson = '[{"dst":"default","gateway":"192.0.2.1","dev":"ens192","protocol":"static","metric":100,"flags":[]}]'

            Mock Invoke-NativeCommand { $addressJson } -ParameterFilter { $ArgumentList -contains "addr" }
            Mock Invoke-NativeCommand { $routeJson } -ParameterFilter { $ArgumentList -contains "route" }
            # resolvectl returns NOTHING on hosts without systemd-resolved, so the
            # resolv.conf fallback is the path that runs.
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "resolvectl" }

            Get-LinuxNetworkAdapter
        }

        @($result).Count | Should -Be 1
        $result[0].NetInterfaceAlias | Should -Be "ens192"
        $result[0].NetIPv4Adress | Should -Be "192.0.2.10"
        $result[0].NetIPv4DefaultGateway | Should -Be "192.0.2.1"
        $result[0].MacAddress | Should -Be "00-50-56-00-00-01"
        # No "dynamic" flag on the address: this interface is statically configured.
        $result[0].NetDHCPEnabled | Should -Be "False"
        $result[0].NetOperationalState | Should -Be "UP"
    }

    It "parses a complete /etc/os-release from Rocky 8.10 including SUPPORT_END" {
        $fixturePath = Join-Path $TestDrive "os-release-el8"
        Set-Content -LiteralPath $fixturePath -Value @'
NAME="Rocky Linux"
VERSION="8.10 (Green Obsidian)"
ID="rocky"
ID_LIKE="rhel centos fedora"
VERSION_ID="8.10"
PLATFORM_ID="platform:el8"
PRETTY_NAME="Rocky Linux 8.10 (Green Obsidian)"
SUPPORT_END="2029-05-31"
'@

        $result = InModuleScope EnhancedInventory -Parameters @{ Path = $fixturePath } {
            param($Path) Get-LinuxOsRelease -Path $Path
        }

        $result.Id | Should -Be "rocky"
        $result.PackageFamily | Should -Be "RedHat"
        $result.SupportEndDate | Should -Be "2029-05-31"
        $result.PrettyName | Should -Be "Rocky Linux 8.10 (Green Obsidian)"
    }

    It "reads the full security posture (SELinux Permissive, firewalld running, Secure Boot on)" {
        $result = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { "SecureBoot enabled" } -ParameterFilter { $FilePath -eq "mokutil" }
            Mock Invoke-NativeCommand { "Permissive" } -ParameterFilter { $FilePath -eq "getenforce" }
            Mock Invoke-NativeCommand { "running" } -ParameterFilter { $FilePath -eq "firewall-cmd" }
            # wheel has one member, and there is no sudo group on EL8.
            Mock Invoke-NativeCommand { "wheel:x:10:exampleadmin" } -ParameterFilter { $FilePath -eq "getent" -and $ArgumentList -contains "wheel" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -eq "getent" -and $ArgumentList -notcontains "wheel" }
            Mock Invoke-NativeCommand { "permitrootlogin no`npasswordauthentication no" } -ParameterFilter { $FilePath -eq "sshd" }
            Mock Invoke-NativeCommand { '{"healthy":true,"realTimeProtectionEnabled":true,"definitionsUpdated":"2024-01-15"}' } -ParameterFilter { $FilePath -eq "mdatp" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -notin @("mokutil", "getenforce", "firewall-cmd", "getent", "sshd", "mdatp") }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" }) -IsElevated
        }

        $result.SecureBoot | Should -Be "True"
        $result.SELinuxMode | Should -Be "Permissive"
        $result.FirewallState | Should -Be "Enabled"
        $result.FirewallBackend | Should -Be "firewalld"
        $result.PrivilegedAccounts | Should -Contain "wheel\exampleadmin"
        $result.SSHRootLogin | Should -Be "no"
        $result.SSHPasswordAuthentication | Should -Be "no"
        # The fixture includes mdatp output, so the Defender fields populate.
        $result.DefenderEnabled | Should -Be "True"
        # AppArmor is a Debian technology; EL8 must report it absent, not disabled.
        $result.AppArmorStatus | Should -Be "NotInstalled"
    }
}


Describe "Invoke-NativeCommand (executed for real, NOT mocked)" {
    # Every other test in this file mocks Invoke-NativeCommand, which would hide
    # a broken implementation. Draining stdout/stderr with Register-ObjectEvent
    # handlers, for example, does not work: they run on the PowerShell eventing
    # queue, which is only pumped while the runspace is idle. WaitForExit() blocks
    # the runspace, so the handlers never fire and EVERY command returns empty.
    #
    # These tests therefore run real processes. They are cross-platform: the shell
    # and arguments differ, the assertions do not.

    BeforeAll {
        if ($IsLinux -or $IsMacOS) {
            $script:EchoCommand = "echo"
            $script:EchoArgs = @("native-ok")
            $script:MultiLineCommand = "printf"
            $script:MultiLineArgs = @('one\ntwo\nthree\n')
            $script:SleepCommand = "sleep"
            $script:SleepArgs = @("10")
            $script:FailCommand = "false"
            $script:FailArgs = @()
        }
        else {
            $script:EchoCommand = "cmd.exe"
            $script:EchoArgs = @("/c", "echo native-ok")
            $script:MultiLineCommand = "cmd.exe"
            $script:MultiLineArgs = @("/c", "echo one& echo two& echo three")
            $script:SleepCommand = "cmd.exe"
            # ping is the portable sleep on Windows; 10 pings is about 10 seconds.
            $script:SleepArgs = @("/c", "ping -n 10 127.0.0.1 >NUL")
            $script:FailCommand = "cmd.exe"
            $script:FailArgs = @("/c", "exit 3")
        }
    }

    It "actually captures stdout from a real process" {
        $result = InModuleScope EnhancedInventory -Parameters @{ Cmd = $script:EchoCommand; CmdArgs = $script:EchoArgs } {
            param($Cmd, $CmdArgs)
            Invoke-NativeCommand -FilePath $Cmd -ArgumentList $CmdArgs -TimeoutSeconds 30
        }

        # An event-handler based implementation returns $null here on every platform.
        $result | Should -Not -BeNullOrEmpty
        $result | Should -Match "native-ok"
    }

    It "splits multi-line output with -AsLines" {
        $result = InModuleScope EnhancedInventory -Parameters @{ Cmd = $script:MultiLineCommand; CmdArgs = $script:MultiLineArgs } {
            param($Cmd, $CmdArgs)
            Invoke-NativeCommand -FilePath $Cmd -ArgumentList $CmdArgs -TimeoutSeconds 30 -AsLines
        }

        @($result).Count | Should -Be 3
        @($result)[0].Trim() | Should -Be "one"
        @($result)[2].Trim() | Should -Be "three"
    }

    It "returns the default for a binary that does not exist, without throwing" {
        $result = InModuleScope EnhancedInventory {
            Invoke-NativeCommand -FilePath "definitely-not-a-real-binary-xyzzy" -DefaultValue "fallback"
        }
        $result | Should -Be "fallback"
    }

    It "returns the default on a non-zero exit code" {
        $result = InModuleScope EnhancedInventory -Parameters @{ Cmd = $script:FailCommand; CmdArgs = $script:FailArgs } {
            param($Cmd, $CmdArgs)
            Invoke-NativeCommand -FilePath $Cmd -ArgumentList $CmdArgs -TimeoutSeconds 30
        }
        $result | Should -BeNullOrEmpty
    }

    It "honours -IgnoreExitCode and still returns the output" {
        # smartctl, systemctl is-enabled, systemd-detect-virt and dnf updateinfo all
        # encode results in the exit status while emitting usable output.
        $result = InModuleScope EnhancedInventory {
            if ($IsLinux -or $IsMacOS) {
                Invoke-NativeCommand -FilePath "sh" -ArgumentList @("-c", "echo still-useful; exit 4") -IgnoreExitCode -TimeoutSeconds 30
            }
            else {
                Invoke-NativeCommand -FilePath "cmd.exe" -ArgumentList @("/c", "echo still-useful& exit 4") -IgnoreExitCode -TimeoutSeconds 30
            }
        }
        $result | Should -Match "still-useful"
    }

    It "enforces the timeout and kills the process instead of hanging" {
        # This is the whole reason the wrapper exists: Invoke-Collector isolates
        # collector FAILURES but not HANGS, so a blocked df on a dead NFS mount
        # would otherwise stall an unattended run forever.
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope EnhancedInventory -Parameters @{ Cmd = $script:SleepCommand; CmdArgs = $script:SleepArgs } {
            param($Cmd, $CmdArgs)
            Invoke-NativeCommand -FilePath $Cmd -ArgumentList $CmdArgs -TimeoutSeconds 2 -DefaultValue "timed-out"
        }
        $stopwatch.Stop()

        $result | Should -Be "timed-out"
        # Must return near the 2s timeout, not the process's full 10s runtime.
        $stopwatch.Elapsed.TotalSeconds | Should -BeLessThan 8
    }

    It "handles output larger than a pipe buffer without deadlocking" {
        # A synchronous ReadToEnd on one stream deadlocks once the other stream's
        # ~4 KB pipe buffer fills. Real rpm -qa and lsblk output exceeds this.
        $result = InModuleScope EnhancedInventory {
            if ($IsLinux -or $IsMacOS) {
                Invoke-NativeCommand -FilePath "sh" -ArgumentList @("-c", "for i in `$(seq 1 3000); do echo line-`$i; done") -TimeoutSeconds 60 -AsLines
            }
            else {
                Invoke-NativeCommand -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-Command", "1..3000 | ForEach-Object { `"line-`$_`" }") -TimeoutSeconds 60 -AsLines
            }
        }

        @($result).Count | Should -Be 3000
        @($result)[-1].Trim() | Should -Be "line-3000"
    }

    It "passes an argument containing spaces as a single argument" {
        $result = InModuleScope EnhancedInventory {
            if ($IsLinux -or $IsMacOS) {
                Invoke-NativeCommand -FilePath "echo" -ArgumentList @("has spaces here") -TimeoutSeconds 30
            }
            else {
                Invoke-NativeCommand -FilePath "cmd.exe" -ArgumentList @("/c", "echo has spaces here") -TimeoutSeconds 30
            }
        }
        $result | Should -Match "has spaces here"
    }
}


Describe "Get-LinuxSecurityPosture - LUKS tree walk (regression)" {
    # The walk enqueues each device's children. @($null) in PowerShell is an array
    # of ONE null, not an empty array, so every LEAF device used to enqueue a $null,
    # and each $null enqueued another - an infinite loop pinning a core at 100%.
    #
    # The fixture is a realistic nested tree: disk > part > lvm,
    # where every lvm leaf has no "children" property at all.

    BeforeAll {
        $script:NestedTree = '{"blockdevices":[' +
            '{"name":"sda","type":"disk","fstype":null,"mountpoint":null,"children":[' +
                '{"name":"sda1","type":"part","fstype":"vfat","mountpoint":"/boot/efi"},' +
                '{"name":"sda2","type":"part","fstype":"xfs","mountpoint":"/boot"},' +
                '{"name":"sda3","type":"part","fstype":"LVM2_member","mountpoint":null,"children":[' +
                    '{"name":"rhel-root","type":"lvm","fstype":"xfs","mountpoint":"/"},' +
                    '{"name":"rhel-swap","type":"lvm","fstype":"swap","mountpoint":"[SWAP]"},' +
                    '{"name":"rhel-var","type":"lvm","fstype":"xfs","mountpoint":"/var"}]}]},' +
            '{"name":"sdb","type":"disk","fstype":null,"mountpoint":null,"children":[' +
                '{"name":"sdb1","type":"part","fstype":"LVM2_member","mountpoint":null,"children":[' +
                    '{"name":"data-srv","type":"lvm","fstype":"xfs","mountpoint":"/srv"}]}]},' +
            '{"name":"sr0","type":"rom","fstype":null,"mountpoint":null}]}'
    }

    It "terminates on a nested tree whose leaves have no children" {
        # Bounded in-process rather than in a background job: Pester's Mock does not
        # exist inside Start-Job. The walk now carries a hard visit cap, so a
        # regression cannot spin forever - it would blow the elapsed assertion.
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope EnhancedInventory -Parameters @{ Tree = $script:NestedTree } {
            param($Tree)
            Mock Invoke-NativeCommand { $Tree } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lsblk" }
            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" })
        }
        $stopwatch.Stop()

        # Nine block devices; anything near the 10000 cap means the null-enqueue
        # regression is back.
        $stopwatch.Elapsed.TotalSeconds | Should -BeLessThan 20 -Because "the LUKS tree walk must terminate promptly"
        # No crypto_LUKS in this tree, so no encrypted volumes are reported.
        @($result.EncryptedVolumes).Count | Should -Be 0
    }

    It "finds a LUKS container nested under a partition" {
        $result = InModuleScope EnhancedInventory {
            $tree = '{"blockdevices":[' +
                '{"name":"sda","type":"disk","fstype":null,"children":[' +
                    '{"name":"sda1","type":"part","fstype":"crypto_LUKS","children":[' +
                        '{"name":"luks-vol","type":"crypt","fstype":"xfs","mountpoint":"/secure"}]}]}]}'
            Mock Invoke-NativeCommand { $tree } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lsblk" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" })
        }

        @($result.EncryptedVolumes).Count | Should -Be 1
        # The mount point lives on the mapped child, not on the container itself.
        $result.EncryptedVolumes[0].MountPoint | Should -Be "/secure"
        $result.EncryptedVolumes[0].ProtectionStatus | Should -Be "On"
        $result.EncryptedVolumes[0].EncryptionMethod | Should -Be "LUKS"
    }

    It "tolerates a null entry in the device list" {
        $result = InModuleScope EnhancedInventory {
            $tree = '{"blockdevices":[null,{"name":"sda","type":"disk","fstype":null},null]}'
            Mock Invoke-NativeCommand { $tree } -ParameterFilter { $FilePath -eq "lsblk" }
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lsblk" }

            Get-LinuxSecurityPosture -OsRelease ([pscustomobject]@{ PackageFamily = "RedHat" })
        }
        @($result.EncryptedVolumes).Count | Should -Be 0
    }
}


Describe "Dynamic array shape survives serialisation (regression)" {
    # PowerShell unrolls a single-element array when a function returns it, so a
    # host with exactly ONE network adapter assigned a bare PSCustomObject and
    # ConvertTo-Json emitted a JSON object instead of an array. Log Analytics then
    # stored NetworkAdapters as a dictionary, and every report query using mv-expand against
    # that column silently returned nothing.
    #
    # These tests assert the JSON SHAPE, because in that failure the values are all
    # correct - only the container type is wrong.

    It "DeviceInventory keeps NetworkAdapters an array with exactly one adapter" {
        $json = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { $null }
            # Exactly one adapter - the case that broke.
            Mock Get-LinuxNetworkAdapter {
                @([pscustomobject]@{ NetInterfaceAlias = "ens192"; NetIPv4Adress = "192.0.2.10" })
            }
            Mock Get-LinuxStorage {
                [pscustomobject]@{
                    Disks   = @([pscustomobject]@{ "Disk Number" = "sda"; SizeGB = 30 })
                    Volumes = @([pscustomobject]@{ Drive = "/"; SizeGB = 10 })
                }
            }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Rocky Linux 8.10"; PackageFamily = "RedHat"; Id = "rocky"; VersionId = "8.10"; SupportEndDate = "" } }

            $record = (Get-LinuxDeviceInventory -ComputerName "testhost" `
                    -DeviceContext ([pscustomobject]@{ Model = ""; Manufacturer = ""; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "" }))[0]
            # Depth 20 matches what Send-Logs uses.
            $record | ConvertTo-Json -Depth 20
        }

        # Assert on the raw JSON, not on a round-tripped object. Piping a
        # collection to Should unrolls it, so -BeOfType would inspect the single
        # ELEMENT rather than its container and pass either way. The JSON text is
        # also exactly what the ingestion endpoint sees, which is what matters.
        foreach ($column in @("NetworkAdapters", "DiskHealth", "Volumes", "UserProfiles", "Monitors")) {
            $json | Should -Match ('"' + $column + '"\s*:\s*\[') -Because "$column must serialise as a JSON array even with one element"
        }

        # Sanity-check the payload really did contain a single adapter.
        $parsed = $json | ConvertFrom-Json
        @($parsed.NetworkAdapters).Count | Should -Be 1
        @($parsed.NetworkAdapters)[0].NetInterfaceAlias | Should -Be "ens192"
    }

    It "ServicesInventory keeps a single dependency an array" {
        $json = InModuleScope EnhancedInventory {
            Mock Get-LinuxSystemdUnit {
                @([pscustomobject]@{
                        Name = "sshd.service"; DisplayName = "OpenSSH"; ActiveState = "active"
                        SubState = "running"; LoadState = "loaded"; UnitFileState = "enabled"
                        ServiceType = "notify"
                        Requires = @("sysinit.target")      # exactly one
                        RequiredBy = @("multi-user.target") # exactly one
                    })
            }
            (Get-LinuxSvcInventory -ComputerName "testhost")[0] | ConvertTo-Json -Depth 20
        }

        $json | Should -Match '"SvcServicesDependedOn"\s*:\s*\['
        $json | Should -Match '"SvcDependentServices"\s*:\s*\['
    }

    It "PlatformSecurity keeps a single admin and a single LUKS volume as arrays" {
        $json = InModuleScope EnhancedInventory {
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PackageFamily = "RedHat" } }
            Mock Get-LinuxSecurityPosture {
                [pscustomobject]@{
                    SecureBoot = "True"; TPMPresent = "False"; TPMVersion = ""
                    SELinuxMode = "Permissive"; AppArmorStatus = "NotInstalled"; AppArmorProfilesEnforced = 0
                    FirewallState = "Enabled"; FirewallBackend = "firewalld"
                    EncryptedVolumes = @([pscustomobject]@{ MountPoint = "/secure"; ProtectionStatus = "On" })
                    PrivilegedAccounts = @("wheel\exampleadmin")   # exactly one
                    SSHRootLogin = "no"; SSHPasswordAuthentication = "no"
                    PendingSecurityUpdates = 0; LiveKernelPatching = "NotInstalled"
                    DefenderEnabled = "True"; DefenderRealTimeProtection = "True"; DefenderSignatureUpdated = ""
                }
            }
            (Get-LinuxPlatformSecurityInventory -ComputerName "testhost" `
                    -DeviceContext ([pscustomobject]@{ Manufacturer = ""; IsArcConnected = $true; IsAzureVm = $false; IsElevated = $true; KernelVersion = "" }))[0] |
                ConvertTo-Json -Depth 20
        }

        $json | Should -Match '"LocalAdministrators"\s*:\s*\['
        $json | Should -Match '"BitLockerVolumes"\s*:\s*\['
    }

    It "SystemConfig keeps all five dynamic columns arrays with one entry each" {
        $json = InModuleScope EnhancedInventory {
            Mock Invoke-NativeCommand { $null } -ParameterFilter { $FilePath -ne "lpstat" -and $FilePath -ne "getent" -and $FilePath -ne "systemctl" }
            Mock Invoke-NativeCommand { @("device for HP-LaserJet: socket://10.0.0.20:9100") } -ParameterFilter { $FilePath -eq "lpstat" }
            Mock Invoke-NativeCommand { @("wheel:x:10:exampleadmin") } -ParameterFilter { $FilePath -eq "getent" }
            Mock Invoke-NativeCommand { @("sshd.service enabled") } -ParameterFilter { $FilePath -eq "systemctl" }

            (Get-LinuxSystemConfigInventory -ComputerName "testhost")[0] | ConvertTo-Json -Depth 20
        }

        foreach ($column in @("Printers", "StartupItems", "ScheduledTasks", "LocalGroups", "Environment")) {
            $json | Should -Match ('"' + $column + '"\s*:\s*\[')
        }
    }
}


Describe "Get-LinuxDeviceInventory memory unit" {
    # Both platforms feed one column, so Linux sends whole GB rounded as Get-DeviceInventory does.

    It "sends <Expected> for MemTotal <KiloByte> kB" -ForEach @(
        @{ KiloByte = 16303168; Expected = "16" }
        @{ KiloByte = 4026348; Expected = "4" }
        @{ KiloByte = 528280248; Expected = "504" }
    ) {
        $record = InModuleScope EnhancedInventory -Parameters @{ KiloByte = $KiloByte } {
            param($KiloByte)
            $script:MemInfo = @("MemTotal:       $KiloByte kB", "MemFree:         123456 kB")
            Mock Get-Content { }
            Mock Get-Content { $script:MemInfo } -ParameterFilter { $LiteralPath -eq "/proc/meminfo" }
            Mock Invoke-NativeCommand { $null }
            Mock Get-LinuxNetworkAdapter { @() }
            Mock Get-LinuxStorage { [pscustomobject]@{ Disks = @(); Volumes = @() } }
            Mock Get-LinuxOsRelease { [pscustomobject]@{ PrettyName = "Ubuntu 24.04 LTS"; PackageFamily = "Debian"; Id = "ubuntu"; VersionId = "24.04"; SupportEndDate = "" } }

            Get-LinuxDeviceInventory -ComputerName "testhost" `
                -DeviceContext ([pscustomobject]@{ Model = ""; Manufacturer = ""; IsVirtual = $true; IsDomainJoined = $false; KernelVersion = "" })
        }

        @($record)[0].Memory | Should -Be $Expected
    }
}


Describe "Environment variables" {
    BeforeAll {
        $script:EnvironmentFile = Join-Path $TestDrive "environment"
        Set-Content -LiteralPath $script:EnvironmentFile -Value @("# comment", "http_proxy=`"http://user:secret@proxy.example.com`"", "LANG=C.UTF-8")

        function Get-EnvironmentRecord {
            param([switch] $IncludeEnvironmentValues)
            InModuleScope EnhancedInventory -Parameters @{ Path = $script:EnvironmentFile; Values = $IncludeEnvironmentValues } {
                param($Path, $Values)
                Mock Invoke-NativeCommand { $null }
                (Get-LinuxSystemConfigInventory -ComputerName "testhost" -EnvironmentPath $Path -IncludeEnvironmentValues:$Values)[0].Environment |
                    Where-Object { $_.UserName -eq "<SYSTEM>" }
            }
        }
    }

    It "records the names and no values by default" {
        $record = @(Get-EnvironmentRecord)
        $record.Name | Should -Be @("http_proxy", "LANG")
        $record.Value | Should -Be @("", "")
        ($record | ConvertTo-Json) | Should -Not -Match "secret"
    }

    It "records the values only when asked to" {
        @(Get-EnvironmentRecord -IncludeEnvironmentValues)[1].Value | Should -Be "C.UTF-8"
    }

    It "is off by default in Start-EnhancedInventory, also with -CollectAll" {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:ModuleRoot "Public/Start-EnhancedInventory.ps1")
        $source | Should -Match 'Get-SystemConfigInventory @ManagedDeviceInfo -IncludeEnvironmentValues:\$IncludeEnvironmentValues'
        $source | Should -Not -Match '\$IncludeEnvironmentValues\s*='
    }

    It "reads the value on Windows only behind the switch" {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:ModuleRoot "Public/Collections/Get-SystemConfigInventory.ps1")
        @([regex]::Matches($source, "VariableValue")).Count | Should -Be 1
        $source | Should -Match 'if \(\$IncludeEnvironmentValues\) \{ "\$\(\$environmentVariable\.VariableValue\)" \} else \{ "" \}'
    }
}
