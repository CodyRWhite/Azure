##############################
## OemBiosCatalogCollector
##  Weekly timer-triggered collector that publishes the LATEST OEM BIOS/UEFI
##  version + release date per SKU for the device models in your inventory.
##
##  Uses the Logs Ingestion API (DCE + DCR) via the shared EnhancedAnalytics
##  module - the same ingestion path the other collectors use - writing the key
##  'OEMBIOSInformation' (stream Custom-OEMBIOSInformation ->
##  table OEMBIOSInformation_v2_CL).
##
##  Flow:
##    1. Query Log Analytics (managed identity) for the distinct
##       Manufacturer / SystemSkuNumber / SystemSKU / Model in the inventory.
##    2. For each vendor (Dell / HP / Lenovo) fetch the OEM catalog and compute
##       the latest BIOS version + date per SKU. Surface has no catalog: its latest
##       UEFI version per model is parsed from the Surface update history pages on
##       support.microsoft.com.
##    3. Ingest the records to the OEM BIOS DCR.
##
##  Sandbox constraints:
##    - No extra PowerShell modules. The Dell .cab is expanded with native
##      expand.exe (Start-Process).
##    - No Az.* modules. Log Analytics is queried via the Query REST API with a
##      managed-identity token, and ingestion uses the shared module.
##############################
param($Timer, $TriggerMetadata)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\Modules\EnhancedAnalytics\EnhancedAnalytics.psm1') -Force

# OEM catalogs only serve TLS 1.2; the Functions sandbox does not always default to it.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

#region initialize
$CorrelationId = if ($TriggerMetadata.InvocationId) { $TriggerMetadata.InvocationId } else { [guid]::NewGuid().ToString() }
Set-EAContext -CorrelationId $CorrelationId
Write-EALog -Level INFO -Message "OemBiosCatalogCollector timer fired."

# Configuration from app settings.
$DcrEndpoint    = $env:DataCollectionEndpoint    # shared DCE ingestion URI
$DcrImmutableId = $env:OemBiosDcrImmutableId      # OEM BIOS catalog DCR
$WorkspaceId    = $env:LogAnalyticsWorkspaceId    # workspace GUID queried for fleet SKUs
$StreamPrefix   = if ($env:DcrStreamNamePrefix) { $env:DcrStreamNamePrefix } else { 'Custom-' }

# The payload key (and therefore the DCR stream / table) MUST stay 'OEMBIOSInformation'
# to match dcr-config.OemBios.json (stream Custom-OEMBIOSInformation -> OEMBIOSInformation_v2_CL).
$LogName    = 'OEMBIOSInformation'
$StreamName = "$StreamPrefix$LogName"

if ([string]::IsNullOrWhiteSpace($DcrEndpoint) -or [string]::IsNullOrWhiteSpace($DcrImmutableId)) {
    Write-EALog -Level ERROR -Message "DataCollectionEndpoint and/or OemBiosDcrImmutableId app settings are not configured. Aborting."
    return
}
if ([string]::IsNullOrWhiteSpace($WorkspaceId)) {
    Write-EALog -Level ERROR -Message "LogAnalyticsWorkspaceId app setting is not configured. Aborting."
    return
}
#endregion initialize

#region helpers
function Get-EAXmlFromUrl {
    <# Load an XML document straight from a URL (resolver enabled). Throws on HTTP errors so callers can branch on 404. #>
    param([Parameter(Mandatory)] [string]$Url)
    $xml = New-Object xml
    $resolver = New-Object -TypeName System.Xml.XmlUrlResolver
    $resolver.Credentials = [System.Net.CredentialCache]::DefaultCredentials
    $readerSettings = New-Object -TypeName System.Xml.XmlReaderSettings
    $readerSettings.XmlResolver = $resolver
    $reader = [System.Xml.XmlReader]::Create($Url, $readerSettings)
    try { $xml.Load($reader) } finally { $reader.Dispose() }
    return [xml]$xml
}

