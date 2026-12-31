function Get-HelpdeskReportingSetting {
    <#
    .SYNOPSIS
        Reads the installation settings.

    .DESCRIPTION
        The runbook reads them from the Automation variable HelpdeskReporting-Config, which holds
        the JSON text of a filled-in HelpdeskReporting.settings.example.json. The Deploy to Azure
        button writes it. The runbook itself holds no settings, so one published file fits everybody.

        The module on a workstation reads the same JSON from
        config\HelpdeskReporting.settings.json.

    .PARAMETER Override
        A hashtable of settings to apply last, for tests and one-off runs.
    #>
    [CmdletBinding()]
    param(
        [hashtable]$Override
    )

    if ($script:EmbeddedStyles) {
        try { $value = Get-AutomationVariable -Name $script:SettingsVariable -ErrorAction Stop }
        catch { throw "The Automation variable $($script:SettingsVariable) could not be read. It holds the settings as JSON text. $($_.Exception.Message)" }
        # A variable that was created as an object comes back as one rather than as text.
        $text = if ($null -eq $value) { "" } elseif ($value -is [string]) { $value } else { ConvertTo-Json -InputObject $value -Depth 8 }
        $source = "The Automation variable $($script:SettingsVariable)"
    }
    else {
        $settingsPath = Join-Path $script:ConfigRoot "HelpdeskReporting.settings.json"
        if (-not (Test-Path -LiteralPath $settingsPath)) {
            throw "Settings file not found at $settingsPath. Copy HelpdeskReporting.settings.example.json to that name and fill it in."
        }
        $text = Get-Content -LiteralPath $settingsPath -Raw
        $source = "The settings file $settingsPath"
    }
    if ([string]::IsNullOrWhiteSpace($text)) { throw "$source is empty." }
    try { $settings = $text | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "$source is not valid JSON: $($_.Exception.Message)" }

    if ($Override) {
        foreach ($key in $Override.Keys) {
            if ($settings.PSObject.Properties.Name -contains $key) { $settings.$key = $Override[$key] }
            else { $settings | Add-Member -NotePropertyName $key -NotePropertyValue $Override[$key] -Force }
        }
    }

    return $settings
}
