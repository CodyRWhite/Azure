#Requires -Version 7.0
<#
.SYNOPSIS
    Tags Arc-connected ESXi hosts with the hardware identity that Azure cannot discover.

.DESCRIPTION
    Microsoft.ConnectedVMwarevSphere/hosts exposes no hardware serial; its 'uuid' is assigned by
    Azure. Without a serial the sync cannot match a hypervisor to a TopDesk asset, so the host looks
    absent and becomes an archive candidate while it is still in use. This script puts the serial and
    the other hardware details on the Azure resource as tags, where Sync-HelpdeskAssets reads them.

    The tag names are fixed: SerialNumber, Make, Model, CpuModel, CpuCores, MemoryGB. They must stay
    the same as in the ESXi query in Runbooks\Sync-HelpdeskAssets.ps1; a test compares the two.

    Hosts come from a JSON file; copy esxi-host-tags.example.json. HostName and SerialNumber are
    required. A tag left out of the file is not touched on the resource.

    CHECK EACH SERIAL AT THE SOURCE: the server's management controller, the vSphere client (Host >
    Summary > Hardware) or 'esxcli hardware platform get'. Do not copy serials out of TopDesk.
    Matching TopDesk against its own data would confirm any mistake in it.

    Without -Apply the script only reads Azure and reports what it would change. Sign in with
    Connect-AzAccount first. -Apply needs write access to the host resources.

.PARAMETER SubscriptionId
    One or more subscriptions that hold the ESXi host resources.

.PARAMETER HostTagsPath
    The JSON file. Default: esxi-host-tags.json beside this script.

.PARAMETER Apply
    Write the tags. Without it nothing is changed.

.EXAMPLE
    .\Set-EsxiHostTags.ps1 -SubscriptionId "<subscription-id>"

.EXAMPLE
    .\Set-EsxiHostTags.ps1 -SubscriptionId "<subscription-id>" -Apply
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]] $SubscriptionId,
    [string] $HostTagsPath = (Join-Path $PSScriptRoot "esxi-host-tags.json"),
    [switch] $Apply
)

$ErrorActionPreference = "Stop"

# Get-ConfigPlaceholder. Dot-sourcing only defines functions; nothing is contacted.
. (Join-Path $PSScriptRoot "..\Migration\TopDeskCommon.ps1")

# The tags Sync-HelpdeskAssets reads, spelled as it reads them.
$esxiTagNames = @("SerialNumber", "Make", "Model", "CpuModel", "CpuCores", "MemoryGB")

function Get-ShortName {
    param([string] $Value)
    $name = ([string]$Value).Trim()
    # A host added to vCenter by IP address keeps it whole: its first number would match other hosts.
    if ($name -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $name = ($name -split '\.')[0].Trim() }
    $name.ToUpperInvariant()
}

