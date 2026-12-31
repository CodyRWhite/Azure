function Invoke-Collector {
    <#
    .SYNOPSIS
        Runs a single inventory collector with error isolation and logging, attaching its
        result to the shared payload.

    .DESCRIPTION
        Standardises how Start-EnhancedInventory runs each collector so one failing
        collector cannot abort the whole run. Replaces the previous in-line scriptblock
        (which closed over the payload variable) with an explicit-parameter function:

          * -Collector is a scriptblock that produces the collector's result. Invoking a
            scriptblock parameter with the call operator (& $Collector) is the correct,
            intended PowerShell pattern.
          * -PayLoad is the payload object the result is attached to. PSObject is a
            reference type, so adding a member here is visible to the caller.

        When the collector returns data it is attached under -LogName; when it returns
        $null nothing is attached; when it throws the error is logged and swallowed.

    .PARAMETER Name
        Friendly collector name for log messages.

    .PARAMETER LogName
        The LogPayloads key (e.g. "Workstations_DeviceInventory") the result is attached under.

    .PARAMETER PayLoad
        The payload PSObject to attach the result to (mutated in place).

    .PARAMETER Collector
        Scriptblock that runs the collector and returns its result.

    .PARAMETER Component
        Component label for the CMTrace log. Defaults to "Start-EnhancedInventory".

    .PARAMETER Results
        Optional ArrayList the function appends a per-collector status record to
        (Name, LogName, Status, RowCount, ElapsedMs, Error, Note). Start-EnhancedInventory
        uses this to build the CollectionMetadata run-health record.

    .OUTPUTS
        None. The result is attached to -PayLoad; a status record is appended to -Results.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $Name,

        [Parameter(Mandatory = $true)]
        [string]
        $LogName,

        [Parameter(Mandatory = $true)]
        [psobject]
        $PayLoad,

        [Parameter(Mandatory = $true)]
        [scriptblock]
        $Collector,

        [Parameter()]
        [string]
        $Component = "Start-EnhancedInventory",

        [Parameter()]
        [System.Collections.ArrayList]
        $Results
    )

    $status = "NoData"
    $rowCount = 0
    $errorText = ""
    $script:EnhancedInventoryCollectorNote = ""   # Set-CollectorNote fills it
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        Write-Log -Message "Collecting: $Name" -Component $Component
        $result = & $Collector
        if ($null -ne $result) {
            $PayLoad | Add-Member -NotePropertyMembers @{ $LogName = $result } -Force
            $rowCount = @($result).Count
            $status = "Collected"
            Write-Log -Message "Collected: $Name ($rowCount row(s))" -Component $Component
        }
        else {
            Write-Log -Message "No data returned by: $Name (skipped attaching)." -Component $Component
        }
    }
    catch {
        $status = "Failed"
        $errorText = $_.Exception.Message
        Write-Log -Message "Collector '$Name' failed: $errorText" -Severity Error -Component $Component
    }
    finally {
        $stopwatch.Stop()
        if ($PSBoundParameters.ContainsKey("Results") -and $null -ne $Results) {
            [void]$Results.Add([pscustomobject]@{
                    "Name"      = $Name
                    "LogName"   = $LogName
                    "Status"    = $status
                    "RowCount"  = $rowCount
                    "ElapsedMs" = [int]$stopwatch.ElapsedMilliseconds
                    "Error"     = $errorText
                    "Note"      = "$script:EnhancedInventoryCollectorNote"
                })
        }
    }
}

