#Requires -Modules Microsoft.Graph.Authentication, Az.Accounts, Az.OperationalInsights, Az.KeyVault

<#
.SYNOPSIS
    Synchronises Intune managed devices and servers into TopDesk through the Asset Management
    REST API, authenticating to Microsoft services with the Automation account's managed identity.

.DESCRIPTION
    Uses the API rather than TopDesk's CSV import. A CSV upload answers HTTP 200 for the *upload*;
    parsing, matching and per-row create/update then happen asynchronously inside TopDesk with no
    feedback, so rows can fail unnoticed. Talking to the API directly means every device has an
    observable outcome in this job's output.

    For each device it:
      * resolves the target TopDesk template (Laptop / Workstation / Mobile Device),
      * looks the asset up by Asset ID (the serial number, unique across every template AND across
        archived assets),
      * creates it, or updates it in place and unarchives it if it had been archived,
      * if the Asset ID is held by an asset on a different Intune device template and the device
        type came from chassis data or the platform, retemplates it: renames the old asset to
        <serial>-OLD, archives it, creates the new one and copies the Financial fields fill-only
        (capped per run by -MaxTemplateCorrections),
      * links the assigned user.

    Then it reconciles: any active asset on a managed template that this run did not see is
    archived, so retired hardware does not stay active forever. That step is destructive, so it is capped - see -MaxArchivePercent.

    WHAT IS DELIBERATELY NOT WRITTEN. The "Financial" fieldset (asset-tag, purchase-order,
    purchase-date, purchase-price, warranty-date, warranty-type, site) is maintained by hand in
    TopDesk and exists in no upstream system. Those fields are never included in a payload, because
    sending them empty would erase them. 'category' and 'specification' are skipped for the same
    class of reason: 'category' is a suggestField keyed by GUID, not free text.

    SCOPE. Windows workstations/laptops, macOS, iOS and Android from Intune, plus servers from
    Azure, Azure Arc, Azure Local and Arc-connected vCenter (turn those off with -SkipServers).

.NOTES
    CONFIGURATION. Every environment-specific value comes from one JSON document held in the
    Automation variable "HelpdeskSync-Config"; start from Deployment\sync-config.example.json. The
    run stops before contacting anything while an example placeholder is left in it.

    The Automation account's managed identity requires:
        * Graph application role  DeviceManagementManagedDevices.Read.All  (admin-consented)
        * Log Analytics Reader     on the workspace holding the inventory tables
        * Key Vault Secrets User   on the vault holding the TopDesk credentials
        * Reader                   on every subscription holding server resources
    The TopDesk operator needs Asset Management read/write/create/archive on every template used
    here, plus Persons "read" - without the latter, user assignment cannot be resolved from a UPN.

    TopDesk API behaviours this script depends on are documented in
    Migration\TopDeskCommon.ps1; the important ones are repeated inline where they bite.

    Deployment steps are in README.md.
#>

param(
    # Collect, classify and report exactly as normal, but perform no writes against TopDesk.
    # On by default: a run that writes has to be asked for with -WhatIfMode $false.
    [bool] $WhatIfMode = $true,

    # Devices not seen by Intune within this many days are reported (still synced).
    [int] $StaleDeviceWarningDays = 30,

    # Safety valve on the archive-on-absence pass. If a template's archive candidates exceed its
    # cap (as a percentage of that template's active assets), the pass is skipped for that template
    # and reported loudly. A collection outage upstream must never be able to archive the estate.
    # 0 uses the per-template caps below; any positive value overrides every template for one run.
    [int] $MaxArchivePercent = 0,

    # Skip the reconciliation pass entirely.
    [bool] $SkipArchivePass = $false,

    # Skip the server pass. Servers come from Azure/vCenter rather than Intune, so they can be
    # turned off independently.
    [bool] $SkipServers = $false,

    # Most template conflicts corrected on the fly in one run (rename the old asset to
    # <serial>-OLD, archive it, create on the right template, copy the Financial fields).
    # Past the cap the remaining conflicts are reported as before. 0 turns the correction off.
    [int] $MaxTemplateCorrections = 10
)

$ErrorActionPreference = "Stop"

# --------------------------------------------------------------------------------------------
# Configuration helpers (same two functions as in Migration\TopDeskCommon.ps1; keep them in step)
# --------------------------------------------------------------------------------------------
function Get-ConfigPlaceholder {
    # Returns the path of every value (or property name) that still holds an example placeholder.
    param([object] $Value, [string] $Path = "config")
    $pattern = '(?i:yourcompany)|^your-|^Your[A-Z]|^00000000-0000-0000-0000-|^Site [A-Z]$|^SIT[A-Z]$|^example-'
    if ($null -eq $Value) { return }
    if ($Value -is [string]) { if ($Value -cmatch $pattern) { $Path }; return }
    if ($Value -is [System.Collections.IList]) {
        for ($i = 0; $i -lt $Value.Count; $i++) { Get-ConfigPlaceholder -Value $Value[$i] -Path "$Path[$i]" }
        return
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) {
            if ($property.Name -cmatch $pattern) { "$Path.$($property.Name)" }
            else { Get-ConfigPlaceholder -Value $property.Value -Path "$Path.$($property.Name)" }
        }
    }
}

function ConvertTo-SyncConfig {
    # Parses and validates the configuration (Deployment\sync-config.example.json). Throws while a
    # required value is missing or an example placeholder is left, before anything is contacted.
    param([object] $Value)
    $text = if ($null -eq $Value) { "" }
            elseif ($Value -is [string]) { $Value }
            else { ConvertTo-Json -InputObject $Value -Depth 8 -Compress }
    if ([string]::IsNullOrWhiteSpace($text)) { throw "Sync configuration is empty. Start from Deployment\sync-config.example.json." }
    try { $config = ConvertFrom-Json -InputObject $text -ErrorAction Stop }
    catch { throw "Sync configuration is not valid JSON: $($_.Exception.Message)" }

    $required = [ordered]@{
        "topDeskUrl"                    = $config.topDeskUrl
        "keyVaultName"                  = $config.keyVaultName
        "secretNames.userName"          = $config.secretNames.userName
        "secretNames.password"          = $config.secretNames.password
        "logAnalytics.workspaceId"      = $config.logAnalytics.workspaceId
        "logAnalytics.subscriptionId"   = $config.logAnalytics.subscriptionId
        "logAnalytics.workstationTable" = $config.logAnalytics.workstationTable
        "logAnalytics.serverTable"      = $config.logAnalytics.serverTable
        "templateIds.Laptop"            = $config.templateIds.Laptop
        "templateIds.Workstation"       = $config.templateIds.Workstation
        "templateIds.MobileDevice"      = $config.templateIds.MobileDevice
        "templateIds.Server"            = $config.templateIds.Server
        "workstationDeviceCategories"   = @($config.workstationDeviceCategories)[0]
        "archivingReason"               = $config.archivingReason
    }
    $missing = @($required.Keys | Where-Object { [string]::IsNullOrWhiteSpace([string]$required[$_]) })
    if ($missing.Count) { throw "Sync configuration is missing: $($missing -join ', ')." }
    $placeholders = @(Get-ConfigPlaceholder -Value $config)
    if ($placeholders.Count) {
        throw "Sync configuration still holds example placeholders: $($placeholders -join ', '). Replace them (optional lists and maps may be emptied)."
    }
    if ([string]$config.topDeskUrl -notmatch '^https://[^/]+/?$') { throw "topDeskUrl must look like https://<host>, without a path." }
    return $config
}

# ============================================================================================
# CONFIGURATION - every environment-specific value enters the script here and nowhere else.
# Edit the Automation variable, not this block.
# ============================================================================================
$syncConfig = ConvertTo-SyncConfig (Get-AutomationVariable -Name "HelpdeskSync-Config")

$topDeskUrl       = ([string]$syncConfig.topDeskUrl) -replace '^https://', '' -replace '/$', ''
$keyVaultName     = [string]$syncConfig.keyVaultName
$userSecretName   = [string]$syncConfig.secretNames.userName
$passSecretName   = [string]$syncConfig.secretNames.password
$workspaceId      = [string]$syncConfig.logAnalytics.workspaceId
$subscriptionId   = [string]$syncConfig.logAnalytics.subscriptionId
$workstationTable = [string]$syncConfig.logAnalytics.workstationTable
$serverTable      = [string]$syncConfig.logAnalytics.serverTable

# TopDesk template ids (GET /tas/api/assetmgmt/templates).
$templateIds = @{
    Laptop       = [string]$syncConfig.templateIds.Laptop
    Workstation  = [string]$syncConfig.templateIds.Workstation
    MobileDevice = [string]$syncConfig.templateIds.MobileDevice
    Server       = [string]$syncConfig.templateIds.Server
}

# Reason recorded when an asset is archived (GET /tas/api/archiving-reasons).
$archivingReasonName = [string]$syncConfig.archivingReason

# Intune device categories whose Windows devices are synced as laptops / workstations.
$workstationCategories = @($syncConfig.workstationDeviceCategories | ForEach-Object { [string]$_ })

# Subscriptions whose machines must never reach the CMDB (development, test, disposable VMs).
$excludedSubscriptionIds = @($syncConfig.excludedSubscriptionIds | ForEach-Object { [string]$_ })

# Wildcards for machines that are not server assets, for example pooled virtual desktops.
$excludedServerNamePatterns = @($syncConfig.excludedServerNamePatterns | Where-Object { $_ } | ForEach-Object { [string]$_ })

# Site mapping (all optional): the site given to Azure VMs, tag spelling -> site option name, and
# hostname prefix -> site option name.
$azureVmSiteName = ([string]$syncConfig.sites.azureVmSite).Trim().ToLowerInvariant()
$siteAliases = @{}
foreach ($entry in $syncConfig.sites.aliases.PSObject.Properties) {
    $siteAliases[$entry.Name.Trim().ToLowerInvariant()] = ([string]$entry.Value).Trim().ToLowerInvariant()
}
$sitePrefixes = [ordered]@{}
foreach ($entry in $syncConfig.sites.hostnamePrefixes.PSObject.Properties) {
    $sitePrefixes[$entry.Name.Trim()] = ([string]$entry.Value).Trim().ToLowerInvariant()
}
# Leading hostname characters that identify a site, used to match Azure Local guests to a cluster.
$clusterPrefixLength = if ([int]$syncConfig.sites.clusterPrefixLength -gt 0) { [int]$syncConfig.sites.clusterPrefixLength } else { 4 }
# ============================================================================================
# END OF CONFIGURATION
# ============================================================================================

$graphBeta    = "https://graph.microsoft.com/beta"
$deviceSelect = @(
    "id", "deviceName", "serialNumber", "manufacturer", "model", "operatingSystem", "osVersion",
    "deviceCategoryDisplayName", "totalStorageSpaceInBytes", "freeStorageSpaceInBytes",
    "physicalMemoryInBytes", "processorArchitecture", "ethernetMacAddress", "wiFiMacAddress",
    "azureADRegistered", "deviceEnrollmentType", "complianceState", "easActivated",
    "isSupervised", "isEncrypted", "userPrincipalName", "hardwareInformation", "chassisType",
    "lastSyncDateTime", "jailBroken"
) -join ","

# Properties the managedDevices LIST endpoint under-populates (it returns placeholders, not nulls:
# processorArchitecture "unknown", physicalMemoryInBytes 0, empty ethernetMacAddress) and which the
# per-device GET returns correctly.
$backfillProperties = @(
    "hardwareInformation", "processorArchitecture", "physicalMemoryInBytes",
    "ethernetMacAddress", "wiFiMacAddress", "totalStorageSpaceInBytes", "freeStorageSpaceInBytes"
)
$backfillSelect = $backfillProperties -join ","

$templateNameById = @{}
foreach ($entry in $templateIds.GetEnumerator()) { $templateNameById[$entry.Value] = $entry.Key }

# How much absence is plausible differs per device type, so one number is either too tight for
# phones or dangerously loose for servers. Mobile churns - people leave, handsets are replaced,
# enrolments get wiped. Servers essentially never leave in batches, so anything past a handful
# should stop for a human. Tune these to the size of your estate.
$archiveCapByTemplate = @{
    Laptop       = 15
    Workstation  = 15
    MobileDevice = 30
    Server       = 5
}

# Never written by this runbook - manually maintained in TopDesk, and absent upstream.
$protectedFields = @(
    "asset-tag", "purchase-order", "purchase-date", "purchase-price",
    "warranty-date", "warranty-type", "category", "specification"
)

# Written only when the asset has no value yet. Site is derived from Azure resource tags, which are
# good but not authoritative - a person who has set it in TopDesk knows something we do not, so an
# existing value is never replaced. This is deliberately weaker than $protectedFields: it fills the
# blanks without ever overwriting a human.
$fillOnlyIfEmptyFields = @("site")

# The manually-maintained "Financial" fieldset. Carried from an old asset onto its replacement
# (fill-only) when a template conflict is corrected on the fly. warranty-type and site are
# suggestFields whose stored value is a GUID; they are copied verbatim, which the API expects.
$financialFields = @(
    "asset-tag", "purchase-order", "purchase-date", "purchase-price",
    "warranty-date", "warranty-type", "site"
)

# --------------------------------------------------------------------------------------------
# TopDesk API helpers
# --------------------------------------------------------------------------------------------
function ConvertTo-TdText {
    # Vendor content types (application/x.topdesk-am-assets-v2+json) are not treated as text by
    # PowerShell, so responses arrive as Byte[] and every string operation on them fails.
    param($Content)
    if ($null -eq $Content) { return "" }
    if ($Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($Content) }
    if ($Content -is [System.Object[]]) { return [Text.Encoding]::UTF8.GetString([byte[]]$Content) }
    return [string]$Content
}

