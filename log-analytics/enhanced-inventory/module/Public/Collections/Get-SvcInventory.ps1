function Get-SvcInventory {
    <#
    .SYNOPSIS
        Collects the Windows service list and dependency graph for the local device.

    .DESCRIPTION
        Enumerates every Windows service and records its display/internal name,
        status, dependency relationships and control capabilities. Runs unchanged
        on endpoints, servers and VMs.

        NOTE: although the function is named Get-SvcInventory, its payload key /
        Log Analytics table is "ServicesInventory" (e.g. Workstations_ServicesInventory).
        Name any downstream DCR stream after the LOG name, not the function name.

    .PARAMETER ManagedDeviceName
        Intune managed device name (or Arc resource name on servers).
    .PARAMETER ManagedDeviceID
        Intune managed device id (or Arc vmId on servers).
    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id, or Arc vmId.
    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601).
    .PARAMETER AzureADTenantID
        Entra tenant id.
    .PARAMETER ComputerName
        Local computer name (supplied by the orchestrator).

    .OUTPUTS
        System.Collections.ArrayList of per-service PSObjects.

    .NOTES
        Author   : Enhanced Inventory contributors
        Based on : MSEndpointMgr "Enhanced Inventory" service collector.
    #>
    [CmdletBinding(DefaultParameterSetName = "Endpoint")]
    param (
        [Parameter(ParameterSetName = "Endpoint", Position = 0)]
        [string]
        $ManagedDeviceName,

        [Parameter(ParameterSetName = "Endpoint", Position = 1)]
        [string]
        $ManagedDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 2)]
        [string]
        $AzureADDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 3)]
        [string]
        $AzureADDeviceJoinDate,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 4)]
        [string]
        $AzureADTenantID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 5)]
        [string]
        $ComputerName
    )

    # --- Platform dispatch -----------------------------------------------------
    # Get-Service has no Linux implementation; systemd units are the equivalent and
    # map onto this schema almost one-for-one.
    if ($IsLinux) {
        return Get-LinuxSvcInventory -ManagedDeviceName $ManagedDeviceName -ManagedDeviceID $ManagedDeviceID `
            -AzureADDeviceID $AzureADDeviceID -AzureADDeviceJoinDate $AzureADDeviceJoinDate `
            -AzureADTenantID $AzureADTenantID -ComputerName $ComputerName
    }


    $ServiceList = Get-Service -ErrorAction SilentlyContinue

    $SvcArray = [System.Collections.ArrayList]::new()
    foreach ($Service in $ServiceList) {
        [void]$SvcArray.Add([pscustomobject] @{
                "ComputerName"           = "$ComputerName"
                "ManagedDeviceName"      = "$ManagedDeviceName"
                "ManagedDeviceID"        = "$ManagedDeviceID"
                "AzureADDeviceID"        = "$AzureADDeviceID"
                "SvcDisplayName"         = $Service.DisplayName
                "SvcName"                = $Service.Name
                "SvcStatus"              = $($Service.Status | Out-String).Trim()
                "SvcDependentServices"   = $Service.DependentServices.Name
                "SvcServicesDependedOn"  = $Service.ServicesDependedOn.Name
                "SvcCanPauseAndContinue" = $Service.CanPauseAndContinue
                "SvcCanShutdown"         = $Service.CanShutdown
                "SvcCanStop"             = $Service.CanStop
                "SvcServiceType"         = $($Service.ServiceType | Out-String).Trim()
            })
    }
    return $SvcArray
}

