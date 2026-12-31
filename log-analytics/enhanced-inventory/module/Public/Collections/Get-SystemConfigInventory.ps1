function Get-SystemConfigInventory {
    <#
    .SYNOPSIS
        Helpdesk-oriented system configuration snapshot: printers, startup items and
        non-Microsoft scheduled tasks.

    .DESCRIPTION
        Captures the configuration items that drive a large share of helpdesk tickets but
        are too list-heavy to belong on the DeviceInventory record. Returns a single
        record with these nested collections:
          * Printers        - installed printers (name, driver, port, shared, default)
          * StartupItems     - Win32_StartupCommand entries (name, command, location, user)
          * ScheduledTasks   - enabled, non-Microsoft scheduled tasks (path, name, state)
          * LocalGroups      - local groups and their members (moved here from DeviceInventory)
          * Environment      - environment variables, names only unless -IncludeEnvironmentValues is set

        Each section is individually guarded so a provider failure degrades that section
        to empty rather than aborting. Runs on endpoints, servers and VMs.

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
    .PARAMETER IncludeEnvironmentValues
        Also record the values of environment variables. Off by default, because values can hold
        passwords, keys and connection strings; without it only the names are recorded.

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single config record.

    .NOTES
        Author : Enhanced Inventory contributors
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
        $ComputerName,

        [Parameter(ParameterSetName = "Endpoint")]
        [switch]
        $IncludeEnvironmentValues
    )

    # --- Platform dispatch -----------------------------------------------------
    # The five dynamic columns (printers, startup, scheduled tasks, groups,
    # environment) all have direct Linux sources, so no schema change is needed.
    if ($IsLinux) {
        return Get-LinuxSystemConfigInventory -ManagedDeviceName $ManagedDeviceName -ManagedDeviceID $ManagedDeviceID `
            -AzureADDeviceID $AzureADDeviceID -AzureADDeviceJoinDate $AzureADDeviceJoinDate `
            -AzureADTenantID $AzureADTenantID -ComputerName $ComputerName `
            -IsElevated:([bool]$script:EnhancedInventoryDeviceContext.IsElevated) `
            -IncludeEnvironmentValues:$IncludeEnvironmentValues
    }


    function Get-Safe {
        param([scriptblock]$Script, $Default = $null)
        try { & $Script } catch { $Default }
    }

    # --- Printers -------------------------------------------------------------
    $printerArray = [System.Collections.ArrayList]::new()
    $printers = Get-Safe { Get-Printer -ErrorAction Stop }
    foreach ($printer in $printers) {
        [void]$printerArray.Add([pscustomobject] @{
                "Name"       = "$($printer.Name)"
                "DriverName" = "$($printer.DriverName)"
                "PortName"   = "$($printer.PortName)"
                "Shared"     = "$($printer.Shared)"
                "Published"  = "$($printer.Published)"
                "Type"       = "$($printer.Type)"
            })
    }

    # --- Startup items --------------------------------------------------------
    $startupArray = [System.Collections.ArrayList]::new()
    $startupItems = Get-Safe { Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction Stop }
    foreach ($startupItem in $startupItems) {
        [void]$startupArray.Add([pscustomobject] @{
                "Name"     = "$($startupItem.Name)"
                "Command"  = "$($startupItem.Command)"
                "Location" = "$($startupItem.Location)"
                "User"     = "$($startupItem.User)"
            })
    }

    # --- Scheduled tasks (enabled, non-Microsoft) -----------------------------
    $taskArray = [System.Collections.ArrayList]::new()
    $scheduledTasks = Get-Safe {
        Get-ScheduledTask -ErrorAction Stop |
            Where-Object { $_.State -ne "Disabled" -and $_.TaskPath -notlike "\Microsoft\*" }
    }
    foreach ($scheduledTask in $scheduledTasks) {
        [void]$taskArray.Add([pscustomobject] @{
                "TaskName" = "$($scheduledTask.TaskName)"
                "TaskPath" = "$($scheduledTask.TaskPath)"
                "State"    = "$($scheduledTask.State)"
                "Author"   = "$($scheduledTask.Author)"
            })
    }

    # --- Local groups + members (moved from DeviceInventory) ------------------
    $groupArray = [System.Collections.ArrayList]::new()
    $localGroups = Get-Safe { Get-LocalGroup -ErrorAction Stop }
    foreach ($localGroup in $localGroups) {
        $members = Get-Safe { Get-LocalGroupMember -Group $localGroup -ErrorAction Stop | Select-Object -Property Name, ObjectClass, PrincipalSource }
        [void]$groupArray.Add([pscustomobject] @{
                "Group"   = $localGroup.Name
                "Members" = @($members)
            })
    }

    # --- Environment variables ------------------------------------------------
    # The value stays empty by default: machine and user variables can hold secrets.
    $environmentArray = [System.Collections.ArrayList]::new()
    $environmentVariables = Get-Safe { Get-CimInstance -ClassName Win32_Environment -ErrorAction Stop }
    foreach ($environmentVariable in $environmentVariables) {
        [void]$environmentArray.Add([pscustomobject] @{
                "Name"     = $environmentVariable.Name
                "UserName" = $environmentVariable.UserName
                "Value"    = if ($IncludeEnvironmentValues) { "$($environmentVariable.VariableValue)" } else { "" }
            })
    }

    $ConfigInventory = [System.Collections.Generic.List[PSObject]]::new()
    $ConfigInventory.Add([pscustomobject] @{
            "ComputerName"      = "$ComputerName"
            "ManagedDeviceName" = "$ManagedDeviceName"
            "ManagedDeviceID"   = "$ManagedDeviceID"
            "AzureADDeviceID"   = "$AzureADDeviceID"
            "Printers"          = $printerArray
            "StartupItems"      = $startupArray
            "ScheduledTasks"    = $taskArray
            "LocalGroups"       = $groupArray
            "Environment"       = $environmentArray
        })
    return $ConfigInventory
}