function Invoke-TdApi {
    param(
        [string] $Method = "GET",
        [Parameter(Mandatory)][string] $Path,
        $Body,
        [string] $ContentType = "application/json",
        [int] $MaxAttempts = 4
    )
    $parameters = @{
        Method = $Method; Uri = "https://$topDeskUrl$Path"
        Headers = @{ Authorization = $script:topDeskAuth }
        UseBasicParsing = $true; SkipHttpErrorCheck = $true
    }
    if ($null -ne $Body) { $parameters.Body = $Body; $parameters.ContentType = $ContentType }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $response = Invoke-WebRequest @parameters
        $status = [int]$response.StatusCode
        # 429/503 are the only statuses worth retrying; everything else is deterministic.
        if (($status -eq 429 -or $status -eq 503) -and $attempt -lt $MaxAttempts) {
            $retryAfter = 0
            [int]::TryParse(($response.Headers["Retry-After"] -join ""), [ref]$retryAfter) | Out-Null
            $delay = if ($retryAfter -gt 0) { $retryAfter } else { [Math]::Pow(2, $attempt) }
            Write-Warning "TopDesk returned $status for $Method $Path; retrying in ${delay}s (attempt $attempt/$MaxAttempts)."
            Start-Sleep -Seconds $delay
            continue
        }
        $text = ConvertTo-TdText $response.Content
        $data = $null
        if ($text) { try { $data = $text | ConvertFrom-Json } catch { $data = $null } }
        return [pscustomobject]@{ StatusCode = $status; Text = $text; Data = $data }
    }
}

function ConvertTo-TdWireValue {
    # ConvertFrom-Json turns TopDesk dates and the @etag into [datetime]; they must go back in the
    # exact wire format the API emitted, never a locale-formatted string.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToString("yyyy-MM-ddTHH:mm:ss.fff") }
    return [string]$Value
}

function Get-TdTemplateFieldName {
    # Field names differ per template - Mobile Device has 'jailbroken' but no 'processor',
    # 'asset-tag' or 'site'. Payloads are filtered to what the template actually accepts.
    param([Parameter(Mandatory)][string] $TemplateId)
    if (-not $script:templateFieldCache) { $script:templateFieldCache = @{} }
    if ($script:templateFieldCache.ContainsKey($TemplateId)) { return $script:templateFieldCache[$TemplateId] }

    $result = Invoke-TdApi -Path "/tas/api/assetmgmt/templates/$TemplateId"
    if ($result.StatusCode -ge 400) { throw "Could not read template $TemplateId (HTTP $($result.StatusCode)): $($result.Text)" }
    $fields = @($result.Data.fields.PSObject.Properties.Name)
    $script:templateFieldCache[$TemplateId] = $fields
    return $fields
}

function Get-TdArchivingReasonId {
    param([string] $Name = $(if ($archivingReasonName) { $archivingReasonName } else { "No longer valid" }))
    if (-not $script:archivingReasons) {
        $result = Invoke-TdApi -Path "/tas/api/archiving-reasons"
        if ($result.StatusCode -ge 400) { throw "Could not read archiving reasons (HTTP $($result.StatusCode))." }
        $script:archivingReasons = @($result.Data)
    }
    $match = $script:archivingReasons | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $match) { throw "Archiving reason '$Name' not found." }
    return $match.id
}

function Get-TdAssetIndex {
    # One pass over every asset, keyed by Asset ID. Far cheaper than a lookup per device, and the
    # index is what the reconciliation pass diffs against.
    $index = @{}
    $start = 0
    while ($true) {
        $result = Invoke-TdApi -Path "/tas/api/assetmgmt/assets?fields=name,site,name-1&pageSize=1000&pageStart=$start"
        if ($result.StatusCode -ge 400) { throw "Asset enumeration failed (HTTP $($result.StatusCode)): $($result.Text)" }
        $batch = @($result.Data.dataSet)
        if (-not $batch.Count) { break }
        foreach ($row in $batch) { $index[[string]$row.name] = $row }
        if ($batch.Count -lt 1000) { break }
        $start += 1000
    }
    return $index
}

function Set-TdAssetArchived {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runbook helper; all writes are gated by the $WhatIfMode parameter.')]
    param([Parameter(Mandatory)][string] $Unid, [Parameter(Mandatory)][bool] $Archived)
    $action = if ($Archived) { "archive" } else { "unarchive" }
    # Archiving requires a reasonId: no body returns 415, an empty body returns 400.
    $body = if ($Archived) { @{ reasonId = (Get-TdArchivingReasonId) } | ConvertTo-Json } else { '{}' }
    return Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$Unid/$action" -Body $body
}

function Save-TdAsset {
    <#
        Creates or updates one asset and returns the outcome.

        Updates need the asset's CURRENT @etag from its data block, or the API answers 409
        "Concurrency error". Note the response also carries a template @etag under
        metadata.template - using that one fails. Archived assets reject edits outright, so an
        archived asset is unarchived first (which is what we want anyway: it is back in service).
    #>
    param(
        [Parameter(Mandatory)][string] $AssetId,
        [Parameter(Mandatory)][string] $TemplateId,
        [Parameter(Mandatory)][hashtable] $Fields,
        $ExistingRow
    )
    $allowed = Get-TdTemplateFieldName -TemplateId $TemplateId
    $payload = @{ type_id = $TemplateId; name = $AssetId }
    foreach ($key in $Fields.Keys) {
        if ($key -in $protectedFields) { continue }
        if ($key -notin $allowed) { continue }
        if ($null -eq $Fields[$key]) { continue }
        # A source that cannot see a value must not erase one. Sending "" clears the field in
        # TopDesk, so a collection gap upstream would silently wipe good data rather than just
        # failing to refresh it. Booleans are unaffected - $false is a real value, not a blank.
        if ($Fields[$key] -is [string] -and [string]::IsNullOrWhiteSpace($Fields[$key])) { continue }
        if ($key -in $fillOnlyIfEmptyFields -and $ExistingRow -and -not [string]::IsNullOrWhiteSpace([string]$ExistingRow.$key)) { continue }
        $payload[$key] = $Fields[$key]
    }

    if (-not $ExistingRow) {
        if ($WhatIfMode) { return [pscustomobject]@{ Action = "create"; Ok = $true; Detail = "(WhatIf)" } }
        $result = Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets" -Body ($payload | ConvertTo-Json -Depth 6)
        $ok = $result.StatusCode -ge 200 -and $result.StatusCode -lt 300
        return [pscustomobject]@{ Action = "create"; Ok = $ok; Detail = if ($ok) { "" } else { "HTTP $($result.StatusCode) $($result.Text -replace '\s+',' ')" } }
    }

    $unid = [string]$ExistingRow.unid
    if (-not $unid) { $unid = [string]$ExistingRow.id }

    # An asset already on a DIFFERENT template cannot be moved - TopDesk rejects a type_id change
    # outright. Report it; the sync loop corrects eligible conflicts with Repair-TdAssetTemplate,
    # and Migration\Rename-TopDeskDuplicateAssets.ps1 is the manual remedy for the rest.
    $existingTemplate = [string]$ExistingRow.type_id
    if ($existingTemplate -and $existingTemplate -ne $TemplateId) {
        $existingName = if ($templateNameById.ContainsKey($existingTemplate)) { $templateNameById[$existingTemplate] } else { $existingTemplate }
        return [pscustomobject]@{ Action = "conflict"; Ok = $false
            Detail = "Asset ID is held by an asset on template $existingName; TopDesk cannot move templates. Manual remedy: Migration\Rename-TopDeskDuplicateAssets.ps1." }
    }

    if ($WhatIfMode) { return [pscustomobject]@{ Action = "update"; Ok = $true; Detail = "(WhatIf)" } }

    $unarchived = $false
    if ($ExistingRow.archived) {
        $result = Set-TdAssetArchived -Unid $unid -Archived $false
        if ($result.StatusCode -ge 300) {
            return [pscustomobject]@{ Action = "update"; Ok = $false; Detail = "unarchive failed: HTTP $($result.StatusCode)" }
        }
        $unarchived = $true
    }

    $current = Invoke-TdApi -Path "/tas/api/assetmgmt/assets/$unid"
    if ($current.StatusCode -ge 400) {
        return [pscustomobject]@{ Action = "update"; Ok = $false; Detail = "re-read failed: HTTP $($current.StatusCode)" }
    }
    $payload['@etag'] = ConvertTo-TdWireValue $current.Data.data.'@etag'

    $result = Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$unid" -Body ($payload | ConvertTo-Json -Depth 6)
    $ok = $result.StatusCode -ge 200 -and $result.StatusCode -lt 300
    return [pscustomobject]@{
        Action = if ($unarchived) { "update+unarchive" } else { "update" }
        Ok = $ok
        Detail = if ($ok) { "" } else { "HTTP $($result.StatusCode) $($result.Text -replace '\s+',' ')" }
    }
}

function Get-TdPersonId {
    <#
        Resolves a UPN to a TopDesk person id.
        Uses ?email=<urlencoded>, an exact match. Do NOT use $filter=email eq '...' - the API
        silently IGNORES that filter and returns an arbitrary page of people.
    #>
    param([Parameter(Mandatory)][string] $Email)
    if (-not $script:personCache) { $script:personCache = @{} }
    $key = $Email.ToLowerInvariant()
    if ($script:personCache.ContainsKey($key)) { return $script:personCache[$key] }

    $result = Invoke-TdApi -Path "/tas/api/persons?email=$([uri]::EscapeDataString($Email))"
    $id = $null
    if ($result.StatusCode -lt 400) {
        $person = @($result.Data) | Where-Object { $_.email -and $_.email.ToLowerInvariant() -eq $key } | Select-Object -First 1
        if (-not $person) { $person = @($result.Data)[0] }
        if ($person) { $id = [string]$person.id }
    }
    $script:personCache[$key] = $id
    return $id
}

function Set-TdAssetAssignment {
    # Links a person to an asset. 409 "link_not_possible ... already linked" means the link is
    # already in place, which is success as far as this runbook is concerned.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runbook helper; all writes are gated by the $WhatIfMode parameter.')]
    param([Parameter(Mandatory)][string] $Unid, [Parameter(Mandatory)][string] $PersonId)
    $body = @{ linkToId = $PersonId; linkType = "person" } | ConvertTo-Json
    $result = Invoke-TdApi -Method PUT -Path "/tas/api/assetmgmt/assets/$Unid/assignments" -Body $body
    if ($result.StatusCode -ge 200 -and $result.StatusCode -lt 300) { return "linked" }
    if ($result.StatusCode -eq 409 -and $result.Text -match "already linked") { return "already-linked" }
    return "FAILED HTTP $($result.StatusCode) $($result.Text -replace '\s+',' ')"
}

# --------------------------------------------------------------------------------------------
# Template conflict correction
# --------------------------------------------------------------------------------------------
# A device synced before inventory reported its chassis can be created on the wrong template (a
# laptop on Workstation when no model pattern matched). Once the chassis arrives the Asset ID is
# held by that asset, TopDesk cannot move it, and the conflict would repeat every night. These
# helpers do what Migration\Rename-TopDeskDuplicateAssets.ps1 + Copy-TopDeskAssetFields.ps1 do by
# hand, for one device at a time, within a per-run cap.

function Get-TemplateCorrectionBlocker {
    # Returns $null when a conflict may be corrected on the fly, otherwise the reason it may not.
    # Only Intune device templates qualify (never Server), and only when the device type came from
    # chassis data or the platform: a model-pattern guess is exactly what created the wrong asset.
    param(
        [string] $NewTemplateName,
        [string] $ExistingTemplateName,
        [string] $BucketSource,
        [int] $CorrectionsSoFar,
        [int] $MaxCorrections
    )
    $deviceTemplates     = @("Laptop", "Workstation", "MobileDevice")
    $authoritativeSource = @("Inventory", "Graph", "Platform")
    if ($NewTemplateName -notin $deviceTemplates) { return "target template '$NewTemplateName' is not an Intune device template" }
    if ([string]::IsNullOrWhiteSpace($ExistingTemplateName) -or $ExistingTemplateName -notin $deviceTemplates) {
        return "existing asset is on template '$ExistingTemplateName', not an Intune device template"
    }
    if ($ExistingTemplateName -eq $NewTemplateName) { return "existing asset is already on '$NewTemplateName'" }
    if ($BucketSource -notin $authoritativeSource) {
        return "device type came from '$BucketSource', not chassis data or platform; add a chassis signal or fix by hand"
    }
    if ($MaxCorrections -le 0) { return "on-the-fly correction is off (-MaxTemplateCorrections 0)" }
    if ($CorrectionsSoFar -ge $MaxCorrections) { return "per-run cap of $MaxCorrections template correction(s) reached (-MaxTemplateCorrections)" }
    return $null
}

function Get-OldAssetName {
    # First free "<id>-OLD", "<id>-OLD2" ... name, or $null when all are taken.
    param(
        [Parameter(Mandatory)][string] $AssetId,
        [Parameter(Mandatory)][scriptblock] $IsTaken,
        [int] $MaxSuffix = 9
    )
    for ($n = 1; $n -le $MaxSuffix; $n++) {
        $candidate = if ($n -eq 1) { "$AssetId-OLD" } else { "$AssetId-OLD$n" }
        if (-not (& $IsTaken $candidate)) { return $candidate }
    }
    return $null
}

function Find-TdAssetByName {
    # Asset ID ("name") is unique across every template AND across archived assets, so an exact
    # filter returns at most one row. Throws on an API error so a failed lookup never reads as "free".
    param([Parameter(Mandatory)][string] $Name)
    $escaped = $Name.Replace("'", "''")
    $result = Invoke-TdApi -Path "/tas/api/assetmgmt/assets?`$filter=name eq '$escaped'"
    if ($result.StatusCode -ge 400) { throw "Lookup of '$Name' failed (HTTP $($result.StatusCode))." }
    return @(@($result.Data.dataSet) | Where-Object { $_ })[0]
}

