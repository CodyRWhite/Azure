function Get-DeviceContext {
    <#
    .SYNOPSIS
        Classifies the local machine so inventory collection can adapt to the
        operating-system family (Windows / Linux), the device type (laptop /
        desktop / server / virtual machine) and the management plane (Entra-joined
        endpoint vs. Azure Arc vs. native Azure VM).

    .DESCRIPTION
        Enhanced Inventory must run unchanged across very different environments:
            * Intune / Entra-joined Windows laptops and desktops
            * On-prem or Azure Arc-enabled Windows Servers
            * Azure Arc-enabled Linux servers
            * Azure-native virtual machines, Windows and Linux
            * Hypervisor guests (Hyper-V, VMware, etc.)

        Hardware-specific collectors (HP / Dell BIOS, battery, dock) only make
        sense on physical OEM client hardware. This helper centralises the
        detection logic so the orchestrator and collectors can make consistent
        skip/run decisions instead of each re-querying the platform.

        The OS-specific hardware probe is delegated: Get-HardwareContextWindows
        reads Win32_* via CIM, Get-HardwareContextLinux reads /sys/class/dmi/id,
        /etc/os-release and systemd-detect-virt. Both return the same key set, and
        everything below the split (Arc, IMDS, elevation) is genuinely shared -
        azcmagent is the same CLI on both platforms and IMDS is the same HTTP
        endpoint.

        It returns a single PSCustomObject describing:
            Platform            - Windows | Linux
            FormFactor          - Laptop | Desktop | Server | VirtualMachine | Unknown
            ChassisType         - decoded SMBIOS chassis description
            IsVirtual           - $true when running on a hypervisor / cloud VM
            Hypervisor          - Hyper-V | VMware | VirtualBox | KVM/QEMU | Xen | ... | $null
            IsServerOS          - $true for Windows Server SKUs and for all Linux
            Manufacturer        - normalised vendor (HP | Dell | Lenovo | Microsoft | <raw>)
            Model               - system model string
            OSName              - OS caption (Windows) or PRETTY_NAME (Linux)
            KernelVersion       - NT version (Windows) or kernel release (Linux)
            IsArcConnected      - $true when a healthy Azure Arc agent is present
            ArcInfo             - raw azcmagent object (or $null)
            IsAzureVm           - $true when running on a native Azure VM (IMDS reachable)
            AzureVmInfo         - raw IMDS compute metadata object (or $null)
            IsEntraJoined       - $true when Entra (Azure AD) joined; always $false on Linux
            IsDomainJoined      - $true when joined to an on-prem AD domain / realm
            SupportsOEMHardware - $true only for a physical Windows HP/Dell/etc. client
            IsElevated          - $true when running as Administrator / SYSTEM / root

        All probes are individually guarded; on any failure the corresponding
        field degrades to a safe default rather than throwing.

    .EXAMPLE
        $ctx = Get-DeviceContext
        if ($ctx.SupportsOEMHardware -and $ctx.Manufacturer -eq "HP") { ... }

    .EXAMPLE
        $ctx = Get-DeviceContext
        if ($ctx.Platform -eq "Linux") { Get-LinuxDeviceInventory @ManagedDeviceInfo }

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param ()

    # --- Platform ---------------------------------------------------------------
    # $PSVersionTable.Platform exists on PowerShell 6+ only; Windows PowerShell 5.1
    # does not populate it, and its absence is itself proof of Windows.
    $platform = if ($null -ne $PSVersionTable.Platform -and $PSVersionTable.Platform -ne "Win32NT") {
        if ($IsMacOS) { "macOS" } else { "Linux" }
    }
    else { "Windows" }

    # --- OS-specific hardware / OS facts ---------------------------------------
    $hardware = if ($platform -eq "Windows") { Get-HardwareContextWindows } else { Get-HardwareContextLinux }

    $manufacturer = $hardware.Manufacturer
    $isVirtual = $hardware.IsVirtual
    $formFactor = $hardware.FormFactor

    # --- Azure Arc -------------------------------------------------------------
    # azcmagent is the same CLI with the same --json contract on Windows and Linux,
    # so this probe needs no platform branch.
    $isArc = $false
    $arcInfo = $null
    if (Get-Command -Name azcmagent -ErrorAction SilentlyContinue) {
        try {
            $arcInfo = (azcmagent show --json 2>$null | ConvertFrom-Json)
            if ($arcInfo -and -not [string]::IsNullOrWhiteSpace($arcInfo.resourceId) -and $arcInfo.status -eq "Connected") {
                $isArc = $true
            }
        }
        catch { $arcInfo = $null }
    }

    # --- Native Azure VM (IMDS) ------------------------------------------------
    # Only probed for a guest, and only when Arc has not already supplied identity.
    # The link-local address is unroutable, so the 5s timeout is the worst case on
    # a non-Azure guest; -NoProxy stops a corporate proxy from swallowing it.
    #
    # This gate is why virtualisation detection has to be correct on Linux: when
    # IsVirtual is wrong, IMDS is never queried, no AzureResourceId is sent, and
    # ServerLogCollector rejects the upload with 403.
    $isAzureVm = $false
    $azureVmInfo = $null
    if (-not $isArc -and $isVirtual) {
        try {
            $imdsArgs = @{
                Method      = "Get"
                Uri         = "http://169.254.169.254/metadata/instance?api-version=2021-02-01"
                Headers     = @{ Metadata = "true" }
                TimeoutSec  = 5
                ErrorAction = "Stop"
            }
            if ($PSVersionTable.PSVersion.Major -ge 6) { $imdsArgs["NoProxy"] = $true }
            $imds = Invoke-RestMethod @imdsArgs
            if ($imds -and $imds.compute -and -not [string]::IsNullOrWhiteSpace($imds.compute.vmId)) {
                $azureVmInfo = $imds.compute
                $isAzureVm = $true
            }
        }
        catch { $azureVmInfo = $null }
    }

    # --- Elevation -------------------------------------------------------------
    # Windows: Administrator role on the current token (SYSTEM satisfies this).
    # Linux:   effective UID 0. [Security.Principal.WindowsIdentity] exists as a
    #          type on Linux but throws at runtime, which previously degraded to
    #          $false and made every root run log a spurious "not elevated" warning.
    $isElevated = $false
    if ($platform -eq "Windows") {
        try {
            $isElevated = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
                [Security.Principal.WindowsBuiltInRole]::Administrator)
        }
        catch { $isElevated = $false }
    }
    else {
        try {
            $EffectiveUserId = Invoke-NativeCommand -FilePath "id" -ArgumentList @("-u") -TimeoutSeconds 5
            $isElevated = ("$EffectiveUserId".Trim() -eq "0")
        }
        catch { $isElevated = $false }
        # Fall back to the user name when /usr/bin/id is unavailable (minimal images).
        if (-not $isElevated) {
            try { $isElevated = ([System.Environment]::UserName -eq "root") } catch { $isElevated = $false }
        }
    }

    # --- OEM hardware support --------------------------------------------------
    # The vendor collectors depend on Windows-only WMI providers (HP CMSL, Dell
    # BIOS provider, Lenovo WMI), so this stays false on Linux by construction and
    # the vendor collectors self-skip without needing their own platform check.
    $supportsOEM = ($platform -eq "Windows") -and (-not $isVirtual) -and
        ($formFactor -in @("Laptop", "Desktop")) -and
        ($manufacturer -in @("HP", "Dell", "Lenovo", "Microsoft"))

    [pscustomobject]@{
        Platform            = $platform
        FormFactor          = $formFactor
        ChassisType         = $hardware.ChassisType
        IsVirtual           = $isVirtual
        Hypervisor          = $hardware.Hypervisor
        IsServerOS          = $hardware.IsServerOS
        Manufacturer        = $manufacturer
        ManufacturerRaw     = $hardware.ManufacturerRaw
        Model               = $hardware.Model
        OSName              = $hardware.OSName
        KernelVersion       = $hardware.KernelVersion
        IsArcConnected      = $isArc
        ArcInfo             = $arcInfo
        IsAzureVm           = $isAzureVm
        AzureVmInfo         = $azureVmInfo
        IsEntraJoined       = $hardware.IsEntraJoined
        IsDomainJoined      = $hardware.IsDomainJoined
        SupportsOEMHardware = $supportsOEM
        IsElevated          = $isElevated
    }
}

