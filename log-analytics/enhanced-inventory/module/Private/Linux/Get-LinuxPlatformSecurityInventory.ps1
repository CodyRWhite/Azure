function Get-LinuxPlatformSecurityInventory {
    <#
    .SYNOPSIS
        Projects Linux security posture onto the shared PlatformSecurityInventory
        schema, plus the Linux-specific columns.

    .DESCRIPTION
        The Linux implementation behind Get-PlatformSecurityInventory's platform
        dispatch. Get-LinuxSecurityPosture does the collection; this function maps
        it onto the record shape.

        Where a Windows column has a genuine Linux analogue it is reused, so a
        single fleet-wide query answers the question for both platforms:

            SecureBoot         mokutil --sb-state (the same UEFI variable)
            TPMPresent/Version /sys/class/tpm/tpm0
            BitLockerVolumes   LUKS containers, in the identical
                               {MountPoint, ProtectionStatus, VolumeStatus,
                               EncryptionMethod, EncryptionPercentage} shape, so
                               "which hosts have unencrypted volumes" works across
                               both platforms with one expression
            LocalAdministrators  sudo/wheel members plus sudoers.d grants
            Defender*          mdatp health, when Defender for Endpoint is present

        Where there is no honest analogue the column is left EMPTY rather than
        populated with a plausible-looking value. VirtualizationBasedSecurity,
        HVCIMemoryIntegrity, CredentialGuard, BIOSAdminPasswordSet and
        DefenderTamperProtected are Windows platform features; reporting "False"
        for them on Linux would read on a dashboard as "present but disabled",
        which is a materially different and wrong statement from "not applicable".

        ExpiringCertificates is left empty on Linux. There is no single trusted
        machine certificate store equivalent to the Windows LocalMachine\My store -
        certificates live wherever each service puts them - so any scan would be
        arbitrary and its "days remaining" figures misleading.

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

    .PARAMETER DeviceContext
        The Get-DeviceContext result, used for Manufacturer, management state and
        the elevation flag.

    .EXAMPLE
        Get-LinuxPlatformSecurityInventory @ManagedDeviceInfo -DeviceContext $DeviceContext

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single record.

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
        [Parameter()] [string] $ComputerName,
        [Parameter()] [psobject] $DeviceContext
    )

    if ($null -eq $DeviceContext) { $DeviceContext = Get-DeviceContext }

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        $ComputerName = try { "$(Get-Content -LiteralPath '/proc/sys/kernel/hostname' -Raw -ErrorAction Stop)".Trim() }
        catch { [System.Environment]::MachineName }
    }

    $OsRelease = Get-LinuxOsRelease
    $Posture = Get-LinuxSecurityPosture -OsRelease $OsRelease -IsElevated:([bool]$DeviceContext.IsElevated)

    $ManagementState = if ($DeviceContext.IsArcConnected) { "AzureArc" }
    elseif ($DeviceContext.IsAzureVm) { "AzureVM" }
    else { "Unmanaged" }

    $SecurityInventory = [System.Collections.Generic.List[PSObject]]::new()
    $SecurityInventory.Add([pscustomobject]@{
            "ComputerName"                = "$ComputerName"
            "ManagedDeviceName"           = "$ManagedDeviceName"
            "ManagedDeviceID"             = "$ManagedDeviceID"
            "AzureADDeviceID"             = "$AzureADDeviceID"
            "Manufacturer"                = "$($DeviceContext.Manufacturer)"
            "SecureBoot"                  = $Posture.SecureBoot
            "TPMPresent"                  = $Posture.TPMPresent
            "TPMEnabled"                  = $Posture.TPMPresent
            "TPMVersion"                  = $Posture.TPMVersion
            "TPMManufacturer"             = ""
            # Windows platform features with no Linux analogue - left empty rather
            # than reported as "False", which would read as present-but-disabled.
            "VirtualizationBasedSecurity" = ""
            "HVCIMemoryIntegrity"         = ""
            "CredentialGuard"             = ""
            "BIOSAdminPasswordSet"        = ""
            "DefenderEnabled"             = $Posture.DefenderEnabled
            "DefenderRealTimeProtection"  = $Posture.DefenderRealTimeProtection
            "DefenderSignatureAge"        = ""
            "DefenderSignatureUpdated"    = $Posture.DefenderSignatureUpdated
            "DefenderTamperProtected"     = ""
            "DefenderThreatDetections"    = ""
            "ManagementState"             = $ManagementState
            "LocalAdministrators"         = @($Posture.PrivilegedAccounts)
            # LUKS containers reported through the encryption column so one query
            # covers BitLocker and LUKS coverage across the whole fleet.
            "BitLockerVolumes"            = @($Posture.EncryptedVolumes)
            "ExpiringCertificates"        = @()
            "VendorSecuritySource"        = "Linux"
            "VendorSecuritySettings"      = @()
            # --- Linux-only additions (new columns on the shared table) ---------
            "Platform"                    = "Linux"
            "SELinuxMode"                 = $Posture.SELinuxMode
            "AppArmorStatus"              = $Posture.AppArmorStatus
            # Emitted as real numbers, not strings: these stream columns are declared
            # int in the DCR, and without a streamColumns override the typed schema IS
            # the wire schema, so a quoted value would fail conversion at ingestion.
            "AppArmorProfilesEnforced"    = [int]$Posture.AppArmorProfilesEnforced
            "FirewallState"               = $Posture.FirewallState
            "FirewallBackend"             = $Posture.FirewallBackend
            "SSHRootLogin"                = $Posture.SSHRootLogin
            "SSHPasswordAuthentication"   = $Posture.SSHPasswordAuthentication
            "PendingSecurityUpdates"      = [int]$Posture.PendingSecurityUpdates
            "LiveKernelPatching"          = $Posture.LiveKernelPatching
            "KernelVersion"               = "$($DeviceContext.KernelVersion)"
        })

    return $SecurityInventory
}