function Repair-TdAssetTemplate {
    <#
        Moves one device from the asset on the wrong template to a new asset on the right one:
        snapshot the Financial fields, rename the old asset to -OldName, archive it, create the new
        asset through Save-TdAsset, then copy the Financial values fill-only.

        Never throws. Returns Ok, the step-by-step state, and whether the rename / create happened,
        so a failure part-way is reported exactly where it stopped.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runbook helper; the caller does not invoke it in $WhatIfMode.')]
    param(
        [Parameter(Mandatory)] $Item,
        [Parameter(Mandatory)] $ExistingRow,
        [Parameter(Mandatory)][string] $OldName
    )
    $steps = [ordered]@{ Snapshot = "pending"; Unarchive = "n/a"; Rename = "pending"; Archive = "pending"; Create = "pending"; CopyFields = "pending" }
    $state = [pscustomobject]@{ Ok = $false; Renamed = $false; Created = $false; Steps = $steps; Detail = ""; CopiedFields = @() }
    $oldUnid = [string]$ExistingRow.unid
    if (-not $oldUnid) { $oldUnid = [string]$ExistingRow.id }

    try {
        # 1. Snapshot. Nothing has changed yet, so any failure here leaves TopDesk untouched.
        $old = Invoke-TdApi -Path "/tas/api/assetmgmt/assets/$oldUnid"
        if ($old.StatusCode -ge 400) { $steps.Snapshot = "HTTP $($old.StatusCode)"; $state.Detail = "could not read the old asset; nothing changed"; return $state }
        $snapshot = [ordered]@{}
        foreach ($field in $financialFields) {
            $value = ConvertTo-TdWireValue $old.Data.data.$field
            if (-not [string]::IsNullOrWhiteSpace($value)) { $snapshot[$field] = $value }
        }
        $oldTemplateId = [string]$old.Data.data.type_id
        $wasArchived = [bool]$old.Data.data.archived
        $steps.Snapshot = "ok ($($snapshot.Count) Financial value(s))"

        # 2. Archived assets reject edits, so unarchive for the rename.
        if ($wasArchived) {
            $result = Set-TdAssetArchived -Unid $oldUnid -Archived $false
            $steps.Unarchive = "HTTP $($result.StatusCode)"
            if ($result.StatusCode -ge 300) { $state.Detail = "unarchive failed; nothing changed"; return $state }
        }

        # 3. Rename with the asset's CURRENT @etag (the unarchive changed it).
        $current = Invoke-TdApi -Path "/tas/api/assetmgmt/assets/$oldUnid"
        $renameOk = $false
        if ($current.StatusCode -lt 400) {
            $payload = @{ type_id = $oldTemplateId; "@etag" = (ConvertTo-TdWireValue $current.Data.data.'@etag'); name = $OldName }
            $renamed = Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$oldUnid" -Body ($payload | ConvertTo-Json -Depth 6)
            $steps.Rename = "HTTP $($renamed.StatusCode)"
            $renameOk = $renamed.StatusCode -ge 200 -and $renamed.StatusCode -lt 300
        }
        else { $steps.Rename = "re-read HTTP $($current.StatusCode)" }

        # 4. Archive the old asset: always after a rename (an -OLD asset stays archived), and
        #    back to its original state after a failed one.
        if ($renameOk -or $wasArchived) {
            $result = Set-TdAssetArchived -Unid $oldUnid -Archived $true
            $steps.Archive = "HTTP $($result.StatusCode)"
        }
        else { $steps.Archive = "n/a" }
        if (-not $renameOk) { $state.Detail = "rename failed; old asset still holds the Asset ID"; return $state }
        $state.Renamed = $true

        # 5. Create on the right template through the normal create path.
        $created = Save-TdAsset -AssetId $Item.AssetId -TemplateId $Item.TemplateId -Fields $Item.Fields -ExistingRow $null
        $steps.Create = if ($created.Ok) { "ok" } else { $created.Detail }
        if (-not $created.Ok) {
            $state.Detail = "old asset renamed to '$OldName' but the new asset was NOT created; the next run creates it. Copy the Financial fields from '$OldName' by hand"
            return $state
        }
        $state.Created = $true
        $state.Ok = $true

        # 6. Financial values, fill-only, filtered to what the new template accepts (Mobile
        #    Device has no asset-tag or site).
        if (-not $snapshot.Count) { $steps.CopyFields = "nothing to copy"; return $state }
        $row = Find-TdAssetByName -Name $Item.AssetId
        $newUnid = if ($row) { [string]$(if ($row.id) { $row.id } else { $row.unid }) } else { "" }
        if (-not $newUnid) { $steps.CopyFields = "new asset not found"; return $state }
        $destination = Invoke-TdApi -Path "/tas/api/assetmgmt/assets/$newUnid"
        if ($destination.StatusCode -ge 400) { $steps.CopyFields = "re-read HTTP $($destination.StatusCode)"; return $state }
        $allowed = Get-TdTemplateFieldName -TemplateId $Item.TemplateId
        $toSet = @{}
        foreach ($field in $snapshot.Keys) {
            if ($field -notin $allowed) { continue }
            if (-not [string]::IsNullOrWhiteSpace((ConvertTo-TdWireValue $destination.Data.data.$field))) { continue }
            $toSet[$field] = $snapshot[$field]
        }
        if (-not $toSet.Count) { $steps.CopyFields = "nothing to copy"; return $state }
        $payload = @{ type_id = $Item.TemplateId; "@etag" = (ConvertTo-TdWireValue $destination.Data.data.'@etag') }
        foreach ($key in $toSet.Keys) { $payload[$key] = $toSet[$key] }
        $copied = Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$newUnid" -Body ($payload | ConvertTo-Json -Depth 6)
        if ($copied.StatusCode -ge 200 -and $copied.StatusCode -lt 300) {
            $steps.CopyFields = "ok"
            $state.CopiedFields = @($toSet.Keys | Sort-Object)
        }
        else { $steps.CopyFields = "HTTP $($copied.StatusCode)" }
        return $state
    }
    catch {
        $state.Detail = "stopped by an error: $($_.Exception.Message)"
        return $state
    }
}

function Format-RepairStep {
    param([System.Collections.IDictionary] $Steps)
    ($Steps.Keys | ForEach-Object { "$_ $($Steps[$_])" }) -join "; "
}

# --------------------------------------------------------------------------------------------
# Graph helpers
# --------------------------------------------------------------------------------------------
function Get-GraphCollection {
    param([Parameter(Mandatory)][string] $Uri)
    $items = [System.Collections.Generic.List[object]]::new()
    while ($Uri) {
        $response = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject -ErrorAction Stop
        if ($response.value) { $items.AddRange([object[]]$response.value) }
        $Uri = $response.'@odata.nextLink'
    }
    return $items
}

function Test-DeviceNeedsBackfill {
    param($Device)
    $hw = $Device.hardwareInformation
    $hardwareInformationEmpty = (-not $hw) -or (
        [string]::IsNullOrWhiteSpace($hw.operatingSystemEdition) -and
        [string]::IsNullOrWhiteSpace($hw.tpmManufacturer) -and
        [string]::IsNullOrWhiteSpace($hw.operatingSystemLanguage) -and
        (-not $hw.wiredIPv4Addresses))
    $scalarsEmpty = [string]::IsNullOrWhiteSpace([string]$Device.processorArchitecture) -or
                    ([string]$Device.processorArchitecture -eq "unknown") -or
                    (-not $Device.physicalMemoryInBytes) -or
                    [string]::IsNullOrWhiteSpace([string]$Device.ethernetMacAddress)
    return $hardwareInformationEmpty -or $scalarsEmpty
}

