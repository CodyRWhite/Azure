function Get-LinuxSvcInventory {
    <#
    .SYNOPSIS
        Projects systemd service units onto the shared ServicesInventory schema.

    .DESCRIPTION
        The Linux implementation behind Get-SvcInventory's platform dispatch.
        systemd maps onto the Windows service schema more cleanly than any other
        collector in this module:

            SvcName                  unit id (nginx.service)
            SvcDisplayName           unit Description=
            SvcStatus                ActiveState (active/inactive/failed/activating)
            SvcServiceType           unit Type= (simple/forking/oneshot/notify/dbus)
            SvcServicesDependedOn    Requires=  - what this unit needs
            SvcDependentServices     RequiredBy= - what needs this unit
            SvcCanStop               false only for units systemd refuses to stop
                                     (RefuseManualStop / static init units)
            SvcCanPauseAndContinue   always false: systemd has no pause verb, so
                                     reporting anything else would be a fabrication
            SvcCanShutdown           always true - every unit participates in
                                     ordered shutdown

        SvcStatus deliberately carries ActiveState rather than SubState. ActiveState
        has a small closed vocabulary that lines up with the Windows Running/Stopped
        values, so fleet-wide "how many hosts have service X stopped" queries work
        across both platforms; SubState is unit-type-specific (running, exited,
        dead, waiting, ...) and would fragment the same question into many answers.
        SubState is still carried in its own column for the cases where the
        distinction matters - a oneshot unit that is "inactive (dead)" after a
        successful run looks identical to a crashed daemon without it.

    .PARAMETER ManagedDeviceName
        Arc resource name or Azure VM name.

    .PARAMETER ManagedDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceID
        Arc/IMDS vmId.

    .PARAMETER AzureADDeviceJoinDate
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER AzureADTenantID
        Accepted for splatting parity with the Windows collector; unused.

    .PARAMETER ComputerName
        Resolved host name, supplied by the orchestrator.

    .EXAMPLE
        Get-LinuxSvcInventory @ManagedDeviceInfo

    .OUTPUTS
        System.Collections.Generic.List[PSObject], one record per service unit.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter()] [string] $ManagedDeviceName,
        [Parameter()] [string] $ManagedDeviceID,
        [Parameter()] [string] $AzureADDeviceID,
        [Parameter()] [string] $AzureADDeviceJoinDate,
        [Parameter()] [string] $AzureADTenantID,
        [Parameter()] [string] $ComputerName
    )

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        $ComputerName = try { "$(Get-Content -LiteralPath '/proc/sys/kernel/hostname' -Raw -ErrorAction Stop)".Trim() }
        catch { [System.Environment]::MachineName }
    }

    # Filter nulls before counting: @($null).Count is 1 in PowerShell, so a null
    # result would slip past an emptiness check and then emit one all-null row.
    $Units = @(Get-LinuxSystemdUnit | Where-Object { $null -ne $_ })
    if ($Units.Count -eq 0) { return $null }

    $ServiceInventory = [System.Collections.Generic.List[PSObject]]::new()
    foreach ($Unit in $Units) {
        # A masked unit or one systemd marks static cannot be manually stopped.
        $CanStop = $Unit.UnitFileState -notin @("masked", "masked-runtime")

        $ServiceInventory.Add([pscustomobject]@{
                "ComputerName"           = "$ComputerName"
                "ManagedDeviceName"      = "$ManagedDeviceName"
                "ManagedDeviceID"        = "$ManagedDeviceID"
                "AzureADDeviceID"        = "$AzureADDeviceID"
                "SvcDisplayName"         = $Unit.DisplayName
                "SvcName"                = $Unit.Name
                "SvcStatus"              = $Unit.ActiveState
                # @() so a unit with exactly one dependency still serialises as
                # an array; these are dynamic columns that report queries mv-expand.
                "SvcDependentServices"   = @($Unit.RequiredBy)
                "SvcServicesDependedOn"  = @($Unit.Requires)
                # Real booleans, not strings: SvcCan* are declared boolean in the DCR
                # and that table has no streamColumns override, so the typed schema is
                # also the wire schema. The Windows collector likewise sends booleans.
                "SvcCanPauseAndContinue" = $false
                "SvcCanShutdown"         = $true
                "SvcCanStop"             = $CanStop
                "SvcServiceType"         = $Unit.ServiceType
                # --- Linux-only additions (new columns on the shared table) ------
                "SvcSubState"            = $Unit.SubState
                "SvcLoadState"           = $Unit.LoadState
                "SvcStartupType"         = $Unit.UnitFileState
            })
    }

    return $ServiceInventory
}

