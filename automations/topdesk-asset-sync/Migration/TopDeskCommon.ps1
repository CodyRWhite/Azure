<#
.SYNOPSIS
    Shared TopDesk Asset Management API helpers for the migration scripts.

.DESCRIPTION
    Dot-source this from the migration scripts. It wraps the configuration, credential retrieval
    from Key Vault and the request/response handling.

    CONFIGURATION. Connect-TopDesk reads the same JSON document the runbook uses (see
    Deployment\sync-config.example.json) from a local file, by default
    Deployment\sync-config.json. Nothing environment-specific is stored in the scripts.

    The Asset Management API has several behaviours that are easy to get wrong. They are encoded here so they
    only have to be solved once:

      * RESPONSES ARE BYTES. Vendor content types such as
        application/x.topdesk-am-assets-v2+json are not treated as text by PowerShell, so
        Invoke-WebRequest returns Byte[] and every string operation on .Content fails.
        ConvertTo-TdText normalises that.

      * UPDATES NEED THE ASSET'S OWN @etag. POST /assets/<unid> fails with
        409 "Concurrency error - This card has been modified in the meantime" unless the body
        carries the CURRENT @etag from the asset's *data* block. Note the response also contains
        a template @etag (metadata.template.@etag) - using that one fails. ConvertFrom-Json turns
        the etag into a [datetime], so it must be re-rendered as yyyy-MM-ddTHH:mm:ss.fff or the
        server rejects it.

      * ARCHIVED ASSETS ARE READ-ONLY. Renaming or editing an archived asset returns the same 409
        regardless of etag. Unarchive first, edit, then archive again.

      * ARCHIVING REQUIRES A reasonId. POST /assets/<unid>/archive with no body returns 415, and
        with an empty body returns 400 "reasonId is missing". Reasons come from
        GET /tas/api/archiving-reasons.

      * TEMPLATES CANNOT BE CHANGED. POST /assets/<unid> with a different type_id is rejected:
        "The asset to be updated has a different template than the one specified in 'type_id'
        body param". There is no API or UI equivalent of moving an asset between templates. That
        constraint is the entire reason these migration scripts exist.

      * PERSON LOOKUP: use /tas/api/persons?email=<urlencoded>, which is an exact match.
        /tas/api/persons?$filter=email eq '...' silently IGNORES the filter and returns a page of
        arbitrary people - a quiet correctness trap.
#>

$ErrorActionPreference = "Stop"

# Same two functions as in Runbooks\Sync-HelpdeskAssets.ps1; keep them in step.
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

# Template name -> id. Filled from the configuration by Connect-TopDesk.
$script:TdTemplates = @{}

# The manually-maintained "Financial" fieldset. Nothing upstream of TopDesk knows these values -
# somebody typed them in - which is why a mis-templated asset must be migrated rather than deleted.
$script:TdFinancialFields = @(
    "asset-tag", "purchase-order", "purchase-date", "purchase-price",
    "warranty-date", "warranty-type", "site"
)

function Connect-TopDesk {
    [CmdletBinding()]
    param(
        [string] $ConfigPath = (Join-Path $PSScriptRoot "..\Deployment\sync-config.json")
    )
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath. Copy Deployment\sync-config.example.json to sync-config.json and fill it in."
    }
    $config     = ConvertTo-SyncConfig (Get-Content -LiteralPath $ConfigPath -Raw)
    $VaultName  = [string]$config.keyVaultName
    $TopDeskUrl = ([string]$config.topDeskUrl) -replace '^https://', '' -replace '/$', ''
    $script:TdArchivingReasonName = [string]$config.archivingReason
    foreach ($entry in $config.templateIds.PSObject.Properties) {
        if (-not [string]::IsNullOrWhiteSpace([string]$entry.Value)) { $script:TdTemplates[$entry.Name] = [string]$entry.Value }
    }

    Import-Module Az.Accounts -ErrorAction Stop
    if (-not (Get-AzContext)) { throw "No Azure context. Run Connect-AzAccount first." }

    $token = Get-AzAccessToken -ResourceUrl "https://vault.azure.net" -ErrorAction Stop
    $plain = if ($token.Token -is [System.Security.SecureString]) {
        [System.Net.NetworkCredential]::new("", $token.Token).Password
    } else { $token.Token }

    $readSecret = {
        param($Name)
        (Invoke-RestMethod -Method GET -Headers @{ Authorization = "Bearer $plain" } `
            -Uri "https://$VaultName.vault.azure.net/secrets/$Name`?api-version=7.4").value
    }
    $user = & $readSecret ([string]$config.secretNames.userName)
    $pass = & $readSecret ([string]$config.secretNames.password)

    $script:TdBase = "https://$TopDeskUrl"
    $script:TdAuth = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($user):$pass"))

    $probe = Invoke-TdApi -Path "/tas/api/assetmgmt/assets?pageSize=1"
    if ($probe.StatusCode -ge 400) {
        throw "TopDesk rejected the credentials from '$VaultName' (HTTP $($probe.StatusCode)). $($probe.Text)"
    }
    $operator = Invoke-TdApi -Path "/tas/api/operators/current"
    Write-Host "Connected to $TopDeskUrl as '$($operator.Data.loginName)' ($($operator.Data.dynamicName))."
}