function ConvertTo-EsxiHostTag {
    # Parses and validates the host file. Returns one object per host: HostName (short, upper case)
    # and Tags (ordered, string values). Throws with every problem found, before Azure is contacted.
    param([string] $Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { throw "The host tag file is empty. Start from Deployment\esxi-host-tags.example.json." }
    try { $entries = ConvertFrom-Json -InputObject $Text -NoEnumerate -ErrorAction Stop }
    catch { throw "The host tag file is not valid JSON: $($_.Exception.Message)" }
    if ($entries -isnot [System.Collections.IList]) { throw "The host tag file must hold a list of hosts: [ { ... } ]." }
    if ($entries.Count -eq 0) { throw "The host tag file lists no hosts." }

    $placeholders = @(Get-ConfigPlaceholder -Value $entries -Path "hosts")
    if ($placeholders.Count) { throw "The host tag file still holds example placeholders: $($placeholders -join ', '). Replace them." }

    $problems = [System.Collections.Generic.List[string]]::new()
    $seenHosts = @{}
    $seenSerials = @{}
    $result = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $entry = $entries[$i]
        $label = "hosts[$i]"
        if ($entry -isnot [System.Management.Automation.PSCustomObject]) { $problems.Add("$label is not an object"); continue }

        $hostName = Get-ShortName $entry.HostName
        if (-not $hostName) { $problems.Add("$label has no HostName") }
        elseif ($seenHosts.ContainsKey($hostName)) { $problems.Add("$label repeats the HostName of $($seenHosts[$hostName])") }
        else { $seenHosts[$hostName] = $label }

        $tags = [ordered]@{}
        foreach ($property in $entry.PSObject.Properties) {
            if ($property.Name -eq "HostName") { continue }
            if ($property.Name -cnotin $esxiTagNames) {
                $problems.Add("$label.$($property.Name) is not a tag the sync reads (use $($esxiTagNames -join ', '))")
                continue
            }
            if ($property.Value -is [System.Collections.IList] -or $property.Value -is [System.Management.Automation.PSCustomObject]) {
                $problems.Add("$label.$($property.Name) must be one value, not a list or an object")
                continue
            }
            $value = [System.Convert]::ToString($property.Value, [cultureinfo]::InvariantCulture).Trim()
            if (-not $value) { continue }
            if ($value.Length -gt 256) { $problems.Add("$label.$($property.Name) is longer than 256 characters") }
            if ($property.Name -eq "CpuCores" -and $value -notmatch '^[1-9]\d*$') { $problems.Add("$label.CpuCores must be a whole number") }
            if ($property.Name -eq "MemoryGB" -and $value -notmatch '^[1-9]\d*(\.\d+)?$') { $problems.Add("$label.MemoryGB must be a number, without a unit") }
            $tags[$property.Name] = $value
        }

        # The sync ignores spaces and hyphens when it compares serials, so do the same here.
        $serialKey = ([string]$tags["SerialNumber"] -replace '[\s\-]', '').ToLowerInvariant()
        if (-not $serialKey) { $problems.Add("$label has no SerialNumber") }
        elseif ($seenSerials.ContainsKey($serialKey)) { $problems.Add("$label repeats the SerialNumber of $($seenSerials[$serialKey])") }
        else { $seenSerials[$serialKey] = $label }

        $result.Add([pscustomobject]@{ HostName = $hostName; Tags = $tags })
    }
    if ($problems.Count) { throw "The host tag file has errors: $($problems -join '; ')." }
    return $result
}

function Get-TagChange {
    # Lists what would change. Tag names are compared case-sensitively because the sync's query is:
    # a tag called 'make' is not found by a query for 'Make'.
    param([hashtable] $Existing, [System.Collections.IDictionary] $Desired)
    foreach ($name in $Desired.Keys) {
        $currentName = $Existing.Keys | Where-Object { $_ -eq $name } | Select-Object -First 1
        $current = if ($currentName) { [string]$Existing[$currentName] } else { "" }
        if ($currentName -and $currentName -cne $name) { "{0}: rename tag '{1}', '{2}' -> '{3}'" -f $name, $currentName, $current, $Desired[$name] }
        elseif ($current -cne $Desired[$name]) { "{0}: '{1}' -> '{2}'" -f $name, $(if ($current) { $current } else { "(unset)" }), $Desired[$name] }
    }
}

function ConvertTo-TagTable {
    param($Tags)
    $table = @{}
    if ($Tags) { foreach ($property in $Tags.PSObject.Properties) { $table[$property.Name] = [string]$property.Value } }
    return $table
}

