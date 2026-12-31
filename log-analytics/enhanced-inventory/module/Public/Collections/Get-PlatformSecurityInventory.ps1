function Get-PlatformSecurityInventory {
    <#
    .SYNOPSIS
        Cross-vendor platform firmware-security posture (Secure Boot, TPM, VBS/HVCI,
        Credential Guard, BIOS admin password).

    .DESCRIPTION
        HP "Secure Platform" is an HP-specific feature; the portable, cross-vendor
        equivalent is the device's overall firmware/platform security posture, which
        this collector normalises into ONE table for HP, Dell, Lenovo and any other
        device (it runs everywhere, including servers and VMs, because Secure Boot /
        TPM / virtualization-based security apply universally).

        It reports (all best-effort, guarded):
          * SecureBootEnabled        - Confirm-SecureBootUEFI
          * TPM present/enabled/version/manufacturer - Get-Tpm + Win32_Tpm
          * VirtualizationBasedSecurity / HVCI (memory integrity) / Credential Guard
            - root\Microsoft\Windows\DeviceGuard (Win32_DeviceGuard)
          * BIOSAdminPasswordSet     - resolved per vendor:
              HP     -> HP_BIOSSetting "Setup Password".IsSet
              Dell   -> DellSmbios:\Security\IsAdminPasswordSet (when DellBIOSProvider loaded)
              Lenovo -> Lenovo_BiosPasswordSettings.PasswordState (bit 2)

        It also folds in the vendor-specific firmware-security settings (so the former
        HP Secure Platform / Sure Recover tables are no longer separate) via a nested
        VendorSecuritySettings field, populated by the matching vendor helper:
          * HP     -> Get-HPSecurityDetail     (Secure Platform + Sure Recover)
          * Dell   -> Get-DellSecurityDetail   (DellSmbios Security category)
          * Lenovo -> Get-LenovoSecurityDetail (Lenovo_BiosSetting security entries)

        This complements (does not duplicate) DeviceInventory: it adds Secure Boot,
        VBS/HVCI/Credential Guard and BIOS-password state that the device record does
        not carry, in a single security-focused table.

    .PARAMETER ManagedDeviceName
        Intune managed device name (or Arc resource name on servers).
    .PARAMETER ManagedDeviceID
        Intune managed device id (or Arc vmId on servers).
    .PARAMETER AzureADDeviceID
        Entra (Azure AD) device id, or Arc vmId.
    .PARAMETER AzureADDeviceJoinDate
        Entra join date (ISO 8601).
    .PARAMETER AzureADTenantID
        Entra tenant id.
    .PARAMETER ComputerName
        Local computer name (supplied by the orchestrator).

    .OUTPUTS
        System.Collections.Generic.List[PSObject] with a single posture record.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding(DefaultParameterSetName = "Endpoint")]
    param (
        [Parameter(ParameterSetName = "Endpoint", Position = 0)]
        [string]
        $ManagedDeviceName,

        [Parameter(ParameterSetName = "Endpoint", Position = 1)]
        [string]
        $ManagedDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 2)]
        [string]
        $AzureADDeviceID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 3)]
        [string]
        $AzureADDeviceJoinDate,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 4)]
        [string]
        $AzureADTenantID,

        [Parameter(Mandatory, ParameterSetName = "Endpoint", Position = 5)]
        [string]
        $ComputerName
    )

    # --- Platform dispatch -----------------------------------------------------
    # The Linux posture reuses the columns that have a genuine analogue (Secure
    # Boot, TPM, LUKS through BitLockerVolumes, sudoers through
    # LocalAdministrators) and leaves the Windows-only platform features empty
    # rather than reporting a misleading "False".
    if ($IsLinux) {
        return Get-LinuxPlatformSecurityInventory -ManagedDeviceName $ManagedDeviceName -ManagedDeviceID $ManagedDeviceID `
            -AzureADDeviceID $AzureADDeviceID -AzureADDeviceJoinDate $AzureADDeviceJoinDate `
            -AzureADTenantID $AzureADTenantID -ComputerName $ComputerName `
            -DeviceContext $script:EnhancedInventoryDeviceContext
    }


    # Uniform guard for every probe.
    function Get-Safe {
        param([scriptblock]$Script, $Default = $null)
        try { & $Script } catch { $Default }
    }

    # --- Secure Boot ----------------------------------------------------------
    # Confirm-SecureBootUEFI throws on legacy/non-UEFI firmware; treat that as "not supported".
    $secureBoot = Get-Safe { if (Confirm-SecureBootUEFI) { "Enabled" } else { "Disabled" } } "NotSupported"

    # --- TPM ------------------------------------------------------------------
    $tpm = Get-Safe { Get-Tpm -ErrorAction Stop }
    $tpmSpec = Get-Safe { (Get-CimInstance -Namespace "ROOT\CIMV2\Security\MicrosoftTpm" -ClassName "Win32_Tpm" -ErrorAction Stop).SpecVersion.Split(",").Trim()[0] }
    $tpmManufacturer = if ($tpm.ManufacturerIdTxt) { ($tpm.ManufacturerIdTxt) -replace "[^a-zA-Z0-9]", "" } else { "" }

    # --- Device Guard / VBS / HVCI / Credential Guard -------------------------
    $deviceGuard = Get-Safe { Get-CimInstance -Namespace "root\Microsoft\Windows\DeviceGuard" -ClassName "Win32_DeviceGuard" -ErrorAction Stop }
    $vbsStatus = switch ([int]$deviceGuard.VirtualizationBasedSecurityStatus) {
        0 { "Off" } 1 { "Enabled (not running)" } 2 { "Running" } default { "Unknown" }
    }
    $servicesRunning = @($deviceGuard.SecurityServicesRunning)
    $credentialGuard = if ($servicesRunning -contains 1) { "Running" } else { "Off" }
    $hvci = if ($servicesRunning -contains 2) { "Running" } else { "Off" }

    # --- BIOS admin / setup password (vendor-specific best-effort) ------------
    $biosAdminPasswordSet = "NA"
    $manufacturer = "$((Get-Safe { Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop }).Manufacturer)"
    switch -Wildcard ($manufacturer) {
        "*HP*" {
            $setupPassword = Get-Safe { (Get-CimInstance -Namespace "ROOT\HP\InstrumentedBIOS" -ClassName "HP_BIOSSetting" -ErrorAction Stop | Where-Object { $_.Name -eq "Setup Password" } | Select-Object -First 1) }
            if ($setupPassword) { $biosAdminPasswordSet = if ($setupPassword.IsSet -eq 1) { "True" } else { "False" } }
        }
        "*Dell*" {
            # Only when DellBIOSProvider has exposed the DellSmbios drive.
            if (Test-Path -Path "DellSmbios:\Security\IsAdminPasswordSet" -ErrorAction SilentlyContinue) {
                $biosAdminPasswordSet = "$((Get-Item -Path 'DellSmbios:\Security\IsAdminPasswordSet' -ErrorAction SilentlyContinue).CurrentValue)"
            }
        }
        "*Lenovo*" {
            $passwordSettings = Get-Safe { Get-CimInstance -Namespace "root\wmi" -ClassName "Lenovo_BiosPasswordSettings" -ErrorAction Stop }
            if ($passwordSettings) {
                $passwordState = [int]($passwordSettings.PasswordState | Select-Object -First 1)
                $biosAdminPasswordSet = if (($passwordState -band 2) -eq 2) { "True" } else { "False" }
            }
        }
    }

    # --- Vendor-specific firmware-security settings (nested) ------------------
    $vendorSecurity = switch -Wildcard ($manufacturer) {
        "*HP*" { Get-HPSecurityDetail }
        "*Dell*" { Get-DellSecurityDetail }
        "*Lenovo*" { Get-LenovoSecurityDetail }
        default { $null }
    }
    $vendorSecuritySource = if ($vendorSecurity) {
        switch -Wildcard ($manufacturer) { "*HP*" { "HP Secure Platform / Sure Recover" } "*Dell*" { "DellSmbios Security" } "*Lenovo*" { "Lenovo_BiosSetting" } default { "Vendor" } }
    }
    else { "None" }

    # --- BitLocker across ALL volumes -----------------------------------------
    $bitlockerVolumes = [System.Collections.ArrayList]::new()
    foreach ($blvolume in (Get-Safe { Get-BitLockerVolume -ErrorAction Stop })) {
        [void]$bitlockerVolumes.Add([pscustomobject]@{
                "MountPoint"           = "$($blvolume.MountPoint)"
                "ProtectionStatus"     = "$($blvolume.ProtectionStatus)"
                "VolumeStatus"         = "$($blvolume.VolumeStatus)"
                "EncryptionMethod"     = "$($blvolume.EncryptionMethod)"
                "EncryptionPercentage" = "$($blvolume.EncryptionPercentage)"
            })
    }

    # --- Microsoft Defender / AV status (helpdesk + security) -----------------
    $defenderStatus = Get-Safe { Get-MpComputerStatus -ErrorAction Stop }
    $defenderThreatCount = Get-Safe { @(Get-MpThreatDetection -ErrorAction Stop).Count } 0

    # --- Expiring machine certificates (next 90 days) -------------------------
    $expiringCerts = [System.Collections.ArrayList]::new()
    $certThreshold = (Get-Date).AddDays(90)
    foreach ($cert in (Get-Safe { Get-ChildItem -Path "Cert:\LocalMachine\My" -ErrorAction Stop })) {
        if ($cert.NotAfter -le $certThreshold) {
            [void]$expiringCerts.Add([pscustomobject]@{
                    "Subject"       = "$($cert.Subject)"
                    "Thumbprint"    = "$($cert.Thumbprint)"
                    "NotAfter"      = $cert.NotAfter.ToString("yyyy-MM-dd")
                    "DaysRemaining" = [int]((New-TimeSpan -Start (Get-Date) -End $cert.NotAfter).Days)
                })
        }
    }

    # --- Management / enrollment state ----------------------------------------
    $managementStates = [System.Collections.ArrayList]::new()
    if (Get-Safe { Test-Path "HKLM:\SOFTWARE\Microsoft\Enrollments\*\MS DM Server" }) { [void]$managementStates.Add("Intune") }
    if (Get-Safe { Get-Service -Name "CcmExec" -ErrorAction Stop }) { [void]$managementStates.Add("ConfigMgr") }
    if (Get-Safe { [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain }) { [void]$managementStates.Add("DomainJoined") }
    if (Get-Safe { Test-Path "HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo" }) { [void]$managementStates.Add("EntraJoined") }
    $managementState = if ($managementStates.Count -gt 0) { $managementStates -join ", " } else { "Unmanaged/Workgroup" }

    # --- Local administrators -------------------------------------------------
    $localAdmins = Get-Safe {
        (Get-LocalGroupMember -Group "Administrators" -ErrorAction Stop | Select-Object -ExpandProperty Name) -join ", "
    } "NA"

    $SecurityInventory = [System.Collections.Generic.List[PSObject]]::new()
    $SecurityInventory.Add([pscustomobject] @{
            "ComputerName"                = "$ComputerName"
            "ManagedDeviceName"           = "$ManagedDeviceName"
            "ManagedDeviceID"             = "$ManagedDeviceID"
            "AzureADDeviceID"             = "$AzureADDeviceID"
            "Manufacturer"                = $manufacturer
            "SecureBoot"                  = $secureBoot
            "TPMPresent"                  = "$($tpm.TpmPresent)"
            "TPMEnabled"                  = "$($tpm.TpmEnabled)"
            "TPMVersion"                  = "$tpmSpec"
            "TPMManufacturer"             = "$tpmManufacturer"
            "VirtualizationBasedSecurity" = $vbsStatus
            "HVCIMemoryIntegrity"         = $hvci
            "CredentialGuard"             = $credentialGuard
            "BIOSAdminPasswordSet"        = $biosAdminPasswordSet
            "DefenderEnabled"             = "$($defenderStatus.AntivirusEnabled)"
            "DefenderRealTimeProtection"  = "$($defenderStatus.RealTimeProtectionEnabled)"
            "DefenderSignatureAge"        = "$($defenderStatus.AntivirusSignatureAge)"
            "DefenderSignatureUpdated"    = if ($defenderStatus.AntivirusSignatureLastUpdated) { ([datetime]$defenderStatus.AntivirusSignatureLastUpdated).ToString("yyyy-MM-dd") } else { "NA" }
            "DefenderTamperProtected"     = "$($defenderStatus.IsTamperProtected)"
            "DefenderThreatDetections"    = "$defenderThreatCount"
            "ManagementState"             = $managementState
            "LocalAdministrators"         = $localAdmins
            "BitLockerVolumes"            = $bitlockerVolumes
            "ExpiringCertificates"        = $expiringCerts
            "VendorSecuritySource"        = $vendorSecuritySource
            "VendorSecuritySettings"      = $vendorSecurity
        })
    return $SecurityInventory
}

