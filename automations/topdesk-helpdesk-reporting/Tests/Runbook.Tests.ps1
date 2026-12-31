<#
.SYNOPSIS
    Pester tests for Runbooks/Publish-HelpdeskReports.ps1, the generated file that Azure runs.

.DESCRIPTION
    The first test builds the runbook again and compares. The others start the real file with
    functions in place of the Azure commands and the web requests, so nothing is contacted. They
    record each request, which shows what a run would have written. All data is made up.
#>

BeforeAll {
    $script:root = Split-Path -Parent $PSScriptRoot
    $script:runbook = Join-Path $script:root "Runbooks/Publish-HelpdeskReports.ps1"

    $global:HelpdeskFake = @{}
    function global:Get-AutomationVariable {
        param($Name)
        if ($Name -ne "HelpdeskReporting-Config") { throw "Variable $Name not found." }
        return $global:HelpdeskFake.Settings
    }
    function global:Connect-AzAccount { param([switch]$Identity, $AccountId) $global:HelpdeskFake.SignIn = @{ Identity = [bool]$Identity; AccountId = $AccountId } }
    # An identity that has no role on the subscription signs in without one.
    function global:Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = "ignatius.brookmyre@example.com" }; Subscription = $null } }
    function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = (ConvertTo-SecureString "made-up" -AsPlainText -Force); ExpiresOn = [datetimeoffset]::Now.AddHours(1) } }

    # Key Vault, Graph and the mail service.
    function global:Invoke-RestMethod {
        param($Uri, $Method = "GET", $Headers, $Body, $ContentType)
        $global:HelpdeskFake.Requests.Add("$Method $Uri")
        switch -Regex ("$Method $Uri") {
            '^Get https://vault\.vault\.azure\.net/' { return [pscustomobject]@{ value = "ignatius.brookmyre" } }
            '/sites/tenant\.example\.com:/'          { return [pscustomobject]@{ id = "site"; displayName = "Reports" } }
            '/sites/site/drives$'                    { return [pscustomobject]@{ value = @([pscustomobject]@{ id = "drive"; name = "Documents"; driveType = "documentLibrary" }) } }
            '^PUT .*/drives/drive/root:/'            { $global:HelpdeskFake.Files[$Uri] = [System.Text.Encoding]::UTF8.GetString($Body); return [pscustomobject]@{ webUrl = "https://tenant.example.com/file" } }
            '^GET .*/drives/drive/root:/'            { throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Not found", [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)) }
            '^Post https://mail\.example\.com/'      { return [pscustomobject]@{ id = "operation"; status = "Running" } }
        }
        throw "unexpected request: $Method $Uri"
    }

    # TOPdesk.
    function global:Invoke-WebRequest {
        param($Uri, $Headers, $Method)
        $rows = if ($Uri -match '/tas/api/persons') { @() }
                elseif ($Uri -match 'creation_date_start=(?<from>[\d-]+)&creation_date_end=(?<to>[\d-]+)') {
                    $from = $Matches.from; $to = $Matches.to
                    @($global:HelpdeskFake.Tickets | Where-Object { $_.creationDate.Substring(0, 10) -ge $from -and $_.creationDate.Substring(0, 10) -le $to })
                }
                else { $global:HelpdeskFake.Tickets }
        [pscustomobject]@{ StatusCode = 200; Content = (ConvertTo-Json -InputObject @($rows) -Depth 5) }
    }

    function New-Incident {
        param([string]$Id, [string]$Day)
        [ordered]@{
            id = $Id; number = $Id; creationDate = "${Day}T09:00:00Z"; completedDate = "${Day}T11:00:00Z"; closedDate = "${Day}T12:00:00Z"
            responseDate = "${Day}T09:10:00Z"; targetDate = "${Day}T17:00:00Z"
            caller = @{ dynamicName = "Barnaby Thistlewood" }; callerBranch = @{ name = "Site A" }; category = @{ name = "Hardware" }; subcategory = @{ name = "Laptop" }
            callType = @{ name = "Incident" }; entryType = @{ name = "Email" }; priority = @{ name = "P3" }; operator = @{ name = "Zelda Quimby" }
            operatorGroup = $null; closureCode = $null; status = "firstLine"; processingStatus = $null; onHold = $false; onHoldDuration = 0
            feedbackRating = $null; timeSpent = 5; escalationStatus = $null; majorCall = $false; briefDescription = "Made up"
        }
    }

    function Start-Runbook {
        param([hashtable]$Parameters = @{}, [hashtable]$Settings = @{}, [string[]]$Days = @("2026-01-10", "2026-02-10", "2026-03-10"))
        $config = Get-Content (Join-Path $script:root "Source/HelpdeskReporting/config/HelpdeskReporting.settings.example.json") -Raw | ConvertFrom-Json
        $values = @{
            TopDeskHost = "helpdesk.example.com"; KeyVaultName = "vault"; SiteHostName = "tenant.example.com"; SitePath = "/sites/reports"
            HistoryStartsOn = "2026-01-01"; OrganizationName = "Example IT"
            NotifyTo = @("hortensia.vellacott@example.com"); NotifyFrom = "reports@example.com"; AcsEndpoint = "https://mail.example.com"
        }
        foreach ($key in $Settings.Keys) { $values[$key] = $Settings[$key] }
        foreach ($key in $values.Keys) { $config.$key = $values[$key] }
        $global:HelpdeskFake.Settings = $config | ConvertTo-Json -Depth 5
        $global:HelpdeskFake.Requests = [System.Collections.Generic.List[string]]::new()
        $global:HelpdeskFake.Files = @{}
        $number = 0
        $global:HelpdeskFake.Tickets = @($Days | ForEach-Object { $number++; New-Incident -Id "T$number" -Day $_ })
        if (-not $Parameters.ContainsKey("ReferenceDate")) { $Parameters.ReferenceDate = "2026-04-01" }
        return (& $script:runbook @Parameters *>&1 | Out-String -Width 300)
    }
    function Get-Write { @($global:HelpdeskFake.Requests | Where-Object { $_ -notmatch '^get ' }) }
}

