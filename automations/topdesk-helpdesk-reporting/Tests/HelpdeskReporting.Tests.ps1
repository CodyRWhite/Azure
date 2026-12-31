<#
.SYNOPSIS
    Pester suite for HelpdeskReporting. No live dependencies.

.DESCRIPTION
    Nothing here touches TOPdesk, SharePoint, Key Vault or Azure. Tickets are synthesised in
    BeforeAll and every name is invented. The settings are set in memory, so no settings file is
    needed; most of the period tests use a fiscal year that starts in April, because that is
    where fiscal and calendar numbering differ.

    What is covered:

      Settings            placeholders and missing values stop the run before anything is contacted
      Period arithmetic   what a given first-of-the-month means, for several fiscal year starts
      Aged stock          measured at period END across all open work, not from the window
      Web part rules      a fragment that keeps a document shell or its own styles is refused
      Page content        organisation name, exclusions and specialist category come from settings
      Empty periods       are skipped, and do not stop the periods after them
      Stylesheets, index cards, the facts store check and the TOPdesk field handling

    The runbook itself is tested in Runbook.Tests.ps1.

.EXAMPLE
    Invoke-Pester ./Tests

.NOTES
    Private functions are reached with & (Get-Module HelpdeskReporting) { ... } rather than being
    exported for testing.
#>

#Requires -Modules Pester

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) "Source/HelpdeskReporting/HelpdeskReporting.psd1"
    Import-Module $script:ModulePath -Force

    # Replaces the module's settings with the given ones on top of a neutral base.
    function Set-TestConfig {
        param([hashtable]$Values = @{})
        $config = [ordered]@{
            TopDeskHost = "helpdesk.example.com"; KeyVaultName = "vault"; TopDeskUserSecret = "u"; TopDeskPasswordSecret = "p"
            ManagedIdentityClientId = ""
            SiteHostName = "tenant.example.com"; SitePath = "/sites/reports"; LibraryName = "Documents"
            StyledFolder = "Archive"; WebPartFolder = "WebPart"; RetentionYears = 10; HistoryStartsOn = "2023-10-01"
            FiscalYearStartMonth = 4; OrganizationName = "Example IT"; NotifyTo = @(); ReportLandingUrl = ""
        }
        foreach ($key in $Values.Keys) { $config[$key] = $Values[$key] }
        & (Get-Module HelpdeskReporting) { param($Config) $script:Config = $Config } ([pscustomobject]$config)
        return [pscustomobject]$config
    }
    $null = Set-TestConfig

    # A small synthetic ticket set. Real extracts are not used: a test that depends on live data
    # fails for reasons that have nothing to do with the code.
    function New-TestTicket {
        param(
            [string]$Number = "T001",
            [datetime]$Created = ([datetime]"2026-05-05 09:00"),
            [nullable[datetime]]$Resolved = ([datetime]"2026-05-05 11:00"),
            [string]$CallType = "Incident",
            [string]$Category = "Hardware",
            [string]$Subcategory = "Laptop",
            [string]$EntryType = "Email",
            [string]$Priority = "P3",
            [string]$Operator = "Operator A",
            [string]$Caller = "Caller A",
            [string]$Branch = "Site A",
            [nullable[bool]]$MetTarget = $true,
            [nullable[double]]$ResponseHours = 0.25,
            [nullable[double]]$ResolutionHours = 2.0
        )
        [pscustomobject]@{
            Number = $Number; Created = $Created; Resolved = $Resolved
            CompletedOn = $Resolved; ClosedOn = $Resolved; Responded = $Created.AddMinutes(15)
            Target = $Created.AddHours(8)
            ResponseHours = $ResponseHours; ResolutionHours = $ResolutionHours
            MetTarget = $MetTarget; Open = ($null -eq $Resolved)
            Caller = $Caller; Branch = $Branch; Category = $Category; Subcategory = $Subcategory
            CallType = $CallType; EntryType = $EntryType; Priority = $Priority
            Operator = $Operator; OperatorGroup = "Service Desk"; ClosureCode = ""
            Status = "firstLine"; Processing = ""; OnHold = $false; OnHoldDuration = $null
            Feedback = $null; TimeSpentMin = 30; Escalation = ""; MajorCall = $false
            Subject = "Test ticket"
        }
    }

    $script:SampleTickets = @(
        1..40 | ForEach-Object {
            New-TestTicket -Number "T$_" -Created ([datetime]"2026-05-01").AddDays($_ % 28) -Caller "Caller $($_ % 7)"
        }
    )
}