function ConvertTo-InventoryMemoryGb {
    # The inventory Memory column is whole GB from a Windows agent but bytes from a Linux agent.
    # The row has no platform column, so the size decides: 1048576 or more is bytes (as GB it would
    # be 1 PB; as bytes it is only 1 MB). Bytes are rounded to whole GB as the Windows agent does.
    # A smaller number is returned unchanged. A value that is not a number, or is out of range (1 PB
    # or more), gives "": the device supplies it, and a failed cast would stop the whole sync.
    param([object] $Value)
    $number = 0.0
    if (-not [double]::TryParse([string]$Value, [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$number)) { return "" }
    if (-not ($number -ge 0 -and $number -lt 1pb)) { return "" }
    if ($number -ge 1mb) { return [string][int][math]::Round($number / 1gb, 0) }
    return $Value
}

function Get-FirstUsableValue {
    # Graph uses placeholders rather than nulls for missing hardware ("unknown", 0).
    param([object[]] $Candidates)
    foreach ($candidate in $Candidates) {
        if ($null -eq $candidate) { continue }
        $asText = [string]$candidate
        if ([string]::IsNullOrWhiteSpace($asText)) { continue }
        if ($asText -eq "unknown" -or $asText -eq "0") { continue }
        return $candidate
    }
    return $null
}

# --------------------------------------------------------------------------------------------
# Connect
# --------------------------------------------------------------------------------------------
Write-Output "Connecting to Microsoft Graph with the managed identity..."
Connect-MgGraph -Identity -NoWelcome -ErrorAction Stop

Write-Output "Connecting to Azure with the managed identity..."
Connect-AzAccount -Identity -Subscription $subscriptionId -ErrorAction Stop | Out-Null

Write-Output "Retrieving TopDesk credentials from Key Vault '$keyVaultName'..."
$topDeskUser   = Get-AzKeyVaultSecret -VaultName $keyVaultName -Name $userSecretName -AsPlainText -ErrorAction Stop
$topDeskSecret = Get-AzKeyVaultSecret -VaultName $keyVaultName -Name $passSecretName -AsPlainText -ErrorAction Stop
$script:topDeskAuth = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($topDeskUser):$topDeskSecret"))

$operator = Invoke-TdApi -Path "/tas/api/operators/current"
if ($operator.StatusCode -ge 400) {
    throw ("TopDesk rejected the API credentials held in Key Vault '$keyVaultName' " +
           "(HTTP $($operator.StatusCode)): $($operator.Text -replace '\s+',' '). Secret '$userSecretName' must be the " +
           "operator LOGIN NAME and '$passSecretName' that operator's APPLICATION PASSWORD.")
}
Write-Output "TopDesk credentials accepted - operator '$($operator.Data.loginName)' ($($operator.Data.dynamicName))."

# Persons read is a separate permission from Asset Management; without it, user assignment is
# impossible. Fail soft so inventory still syncs, but say so plainly.
$personProbe = Invoke-TdApi -Path "/tas/api/persons?pageSize=1"
$canAssignPeople = $personProbe.StatusCode -lt 400
if (-not $canAssignPeople) {
    Write-Warning "TopDesk operator cannot read persons (HTTP $($personProbe.StatusCode)); user assignments will be skipped. Grant Persons 'read' to restore them."
}

# --------------------------------------------------------------------------------------------
# Advanced inventory
# --------------------------------------------------------------------------------------------
$inventoryQuery = @"
$workstationTable
| where TimeGenerated > ago(45d)
| summarize arg_max(TimeGenerated, *) by ManagedDeviceID
"@

Write-Output "Querying advanced inventory from Log Analytics..."
$inventoryResults = (Invoke-AzOperationalInsightsQuery -WorkspaceId $workspaceId -Query $inventoryQuery -ErrorAction Stop).Results
if (-not $inventoryResults) {
    throw "Advanced inventory query returned no rows from $workstationTable. Aborting to avoid syncing incomplete assets."
}
$inventoryById = @{}
foreach ($row in $inventoryResults) { if ($row.ManagedDeviceID) { $inventoryById[$row.ManagedDeviceID] = $row } }
Write-Output "Indexed advanced inventory for $($inventoryById.Count) device(s)."

# --------------------------------------------------------------------------------------------
# Managed devices
# --------------------------------------------------------------------------------------------
Write-Output "Retrieving Intune managed devices..."
$devices = $null
try {
    $devices = Get-GraphCollection -Uri "$graphBeta/deviceManagement/managedDevices?`$select=$deviceSelect"
}
catch {
    Write-Warning "Managed-device list failed ($($_.Exception.Message)). Retrying without optional properties."
    $deviceSelect = ($deviceSelect -split "," | Where-Object { $_ -notin @("chassisType", "jailBroken") }) -join ","
    $devices = Get-GraphCollection -Uri "$graphBeta/deviceManagement/managedDevices?`$select=$deviceSelect"
}
Write-Output "Retrieved $($devices.Count) managed device(s)."

# --- Classification tables --------------------------------------------------------------------
# Chassis role -> bucket. Covers both vocabularies: PCSystemType/PCSystemTypeEx from
# Win32_ComputerSystem (via the inventory table) and Graph's chassisType. PowerShell hashtable keys
# are case-insensitive, so the two share entries. Graph often reports chassisType "unknown" for
# Windows devices, so treat it as a free back-stop only. Values absent here carry no signal and fall through to the next source.
$chassisDeviceTypes = @{
    "Desktop" = "Desktops"; "Workstation" = "Desktops"; "AppliancePC" = "Desktops"
    "AllInOne" = "Desktops"; "StickPc" = "Desktops"
    "Laptop" = "Laptops"; "Slate" = "Laptops"; "Tablet" = "Laptops"
    "Convertible" = "Laptops"; "Detachable" = "Laptops"; "Note" = "Laptops"
    "EnterpriseServer" = "Servers"; "SOHOServer" = "Servers"; "PerformanceServer" = "Servers"
    "Phone" = "Mobile"; "Handheld" = "Mobile"
}

# LAST RESORT - only for devices with no chassis data from any source. Regular expressions matched
# case-insensitively against the model. Extend the list for the models you own.
# Tests\Sync-HelpdeskAssets.Tests.ps1 holds the positive/negative model table - extend it with
# every pattern change.
$laptopModelPatterns = @(
    "Latitude"
    # Dell Pro laptops name a screen size of 13-18, optionally after a tier digit: "Dell Pro 14
    # Plus", "Dell Pro Max 16", "Dell Pro 5 16 P516260". Desktops never do: Pro Micro / Slim /
    # Tower, Pro Max Tower T2, and the Pro 24/27 All-in-One (24/27 is not 13-18).
    "Dell Pro(?: Max| Rugged)?(?: [1-9])? 1[3-8]\b"
    "\b[PMR][A-C]1[3-8]\d{3}\b"              # Dell Pro laptop SKUs: PC14250, PB14250, MB16250, RB14250
    "\bP[1-9]1[3-8]\d{3}\b"                  # tiered Dell Pro laptop SKUs: P516260
    "Precision (?:35|5[4-7]|7[67])\d{2}\b"  # mobile Precision (desktop are 32xx/36xx/79xx)
    "XPS (?:1[3-7])\b"
    "EliteBook"; "ProBook"; "ZBook"; "Dragonfly"
    "ThinkPad"; "ThinkBook"; "IdeaPad"
    "Surface (?:Book|Laptop|Pro|Go)"
    "MacBook"
    "CreatorPro"
    "\bWE\d{2}\b"; "\bWS\d{2}\b"
    "Notebook"
)
$placeholderSerialPattern = "^\s*(0+|to be filled.*|default ?string|system serial number|none|n/?a|not specified|invalid|unknown|chassis serial number)\s*$"

# --- Resolve duplicate Asset IDs before building anything --------------------------------------
# The Asset ID is the serial number and is unique across all of TopDesk, so two devices sharing a
# serial would collapse into one asset with the last write winning. Resolve deterministically.
$eligibleDevices = @($devices | Where-Object {
    ($_.operatingSystem -eq "Windows" -and $_.deviceCategoryDisplayName -in $workstationCategories) -or
    ($_.operatingSystem -in @("macOS", "iOS", "Android"))
})
$supersededDeviceIds      = [System.Collections.Generic.HashSet[string]]::new()
$placeholderSerialDevices = [System.Collections.Generic.List[string]]::new()
$deviceIdKeyedDevices     = [System.Collections.Generic.List[string]]::new()
$duplicateKeyDevices      = [System.Collections.Generic.List[string]]::new()
$assetIdByDeviceId        = @{}

# Pass 1: pick an Asset ID for each device. Serial number is preferred everywhere; the Intune
# managed-device id is the documented fallback for mobile devices that have none.
foreach ($device in $eligibleDevices) {
    $serial = [string]$device.serialNumber
    $serialUsable = -not ([string]::IsNullOrWhiteSpace($serial) -or $serial -match $placeholderSerialPattern)
    if ($serialUsable) { $assetIdByDeviceId[$device.id] = $serial; continue }

    if ($device.operatingSystem -in @("iOS", "Android")) {
        # Android Enterprise work-profile (BYOD) enrolments expose neither a serial nor an IMEI -
        # Intune cannot read hardware identifiers on a personally-owned device. The managed-device
        # id is the only stable handle available, so it becomes the Asset ID.
        #
        # KNOWN LIMITATION, accepted deliberately: the id is per-ENROLMENT, not per-device. If the
        # device is un-enrolled and re-enrolled it gets a new id, so a new asset is created and the
        # previous one is archived by the reconciliation pass. There is nothing more durable to key
        # on for these devices.
        $assetIdByDeviceId[$device.id] = [string]$device.id
        $deviceIdKeyedDevices.Add("$($device.deviceName) [$($device.model)] -> Asset ID $($device.id)")
        continue
    }

    # A corporate device with a firmware/OEM placeholder serial. Keying it on an enrolment id would
    # hide a real problem someone can actually fix, so it stays excluded and reported.
    $placeholderSerialDevices.Add("$($device.deviceName) [$($device.model)] serial='$serial'")
    [void]$supersededDeviceIds.Add($device.id)
}

# Pass 2: the Asset ID is unique across all of TopDesk, so two devices resolving to the same one
# would collapse into a single asset with the last write winning. Resolve deterministically.
$keyedDevices = @($eligibleDevices | Where-Object { $assetIdByDeviceId.ContainsKey($_.id) })
foreach ($idGroup in ($keyedDevices | Group-Object { $assetIdByDeviceId[$_.id] })) {
    if ($idGroup.Count -le 1) { continue }
    $newest = $idGroup.Group |
        Sort-Object { if ($_.lastSyncDateTime) { [datetime]$_.lastSyncDateTime } else { [datetime]::MinValue } } -Descending |
        Select-Object -First 1
    foreach ($duplicate in $idGroup.Group) {
        if ($duplicate.id -eq $newest.id) { continue }
        [void]$supersededDeviceIds.Add($duplicate.id)
        $duplicateKeyDevices.Add("Asset ID '$($idGroup.Name)': kept $($newest.deviceName) (synced $($newest.lastSyncDateTime)), dropped $($duplicate.deviceName)")
    }
}

# --- Build the sync set -------------------------------------------------------------------------
$syncSet                = [System.Collections.Generic.List[object]]::new()
$backfilled             = 0
$deviceTypeSourceCounts = [ordered]@{ Inventory = 0; Graph = 0; ModelPattern = 0; Platform = 0 }
$modelPatternDevices    = [System.Collections.Generic.List[string]]::new()
$unverifiedDesktopDevices = [System.Collections.Generic.List[string]]::new()
$staleDevices          = [System.Collections.Generic.List[string]]::new()
$staleCutoff            = (Get-Date).AddDays(-$StaleDeviceWarningDays)

foreach ($device in $eligibleDevices) {
    if ($supersededDeviceIds.Contains($device.id)) { continue }

    if ($device.lastSyncDateTime -and ([datetime]$device.lastSyncDateTime) -lt $staleCutoff) {
        $staleDevices.Add("$($device.deviceName) [$($device.model)] last synced $(([datetime]$device.lastSyncDateTime).ToString('yyyy-MM-dd'))")
    }

    if (Test-DeviceNeedsBackfill -Device $device) {
        try {
            $full = Invoke-MgGraphRequest -Method GET -OutputType PSObject -ErrorAction Stop `
                -Uri "$graphBeta/deviceManagement/managedDevices('$($device.id)')?`$select=$backfillSelect"
            foreach ($property in $backfillProperties) {
                if ($null -ne $full.$property) {
                    $device | Add-Member -NotePropertyName $property -NotePropertyValue $full.$property -Force
                }
            }
            $backfilled++
        }
        catch {
            Write-Warning "Hardware back-fill failed for '$($device.deviceName)' ($($device.id)): $($_.Exception.Message)."
        }
    }

    $hw        = $device.hardwareInformation
    $inventory = $inventoryById[$device.id]

    # --- bucket + template -------------------------------------------------------------------
    $bucket = $null; $bucketSource = $null
    if ($device.operatingSystem -in @("iOS", "Android")) {
        $bucket = "Mobile"; $bucketSource = "Platform"
    }
    else {
        foreach ($signal in @(
            @{ Value = $inventory.PCSystemTypeEx; Source = "Inventory" }
            @{ Value = $inventory.PCSystemType;   Source = "Inventory" }
            @{ Value = $device.chassisType;       Source = "Graph"     }
        )) {
            $mapped = $chassisDeviceTypes[[string]$signal.Value]
            if ($mapped) { $bucket = $mapped; $bucketSource = $signal.Source; break }
        }
        if (-not $bucket) {
            # macOS has no inventory agent and no usable chassisType, so it always lands here.
            $bucket = if ($laptopModelPatterns | Where-Object { $device.model -match $_ }) { "Laptops" } else { "Desktops" }
            $bucketSource = "ModelPattern"
            $modelPatternDevices.Add("$($device.deviceName) [$($device.manufacturer) $($device.model)] -> $bucket")
            # The risky case: a Windows laptop whose model no pattern knows lands on Workstation
            # and conflicts once inventory reports its chassis. macOS desktops land here by design.
            if ($device.operatingSystem -eq "Windows" -and $bucket -eq "Desktops") {
                $unverifiedDesktopDevices.Add("$($device.deviceName) $($assetIdByDeviceId[$device.id]) [$($device.manufacturer) $($device.model)]")
            }
        }
    }
    $deviceTypeSourceCounts[$bucketSource]++

    # Servers reached only via a chassis signal; this runbook deliberately leaves them alone.
    if ($bucket -eq "Servers") { continue }

    $templateName = switch ($bucket) {
        "Laptops"  { "Laptop" }
        "Desktops" { "Workstation" }
        "Mobile"   { "MobileDevice" }
    }

    $fields = @{
        "name-1"                    = ([string]$device.deviceName)
        "serial-number"             = $(
            $rawSerial = [string]$device.serialNumber
            if ([string]::IsNullOrWhiteSpace($rawSerial) -or $rawSerial -match $placeholderSerialPattern) { "" } else { $rawSerial }
        )
        "manufacturer"              = ([string]$device.manufacturer)
        "model"                     = ([string]$device.model)
        "device-type"               = $bucket
        "processor"                 = ([string]$inventory.CPUName)
        "processor-architecture"    = [string](Get-FirstUsableValue @($device.processorArchitecture, $inventory.SystemArchitecture))
        "tpm-version"               = ([string]$hw.tpmVersion)
        "operating-system"          = ([string]$device.operatingSystem)
        "operating-system-version"  = ([string]$device.osVersion)
        "operating-system-language" = ([string]$hw.operatingSystemLanguage)
        "operating-system-edition"  = ([string]$hw.operatingSystemEdition)
        "mac-address"               = ([string]$device.ethernetMacAddress)
        "wi-fi-mac-address"         = ([string]$device.wiFiMacAddress)
        "wireless-connectivity"     = [bool]$device.wiFiMacAddress
        "ip-address"                = (($hw.wiredIPv4Addresses -join ", "))
        "azure-ad-registered"       = [bool]$device.azureADRegistered
        "compliance"                = [string](Get-Culture).TextInfo.ToTitleCase([string]$device.complianceState)
        "eas-activated"             = [bool]$device.easActivated
        "supervised"                = [bool]$device.isSupervised
        "encrypted"                 = [bool]$device.isEncrypted
    }
    if ($device.totalStorageSpaceInBytes) { $fields["storage-gb"]      = [string][int][math]::Round($device.totalStorageSpaceInBytes / 1gb, 0) }
    if ($device.freeStorageSpaceInBytes)  { $fields["free-storage-gb"] = [string][int][math]::Round($device.freeStorageSpaceInBytes / 1gb, 0) }
    $memoryGb = if ($device.physicalMemoryInBytes) { [int][math]::Round($device.physicalMemoryInBytes / 1gb, 0) }
                elseif ($inventory.Memory) { [int](ConvertTo-InventoryMemoryGb $inventory.Memory) } else { $null }
    if ($memoryGb) { $fields["memory-gb"] = [string]$memoryGb }

    # 'jailbroken' is a checkboxField (BOOL) on the Mobile Device template, but Intune reports
    # "True"/"False"/"Unknown". Sending "Unknown" fails the whole asset with
    # 400 "Not a valid string value: Unknown", so only set it when Intune actually knows.
    $jailBrokenText = [string]$device.jailBroken
    if ($jailBrokenText -in @("True", "False")) { $fields["jailbroken"] = [bool]::Parse($jailBrokenText) }

    # name-1 is capped at 25 characters by the template; over-long names are rejected outright.
    if ($fields["name-1"].Length -gt 25) { $fields["name-1"] = $fields["name-1"].Substring(0, 25) }

    $syncSet.Add([pscustomobject]@{
        AssetId    = [string]$assetIdByDeviceId[$device.id]
        DeviceName = [string]$device.deviceName
        Bucket     = $bucket
        BucketSource = $bucketSource
        Template   = $templateName
        TemplateId = $templateIds[$templateName]
        Upn        = [string]$device.userPrincipalName
        Fields     = $fields
    })
}

Write-Output ""
Write-Output "Indexing existing TopDesk assets..."
$assetIndex = Get-TdAssetIndex
Write-Output "Indexed $($assetIndex.Count) asset(s)."

# --------------------------------------------------------------------------------------------
# Servers - agentless first
# --------------------------------------------------------------------------------------------
# Identity comes from the platform hosting the machine, never from an in-guest agent. An agent can
# expire, be uninstalled, or be blocked while the machine keeps running - so letting the agent
# decide what exists produces mass false archives. Logs are joined afterwards purely to enrich.
#
# Claim order, most authoritative first:
#   1. vCenter      SmbiosUuid. The hypervisor is the authority on which VMs exist. Covers Linux.
#   2. AzureLocal   Stack HCI cluster nodes, hardware serial.
#   3. AzureVM      ARM vmId, which equals the guest SMBIOS UUID, so Linux VMs key without an agent.
#   4. vCenterHost  ESXi hypervisors. Azure exposes no serial for these, so hardware identity is
#                   carried as resource tags (SerialNumber / Make / Model / Cpu* / MemoryGB).
#   5. Arc          detectedProperties.serialNumber - reports VMware guests in TopDesk's exact
#                   "VMware-aa bb cc ..." format and physical machines as their hardware serial.
#
# Key rule: virtual machines key on SMBIOS UUID, physical
# machines on hardware serial.

function ConvertTo-AssetKey {
    # TopDesk stores a VMware UUID as "VMware-aa bb cc dd-...", vCenter returns the same value as a
    # bare GUID. Normalising both to lowercase hex lets them compare.
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    ($Value -replace '(?i)^vmware-', '' -replace '[\s\-]', '').ToLowerInvariant()
}

function Get-ShortHostName {
    # Arc and vCenter sometimes return an FQDN; every TopDesk asset uses the bare uppercase name.
    param([string] $Value)
    ((([string]$Value -split '\.')[0]).Trim()).ToUpperInvariant()
}

function ConvertTo-ServerListConfig {
    # Parses the HelpdeskSync-ServerExclusions variable ({"exclude":[...],"acceptMissing":[...]}).
    # Both lists hold short host names; matching is case-insensitive on the short name. A missing,
    # blank or malformed value yields empty lists - the sync then behaves as if no list existed.
    param([object] $Value)
    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $config = [pscustomobject]@{
        Exclude       = [System.Collections.Generic.HashSet[string]]::new($comparer)
        AcceptMissing = [System.Collections.Generic.HashSet[string]]::new($comparer)
    }
    if ($null -eq $Value) { return $config }
    $text = if ($Value -is [string]) { $Value } else { ConvertTo-Json -InputObject $Value -Depth 5 -Compress }
    if ([string]::IsNullOrWhiteSpace($text)) { return $config }
    try { $parsed = ConvertFrom-Json -InputObject $text -ErrorAction Stop }
    catch { Write-Warning "Server list variable is not valid JSON; ignoring it."; return $config }
    foreach ($listName in @("Exclude", "AcceptMissing")) {
        $property = $parsed.PSObject.Properties | Where-Object { $_.Name -ieq $listName } | Select-Object -First 1
        if (-not $property) { continue }
        foreach ($entry in @($property.Value)) {
            $short = Get-ShortHostName ([string]$entry)
            if ($short) { [void]$config.$listName.Add($short) }
        }
    }
    return $config
}

function Test-ExcludedServerName {
    # True when a machine name matches one of the configured wildcard patterns.
    param([string] $Name)
    foreach ($pattern in $excludedServerNamePatterns) { if ($Name -like $pattern) { return $true } }
    return $false
}

function Test-ServerListMember {
    param([System.Collections.Generic.HashSet[string]] $List, [string] $Name)
    if (-not $List -or $List.Count -eq 0 -or [string]::IsNullOrWhiteSpace($Name)) { return $false }
    return $List.Contains((Get-ShortHostName $Name))
}

# Config-driven server lists (short host names; never kept in the repo or logged). Missing variable = empty lists.
$serverListValue = $null
try { $serverListValue = Get-AutomationVariable -Name "HelpdeskSync-ServerExclusions" -ErrorAction Stop }
catch { Write-Output "HelpdeskSync-ServerExclusions variable not set; no server lists applied." }
$serverLists = ConvertTo-ServerListConfig $serverListValue
# TopDesk asset names (Asset IDs) of excluded servers, protected from the archive pass below.
$protectedAssetNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

function Invoke-ArmGraph {
    # Resource Graph caps a response at 1000 rows and hands back a $skipToken for the rest. An
    # unpaged query would silently return a PARTIAL estate, and machines missing from that list
    # look absent to the archive pass - so paging here is a correctness requirement, not a nicety.
    param([Parameter(Mandatory)][string] $Query)
    $rows = [System.Collections.Generic.List[object]]::new()
    $skipToken = $null
    $page = 0
    do {
        $request = @{ query = $Query; options = @{ '$top' = 1000 } }
        if ($skipToken) { $request.options['$skipToken'] = $skipToken }
        $response = Invoke-AzRestMethod -Method POST `
            -Path "/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01" `
            -Payload ($request | ConvertTo-Json -Depth 5)
        if ($response.StatusCode -ge 400) {
            throw "Resource Graph query failed (HTTP $($response.StatusCode)): $($response.Content)"
        }
        $body = $response.Content | ConvertFrom-Json
        $batch = @($body.data)
        if ($batch.Count) { $rows.AddRange([object[]]$batch) }
        $skipToken = $body.'$skipToken'
        $page++
    } while ($skipToken -and $page -lt 50)
    if ($skipToken) { throw "Resource Graph paging did not terminate after $page pages; refusing to continue on a partial estate." }
    $rows
}

function Get-VMwareInstanceHardware {
    # virtualMachineInstances/default is an extension resource: Resource Graph does not index it,
    # so it takes one ARM GET per VMware Arc machine. 404 means the VM is not enabled for VM
    # management (nothing to read) and is skipped quietly; any other failure warns once per machine.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Machines)
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($machine in $Machines) {
        $response = Invoke-AzRestMethod -Method GET -Path "$($machine.id)/providers/Microsoft.ConnectedVMwarevSphere/virtualMachineInstances/default?api-version=2023-12-01"
        if ($response.StatusCode -eq 404) { continue }
        if ($response.StatusCode -ge 400) {
            Write-Warning "Reading VMware instance for $($machine.name) failed (HTTP $($response.StatusCode))."
            continue
        }
        $props = ($response.Content | ConvertFrom-Json).properties
        $result.Add([pscustomobject]@{
            name        = [string]$props.infrastructureProfile.moName
            arcName     = [string]$machine.name
            smbiosUuid  = [string]$props.infrastructureProfile.smbiosUuid
            numCpus     = [string]$props.hardwareProfile.numCPUs
            memoryMb    = [string]$props.hardwareProfile.memorySizeMB
            macAddress  = [string]@($props.networkProfile.networkInterfaces)[0].macAddress
        })
    }
    $result
}

function Get-VCenterInventory {
    # InventoryItems are CHILD resources of the vCenter and are not indexed by Resource Graph, so
    # they have to be enumerated per vCenter over ARM.
    param([Parameter(Mandatory)][string] $VCenterId)
    $vms = [System.Collections.Generic.List[object]]::new()
    $next = "$VCenterId/InventoryItems?api-version=2023-12-01"
    $page = 0
    while ($next -and $page -lt 50) {
        $response = Invoke-AzRestMethod -Method GET -Path $next
        if ($response.StatusCode -ge 400) {
            Write-Warning "Reading inventory for $VCenterId failed (HTTP $($response.StatusCode)); its VMs will be missing from this run."
            break
        }
        $body = $response.Content | ConvertFrom-Json
        foreach ($item in @($body.value)) {
            if ([string]$item.kind -ne "VirtualMachine") { continue }
            $vms.Add([pscustomobject]@{
                MoName       = [string]$item.properties.moName
                SmbiosUuid   = [string]$item.properties.smbiosUuid
                OsName       = [string]$item.properties.osName
                PowerState   = [string]$item.properties.powerState
                ComputerName = [string]$item.properties.computerName
                # vCenter reports guest IPs even for machines with no agent at all.
                IpAddress    = @(@($item.properties.ipAddresses) | Where-Object { $_ -notmatch ':' })[0]
                # The ESXi host currently running this guest. Only the hypervisor knows this -
                # nothing inside the guest, and no Azure resource, reports where it is running.
                ParentHost   = Get-ShortHostName ([string]$item.properties.host.moName)
            })
        }
        $page++
        $next = if ($body.nextLink) { ([uri]$body.nextLink).PathAndQuery } else { $null }
    }
    $vms
}

if ($SkipServers) {
    Write-Output ""
    Write-Output "Server sync skipped (-SkipServers)."
}
else {
    Write-Output ""
    Write-Output "Collecting server inventory from agentless sources..."

    $subscriptionFilter = "| where subscriptionId !in ('" + ($excludedSubscriptionIds -join "','") + "')"

    $arcMachines = Invoke-ArmGraph "resources | where type =~ 'microsoft.hybridcompute/machines' $subscriptionFilter | project name, state = tostring(properties.status), osSku = tostring(properties.osSku), osVersion = tostring(properties.osVersion), osEdition = tostring(properties.osEdition), osType = tostring(properties.osType), manufacturer = tostring(properties.detectedProperties.manufacturer), model = tostring(properties.detectedProperties.model), serial = tostring(properties.detectedProperties.serialNumber), cores = tostring(properties.detectedProperties.coreCount), logicalCores = tostring(properties.detectedProperties.logicalCoreCount), tagCity = tostring(tags.City), tagDatacenter = tostring(tags.Datacenter), processor = tostring(properties.detectedProperties.processorNames), architecture = tostring(properties.detectedProperties.architecture), memoryGb = tostring(properties.detectedProperties.totalPhysicalMemoryInGigabytes), tpmVersion = tostring(properties.detectedProperties.tpm_SpecVersion), assetTag = tostring(properties.detectedProperties.smbiosAssetTag), macAddress = tostring(properties.networkProfile.networkInterfaces[0].macAddress), ipAddress = tostring(properties.networkProfile.networkInterfaces[0].ipAddresses[0].address), hypervisor = tostring(properties.detectedProperties.hypervisorType)"
    $azureVms    = Invoke-ArmGraph "resources | where type =~ 'microsoft.compute/virtualmachines' $subscriptionFilter | extend power = tostring(properties.extended.instanceView.powerState.displayStatus) | project name, id, state = power, os = tostring(properties.storageProfile.osDisk.osType), vmSize = tostring(properties.hardwareProfile.vmSize), vmId = tostring(properties.vmId), osDiskGb = tostring(properties.storageProfile.osDisk.diskSizeGB), tagCity = tostring(tags.City), tagDatacenter = tostring(tags.Datacenter), location = tolower(tostring(location)), subscriptionId"
    # An Azure VM keeps its MAC and private IP on the NIC resource, not the VM.
    $azureNics   = Invoke-ArmGraph "resources | where type =~ 'microsoft.network/networkinterfaces' $subscriptionFilter | project vmId = tolower(tostring(properties.virtualMachine.id)), macAddress = tostring(properties.macAddress), ipAddress = tostring(properties.ipConfigurations[0].properties.privateIPAddress)"
    $hciClusters = Invoke-ArmGraph "resources | where type =~ 'microsoft.azurestackhci/clusters' $subscriptionFilter | project clusterName = name, firstNode = tostring(properties.reportedProperties.nodes[0].name)"
    $hciNodes    = Invoke-ArmGraph "resources | where type =~ 'microsoft.azurestackhci/clusters' $subscriptionFilter | mv-expand node = properties.reportedProperties.nodes | project name = tostring(node.name), serial = tostring(node.serialNumber), model = tostring(node.model), manufacturer = tostring(node.manufacturer), cores = tostring(node.coreCount), memoryGb = tostring(node.memoryInGiB), osVersion = tostring(node.osVersion)"
    $esxiHosts   = Invoke-ArmGraph "resources | where type =~ 'microsoft.connectedvmwarevsphere/hosts' $subscriptionFilter | project moName = tostring(properties.moName), serial = tostring(tags.SerialNumber), make = tostring(tags.Make), model = tostring(tags.Model), cpuModel = tostring(tags.CpuModel), cores = tostring(tags.CpuCores), memoryGb = tostring(tags.MemoryGB)"
    $vCenters    = Invoke-ArmGraph "resources | where type =~ 'microsoft.connectedvmwarevsphere/vcenters' $subscriptionFilter | project name, id"
    # Hardware for vCenter VMs. InventoryItems carry no CPU, memory or MAC, but a VM that has been
    # enabled in Azure has a virtualMachineInstances/default extension resource on its Arc machine
    # (kind=VMware) that does. Enrichment only - last in line for each field.
    $vmwareArcMachines = @()
    $vsphereVms = @()
    try {
        $vmwareArcMachines = @(Invoke-ArmGraph "resources | where type =~ 'microsoft.hybridcompute/machines' and kind =~ 'VMware' $subscriptionFilter | project id, name")
        $vsphereVms = @(Get-VMwareInstanceHardware -Machines $vmwareArcMachines)
    }
    catch {
        Write-Warning "vSphere VM hardware lookup failed ($($_.Exception.Message)); vCenter VMs will sync without CPU/memory/MAC fallbacks."
    }

    $vCenterVms = [System.Collections.Generic.List[object]]::new()
    foreach ($vCenter in $vCenters) {
        $found = @(Get-VCenterInventory -VCenterId ([string]$vCenter.id))
        Write-Output ("  vCenter {0,-22} {1} VM(s)" -f $vCenter.name, $found.Count)
        if ($found.Count) { $vCenterVms.AddRange([object[]]$found) }
    }
    Write-Output ("  Arc {0}, Azure VMs {1}, Azure Local nodes {2}, ESXi hosts {3}, vCenter VMs {4}" -f `
        $arcMachines.Count, $azureVms.Count, $hciNodes.Count, $esxiHosts.Count, $vCenterVms.Count)

    # Resource Graph does not error when the caller lacks Reader - it returns nothing. Without this
    # guard a permissions regression would look like "every server has disappeared" and the archive
    # pass would try to retire the whole estate.
    $agentlessTotal = $arcMachines.Count + $azureVms.Count + $hciNodes.Count + $vCenterVms.Count
    if ($agentlessTotal -eq 0) {
        throw ("No servers returned from ANY agentless source (Arc, Azure VM, Azure Local, vCenter). " +
               "This is far more likely to be a permissions or connectivity failure than an empty estate - " +
               "the runbook's managed identity needs Reader on the subscriptions holding these resources. " +
               "Aborting so the archive pass cannot retire live servers.")
    }

    # --- server inventory, joined for enrichment only -----------------------------------------
    $serverInventoryQuery = @"
$serverTable
| where TimeGenerated > ago(45d)
| summarize arg_max(TimeGenerated, *) by ComputerName
"@
    $serverInventory = @()
    try {
        $serverInventory = @((Invoke-AzOperationalInsightsQuery -WorkspaceId $workspaceId -Query $serverInventoryQuery -ErrorAction Stop).Results)
    }
    catch {
        # Enrichment only - a missing table must not stop identity-bearing sources from syncing.
        Write-Warning "Server inventory query failed ($($_.Exception.Message)); servers will sync with platform data only."
    }
    $serverInventory = @($serverInventory | Where-Object { -not (Test-ExcludedServerName $_.ComputerName) })

    $inventoryByKey  = @{}
    $inventoryByHost = @{}
    foreach ($row in $serverInventory) {
        $inventoryByHost[(Get-ShortHostName $row.ComputerName)] = $row
        # A VMware guest reports its VMware UUID as SerialNumber; an Azure VM reports SMBIOSUUID
        # (which equals vmId) plus a separate dashed serial. Index both so either can match.
        foreach ($candidate in @($row.SerialNumber, $row.SMBIOSUUID)) {
            $key = ConvertTo-AssetKey $candidate
            if ($key -and -not $inventoryByKey.ContainsKey($key)) { $inventoryByKey[$key] = $row }
        }
    }
    Write-Output ("  Server inventory rows joined for enrichment: {0}" -f $serverInventory.Count)

    # --- build the device union ----------------------------------------------------------------
    $serverDevices = [ordered]@{}
    $claimedHosts  = @{}
    $collidingKeys = [System.Collections.Generic.List[string]]::new()

    function Add-ServerDevice {
        param([string] $Key, [string] $MachineName, [string] $Source, [hashtable] $Data)
        $shortName = Get-ShortHostName $MachineName
        $id = if ($Key) { $Key } else { "HOST:$shortName" }
        if ($serverDevices.Contains($id)) {
            # A key already claimed by the SAME hostname is the normal merge path - one machine seen
            # by several sources. A different hostname on the same key means two machines are
            # reporting one hardware identity (a cloned VM whose SMBIOS UUID was duplicated), and
            # one of them is about to be dropped silently. Say so.
            $claimed = $serverDevices[$id]
            if ($shortName -and [string]$claimed.Hostname -ne $shortName) {
                $collidingKeys.Add("Asset ID '$($claimed.AssetId)': kept $($claimed.Hostname) [$($claimed.Source)], dropped $shortName [$Source]")
            }
            return
        }
        # A keyless record is an Arc onboarding stub - no detectedProperties, no vmUuid. Its only
        # field is an Azure-assigned registration id, which is not hardware identity. Folding it
        # into the keyed row discards nothing.
        if (-not $Key -and $claimedHosts.ContainsKey($shortName)) { return }
        $claimedHosts[$shortName] = $true
        $Data["Key"] = $Key
        $Data["Hostname"] = $shortName
        $Data["Source"] = $Source
        $serverDevices[$id] = $Data
    }

    # Arc reports a VMware UUID as a "VMware-aa bb ..." string. vCenter returns the same
    # value as a bare GUID, so where Arc also sees the machine take Arc's spelling and keep newly
    # created assets consistent with the ones already there.
    $arcSerialByKey = @{}
    foreach ($machine in $arcMachines) {
        $key = ConvertTo-AssetKey $machine.serial
        if ($key -and -not $arcSerialByKey.ContainsKey($key)) { $arcSerialByKey[$key] = [string]$machine.serial }
    }

    foreach ($vm in $vCenterVms) {
        $key = ConvertTo-AssetKey $vm.SmbiosUuid
        $assetId = if ($key -and $arcSerialByKey.ContainsKey($key)) { $arcSerialByKey[$key] } else { [string]$vm.SmbiosUuid }
        Add-ServerDevice -Key $key -MachineName $vm.MoName -Source "vCenter" -Data @{
            AssetId = $assetId; DeviceType = "Virtual Server"; Manufacturer = "VMware, Inc."
            Model = ""; OperatingSystem = [string]$vm.OsName; OsVersion = ""; Processor = ""
            MemoryGb = ""; Cores = "" }
    }
    foreach ($node in $hciNodes) {
        Add-ServerDevice -Key (ConvertTo-AssetKey $node.serial) -MachineName $node.name -Source "AzureLocal" -Data @{
            AssetId = [string]$node.serial; DeviceType = "Physical Server"; Manufacturer = [string]$node.manufacturer
            Model = [string]$node.model; OperatingSystem = "Azure Local"; OsVersion = [string]$node.osVersion
            Processor = ""; MemoryGb = [string]$node.memoryGb; Cores = [string]$node.cores }
    }
    foreach ($vm in ($azureVms | Where-Object { -not (Test-ExcludedServerName $_.name) })) {
        Add-ServerDevice -Key (ConvertTo-AssetKey $vm.vmId) -MachineName $vm.name -Source "AzureVM" -Data @{
            AssetId = [string]$vm.vmId; DeviceType = "Virtual Server"; Manufacturer = "Microsoft"
            Model = [string]$vm.vmSize; OperatingSystem = [string]$vm.os; OsVersion = ""; Processor = ""
            MemoryGb = ""; Cores = "" }
    }
    foreach ($esxi in ($esxiHosts | Where-Object { $_.serial })) {
        Add-ServerDevice -Key (ConvertTo-AssetKey $esxi.serial) -MachineName $esxi.moName -Source "vCenterHost" -Data @{
            AssetId = [string]$esxi.serial; DeviceType = "Physical Server"; Manufacturer = [string]$esxi.make
            Model = [string]$esxi.model; OperatingSystem = "VMware ESXi"; OsVersion = ""
            Processor = [string]$esxi.cpuModel; MemoryGb = [string]$esxi.memoryGb; Cores = [string]$esxi.cores }
    }
    foreach ($machine in ($arcMachines | Where-Object { -not (Test-ExcludedServerName $_.name) -and $_.serial -and $_.serial -ne 'None' })) {
        $isVirtual = [string]$machine.manufacturer -match 'VMware|Microsoft Corporation|Xen|QEMU|innotek'
        Add-ServerDevice -Key (ConvertTo-AssetKey $machine.serial) -MachineName $machine.name -Source "Arc" -Data @{
            AssetId = [string]$machine.serial; DeviceType = $(if ($isVirtual) { "Virtual Server" } else { "Physical Server" })
            Manufacturer = [string]$machine.manufacturer; Model = [string]$machine.model
            OperatingSystem = [string]$machine.osSku; OsVersion = [string]$machine.osVersion
            Processor = ""; MemoryGb = ""; Cores = [string]$machine.cores }
    }
    foreach ($machine in ($arcMachines | Where-Object { -not (Test-ExcludedServerName $_.name) -and (-not $_.serial -or $_.serial -eq 'None') })) {
        Add-ServerDevice -Key "" -MachineName $machine.name -Source "Arc (stub)" -Data @{
            AssetId = ""; DeviceType = "Server"; Manufacturer = ""; Model = ""
            OperatingSystem = [string]$machine.osSku; OsVersion = [string]$machine.osVersion
            Processor = ""; MemoryGb = ""; Cores = "" }
    }

    # --- attribute sources, indexed by key AND hostname ---------------------------------------
    # Winning the identity race does not make a source the best answer for every FIELD. A VM claimed
    # by vCenter (which knows it exists, but reports almost no hardware) is very often the same
    # machine Arc has full detectedProperties for. Index every source independently so each field
    # can take the richest value available rather than whatever the claiming source happened to hold.
    function Add-Lookup {
        param([hashtable] $ByKey, [hashtable] $ByHost, [string] $Key, [string] $HostName, [object] $Value)
        if ($Key -and -not $ByKey.ContainsKey($Key)) { $ByKey[$Key] = $Value }
        $short = Get-ShortHostName $HostName
        if ($short -and -not $ByHost.ContainsKey($short)) { $ByHost[$short] = $Value }
    }

    $arcByKey = @{}; $arcByHost = @{}
    foreach ($machine in $arcMachines) {
        Add-Lookup $arcByKey $arcByHost (ConvertTo-AssetKey $machine.serial) $machine.name $machine
    }
    $vcByKey = @{}; $vcByHost = @{}
    foreach ($vm in $vCenterVms) {
        Add-Lookup $vcByKey $vcByHost (ConvertTo-AssetKey $vm.SmbiosUuid) $vm.MoName $vm
    }
    $nicByVmId = @{}
    foreach ($nic in $azureNics) {
        $owner = [string]$nic.vmId
        if ($owner -and -not $nicByVmId.ContainsKey($owner)) { $nicByVmId[$owner] = $nic }
    }
    $azureVmByKey = @{}; $azureVmByHost = @{}
    foreach ($vm in $azureVms) {
        Add-Lookup $azureVmByKey $azureVmByHost (ConvertTo-AssetKey $vm.vmId) $vm.name $vm
    }

    $vsphereByKey = @{}; $vsphereByHost = @{}
    foreach ($vm in $vsphereVms) {
        Add-Lookup -ByKey $vsphereByKey -ByHost $vsphereByHost -Key (ConvertTo-AssetKey $vm.smbiosUuid) -HostName $vm.name -Value $vm
        Add-Lookup -ByKey $vsphereByKey -ByHost $vsphereByHost -Key "" -HostName $vm.arcName -Value $vm
    }

    function Get-Attribute {
        # First non-empty value wins. "0", "unknown" and "None" are placeholders, not data.
        param([object[]] $Candidates)
        foreach ($candidate in $Candidates) {
            if ($null -eq $candidate) { continue }
            $text = ([string]$candidate).Trim()
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            if ($text -in @("0", "unknown", "Unknown", "None", "No Asset Tag")) { continue }
            return $text
        }
        return ""
    }

    function ConvertTo-MemoryGbText {
        # Whole GB, except below 1 GB: a 512 MB guest is 0.5 GB, and rounding that to a whole number
        # gives "0" (banker's rounding), which Get-Attribute discards as a placeholder - the memory
        # field would then be blank for every 512 MB VM. Keep two decimals there instead.
        param([double] $Gb)
        if ($Gb -le 0) { return "" }
        if ($Gb -lt 1) { return ([math]::Round($Gb, 2)).ToString([cultureinfo]::InvariantCulture) }
        [string][int][math]::Round($Gb, 0)
    }

    function ConvertFrom-JsonColumn {
        # Log Analytics dynamic columns arrive as JSON text, and collapse to a single object rather
        # than a one-element array when only one row exists.
        param([object] $Value)
        if ($null -eq $Value) { return @() }
        $text = [string]$Value
        if ([string]::IsNullOrWhiteSpace($text)) { return @() }
        try { return @($text | ConvertFrom-Json) } catch { return @() }
    }

    # Azure VMs with no agent data: vCPU count and memory come from the VM size. Resource SKUs are
    # listed per subscription and location; the catalogue is the same for every subscription, so one
    # call per location is cached and reused. Read-only; failure only means no fallback.
    $skuCache = @{}
    function Get-AzureVmSizeSpec {
        param([string] $SubscriptionId, [string] $Location, [string] $VmSize)
        if ([string]::IsNullOrWhiteSpace($VmSize) -or [string]::IsNullOrWhiteSpace($Location) -or [string]::IsNullOrWhiteSpace($SubscriptionId)) { return $null }
        if (-not $skuCache.ContainsKey($Location)) {
            $sizes = @{}
            $next = "/subscriptions/$SubscriptionId/providers/Microsoft.Compute/skus?api-version=2021-07-01&`$filter=" + [uri]::EscapeDataString("location eq '$Location'")
            $page = 0
            while ($next -and $page -lt 100) {
                $response = Invoke-AzRestMethod -Method GET -Path $next
                if ($response.StatusCode -ge 400) {
                    Write-Warning "Reading VM sizes for $Location failed (HTTP $($response.StatusCode)); Azure VMs there get no size-based CPU/memory."
                    break
                }
                $body = $response.Content | ConvertFrom-Json
                foreach ($sku in @($body.value)) {
                    if ([string]$sku.resourceType -ne "virtualMachines") { continue }
                    $cpu = [string](@($sku.capabilities | Where-Object { $_.name -eq "vCPUs" })[0].value)
                    $mem = [string](@($sku.capabilities | Where-Object { $_.name -eq "MemoryGB" })[0].value)
                    if ($cpu -and -not $sizes.ContainsKey([string]$sku.name)) { $sizes[[string]$sku.name] = @{ Cpu = $cpu; Memory = $mem } }
                }
                $page++
                $next = if ($body.nextLink) { ([uri]$body.nextLink).PathAndQuery } else { $null }
            }
            $skuCache[$Location] = $sizes
        }
        $skuCache[$Location][$VmSize]
    }

    # --- site resolution -----------------------------------------------------------------------
    # The site field is a suggestField: it takes the unid of an asset on its own site template,
    # not text. That template id is read from the field definition rather than hard-coded, so
    # editing the site list in TopDesk cannot silently break the mapping.
    $siteIdByName = @{}
    try {
        $serverTemplate = (Invoke-TdApi -Path "/tas/api/assetmgmt/templates/$($templateIds['Server'])").Data
        $siteTemplateId = [string]$serverTemplate.fields.site.properties.templateId
        if ($siteTemplateId) {
            # A dropdown-backing template answers with the option shape - 'text' and 'id' - not the
            # asset shape ('name' and 'unid'). The label is already in the list, so no per-option
            # fetch is needed; the fallbacks keep this working if the shape ever changes.
            $siteAssets = @((Invoke-TdApi -Path "/tas/api/assetmgmt/assets?templateId=$siteTemplateId&fields=name&pageSize=200&archived=false").Data.dataSet)
            foreach ($siteAsset in $siteAssets) {
                $siteName = [string]$(if ($siteAsset.text) { $siteAsset.text } else { $siteAsset.name })
                $siteUnid = [string]$(if ($siteAsset.id) { $siteAsset.id } else { $siteAsset.unid })
                if ($siteName -and $siteUnid) { $siteIdByName[$siteName.Trim().ToLowerInvariant()] = $siteUnid }
            }
        }
    }
    catch {
        Write-Warning "Could not read the site option list ($($_.Exception.Message)); the site field will be left unset."
    }
    Write-Output ("  Site options resolved: {0}" -f $siteIdByName.Count)

    # Azure tags do not always spell a site the way TopDesk does ($siteAliases). Hostname prefixes
    # ($sitePrefixes) are the last resort for a machine that carries no location tag.

    # Azure Local guests are Hyper-V VMs on a Stack HCI cluster. Azure publishes no node placement
    # for them - parentClusterResourceId is empty and there are no virtualMachineInstances
    # resources - so the CLUSTER is the most precise honest answer. With live
    # migration a node would be unstable anyway. Clusters are matched to guests by the leading
    # characters of the hostname ($clusterPrefixLength), which assumes hostnames start with a site
    # code and that a site has at most one cluster.
    $hciClusterByPrefix = @{}
    foreach ($cluster in $hciClusters) {
        $clusterPrefix = Get-ShortHostName $cluster.firstNode
        if ($clusterPrefix.Length -ge $clusterPrefixLength) { $hciClusterByPrefix[$clusterPrefix.Substring(0, $clusterPrefixLength)] = [string]$cluster.clusterName }
    }

    function Resolve-ParentHost {
        param([string] $HostName, [string] $VCenterHost, [string] $Hypervisor)
        if ($VCenterHost) { return $VCenterHost }
        if ($Hypervisor -eq 'Hyper-V' -and $HostName.Length -ge $clusterPrefixLength) {
            $prefix = $HostName.Substring(0, $clusterPrefixLength)
            if ($hciClusterByPrefix.ContainsKey($prefix)) { return $hciClusterByPrefix[$prefix] }
        }
        return ''
    }

    function Resolve-SiteId {
        param([string] $HostName, [string] $TagCity, [string] $TagDatacenter, [string] $Source)
        # An Azure VM has no site of its own - it belongs to a cloud. Give it the configured site
        # option (sites.azureVmSite), when one is set and TopDesk has it.
        if ($Source -eq 'AzureVM' -and $azureVmSiteName -and $siteIdByName.ContainsKey($azureVmSiteName)) {
            return $siteIdByName[$azureVmSiteName]
        }
        foreach ($candidate in @($TagCity, $TagDatacenter)) {
            if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
            $key = $candidate.Trim().ToLowerInvariant()
            if ($siteAliases.ContainsKey($key)) { $key = $siteAliases[$key] }
            if ($siteIdByName.ContainsKey($key)) { return $siteIdByName[$key] }
        }
        foreach ($prefix in $sitePrefixes.Keys) {
            if ($HostName -like "$prefix*") {
                $key = $sitePrefixes[$prefix]
                if ($siteIdByName.ContainsKey($key)) { return $siteIdByName[$key] }
            }
        }
        return ""
    }
    # --- turn devices into sync items ----------------------------------------------------------
    # The same machine can be spelled differently by different sources: vCenter returns a bare
    # GUID such as aabbccdd-0011-... where TopDesk stores the VMware form VMware-aa bb cc dd-...
    # Asset lookup is an exact string match on the Asset ID, so sending our spelling for a machine
    # TopDesk already holds would create a DUPLICATE and leave the original to be archived.
    # Index the existing names by normalised key and always reuse the name already on file.
    $assetNameByKey = @{}
    foreach ($assetName in $assetIndex.Keys) {
        $normalised = ConvertTo-AssetKey $assetName
        if ($normalised -and -not $assetNameByKey.ContainsKey($normalised)) { $assetNameByKey[$normalised] = [string]$assetName }
    }

    $serverTemplateId = $templateIds["Server"]
    $serverCounts = [ordered]@{ queued = 0; excludedClient = 0; excludedInfra = 0; noKey = 0; excludedConfig = 0 }
    # One row per queued server for the missing-field summary below (no host names kept).
    $serverFieldRows = [System.Collections.Generic.List[object]]::new()

    foreach ($id in $serverDevices.Keys) {
        $device = $serverDevices[$id]
        $inventory = if ($device.Key -and $inventoryByKey.ContainsKey($device.Key)) { $inventoryByKey[$device.Key] }
                     elseif ($inventoryByHost.ContainsKey($device.Hostname)) { $inventoryByHost[$device.Hostname] }
                     else { $null }
        $osText = if ($inventory -and $inventory.OSName) { [string]$inventory.OSName } else { [string]$device.OperatingSystem }

        # Not everything a hypervisor hosts is a server asset.
        #   vCLS-*     vSphere Cluster Services agents, created and destroyed by vCenter itself.
        #   client OS  Windows 10/11 guests are workstations owned by the Intune sync above. A
        #              TopDesk Asset ID is unique across ALL templates, so importing one here
        #              collides with its existing Workstation asset and the write is rejected.
        # Config exclusions (managed elsewhere, decommissioned): not queued, and their existing TopDesk asset is
        # shielded from the archive pass - by the key-resolved asset name when a source still sees
        # the machine, and by host name in the reconciliation step for the ones no source sees.
        if (Test-ServerListMember $serverLists.Exclude ([string]$device.Hostname)) {
            $serverCounts.excludedConfig++
            if ($device.Key -and $assetNameByKey.ContainsKey($device.Key)) { [void]$protectedAssetNames.Add([string]$assetNameByKey[$device.Key]) }
            if ($device.AssetId) { [void]$protectedAssetNames.Add([string]$device.AssetId) }
            continue
        }
        if ($device.Hostname -like 'VCLS-*') { $serverCounts.excludedInfra++; continue }
        if ($osText -match 'Windows 1[01]') { $serverCounts.excludedClient++; continue }
        if (-not $device.Key) { $serverCounts.noKey++; continue }

        $assetId = if ($assetNameByKey.ContainsKey($device.Key)) { $assetNameByKey[$device.Key] } else { [string]$device.AssetId }

        # Gather every source that knows this machine, whichever one claimed the identity.
        $arcData = if ($device.Key -and $arcByKey.ContainsKey($device.Key)) { $arcByKey[$device.Key] }
                   elseif ($arcByHost.ContainsKey($device.Hostname)) { $arcByHost[$device.Hostname] } else { $null }
        $vcData  = if ($device.Key -and $vcByKey.ContainsKey($device.Key)) { $vcByKey[$device.Key] }
                   elseif ($vcByHost.ContainsKey($device.Hostname)) { $vcByHost[$device.Hostname] } else { $null }
        $azData  = if ($device.Key -and $azureVmByKey.ContainsKey($device.Key)) { $azureVmByKey[$device.Key] }
                   elseif ($azureVmByHost.ContainsKey($device.Hostname)) { $azureVmByHost[$device.Hostname] } else { $null }
        $nicData = if ($azData -and $nicByVmId.ContainsKey(([string]$azData.id).ToLowerInvariant())) { $nicByVmId[([string]$azData.id).ToLowerInvariant()] } else { $null }

        # Fallback hardware, consulted only after every richer source (see Get-Attribute order).
        $vsData = if ($device.Key -and $vsphereByKey.ContainsKey($device.Key)) { $vsphereByKey[$device.Key] }
                  elseif ($vsphereByHost.ContainsKey($device.Hostname)) { $vsphereByHost[$device.Hostname] } else { $null }
        $vsCpuText = if ($vsData -and [int]$vsData.numCpus -gt 0) { "$([int]$vsData.numCpus) vCPU" } else { "" }
        $vsMemGb   = if ($vsData) { ConvertTo-MemoryGbText ([double]$vsData.memoryMb / 1024) } else { "" }
        $azSpec = if ($azData -and -not $inventory -and -not $arcData) {
                      Get-AzureVmSizeSpec -SubscriptionId ([string]$azData.subscriptionId) -Location ([string]$azData.location) -VmSize ([string]$azData.vmSize)
                  } else { $null }
        $azCpuText = if ($azSpec) { "$([int]$azSpec.Cpu) vCPU" } else { "" }
        $azMemGb   = if ($azSpec -and $azSpec.Memory) { ConvertTo-MemoryGbText ([double]::Parse([string]$azSpec.Memory, [cultureinfo]::InvariantCulture)) } else { "" }

        # The agent keeps MAC/IP and volumes inside JSON columns rather than flat fields.
        $adapters = ConvertFrom-JsonColumn $inventory.NetworkAdapters
        $primaryAdapter = @($adapters | Where-Object { $_.NetIPv4Adress })[0]
        # C: first - the template's primary storage slot should be the system drive.
        $volumes = @(ConvertFrom-JsonColumn $inventory.Volumes |
                     Sort-Object @{ Expression = { if ([string]$_.Drive -eq "C:") { 0 } else { 1 } } }, Drive)

        $fields = @{
            "name-1"        = [string]$device.Hostname
            "serial-number" = $assetId
            "device-type"   = [string]$device.DeviceType
            "manufacturer"  = Get-Attribute @($inventory.Manufacturer, $arcData.manufacturer, $device.Manufacturer)
            "model"         = Get-Attribute @($inventory.Model, $arcData.model, $device.Model, $azData.vmSize)
            "processor"     = Get-Attribute @($inventory.CPUName, $arcData.processor, $device.Processor, $vsCpuText, $azCpuText)
            "memory-gb"     = Get-Attribute @((ConvertTo-InventoryMemoryGb $inventory.Memory), $arcData.memoryGb, $device.MemoryGb, $vsMemGb, $azMemGb)
            # Physical cores, not logical - core-based licensing (Windows Server, SQL) counts
            # sockets x cores, and hyperthreading would double the number for free.
            "processor-cores" = Get-Attribute @($inventory.CPUCores, $arcData.cores, $device.Cores)
            # Filled only when TopDesk has nothing - see $fillOnlyIfEmptyFields.
            "site"          = Resolve-SiteId -HostName $device.Hostname -Source ([string]$device.Source) `
                                  -TagCity (Get-Attribute @($arcData.tagCity, $azData.tagCity)) `
                                  -TagDatacenter (Get-Attribute @($arcData.tagDatacenter, $azData.tagDatacenter))
            # Which hypervisor a guest runs on. vCenter is the only source: the guest itself cannot
            # see its host, and Azure does not expose the physical host behind a VM - so Azure VMs
            # and the hypervisors themselves are correctly left blank.
            "parent-host"   = Resolve-ParentHost -HostName $device.Hostname -VCenterHost ([string]$vcData.ParentHost) -Hypervisor ([string]$arcData.hypervisor)
            "operating-system"         = Get-Attribute @($inventory.OSName, $arcData.osSku, $device.OperatingSystem)
            "operating-system-version" = Get-Attribute @($inventory.WindowsVersion, $arcData.osVersion, $device.OsVersion)
            "processor-architecture"   = Get-Attribute @($inventory.SystemArchitecture, $arcData.architecture)
            "tpm-version"              = Get-Attribute @($arcData.tpmVersion)
            # vCenter supplies an IP for guests that run no agent at all, which is the only way
            # Linux guests get one.
            "mac-address"   = Get-Attribute @($primaryAdapter.MacAddress, $arcData.macAddress, $nicData.macAddress, $vsData.macAddress)
            "ip-address"    = Get-Attribute @($primaryAdapter.NetIPv4Adress, $arcData.ipAddress, $vcData.IpAddress, $nicData.ipAddress)
        }

        # The template carries three storage slots; the agent reports every mounted volume.
        $storageFields = @(
            @{ Size = "storage-gb";           Free = "free-storage-gb" }
            @{ Size = "secondary-storage-gb"; Free = "free-secondary-storage-gb" }
            @{ Size = "third-storage-gb";     Free = "free-third-storage-gb" }
        )
        for ($slot = 0; $slot -lt $storageFields.Count -and $slot -lt $volumes.Count; $slot++) {
            $volume = $volumes[$slot]
            if ($null -eq $volume.SizeGB) { continue }
            $fields[$storageFields[$slot].Size] = [string][int][math]::Round([double]$volume.SizeGB, 0)
            $fields[$storageFields[$slot].Free] = [string][int][math]::Round([double]$volume.FreeGB, 0)
        }
        # No agent on the box, but Azure still knows how big its OS disk is.
        if (-not $volumes.Count -and $azData -and $azData.osDiskGb) {
            $fields["storage-gb"] = [string]$azData.osDiskGb
        }

        if ($fields["name-1"].Length -gt 25) { $fields["name-1"] = $fields["name-1"].Substring(0, 25) }

        $syncSet.Add([pscustomobject]@{
            AssetId    = $assetId
            DeviceName = [string]$device.Hostname
            Bucket     = "Servers"
            Template   = "Server"
            TemplateId = $serverTemplateId
            Upn        = ""
            Fields     = $fields
        })
        $serverCounts.queued++

        $serverFieldRows.Add([pscustomobject]@{
            Source     = switch ([string]$device.Source) {
                "vCenter"      { "vCenter VM" }
                "AzureVM"      { "Azure VM" }
                "AzureLocal"   { "Azure Local" }
                "vCenterHost"  { "ESXi" }
                "Arc"          { "Arc" }
                "Arc (stub)"   { "Arc" }
                default        { "Other" }
            }
            OsFamily   = if ($osText -match 'Windows') { "Windows" }
                         elseif ($osText -match 'Linux|Ubuntu|Red Hat|RHEL|CentOS|SUSE|Debian|Oracle|Rocky|Alma|ESXi') { "Linux" }
                         else { "unknown" }
            Enriched   = [bool]$inventory
            AcceptMissing = (Test-ServerListMember $serverLists.AcceptMissing ([string]$device.Hostname))
            MissingCpu = [string]::IsNullOrWhiteSpace([string]$fields["processor"])
            MissingMem = [string]::IsNullOrWhiteSpace([string]$fields["memory-gb"])
            MissingMac = [string]::IsNullOrWhiteSpace([string]$fields["mac-address"])
        })
    }

    if ($collidingKeys.Count) {
        Write-Warning "$($collidingKeys.Count) server(s) shared a hardware key with another machine and were dropped so the Asset ID stays unique:"
        foreach ($collision in $collidingKeys) { Write-Warning "    $collision" }
    }
    Write-Output ("  Servers queued {0}; excluded {1} client-OS, {2} vSphere infrastructure; {3} with no hardware key." -f `
        $serverCounts.queued, $serverCounts.excludedClient, $serverCounts.excludedInfra, $serverCounts.noKey)

    # Missing-field summary for the queued servers. Counts only - no host names. Runs before any
    # TopDesk write, so it also appears in WhatIfMode.
    Write-Output "  Servers excluded by config: $($serverCounts.excludedConfig)"
    $acceptedMissing = @($serverFieldRows | Where-Object { $_.AcceptMissing })
    Write-Output "  Servers with accepted missing fields: $($acceptedMissing.Count)"
    $serverFieldRows = [System.Collections.Generic.List[object]]::new([object[]]@($serverFieldRows | Where-Object { -not $_.AcceptMissing }))
    $missingCpu = @($serverFieldRows | Where-Object { $_.MissingCpu }).Count
    $missingMem = @($serverFieldRows | Where-Object { $_.MissingMem }).Count
    $missingMac = @($serverFieldRows | Where-Object { $_.MissingMac }).Count
    Write-Output ("  Server missing-field summary: {0} queued ({1} accepted-missing left out); missing CPU {2}, memory {3}, MAC {4}." -f `
        $serverCounts.queued, $acceptedMissing.Count, $missingCpu, $missingMem, $missingMac)
    Write-Output "  Missing fields by source / OS family / enriched from inventory:"
    Write-Output ("    {0,-12} {1,-8} {2,-9} {3,6} {4,5} {5,6} {6,5}" -f "Source", "OS", "Enriched", "Count", "CPU", "Memory", "MAC")
    $serverFieldRows | Group-Object Source, OsFamily, Enriched | Sort-Object Name | ForEach-Object {
        $rows = @($_.Group)
        Write-Output ("    {0,-12} {1,-8} {2,-9} {3,6} {4,5} {5,6} {6,5}" -f `
            $rows[0].Source, $rows[0].OsFamily, $(if ($rows[0].Enriched) { "yes" } else { "no" }), $rows.Count,
            @($rows | Where-Object { $_.MissingCpu }).Count, @($rows | Where-Object { $_.MissingMem }).Count,
            @($rows | Where-Object { $_.MissingMac }).Count)
    }
}

Write-Output ""
Write-Output "Devices to sync: $($syncSet.Count) (hardware back-filled for $backfilled)"
$syncSet | Group-Object Template | Sort-Object Name | ForEach-Object { Write-Output ("  {0,-14} {1}" -f $_.Name, $_.Count) }
Write-Output ("Bucket resolved from: inventory chassis {0}, Graph chassis {1}, model pattern {2}, platform {3}." -f `
    $deviceTypeSourceCounts.Inventory, $deviceTypeSourceCounts.Graph, $deviceTypeSourceCounts.ModelPattern, $deviceTypeSourceCounts.Platform)

# --------------------------------------------------------------------------------------------
# Sync
# --------------------------------------------------------------------------------------------

$counters   = [ordered]@{ created = 0; updated = 0; unarchived = 0; retemplated = 0; conflict = 0; failed = 0; assigned = 0; assignFailed = 0 }
$conflicts  = [System.Collections.Generic.List[string]]::new()
$failures   = [System.Collections.Generic.List[string]]::new()
$unassigned = [System.Collections.Generic.List[string]]::new()
$syncedIds  = @{}
$templateCorrections = 0

foreach ($item in $syncSet) {
    $existing = $assetIndex[$item.AssetId]
    $outcome  = Save-TdAsset -AssetId $item.AssetId -TemplateId $item.TemplateId -Fields $item.Fields -ExistingRow $existing

    # --- template conflict: correct on the fly when it is safe to ---------------------------
    if ($outcome.Action -eq "conflict") {
        $existingTemplateId   = [string]$existing.type_id
        $existingTemplateName = if ($templateNameById.ContainsKey($existingTemplateId)) { $templateNameById[$existingTemplateId] } else { $existingTemplateId }
        $blocker = Get-TemplateCorrectionBlocker -NewTemplateName $item.Template -ExistingTemplateName $existingTemplateName `
            -BucketSource ([string]$item.BucketSource) -CorrectionsSoFar $templateCorrections -MaxCorrections $MaxTemplateCorrections
        $oldName = $null
        if (-not $blocker) {
            try {
                $oldName = Get-OldAssetName -AssetId $item.AssetId -IsTaken {
                    param($name)
                    $assetIndex.ContainsKey($name) -or [bool](Find-TdAssetByName -Name $name)
                }
                if (-not $oldName) { $blocker = "no free '$($item.AssetId)-OLD' name (tried -OLD to -OLD9)" }
            }
            catch { $blocker = "could not check for a free -OLD name: $($_.Exception.Message)" }
        }

        if ($blocker) {
            $outcome.Detail = "$($outcome.Detail) Not corrected automatically: $blocker."
        }
        elseif ($WhatIfMode) {
            $templateCorrections++
            Write-Output "  (WhatIf) would retemplate $($item.AssetId) [$($item.DeviceName)]: $existingTemplateName -> $($item.Template) (old asset renamed to '$oldName' and archived, Financial fields copied fill-only)"
            $outcome = [pscustomobject]@{ Action = "retemplate"; Ok = $true; Detail = "(WhatIf)" }
        }
        else {
            $templateCorrections++
            $repair = Repair-TdAssetTemplate -Item $item -ExistingRow $existing -OldName $oldName
            $stepText = Format-RepairStep $repair.Steps
            # Once renamed, the old asset no longer holds this Asset ID: drop it from the index so
            # neither user assignment nor the archive pass acts on it under the old name.
            if ($repair.Renamed) { [void]$assetIndex.Remove($item.AssetId) }
            if ($repair.Ok) {
                $copiedText = if ($repair.CopiedFields.Count) { $repair.CopiedFields -join ", " } else { "none" }
                Write-Warning "Retemplated $($item.AssetId) [$($item.DeviceName)]: $existingTemplateName -> $($item.Template); old asset is now '$oldName' (archived), Financial fields copied: $copiedText. ($stepText)"
                if ($repair.Steps.Archive -notlike "HTTP 2*") {
                    Write-Warning "    '$oldName' could not be archived ($($repair.Steps.Archive)); the next run's archive pass retires it."
                }
                if ($repair.Steps.CopyFields -notin @("ok", "nothing to copy")) {
                    Write-Warning "    Financial fields were NOT copied ($($repair.Steps.CopyFields)); copy them from '$oldName' by hand."
                }
                $outcome = [pscustomobject]@{ Action = "retemplate"; Ok = $true; Detail = "" }
            }
            elseif ($repair.Renamed) {
                Write-Warning "Template correction for $($item.AssetId) [$($item.DeviceName)] stopped after the rename: $($repair.Detail). ($stepText)"
                $outcome = [pscustomobject]@{ Action = "create"; Ok = $false; Detail = "template correction stopped after renaming the old asset to '$oldName': $($repair.Detail). ($stepText)" }
            }
            else {
                Write-Warning "Template correction for $($item.AssetId) [$($item.DeviceName)] did not complete: $($repair.Detail). ($stepText)"
                $outcome.Detail = "$($outcome.Detail) Automatic correction failed: $($repair.Detail). ($stepText)"
            }
        }
    }

    switch -Wildcard ($outcome.Action) {
        "create"     { if ($outcome.Ok) { $counters.created++ } }
        "update*"    { if ($outcome.Ok) { $counters.updated++; if ($outcome.Action -like "*unarchive") { $counters.unarchived++ } } }
        "retemplate" { $counters.retemplated++ }
        "conflict"   { $counters.conflict++; $conflicts.Add("$($item.AssetId) [$($item.DeviceName)] -> $($item.Template): $($outcome.Detail)") }
    }
    if (-not $outcome.Ok -and $outcome.Action -ne "conflict") {
        $counters.failed++
        $failures.Add("$($item.AssetId) [$($item.DeviceName)]: $($outcome.Detail)")
        # A refused or timed-out write says nothing about the device: it was seen in this run, so the
        # archive pass must not treat its asset as absent.
        $syncedIds[$item.AssetId] = $item.TemplateId
        continue
    }
    if ($outcome.Action -eq "conflict") {
        # The device is live; only its asset is on the wrong template. Without this the archive
        # pass would retire that asset (absent from $syncedIds), and the conflict would repeat
        # every night against an archived asset.
        $syncedIds[$item.AssetId] = [string]$existing.type_id
        continue
    }

    # Track what this run legitimately owns, so reconciliation does not archive it.
    $syncedIds[$item.AssetId] = $item.TemplateId

    if ($canAssignPeople -and $item.Upn -and -not $WhatIfMode) {
        $personId = Get-TdPersonId -Email $item.Upn
        if (-not $personId) {
            # Usually a shared/room account or a UPN with no matching TopDesk person - the asset
            # still syncs, it just has nobody linked. Name them so it is actionable.
            $counters.assignFailed++
            $unassigned.Add("$($item.AssetId) [$($item.DeviceName)] no TopDesk person for '$($item.Upn)'")
            continue
        }
        $row = $assetIndex[$item.AssetId]
        $unid = if ($row) { [string]$row.unid } else { $null }
        if (-not $unid) {
            # Newly created - look it up once so it can be linked.
            $lookup = Invoke-TdApi -Path "/tas/api/assetmgmt/assets?`$filter=name eq '$($item.AssetId)'"
            $unid = [string](@($lookup.Data.dataSet)[0].id)
        }
        if ($unid) {
            $link = Set-TdAssetAssignment -Unid $unid -PersonId $personId
            if ($link -like "FAILED*") {
                $counters.assignFailed++
                $unassigned.Add("$($item.AssetId) [$($item.DeviceName)] link failed: $link")
            } else { $counters.assigned++ }
        }
    }
}

Write-Output ""
Write-Output "Sync results:"
foreach ($key in $counters.Keys) { Write-Output ("  {0,-14} {1}" -f $key, $counters[$key]) }

if ($conflicts.Count) {
    Write-Warning "$($conflicts.Count) device(s) could not be synced because their Asset ID is held by an asset on a different template (the existing asset is kept out of the archive pass):"
    foreach ($entry in $conflicts) { Write-Warning "    $entry" }
}
if ($failures.Count) {
    Write-Warning "$($failures.Count) device(s) failed to sync:"
    foreach ($entry in $failures) { Write-Warning "    $entry" }
}
if ($unassigned.Count) {
    Write-Warning "$($unassigned.Count) device(s) synced but could not be linked to a user:"
    foreach ($entry in $unassigned) { Write-Warning "    $entry" }
}
if ($duplicateKeyDevices.Count) {
    Write-Warning "$($duplicateKeyDevices.Count) device(s) shared a serial with another device and were dropped so the Asset ID stays unique:"
    foreach ($entry in $duplicateKeyDevices) { Write-Warning "    $entry" }
}
if ($placeholderSerialDevices.Count) {
    Write-Warning "$($placeholderSerialDevices.Count) device(s) report a PLACEHOLDER serial and were NOT synced - the Asset ID would be meaningless. Fix the serial in firmware or assign an asset tag:"
    foreach ($entry in $placeholderSerialDevices) { Write-Warning "    $entry" }
}
if ($deviceIdKeyedDevices.Count) {
    Write-Output ""
    Write-Output "$($deviceIdKeyedDevices.Count) mobile device(s) expose no serial number and are keyed on their Intune device id instead."
    Write-Output "  Expected for Android work-profile (BYOD) enrolments: Intune cannot read a serial or IMEI on a"
    Write-Output "  personally-owned device. Note the id is per-ENROLMENT - a re-enrolled device gets a new id, so a new"
    Write-Output "  asset appears and the previous one is archived on the next run."
    foreach ($entry in $deviceIdKeyedDevices) { Write-Output "    $entry" }
}
if ($modelPatternDevices.Count) {
    Write-Warning "$($modelPatternDevices.Count) device(s) had no chassis data and were classified by model pattern:"
    foreach ($entry in $modelPatternDevices) { Write-Warning "    $entry" }
}
if ($unverifiedDesktopDevices.Count) {
    Write-Warning ("$($unverifiedDesktopDevices.Count) WINDOWS device(s) had no chassis data and defaulted to Workstation because no laptop pattern matched. " +
        "If one is a laptop its asset is on the wrong template until inventory reports the chassis (then corrected on the fly, within -MaxTemplateCorrections). " +
        "Add a laptop model to `$laptopModelPatterns:")
    foreach ($entry in $unverifiedDesktopDevices) { Write-Warning "    $entry" }
}
if ($staleDevices.Count) {
    Write-Warning "$($staleDevices.Count) device(s) have not synced to Intune in $StaleDeviceWarningDays days (still synced; review for retirement):"
    foreach ($entry in $staleDevices) { Write-Warning "    $entry" }
}

# --------------------------------------------------------------------------------------------
# Reconciliation: archive assets this run did not see
# --------------------------------------------------------------------------------------------
# Without this step retired hardware lingers as active forever. It is the one destructive step here, so it is capped:
# if a template's candidate count is disproportionate, something upstream has gone wrong (a Graph
# outage, a bad filter) and archiving would do real damage.
if ($SkipArchivePass) {
    Write-Output ""
    Write-Output "Archive pass skipped (-SkipArchivePass)."
}
else {
    Write-Output ""
    Write-Output "Reconciling: archiving assets absent from this run..."
    foreach ($templateName in @("Laptop", "Workstation", "MobileDevice", "Server")) {
        $templateId = $templateIds[$templateName]
        $active = @($assetIndex.Values | Where-Object { -not $_.archived -and [string]$_.type_id -eq $templateId })
        $candidates = @($active | Where-Object { -not $syncedIds.ContainsKey([string]$_.name) })
        if ($templateName -eq "Server" -and ($serverLists.Exclude.Count -or $protectedAssetNames.Count)) {
            # Excluded servers are not "absent" - leave their assets untouched. Match on the asset name
            # (Asset ID) resolved during the server pass, on the name as a host name, and on name-1.
            $before = $candidates.Count
            $candidates = @($candidates | Where-Object {
                $assetName = [string]$_.name
                $assetHost = [string]$_.'name-1'
                -not ($protectedAssetNames.Contains($assetName) -or
                      (Test-ServerListMember $serverLists.Exclude $assetName) -or
                      (Test-ServerListMember $serverLists.Exclude $assetHost))
            })
            Write-Output ("  {0,-14} {1} asset(s) protected from archiving by the exclusion list." -f $templateName, ($before - $candidates.Count))
        }

        if (-not $active.Count) { Write-Output ("  {0,-14} no active assets." -f $templateName); continue }
        $percent = [math]::Round(($candidates.Count / $active.Count) * 100, 1)
        $cap = if ($MaxArchivePercent -gt 0) { $MaxArchivePercent }
               elseif ($archiveCapByTemplate.ContainsKey($templateName)) { $archiveCapByTemplate[$templateName] }
               else { 15 }
        Write-Output ("  {0,-14} active {1,4}, absent {2,4} ({3}% of a {4}% cap)" -f $templateName, $active.Count, $candidates.Count, $percent, $cap)

        if (-not $candidates.Count) { continue }
        if ($percent -gt $cap) {
            Write-Warning ("    SKIPPED - {0}% exceeds the {1}% cap for '{2}'. Nothing archived. Investigate before re-running; this guard exists so an upstream collection failure cannot archive the estate. Override for one run with -MaxArchivePercent." -f $percent, $cap, $templateName)
            foreach ($candidate in ($candidates | Select-Object -First 10)) { Write-Warning "      would archive: $($candidate.name)" }
            continue
        }
        foreach ($candidate in $candidates) {
            if ($WhatIfMode) { Write-Output "    (WhatIf) archive $($candidate.name)"; continue }
            $result = Set-TdAssetArchived -Unid ([string]$candidate.unid) -Archived $true
            if ($result.StatusCode -ge 200 -and $result.StatusCode -lt 300) {
                Write-Output "    archived $($candidate.name)"
            } else {
                Write-Warning "    archiving $($candidate.name) failed: HTTP $($result.StatusCode) $($result.Text -replace '\s+',' ')"
            }
        }
    }
}

Write-Output ""
Write-Output ("Done{0}. Synced {1} device(s): created {2}, updated {3}, retemplated {4}, conflicts {5}, failed {6}." -f `
    $(if ($WhatIfMode) { " (dry run - nothing written)" }), $syncSet.Count,
    $counters.created, $counters.updated, $counters.retemplated, $counters.conflict, $counters.failed)