function Send-EAOemBiosRecords {
    <#
      Ingest the accumulated OEM BIOS records to the DCR, batching to respect the
      1 MB-per-call Logs Ingestion limit. The shared Send-EADcrLogData THROWS when
      a single body exceeds 1 MB (it does not chunk), and Invoke-EADcrIngestion
      sends one POST per payload key with no chunking - so we batch here and call
      the shared Send-EADcrLogData directly, reusing its retry + size guard.
    #>
    param(
        # AllowEmptyCollection: a Mandatory collection parameter otherwise REJECTS an
        # empty list at binding time ("Cannot bind argument ... empty collection"),
        # throwing before the function body runs. We WANT an empty list to reach the
        # graceful Count -eq 0 guard below (every vendor can legitimately yield zero rows).
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Records,
        [Parameter(Mandatory)] [hashtable]$MonitorToken,
        [Parameter(Mandatory)] [string]$DcrEndpoint,
        [Parameter(Mandatory)] [string]$DcrImmutableId,
        [Parameter(Mandatory)] [string]$StreamName,
        [int]$BatchSize = 500
    )
    if ($Records.Count -eq 0) {
        Write-EALog -Level WARN -Message "No OEM BIOS records to ingest."
        return
    }
    $total = $Records.Count
    Write-EALog -Level INFO -Message "Ingesting $total OEM BIOS record(s) to stream '$StreamName' in batches of up to $BatchSize."
    for ($i = 0; $i -lt $total; $i += $BatchSize) {
        $end = [math]::Min($i + $BatchSize, $total) - 1
        $batch = $Records[$i..$end]
        $Json = $batch | ConvertTo-Json -Depth 10 -AsArray
        $Body = [System.Text.Encoding]::UTF8.GetBytes($Json)
        # Defensive: if a 500-record batch still exceeds 1 MB, halve and retry recursively.
        if ($Body.Length -gt 1MB -and $batch.Count -gt 1) {
            Write-EALog -Level WARN -Message "Batch of $($batch.Count) exceeds 1 MB; splitting."
            $half = [math]::Ceiling($batch.Count / 2)
            $sub = [System.Collections.Generic.List[object]]::new()
            $sub.AddRange([object[]]$batch)
            Send-EAOemBiosRecords -Records $sub -MonitorToken $MonitorToken -DcrEndpoint $DcrEndpoint `
                -DcrImmutableId $DcrImmutableId -StreamName $StreamName -BatchSize $half
            continue
        }
        $result = Send-EADcrLogData -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId `
            -StreamName $StreamName -AuthHeader $MonitorToken -Body $Body
        Write-EALog -Level INFO -Message "Batch $([int]($i / $BatchSize) + 1): $result"
    }
}

# One row per (OEM, SKU) holding the latest published BIOS. Field names MUST match
# dcr-config.OemBios.json streamColumns exactly: OEM, SKU, Model, OEMVersion, OEMDate,
# CatalogSource, CollectedUtc (all strings on the wire; transformKql casts dates).
function New-EAOemBiosRecord {
    param(
        [Parameter(Mandatory)] [string]$Oem,
        [Parameter(Mandatory)] [string]$Sku,
        [string]$Model,
        [string]$Version,
        [string]$Date,
        [Parameter(Mandatory)] [string]$CatalogSource,
        [Parameter(Mandatory)] [string]$CollectedUtc
    )
    [pscustomobject]@{
        OEM           = $Oem
        SKU           = $Sku
        Model         = $Model
        OEMVersion    = $Version
        OEMDate       = $Date
        CatalogSource = $CatalogSource
        CollectedUtc  = $CollectedUtc
    }
}

# --- Surface helpers ---------------------------------------------------------
# Microsoft publishes no Dell/HP/Lenovo-style XML catalog for Surface. The stable,
# unauthenticated source is the Surface update history on support.microsoft.com:
# one hub page linking a page per model, and each model page lists every release
# with a "<Windows Update name> | Surface UEFI - Firmware" table row. These helpers
# parse that HTML; they are pure (no I/O, no logging) so they can be tested offline.
$SurfaceUpdateHistoryHubUrl = "https://support.microsoft.com/en-us/surface/updates/surface-update-history"

function ConvertTo-EASurfaceModelKey {
    <# Normalise a Surface model name so the fleet's WMI Model ("Surface Laptop, 7th Edition",
       "Surface Pro 7+") matches the hub's link text ("Surface Laptop (7th Edition)",
       "Surface Pro 7+"): lower-case, "+" -> "plus", drop "Microsoft" / "for Business"
       and every non-alphanumeric character. #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return "" }
    $key = $Name.ToLowerInvariant().Replace("+", "plus")
    $key = $key -replace "microsoft", "" -replace "[^a-z0-9]", ""
    return ($key -replace "forbusiness", "")
}

