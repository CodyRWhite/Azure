#Requires -Module @{ ModuleName = "Pester"; ModuleVersion = "5.0.0" }
<#
    Pester v5 tests for the EnhancedInventory log file: path, name, encoding, header
    and pruning. Every file is written below $TestDrive.

    Windows resolves the roaming folder from the user token, not from $env:APPDATA, so
    the tests redirect it through the parameters of Get-LogFilePath.
#>

BeforeAll {
    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:ModuleRoot "EnhancedInventory.psd1") -Force -ErrorAction Stop
    $script:OriginalAppData = $env:APPDATA
    $script:NamePattern = "enhancedinventory_\d{8}_\d{6}_$PID\.log$"
}

AfterAll {
    $env:APPDATA = $script:OriginalAppData
    Remove-Module EnhancedInventory -Force -ErrorAction SilentlyContinue
}

Describe "Get-LogFilePath" {
    BeforeEach {
        InModuleScope EnhancedInventory { $script:SavedIsWindows = $script:EnhancedInventoryIsWindows }
        $script:SavedHome = $env:HOME
    }
    AfterEach {
        InModuleScope EnhancedInventory { $script:EnhancedInventoryIsWindows = $script:SavedIsWindows }
        $env:HOME = $script:SavedHome
        $env:APPDATA = $script:OriginalAppData
    }

    It "uses the application data folder directly, with one file name per run" {
        $path = InModuleScope EnhancedInventory -Parameters @{ Root = "$TestDrive" } {
            param($Root)
            $script:EnhancedInventoryIsWindows = $true
            Get-LogFilePath -ApplicationData $Root
        }
        Split-Path -Path $path -Parent | Should -Be ([System.IO.Path]::Combine("$TestDrive", "YourCompany", "EnhancedInventory"))
        Split-Path -Path $path -Leaf | Should -Match "^$($script:NamePattern)"
    }

    It "falls back to `$env:APPDATA when the folder lookup is empty" {
        $env:APPDATA = Join-Path "$TestDrive" "redirected"
        $path = InModuleScope EnhancedInventory {
            $script:EnhancedInventoryIsWindows = $true
            Get-LogFilePath -ApplicationData ""
        }
        $path | Should -BeLike "$($env:APPDATA)*"
    }

    It "returns nothing when neither folder is known, and Write-Log still works" {
        $env:APPDATA = $null
        $path = InModuleScope EnhancedInventory {
            $script:EnhancedInventoryIsWindows = $true
            Get-LogFilePath -ApplicationData ""
        }
        $path | Should -BeNullOrEmpty

        {
            InModuleScope EnhancedInventory {
                $saved = $script:EnhancedInventoryLogFile
                try { $script:EnhancedInventoryLogFile = $null; Write-Log -Message "no file" -ErrorAction Stop }
                finally { $script:EnhancedInventoryLogFile = $saved }
            }
        } | Should -Not -Throw
    }

    It "keeps the Linux roots with the same file naming" {
        $env:HOME = "/home/exampleuser"
        $path = InModuleScope EnhancedInventory {
            $script:EnhancedInventoryIsWindows = $false
            Get-LogFilePath
        }
        $expected = if ([System.Environment]::UserName -eq "root") { "^/var/log/yourcompany/enhancedinventory[\\/]" }
        else { "^/home/exampleuser[\\/]\.local/state/yourcompany/enhancedinventory[\\/]" }
        $path | Should -Match ($expected + $script:NamePattern)

        $env:HOME = $null
        $path = InModuleScope EnhancedInventory {
            $script:EnhancedInventoryIsWindows = $false
            Get-LogFilePath
        }
        $path | Should -Match ("^/var/log/yourcompany/enhancedinventory[\\/]" + $script:NamePattern)
    }

    It "the module sets a run log path on import" {
        $path = InModuleScope EnhancedInventory { $script:EnhancedInventoryLogFile }
        $path | Should -Match $script:NamePattern
    }
}

