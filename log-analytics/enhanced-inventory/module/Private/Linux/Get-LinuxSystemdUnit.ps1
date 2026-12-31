function Get-LinuxSystemdUnit {
    <#
    .SYNOPSIS
        Enumerates systemd service units with their state and dependency graph.

    .DESCRIPTION
        The Linux equivalent of Get-Service. systemd is the init system on every
        supported distribution (Ubuntu, Rocky, Oracle Linux, ...), so no
        SysV fallback is implemented - a host without systemd returns nothing and
        the collector reports NoData rather than failing.

        Two passes are made:

            1. "systemctl list-units --type=service --all -o json" gives the unit
               list with ActiveState/SubState/LoadState in one machine-readable
               call. The --all flag matters: without it, loaded-but-inactive units
               are hidden, and an inventory that silently omits every stopped
               service is worse than useless for drift detection.
            2. "systemctl show" is called once for the whole batch to read the
               Requires=/After=/WantedBy= properties that populate the dependency
               columns, plus UnitFileState (enabled/disabled/masked/static) and
               Type (simple/forking/oneshot/notify).

        The second pass is batched rather than issued per unit: a typical server
        carries 150-400 service units, and one process per unit would take minutes
        and dominate the whole inventory run.

        Older systemd (v245 and earlier, which includes Rocky/Oracle 8's v239) does
        not support "-o json" on list-units, so the tabular output is parsed as a
        fallback. That is detected by the JSON parse failing, not by version
        sniffing, because distributions backport freely.

    .EXAMPLE
        $Units = Get-LinuxSystemdUnit

    .OUTPUTS
        System.Management.Automation.PSCustomObject[] with the properties Name,
        DisplayName, ActiveState, SubState, LoadState, UnitFileState, ServiceType,
        Requires and RequiredBy.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param ()

    $Units = [System.Collections.Generic.List[PSObject]]::new()

    # --- Pass 1: unit list -----------------------------------------------------
    # list-units exits non-zero when any listed unit is in a failed state, which is
    # a normal condition on a real server, hence -IgnoreExitCode.
    $ListJson = Invoke-NativeCommand -FilePath "systemctl" `
        -ArgumentList @("list-units", "--type=service", "--all", "--no-pager", "--no-legend", "-o", "json") `
        -TimeoutSeconds 45 -IgnoreExitCode

    $ParsedUnits = $null
    if (-not [string]::IsNullOrWhiteSpace($ListJson)) {
        try { $ParsedUnits = $ListJson | ConvertFrom-Json -ErrorAction Stop }
        catch { $ParsedUnits = $null }
    }

    if ($null -ne $ParsedUnits) {
        foreach ($Unit in @($ParsedUnits)) {
            $Units.Add([pscustomobject]@{
                    Name          = "$($Unit.unit)"
                    DisplayName   = "$($Unit.description)"
                    ActiveState   = "$($Unit.active)"
                    SubState      = "$($Unit.sub)"
                    LoadState     = "$($Unit.load)"
                    UnitFileState = ""
                    ServiceType   = ""
                    Requires      = @()
                    RequiredBy    = @()
                })
        }
    }
    else {
        # Fallback for systemd without JSON output: UNIT LOAD ACTIVE SUB DESCRIPTION.
        # --no-legend already removes the header and footer, so every line is a unit.
        $ListText = Invoke-NativeCommand -FilePath "systemctl" `
            -ArgumentList @("list-units", "--type=service", "--all", "--no-pager", "--no-legend", "--plain") `
            -TimeoutSeconds 45 -IgnoreExitCode -AsLines

        foreach ($Line in @($ListText)) {
            # A failed unit is prefixed with a bullet glyph in some locales; strip
            # any leading non-word characters before splitting.
            $Cleaned = ($Line -replace "^[^\w]+", "").Trim()
            $Parts = $Cleaned -split "\s+", 5
            if ($Parts.Count -lt 4 -or $Parts[0] -notlike "*.service") { continue }

            $Units.Add([pscustomobject]@{
                    Name          = $Parts[0]
                    DisplayName   = if ($Parts.Count -ge 5) { $Parts[4].Trim() } else { "" }
                    ActiveState   = $Parts[2]
                    SubState      = $Parts[3]
                    LoadState     = $Parts[1]
                    UnitFileState = ""
                    ServiceType   = ""
                    Requires      = @()
                    RequiredBy    = @()
                })
        }
    }

    if ($Units.Count -eq 0) { return @() }

    # --- Pass 2: properties, batched ------------------------------------------
    # One systemctl show for every unit at once. Records are separated by a blank
    # line and each is a set of KEY=VALUE lines, in the same order as the arguments.
    $UnitNames = @($Units | ForEach-Object { $_.Name })
    $ShowArguments = @("show", "--no-pager", "--property=Id,Type,UnitFileState,Requires,RequiredBy") + $UnitNames
    $ShowOutput = Invoke-NativeCommand -FilePath "systemctl" -ArgumentList $ShowArguments `
        -TimeoutSeconds 90 -IgnoreExitCode

    if (-not [string]::IsNullOrWhiteSpace($ShowOutput)) {
        $UnitLookup = @{}
        foreach ($Unit in $Units) { $UnitLookup[$Unit.Name] = $Unit }

        foreach ($Record in ($ShowOutput -split "`r?`n`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($Record)) { continue }

            $Properties = @{}
            foreach ($Line in ($Record -split "`r?`n")) {
                $SeparatorIndex = $Line.IndexOf("=")
                if ($SeparatorIndex -lt 1) { continue }
                $Properties[$Line.Substring(0, $SeparatorIndex)] = $Line.Substring($SeparatorIndex + 1)
            }

            $UnitId = "$($Properties['Id'])"
            if ([string]::IsNullOrWhiteSpace($UnitId) -or -not $UnitLookup.ContainsKey($UnitId)) { continue }

            $TargetUnit = $UnitLookup[$UnitId]
            $TargetUnit.ServiceType = "$($Properties['Type'])"
            $TargetUnit.UnitFileState = "$($Properties['UnitFileState'])"
            $TargetUnit.Requires = @("$($Properties['Requires'])" -split "\s+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $TargetUnit.RequiredBy = @("$($Properties['RequiredBy'])" -split "\s+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
    }

    return $Units.ToArray()
}