# --- Checks that need no connection ---
$placeholderSubscriptions = @(Get-ConfigPlaceholder -Value $SubscriptionId -Path "SubscriptionId")
if ($placeholderSubscriptions.Count) { throw "Still an example placeholder: $($placeholderSubscriptions -join ', ')." }
foreach ($id in $SubscriptionId) {
    if ($id -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { throw "-SubscriptionId must hold subscription GUIDs; '$id' is not one." }
}
if (-not (Test-Path -LiteralPath $HostTagsPath)) {
    throw "Host tag file not found: $HostTagsPath. Copy esxi-host-tags.example.json to esxi-host-tags.json and fill it in."
}
$hostEntries = @(ConvertTo-EsxiHostTag (Get-Content -LiteralPath $HostTagsPath -Raw))

if (-not (Get-AzContext)) { throw "No Azure context. Run Connect-AzAccount first." }

# --- Find the host resources ---
$graphQuery = "resources | where type =~ 'microsoft.connectedvmwarevsphere/hosts' | project id, moName = tostring(properties.moName) | order by id asc"
$esxiHosts = [System.Collections.Generic.List[object]]::new()
$skipToken = $null
do {
    $options = @{ '$top' = 1000 }
    if ($skipToken) { $options['$skipToken'] = $skipToken }
    $response = Invoke-AzRestMethod -Method POST -Path "/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01" `
        -Payload (@{ subscriptions = @($SubscriptionId); query = $graphQuery; options = $options } | ConvertTo-Json -Depth 5)
    if ($response.StatusCode -ge 400) { throw "Resource Graph query failed (HTTP $($response.StatusCode)): $($response.Content)" }
    $page = $response.Content | ConvertFrom-Json
    foreach ($row in @($page.data)) { if ($row) { $esxiHosts.Add($row) } }
    $skipToken = $page.'$skipToken'
} while ($skipToken)

if (-not $Apply) { Write-Host "DRY RUN - no tags will be written. Check the serials, then run again with -Apply." -ForegroundColor Yellow }

$tagged = 0; $unchanged = 0; $skipped = 0; $failed = 0
foreach ($entry in ($hostEntries | Sort-Object HostName)) {
    $found = @($esxiHosts | Where-Object { (Get-ShortName $_.moName) -eq $entry.HostName })
    if ($found.Count -ne 1) {
        $reason = if ($found.Count) { "$($found.Count) host resources have this name" } else { "no host resource found" }
        Write-Warning ("{0}: {1} - skipped." -f $entry.HostName, $reason)
        $skipped++
        continue
    }

    # Read the resource itself: Resource Graph can lag, and the write below sends the full tag set.
    $resourcePath = "$($found[0].id)?api-version=2023-12-01"
    $current = Invoke-AzRestMethod -Method GET -Path $resourcePath
    if ($current.StatusCode -ge 400) {
        Write-Warning ("{0}: reading the resource failed (HTTP {1}) - {2}" -f $entry.HostName, $current.StatusCode, $current.Content)
        $failed++
        continue
    }
    $existingTags = ConvertTo-TagTable ($current.Content | ConvertFrom-Json).tags
    $changes = @(Get-TagChange -Existing $existingTags -Desired $entry.Tags)
    if (-not $changes.Count) {
        Write-Host ("  {0,-15} already correct" -f $entry.HostName)
        $unchanged++
        continue
    }
    Write-Host ("  {0,-15} {1}" -f $entry.HostName, ($changes -join "  |  "))
    if (-not $Apply) { continue }

    # Send existing and new tags together so that tags this script does not manage are kept.
    $merged = $existingTags.Clone()
    foreach ($name in $entry.Tags.Keys) { $merged.Remove($name); $merged[$name] = $entry.Tags[$name] }
    $patch = Invoke-AzRestMethod -Method PATCH -Path $resourcePath -Payload (@{ tags = $merged } | ConvertTo-Json -Depth 4)
    if ($patch.StatusCode -ge 400) {
        Write-Warning ("{0}: tag write failed (HTTP {1}) - {2}" -f $entry.HostName, $patch.StatusCode, $patch.Content)
        $failed++
        continue
    }
    $tagged++
}

if ($Apply) { Write-Host ("Tagged: {0}   Already correct: {1}   Skipped: {2}   Failed: {3}" -f $tagged, $unchanged, $skipped, $failed) }
else        { Write-Host "Dry run complete." }
if ($failed) { throw "$failed host(s) failed; see the warnings above." }
