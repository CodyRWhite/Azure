function ConvertTo-HelpdeskTicket {
    <#
    .SYNOPSIS
        Flattens one TOPdesk incident into the row shape the reports consume.

    .DESCRIPTION
        Every lookup field on an incident arrives as an object rather than a string, and the
        property holding the readable value is not consistent: some carry dynamicName, some
        only name. Get-HelpdeskName tries both.

        Resolution is measured to COMPLETED where it exists and falls back to closed. An
        incident can sit closed but not completed, and completion is the moment the caller
        stopped waiting. This also matters for SLA: TOPdesk extends targetDate by any hold
        duration, so measuring against completedDate already excludes time spent waiting on
        the user. Measuring on closure instead inflates the breach count, because a finished
        ticket can wait days to be closed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Incident
    )

    if (-not $Incident.creationDate) { return $null }

    $created   = [datetime]$Incident.creationDate
    $closed    = if ($Incident.closedDate)    { [datetime]$Incident.closedDate }    else { $null }
    $completed = if ($Incident.completedDate) { [datetime]$Incident.completedDate } else { $null }
    $responded = if ($Incident.responseDate)  { [datetime]$Incident.responseDate }  else { $null }
    $target    = if ($Incident.targetDate)    { [datetime]$Incident.targetDate }    else { $null }
    $resolvedAt = if ($completed) { $completed } elseif ($closed) { $closed } else { $null }

    [pscustomobject]@{
        Number          = [string]$Incident.number
        Created         = $created
        Resolved        = $resolvedAt
        CompletedOn     = $completed
        ClosedOn        = $closed
        Responded       = $responded
        Target          = $target
        ResponseHours   = if ($responded)  { [Math]::Round(($responded  - $created).TotalHours, 2) } else { $null }
        ResolutionHours = if ($resolvedAt) { [Math]::Round(($resolvedAt - $created).TotalHours, 2) } else { $null }
        MetTarget       = if ($target -and $resolvedAt) { $resolvedAt -le $target } else { $null }
        Open            = (-not $resolvedAt)
        Caller          = Get-HelpdeskName $Incident.caller
        Branch          = Get-HelpdeskName $Incident.callerBranch
        Category        = Get-HelpdeskName $Incident.category
        Subcategory     = Get-HelpdeskName $Incident.subcategory
        CallType        = Get-HelpdeskName $Incident.callType
        EntryType       = Get-HelpdeskName $Incident.entryType
        Priority        = Get-HelpdeskName $Incident.priority
        Operator        = Get-HelpdeskName $Incident.operator
        OperatorGroup   = Get-HelpdeskName $Incident.operatorGroup
        ClosureCode     = Get-HelpdeskName $Incident.closureCode
        Status          = [string]$Incident.status
        Processing      = [string]$Incident.processingStatus
        OnHold          = [bool]$Incident.onHold
        OnHoldDuration  = if ($null -ne $Incident.onHoldDuration) { $Incident.onHoldDuration } else { $null }
        Feedback        = if ($null -ne $Incident.feedbackRating) { $Incident.feedbackRating } else { $null }
        TimeSpentMin    = if ($null -ne $Incident.timeSpent) { $Incident.timeSpent } else { $null }
        Escalation      = [string]$Incident.escalationStatus
        MajorCall       = [bool]$Incident.majorCall
        Subject         = [string]$Incident.briefDescription
    }
}

function Get-HelpdeskName {
    <#
    .SYNOPSIS
        Reads the readable value out of a TOPdesk lookup object.
    #>
    [CmdletBinding()]
    param([object]$Value)

    if (-not $Value) { return "" }
    if ($Value -is [string]) { return $Value }
    foreach ($property in @("dynamicName", "name")) {
        $names = @($Value.PSObject.Properties | ForEach-Object { $_.Name })
        if ($names -contains $property -and $Value.$property) {
            return [string]$Value.$property
        }
    }
    return ""
}

function Get-HelpdeskProperty {
    <#
    .SYNOPSIS
        Reads a property that may not be present on the object at all.

    .DESCRIPTION
        TOPdesk omits properties rather than returning them null: a person record with no
        archive state simply has no "archived" property. Under Set-StrictMode that is a
        terminating error, not a null, so every optional field has to be asked for this way.
        The persons endpoint is where this bites; incidents happen to return a full shape.
    #>
    [CmdletBinding()]
    param(
        [object]$Object,
        [Parameter(Mandatory)][string]$Name,
        [object]$Default = $null
    )

    if ($null -eq $Object) { return $Default }
    $names = @($Object.PSObject.Properties | ForEach-Object { $_.Name })
    if ($names -notcontains $Name) { return $Default }
    $value = $Object.$Name
    if ($null -eq $value) { return $Default }
    return $value
}