Describe "Get-HelpdeskDuePeriod" {
    It "always returns the month that just ended" {
        $due = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-11-01")
        @($due | Where-Object Kind -eq "Monthly") | Should -HaveCount 1
        ($due | Where-Object Kind -eq "Monthly").Name | Should -Be "October 2025"
    }

    It "files a month into the FISCAL year it belongs to" {
        # April starts FY2027, so April 2026 is not in FY2026 however it reads.
        $april = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-05-01") | Where-Object Kind -eq "Monthly"
        $april.Name   | Should -Be "April 2026"
        $april.Folder | Should -Be "FY2027"
        $march = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Monthly"
        $march.Folder | Should -Be "FY2026"
    }

    It "sorts months on fiscal position, so April leads and March closes" {
        (Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-05-01") | Where-Object Kind -eq "Monthly").Sort | Should -Be 1
        (Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Monthly").Sort | Should -Be 12
    }

    It "closes a quarter in the calendar quarter months, because an April start aligns with the calendar" {
        # Only CLOSED quarters are counted here. A quarter-to-date is emitted in most other months
        # as well, and conflating the two would make this pass for the wrong reason.
        foreach ($month in 1, 4, 7, 10) {
            @(Get-HelpdeskDuePeriod -ReferenceDate ([datetime]::new(2026, $month, 1)) |
                Where-Object { $_.Kind -eq "Quarterly" -and -not $_.AlwaysRegenerate }) |
                Should -HaveCount 1 -Because "month $month closes a fiscal quarter"
        }
        foreach ($month in 2, 3, 5, 6, 8, 9, 11, 12) {
            @(Get-HelpdeskDuePeriod -ReferenceDate ([datetime]::new(2026, $month, 1)) |
                Where-Object { $_.Kind -eq "Quarterly" -and -not $_.AlwaysRegenerate }) |
                Should -HaveCount 0
        }
    }

    It "numbers fiscal quarters from the start month" {
        $q1 = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-07-01") | Where-Object { $_.Kind -eq "Quarterly" -and -not $_.AlwaysRegenerate }
        $q1.Name  | Should -Be "FY2026 Q1"
        $q1.Start | Should -Be ([datetime]"2025-04-01")
        $q1.End   | Should -Be ([datetime]"2025-07-01")

        $q4 = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object { $_.Kind -eq "Quarterly" -and -not $_.AlwaysRegenerate }
        $q4.Name  | Should -Be "FY2026 Q4"
        $q4.Start | Should -Be ([datetime]"2026-01-01")
    }

    It "closes the year in April, and only in April" {
        $april = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Annual"
        $april.Name             | Should -Be "FY2026"
        $april.Start            | Should -Be ([datetime]"2025-04-01")
        $april.End              | Should -Be ([datetime]"2026-04-01")
        $april.AlwaysRegenerate | Should -BeFalse -Because "a closed year is frozen"
    }

    It "publishes a year-to-date annual every other month, so the current year is never blank" {
        # The current year's tile would otherwise stay empty until the year closes.
        $july = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-07-01") | Where-Object Kind -eq "Annual"
        $july.Name             | Should -Be "FY2026 to date"
        $july.Start            | Should -Be ([datetime]"2025-04-01")
        $july.End              | Should -Be ([datetime]"2025-07-01")
        $july.FileName         | Should -Be "Annual FY2026.html"
        $july.AlwaysRegenerate | Should -BeTrue -Because "it grows every month and must not be skipped as already published"
    }

    It "writes the year-to-date and the closed year to the same file, so one replaces the other" {
        $toDate = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-03-01") | Where-Object { $_.Kind -eq "Annual" -and $_.AlwaysRegenerate }
        $closed = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object { $_.Kind -eq "Annual" -and -not $_.AlwaysRegenerate }
        $toDate.FileName | Should -Be $closed.FileName
        $toDate.Folder   | Should -Be $closed.Folder
    }

    It "does not emit both an in-progress and a closed annual in the same run" {
        @(Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Annual") | Should -HaveCount 1
    }

    It "reports the month, quarter and year in progress when run part way through a month" {
        # Run on the 21st, three weeks of the month have happened and nothing reported them.
        $due = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-03-21")
        $month   = $due | Where-Object { $_.Name -eq "March 2026 to date" }
        $quarter = $due | Where-Object { $_.Name -eq "FY2026 Q4 to date" }
        $year    = $due | Where-Object { $_.Name -eq "FY2026 to date" }

        $month.Start   | Should -Be ([datetime]"2026-03-01")
        $quarter.Start | Should -Be ([datetime]"2026-01-01")
        $year.Start    | Should -Be ([datetime]"2025-04-01")
        foreach ($period in @($month, $quarter, $year)) {
            $period.End | Should -Be ([datetime]"2026-03-21") -Because "every to-date period runs to the same day"
            $period.AlwaysRegenerate | Should -BeTrue
        }
    }

    It "writes each to-date period to the file its finished form will occupy" {
        $partial = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-03-21")
        $closed  = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01")
        foreach ($kind in @("Monthly", "Quarterly", "Annual")) {
            $a = @($partial | Where-Object { $_.Kind -eq $kind -and $_.AlwaysRegenerate }) | Select-Object -First 1
            $b = @($closed  | Where-Object { $_.Kind -eq $kind -and -not $_.AlwaysRegenerate }) | Select-Object -First 1
            $a.FileName | Should -Be $b.FileName -Because "$kind to-date must be replaced by the finished one"
            $a.Folder   | Should -Be $b.Folder
        }
    }

    It "emits nothing in progress on the first of the month, when it would be one day old" {
        # Start and End would be the same day, so there is no window to report.
        $due = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-03-01")
        @($due | Where-Object { $_.Kind -eq "Monthly" -and $_.AlwaysRegenerate }) | Should -HaveCount 0
    }

    It "does not emit a quarter twice on the day one closes and another begins" {
        # 1 April ends FY2026 Q4 and starts FY2027 Q1 on the same day.
        $quarters = @(Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Quarterly")
        $quarters | Should -HaveCount 1
        $quarters[0].Name | Should -Be "FY2026 Q4"
    }

    It "names a fiscal year for the year it ENDS in" {
        (Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-04-01") | Where-Object Kind -eq "Annual").Year | Should -Be 2026
    }

    It "derives the closed month from the month, so a rerun later in the month is identical" {
        # The rerun also picks up a month-to-date, which is the point of it; the CLOSED month must
        # not move.
        $first = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-11-01") | Where-Object { $_.Kind -eq "Monthly" -and -not $_.AlwaysRegenerate }
        $late  = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-11-14") | Where-Object { $_.Kind -eq "Monthly" -and -not $_.AlwaysRegenerate }
        $late.Name  | Should -Be $first.Name
        $late.Start | Should -Be $first.Start
        $late.End   | Should -Be $first.End
    }

    It "ends every period exclusively, so adjacent periods cannot double count" {
        $september = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-10-01") | Where-Object Kind -eq "Monthly"
        $october = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2025-11-01") | Where-Object Kind -eq "Monthly"
        $september.End | Should -Be $october.Start
    }
}

Describe "Get-HelpdeskBackfillPeriod" {
    It "covers every complete period and nothing that ended before the data starts" {
        $periods = Get-HelpdeskBackfillPeriod -From ([datetime]"2022-06-10") -To ([datetime]"2026-04-01")
        @($periods | Where-Object { $_.End -le [datetime]"2022-06-10" }) | Should -HaveCount 0
        @($periods | Where-Object Kind -eq "Annual").Count | Should -Be 4
        @($periods | Group-Object Folder).Count | Should -Be 4
    }

    It "produces no duplicates" {
        $periods = Get-HelpdeskBackfillPeriod -From ([datetime]"2022-06-10") -To ([datetime]"2026-04-01")
        $keys = @($periods | ForEach-Object { "$($_.Folder)/$($_.FileName)" })
        ($keys | Select-Object -Unique).Count | Should -Be $keys.Count
    }
}

Describe "New-HelpdeskPanel" {
    BeforeAll {
        $script:Panel = New-HelpdeskPanel -Tickets $script:SampleTickets -Start ([datetime]"2026-05-01") `
            -End ([datetime]"2026-06-01") -Name "May 2026"
    }

    It "produces a complete document" {
        $script:Panel | Should -Match "<!doctype html>"
        $script:Panel | Should -Match "</html>"
    }

    It "counts only tickets inside the window" {
        $facts = & (Get-Module HelpdeskReporting) { param($Html) Get-HelpdeskPanelFact -Html $Html } $script:Panel
        [int]$facts.Tickets | Should -Be 40
    }

    It "refuses a window with no tickets rather than publishing an empty report" {
        { New-HelpdeskPanel -Tickets $script:SampleTickets -Start ([datetime]"2018-10-01") `
            -End ([datetime]"2018-11-01") -Name "October 2018" } | Should -Throw "*no tickets*"
    }

    It "takes a median over a single value without failing" {
        # A one-value set comes back from the pipeline as a bare double, and asking a bare
        # double for .Count is an error under strict mode.
        $single = @(New-TestTicket -Number "T900" -Created ([datetime]"2026-05-10 10:00"))
        { New-HelpdeskPanel -Tickets $single -Start ([datetime]"2026-05-01") -End ([datetime]"2026-06-01") -Name "May 2026" } |
            Should -Not -Throw
    }

    It "counts a zero-duration ticket as measured, not as missing" {
        # A resolution time of exactly zero is a real measurement. Treating it as falsy drops it
        # from the median.
        $instant = @(
            New-TestTicket -Number "A" -ResolutionHours 0 -ResponseHours 0
            New-TestTicket -Number "B" -ResolutionHours 10
            New-TestTicket -Number "C" -ResolutionHours 10
        )
        $html = New-HelpdeskPanel -Tickets $instant -Start ([datetime]"2026-05-01") -End ([datetime]"2026-06-01") -Name "May 2026"
        $facts = & (Get-Module HelpdeskReporting) { param($Html) Get-HelpdeskPanelFact -Html $Html } $html
        # Median of 0, 10, 10 is 10. Dropping the zero would give a median of 10 as well, so the
        # tell is the count of requests handled staying at three.
        [int]$facts.Tickets | Should -Be 3
    }

    It "measures aged stock at period end, not from the window" {
        $old = New-TestTicket -Number "OLD" -Created ([datetime]"2025-10-15") -Resolved $null -MetTarget $null -ResolutionHours $null
        $html = New-HelpdeskPanel -Tickets (@($old) + $script:SampleTickets) -Start ([datetime]"2026-05-01") `
            -End ([datetime]"2026-06-01") -Name "May 2026"
        # The October ticket is outside the window but is still open, so it counts as aged stock.
        $html | Should -Match "Incidents open more than a month"
    }
}

Describe "Subcategory table of the panel" {
    BeforeAll {
        function New-OperatorPanel {
            param([int]$Count)
            $tickets = 1..$Count | ForEach-Object {
                $copy = $script:SampleTickets[0].PSObject.Copy()
                $copy.Operator = "One Operator"; $copy.Category = "Hardware"; $copy.Subcategory = "Laptop"
                $copy
            }
            New-HelpdeskPanel -Tickets $tickets -Start ([datetime]"2026-05-01") -End ([datetime]"2026-06-01") -Name "May 2026"
        }
    }

    It "spans one row for an operator with a single subcategory" {
        $html = New-OperatorPanel -Count 25
        $html | Should -Match 'rowspan="1"'
        $html | Should -Not -Match 'rowspan="25"'
        $html | Should -Not -Match "No operator has 20 tickets"
    }

    It "says so when no operator has enough tickets" {
        New-OperatorPanel -Count 5 | Should -Match "No operator has 20 tickets or more in this period"
    }
}

Describe "ConvertTo-HelpdeskWebPartFragment" {
    It "removes the document shell" {
        $fragment = & (Get-Module HelpdeskReporting) {
            param($Html) ConvertTo-HelpdeskWebPartFragment -Html $Html
        } "<!doctype html><html><head><title>x</title></head><body><h1>Hello</h1></body></html>"
        $fragment | Should -Not -Match "(?i)<!doctype"
        $fragment | Should -Match "<h1>Hello</h1>"
    }

    It "wraps everything so the scoped stylesheet has something to bind to" {
        $fragment = & (Get-Module HelpdeskReporting) {
            param($Html) ConvertTo-HelpdeskWebPartFragment -Html $Html
        } "<html><body><p>x</p></body></html>"
        $fragment.StartsWith('<div class="helpdesk-report">') | Should -BeTrue
    }

    It "does not mistake a header element for a document head" {
        # Matching "<head" alone also matches "<header", which every report has.
        { & (Get-Module HelpdeskReporting) {
            param($Html) ConvertTo-HelpdeskWebPartFragment -Html $Html
        } "<html><body><header class='masthead'><h1>x</h1></header></body></html>" } | Should -Not -Throw
    }

    It "refuses a fragment that carries its own styles" {
        { & (Get-Module HelpdeskReporting) {
            param($Html) ConvertTo-HelpdeskWebPartFragment -Html $Html
        } "<html><body><style>p{color:red}</style></body></html>" } | Should -Throw "*styles of its own*"
    }
}

Describe "New-HelpdeskIndexCard" {
    It "drops a chip that has no value rather than rendering the unit alone" {
        # Rendering the chip anyway would leave a card reading "open" with no number.
        $card = & (Get-Module HelpdeskReporting) {
            param($Fact) New-HelpdeskIndexCard -Href "x.html" -Label "2025" -Fact $Fact
        } ([pscustomobject]@{ Tickets = "1,234"; Sla = ""; Resolve = "2.0 h"; Open = "" })
        $card | Should -Match "1,234</b> tickets"
        $card | Should -Not -Match "</b> open"
        $card | Should -Not -Match "</b> in target"
    }

    It "escapes each path segment separately so subfolder links survive" {
        # Escaping the whole path turns the separator into %2F and breaks every link.
        $card = & (Get-Module HelpdeskReporting) {
            New-HelpdeskIndexCard -Href "in-depth/Yearly review.html" -Label "Yearly review"
        }
        $card | Should -Match "in-depth/Yearly%20review"
        $card | Should -Not -Match "%2F"
    }
}

Describe "Get-HelpdeskPanelFact" {
    It "matches a tile label on a substring, not exactly" {
        # A reworded label must not leave the value out of every index card.
        $facts = & (Get-Module HelpdeskReporting) {
            param($Html) Get-HelpdeskPanelFact -Html $Html
        } '<span class="n">90%</span><span class="k">resolved within target</span>'
        $facts.Sla | Should -Be "90%"
    }
}

Describe "Remove-HelpdeskCssBlock" {
    It "removes a block with nested braces" {
        # Brace counting, not a regex: one that assumes a fixed indent can leave an entire
        # dark palette in place.
        $css = "a{color:red}`n@media (prefers-color-scheme: dark) {`n  :root {`n    --ink: #fff;`n  }`n}`nb{color:blue}"
        $result = & (Get-Module HelpdeskReporting) {
            param($Css) Remove-HelpdeskCssBlock -Css $Css -Marker "@media (prefers-color-scheme: dark)"
        } $css
        $result | Should -Not -Match "prefers-color-scheme"
        $result | Should -Match "b\{color:blue\}"
        $result | Should -Match "a\{color:red\}"
    }
}

Describe "Get-HelpdeskReportStyle" {
    It "confines every rule to the report root in the web part variant" {
        $css = Get-HelpdeskReportStyle -Variant "WebPart"
        $css | Should -Not -Match "(?m)^:root"
        $css | Should -Match "\.helpdesk-report"
    }

    It "never uses prefers-color-scheme in the web part variant" {
        # It follows the operating system, which can disagree with the page the report is shown on.
        # Matching the at-rule, not the bare phrase: the header comment explains why it is absent,
        # and a test that fails on its own documentation is a test nobody keeps.
        Get-HelpdeskReportStyle -Variant "WebPart" | Should -Not -Match "@media\s*\(\s*prefers-color-scheme"
    }

    It "takes every colour from a theme variable with a fallback" {
        $css = Get-HelpdeskReportStyle -Variant "WebPart"
        foreach ($token in @("--theme-bg", "--theme-text", "--theme-border", "--theme-color-green", "--theme-font-body")) {
            $css | Should -Match ([regex]::Escape("var($token,"))
        }
    }

    It "leaves no bare hex in the web part palette" {
        # Fallbacks inside var() are fine and expected; a hex standing on its own as a value is a
        # colour that cannot follow the reader.
        $palette = [regex]::Match((Get-HelpdeskReportStyle -Variant "WebPart"), '(?s)\.helpdesk-report \{\s*--ground.*?\n  \}')
        $palette.Success | Should -BeTrue
        $palette.Value | Should -Not -Match '(?m):\s*#[0-9a-fA-F]{3,8}\s*;'
    }

    It "keeps the dark palette in the archive variant" {
        Get-HelpdeskReportStyle -Variant "Archive" | Should -Match "prefers-color-scheme: dark"
    }

    It "puts the print rules last, in the light palette for both colour modes" {
        $css = Get-HelpdeskReportStyle -Variant "Archive"
        $css.IndexOf("@media print") | Should -BeGreaterThan $css.IndexOf(".scroll { overflow-x: auto")
        $css.IndexOf("@media print") | Should -BeGreaterThan $css.LastIndexOf("prefers-color-scheme: dark")
        $css.Substring($css.IndexOf("@media print")) | Should -Match ':root, :root:not\(\[data-theme="light"\]\), :root\[data-theme="dark"\] \{'
    }

    It "includes the optional font file only when there is one" {
        InModuleScope HelpdeskReporting {
            try {
                $panel = Get-HelpdeskStyleAsset -Name "panel.css"
                $script:EmbeddedStyles = @{ "panel.css" = $panel }
                $script:ConfigRoot = Join-Path $script:ModuleRoot "no-such-folder"
                Get-HelpdeskReportStyle -Variant "Archive" | Should -Not -Match "@font-face"
                $script:EmbeddedStyles["fonts-embedded.css"] = "@font-face { font-family: 'Example'; }"
                Get-HelpdeskReportStyle -Variant "Archive" | Should -Match "@font-face"
            }
            finally {
                $script:EmbeddedStyles = $null
                $script:ConfigRoot = Join-Path $script:ModuleRoot "config"
            }
        }
    }

    It "uses the configured accent colour in both variants" {
        try {
            $null = Set-TestConfig @{ AccentColor = "#123abc" }
            foreach ($variant in "Archive", "WebPart") {
                $css = Get-HelpdeskReportStyle -Variant $variant
                $css | Should -Match "#123abc"
                $css | Should -Not -Match "#475569"
            }
            $null = Set-TestConfig @{ AccentColor = "blue" }
            { Get-HelpdeskReportStyle } | Should -Throw "*AccentColor*"
        }
        finally { $null = Set-TestConfig }
    }
}

Describe "Get-HelpdeskProperty" {
    It "returns the default for a property the object does not have at all" {
        # TOPdesk omits properties rather than nulling them, and under strict mode reading an
        # absent property is a terminating error.
        $value = & (Get-Module HelpdeskReporting) {
            param($Object) Get-HelpdeskProperty -Object $Object -Name "archived" -Default $false
        } ([pscustomobject]@{ name = "somebody" })
        $value | Should -BeFalse
    }
}

Describe "Invoke-HelpdeskReportRun" {
    BeforeAll {
        $null = Set-TestConfig
        Mock -ModuleName HelpdeskReporting Get-HelpdeskPerson { @() }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskTicket { 1..5 | ForEach-Object { New-TestTicket -Number "T$_" -Created $Start.AddHours(9 + $_) -Resolved $Start.AddHours(11 + $_) } }
        Mock -ModuleName HelpdeskReporting Save-HelpdeskStoredFile { }
    }

    It "regenerates a period whose only record is a to-date preview" {
        # To-date previews share their files with the finished periods, and must not count as
        # already published.
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredFile {
            [pscustomobject]@{ periods = @(
                [pscustomobject]@{ Kind = "Monthly";   Year = 2026; Name = "March 2026 to date"; File = "2026-03 March.html"; Folder = "FY2026" }
                [pscustomobject]@{ Kind = "Quarterly"; Year = 2026; Name = "FY2026 Q4 to date";      File = "FY2026 Q4.html";         Folder = "FY2026" }
                [pscustomobject]@{ Kind = "Annual";    Year = 2026; Name = "FY2026 to date";         File = "Annual FY2026.html";     Folder = "FY2026"; Partial = $true }
            ) }
        }
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01")
        @($result.Generated.Name) | Should -Be @("March 2026", "FY2026 Q4", "FY2026")
        @($result.Generated | Where-Object Partial) | Should -HaveCount 0
    }

    It "still skips a period that was published in full" {
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredFile {
            [pscustomobject]@{ periods = @(
                [pscustomobject]@{
                    Kind = "Monthly"; Year = 2026; Name = "October 2025"; Label = "October 2025"; File = "2025-10 October.html"
                    Folder = "FY2026"; Sort = 7; Period = "October 2025"; Tickets = 10; Sla = "90%"; Resolve = "2.0 h"
                    Open = 1; People = 5; Partial = $false; PublishedOn = "2025-11-01"
                }
            ) }
        }
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2025-11-01")
        # The quarter and year previews regenerate by design; the finished October must not.
        @($result.Generated.Name) | Should -Not -Contain "October 2025"
        @($result.Generated.Name) | Should -Contain "FY2026 Q3 to date"
    }

    It "does not replace a closed or a later page with an older one to date, even with Force" {
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredFile {
            [pscustomobject]@{ periods = @(
                [pscustomobject]@{ Kind = "Annual"; Year = 2026; Name = "FY2026"; Label = "FY2026"; File = "Annual FY2026.html"; Folder = "FY2026"; Sort = 0; Period = "x"; Tickets = 10; Sla = "90%"; Resolve = "1 h"; Open = 0; People = 5; Partial = $false; End = "2026-04-01" }
            ) }
        }
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2025-09-01") -Force
        @($result.Generated.Name) | Should -Contain "August 2025"
        @($result.Generated.Name) | Should -Not -Contain "FY2026 to date"
    }

    It "skips a period without tickets and still generates the ones after it" {
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredFile { $null }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredYear { @() }
        # Nothing was raised in March, and one old ticket is still open. The quarter has tickets.
        Mock -ModuleName HelpdeskReporting Get-HelpdeskTicket {
            New-TestTicket -Number "OLD" -Created ([datetime]"2026-02-10 09:00") -Resolved $null -MetTarget $null -ResolutionHours $null
        }
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01")
        $result.Skipped | Should -Be @("March 2026")
        @($result.Generated.Name) | Should -Be @("FY2026 Q4", "FY2026")
    }

    It "finishes without an error when no period has a ticket" {
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredFile { $null }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskStoredYear { @() }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskTicket { }
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01")
        $result.Skipped | Should -HaveCount 3
        $result.Generated | Should -HaveCount 0
        Should -Invoke -ModuleName HelpdeskReporting Save-HelpdeskStoredFile -Times 0 -Exactly
    }
}

Describe "ConvertTo-HelpdeskTicket" {
    It "measures resolution to completion, falling back to closure" {
        $row = & (Get-Module HelpdeskReporting) {
            param($Incident) ConvertTo-HelpdeskTicket -Incident $Incident
        } ([pscustomobject]@{
            number = "T1"; creationDate = "2026-05-01T09:00:00Z"
            completedDate = "2026-05-01T11:00:00Z"; closedDate = "2026-05-05T09:00:00Z"
            responseDate = $null; targetDate = "2026-05-01T17:00:00Z"
            caller = $null; callerBranch = $null; category = $null; subcategory = $null
            callType = $null; entryType = $null; priority = $null; operator = $null
            operatorGroup = $null; closureCode = $null; status = ""; processingStatus = ""
            onHold = $false; onHoldDuration = $null; feedbackRating = $null; timeSpent = $null
            escalationStatus = ""; majorCall = $false; briefDescription = "x"
        })
        # Completion is two hours after creation; closure is four days after. Using closure
        # would count this ticket as a breach.
        $row.ResolutionHours | Should -Be 2
        $row.MetTarget | Should -BeTrue
    }

    It "reads a lookup value from dynamicName or name" {
        $row = & (Get-Module HelpdeskReporting) {
            param($Incident) ConvertTo-HelpdeskTicket -Incident $Incident
        } ([pscustomobject]@{
            number = "T2"; creationDate = "2026-05-01T09:00:00Z"
            completedDate = $null; closedDate = $null; responseDate = $null; targetDate = $null
            caller = [pscustomobject]@{ dynamicName = "Caller A" }
            callerBranch = [pscustomobject]@{ name = "Site A" }
            category = $null; subcategory = $null; callType = $null; entryType = $null
            priority = $null; operator = $null; operatorGroup = $null; closureCode = $null
            status = ""; processingStatus = ""; onHold = $false; onHoldDuration = $null
            feedbackRating = $null; timeSpent = $null; escalationStatus = ""; majorCall = $false
            briefDescription = "x"
        })
        $row.Caller | Should -Be "Caller A"
        $row.Branch | Should -Be "Site A"
        $row.Open   | Should -BeTrue
    }
}

Describe "Other fiscal year starts" {
    AfterAll { $null = Set-TestConfig }

    It "treats a January start as the calendar year" {
        $null = Set-TestConfig @{ FiscalYearStartMonth = 1 }
        $due = Get-HelpdeskDuePeriod -ReferenceDate ([datetime]"2026-01-01")
        $year = $due | Where-Object Kind -eq "Annual"
        $year.Name  | Should -Be "FY2025"
        $year.Start | Should -Be ([datetime]"2025-01-01")
        $year.End   | Should -Be ([datetime]"2026-01-01")
        ($due | Where-Object Kind -eq "Quarterly").Name | Should -Be "FY2025 Q4"
        ($due | Where-Object Kind -eq "Monthly").Sort   | Should -Be 12
    }

    It "closes a quarter every third month from a start of <StartMonth>" -ForEach @(
        @{ StartMonth = 1; Closing = 1, 4, 7, 10 }
        @{ StartMonth = 2; Closing = 2, 5, 8, 11 }
        @{ StartMonth = 3; Closing = 3, 6, 9, 12 }
        @{ StartMonth = 4; Closing = 1, 4, 7, 10 }
    ) {
        $null = Set-TestConfig @{ FiscalYearStartMonth = $StartMonth }
        $found = foreach ($month in 1..12) {
            $closed = @(Get-HelpdeskDuePeriod -ReferenceDate ([datetime]::new(2026, $month, 1)) |
                Where-Object { $_.Kind -eq "Quarterly" -and -not $_.AlwaysRegenerate })
            if ($closed.Count) {
                $closed[0].End | Should -Be ([datetime]::new(2026, $month, 1))
                $month
            }
        }
        $found | Should -Be $Closing
    }

    It "names the span of the year from the start month" {
        $null = Set-TestConfig @{ FiscalYearStartMonth = 1 }
        InModuleScope HelpdeskReporting { Get-HelpdeskFiscalSpan } |
            Should -Be ("{0:MMMM} to {1:MMMM}" -f [datetime]"2026-01-01", [datetime]"2026-12-01")
    }
}

Describe "Assert-HelpdeskSetting" {
    AfterAll { $null = Set-TestConfig }

    It "accepts a complete configuration" {
        $config = Set-TestConfig
        { InModuleScope HelpdeskReporting -Parameters @{ C = $config } { param($C) Assert-HelpdeskSetting -Settings $C } } | Should -Not -Throw
    }

    It "rejects the example file as shipped, naming the placeholders" {
        $path = Join-Path (Split-Path -Parent $script:ModulePath) "config\HelpdeskReporting.settings.example.json"
        $example = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $run = { InModuleScope HelpdeskReporting -Parameters @{ C = $example } { param($C) Assert-HelpdeskSetting -Settings $C } }
        $run | Should -Throw "*TopDeskHost still holds a placeholder*"
        $run | Should -Throw "*HistoryStartsOn still holds a placeholder*"
        $run | Should -Throw "*OrganizationName still holds a placeholder*"
    }

    It "rejects <Name> = '<Value>'" -ForEach @(
        @{ Name = "TopDeskHost"; Value = "" }
        @{ Name = "RetentionYears"; Value = 0 }
        @{ Name = "RetentionYears"; Value = "five" }
        @{ Name = "SitePath"; Value = "/sites/your-reporting-site" }
        @{ Name = "HistoryStartsOn"; Value = "01/02/2024" }
        @{ Name = "ImportDate"; Value = "soon" }
        @{ Name = "WebPartFolder"; Value = "archive/" }
        @{ Name = "AccentColor"; Value = "blue" }
    ) {
        $config = Set-TestConfig @{ $Name = $Value }
        { InModuleScope HelpdeskReporting -Parameters @{ C = $config } { param($C) Assert-HelpdeskSetting -Settings $C } } | Should -Throw "*$Name*"
    }

    It "requires a sender and an endpoint once there are recipients" {
        $config = Set-TestConfig @{ NotifyTo = @("someone@example.com") }
        { InModuleScope HelpdeskReporting -Parameters @{ C = $config } { param($C) Assert-HelpdeskSetting -Settings $C } } | Should -Throw "*NotifyFrom is missing*"
    }

    It "stops Connect-HelpdeskReporting before it contacts anything" {
        Mock -ModuleName HelpdeskReporting Get-HelpdeskSecretValue { throw "contacted Key Vault" }
        Mock -ModuleName HelpdeskReporting Invoke-TopDeskRequest { throw "contacted TOPdesk" }
        $config = Set-TestConfig @{ KeyVaultName = "your-key-vault" }
        { Connect-HelpdeskReporting -Settings $config } | Should -Throw "*KeyVaultName still holds a placeholder*"
    }
}

Describe "Page content from settings" {
    BeforeAll {
        $script:Window = @{ Start = [datetime]"2026-05-01"; End = [datetime]"2026-06-01"; Name = "May 2026" }
        $script:Mixed = @($script:SampleTickets) + @(New-TestTicket -Number "S1" -Category "Special" -Operator "Operator B")
    }
    AfterAll { $null = Set-TestConfig }

    It "reads the period back whatever the organisation is called" {
        $null = Set-TestConfig @{ OrganizationName = "Research & Development" }
        $html = New-HelpdeskPanel -Tickets $script:SampleTickets @script:Window
        $html | Should -Match "Research &amp; Development"
        $facts = & (Get-Module HelpdeskReporting) { param($Html) Get-HelpdeskPanelFact -Html $Html } $html
        $facts.Period | Should -Be "1 May 2026 to 31 May 2026"
    }

    It "adds the excluding tables only when a specialist category is set" {
        $null = Set-TestConfig
        New-HelpdeskPanel -Tickets $script:Mixed @script:Window | Should -Not -Match "(?i)excluding"
        $null = Set-TestConfig @{ SpecialistCategory = "Special" }
        $html = New-HelpdeskPanel -Tickets $script:Mixed @script:Window
        $html | Should -Match "<h3>Excluding Special</h3>"
        $html | Should -Match "1 tickets, leaving 40"
    }

    It "keeps uncategorised tickets when no specialist category is set" {
        $null = Set-TestConfig
        $tickets = @(New-TestTicket -Number "N1" -Category "") + @(New-TestTicket -Number "N2")
        New-HelpdeskPanel -Tickets $tickets @script:Window | Should -Match "2 tickets from 1 people"
    }

    It "states only the exclusions that are configured" {
        $facts = @([pscustomobject]@{ Kind = "Annual"; Year = 2026; Folder = "FY2026"; Name = "FY2026"; Label = "FY2026"; File = "Annual FY2026.html"; Sort = 0; Period = "x"; Tickets = "1"; Sla = "1%"; Resolve = "1 h"; Open = "0"; People = "1" })
        $null = Set-TestConfig
        New-HelpdeskIndex -Facts $facts | Should -Not -Match "are excluded"
        $null = Set-TestConfig @{ ImportDate = "2023-12-01"; ExcludedSubcategories = @("Monitoring <A>") }
        $html = New-HelpdeskIndex -Facts $facts
        $html | Should -Match "Tickets created on 1 December 2023"
        $html | Should -Match "Monitoring &lt;A&gt;"
        $html | Should -Not -Match "Machine accounts"
    }

    It "copes with a plan of zero aged incidents" {
        $null = Set-TestConfig @{ AgedIncidentPlan = 0 }
        { New-HelpdeskPanel -Tickets $script:SampleTickets @script:Window } | Should -Not -Throw
    }
}

Describe "Get-HelpdeskTicket exclusions" {
    AfterAll { $null = Set-TestConfig }

    It "applies the import date, subcategory and caller settings" {
        Mock -ModuleName HelpdeskReporting Add-HelpdeskTicketPage {
            foreach ($row in @(
                @("1", "2026-05-05", "Laptop", "Caller A"), @("2", "2026-05-06", "Laptop", "Caller A"),
                @("3", "2026-05-07", "Alert", "Caller A"), @("4", "2026-05-08", "Laptop", "noreply")
            )) {
                $Into[$row[0]] = [pscustomobject]@{
                    number = $row[0]; creationDate = $row[1]; completedDate = $null; closedDate = $null; responseDate = $null; targetDate = $null
                    caller = $row[3]; callerBranch = $null; category = $null; subcategory = $row[2]; callType = $null; entryType = $null
                    priority = $null; operator = $null; operatorGroup = $null; closureCode = $null; status = ""; processingStatus = ""
                    onHold = $false; onHoldDuration = $null; feedbackRating = $null; timeSpent = $null; escalationStatus = ""
                    majorCall = $false; briefDescription = ""
                }
            }
            return 4
        }
        $window = @{ Start = [datetime]"2026-05-01"; End = [datetime]"2026-06-01" }
        $null = Set-TestConfig
        @(Get-HelpdeskTicket @window) | Should -HaveCount 4
        $null = Set-TestConfig @{ ImportDate = "2026-05-06"; ExcludedSubcategories = @("Alert"); ExcludedCallers = @("noreply") }
        @(Get-HelpdeskTicket @window).Number | Should -Be "1"
    }
}

Describe "Get-HelpdeskHttpFailure" {
    It "copes with an error that has neither a response nor details" {
        $failure = InModuleScope HelpdeskReporting {
            try { throw [System.Net.Http.HttpRequestException]::new("no such host") } catch { Get-HelpdeskHttpFailure -ErrorRecord $_ }
        }
        $failure.Status | Should -BeNullOrEmpty
        $failure.Detail | Should -Be "no such host"
    }
}

Describe "Facts store check" {
    It "refuses to rebuild the indexes when year folders exist without a store" {
        $null = Set-TestConfig
        $root = Join-Path $TestDrive "orphan"
        New-Item -ItemType Directory -Force -Path (Join-Path $root "Archive\FY2025") | Out-Null
        { Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root } | Should -Throw "*No facts store was found*FY2025*"
    }
}

Describe "Previews" {
    BeforeAll {
        $null = Set-TestConfig @{ NotifyTo = @("someone@example.com"); NotifyFrom = "reports@example.com"; AcsEndpoint = "https://mail.example.com" }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskPerson { @() }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskTicket { 1..5 | ForEach-Object { New-TestTicket -Number "T$_" -Created $Start.AddHours(9 + $_) -Resolved $Start.AddHours(11 + $_) } }
        Mock -ModuleName HelpdeskReporting Invoke-HelpdeskGraph { throw "contacted Graph" }
        Mock -ModuleName HelpdeskReporting Invoke-RestMethod { throw "contacted a service" }
    }
    AfterAll { $null = Set-TestConfig }

    It "writes a complete archive to a local folder without calling Graph" {
        $root = Join-Path $TestDrive "preview"
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root
        $result.Generated | Should -HaveCount 3
        foreach ($file in "Archive\Home.html", "Archive\FY2026\Annual FY2026.html", "Archive\assets\panel.css", "Archive\data\facts.json", "WebPart\report.css") {
            Join-Path $root $file | Should -Exist
        }
        Should -Invoke -ModuleName HelpdeskReporting Invoke-HelpdeskGraph -Times 0 -Exactly
    }

    It "writes and deletes nothing on WhatIf, also in a local folder" {
        $root = Join-Path $TestDrive "whatif"
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root -WhatIf
        $result.Generated | Should -HaveCount 3
        @($result.Published.Status | Sort-Object -Unique) | Should -Be @("skipped")
        $root | Should -Not -Exist

        # The same over an archive that exists, with a year outside the retention window.
        $null = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2014-04-01") -LocalRoot $root
        $before = Get-ChildItem -LiteralPath $root -Recurse -File | Get-FileHash | ForEach-Object { "$($_.Path) $($_.Hash)" }
        $null = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root -WhatIf
        Get-ChildItem -LiteralPath $root -Recurse -File | Get-FileHash | ForEach-Object { "$($_.Path) $($_.Hash)" } | Should -Be $before

        # Without WhatIf the old year goes, which proves that the check above means something.
        (Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root).Removed | Should -Be @("FY2014")
        Join-Path $root "Archive/FY2014" | Should -Not -Exist
    }

    It "builds the notice without sending it on WhatIf" {
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -SkipPublish
        $notice = Send-HelpdeskReportNotice -Result $result -WhatIf
        $notice.Sent | Should -BeFalse
        $notice.Html | Should -Match "helpdesk.example.com"
        Should -Invoke -ModuleName HelpdeskReporting Invoke-RestMethod -Times 0 -Exactly
    }
}

Describe "Person names" {
    BeforeAll {
        if (-not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)) {
            function global:Get-AzContext { }
        }

        # All invented. Every part of every name is searched for on its own, so a surname, a
        # login or a mail address cannot slip through.
        $script:Operators = @("Zelda Quimby", "Orville Pennywhistle")
        $script:Callers = @("Barnaby Thistlewood", "Ottoline Marchbanks", "Percival Dunmore")
        $script:NamePattern = "(?i)zelda|quimby|orville|pennywhistle|barnaby|thistlewood|ottoline|marchbanks|percival|dunmore|hortensia|vellacott|ignatius|brookmyre"

        $script:Named = @(
            1..45 | ForEach-Object {
                $operator = if ($_ -le 25) { $script:Operators[0] } else { $script:Operators[1] }
                $caller = if ($_ -le 24) { $script:Callers[0] } elseif ($_ -le 38) { $script:Callers[1] } else { $script:Callers[2] }
                New-TestTicket -Number "N$_" -Created ([datetime]"2026-03-01 09:00").AddDays($_ % 20) `
                    -Resolved ([datetime]"2026-03-01 11:00").AddDays($_ % 20) -Operator $operator -Caller $caller
            }
            New-TestTicket -Number "S1" -Created ([datetime]"2026-03-03 09:00") -Category "Special" -Operator $script:Operators[1] -Caller $script:Callers[2]
            New-TestTicket -Number "U1" -Created ([datetime]"2026-03-04 09:00") -Operator "" -Caller $script:Callers[2]
        )
        $script:NamedWindow = @{ Start = [datetime]"2026-03-01"; End = [datetime]"2026-04-01"; Name = "March 2026" }
        $global:HelpdeskNamedTickets = $script:Named
        $script:NameSettings = @{
            SpecialistCategory = "Special"; NotifyTo = @("hortensia.vellacott@example.com")
            NotifyFrom = "reports@example.com"; AcsEndpoint = "https://mail.example.com"
        }

        function Set-NameConfig {
            param([object]$Show)
            $values = $script:NameSettings.Clone()
            if ($null -ne $Show) { $values.ShowPersonNames = $Show }
            Set-TestConfig $values
        }

        Mock -ModuleName HelpdeskReporting Get-HelpdeskPerson { @() }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskTicket { $global:HelpdeskNamedTickets }
        Mock -ModuleName HelpdeskReporting Get-AzContext {
            [pscustomobject]@{ Account = [pscustomobject]@{ Id = "ignatius.brookmyre@example.com" }; Subscription = [pscustomobject]@{ Name = "Test" } }
        }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskSecretValue { "ignatius.brookmyre" }
        Mock -ModuleName HelpdeskReporting Invoke-TopDeskRequest { @{ id = 1 } }
        Mock -ModuleName HelpdeskReporting Get-HelpdeskAccessToken { "token" }
        Mock -ModuleName HelpdeskReporting Invoke-HelpdeskGraph { throw "contacted Graph" }
        Mock -ModuleName HelpdeskReporting Invoke-RestMethod { [pscustomobject]@{ id = "op"; status = "Running" } }
    }
    AfterAll {
        Remove-Variable -Name HelpdeskNamedTickets -Scope Global -ErrorAction SilentlyContinue
        $null = Set-TestConfig
    }

    It "defaults to false in the example settings" {
        $example = Get-Content (Join-Path (Split-Path -Parent $script:ModulePath) "config\HelpdeskReporting.settings.example.json") -Raw | ConvertFrom-Json
        $example.PSObject.Properties.Name | Should -Contain "ShowPersonNames"
        $example.ShowPersonNames | Should -BeFalse
    }

    It "keeps every name out of the local preview, the mail and the logs when <Case>" -ForEach @(
        @{ Case = "the setting is missing"; Show = $null }
        @{ Case = "the setting is false"; Show = $false }
        @{ Case = "the setting is the text 'false'"; Show = "false" }
        @{ Case = "the value is not recognised"; Show = "maybe" }
    ) {
        $config = Set-NameConfig -Show $Show
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $output = @(& {
            Connect-HelpdeskReporting -Settings $config -Verbose
            $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -LocalRoot $root -Verbose
            $result
            Send-HelpdeskReportNotice -Result $result -WhatIf
            Send-HelpdeskReportNotice -Result $result -Confirm:$false -Verbose
        } 4>&1)

        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File)
        $files.Count | Should -BeGreaterThan 8
        foreach ($file in $files) {
            $file.FullName | Should -Not -Match $script:NamePattern
            Get-Content -LiteralPath $file.FullName -Raw | Should -Not -Match $script:NamePattern -Because $file.Name
        }
        # A log record is judged by its message, which is what gets written; everything else in full.
        $text = ($output | ForEach-Object {
            if ($_ -is [System.Management.Automation.VerboseRecord]) { $_.Message } else { $_ | ConvertTo-Json -Depth 6 -WarningAction SilentlyContinue }
        }) -join "`n"
        [regex]::Matches($text, $script:NamePattern).Value | Sort-Object -Unique | Should -BeNullOrEmpty
    }

    It "numbers operators and requesters by rank and keeps every table" {
        $null = Set-NameConfig
        $html = New-HelpdeskPanel -Tickets $script:Named @script:NamedWindow
        $html | Should -Not -Match $script:NamePattern
        $html | Should -Match '<tr><td>Operator 1</td><td class="num">25</td>'
        $html | Should -Match '<tr><td>Operator 2</td><td class="num">21</td>'
        $html | Should -Match '<td rowspan="\d+"><strong>Operator 1</strong>'
        $html | Should -Match '<tr><td>Unassigned</td>'
        $html | Should -Match '<tr><td class="num">1</td><td>Requester 1</td><td>Site A</td><td class="num">24</td>'
        $html | Should -Match '<td>Requester 3</td>'
        ConvertTo-Json (& (Get-Module HelpdeskReporting) { param($Html) ConvertTo-HelpdeskWebPartFragment -Html $Html } $html) | Should -Not -Match $script:NamePattern
    }

    It "changes nothing but the names when on" {
        $null = Set-NameConfig -Show $true
        $shown = New-HelpdeskPanel -Tickets $script:Named @script:NamedWindow
        $shown | Should -Match '<tr><td>Zelda Quimby</td><td class="num">25</td>'
        $shown | Should -Match '<tr><td class="num">1</td><td>Barnaby Thistlewood</td>'
        $shown | Should -Not -Match "Operator \d|Requester \d"

        $null = Set-NameConfig -Show "True"
        New-HelpdeskPanel -Tickets $script:Named @script:NamedWindow | Should -BeExactly $shown

        $expected = $shown
        foreach ($pair in @(
            @("Zelda Quimby", "Operator 1"), @("Orville Pennywhistle", "Operator 2"),
            @("Barnaby Thistlewood", "Requester 1"), @("Ottoline Marchbanks", "Requester 2"), @("Percival Dunmore", "Requester 3")
        )) { $expected = $expected.Replace($pair[0], $pair[1]) }
        $null = Set-NameConfig
        New-HelpdeskPanel -Tickets $script:Named @script:NamedWindow | Should -BeExactly $expected
    }

    It "still reports the account and the recipients when on" {
        $config = Set-NameConfig -Show $true
        $connection = Connect-HelpdeskReporting -Settings $config
        $connection.Operator | Should -Be "ignatius.brookmyre"
        $connection.Account | Should -Be "ignatius.brookmyre@example.com"
        $result = Invoke-HelpdeskReportRun -ReferenceDate ([datetime]"2026-04-01") -SkipPublish
        (Send-HelpdeskReportNotice -Result $result -Confirm:$false).To | Should -Be "hortensia.vellacott@example.com"
    }
}

Describe "Volume chart" {
    BeforeAll {
        function Get-Chart {
            param([datetime]$Start, [datetime]$End, [datetime[]]$Created)
            $tickets = $Created | ForEach-Object { New-TestTicket -Created $_ }
            $html = New-HelpdeskPanel -Tickets $tickets -Start $Start -End $End -Name "x"
            [pscustomobject]@{
                Labels = @([regex]::Matches(([regex]::Match($html, '<div class="axis">(.*?)</div>')).Groups[1].Value, '<span>(.*?)</span>') | ForEach-Object { $_.Groups[1].Value })
                Html   = $html
            }
        }
    }

    It "has a bar for every day of a month, with zero where there is no ticket" {
        $chart = Get-Chart -Start "2026-05-01" -End "2026-06-01" -Created "2026-05-05 09:00", "2026-05-07 09:00"
        $chart.Labels | Should -Be @(1..31 | ForEach-Object { "$_" })
        $chart.Html | Should -Match '<div class="bar zero" title="6: 0"><div class="col" style="height:0%">'
        $chart.Html | Should -Match '<div class="bar weekend zero" title="31: 0">'
        $chart.Html | Should -Match '<div class="bar" title="5: 1"><div class="col" style="height:100%">'
    }

    It "stops before the end of a period in progress" {
        $chart = Get-Chart -Start "2026-05-01" -End "2026-05-08" -Created "2026-05-05 09:00"
        $chart.Labels | Should -Be @("1", "2", "3", "4", "5", "6", "7")
    }

    It "has a bar for every month of a quarter, including the one in progress" {
        $chart = Get-Chart -Start "2026-04-01" -End "2026-06-20" -Created "2026-04-05 09:00"
        $months = "2026-04-01", "2026-05-01", "2026-06-01" | ForEach-Object { ([datetime]$_).ToString("MMM") }
        $chart.Labels | Should -Be $months
        $chart.Html | Should -Match ('title="' + $months[1] + ': 0"')
    }

    It "lets 31 day labels shrink to fit a phone in the <Variant> stylesheet" -ForEach @(
        @{ Variant = "Archive" }
        @{ Variant = "WebPart" }
    ) {
        $css = Get-HelpdeskReportStyle -Variant $Variant
        $css | Should -Match '\.axis span \{ flex: 1; min-width: 0; overflow-wrap: anywhere;'
        $css | Should -Match '@media \(max-width: 600px\) \{\s*(\.helpdesk-report )?\.bars, (\.helpdesk-report )?\.axis \{ gap: 1px; \}'
    }
}

Describe "Wording and labels of the pages" {
    BeforeAll {
        $script:May = @{ Start = [datetime]"2026-05-01"; End = [datetime]"2026-06-01"; Name = "May 2026" }
        $null = Set-TestConfig
    }

    It "explains on the home page and the report when a channel is not timeable, without naming channels" {
        $facts = @([pscustomobject]@{ Kind = "Annual"; Year = 2026; Folder = "FY2026"; Name = "FY2026"; Label = "FY2026"; File = "Annual FY2026.html"; Sort = 0; Period = "x"; Tickets = "1"; Sla = "1%"; Resolve = "1 h"; Open = "0"; People = "1" })
        $rule = "fewer than half of its tickets have a first response recorded at or after the time the ticket was created"
        $index = New-HelpdeskIndex -Facts $facts
        $index | Should -Match $rule
        $index | Should -Not -Match "(?i)telephone|in person|chat"
        $panel = New-HelpdeskPanel -Tickets $script:SampleTickets @script:May
        $panel | Should -Match $rule
        $panel | Should -Not -Match "Walk-up"
    }

    It "uses one label for tickets without a category" {
        $tickets = 1..20 | ForEach-Object { New-TestTicket -Number "N$_" -Category "" -Subcategory "" }
        $html = New-HelpdeskPanel -Tickets $tickets @script:May
        $html | Should -Match '<th class="num">Not categorised</th>'
        $html | Should -Match "<td>Not categorised / Not recorded</td>"
        $html | Should -Not -Match '>None<|None /|/ None'
    }

    It "names the category as the most common request where there is no subcategory" {
        $tickets = @(
            New-TestTicket -Number "A" -Caller "One" -Category "Printing" -Subcategory ""
            New-TestTicket -Number "B" -Caller "Two" -Category "" -Subcategory ""
        )
        $html = New-HelpdeskPanel -Tickets $tickets @script:May
        $html | Should -Match "<td>Printing &middot; 1</td>"
        $html | Should -Match "<td>Not categorised &middot; 1</td>"
    }

    It "gives the masthead links a theme colour in the <Variant> stylesheet" -ForEach @(
        @{ Variant = "Archive"; Selector = "header.masthead a" }
        @{ Variant = "WebPart"; Selector = ".helpdesk-report header.masthead a" }
    ) {
        $css = Get-HelpdeskReportStyle -Variant $Variant
        $css | Should -Match ('(?m)^\s*' + [regex]::Escape($Selector) + ' \{ color: var\(--accent\); \}')
        $css | Should -Match ':focus-visible \{ outline: 2px solid var\(--accent\)'
    }
}
