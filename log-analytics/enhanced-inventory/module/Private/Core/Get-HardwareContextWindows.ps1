function Get-HardwareContextWindows {
    <#
    .SYNOPSIS
        Reads the Windows hardware / OS facts that Get-DeviceContext classifies on.

    .DESCRIPTION
        This is the Windows half of the device-context probe, factored out of
        Get-DeviceContext unchanged when Linux support was added so that the
        long-proven Windows behaviour carries no risk from the split. It queries
        Win32_ComputerSystem, Win32_OperatingSystem and Win32_SystemEnclosure and
        derives manufacturer, model, hypervisor, chassis and OS SKU from them.

        It returns a hashtable rather than a typed object because Get-DeviceContext
        merges it with the shared cloud/identity probes before emitting the single
        public context object. Every CIM query is individually guarded, so a device
        missing a provider degrades to an empty field instead of throwing.

    .EXAMPLE
        $HardwareContext = Get-HardwareContextWindows

    .OUTPUTS
        System.Collections.Hashtable with the keys ManufacturerRaw, Manufacturer,
        Model, Hypervisor, IsVirtual, ChassisType, IsServerOS, FormFactor,
        IsDomainJoined, IsEntraJoined, OSName and KernelVersion.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param ()

    # --- Computer system / enclosure -------------------------------------------
    try { $computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop } catch { $computerSystem = $null }
    try { $operatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch { $operatingSystem = $null }
    try { $enclosure = Get-CimInstance -ClassName Win32_SystemEnclosure -ErrorAction Stop } catch { $enclosure = $null }

    $manufacturerRaw = if ($computerSystem) { "$($computerSystem.Manufacturer)".Trim() } else { "" }
    $model = if ($computerSystem) { "$($computerSystem.Model)".Trim() } else { "" }

    # Normalise the manufacturer to the values the collectors branch on.
    $manufacturer = switch -Wildcard ($manufacturerRaw) {
        "*HP*" { "HP" }
        "*Hewlett*" { "HP" }
        "*Dell*" { "Dell" }
        "*Lenovo*" { "Lenovo" }
        "*Microsoft*" { "Microsoft" }
        "*VMware*" { "VMware" }
        "*innotek*" { "Oracle" }   # VirtualBox
        "*QEMU*" { "QEMU" }
        default { if ($manufacturerRaw) { $manufacturerRaw } else { "Unknown" } }
    }

    # --- Virtualisation detection ---------------------------------------------
    # Combine model/manufacturer signatures (cheap, no admin) with a fallback.
    $hypervisor = $null
    $vmSignature = "$manufacturerRaw $model"
    switch -Wildcard ($vmSignature) {
        "*VMware*" { $hypervisor = "VMware" }
        "*Virtual Machine*" { $hypervisor = "Hyper-V" }   # Microsoft Corporation / Virtual Machine
        "*VirtualBox*" { $hypervisor = "VirtualBox" }
        "*innotek*" { $hypervisor = "VirtualBox" }
        "*KVM*" { $hypervisor = "KVM/QEMU" }
        "*QEMU*" { $hypervisor = "KVM/QEMU" }
        "*Xen*" { $hypervisor = "Xen" }
        "*Google*" { $hypervisor = "Google Compute Engine" }
    }
    # Azure VMs report manufacturer "Microsoft Corporation"; the model "Virtual
    # Machine" is the reliable Hyper-V/Azure tell.
    if (-not $hypervisor -and $computerSystem -and $computerSystem.Model -eq "Virtual Machine") { $hypervisor = "Hyper-V" }

    $isVirtual = [bool]$hypervisor

    # --- Chassis / form factor -------------------------------------------------
    # Win32_SystemEnclosure.ChassisTypes is the SMBIOS chassis enumeration.
    $chassisLaptop = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)               # portable/notebook/tablet
    $chassisDesktop = @(3, 4, 5, 6, 7, 13, 15, 16, 24, 34, 35, 36)             # desktop/tower/SFF/AIO
    $chassisServer = @(17, 23, 25, 28)                                         # rack/blade/server enclosures
    $chassisCode = $null
    if ($enclosure) {
        $chassisCode = @($enclosure.ChassisTypes)[0] -as [int]
    }

    $chassisDescription = switch ($chassisCode) {
        3 { "Desktop" } 4 { "Low Profile Desktop" } 5 { "Pizza Box" } 6 { "Mini Tower" }
        7 { "Tower" } 8 { "Portable" } 9 { "Laptop" } 10 { "Notebook" } 11 { "Hand Held" }
        12 { "Docking Station" } 13 { "All in One" } 14 { "Sub Notebook" } 15 { "Space-Saving" }
        16 { "Lunch Box" } 17 { "Main System Chassis" } 18 { "Expansion Chassis" }
        21 { "Peripheral Chassis" } 23 { "Rack Mount Chassis" } 24 { "Sealed-Case PC" }
        28 { "Blade" } 30 { "Tablet" } 31 { "Convertible" } 32 { "Detachable" }
        default { if ($chassisCode) { "ChassisType $chassisCode" } else { "Unknown" } }
    }

    # --- Operating system SKU --------------------------------------------------
    # Win32_OperatingSystem.ProductType: 1 = Workstation, 2 = Domain Controller, 3 = Server.
    $isServerOS = $false
    if ($operatingSystem) { $isServerOS = ($operatingSystem.ProductType -ne 1) }

    # --- Resolve the form factor ----------------------------------------------
    $formFactor =
    if ($isVirtual) { "VirtualMachine" }
    elseif ($isServerOS -or ($chassisCode -in $chassisServer)) { "Server" }
    elseif ($chassisCode -in $chassisLaptop) { "Laptop" }
    elseif ($chassisCode -in $chassisDesktop) { "Desktop" }
    else { "Unknown" }

    # --- Join state ------------------------------------------------------------
    $isEntraJoined = $false
    $isDomainJoined = $false
    try { $isDomainJoined = [bool]($computerSystem.PartOfDomain) } catch { $isDomainJoined = $false }

    try {
        $isEntraJoined = Test-Path -Path "HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo"
    }
    catch { $isEntraJoined = $false }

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
        IsEntraJoined   = $isEntraJoined
        OSName          = if ($operatingSystem) { "$($operatingSystem.Caption)".Trim() } else { "" }
        KernelVersion   = if ($operatingSystem) { "$($operatingSystem.Version)".Trim() } else { "" }
    }
}

