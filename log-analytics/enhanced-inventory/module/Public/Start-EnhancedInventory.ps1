function Start-EnhancedInventory {
    <#
    .SYNOPSIS
        Entry point that orchestrates Enhanced Inventory collection and uploads the
        result to the Log Analytics ingestion Azure Function.

    .DESCRIPTION
        Start-EnhancedInventory is the single command intended to be deployed to
        endpoints (Intune Proactive Remediation / scheduled task) and to servers
        (Azure Arc run-command / scheduled task). It:

            1. Detects the device context (laptop / desktop / server / VM and the
               management plane - Entra-joined vs. Azure Arc) via Get-DeviceContext.
            2. Builds the common ManagedDeviceInfo identity block from either the
               Arc agent (servers) or the Entra/Intune registry hives (endpoints).
            3. Runs each requested collector, isolating failures so one bad
               collector cannot abort the whole run.
            4. Composes a single payload and POSTs it through Send-Logs.

        Hardware-specific collectors (HP / Dell BIOS, battery, dock, ...) only run
        on matching physical OEM client hardware; they are skipped automatically on
        virtual machines and servers where the vendor WMI providers do not exist.

        Device inventory (Get-DeviceInventory) ALWAYS runs - it is not an optional switch -
        because it supplies the ComputerName and core data the other collectors depend on;
        skipping it would cause downstream failures.

        A CollectionMetadata record is ALSO always produced and attached last: it captures
        the agent/schema version, run timestamp/elapsed, run-as/elevation, and a per-collector
        status (Collected/NoData/Failed + row count + elapsed), so run health is queryable
        in Log Analytics.

        IMPORTANT - log payload keys:
        Each LogPayloads key is built as "$CustomLogs`_<Type>" (e.g.
        Workstations_DeviceInventory when -CustomLogs 'Workstations'). The downstream Data Collection Rule (DCR) streams are
        named after these keys, so the naming convention MUST be preserved.

    .PARAMETER Uri
        The Azure Function ingestion endpoint (LogCollectorAPI) the payload is POSTed to.

    .PARAMETER CollectAppInventory
        Collect installed applications (machine + current user).

    .PARAMETER CollectBIOSSettingInventory
        Cross-vendor BIOS settings (HP/Dell/Lenovo) in one table - detects the vendor and
        dispatches to the matching helper. (HP battery/dock/Secure Platform/Sure Recover
        have no switches of their own - they enrich the cross-vendor BatteryHealth /
        DockHealth / PlatformSecurity collectors automatically.)

    .PARAMETER CollectBatteryHealthInventory
        Cross-vendor battery health via powercfg. Runs on any device with a battery
        (laptop, any OEM); returns nothing on desktops/servers/VMs.

    .PARAMETER CollectDockHealthInventory
        Cross-vendor docking-station detection (HP/Dell/Lenovo/generic) via PnP. Reports
        attached dock model + driver version; returns nothing when no dock is attached.

    .PARAMETER CollectPlatformSecurityInventory
        Cross-vendor platform security posture: Secure Boot, TPM, virtualization-based
        security / HVCI / Credential Guard, BIOS admin-password, BitLocker (all volumes),
        Defender, expiring certs, management state and local admins. Runs on any device.

    .PARAMETER CollectSystemConfigInventory
        System configuration snapshot: printers, startup items, non-Microsoft scheduled
        tasks, local groups and environment variables (names only, see -IncludeEnvironmentValues).

    .PARAMETER IncludeEnvironmentValues
        Also record the values of environment variables. Off by default, because values can hold
        passwords, keys and connection strings; without it only the names are recorded.

    .PARAMETER AllowVendorDownloads
        Allow the vendor collectors to install modules from the PowerShell Gallery and to
        download HP's dock firmware package. Off by default, also with -CollectAll: Dell BIOS
        settings are then only read when DellBIOSProvider is already installed, and the firmware
        version of an HP dock is not read.

    .PARAMETER CollectServicesInventory
        Collect the Windows service list and dependency graph.

    .PARAMETER CollectAll
        Enables every collector. Vendor collectors still self-gate on hardware match.

    .PARAMETER CustomSite
        Optional free-form site label, stamped on the payload as SiteID for downstream
        grouping.

    .PARAMETER CustomLogs
        Audience prefix applied to every LogPayloads key (and therefore the DCR stream
        and destination table). Supplied by the deployment, not defaulted by the agent:
        'Workstations' for the workstation deployment, or 'Servers' for the server
        scheduled task / systemd timer. If omitted the keys arrive as "_DeviceInventory" (leading underscore stripped to the unprefixed
        stream) - intended only for local/manual testing.

    .PARAMETER RandomizeCollection
        Sleep a random interval (up to -RandomizeMinutes) before collecting, to spread
        Azure Function load in large estates. Off by default.

    .PARAMETER RandomizeMinutes
        Maximum minutes to randomize over when -RandomizeCollection is set (1-50, default 30).

    .EXAMPLE
        Start-EnhancedInventory -Uri $FunctionUri -CollectAll -CustomLogs "Workstations"

    .EXAMPLE
        Start-EnhancedInventory -Uri $FunctionUri -CollectAppInventory   # device inventory always runs

    .NOTES
        Author       : Enhanced Inventory contributors
        Based on     : MSEndpointMgr "Enhanced Inventory"
                       https://msendpointmgr.com/2022/01/17/securing-intune-enhanced-inventory-with-azure-function/
        HP collectors: Gary Blok | HP Inc | @gwblok | GARYTOWN.COM (see module Notes/attribution).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $Uri,

        [Parameter()]
        [switch]
        $CollectAppInventory,

        [Parameter()]
        [switch]
        $CollectBIOSSettingInventory,

        [Parameter()]
        [switch]
        $CollectBatteryHealthInventory,

        [Parameter()]
        [switch]
        $CollectDockHealthInventory,

        [Parameter()]
        [switch]
        $CollectPlatformSecurityInventory,

        [Parameter()]
        [switch]
        $CollectSystemConfigInventory,

        [Parameter()]
        [switch]
        $IncludeEnvironmentValues,

        [Parameter()]
        [switch]
        $AllowVendorDownloads,

        [Parameter()]
        [switch]
        $CollectServicesInventory,

        [Parameter()]
        [switch]
        $CollectAll,

        [Parameter()]
        [string]
        $CustomSite,

        [Parameter()]
        [string]
        $CustomLogs,

        # Spread Function App load in large estates by sleeping a random interval
        # (up to -RandomizeMinutes) before collecting, once past provisioning day.
        [Parameter()]
        [switch]
        $RandomizeCollection,

        [Parameter()]
        [ValidateRange(1, 50)]
        [int]
        $RandomizeMinutes = 30
    )

    #region initialize ---------------------------------------------------------
    # One log file per run, also when a session starts more than one run.
    $script:EnhancedInventoryLogFile = try { Get-LogFilePath } catch { $null }
    Write-Log -Message "===== Enhanced Inventory run started (PID $PID) =====" -Component "Start-EnhancedInventory"

    # Time the whole run and record each collector's outcome for the CollectionMetadata
    # record (queryable run health in Log Analytics).
    $RunStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $CollectorResults = [System.Collections.ArrayList]::new()

    if ($CollectAll) {
        $CollectAppInventory = $true
        $CollectBIOSSettingInventory = $true
        $CollectBatteryHealthInventory = $true
        $CollectDockHealthInventory = $true
        $CollectPlatformSecurityInventory = $true
        $CollectSystemConfigInventory = $true
        $CollectServicesInventory = $true
    }

    # Detect device type and management plane once, up front.
    $DeviceContext = Get-DeviceContext
    # Published in module scope so the collectors' Linux dispatch can reuse it
    # rather than re-probing DMI / systemd-detect-virt once per collector.
    $script:EnhancedInventoryDeviceContext = $DeviceContext
    Write-Log -Message ("Context: Platform={0}; FormFactor={1}; Manufacturer={2}; Model={3}; Virtual={4}; Arc={5}; AzureVM={6}; EntraJoined={7}; Elevated={8}" -f `
            $DeviceContext.Platform, $DeviceContext.FormFactor, $DeviceContext.Manufacturer, $DeviceContext.Model, `
            $DeviceContext.IsVirtual, $DeviceContext.IsArcConnected, $DeviceContext.IsAzureVm, `
            $DeviceContext.IsEntraJoined, $DeviceContext.IsElevated) `
        -Component "Start-EnhancedInventory"

    if (-not $DeviceContext.IsElevated) {
        Write-Log -Message "Not running elevated - TPM/BitLocker/BIOS queries may return partial data." -Severity Warning -Component "Start-EnhancedInventory"
    }

    # Build the common identity block used by every collector. There are three
    # management planes, checked in priority order:
    #   1. Azure Arc-connected machine  -> identity from the Arc agent
    #   2. Native Azure VM (IMDS)        -> identity from Instance Metadata
    #   3. Entra/Intune-joined endpoint  -> identity from the registry hives
    # Arc machines carry their ARM id in ArcResourceId; native Azure VMs carry it
    # in $AzureResourceId. The ingestion endpoint validates whichever is present
    # against ARM. (Endpoints have neither and are validated via Graph.)
    $AzureResourceId = $null
    if ($DeviceContext.IsArcConnected) {
        $ArcInfo = $DeviceContext.ArcInfo
        Write-Log -Message "Arc machine: $($ArcInfo.resourceName) | Status: $($ArcInfo.status) | ResourceId: $($ArcInfo.resourceId)" -Component "Start-EnhancedInventory"
        $ManagedDeviceInfo = @{
            ManagedDeviceName     = $ArcInfo.resourceName
            ManagedDeviceID       = $ArcInfo.vmId
            AzureADDeviceID       = $ArcInfo.vmId
            # Arc agent does not expose a join date; assume already past provisioning.
            AzureADDeviceJoinDate = (Get-Date).AddDays(-5).ToString("o")
            AzureADTenantID       = $ArcInfo.tenantId
        }
        # NOTE: the log-name prefix is NOT defaulted here. The audience prefix
        # (e.g. 'Workstations' or 'Servers') is supplied
        # by the caller via -CustomLogs from the deployment (Proactive Remediation /
        # scheduled task), so routing is owned by the deployment, not the agent.
    }
    elseif ($DeviceContext.IsAzureVm) {
        $ArcInfo = $null
        $AzureVmInfo = $DeviceContext.AzureVmInfo
        $AzureResourceId = $AzureVmInfo.resourceId
        Write-Log -Message "Azure VM: $($AzureVmInfo.name) | vmId: $($AzureVmInfo.vmId) | ResourceId: $($AzureVmInfo.resourceId)" -Component "Start-EnhancedInventory"

        # Best-effort tenant id from the VM's managed-identity token (the 'tid'
        # claim). Not every VM has a managed identity, so on any failure we send an
        # empty tenant and rely on the endpoint's subscription allow-list + ARM
        # lookup (which already proves the resource lives in your tenant).
        $AzureTenantId = ""
        try {
            $TokenArgs = @{
                Method      = "Get"
                Uri         = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://management.azure.com/"
                Headers     = @{ Metadata = "true" }
                TimeoutSec  = 5
                ErrorAction = "Stop"
            }
            if ($PSVersionTable.PSVersion.Major -ge 6) { $TokenArgs["NoProxy"] = $true }
            $AccessToken = (Invoke-RestMethod @TokenArgs).access_token
            if ($AccessToken) {
                # Decode the JWT payload segment (base64url) to read the tenant id.
                $PayloadSegment = $AccessToken.Split(".")[1].Replace("-", "+").Replace("_", "/")
                switch ($PayloadSegment.Length % 4) { 2 { $PayloadSegment += "==" } 3 { $PayloadSegment += "=" } }
                $TokenClaims = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($PayloadSegment)) | ConvertFrom-Json
                $AzureTenantId = "$($TokenClaims.tid)"
            }
        }
        catch {
            Write-Log -Message "Could not resolve tenant from IMDS managed-identity token: $($_.Exception.Message)" -Severity Warning -Component "Start-EnhancedInventory"
        }

        $ManagedDeviceInfo = @{
            ManagedDeviceName     = $AzureVmInfo.name
            ManagedDeviceID       = $AzureVmInfo.vmId
            AzureADDeviceID       = $AzureVmInfo.vmId
            # IMDS does not expose a join date; assume already past provisioning.
            AzureADDeviceJoinDate = (Get-Date).AddDays(-5).ToString("o")
            AzureADTenantID       = $AzureTenantId
        }
    }
    else {
        $ArcInfo = $null
        $ManagedDeviceInfo = @{
            ManagedDeviceName     = Get-ManagedDeviceName
            ManagedDeviceID       = Get-ManagedDeviceID
            AzureADDeviceID       = Get-AzureADDeviceID
            AzureADDeviceJoinDate = Get-AzureADJoinDate
            AzureADTenantID       = Get-AzureADTenantID
        }
    }

    # Set Log Analytics log names. DO NOT change the "$CustomLogs`_<Type>" pattern -
    # the downstream DCR streams/tables are named after these keys.
    $AppLogName = "$CustomLogs`_AppInventory"
    $DeviceLogName = "$CustomLogs`_DeviceInventory"
    $BIOSSettingLogName = "$CustomLogs`_BIOSSettingInventory"
    $BatteryHealthLogName = "$CustomLogs`_BatteryHealthInventory"
    $DockHealthLogName = "$CustomLogs`_DockHealthInventory"
    $PlatformSecurityLogName = "$CustomLogs`_PlatformSecurityInventory"
    $SystemConfigLogName = "$CustomLogs`_SystemConfigInventory"
    $ServiceLogName = "$CustomLogs`_ServicesInventory"
    $MetadataLogName = "$CustomLogs`_CollectionMetadata"
    #endregion initialize

    #region provisioning-guard -------------------------------------------------
    # Skip collection on "provisioning day" so freshly enrolled endpoints are not
    # inventoried mid-setup; spread load afterwards if randomisation is enabled.
    if ($ManagedDeviceInfo.AzureADDeviceJoinDate -and $ManagedDeviceInfo.AzureADDeviceJoinDate -ne "NotJoinedToTenant") {
        try {
            $JoinDate = [datetime]$ManagedDeviceInfo.AzureADDeviceJoinDate
            $DelayDate = $JoinDate.AddDays(1)
            $CompareDate = ((Get-Date) - $DelayDate)
            if ($CompareDate.TotalDays -ge 0) {
                # Spread Function App load if requested (keep under 50 min for PR timeout).
                if ($RandomizeCollection) {
                    $RandomizerSeconds = $RandomizeMinutes * 60
                    $ExecuteInSeconds = (Get-Random -Maximum $RandomizerSeconds -Minimum 1)
                    Write-Log -Message "Randomising execution: sleeping $ExecuteInSeconds seconds." -Component "Start-EnhancedInventory"
                    Start-Sleep -Seconds $ExecuteInSeconds
                }
            }
            else {
                Write-Log -Message "Device recently added; inventory will not run before $DelayDate. Exiting." -Severity Warning -Component "Start-EnhancedInventory"
                return  # use return (not Exit) so we never kill the host/agent process.
            }
        }
        catch {
            Write-Log -Message "Could not evaluate join date '$($ManagedDeviceInfo.AzureADDeviceJoinDate)': $($_.Exception.Message)" -Severity Warning -Component "Start-EnhancedInventory"
        }
    }
    else {
        # Not joined to a tenant - stamp identity so logs still correlate by ComputerName.
        Write-Log -Message "Device is not joined to a tenant; using NotJoinedToTenant identity." -Severity Warning -Component "Start-EnhancedInventory"
        $ManagedDeviceInfo = @{
            ManagedDeviceName     = "NotJoinedToTenant"
            ManagedDeviceID       = "NotJoinedToTenant"
            AzureADDeviceID       = "NotJoinedToTenant"
            AzureADDeviceJoinDate = "NotJoinedToTenant"
            AzureADTenantID       = "NotJoinedToTenant"
        }
    }
    #endregion provisioning-guard

    #region collect ------------------------------------------------------------
    # Each collector runs through Invoke-Collector (Private), which isolates failures,
    # logs, and attaches the result to $LogPayLoad. The payload is passed explicitly.
    $LogPayLoad = New-Object -TypeName PSObject

    # Device inventory ALWAYS runs first (it is not an optional switch): it supplies the
    # ComputerName and core hardware data the other collectors rely on, so skipping it
    # would cause downstream failures.
    Invoke-Collector -Name "DeviceInventory" -LogName $DeviceLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-DeviceInventory @ManagedDeviceInfo }
    $DeviceInventory = $LogPayLoad.$DeviceLogName

    # ComputerName is required by the App/Service/vendor collectors. Prefer the value
    # from DeviceInventory, falling back to the live hostname if collection returned nothing.
    # $env:COMPUTERNAME does not exist on Linux; [Environment]::MachineName is the
    # cross-platform equivalent and resolves correctly on both.
    $ResolvedComputerName = if ($DeviceInventory) { "$($DeviceInventory.ComputerName)" }
    elseif ($env:COMPUTERNAME) { $env:COMPUTERNAME }
    else { [System.Environment]::MachineName }
    $ManagedDeviceInfo["ComputerName"] = $ResolvedComputerName

    if ($CollectAppInventory) {
        Invoke-Collector -Name "AppInventory" -LogName $AppLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-AppInventory @ManagedDeviceInfo }
    }

    if ($CollectServicesInventory) {
        Invoke-Collector -Name "ServicesInventory" -LogName $ServiceLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-SvcInventory @ManagedDeviceInfo }
    }

    if ($CollectSystemConfigInventory) {
        Invoke-Collector -Name "SystemConfigInventory" -LogName $SystemConfigLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-SystemConfigInventory @ManagedDeviceInfo -IncludeEnvironmentValues:$IncludeEnvironmentValues }
    }

    # Cross-vendor collectors below run on ANY device (not gated on manufacturer);
    # each returns $null when not applicable (e.g. no battery / no dock).

    # Battery health (powercfg) - any device with a battery.
    if ($CollectBatteryHealthInventory) {
        Invoke-Collector -Name "BatteryHealthInventory" -LogName $BatteryHealthLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-BatteryHealthInventory @ManagedDeviceInfo }
    }

    # Dock detection (PnP) - HP/Dell/Lenovo/generic docks.
    if ($CollectDockHealthInventory) {
        Invoke-Collector -Name "DockHealthInventory" -LogName $DockHealthLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-DockHealthInventory @ManagedDeviceInfo -AllowVendorDownloads:$AllowVendorDownloads }
    }

    # Platform security posture (Secure Boot / TPM / VBS / Credential Guard / BIOS password).
    if ($CollectPlatformSecurityInventory) {
        Invoke-Collector -Name "PlatformSecurityInventory" -LogName $PlatformSecurityLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-PlatformSecurityInventory @ManagedDeviceInfo }
    }

    # BIOS settings - single cross-vendor collector. It detects the manufacturer,
    # self-gates on physical client hardware (skips VMs/servers), and dispatches to the
    # matching vendor helper (HP/Dell/Lenovo), so one table covers every vendor.
    if ($CollectBIOSSettingInventory) {
        Invoke-Collector -Name "BIOSSettingInventory" -LogName $BIOSSettingLogName -PayLoad $LogPayLoad -Results $CollectorResults -Collector { Get-BIOSSettingInventory @ManagedDeviceInfo -AllowVendorDownloads:$AllowVendorDownloads }
    }

    # Collection metadata - run-health record built from the collector results above,
    # attached last so it captures every collector's status/row count/elapsed.
    $RunStopwatch.Stop()
    $MetadataRecord = [System.Collections.Generic.List[PSObject]]::new()
    $MetadataRecord.Add([pscustomobject] @{
            "ComputerName"      = $ResolvedComputerName
            "ManagedDeviceName" = "$($ManagedDeviceInfo.ManagedDeviceName)"
            "ManagedDeviceID"   = "$($ManagedDeviceInfo.ManagedDeviceID)"
            "AzureADDeviceID"   = "$($ManagedDeviceInfo.AzureADDeviceID)"
            "AgentVersion"      = "$script:EnhancedInventoryModuleVersion"
            "SchemaVersion"     = "$script:EnhancedInventorySchemaVersion"
            "RunTimestampUtc"   = (Get-Date).ToUniversalTime().ToString("o")
            "RunElapsedSeconds" = [math]::Round($RunStopwatch.Elapsed.TotalSeconds, 1)
            "RanAsUser"         = "$(if ($env:USERNAME) { $env:USERNAME } else { [System.Environment]::UserName })"
            "IsElevated"        = "$($DeviceContext.IsElevated)"
            "PSEdition"         = "$($PSVersionTable.PSEdition)"
            "PSVersion"         = "$($PSVersionTable.PSVersion)"
            "OSName"            = "$($DeviceInventory.OSName)"
            "FormFactor"        = "$($DeviceContext.FormFactor)"
            "IsVirtual"         = "$($DeviceContext.IsVirtual)"
            "IsArcConnected"    = "$($DeviceContext.IsArcConnected)"
            "Platform"          = "$($DeviceContext.Platform)"
            "KernelVersion"     = "$($DeviceContext.KernelVersion)"
            "IsAzureVm"         = "$($DeviceContext.IsAzureVm)"
            "CollectorResults"  = $CollectorResults
        })
    $LogPayLoad | Add-Member -NotePropertyMembers @{ $MetadataLogName = $MetadataRecord } -Force
    #endregion collect

    #region compose & send -----------------------------------------------------
    $MainPayLoad = [PSCustomObject]@{
        ArcResourceId   = $ArcInfo.resourceId
        AzureResourceId = $AzureResourceId
        AzureADTenantID = $ManagedDeviceInfo.AzureADTenantID
        AzureADDeviceID = $ManagedDeviceInfo.AzureADDeviceID
        SiteID          = $CustomSite
        LogPayloads     = $LogPayLoad
    }

    Write-Log -Message "Uploading payload to ingestion endpoint." -Component "Start-EnhancedInventory"
    $FunctionResponse = Send-Logs -Uri $Uri -LogPayLoad $MainPayLoad
    Write-Log -Message "Ingestion response: $FunctionResponse" -Component "Start-EnhancedInventory"
    Write-Log -Message "===== Enhanced Inventory run finished =====" -Component "Start-EnhancedInventory"

    Write-Output $FunctionResponse
    #endregion compose & send
}

