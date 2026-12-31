function Get-LinuxStorage {
    <#
    .SYNOPSIS
        Collects Linux physical disk health and mounted filesystem utilisation.

    .DESCRIPTION
        Produces the Linux equivalents of the DiskHealth and Volumes arrays in the
        DeviceInventory record, using the same property names so the Log Analytics
        dynamic columns stay queryable with one KQL expression across both
        platforms.

        Physical disks come from "lsblk -J" restricted to TYPE=disk. When smartctl
        is available (the smartmontools package - present on most server builds but
        not guaranteed) it is additionally queried per device for health status,
        rotation rate and reallocated-sector counts. smartctl is skipped entirely on
        virtual disks: the hypervisor presents no SMART data, and the query costs a
        multi-second timeout per device for no benefit.

        Filesystems come from "df -PB1" ("-P" forces POSIX single-line output so a
        long device name cannot wrap onto a second line and corrupt the parse, "-B1"
        forces byte units so no unit suffix has to be interpreted). Pseudo-filesystems
        (tmpfs, devtmpfs, squashfs, overlay, and anything not backed by a real device)
        are excluded - a server with 40 snap packages otherwise reports 40 squashfs
        "volumes" at 100% full, which is both meaningless and alarming on a dashboard.

        df can block indefinitely on an unresponsive network mount, which is exactly
        why every call here goes through Invoke-NativeCommand's hard timeout.

    .EXAMPLE
        $Storage = Get-LinuxStorage
        $Storage.Disks
        $Storage.Volumes

    .OUTPUTS
        System.Management.Automation.PSCustomObject with the properties Disks and
        Volumes, each an array shaped to match the Windows DeviceInventory schema.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter()]
        [switch]
        $IsVirtual
    )

    $DiskArray = [System.Collections.Generic.List[PSObject]]::new()
    $VolumeArray = [System.Collections.Generic.List[PSObject]]::new()

    # --- Physical disks --------------------------------------------------------
    $LsblkJson = Invoke-NativeCommand -FilePath "lsblk" `
        -ArgumentList @("-J", "-b", "-o", "NAME,MODEL,SERIAL,SIZE,ROTA,TYPE,TRAN") -TimeoutSeconds 30

    if (-not [string]::IsNullOrWhiteSpace($LsblkJson)) {
        $BlockDevices = $null
        try { $BlockDevices = ($LsblkJson | ConvertFrom-Json -ErrorAction Stop).blockdevices }
        catch {
            Write-Verbose -Message "Get-LinuxStorage: could not parse lsblk JSON: $($_.Exception.Message)"
        }

        foreach ($Device in @($BlockDevices | Where-Object { $_.type -eq "disk" })) {
            $DevicePath = "/dev/$($Device.name)"
            $SizeGB = 0
            try { $SizeGB = [math]::Round(($Device.size -as [double]) / 1GB, 2) } catch { $SizeGB = 0 }

            # lsblk reports rota as a boolean on newer util-linux and as "0"/"1" on
            # older builds; both coerce correctly through [bool] except the string
            # "0", which is truthy in PowerShell - so compare explicitly.
            $IsRotational = ("$($Device.rota)" -eq "True" -or "$($Device.rota)" -eq "1")
            $MediaType = if ($IsRotational) { "HDD" } else { "SSD" }

            $HealthStatus = "Unknown"
            $ReallocatedSectors = 0
            $PowerOnHours = 0
            $TemperatureCelsius = 0

            if (-not $IsVirtual) {
                # smartctl encodes device health in its exit status as a bit field,
                # so a non-zero exit still carries valid JSON.
                $SmartJson = Invoke-NativeCommand -FilePath "smartctl" `
                    -ArgumentList @("-j", "-H", "-A", $DevicePath) -TimeoutSeconds 20 -IgnoreExitCode
                if (-not [string]::IsNullOrWhiteSpace($SmartJson)) {
                    try {
                        $SmartData = $SmartJson | ConvertFrom-Json -ErrorAction Stop
                        if ($null -ne $SmartData.smart_status) {
                            $HealthStatus = if ($SmartData.smart_status.passed) { "Healthy" } else { "Unhealthy" }
                        }
                        if ($null -ne $SmartData.power_on_time) { $PowerOnHours = [int]$SmartData.power_on_time.hours }
                        if ($null -ne $SmartData.temperature) { $TemperatureCelsius = [int]$SmartData.temperature.current }
                        $ReallocatedAttribute = @($SmartData.ata_smart_attributes.table) |
                            Where-Object { $_.id -eq 5 } | Select-Object -First 1
                        if ($ReallocatedAttribute) { $ReallocatedSectors = [int]$ReallocatedAttribute.raw.value }
                    }
                    catch {
                        Write-Verbose -Message "Get-LinuxStorage: could not parse smartctl output for $DevicePath."
                    }
                }
            }
            else {
                # A hypervisor-backed disk has no SMART data to report; saying
                # "Virtual" is more honest than an Unknown that looks like a failure.
                $HealthStatus = "Virtual"
            }

            $DiskArray.Add([pscustomobject]@{
                    "Disk Number"        = "$($Device.name)"
                    "FriendlyName"       = "$($Device.model)".Trim()
                    "HealthStatus"       = $HealthStatus
                    "MediaType"          = $MediaType
                    "SizeGB"             = $SizeGB
                    "SerialNumber"       = "$($Device.serial)".Trim()
                    "BusType"            = "$($Device.tran)".Trim()
                    "PowerOnHours"       = $PowerOnHours
                    "TemperatureCelsius" = $TemperatureCelsius
                    "ReallocatedSectors" = $ReallocatedSectors
                })
        }
    }

    # --- Mounted filesystems ---------------------------------------------------
    $DfOutput = Invoke-NativeCommand -FilePath "df" -ArgumentList @("-PB1", "-T") -TimeoutSeconds 20 -AsLines

    # Pseudo-filesystems carry no capacity meaning for an inventory.
    $ExcludedFilesystems = @(
        "tmpfs", "devtmpfs", "squashfs", "overlay", "proc", "sysfs", "cgroup", "cgroup2",
        "devpts", "mqueue", "hugetlbfs", "debugfs", "tracefs", "fusectl", "configfs",
        "pstore", "bpf", "securityfs", "efivarfs", "autofs", "binfmt_misc", "ramfs", "nsfs"
    )

    foreach ($Line in @($DfOutput)) {
        # Filesystem Type 1B-blocks Used Available Capacity Mounted-on
        $Parts = $Line -split "\s+", 7
        if ($Parts.Count -lt 7 -or $Parts[0] -eq "Filesystem") { continue }

        $FilesystemType = $Parts[1]
        if ($ExcludedFilesystems -contains $FilesystemType) { continue }

        $TotalBytes = $Parts[2] -as [double]
        $AvailableBytes = $Parts[4] -as [double]
        if (-not $TotalBytes -or $TotalBytes -le 0) { continue }

        $SizeGB = [math]::Round($TotalBytes / 1GB, 2)
        $FreeGB = [math]::Round($AvailableBytes / 1GB, 2)
        $FreePercent = [math]::Round(($AvailableBytes / $TotalBytes) * 100, 1)

        $VolumeArray.Add([pscustomobject]@{
                "Drive"       = "$($Parts[6])".Trim()
                "Label"       = "$($Parts[0])".Trim()
                "FileSystem"  = $FilesystemType
                "SizeGB"      = $SizeGB
                "FreeGB"      = $FreeGB
                "FreePercent" = $FreePercent
            })
    }

    [pscustomobject]@{
        Disks   = $DiskArray.ToArray()
        Volumes = $VolumeArray.ToArray()
    }
}

