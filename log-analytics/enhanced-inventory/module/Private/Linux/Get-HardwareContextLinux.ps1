function Get-HardwareContextLinux {
    <#
    .SYNOPSIS
        Reads the Linux hardware / OS facts that Get-DeviceContext classifies on.

    .DESCRIPTION
        The Linux counterpart of Get-HardwareContextWindows. PowerShell 7 on Linux
        ships no CIM/WMI provider, so none of the Win32_* classes exist; the same
        facts come from the kernel's own interfaces instead:

            manufacturer / model / chassis  /sys/class/dmi/id/*
            virtualisation                  systemd-detect-virt, falling back to
                                            the DMI vendor strings
            distribution / version          /etc/os-release
            kernel                          /proc/sys/kernel/osrelease
            domain membership               realm list / hostname -d

        Reading the sysfs DMI files directly is preferred over shelling out to
        dmidecode: sysfs needs no root for these particular attributes (except
        product_serial and product_uuid, which are 0400 and simply come back empty
        for a non-root run), while dmidecode always requires root and is absent
        from minimal container-style images.

        FormFactor is reported as "VirtualMachine" for a guest and "Server" for
        physical hardware. The Linux path is designed for servers, but a physical
        machine with a laptop or desktop DMI chassis code is still classified
        accordingly rather than being forced to "Server", so the value stays
        truthful.

    .EXAMPLE
        $HardwareContext = Get-HardwareContextLinux

    .OUTPUTS
        System.Collections.Hashtable with the same keys as Get-HardwareContextWindows,
        so Get-DeviceContext can consume either without branching.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param ()

    # --- DMI (SMBIOS) attributes via sysfs ------------------------------------
    # Every read is guarded: product_serial and product_uuid are mode 0400, so a
    # non-root run gets an empty string rather than an exception.
    $DmiRoot = "/sys/class/dmi/id"
    function Read-DmiAttribute {
        param ([string] $AttributeName)
        try {
            $AttributePath = Join-Path -Path $DmiRoot -ChildPath $AttributeName
            if (Test-Path -LiteralPath $AttributePath) {
                return "$(Get-Content -LiteralPath $AttributePath -Raw -ErrorAction Stop)".Trim()
            }
        }
        catch { Write-Verbose -Message "Get-HardwareContextLinux: DMI attribute '$AttributeName' is unreadable (0400 without root, or absent)." }
        return ""
    }

    $manufacturerRaw = Read-DmiAttribute -AttributeName "sys_vendor"
    $model = Read-DmiAttribute -AttributeName "product_name"
    $chassisCode = (Read-DmiAttribute -AttributeName "chassis_type") -as [int]

    # Normalise to the same vendor tokens the Windows probe produces.
    $manufacturer = switch -Wildcard ($manufacturerRaw) {
        "*HP*" { "HP" }
        "*Hewlett*" { "HP" }
        "*Dell*" { "Dell" }
        "*Lenovo*" { "Lenovo" }
        "*Microsoft*" { "Microsoft" }
        "*VMware*" { "VMware" }
        "*innotek*" { "Oracle" }   # VirtualBox
        "*QEMU*" { "QEMU" }
        "*Amazon*" { "Amazon" }
        default { if ($manufacturerRaw) { $manufacturerRaw } else { "Unknown" } }
    }

    # --- Virtualisation detection ---------------------------------------------
    # systemd-detect-virt is authoritative and present on every supported
    # systemd distribution (Ubuntu, Rocky, Oracle Linux, ...). It exits 1 when running on
    # bare metal, which is a normal answer rather than a failure - hence
    # -IgnoreExitCode - and prints "none" in that case.
    $DetectedVirt = Invoke-NativeCommand -FilePath "systemd-detect-virt" -TimeoutSeconds 5 -IgnoreExitCode
    $hypervisor = $null
    if (-not [string]::IsNullOrWhiteSpace($DetectedVirt) -and $DetectedVirt -ne "none") {
        $hypervisor = switch -Wildcard ($DetectedVirt.Trim().ToLowerInvariant()) {
            "microsoft" { "Hyper-V" }
            "vmware" { "VMware" }
            "oracle" { "VirtualBox" }
            "kvm" { "KVM/QEMU" }
            "qemu" { "KVM/QEMU" }
            "xen" { "Xen" }
            "amazon" { "Amazon EC2" }
            "google" { "Google Compute Engine" }
            "lxc*" { "LXC" }
            "docker" { "Docker" }
            "podman" { "Podman" }
            default { $DetectedVirt.Trim() }
        }
    }

    # Fallback for hosts without systemd-detect-virt: use the DMI strings, the same
    # signature match the Windows probe applies to Win32_ComputerSystem.
    if (-not $hypervisor) {
        $vmSignature = "$manufacturerRaw $model"
        switch -Wildcard ($vmSignature) {
            "*VMware*" { $hypervisor = "VMware" }
            "*Virtual Machine*" { $hypervisor = "Hyper-V" }
            "*VirtualBox*" { $hypervisor = "VirtualBox" }
            "*innotek*" { $hypervisor = "VirtualBox" }
            "*KVM*" { $hypervisor = "KVM/QEMU" }
            "*QEMU*" { $hypervisor = "KVM/QEMU" }
            "*Xen*" { $hypervisor = "Xen" }
            "*Amazon EC2*" { $hypervisor = "Amazon EC2" }
            "*Google*" { $hypervisor = "Google Compute Engine" }
        }
    }

    $isVirtual = [bool]$hypervisor

    # --- Chassis -------------------------------------------------------------
    # DMI chassis_type uses the same SMBIOS enumeration as Win32_SystemEnclosure.
    $chassisLaptop = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)
    $chassisDesktop = @(3, 4, 5, 6, 7, 13, 15, 16, 24, 34, 35, 36)
    $chassisServer = @(17, 23, 25, 28)

    $chassisDescription = switch ($chassisCode) {
        3 { "Desktop" } 4 { "Low Profile Desktop" } 5 { "Pizza Box" } 6 { "Mini Tower" }
        7 { "Tower" } 8 { "Portable" } 9 { "Laptop" } 10 { "Notebook" } 11 { "Hand Held" }
        12 { "Docking Station" } 13 { "All in One" } 14 { "Sub Notebook" } 15 { "Space-Saving" }
        16 { "Lunch Box" } 17 { "Main System Chassis" } 18 { "Expansion Chassis" }
        21 { "Peripheral Chassis" } 23 { "Rack Mount Chassis" } 24 { "Sealed-Case PC" }
        28 { "Blade" } 30 { "Tablet" } 31 { "Convertible" } 32 { "Detachable" }
        default { if ($chassisCode) { "ChassisType $chassisCode" } else { "Unknown" } }
    }

    # --- Distribution ---------------------------------------------------------
    $OsRelease = Get-LinuxOsRelease
    $osName = if ($OsRelease.PrettyName) { $OsRelease.PrettyName } else { "Linux" }
    $kernelVersion = ""
    try {
        if (Test-Path -LiteralPath "/proc/sys/kernel/osrelease") {
            $kernelVersion = "$(Get-Content -LiteralPath '/proc/sys/kernel/osrelease' -Raw -ErrorAction Stop)".Trim()
        }
    }
    catch { $kernelVersion = "" }

    # Every Linux host this agent targets is a server. There is no ProductType
    # equivalent, and a desktop-class distribution would still be inventoried the
    # same way, so this is asserted rather than probed.
    $isServerOS = $true

    $formFactor =
    if ($isVirtual) { "VirtualMachine" }
    elseif ($chassisCode -in $chassisLaptop) { "Laptop" }
    elseif ($chassisCode -in $chassisDesktop) { "Desktop" }
    elseif ($chassisCode -in $chassisServer) { "Server" }
    else { "Server" }

    # --- Domain membership ----------------------------------------------------
    # A realm-joined host (SSSD/adcli against Active Directory) is the Linux
    # equivalent of Win32_ComputerSystem.PartOfDomain. "realm list" prints nothing
    # and exits non-zero when the host is not joined.
    $isDomainJoined = $false
    $RealmOutput = Invoke-NativeCommand -FilePath "realm" -ArgumentList @("list") -TimeoutSeconds 10 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($RealmOutput) -and $RealmOutput -match "domain-name") {
        $isDomainJoined = $true
    }

    @{
        ManufacturerRaw = $manufacturerRaw
        Manufacturer    = $manufacturer
        Model           = $model
        Hypervisor      = $hypervisor
        IsVirtual       = $isVirtual
        ChassisType     = $chassisDescription
        IsServerOS      = $isServerOS
        FormFactor      = $formFactor
        IsDomainJoined  = $isDomainJoined
        # There is no Entra device join for Linux; identity comes from Arc or IMDS.
        IsEntraJoined   = $false
        OSName          = $osName
        KernelVersion   = $kernelVersion
    }
}