function ConvertTo-TdText {
    param($Content)
    if ($null -eq $Content) { return "" }
    if ($Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($Content) }
    if ($Content -is [System.Object[]]) { return [Text.Encoding]::UTF8.GetString([byte[]]$Content) }
    return [string]$Content
}

function Invoke-TdApi {
    [CmdletBinding()]
    param(
        [string] $Method = "GET",
        [Parameter(Mandatory)][string] $Path,
        $Body,
        [string] $ContentType = "application/json"
    )
    if (-not $script:TdAuth) { throw "Not connected. Call Connect-TopDesk first." }
    $parameters = @{
        Method  = $Method
        Uri     = "$script:TdBase$Path"
        Headers = @{ Authorization = $script:TdAuth }
        UseBasicParsing = $true
        SkipHttpErrorCheck = $true
    }
    if ($null -ne $Body) { $parameters.Body = $Body; $parameters.ContentType = $ContentType }
    $response = Invoke-WebRequest @parameters
    $text = ConvertTo-TdText $response.Content
    $data = $null
    if ($text) { try { $data = $text | ConvertFrom-Json } catch { $data = $null } }
    return [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Text = $text; Data = $data }
}

function ConvertTo-TdFieldValue {
    # ConvertFrom-Json turns TopDesk dates (and the @etag) into [datetime]. They must go back in
    # the wire format the API emitted, never a locale-formatted string.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToString("yyyy-MM-ddTHH:mm:ss.fff") }
    return [string]$Value
}

function Get-TdAssetByName {
    # Asset ID ("name") is unique across every template AND across archived assets, so an exact
    # filter returns at most one row.
    param([Parameter(Mandatory)][string] $Name)
    $escaped = $Name.Replace("'", "''")
    $result = Invoke-TdApi -Path "/tas/api/assetmgmt/assets?`$filter=name eq '$escaped'"
    if ($result.StatusCode -ge 400) { throw "Lookup of '$Name' failed (HTTP $($result.StatusCode)): $($result.Text)" }
    return @($result.Data.dataSet)[0]
}

function Get-TdAsset {
    param([Parameter(Mandatory)][string] $Unid)
    $result = Invoke-TdApi -Path "/tas/api/assetmgmt/assets/$Unid"
    if ($result.StatusCode -ge 400) { throw "Fetch of $Unid failed (HTTP $($result.StatusCode)): $($result.Text)" }
    return $result.Data
}

function Get-TdArchivingReason {
    # Cached lookup of GET /tas/api/archiving-reasons.
    param([string] $Name = $script:TdArchivingReasonName)
    if (-not $script:TdArchivingReasons) {
        $result = Invoke-TdApi -Path "/tas/api/archiving-reasons"
        if ($result.StatusCode -ge 400) { throw "Could not read archiving reasons (HTTP $($result.StatusCode))." }
        $script:TdArchivingReasons = @($result.Data)
    }
    $match = $script:TdArchivingReasons | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $match) {
        throw "Archiving reason '$Name' not found. Available: $(($script:TdArchivingReasons | ForEach-Object { $_.name }) -join ', ')"
    }
    return $match.id
}

function Set-TdAssetArchived {
    <#
        Archives or unarchives an asset. Archiving requires a reasonId; without one the API
        returns 415 (no body) or 400 "reasonId is missing" (empty body).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Unid,
        [Parameter(Mandatory)][bool] $Archived,
        [string] $ReasonName = $script:TdArchivingReasonName,
        [string] $Description = "asset $Unid"
    )
    $action = if ($Archived) { "archive" } else { "unarchive" }
    if (-not $PSCmdlet.ShouldProcess($Description, $action)) {
        return [pscustomobject]@{ StatusCode = 0; Text = "(WhatIf) $action"; Data = $null }
    }
    $body = if ($Archived) {
        @{ reasonId = (Get-TdArchivingReason -Name $ReasonName) } | ConvertTo-Json
    } else { '{}' }
    return Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$Unid/$action" -Body $body
}

