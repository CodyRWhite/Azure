function Get-HelpdeskOption {
    <#
    .SYNOPSIS
        One optional setting, or its default when the settings do not hold it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [object]$Default = $null
    )

    $settings = $script:Config
    if (-not $settings) { $settings = Get-HelpdeskReportingSetting }
    return Get-HelpdeskProperty -Object $settings -Name $Name -Default $Default
}

function Test-HelpdeskShowPersonName {
    <#
    .SYNOPSIS
        Whether people may be named in output. Only an explicit true turns this on.

    .DESCRIPTION
        The settings are JSON that people edit by hand, and any non-empty text casts to true, so
        the value is compared as text. A missing or unrecognised value keeps names hidden.
    #>
    [CmdletBinding()]
    param([object]$Settings)

    $value = if ($Settings) { Get-HelpdeskProperty -Object $Settings -Name "ShowPersonNames" } else { Get-HelpdeskOption -Name "ShowPersonNames" }
    return "$value".Trim() -eq "true"
}

function Get-HelpdeskExclusionNote {
    <#
    .SYNOPSIS
        Describes the configured exclusions, so every page states what was left out.

    .OUTPUTS
        One object per exclusion in use, with Title and Text (a sentence each, for the index) and
        Short (a few words, for a footer). Nothing when no exclusion is configured.
    #>
    [CmdletBinding()]
    param()

    $importDate = [string](Get-HelpdeskOption -Name "ImportDate")
    if ($importDate) {
        [pscustomobject]@{
            Title = "Imported tickets are excluded."
            Text  = "Tickets created on $(([datetime]$importDate).ToString("d MMMM yyyy")) came from a bulk import and carry the import moment as their creation date, so every timing derived from them would be meaningless."
            Short = "imported tickets"
        }
    }

    $subcategories = @(Get-HelpdeskOption -Name "ExcludedSubcategories" | Where-Object { $_ })
    if ($subcategories.Count) {
        [pscustomobject]@{
            Title = "Some subcategories are excluded."
            Text  = "They are alerts, not people asking for help: $($subcategories -join ", ")."
            Short = "tickets in $($subcategories -join ", ")"
        }
    }

    $callers = @(Get-HelpdeskOption -Name "ExcludedCallers" | Where-Object { $_ })
    if ($callers.Count) {
        [pscustomobject]@{
            Title = "Machine accounts are excluded."
            Text  = "Tickets raised by mailer daemons, postmaster and other automatic senders are left out."
            Short = "machine-generated tickets"
        }
    }
}

function Get-HelpdeskExclusionSummary {
    <#
    .SYNOPSIS
        The configured exclusions as one sentence, or an empty string when there are none.
    #>
    [CmdletBinding()]
    param()

    $short = @(Get-HelpdeskExclusionNote | ForEach-Object { $_.Short })
    if (-not $short.Count) { return "" }
    return "Excluded throughout: " + ($short -join "; ") + "."
}

function Get-HelpdeskFiscalSpan {
    <#
    .SYNOPSIS
        The months a fiscal year covers, such as "January to December".
    #>
    [CmdletBinding()]
    param()

    $first = [datetime]::new(2000, (Get-HelpdeskFiscalStartMonth), 1)
    return "{0} to {1}" -f $first.ToString("MMMM"), $first.AddMonths(11).ToString("MMMM")
}

function Set-HelpdeskAccentColor {
    <#
    .SYNOPSIS
        Swaps the default accent colours for the configured ones.

    .DESCRIPTION
        The stylesheets are written with the four default values below, so they stay valid CSS that
        can be opened and edited on their own.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Css
    )

    $defaults = [ordered]@{
        AccentColor         = "#475569"
        AccentSoftColor     = "#e2e8f0"
        AccentColorDark     = "#a9b8cc"
        AccentSoftColorDark = "#26313d"
    }
    foreach ($name in $defaults.Keys) {
        $color = [string](Get-HelpdeskOption -Name $name -Default $defaults[$name])
        if ($color -notmatch '^#[0-9a-fA-F]{6}$') { throw "$name must be a colour such as #475569, not '$color'." }
        $Css = $Css.Replace($defaults[$name], $color)
    }
    return $Css
}

function Assert-HelpdeskSetting {
    <#
    .SYNOPSIS
        Stops with the list of settings that are missing, invalid or still a placeholder.

    .DESCRIPTION
        Runs before anything is contacted. All problems are reported at once rather than one per
        attempt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Settings
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $placeholder = 'yourcompany|Your Company|\byour-|YYYY-MM-DD|00000000-0000-0000-0000-'

    foreach ($property in $Settings.PSObject.Properties) {
        foreach ($value in @($property.Value)) {
            if ("$value" -match $placeholder) { $problems.Add("$($property.Name) still holds a placeholder: $value") }
        }
    }

    foreach ($name in @("TopDeskHost", "KeyVaultName", "TopDeskUserSecret", "TopDeskPasswordSecret", "SiteHostName",
                        "SitePath", "LibraryName", "StyledFolder", "WebPartFolder", "HistoryStartsOn")) {
        if (-not "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()) { $problems.Add("$name is missing") }
    }

    # The two sets hold different pages under the same names.
    $folders = @(foreach ($name in "StyledFolder", "WebPartFolder") { "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim(" /") })
    if ($folders[0] -and $folders[0] -eq $folders[1]) { $problems.Add("WebPartFolder must not be the same folder as StyledFolder") }

    # Retention deletes year folders, so a nonsense value must not get that far.
    $retention = 0
    if (-not [int]::TryParse("$(Get-HelpdeskProperty -Object $Settings -Name "RetentionYears")", [ref]$retention) -or $retention -lt 1) {
        $problems.Add("RetentionYears must be a whole number of 1 or more")
    }

    # These would otherwise fail part way through a run, after the first reports are published.
    foreach ($name in @("HistoryStartsOn", "ImportDate")) {
        $value = "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()
        $date = [datetime]::MinValue
        if ($value -and $value -ne "YYYY-MM-DD" -and -not [datetime]::TryParseExact($value, "yyyy-MM-dd",
                [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$date)) {
            $problems.Add("$name must be a date such as 2024-01-31, not '$value'")
        }
    }
    foreach ($name in @("AccentColor", "AccentSoftColor", "AccentColorDark", "AccentSoftColorDark")) {
        $value = Get-HelpdeskProperty -Object $Settings -Name $name
        if ($null -ne $value -and "$value" -notmatch '^#[0-9a-fA-F]{6}$') { $problems.Add("$name must be a colour such as #475569, not '$value'") }
    }

    if (@(Get-HelpdeskProperty -Object $Settings -Name "NotifyTo" | Where-Object { $_ }).Count) {
        foreach ($name in @("AcsEndpoint", "NotifyFrom")) {
            if (-not "$(Get-HelpdeskProperty -Object $Settings -Name $name)".Trim()) { $problems.Add("$name is missing, and NotifyTo has recipients") }
        }
    }

    if ($problems.Count) {
        throw "The settings are not complete, so nothing was contacted:`n  - " + ($problems -join "`n  - ")
    }
}