AfterAll {
    foreach ($name in "Get-AutomationVariable", "Connect-AzAccount", "Get-AzContext", "Get-AzAccessToken", "Invoke-RestMethod", "Invoke-WebRequest") {
        Remove-Item "function:global:$name" -ErrorAction SilentlyContinue
    }
    Remove-Variable -Name HelpdeskFake -Scope Global -ErrorAction SilentlyContinue
}

Describe "Built runbook" {
    It "is what Build-Runbook.ps1 makes of the module" {
        $built = Join-Path $TestDrive "runbook.ps1"
        $null = & (Join-Path $script:root "Source/HelpdeskReporting/tools/Build-Runbook.ps1") -OutputPath $built
        # Line endings aside: git may change them on Windows.
        $committed = [System.IO.File]::ReadAllText($script:runbook) -replace "`r`n", "`n"
        $committed -ceq [System.IO.File]::ReadAllText($built) | Should -BeTrue -Because "the committed runbook must be built again after a change to the module"
    }

    It "holds no settings" {
        [System.IO.File]::ReadAllText($script:runbook) | Should -Not -Match 'EmbeddedSettings|"TopDeskHost"\s*:'
    }
}

Describe "Starting the runbook" {
    It "publishes nothing and sends nothing on a plain start" {
        $output = Start-Runbook
        Get-Write | Should -HaveCount 0
        @($global:HelpdeskFake.Requests | Where-Object { $_ -match "graph\.microsoft\.com" }) | Should -HaveCount 0
        $output | Should -Match "March 2026"
        $output | Should -Match "Dry run finished.*Nothing was published and no mail was sent"
        $output | Should -Not -Match "Published \d"
    }

    It "stays a dry run when WhatIfMode is '<Value>'" -ForEach @(@{ Value = "flase" }, @{ Value = "" }, @{ Value = "True" }) {
        $null = Start-Runbook @{ WhatIfMode = $Value }
        Get-Write | Should -HaveCount 0
    }

    It "publishes and sends the mail when WhatIfMode is false" {
        $output = Start-Runbook @{ WhatIfMode = $false }
        # Three reports, a year page and the home page, twice; two stylesheets and the facts store.
        $global:HelpdeskFake.Files.Count | Should -Be 13
        $output | Should -Match "Published 13 files, 3 periods"
        $output | Should -Match "Notice sent to 1 recipient"
        @($global:HelpdeskFake.Requests | Where-Object { $_ -match "emails:send" }) | Should -HaveCount 1
    }

    It "sends no mail with SkipNotify" {
        $null = Start-Runbook @{ WhatIfMode = "false"; SkipNotify = "true" }
        $global:HelpdeskFake.Files.Count | Should -Be 13
        @($global:HelpdeskFake.Requests | Where-Object { $_ -match "emails:send" }) | Should -HaveCount 0
    }

    It "names the periods without tickets and goes on" {
        $output = Start-Runbook @{ WhatIfMode = "false"; ReferenceDate = "2026-04-02" }
        $output | Should -Match "Skipped, no tickets in the period: .*April 2026 to date"
        $output | Should -Match "Published \d+ files"
    }

    It "does not say Published when there was nothing to publish" {
        $output = Start-Runbook @{ WhatIfMode = "false" } -Days @("2020-01-10")
        Get-Write | Should -HaveCount 0
        $output | Should -Match "Nothing new to publish"
        $output | Should -Not -Match "Published \d"
    }

    It "backfills every period since the first day with tickets" {
        $output = Start-Runbook @{ WhatIfMode = "true"; Backfill = "true" }
        foreach ($month in "January 2026", "February 2026", "March 2026") { $output | Should -Match "Monthly\s+$month" }
        Get-Write | Should -HaveCount 0
    }

    It "signs in as the identity of the account, or as the one in the settings" {
        $null = Start-Runbook
        $global:HelpdeskFake.SignIn.Identity | Should -BeTrue
        $global:HelpdeskFake.SignIn.AccountId | Should -BeNullOrEmpty
        $null = Start-Runbook -Settings @{ ManagedIdentityClientId = "my-client-id" }
        $global:HelpdeskFake.SignIn.AccountId | Should -Be "my-client-id"
    }

    It "keeps every name out of the pages and the job output unless names are on" {
        $names = "(?i)zelda|quimby|barnaby|thistlewood|hortensia|vellacott|ignatius|brookmyre"
        $output = Start-Runbook @{ WhatIfMode = "false" }
        $output | Should -Not -Match $names
        $global:HelpdeskFake.Files.Values -join "`n" | Should -Not -Match $names
        $null = Start-Runbook @{ WhatIfMode = "false" } -Settings @{ ShowPersonNames = $true }
        $global:HelpdeskFake.Files.Values -join "`n" | Should -Match "Zelda Quimby"
    }

    It "contacts nothing while the settings are <Case>" -ForEach @(
        @{ Case = "not filled in"; Settings = @{ SitePath = "/sites/your-reporting-site" }; Message = "*SitePath still holds a placeholder*" }
        @{ Case = "not valid"; Settings = @{ HistoryStartsOn = "1 May 2024" }; Message = "*HistoryStartsOn must be a date*" }
    ) {
        { Start-Runbook -Settings $Settings } | Should -Throw $Message
        $global:HelpdeskFake.Requests | Should -HaveCount 0
    }
}