function Set-TdAssetField {
    <#
        Updates fields on an existing asset.

        Always re-reads the asset immediately beforehand: the body must carry the CURRENT @etag
        from the data block, and type_id must equal the asset's existing template (the API refuses
        to move an asset between templates).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Unid,
        [Parameter(Mandatory)][hashtable] $Fields,
        [string] $Description = "asset $Unid"
    )
    $current = Get-TdAsset -Unid $Unid
    $payload = @{
        type_id = [string]$current.data.type_id
        '@etag' = ConvertTo-TdFieldValue $current.data.'@etag'
    }
    foreach ($key in $Fields.Keys) { $payload[$key] = $Fields[$key] }
    $json = $payload | ConvertTo-Json -Depth 6

    if (-not $PSCmdlet.ShouldProcess($Description, "POST /tas/api/assetmgmt/assets/$Unid")) {
        return [pscustomobject]@{ StatusCode = 0; Text = "(WhatIf) $json"; Data = $null }
    }
    return Invoke-TdApi -Method POST -Path "/tas/api/assetmgmt/assets/$Unid" -Body $json
}

function Set-TdAssetName {
    <#
        Renames an asset (its Asset ID), restoring its archived state afterwards.

        Archived assets reject edits, so an archived asset is unarchived, renamed and re-archived.
        Returns the per-step outcome so a partial failure is visible rather than silent.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Unid,
        [Parameter(Mandatory)][string] $NewName,
        [string] $ReasonName = $script:TdArchivingReasonName
    )
    $asset = Get-TdAsset -Unid $Unid
    $wasArchived = [bool]$asset.data.archived
    $steps = [ordered]@{ Unarchive = "n/a"; Rename = "pending"; Rearchive = "n/a" }

    if (-not $PSCmdlet.ShouldProcess("$($asset.data.name) -> $NewName", "rename asset")) {
        return [pscustomobject]@{ Success = $false; WasArchived = $wasArchived; Steps = $steps; Detail = "(WhatIf)" }
    }

    if ($wasArchived) {
        $result = Set-TdAssetArchived -Unid $Unid -Archived $false -Confirm:$false
        $steps.Unarchive = "HTTP $($result.StatusCode)"
        if ($result.StatusCode -ge 300) {
            return [pscustomobject]@{ Success = $false; WasArchived = $wasArchived; Steps = $steps; Detail = "unarchive failed: $($result.Text)" }
        }
    }

    $renamed = Set-TdAssetField -Unid $Unid -Fields @{ name = $NewName } -Confirm:$false
    $steps.Rename = "HTTP $($renamed.StatusCode)"
    $renameOk = $renamed.StatusCode -ge 200 -and $renamed.StatusCode -lt 300

    if ($wasArchived) {
        # Restore the original state whether or not the rename worked, so nothing is left
        # unexpectedly active in TopDesk.
        $rearchived = Set-TdAssetArchived -Unid $Unid -Archived $true -ReasonName $ReasonName -Confirm:$false
        $steps.Rearchive = "HTTP $($rearchived.StatusCode)"
    }

    return [pscustomobject]@{
        Success     = $renameOk
        WasArchived = $wasArchived
        Steps       = $steps
        Detail      = if ($renameOk) { "" } else { ($renamed.Text -replace '\s+', ' ') }
    }
}

function Get-TdPersonIdByEmail {
    <#
        Resolves a UPN/email to a TopDesk person id.
        Uses ?email=<urlencoded>, which is an exact match. Do NOT use $filter=email eq '...' -
        that form is ignored by the API and returns an arbitrary page of people.
    #>
    param([Parameter(Mandatory)][string] $Email)
    if (-not $script:TdPersonCache) { $script:TdPersonCache = @{} }
    $key = $Email.ToLowerInvariant()
    if ($script:TdPersonCache.ContainsKey($key)) { return $script:TdPersonCache[$key] }

    $result = Invoke-TdApi -Path "/tas/api/persons?email=$([uri]::EscapeDataString($Email))"
    $id = $null
    if ($result.StatusCode -lt 400) {
        $person = @($result.Data) | Where-Object { $_.email -and $_.email.ToLowerInvariant() -eq $key } | Select-Object -First 1
        if (-not $person) { $person = @($result.Data)[0] }
        if ($person) { $id = [string]$person.id }
    }
    $script:TdPersonCache[$key] = $id
    return $id
}