function Get-EASurfaceUpdateHistoryIndex {
    <# Parse the update history hub into a hashtable: model key -> @{ Name; Url }.
       The hub's navigation also has category links ("Surface Pro", "Other devices")
       that point at the newest model's page, so for each page only the LONGEST link
       text is kept. A "(1st Gen)"/"(5th Gen)" model is also registered without that
       suffix, because its WMI Model is the bare family name ("Surface Pro"); when two
       generations share a family name the highest generation wins (WMI "Surface Pro"
       is the 5th Gen - the 1st Gen reported a different model string). #>
    param(
        [Parameter(Mandatory)] [string]$Html,
        [Parameter(Mandatory)] [string]$BaseUrl
    )
    $nameByUrl = @{}
    $linkPattern = '<a [^>]*href="([^"]*update-history[^"]*)"[^>]*>\s*([^<]+?)\s*</a>'
    foreach ($match in [regex]::Matches($Html, $linkPattern)) {
        $href = $match.Groups[1].Value
        $name = [System.Net.WebUtility]::HtmlDecode($match.Groups[2].Value).Trim()
        if ($name -notmatch "^Surface ") { continue }
        $url = ([Uri]::new([Uri]$BaseUrl, $href)).AbsoluteUri
        if ($url -eq $BaseUrl) { continue }
        if (-not $nameByUrl.ContainsKey($url) -or $name.Length -gt $nameByUrl[$url].Length) {
            $nameByUrl[$url] = $name
        }
    }
    $index = @{}
    foreach ($url in $nameByUrl.Keys) {
        $name = $nameByUrl[$url]
        $index[(ConvertTo-EASurfaceModelKey -Name $name)] = @{ Name = $name; Url = $url }
    }
    $aliasGeneration = @{}
    foreach ($url in $nameByUrl.Keys) {
        $name = $nameByUrl[$url]
        if ($name -match "^(.+?)\s*\((\d+)(st|nd|rd|th) Gen\)$") {
            $aliasKey = ConvertTo-EASurfaceModelKey -Name $Matches[1]
            $generation = [int]$Matches[2]
            if ($index.ContainsKey($aliasKey) -and -not $aliasGeneration.ContainsKey($aliasKey)) { continue }
            if (-not $aliasGeneration.ContainsKey($aliasKey) -or $generation -gt $aliasGeneration[$aliasKey]) {
                $index[$aliasKey] = @{ Name = $name; Url = $url }
                $aliasGeneration[$aliasKey] = $generation
            }
        }
    }
    return $index
}

function Find-EASurfaceUpdateHistoryEntry {
    <# Resolve a fleet Model to its hub entry: exact key first, then the longest hub key
       the model key starts with when the remainder is a variant qualifier
       ("Surface Pro 9 with 5G" -> "Surface Pro 9"). Returns $null when unmatched. #>
    param(
        [Parameter(Mandatory)] [hashtable]$Index,
        [string]$Model
    )
    $modelKey = ConvertTo-EASurfaceModelKey -Name $Model
    if (-not $modelKey) { return $null }
    if ($Index.ContainsKey($modelKey)) { return $Index[$modelKey] }
    $best = $null
    foreach ($key in $Index.Keys) {
        if ($modelKey.StartsWith($key) -and $modelKey.Substring($key.Length) -match "^with") {
            if (-not $best -or $key.Length -gt $best.Length) { $best = $key }
        }
    }
    if ($best) { return $Index[$best] }
    return $null
}

