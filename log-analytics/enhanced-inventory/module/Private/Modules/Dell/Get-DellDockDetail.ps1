function Get-DellDockDetail {
    <#
    .SYNOPSIS
        Dell-specific dock enrichment via Dell Command | Update (best-effort firmware /
        update status).

    .DESCRIPTION
        Vendor enrichment helper invoked by Get-DockHealthInventory when a Dell dock is
        detected. Dell exposes no free PowerShell module for dock firmware; the
        authoritative tool is Dell Command | Update (dcu-cli.exe).

        Behaviour:
          * Locates dcu-cli.exe (default install paths, the uninstall-registry
            InstallLocation, then PATH) -- the authoritative signal that Dell Command |
            Update is present, rather than an uninstall-registry DisplayName match (which
            misses the UWP/"Universal" build and the SYSTEM-context registry view).
          * When present, runs a bounded "dcu-cli.exe /scan" to an XML report and parses
            any dock/firmware update entries to report the latest firmware and whether an
            update is applicable.
          * When absent, writes a warning recommending its installation (it materially
            improves dock inventory quality) and returns "NA" values.

        The dock model and driver version are already captured by the caller from PnP;
        this helper only adds firmware/update fields. The scan is time-bounded so it
        cannot hang an inventory run.

    .PARAMETER ProductName
        The detected dock friendly name (from the dock collector).

    .PARAMETER DeviceId
        The detected dock PnP device id (from the dock collector).

    .PARAMETER ScanTimeoutSeconds
        Maximum seconds to allow the dcu-cli scan to run before abandoning it. Default 120.

    .OUTPUTS
        PSCustomObject { FirmwareVersion, LatestFirmware, UpdateAvailable, FirmwarePackage,
        DetailSource } or $null.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $ProductName,

        [Parameter(Mandatory = $true)]
        [string]
        $DeviceId,

        [Parameter()]
        [int]
        $ScanTimeoutSeconds = 120
    )

    $result = [pscustomobject]@{
        FirmwareVersion = "NA"
        LatestFirmware  = "NA"
        UpdateAvailable = "NA"
        FirmwarePackage = "NA"
        DetailSource    = "NA"
    }

    # 1) Locate dcu-cli.exe -- the authoritative signal that Dell Command | Update is
    #    present and usable. Detecting by the binary (rather than an uninstall-registry
    #    DisplayName) avoids false negatives from the UWP/"Universal" build, per-user
    #    installs, and the SYSTEM-context registry view used by Intune remediations.
    $dcuCandidates = @(
        "$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe",
        "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe"
    )

    # Augment with the uninstall-registry InstallLocation when present (best-effort).
    $dellTool = Test-ApplicationInstalled -NamePattern "Dell Command \| Update"
    if ($dellTool -and $dellTool.InstallLocation) {
        $dcuCandidates += (Join-Path -Path $dellTool.InstallLocation -ChildPath "dcu-cli.exe")
    }

    $dcuCli = $dcuCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $dcuCli) {
        # Last resort: resolve via PATH.
        $dcuCli = Get-Command -Name "dcu-cli.exe" -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty Source
    }
    if (-not $dcuCli) {
        Write-Log -Message "Dell Command | Update (dcu-cli.exe) was not found. Installing it would improve Dell dock firmware inventory quality for '$ProductName'." -Severity Warning -Component "Get-DellDockDetail"
        $result.DetailSource = "Dell Command Update not installed (recommended for dock firmware)"
        return $result
    }

    # 3) Run a bounded scan to an XML report and parse dock/firmware entries.
    $reportDir = Join-Path -Path $env:TEMP -ChildPath "EI_DellDock_$PID"
    $reportPath = Join-Path -Path $reportDir -ChildPath "DCUApplicableUpdates.xml"
    try {
        if (-not (Test-Path -LiteralPath $reportDir)) {
            New-Item -Path $reportDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
        $process = Start-Process -FilePath $dcuCli -ArgumentList "/scan", "-report=`"$reportDir`"" -PassThru -WindowStyle Hidden
        if (-not $process.WaitForExit($ScanTimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { Write-Verbose "Scan process already exited." }
            Write-Log -Message "dcu-cli scan exceeded ${ScanTimeoutSeconds}s for '$ProductName'; abandoning." -Severity Warning -Component "Get-DellDockDetail"
            $result.DetailSource = "Dell Command Update scan timed out"
            return $result
        }

        if (Test-Path -LiteralPath $reportPath) {
            [xml]$report = Get-Content -LiteralPath $reportPath -Raw -ErrorAction Stop
            # Applicable updates are <update> nodes; dock firmware updates carry a
            # type/category of "Firmware" and a name mentioning the dock.
            $dockUpdate = $report.updates.update |
                Where-Object { ("$($_.type)$($_.category)$($_.name)") -match "Dock|Firmware" } |
                Select-Object -First 1
            if ($dockUpdate) {
                $result.LatestFirmware = "$($dockUpdate.version)"
                $result.FirmwarePackage = "$($dockUpdate.release)"
                $result.UpdateAvailable = "True"   # an applicable update means current fw is older
                $result.DetailSource = "Dell Command Update scan"
            }
            else {
                $result.UpdateAvailable = "False"  # no applicable dock/firmware update
                $result.DetailSource = "Dell Command Update scan (no dock update applicable)"
            }
        }
        else {
            $result.DetailSource = "Dell Command Update scan produced no report"
        }
    }
    catch {
        Write-Log -Message "Dell dock enrichment failed for '$ProductName': $($_.Exception.Message)" -Severity Warning -Component "Get-DellDockDetail"
        $result.DetailSource = "Dell Command Update scan error"
    }
    finally {
        Remove-Item -LiteralPath $reportDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    return $result
}

