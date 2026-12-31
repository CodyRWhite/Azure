<#
.SYNOPSIS
    Detection - Enhanced Inventory (Endpoints) Proactive Remediation.
.DESCRIPTION
    Reports NON-COMPLIANT (exit 1) when an inventory upload is due, which makes
    Intune run the remediation script to collect and send inventory. Reports
    COMPLIANT (exit 0) when a successful upload happened within $IntervalHours.

    The remediation script records the last successful upload time in the
    registry; this script only reads it, so detection stays fast and makes no
    network calls. Assign the Proactive Remediation to run in SYSTEM context (the
    inventory needs elevated WMI/TPM/BitLocker access and HKLM).
#>
#region CONFIGURATION - set these values before you upload the script
$CompanyName   = 'YourCompany'            # registry key name; must be the same as in Remediation.ps1
$IntervalHours = 20                       # tune to the assigned schedule (daily -> 20h gives margin)
#endregion CONFIGURATION

$RegPath       = "HKLM:\SOFTWARE\$CompanyName\EnhancedInventory"
$RegName       = 'LastSuccess'

function Get-UnconfiguredSetting {
    # Returns the names of the settings that are empty or still hold a placeholder.
    param ([Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Setting)
    # Kept as a pattern on purpose: a find-and-replace of the placeholders must not change this check.
    $placeholderPattern = 'your-?(company|storageaccount|function-app)|[<>]|^0{64}$|0{8}-(0{4}-){3}0{11}'
    foreach ($name in $Setting.Keys) {
        if ([string]::IsNullOrWhiteSpace($Setting[$name]) -or $Setting[$name] -match $placeholderPattern) { $name }
    }
}

$unconfigured = @(Get-UnconfiguredSetting -Setting ([ordered]@{ CompanyName = $CompanyName }))
if ($unconfigured.Count -gt 0) {
    Write-Output "Enhanced Inventory detection is not configured. Set in the CONFIGURATION block: $($unconfigured -join ', ')."
    exit 1
}

try {
    $last = (Get-ItemProperty -Path $RegPath -Name $RegName -ErrorAction Stop).$RegName
    $lastRun = [datetime]::Parse($last, [Globalization.CultureInfo]::InvariantCulture)
    $ageHours = [math]::Round(((Get-Date) - $lastRun).TotalHours, 1)

    if ($ageHours -ge $IntervalHours) {
        Write-Output "Inventory due: last success ${ageHours}h ago (threshold ${IntervalHours}h)."
        exit 1
    }
    Write-Output "Inventory current: last success ${ageHours}h ago."
    exit 0
}
catch {
    # No marker yet (first run) or it could not be read - treat as due.
    Write-Output "Inventory due: no prior successful run recorded."
    exit 1
}