Describe "Write-Log" {
    BeforeAll {
        $script:LogFile = Join-Path "$TestDrive" "write/enhancedinventory_20240115_083000_1.log"
        InModuleScope EnhancedInventory -Parameters @{ LogFile = $script:LogFile } {
            param($LogFile)
            Write-Log -Message "first`r`nsecond`nthird" -Component "Test" -LogFile $LogFile
            Write-Log -Message "after" -Severity Warning -Component "Test" -LogFile $LogFile -WarningAction SilentlyContinue
        }
        $script:Lines = @(Get-Content -LiteralPath $script:LogFile)
    }

    It "starts the file with the run header, once" {
        $script:Lines.Count | Should -Be 5
        $version = (Import-PowerShellDataFile -Path (Join-Path $script:ModuleRoot "EnhancedInventory.psd1")).ModuleVersion
        $script:Lines[0] | Should -Match ([regex]::Escape("Enhanced Inventory $version"))
        $script:Lines[1] | Should -Match "User: .+; Machine: .+; OS: .+"
        $script:Lines[2] | Should -Match ([regex]::Escape("PID: $PID; PowerShell: $($PSVersionTable.PSVersion)"))
        $script:Lines[2] | Should -Match ([regex]::Escape("Log: $($script:LogFile)"))
    }

    It "writes CMTrace entries and flattens line breaks" {
        foreach ($line in $script:Lines) {
            $line | Should -Match '^<!\[LOG\[.*\]LOG\]!><time="[^"]+" date="\d{2}-\d{2}-\d{4}" component="Test" context="[^"]*" type="[123]" thread="\d+" file="">$'
        }
        $script:Lines[3] | Should -Match ([regex]::Escape("[LOG[first | second | third]LOG]"))
        $script:Lines[4] | Should -Match 'type="2"'
    }

    It "writes UTF-8 without a BOM" {
        $bytes = [System.IO.File]::ReadAllBytes($script:LogFile)
        $bytes[0] | Should -Be 0x3C   # "<", not 0xEF
    }

    It "writes UTF-8 without a BOM in Windows PowerShell 5.1" -Skip:(-not (Get-Command -Name "powershell.exe" -ErrorAction SilentlyContinue)) {
        $file = Join-Path "$TestDrive" "desktop.log"
        $script51 = Join-Path "$TestDrive" "desktop.ps1"
        $source = Join-Path $script:ModuleRoot "Private/Core/Write-Log.ps1"
        Set-Content -LiteralPath $script51 -Value ". '$source'; Write-Log -Message ('caf' + [char]0xE9) -Component 'Test' -LogFile '$file'"
        $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script51

        $bytes = [System.IO.File]::ReadAllBytes($file)
        $bytes[0] | Should -Be 0x3C
        [System.Text.Encoding]::UTF8.GetString($bytes) | Should -Match ("caf" + [char]0xE9)
    }
}

Describe "Remove-ExpiredLog" {
    BeforeEach {
        $script:LogDirectory = Join-Path "$TestDrive" ([guid]::NewGuid().ToString("N"))
        $null = New-Item -Path $script:LogDirectory -ItemType Directory
        function New-TestLog {
            param([string]$Name, [double]$AgeDays)
            $file = Join-Path $script:LogDirectory $Name
            Set-Content -LiteralPath $file -Value "x"
            (Get-Item -LiteralPath $file).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-$AgeDays)
        }
    }

    It "keeps the 30 newest files" {
        1..35 | ForEach-Object { New-TestLog -Name ("enhancedinventory_{0:D2}.log" -f $_) -AgeDays ($_ / 100) }
        InModuleScope EnhancedInventory -Parameters @{ Directory = $script:LogDirectory } { param($Directory) Remove-ExpiredLog -Directory $Directory }

        $left = @(Get-ChildItem -LiteralPath $script:LogDirectory)
        $left.Count | Should -Be 30
        $left.Name | Should -Contain "enhancedinventory_01.log"
        $left.Name | Should -Not -Contain "enhancedinventory_31.log"
    }

    It "deletes files older than 30 days and leaves other files alone" {
        New-TestLog -Name "enhancedinventory_new.log" -AgeDays 29
        New-TestLog -Name "enhancedinventory_old.log" -AgeDays 31
        New-TestLog -Name "other.log" -AgeDays 400
        New-TestLog -Name "enhancedinventory_old.txt" -AgeDays 400
        InModuleScope EnhancedInventory -Parameters @{ Directory = $script:LogDirectory } { param($Directory) Remove-ExpiredLog -Directory $Directory }

        (Get-ChildItem -LiteralPath $script:LogDirectory).Name | Sort-Object |
            Should -Be @("enhancedinventory_new.log", "enhancedinventory_old.txt", "other.log")
    }

    It "skips a locked file and still deletes the others" -Skip:($IsLinux -or $IsMacOS) {
        New-TestLog -Name "enhancedinventory_a.log" -AgeDays 40
        New-TestLog -Name "enhancedinventory_b.log" -AgeDays 41
        $lock = [System.IO.File]::Open((Join-Path $script:LogDirectory "enhancedinventory_a.log"), "Open", "Read", "None")
        try {
            {
                InModuleScope EnhancedInventory -Parameters @{ Directory = $script:LogDirectory } { param($Directory) Remove-ExpiredLog -Directory $Directory -ErrorAction Stop }
            } | Should -Not -Throw
        }
        finally { $lock.Dispose() }
        (Get-ChildItem -LiteralPath $script:LogDirectory).Name | Should -Be "enhancedinventory_a.log"
    }

    It "ignores a missing or empty folder" {
        {
            InModuleScope EnhancedInventory {
                Remove-ExpiredLog -Directory "" -ErrorAction Stop
                Remove-ExpiredLog -Directory "/nonexistent/enhancedinventory" -ErrorAction Stop
            }
        } | Should -Not -Throw
    }
}
