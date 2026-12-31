function Get-LinuxSecurityPosture {
    <#
    .SYNOPSIS
        Collects Linux security posture - mandatory access control, firewall, disk
        encryption, SSH hardening, privileged accounts, Secure Boot, TPM, pending
        security updates and Microsoft Defender for Endpoint state.

    .DESCRIPTION
        Backs Get-LinuxPlatformSecurityInventory. The mapping onto the shared
        PlatformSecurityInventory schema is deliberate rather than mechanical:

            SecureBoot        mokutil --sb-state (the same UEFI variable Windows
                              reports through Confirm-SecureBootUEFI)
            TPMPresent        /sys/class/tpm/tpm0 plus its tpm_version_major
            BitLockerVolumes  reused verbatim for LUKS. The column is a dynamic
                              array of {MountPoint, ProtectionStatus, VolumeStatus,
                              EncryptionMethod, EncryptionPercentage}, which
                              describes a LUKS container just as well as a BitLocker
                              volume, so one KQL expression reports encryption
                              coverage across the whole fleet.
            LocalAdministrators  members of sudo/wheel plus any principal granted
                              rights in /etc/sudoers.d - the closest equivalent to
                              the local Administrators group.
            DefenderEnabled   mdatp health, when Defender for Endpoint on Linux is
                              installed.

        Fields with no honest Linux analogue (VirtualizationBasedSecurity, HVCI,
        CredentialGuard, BIOSAdminPasswordSet, DefenderTamperProtected) are left
        empty rather than guessed at, and the Linux-only facts land in their own
        columns: SELinuxMode, AppArmorStatus, FirewallState, SSHRootLogin,
        SSHPasswordAuthentication, PendingSecurityUpdates and LiveKernelPatching.

        Reading sshd configuration deserves a note: "sshd -T" is used rather than
        parsing /etc/ssh/sshd_config, because the effective configuration is the
        merge of the main file, every Include under sshd_config.d, and the compiled
        defaults. Parsing the main file alone reports the wrong answer on Ubuntu
        22.04+, where the cloud images ship the real PasswordAuthentication setting
        in an included drop-in file. "sshd -T" requires root; without it the fields
        report "Unknown" rather than a misleading default.

    .PARAMETER OsRelease
        The Get-LinuxOsRelease result, passed in so /etc/os-release is parsed once
        per run rather than once per collector.

    .PARAMETER IsElevated
        Whether the run has root. Several probes (sshd -T, cryptsetup status,
        mdatp health) return nothing useful without it and are skipped, so the
        record shows "Unknown" rather than a wrong value.

    .EXAMPLE
        $Posture = Get-LinuxSecurityPosture -OsRelease (Get-LinuxOsRelease) -IsElevated

    .OUTPUTS
        System.Management.Automation.PSCustomObject carrying the posture fields.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter()]
        [psobject]
        $OsRelease,

        [Parameter()]
        [switch]
        $IsElevated
    )

    if ($null -eq $OsRelease) { $OsRelease = Get-LinuxOsRelease }

    # --- Secure Boot -----------------------------------------------------------
    # mokutil exits non-zero on a BIOS (non-UEFI) system, which is a valid answer.
    $SecureBoot = "Unknown"
    $SecureBootOutput = Invoke-NativeCommand -FilePath "mokutil" -ArgumentList @("--sb-state") -TimeoutSeconds 10 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($SecureBootOutput)) {
        $SecureBoot = if ($SecureBootOutput -match "SecureBoot enabled") { "True" }
        elseif ($SecureBootOutput -match "SecureBoot disabled") { "False" }
        else { "Unknown" }
    }
    elseif (-not (Test-Path -LiteralPath "/sys/firmware/efi")) {
        # Legacy BIOS boot: Secure Boot is not merely off, it is unavailable.
        $SecureBoot = "NotSupported"
    }

    # --- TPM -------------------------------------------------------------------
    $TpmPresent = "False"
    $TpmVersion = ""
    try {
        if (Test-Path -LiteralPath "/sys/class/tpm/tpm0") {
            $TpmPresent = "True"
            $TpmVersionPath = "/sys/class/tpm/tpm0/tpm_version_major"
            if (Test-Path -LiteralPath $TpmVersionPath) {
                $TpmVersion = "$(Get-Content -LiteralPath $TpmVersionPath -Raw -ErrorAction Stop)".Trim()
            }
        }
    }
    catch { $TpmPresent = "False"; $TpmVersion = "" }

    # --- Mandatory access control ---------------------------------------------
    # SELinux on the RedHat family, AppArmor on the Debian family. A host can in
    # principle run neither, so both are probed independently.
    $SeLinuxMode = "NotInstalled"
    $SeLinuxOutput = Invoke-NativeCommand -FilePath "getenforce" -TimeoutSeconds 10 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($SeLinuxOutput)) { $SeLinuxMode = $SeLinuxOutput.Trim() }

    $AppArmorStatus = "NotInstalled"
    $AppArmorProfilesEnforced = 0
    $AppArmorOutput = Invoke-NativeCommand -FilePath "aa-status" -ArgumentList @("--json") -TimeoutSeconds 15 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($AppArmorOutput)) {
        try {
            $AppArmorData = $AppArmorOutput | ConvertFrom-Json -ErrorAction Stop
            $EnforcedProfiles = @($AppArmorData.profiles.PSObject.Properties | Where-Object { $_.Value -eq "enforce" })
            $AppArmorProfilesEnforced = $EnforcedProfiles.Count
            $AppArmorStatus = if ($AppArmorProfilesEnforced -gt 0) { "Enforcing" } else { "Loaded" }
        }
        catch {
            # aa-status without --json (older releases) prints a prose summary.
            if ($AppArmorOutput -match "(\d+)\s+profiles are in enforce mode") {
                $AppArmorProfilesEnforced = [int]$Matches[1]
                $AppArmorStatus = if ($AppArmorProfilesEnforced -gt 0) { "Enforcing" } else { "Loaded" }
            }
        }
    }

    # --- Firewall --------------------------------------------------------------
    # firewalld (RedHat family), ufw (Debian family), then raw nftables as a
    # last resort. Reported as one normalised state so the column is comparable.
    $FirewallState = "Unknown"
    $FirewallBackend = "None"
    $FirewalldState = Invoke-NativeCommand -FilePath "firewall-cmd" -ArgumentList @("--state") -TimeoutSeconds 10 -IgnoreExitCode
    $UfwState = Invoke-NativeCommand -FilePath "ufw" -ArgumentList @("status") -TimeoutSeconds 10 -IgnoreExitCode

    # "firewall-cmd --state" answers "running" or "not running", so the whole line must match.
    if (-not [string]::IsNullOrWhiteSpace($FirewalldState) -and "$FirewalldState" -match '(?m)^\s*running\s*$') {
        $FirewallState = "Enabled"
        $FirewallBackend = "firewalld"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($UfwState) -and $UfwState -match "Status:\s*active") {
        $FirewallState = "Enabled"
        $FirewallBackend = "ufw"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($UfwState) -and $UfwState -match "Status:\s*inactive") {
        $FirewallState = "Disabled"
        $FirewallBackend = "ufw"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($FirewalldState)) {
        $FirewallState = "Disabled"
        $FirewallBackend = "firewalld"
    }
    else {
        $NftablesRuleset = Invoke-NativeCommand -FilePath "nft" -ArgumentList @("list", "ruleset") -TimeoutSeconds 15 -IgnoreExitCode
        if (-not [string]::IsNullOrWhiteSpace($NftablesRuleset)) {
            $FirewallState = if ($NftablesRuleset -match "chain\s+") { "Enabled" } else { "Disabled" }
            $FirewallBackend = "nftables"
        }
    }

    # --- LUKS encrypted volumes (reported through the BitLockerVolumes column) --
    $EncryptedVolumes = [System.Collections.Generic.List[PSObject]]::new()
    $LsblkCryptJson = Invoke-NativeCommand -FilePath "lsblk" `
        -ArgumentList @("-J", "-o", "NAME,TYPE,FSTYPE,MOUNTPOINT") -TimeoutSeconds 20
    if (-not [string]::IsNullOrWhiteSpace($LsblkCryptJson)) {
        try {
            $BlockDeviceTree = ($LsblkCryptJson | ConvertFrom-Json -ErrorAction Stop).blockdevices

            # LUKS containers can be nested arbitrarily deep (disk > partition >
            # crypt > lvm), so the tree is walked rather than only the top level.
            #
            # Nulls MUST be filtered when enqueuing. @($null) in PowerShell is an
            # array of ONE null, not an empty array, so a leaf device (children is
            # absent, therefore $null) would enqueue a $null, and that $null would
            # enqueue another $null on the next iteration - an infinite loop that
            # pins a core at 100% forever.
            $PendingDevices = [System.Collections.Generic.Queue[PSObject]]::new()
            foreach ($Device in @($BlockDeviceTree | Where-Object { $null -ne $_ })) {
                $PendingDevices.Enqueue($Device)
            }

            # Belt and braces against a malformed tree that somehow self-references:
            # a real host has a handful of block devices, never thousands.
            $VisitedDeviceCount = 0
            $MaximumDevices = 10000

            while ($PendingDevices.Count -gt 0 -and $VisitedDeviceCount -lt $MaximumDevices) {
                $VisitedDeviceCount++
                $Device = $PendingDevices.Dequeue()
                if ($null -eq $Device) { continue }

                foreach ($Child in @($Device.children | Where-Object { $null -ne $_ })) {
                    $PendingDevices.Enqueue($Child)
                }

                if ("$($Device.fstype)" -ne "crypto_LUKS") { continue }

                $EncryptionMethod = "LUKS"
                if ($IsElevated) {
                    $CryptStatus = Invoke-NativeCommand -FilePath "cryptsetup" `
                        -ArgumentList @("status", "$($Device.name)") -TimeoutSeconds 10 -IgnoreExitCode
                    if ($CryptStatus -match "cipher:\s*(\S+)") { $EncryptionMethod = "LUKS/$($Matches[1])" }
                }

                # The mount point lives on the mapped child, not the container.
                $MappedChild = @($Device.children) | Where-Object { $_.mountpoint } | Select-Object -First 1
                $MountPoint = if ($MappedChild) { "$($MappedChild.mountpoint)" } else { "/dev/$($Device.name)" }

                $EncryptedVolumes.Add([pscustomobject]@{
                        "MountPoint"           = $MountPoint
                        "ProtectionStatus"     = "On"
                        "VolumeStatus"         = "FullyEncrypted"
                        "EncryptionMethod"     = $EncryptionMethod
                        "EncryptionPercentage" = "100"
                    })
            }
        }
        catch {
            Write-Verbose -Message "Get-LinuxSecurityPosture: could not parse lsblk output for LUKS volumes."
        }
    }

    # --- Privileged accounts ---------------------------------------------------
    # Members of sudo (Debian) / wheel (RedHat), plus principals named in
    # /etc/sudoers.d drop-ins, which is how automation accounts are usually granted.
    $PrivilegedAccounts = [System.Collections.Generic.List[string]]::new()
    foreach ($GroupName in @("sudo", "wheel", "admin")) {
        $GroupEntry = Invoke-NativeCommand -FilePath "getent" -ArgumentList @("group", $GroupName) -TimeoutSeconds 10 -IgnoreExitCode
        if ([string]::IsNullOrWhiteSpace($GroupEntry)) { continue }

        # getent group format: name:password:gid:member1,member2
        $GroupParts = $GroupEntry.Trim() -split ":"
        if ($GroupParts.Count -lt 4) { continue }
        foreach ($Member in ($GroupParts[3] -split "," | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            $QualifiedMember = "$GroupName\$($Member.Trim())"
            if (-not $PrivilegedAccounts.Contains($QualifiedMember)) { $PrivilegedAccounts.Add($QualifiedMember) }
        }
    }
    if ($IsElevated) {
        try {
            if (Test-Path -LiteralPath "/etc/sudoers.d") {
                foreach ($SudoersFile in (Get-ChildItem -LiteralPath "/etc/sudoers.d" -File -ErrorAction Stop)) {
                    foreach ($Line in (Get-Content -LiteralPath $SudoersFile.FullName -ErrorAction SilentlyContinue)) {
                        # Match "principal ALL=(ALL) ..." while skipping comments and Defaults.
                        if ("$Line".Trim() -match "^([%\w][\w\\.@%-]*)\s+ALL\s*=") {
                            $QualifiedMember = "sudoers.d\$($Matches[1])"
                            if (-not $PrivilegedAccounts.Contains($QualifiedMember)) { $PrivilegedAccounts.Add($QualifiedMember) }
                        }
                    }
                }
            }
        }
        catch { Write-Verbose -Message "Get-LinuxSecurityPosture: /etc/sudoers.d is unreadable." }
    }

    # --- SSH hardening ---------------------------------------------------------
    # "sshd -T" prints the EFFECTIVE config (main file + Include drop-ins +
    # compiled defaults). Parsing sshd_config alone is wrong on Ubuntu 22.04+.
    $SshRootLogin = "Unknown"
    $SshPasswordAuthentication = "Unknown"
    if ($IsElevated) {
        $SshEffectiveConfig = Invoke-NativeCommand -FilePath "sshd" -ArgumentList @("-T") -TimeoutSeconds 15 -IgnoreExitCode
        if (-not [string]::IsNullOrWhiteSpace($SshEffectiveConfig)) {
            foreach ($Line in ($SshEffectiveConfig -split "`r?`n")) {
                $Trimmed = "$Line".Trim()
                if ($Trimmed -match "^permitrootlogin\s+(\S+)") { $SshRootLogin = $Matches[1] }
                elseif ($Trimmed -match "^passwordauthentication\s+(\S+)") { $SshPasswordAuthentication = $Matches[1] }
            }
        }
    }

    # --- Pending security updates ---------------------------------------------
    # -1 means "could not determine"; 0 means "none pending". Those are different
    # answers and the column is reported as an int, so the distinction has to
    # survive. Both tools print NOTHING when there is nothing to install, and
    # Invoke-NativeCommand collapses empty output to its default - so an empty
    # result cannot be told from a failure by the output alone. Presence of the
    # package manager is used as the discriminator instead: if the binary is there,
    # it ran, and no output genuinely means zero.
    $PendingSecurityUpdates = -1
    switch ($OsRelease.PackageFamily) {
        "Debian" {
            if (Get-Command -Name "apt-get" -CommandType Application -ErrorAction SilentlyContinue) {
                $PendingSecurityUpdates = 0
                # apt-get -s upgrade simulates; security updates come from a repo
                # component containing "-security".
                $UpgradeSimulation = Invoke-NativeCommand -FilePath "apt-get" `
                    -ArgumentList @("-s", "-o", "Debug::NoLocking=true", "upgrade") -TimeoutSeconds 90 -IgnoreExitCode
                if (-not [string]::IsNullOrWhiteSpace($UpgradeSimulation)) {
                    $PendingSecurityUpdates = @($UpgradeSimulation -split "`r?`n" |
                            Where-Object { $_ -match "^Inst\s" -and $_ -match "security" }).Count
                }
            }
        }
        "RedHat" {
            $PackageManager = if (Get-Command -Name "dnf" -CommandType Application -ErrorAction SilentlyContinue) { "dnf" }
            elseif (Get-Command -Name "yum" -CommandType Application -ErrorAction SilentlyContinue) { "yum" }
            else { $null }

            if ($PackageManager) {
                $PendingSecurityUpdates = 0
                # dnf updateinfo exits 100 when updates are available - a normal answer.
                $UpdateInfo = Invoke-NativeCommand -FilePath $PackageManager `
                    -ArgumentList @("-q", "updateinfo", "list", "--security", "--available") -TimeoutSeconds 120 -IgnoreExitCode
                if (-not [string]::IsNullOrWhiteSpace($UpdateInfo)) {
                    $PendingSecurityUpdates = @($UpdateInfo -split "`r?`n" |
                            Where-Object { $_ -match "^\S+\s+\S*(Security|Sec)\S*\s+\S+" }).Count
                }
            }
        }
    }

    # --- Live kernel patching --------------------------------------------------
    # Ubuntu Livepatch or kpatch (RedHat family). Reported so a host with a long
    # uptime and no pending reboot is not misread as unpatched.
    $LiveKernelPatching = "NotInstalled"
    $LivepatchStatus = Invoke-NativeCommand -FilePath "canonical-livepatch" -ArgumentList @("status") -TimeoutSeconds 15 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($LivepatchStatus)) {
        $LiveKernelPatching = if ($LivepatchStatus -match "State:\s*applied|checkState:\s*checked") { "Active" } else { "Installed" }
    }
    else {
        $KpatchStatus = Invoke-NativeCommand -FilePath "kpatch" -ArgumentList @("list") -TimeoutSeconds 15 -IgnoreExitCode
        if (-not [string]::IsNullOrWhiteSpace($KpatchStatus)) {
            $LiveKernelPatching = if ($KpatchStatus -match "\S") { "Active" } else { "Installed" }
        }
    }

    # --- Microsoft Defender for Endpoint on Linux ------------------------------
    function ConvertTo-MdatpFieldValue {
        <#
            Flattens an mdatp health field to a scalar string. Newer builds wrap
            some values as { value, displayValue, isManaged }; older ones return a
            bare scalar. displayValue is the effective state and is preferred.
        #>
        param ([Parameter()] [object] $Field)

        if ($null -eq $Field) { return "" }
        if ($Field -is [string] -or $Field -is [bool] -or $Field -is [int]) { return "$Field" }

        $PropertyNames = @($Field.PSObject.Properties.Name)
        if ($PropertyNames -contains "displayValue") { return "$($Field.displayValue)" }
        if ($PropertyNames -contains "value") { return "$($Field.value)" }
        return "$Field"
    }

    $DefenderEnabled = ""
    $DefenderRealTimeProtection = ""
    $DefenderSignatureUpdated = ""
    $DefenderHealthJson = Invoke-NativeCommand -FilePath "mdatp" `
        -ArgumentList @("health", "--output", "json") -TimeoutSeconds 30 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($DefenderHealthJson)) {
        try {
            $DefenderHealth = $DefenderHealthJson | ConvertFrom-Json -ErrorAction Stop

            # mdatp reports some fields as a plain scalar and others as an object
            # shaped { value, displayValue, isManaged } - realTimeProtectionEnabled
            # is the latter on current builds. Stringifying that object wrote
            # "@{displayValue=True; isManaged=False; value=False}" into the column.
            # displayValue is the EFFECTIVE state; value is the managed setting,
            # which reads False whenever no policy has set it. Prefer displayValue.
            $DefenderEnabled = ConvertTo-MdatpFieldValue -Field $DefenderHealth.healthy
            $DefenderRealTimeProtection = ConvertTo-MdatpFieldValue -Field $DefenderHealth.realTimeProtectionEnabled
            $DefenderSignatureUpdated = ConvertTo-MdatpFieldValue -Field $DefenderHealth.definitionsUpdated
        }
        catch {
            Write-Verbose -Message "Get-LinuxSecurityPosture: could not parse mdatp health output."
        }
    }

    [pscustomobject]@{
        SecureBoot                = $SecureBoot
        TPMPresent                = $TpmPresent
        TPMVersion                = $TpmVersion
        SELinuxMode               = $SeLinuxMode
        AppArmorStatus            = $AppArmorStatus
        AppArmorProfilesEnforced  = $AppArmorProfilesEnforced
        FirewallState             = $FirewallState
        FirewallBackend           = $FirewallBackend
        EncryptedVolumes          = $EncryptedVolumes.ToArray()
        PrivilegedAccounts        = $PrivilegedAccounts.ToArray()
        SSHRootLogin              = $SshRootLogin
        SSHPasswordAuthentication = $SshPasswordAuthentication
        PendingSecurityUpdates    = $PendingSecurityUpdates
        LiveKernelPatching        = $LiveKernelPatching
        DefenderEnabled           = $DefenderEnabled
        DefenderRealTimeProtection = $DefenderRealTimeProtection
        DefenderSignatureUpdated  = $DefenderSignatureUpdated
    }
}

