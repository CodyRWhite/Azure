function Test-ApplicationInstalled {
    <#
    .SYNOPSIS
        Checks whether an application is installed by matching its DisplayName in the
        Windows uninstall registry hives.

    .DESCRIPTION
        Used by the vendor enrichment helpers to verify that a required management tool
        (e.g. Dell Command | Update, Lenovo Dock Manager) is present before invoking it.
        Searches the machine-scope uninstall keys (HKLM, including WOW6432Node) for a
        DisplayName matching the supplied regex pattern.

    .PARAMETER NamePattern
        Regex matched (case-insensitive) against installed application DisplayNames.

    .OUTPUTS
        PSCustomObject { DisplayName, DisplayVersion, InstallLocation } for the first
        match, or $null when not installed.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $NamePattern
    )

    $uninstallRoots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )

    try {
        $match = Get-ItemProperty -Path $uninstallRoots -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match $NamePattern } |
            Select-Object -First 1
        if ($match) {
            return [pscustomobject]@{
                DisplayName     = $match.DisplayName
                DisplayVersion  = $match.DisplayVersion
                InstallLocation = $match.InstallLocation
            }
        }
    }
    catch { Write-Verbose "Installed-application lookup failed; reporting not installed." }

    return $null
}