function Get-EASurfaceLatestUefi {
    <# Parse a model's update history page and return the highest Surface UEFI firmware
       version with its release date (@{ Version; Date }), or $null when the page lists
       no UEFI row. The page is newest-first: "<h3>Month YYYY updates</h3>", then
       "<strong>Month D release</strong>", then a table whose UEFI row reads
       "<td>Surface Firmware Driver Update (x.y.z.w)</td><td>Surface UEFI - Firmware</td>"
       (older pages: "Surface - Firmware - x.y.z.w"). Pages covering two variants
       (e.g. Intel and 5G/ARM) list both; the highest version wins. #>
    param([Parameter(Mandatory)] [string]$Html)
    $tokenPattern = '(?s)<h3[^>]*>\s*(?<month>[A-Za-z]+)\s+(?<year>\d{4})\s+updates?\s*</h3>' +
        '|<strong>\s*(?<relMonth>[A-Za-z]+)\s+(?<relDay>\d{1,2})\s+release\s*</strong>' +
        '|<td>(?<name>[^<]*)</td>\s*<td>\s*Surface UEFI[^<]*</td>'
    $year = $null; $releaseDate = ""
    $best = $null
    foreach ($token in [regex]::Matches($Html, $tokenPattern)) {
        if ($token.Groups["year"].Success) {
            $year = $token.Groups["year"].Value
            $releaseDate = ""
            continue
        }
        if ($token.Groups["relDay"].Success) {
            $releaseDate = ""
            if ($year) {
                $parsedDate = [DateTime]::MinValue
                $text = "$($token.Groups['relMonth'].Value) $($token.Groups['relDay'].Value) $year"
                if ([DateTime]::TryParseExact($text, [string[]]@("MMMM d yyyy", "MMMM dd yyyy"), [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsedDate)) {
                    $releaseDate = $parsedDate.ToString("o")
                }
            }
            continue
        }
        $versionMatch = [regex]::Match($token.Groups["name"].Value, "\d+(\.\d+){1,3}(?!.*\d+\.\d+)")
        if (-not $versionMatch.Success) { continue }
        $version = $null
        if (-not [Version]::TryParse($versionMatch.Value, [ref]$version)) { continue }
        if (-not $best -or $version -gt $best.Parsed) {
            $best = @{ Parsed = $version; Version = $versionMatch.Value; Date = $releaseDate }
        }
    }
    if (-not $best) { return $null }
    return @{ Version = $best.Version; Date = $best.Date }
}
#endregion helpers

#region script
$Records = [System.Collections.Generic.List[object]]::new()
$CollectedUtc = [DateTime]::UtcNow.ToString('o')   # ISO 8601 UTC

try {
    # --- Acquire tokens -----------------------------------------------------
    # Log Analytics Query API token (managed identity needs Log Analytics Reader
    # on the workspace). Get-EAAuthToken accepts an arbitrary -Resource and uses
    # the IDENTITY_ENDPOINT / X-IDENTITY-HEADER managed-identity pattern.
    $QueryToken = Get-EAAuthToken -Resource "https://api.loganalytics.io"
    if (-not $QueryToken) {
        Write-EALog -Level ERROR -Message "Could not acquire Log Analytics query token. Aborting."
        return
    }
    # Azure Monitor ingestion token (managed identity needs Monitoring Metrics
    # Publisher on the DCR - granted by Deploy-EndpointDcr.ps1).
    $MonitorToken = Get-EAAuthToken -Resource "https://monitor.azure.com"
    if (-not $MonitorToken) {
        Write-EALog -Level ERROR -Message "Could not acquire Azure Monitor ingestion token. Aborting."
        return
    }

    # --- Query the fleet for distinct Manufacturer / SKU / Model ------------
    # The Workstations table holds the client inventory. To also report server BIOS,
    # union the server table here, e.g.:
    #   Workstations_DeviceInventory_v2_CL
    #   | union Servers_DeviceInventory_v2_CL
    #   | where TimeGenerated > ago(30d)
    #   | summarize by Manufacturer, SystemSkuNumber, SystemSKU, Model
    # We pull BOTH identifiers because the vendor catalog key differs by OEM:
    #   - Dell  : SystemSkuNumber and SystemSKU are the same 4-hex system ID (e.g. 1A2B).
    #   - HP    : SystemSkuNumber is the product/order number (e.g. 1AB23CD#ABA), which is
    #             NOT a catalog key; HP's pcbios catalog is keyed by the 4-hex board id in
    #             SystemSKU (e.g. 1A2B -> .../pcbios/1A2B/1A2B.xml). Using SystemSkuNumber
    #             404s for every HP device.
    $Kql = 'Workstations_DeviceInventory_v2_CL | where TimeGenerated > ago(30d) | summarize by Manufacturer, SystemSkuNumber, SystemSKU, Model'
    $QueryUri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    $QueryBody = @{ query = $Kql } | ConvertTo-Json
    Write-EALog -Level INFO -Message "Querying Log Analytics workspace '$WorkspaceId' for fleet SKUs."

    $QueryResponse = Invoke-EAWithRetry -OperationName "LAQuery" -ScriptBlock {
        Invoke-RestMethod -Method Post -Uri $QueryUri -Headers $QueryToken -Body $QueryBody -ContentType 'application/json' -ErrorAction Stop
    }

    # The Query API returns tables[].rows as positional arrays - map by column name.
    $table = $QueryResponse.tables | Select-Object -First 1
    if (-not $table) {
        Write-EALog -Level WARN -Message "Log Analytics query returned no tables. Nothing to do."
        return
    }
    $colNames  = @($table.columns.name)
    $idxMfr    = $colNames.IndexOf('Manufacturer')
    $idxSku    = $colNames.IndexOf('SystemSkuNumber')
    $idxSysSku = $colNames.IndexOf('SystemSKU')
    $idxModel  = $colNames.IndexOf('Model')

    $Fleet = foreach ($row in $table.rows) {
        [pscustomobject]@{
            Manufacturer = if ($idxMfr    -ge 0) { [string]$row[$idxMfr] }    else { '' }
            Sku          = if ($idxSku    -ge 0) { [string]$row[$idxSku] }    else { '' }
            SystemSku    = if ($idxSysSku -ge 0) { [string]$row[$idxSysSku] } else { '' }
            Model        = if ($idxModel  -ge 0) { [string]$row[$idxModel] }  else { '' }
        }
    }
    $Fleet = @($Fleet | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Sku) })
    Write-EALog -Level INFO -Message "Fleet query returned $($Fleet.Count) (manufacturer, SKU, model) row(s)."

    # Helper: distinct catalogKey->Model map for a vendor (case-insensitive manufacturer match).
    # KeyProperty selects WHICH identifier is the vendor's catalog key: 'Sku' (SystemSkuNumber,
    # the Dell/Lenovo default) or 'SystemSku' (SystemSKU, the 4-hex board id HP's catalog needs).
    function Get-VendorSkuMap {
        param(
            [string[]]$MatchTerms,
            [ValidateSet('Sku', 'SystemSku')] [string]$KeyProperty = 'Sku'
        )
        $map = @{}
        foreach ($entry in $Fleet) {
            $key = $entry.$KeyProperty
            if ([string]::IsNullOrWhiteSpace($key)) { continue }
            foreach ($term in $MatchTerms) {
                if ($entry.Manufacturer -and $entry.Manufacturer -match $term) {
                    if (-not $map.ContainsKey($key)) { $map[$key] = $entry.Model }
                    break
                }
            }
        }
        return $map
    }

    # The keys were reported by devices, and they become part of a catalog address (HP, Lenovo) or a
    # search pattern (Dell). Anything but letters, digits, "_" and "-" is skipped.
    $CatalogKeyPattern = '\A[A-Za-z0-9_-]{1,64}\z'

    # ============================ Dell =====================================
    # Latest BIOS per SystemID (SKU) from CatalogPC.cab. The .cab is expanded with
    # native expand.exe (NOT 7Zip4Powershell, which is unavailable in the sandbox).
    try {
        $DellSkuMap = Get-VendorSkuMap -MatchTerms @('Dell')
        Write-EALog -Level INFO -Message "Dell: $($DellSkuMap.Count) SKU(s) in fleet."
        if ($DellSkuMap.Count -gt 0) {
            $TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("DellBios_" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
            try {
                $CabPath = Join-Path $TempRoot 'CatalogPC.cab'
                $XmlPath = Join-Path $TempRoot 'CatalogPC.xml'
                Invoke-EAWithRetry -OperationName "DellCatalogDownload" -ScriptBlock {
                    Invoke-WebRequest -Uri "https://downloads.dell.com/catalog/CatalogPC.cab" -OutFile $CabPath -UseBasicParsing -ErrorAction Stop
                } | Out-Null

                # expand.exe is a built-in Windows tool; extract CatalogPC.xml from the cab.
                # Pass the explicit destination FILE path (not the directory): for a single
                # -F:-filtered file, expand treats a directory destination without a trailing
                # backslash ambiguously and may write an extension-less file instead of
                # CatalogPC.xml, so Test-Path $XmlPath would then fail spuriously.
                $expand = Join-Path $env:WINDIR 'System32\expand.exe'
                $proc = Start-Process -FilePath $expand -ArgumentList @("`"$CabPath`"", "-F:CatalogPC.xml", "`"$XmlPath`"") `
                    -NoNewWindow -Wait -PassThru
                if ($proc.ExitCode -ne 0 -or -not (Test-Path $XmlPath)) {
                    throw "expand.exe failed (exit $($proc.ExitCode)) extracting CatalogPC.xml from the Dell cab."
                }

                [xml]$DellBiosXml = Get-Content -Path $XmlPath -Raw
                foreach ($Sku in $DellSkuMap.Keys) {
                    if ($Sku -notmatch $CatalogKeyPattern) { continue }
                    $biosComponents = $DellBiosXml.Manifest.SoftwareComponent | Where-Object {
                        ($_.name.display.'#cdata-section' -match 'BIOS') -and ($_.SupportedSystems.Brand.Model.SystemID -match $Sku)
                    }
                    if (-not $biosComponents) { continue }

                    $allVersions = $biosComponents.vendorVersion
                    # Older Dell BIOS use a letter+digits format (e.g. A15) that does not
                    # parse as [Version] - sort those as strings; otherwise sort numerically.
                    if ($allVersions -match '[a-zA-Z][0-9]{2}') {
                        $latest = $biosComponents | Sort-Object -Property vendorVersion -Descending | Select-Object -First 1
                    }
                    else {
                        $parsed = @()
                        foreach ($v in $allVersions) { try { $parsed += [Version]$v } catch { } }
                        $latestVer = $parsed | Sort-Object -Descending | Select-Object -First 1
                        $latest = $biosComponents | Where-Object { try { [Version]$_.vendorVersion -eq $latestVer } catch { $false } } | Select-Object -First 1
                    }
                    if (-not $latest) { continue }

                    $verStr = "$($latest.dellVersion)"
                    $dateStr = if ($latest.releaseDate) { ([DateTime]$latest.releaseDate).ToString('o') } else { '' }
                    $Records.Add((New-EAOemBiosRecord -Oem 'Dell' -Sku $Sku -Model $DellSkuMap[$Sku] `
                        -Version $verStr -Date $dateStr -CatalogSource 'DellCatalog' -CollectedUtc $CollectedUtc)) | Out-Null
                }
            }
            finally { Remove-Item $TempRoot -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    catch {
        Write-EALog -Level ERROR -Message "Dell catalog collection failed: $($_.Exception.Message)"
    }

    # ============================ HP =======================================
    # Per-SKU XML at https://ftp.ext.hp.com/pub/pcbios/<SKU>/<SKU>.xml.
    try {
        # HP's pcbios catalog is keyed by the 4-hex board id (SystemSKU), NOT the
        # product/order number in SystemSkuNumber - see the fleet-query comment above.
        $HpSkuMap = Get-VendorSkuMap -MatchTerms @('HP', 'Hewlett') -KeyProperty 'SystemSku'
        Write-EALog -Level INFO -Message "HP: $($HpSkuMap.Count) SKU(s) in fleet."
        foreach ($Sku in $HpSkuMap.Keys) {
            if ($Sku -notmatch $CatalogKeyPattern) { continue }
            $Url = "https://ftp.ext.hp.com/pub/pcbios/$Sku/$Sku.xml"
            try {
                $biosXml = Get-EAXmlFromUrl -Url $Url
            }
            catch {
                # 404 simply means HP publishes no catalog for this SKU - skip quietly.
                Write-EALog -Level WARN -Message "HP: no BIOS catalog for SKU '$Sku' ($($_.Exception.Message))."
                continue
            }
            $rels = $biosXml.BIOS.Rel
            if (-not $rels) { continue }
            $parsed = @()
            foreach ($v in $rels.ver) { try { $parsed += [Version]$v } catch { } }
            $latestVer = $parsed | Sort-Object -Descending | Select-Object -First 1
            $latest = $rels | Where-Object { try { [Version]$_.ver -eq $latestVer } catch { $false } } | Select-Object -First 1
            if (-not $latest) { continue }

            $dateStr = if ($latest.date) { ([DateTime]$latest.date).ToString('o') } else { '' }
            $Records.Add((New-EAOemBiosRecord -Oem 'HP' -Sku $Sku -Model $HpSkuMap[$Sku] `
                -Version "$($latest.ver)" -Date $dateStr -CatalogSource 'HPCatalog' -CollectedUtc $CollectedUtc)) | Out-Null
        }
    }
    catch {
        Write-EALog -Level ERROR -Message "HP catalog collection failed: $($_.Exception.Message)"
    }

    # ============================ Lenovo ===================================
    # Per-SKU descriptor at https://download.lenovo.com/catalog/<SKU>_Win10.xml,
    # which points at the package XML carrying the actual version + release date.
    try {
        $LenovoSkuMap = Get-VendorSkuMap -MatchTerms @('Lenovo')
        Write-EALog -Level INFO -Message "Lenovo: $($LenovoSkuMap.Count) SKU(s) in fleet."
        $LenovoBase = "https://download.lenovo.com/catalog/"
        foreach ($Sku in $LenovoSkuMap.Keys) {
            if ($Sku -notmatch $CatalogKeyPattern) { continue }
            $CatalogUrl = $LenovoBase + $Sku + "_Win10.xml"
            try {
                [xml]$catalogXml = Get-EAXmlFromUrl -Url $CatalogUrl
            }
            catch {
                Write-EALog -Level WARN -Message "Lenovo: no BIOS catalog for SKU '$Sku' ($($_.Exception.Message))."
                continue
            }
            $biosPkg = $catalogXml.Packages.Package | Where-Object { $_.Category -match 'BIOS' } |
                Sort-Object Location -Descending | Select-Object -First 1
            if (-not $biosPkg) { continue }
            try {
                $pkg = (Get-EAXmlFromUrl -Url $biosPkg.location).Package
            }
            catch {
                Write-EALog -Level WARN -Message "Lenovo: could not load package descriptor for SKU '$Sku' ($($_.Exception.Message))."
                continue
            }
            if (-not $pkg) { continue }
            $dateStr = if ($pkg.ReleaseDate) { ([DateTime]$pkg.ReleaseDate).ToString('o') } else { '' }
            $Records.Add((New-EAOemBiosRecord -Oem 'Lenovo' -Sku $Sku -Model $LenovoSkuMap[$Sku] `
                -Version "$($pkg.version)" -Date $dateStr -CatalogSource 'LenovoCatalog' -CollectedUtc $CollectedUtc)) | Out-Null
        }
    }
    catch {
        Write-EALog -Level ERROR -Message "Lenovo catalog collection failed: $($_.Exception.Message)"
    }

    # ============================ Surface ==================================
    # Microsoft publishes no XML/cab catalog for Surface, so the latest UEFI version per
    # model comes from the Surface update history pages (support.microsoft.com): the hub
    # maps model names to per-model pages, each listing "Surface UEFI - Firmware" rows.
    # Rows are keyed by SystemSkuNumber (what reports join on) and matched to a
    # page by the fleet Model. Fails soft: a hub failure skips Surface, a page failure
    # or an unmatched model skips only that SKU.
    try {
        $SurfaceSkuMap = Get-VendorSkuMap -MatchTerms @('Microsoft', 'Surface')
        Write-EALog -Level INFO -Message "Surface: $($SurfaceSkuMap.Count) SKU(s) in fleet."
        if ($SurfaceSkuMap.Count -gt 0) {
            $hubHtml = Invoke-EAWithRetry -OperationName "SurfaceUpdateHistoryHub" -ScriptBlock {
                (Invoke-WebRequest -Uri $SurfaceUpdateHistoryHubUrl -UseBasicParsing -ErrorAction Stop).Content
            }
            $surfaceIndex = Get-EASurfaceUpdateHistoryIndex -Html $hubHtml -BaseUrl $SurfaceUpdateHistoryHubUrl
            if ($surfaceIndex.Count -eq 0) {
                throw "Surface update history hub returned no model links (page layout changed?)."
            }
            $latestByUrl = @{}
            foreach ($Sku in $SurfaceSkuMap.Keys) {
                if ([string]::IsNullOrWhiteSpace($Sku)) { continue }
                $model = $SurfaceSkuMap[$Sku]
                $entry = Find-EASurfaceUpdateHistoryEntry -Index $surfaceIndex -Model $model
                if (-not $entry) {
                    Write-EALog -Level WARN -Message "Surface: no update history page for model '$model' (SKU '$Sku')."
                    continue
                }
                if (-not $latestByUrl.ContainsKey($entry.Url)) {
                    try {
                        $pageUrl = $entry.Url
                        $pageHtml = Invoke-EAWithRetry -OperationName "SurfaceUpdateHistoryPage" -ScriptBlock {
                            (Invoke-WebRequest -Uri $pageUrl -UseBasicParsing -ErrorAction Stop).Content
                        }
                        $latestByUrl[$entry.Url] = Get-EASurfaceLatestUefi -Html $pageHtml
                    }
                    catch {
                        Write-EALog -Level WARN -Message "Surface: could not load update history for '$($entry.Name)' ($($_.Exception.Message))."
                        $latestByUrl[$entry.Url] = $null
                    }
                }
                $latest = $latestByUrl[$entry.Url]
                if (-not $latest) {
                    Write-EALog -Level WARN -Message "Surface: no UEFI release found for '$($entry.Name)' (SKU '$Sku')."
                    continue
                }
                $Records.Add((New-EAOemBiosRecord -Oem 'Microsoft' -Sku $Sku -Model $model `
                    -Version $latest.Version -Date $latest.Date -CatalogSource 'SurfaceUpdateHistory' -CollectedUtc $CollectedUtc)) | Out-Null
            }
        }
    }
    catch {
        Write-EALog -Level ERROR -Message "Surface catalog collection failed: $($_.Exception.Message)"
    }

    # --- Ingest -------------------------------------------------------------
    Send-EAOemBiosRecords -Records $Records -MonitorToken $MonitorToken `
        -DcrEndpoint $DcrEndpoint -DcrImmutableId $DcrImmutableId -StreamName $StreamName
}
catch {
    Write-EALog -Level ERROR -Message "Unhandled error: $($_.Exception.Message)"
    Write-EALog -Level ERROR -Message "$($_.ScriptStackTrace)"
}

Write-EALog -Level INFO -Message "OemBiosCatalogCollector run complete. Records collected: $($Records.Count)."
#endregion script
