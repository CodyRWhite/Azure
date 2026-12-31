function Get-HPDockUpdateDetails {

    <#
     .Author 
      Gary Blok | HP Inc | @gwblok | GARYTOWN.COM
      Dan Felman | HP Inc | @dan_felman 
 
     .Synopsis
      HP Dock Updater Script

     .Description
      Script will use HPCMSL / Hard coded URLS to get the latest URL for the firmware
      Script will download the Latest Firmware for the Dock from HP or if using CMPackage Parameter, look for the contents in CCMCache
      The Softpaq is downloaded (or copied), extracted and run in a new folder under %SystemRoot%\Temp that only SYSTEM and
      Administrators can access. The folder is removed afterwards. Needs administrator rights.
      If you want to Bypass HPCMSL manually, because you want manually control which version is being deployed, use the parameter "BypassHPCMSL" in the command line AND
      - make sure you set the $URL to the version of the firmware you want... as the of the day I write this, it's the latest one.

     .Requirements
      PowerShell must have access to the interent to download the Firmware

     .Parameter UIExperience
      Sets the UI experience for the end user.  
      Options: 
        NonInteractive - Shows the Dialog box with progress to the end user
        Silent - completely hidden to the end user

     .Parameter WaitTimer [int]
      Value from 60 to 600 (seconds) to wait for a dock to be connected if one isn't connected at the start of the function.  Useful if triggering script via scheduled task that is triggered via event viewer logs
      Event Viewer info to use with Scheduled Task: Log: System | Source: nhi | Event ID: 9008
      If time runs out, the function with exit with "No Dock Connected"
     
     .Parameter Transcript [Switch]
      Creates a transcript of the process, and enables write-host commands in function to provide more information.
     
     .Parameter CMPackage [Switch]
      Skips using HPCMSL or downloading the Firmware.  Looks for the Firmware Package Content in CCMCache when using a Task Sequence - HPDOCK TS variable
     
     .Parameter AllowVendorDownloads [Switch]
      Allows the download of the firmware package from HP. Without it (and without CMPackage) the function returns nothing
      and does nothing.

     .Parameter Update [Switch]
      by default, the script does a Check of the installed firmware. The -Update switch enables the script to execute
      a firmware update if one is needed

     .Parameter stage [Switch]
      when the dock supports the staging option, if you choose this parameter, the Update will be staged to install on disconnect instead of running immediately.
      If the dock doesn't support -stage, it will ignore this switch and install immediately

     .ChangeLog
      23.04.06.01 - First Release as DockUpdater.ps1
      23.04.07.01 - change -C so scripts defaults to Check, added -Update option to enable firmware update.
      23.04.07.02 - Added fix for Thunderbolt dock lookups, requires checking registry to get current information vs txt file
      23.04.08.01 - Added syntax to only have Write-Hosts when debugging or logging | Added Return as PowerShell Object
      23.04.08.02 - Minor fixes to WaitTimer & Mode Variables
      23.04.12.01 - Fix WaitTimer Loop
      23.04.12.02 - Added Softpaq Number into the Return output
      23.04.18.01 - Added a lot of support around the USB-C Dock G4 as it has a completely different update process.
      23.04.18.02 - Added Registry Values for the G4 Dock to match the other docks, so it can be more easily inventory via CM
      23.04.18.03 - Added CM Package Support.  You can now keep the Softpaqs in a CM Package for use with TASK SEQUENCE
      23.04.19.01 - Added Registry Values for the Essential G5 Dock to match the other docks, so it can be more easily inventory via CM
      23.04.19.02 - Lots of minor bug fixes for the Thunderbolt G2 Dock and other Registry Based Docks
      23.05.22.01 - Added -stage parameter which supports USB-C Dock G5 & HP USB-C Universal Dock G2 & HP Thunderbolt Dock G4
      23.06.06.01 - Updated SoftPaq for USB-C Dock G5 from sp143343 (1.0.16.0) to sp146273 (1.0.18.0)
      23.06.06.02 - Updated SoftPaq for USB-C/A Universal Dock G2 from sp143343 (1.1.16.0) to sp146273 (1.1.18.0)
      23.06.08.01 - Fixed issue with Thunderbolt Dock detection if another Dock had been connected and updated on device in past, leaving Registry Info Behind.
      23.09.07.01 - Added fallback if current HP Device doesn't have softpaq list, falls back to pre-determined model.(Get-SoftpaqList -Category Dock -Platform 8870 )
      23.09.07.02 - Added additional support for HP E24d G4 Docking Monitor
      23.09.07.03 - updated firmware for Docks: TB G4 & USB-C G5 Essential

     .Notes
      This will ONLY create a transcription log IF the dock is attached and it starts the process to test firmware.  If no dock is detected, no logging is created.
      Logging created by this line: Start-Transcript -Path "$OutFilePath\$SPNumber.txt" - which should be like: "C:\swsetup\dockfirmware\sp144502-DATE.txt"

     DockUpdaterNotes
      HPFirmwareUpdater.exe Options:
		    Non-Interactive		        -ni
		    Silent mode			        -s		    		
		    Force				        -f	

     DocksTested:
      1) HP USB-C G5 Essential Dock
      2) HP Thunderbolt Dock G4
      3) Waiting on HP USB-C Dock G5 & HP USB-C Universal Dock G2 docks for additional testing
      4) HP USB-C Dock G4 - See notes below
      4) PLEASE report your findings to me @gwblok
      
      Docks that are Unique and a lot of custom code was added to make this work....
      1) HP USB-C Dock G4, this is an older dock, and the file structure of the softpaq is different than the newer ones.
         There is NO check option on the Firmware Updater, if you trigger the updater, it just goes
         I have no WAY to lookup the current version of the Firmware Installed, so basically I just try to run the updater and update it to the latest
         If you update the Firmware with this script and it was successful (exit code 0). it stamps that to registry for future consideration, and this function will not try to update it again.

     .Example
       # Update the Dock's firmware to the latest version HPCMSL (if installed) will find completely silent to end user
       Get-HPDockUpdateDetails -Update -UIExperience Silent

     .Example
       # Updates the Dock's firmware while making the UI visable to the enduser but not interactive (Read only)
       Get-HPDockUpdateDetails -Update -UIExperience NonInteractive -BypassHPCMSL        # no CMSL on device
       Get-HPDockUpdateDetails -Update -UIExperience NonInteractive                      # use CMSL to find latest f/w Softpaq

     .Example
       # Check the Dock's firmware version without CMSL (SOftpaqs URL hardcoded), or with CMSL and will create a transcript log
       Get-HPDockUpdateDetails -UIExperience Silent -Transcript -BypassHPCMSL # no CMSL on device, use hardcoded 
       Get-HPDockUpdateDetails -UIExperience Silent -Transcript              # use CMSL to find latest f/w Softpaq

     .Example
       # Use Script with Task Sequence
       Get-HPDockUpdateDetails -CMPackage -Update - This will look for a Package that was downloaded and stored in Varaible HPDOCK

     .Example
       # Update the Dock's firmware to the latest version HPCMSL (if installed) will find completely silent to end user - Stage the content on the dock to install at disconnect
       Get-HPDockUpdateDetails -Update -stage -UIExperience Silent
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "", Justification = "Public name is called by other projects; renaming would break them")]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false, HelpMessage = "Only matters when used with -Update, determine if user will see dialog or not")][ValidateSet('NonInteractive', 'Silent')][String]$UIExperience,
        [Parameter(Mandatory = $false, HelpMessage = "Number between 60 and 600 for seconds to wait for a dock to be connected before exiting automatically")][ValidateRange(60, 600)][int]$WaitTimer,
        [switch]$CMPackage, #This requires that you have a download step in the TS that downloads the Dock Firmware Softpaqs and places in variable HPDOCK (%HPDOCK01%)
        [switch]$BypassHPCMSL,
        [switch]$Transcript,
        [switch]$Update,
        [switch]$Stage,
        [switch]$AllowVendorDownloads
        #[switch]$DebugOut
        
    ) # param

    $ScriptVersion = '23.09.07.03'

    if (-not ($AllowVendorDownloads -or $CMPackage)) {
        Write-Log -Message "Vendor downloads are not allowed (-AllowVendorDownloads); the HP dock firmware was not checked." -Component "Get-HPDockUpdateDetails"
        return
    }

    # check for CMSL
    if ($CMPackage -ne $true) {
        Try {
            $null = Get-HPDeviceDetails -ErrorAction SilentlyContinue 
        }
        catch {
            $BypassHPCMSL = $true 
        }

        $AdminRights = Test-AdministratorRole
        Write-Debug -Message "--Admin rights: $AdminRights"
    }
    function Get-HPDockInfo {
        [CmdletBinding()]
        param($pPnpSignedDrivers)

        # **** Hardcode URLs in case of no CMSL installed: ****
        $Url_TBG2 = 'ftp.hp.com/pub/softpaq/sp165501-166000/sp165886.exe'
        $Url_TBG4 = 'ftp.hp.com/pub/softpaq/sp165501-166000/sp165902.exe'
        $Url_UniG2 = 'ftp.hp.com/pub/softpaq/sp165501-166000/sp165909.exe'
        $Url_UsbG5 = 'ftp.hp.com/pub/softpaq/sp165501-166000/sp165907.exe'
        $Url_UsbG4 = 'ftp.hp.com/pub/softpaq/sp88501-89000/sp88999.exe'
        $Url_EssG5 = 'ftp.hp.com/pub/softpaq/sp158001-158500/sp158026.exe'
        $Url_E24D = 'ftp.hp.com/pub/softpaq/sp145501-146000/sp145577.exe'

        #######################################################################################
        $Dock_Attached = 0      # default: no dock found
        $Dock_ProductName = $null
        $Dock_Url = $null   
        # Find out if a Dock is connected - assume a single dock, so stop at first find
        foreach ( $iDriver in $pPnpSignedDrivers ) {
            $f_InstalledDeviceID = "$($iDriver.DeviceID)"   # analyzing current device
            if ( ($f_InstalledDeviceID -match "HID\\VID_03F0") -or ($f_InstalledDeviceID -match "USB\\VID_17E9") ) {
                switch -Wildcard ( $f_InstalledDeviceID ) {
                    '*PID_0488*' { $Dock_Attached = 1 ; $Dock_ProductName = 'HP Thunderbolt Dock G4' ; $Dock_Url = $Url_TBG4 ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                    '*PID_0667*' { $Dock_Attached = 2 ; $Dock_ProductName = 'HP Thunderbolt Dock G2' ; $Dock_Url = $Url_TBG2 ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                    '*PID_484A*' { $Dock_Attached = 3 ; $Dock_ProductName = 'HP USB-C Dock G4' ; $Dock_Url = $Url_UsbG4 ; $FirmwareInstaller = 'HP_USB-C_Dock_G4_FW_Update_Tool_Console.exe' }
                    '*PID_046B*' { $Dock_Attached = 4 ; $Dock_ProductName = 'HP USB-C Dock G5' ; $Dock_Url = $Url_UsbG5  ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                    #'*PID_600A*' { $Dock_Attached = 5 ; $Dock_ProductName = 'HP USB-C Universal Dock' }
                    '*PID_0A6B*' { $Dock_Attached = 6 ; $Dock_ProductName = 'HP USB-C Universal Dock G2' ; $Dock_Url = $Url_UniG2 ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                    '*PID_056D*' { $Dock_Attached = 7 ; $Dock_ProductName = 'HP E24d G4 FHD Docking Monitor'; $Dock_Url = $Url_E24D ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                    '*PID_016E*' { $Dock_Attached = 8 ; $Dock_ProductName = 'HP E27d G4 QHD Docking Monitor' }
                    '*PID_379D*' { $Dock_Attached = 9 ; $Dock_ProductName = 'HP USB-C G5 Essential Dock' ; $Dock_Url = $Url_EssG5 ; $FirmwareInstaller = 'HPFirmwareInstaller.exe' }
                } # switch -Wildcard ( $f_InstalledDeviceID )
            } # if ( $f_InstalledDeviceID -match "VID_03F0")
            if ( $Dock_Attached -gt 0 ) { break }
        } # foreach ( $iDriver in $gh_PnpSignedDrivers )
        #######################################################################################
        
        $Return = [System.Collections.Generic.List[PSObject]]::new()
        $Return.Add([pscustomobject] @{
                Dock_Attached      = $Dock_Attached
                Dock_ProductName   = $Dock_ProductName
                Dock_Url           = $Dock_Url
                Dock_InstallerName = $FirmwareInstaller
            })
        
        return $Return
    } # function Get-HPDockInfo

    function Get-PackageVersion {
        [CmdletBinding()]param( $pDocknum, $pCheckFile ) # param

        if (Test-Path -Path $pCheckFile) {
            $TestInfo = Get-Content -Path $pCheckFile
        }
        if ( $pDocknum -eq 9 ) {       
            [String]$InstalledVersion = $TestInfo | Select-String -Pattern 'installed' -SimpleMatch
            $InstalledVersion = $InstalledVersion.Split(":") | Select-Object -Last 1            
        } 
        elseif ( $pDocknum -in (1, 2)) {
            $TBDockPath = "HKLM:\SOFTWARE\HP\HP Firmware Installer"
            if (Test-Path -Path $TBDockPath) {
                $TBDockKeyChildren = Get-ChildItem -Path $TBDockPath -Recurse
                foreach ($Children in $TBDockKeyChildren) {
                    if ($Children.Name -match "Thunder") {
                        $InstalledPackageVersion = $Children.GetValue('InstalledPackageVersion')    
                        if ($InstalledPackageVersion) { $InstalledVersion = $InstalledPackageVersion }
                    }
                }
            }
        }
        else {
            [String]$InstalledVersion = $TestInfo | Select-String -Pattern 'Package' -SimpleMatch
            $InstalledVersion = $InstalledVersion.Split(":") | Select-Object -Last 1
        }
        return $InstalledVersion
    } # function Get-PackageVersion

    #########################################################################################

    #'-- Reading signed drivers list - use to scan for attached HP docks'
    $PnpSignedDrivers = Get-CimInstance win32_PnpSignedDriver 

    $Dock = Get-HPDockInfo $PnpSignedDrivers
    Write-Debug -Message "--Dock detected: $($Dock.Dock_ProductName)"
    $HPFIrmwareUpdateReturnValues = @(
        @{Code = "0" ; Message = "Success" }
        @{Code = "101" ; Message = "Install or stage failed. One or more firmware failed to install." }
        @{Code = "102" ; Message = "Configuration file failed to be loaded.This may be because it could not be found or that it was not properly formatted." }
        @{Code = "103" ; Message = "One or more firmware packages specified in the configuration file could not be loaded." }
        @{Code = "104" ; Message = "No devices could be communicated with.This could be because necessary drivers are missing to detect the device." }
        @{Code = "105" ; Message = "Out - of - date firmware detected when running with 'check' flag." }
        @{Code = "106" ; Message = "An instance of HP Firmware Installer is already running" }
        @{Code = "107" ; Message = "Device not connected.This could be because PID or VID is not detected." }
        @{Code = "108" ; Message = "Force option disabled.Firmware downgrade or re - flash not possible on this device." }
        @{Code = "109" ; Message = "The host is not able to update firmware" }
    )
    # lop for up to 10 secs in case we just powered-on, or Dock detection takes a bit of time
    [int]$Counter = 0
    [int]$StepAmt = 20
    if ( $Dock.Dock_Attached -eq 0 ) {
        Write-Debug -Message "Waiting for Dock to be fully attached up to $WaitTimer seconds"
        do {
            Write-Debug -Message " Waited $Counter Seconds Total.. waiting additional $StepAmt"
            $counter += $StepAmt
            Start-Sleep -Seconds $StepAmt
            $PnpSignedDrivers = Get-CimInstance win32_PnpSignedDriver
            $Dock = Get-HPDockInfo $PnpSignedDrivers
            if ( $counter -eq $WaitTimer ) {
                Write-Debug -Message "Waited $WaitTimer Seconds, no dock found yet..."
            }
        }
        while ( ($counter -lt $WaitTimer) -and ($Dock.Dock_Attached -eq "0") )
    } # if ( $Dock.Dock_Attached -eq "0" )

    if ( $Dock.Dock_Attached -eq 0 ) {
        Write-Host " No dock attached"
    }
    else {
        # NOW, let's get to work on the dock, if found
        if ( ($BypassHPCMSL -eq $true) -or ($CMPackage -eq $true) ) {
            $URL = $Dock.Dock_Url
            Write-Debug -Message "--Dock detected Url - hardcoded: $($Dock.Dock_Url)"
        }
        else {
            try {
                $URL = (Get-SoftpaqList -Category Dock -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $dock.Dock_ProductName -and ($_.Name -match 'firmware') }).Url
            }
            catch {
                $URL = (Get-SoftpaqList -Category Dock -Platform 8870 -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $dock.Dock_ProductName -and ($_.Name -match 'firmware') }).Url
            }
            if ((!($URL)) -or ($URL -eq "")) {
                #Fall back
                $URL = $Dock.Dock_Url
                Write-Debug -Message "--Dock detected Url - hardcoded: $($Dock.Dock_Url)"
            }
        } # else if ( $BypassHPCMSL )

        # The file is run with the caller's rights, so it is always fetched over HTTPS.
        $URL = "https://" + ("$URL" -replace "^[A-Za-z]+://", "")

        $SPEXE = ($URL.Split("/") | Select-Object -Last 1)
        $SPNumber = ($URL.Split("/") | Select-Object -Last 1).replace(".exe", "")
        Write-Debug -Message "--Dock detected firmware Softpaq: $($SPEXE)"

        # Create Required Folders
        if (-not ($AdminRights -or $CMPackage)) {
            Write-Error -Message "  Admin rights require to download and run the dock firmware Softpaq"
            return -1
        }
        # What is downloaded and extracted here is run with the caller's rights. Any user can create
        # folders under the system drive, so a fixed folder there could hold another executable.
        $LogPath = "$env:SystemDrive\swsetup\dockfirmware"
        $OutFilePath = New-ProtectedFolder -Parent (Join-Path -Path $env:SystemRoot -ChildPath "Temp")
        $ExtractPath = "$OutFilePath\$SPNumber"

        try {
            if ($Transcript) {
                $PreviousVerbose = $VerbosePreference
                $VerbosePreference = 'Continue'
                $PreviousDebug = $DebugPreference
                $DebugPreference = 'Continue'

                $Date = Get-Date -Format yyyyMMdd
                Start-Transcript -Path "$LogPath\$($SPNumber)-$($Date).txt"
            }
            Write-Verbose -Message $ScriptVersion
            if (!($CMPackage)) { Write-Verbose -Message "  Running script with CMSL = $(-not $BypassHPCMSL)" }
            if ( $Update ) {
                Write-Verbose -Message "  Executing a dock firmware update"
            }
            else {
                Write-Verbose -Message "  Executing a check of the dock firmware version. Use -Update to update the firmware"
            }
            try {
                [void][System.IO.Directory]::CreateDirectory($ExtractPath)
            }
            catch { 
                Write-Error -Message "--Error creating folder: $ExtractPath"
                throw 
            }
            # Download Softpaq EXE
            if ($CMPackage) {
                #USE CM PACKAGE
                try {
                    #Connect to TS Environment
                    $tsenv = new-object -comobject Microsoft.SMS.TSEnvironment
                }

                catch { Write-Debug -Message "Not in TS" }
                if ($tsenv) {
                    $CMPackagePath = $tsenv.value("HPDOCK01") #Make sure you have a step to download the package into the CCMCache before you run this... store the patch in HPDOCK variable
                    Copy-Item -Path "$CMPackagePath\$SPEXE" -Destination "$OutFilePath\$SPEXE"
                    if (!(Test-Path "$OutFilePath\$SPEXE")) {
                        Write-Error -Message "  Failed to Copy $SPEXE to $OutFilePath from CCMCache: $CMPackagePath"
                    }
                    else {
                        Write-Verbose -Message "  Successfully Copied $SPEXE to $OutFilePath from CCMCache: $CMPackagePath"
                    }
                }
            }
            else {
                if ( !(Test-Path "$OutFilePath\$SPEXE") ) { 
                    try {
                        $Error.Clear()
                        Write-Verbose -Message "  Starting Download of $URL to $OutFilePath\$SPEXE"
                        Invoke-WebRequest -UseBasicParsing -Uri $URL -OutFile "$OutFilePath\$SPEXE"
                    }
                    catch {
                        Write-Error -Message "!!!Failed to download Softpaq!!!"
                        if ($Transcript) { 
                            $VerbosePreference = $PreviousVerbose
                            $DebugPreference = $PreviousDebug
                            Stop-Transcript 
                        }
                        return -1
                    }
                }
                else {
                    Write-Verbose -Message "  Softpaq already downloaded to $OutFilePath\$SPEXE"
                }
            }
            # Extract Softpaq EXE
            $FirmwareInstallerName = $Dock.Dock_InstallerName
            if ( Test-Path "$OutFilePath\$SPEXE" ) {     
                # Run it only with a valid signature from HP. Quoted parts of the subject are removed
                # first, so another company's name cannot contain HP's.
                $Signature = Get-AuthenticodeSignature -FilePath "$OutFilePath\$SPEXE"
                $Signer = "$($Signature.SignerCertificate.Subject)" -replace '"[^"]*"', ''
                if ("$($Signature.Status)" -ne "Valid" -or $Signer -notmatch "(^|, )O=HP Inc\.(,|$)") {
                    Write-Error -Message "  $SPEXE has no valid HP signature (status: $($Signature.Status)). It was not run."
                    if ($Transcript) {
                        $VerbosePreference = $PreviousVerbose
                        $DebugPreference = $PreviousDebug
                        Stop-Transcript
                    }
                    return -1
                }
                if (!(Test-Path "$OutFilePath\$SPNumber\$FirmwareInstallerName")) {
                    Write-Verbose -Message "  Extracting to $ExtractPath"
                    $null = Start-Process -FilePath $OutFilePath\$SPEXE -ArgumentList "/s /e /f $ExtractPath" -NoNewWindow -PassThru -Wait
                }
                else {
                    Write-Verbose -Message "  Softpaq already Extracted to $ExtractPath"
                }
            }
            else {
                Write-Error -Message "  Failed to find $OutFilePath\$SPEXE"
                if ($Transcript) { 
                    $VerbosePreference = $PreviousVerbose
                    $DebugPreference = $PreviousDebug
                    Stop-Transcript
                }
                return -1
            }

            # Get package version from downloaded Softpaq configuration file
            $ConfigFile = "$OutFilePath\$SPNumber\HPFIConfig.xml"       # All docks except Essential
            $ConfigFileEssential = "$OutFilePath\$SPNumber\config.ini"  # Essential dock
            if ( Test-Path $ConfigFile ) {
                $xmlConfigContent = [xml](Get-Content -Path $ConfigFile)
                $PackageVersion = $xmlConfigContent.SelectNodes("FirmwareCollectionPackage/PackageVersion").'#Text'
                $ModelName = $xmlConfigContent.SelectNodes("FirmwareCollectionPackage/Name").'#Text'
                Write-Warning -Message "  Extracted Softpaq Info file: $ConfigFile"
            }
            elseif ( Test-Path $ConfigFileEssential ) {    
                $ConfigInfo = Get-Content -Path $ConfigFileEssential
                [String]$PackageVersion = $ConfigInfo | Select-String -Pattern 'PackageVersion' -CaseSensitive -SimpleMatch
                [String]$ToolVersion = $ConfigInfo | Select-String -Pattern 'ToolVersion' -CaseSensitive -SimpleMatch
                if ($PackageVersion) { $PackageVersion = $PackageVersion.Split("=") | Select-Object -Last 1 }
                if ($ToolVersion) { $PackageVersion = $ToolVersion.Split("=") | Select-Object -Last 1 }
                [String]$ModelName = $ConfigInfo | Select-String -Pattern 'ModelName' -CaseSensitive -SimpleMatch
                $ModelName = $ModelName.Split("=") | Select-Object -Last 1
                Write-Verbose -Message "  Extracted Softpaq Info file: $ConfigFileEssential"
            } # elseif ( Test-Path $ConfigFileEssential )
    
            Write-Verbose -Message "  Softpaq for Device: $ModelName"
            Write-Verbose -Message "  Softpaq Version: $PackageVersion"
            $script:SoftpaqSupportedDevice = $ModelName
            $script:SoftPaqVersion = $PackageVersion
            $DockRegPath = 'HKLM:\SOFTWARE\HP\HP Firmware Installer'
            [string]$MACAddress = (Get-CimInstance Win32_NetworkAdapterConfiguration | Where-Object { $_.Description -match "Realtek USB GbE Family Controller" }).MACAddress
            $MACAddress = $MACAddress.Trim()
            if (Test-Path "$OutFilePath\$SPNumber\$FirmwareInstallerName") {
                # Run Test only - Check if Update Required
                #Set-Location -Path "$OutFilePath\$SPNumber"
                Write-Verbose -Message " Running HP Firmware Check... please, wait"
                # HP USB-C Dock G4 Special Process
                if ($Dock.Dock_ProductName -eq "HP USB-C Dock G4") {
                    $DockG4RegPath = "$DockRegPath\HP USB-C Dock G4"
                    if (!(Test-Path -path $DockG4RegPath)) {
                        Write-Verbose -Message " Creating $DockG4RegPath Key"
                        New-Item -Path $DockG4RegPath -Force | Out-Null
                    }
                    New-ItemProperty -Path $DockG4RegPath -Name 'AvailablePackageVersion' -Value $PackageVersion -PropertyType string -Force | Out-Null
                    New-ItemProperty -Path $DockG4RegPath -Name 'LastChecked' -Value $(Get-Date -Format "yyyy/MM/dd HH:mm:ss") -PropertyType string -Force | Out-Null
                
                    New-ItemProperty -Path $DockG4RegPath -Name 'MACAddress' -Value $MACAddress -PropertyType string -Force | Out-Null
                    $DockG4RegItem = Get-Item -Path $DockG4RegPath
                    if ($DockG4RegItem.GetValue('InstalledPackageVersion') -eq $PackageVersion) {
                        $script:UpdateRequired = $false
                        Write-Verbose -Message " Firmware Already Current (according to the Registry): $PackageVersion"
                    }
                    else {
                        if ($Update) {
                            Write-Verbose -Message " Update Needed (according to the Registry): $PackageVersion"
                            Try {
                                $Error.Clear()
                                $HPFirmwareTest = Start-Process -FilePath "$OutFilePath\$SPNumber\$FirmwareInstallerName" -PassThru -Wait -NoNewWindow
                                New-ItemProperty -Path $DockG4RegPath -Name 'LastUpdateRun' -Value $(Get-Date -Format "yyyy/MM/dd HH:mm:ss") -PropertyType string -Force | Out-Null
                            } 
                            Catch {
                                Write-Error -Message $error[0].exception
                                Stop-Transcript
                                return -5
                            }
                            if ($HPFirmwareTest.ExitCode -eq 0) {
                                New-ItemProperty -Path $DockG4RegPath -Name 'InstalledPackageVersion' -Value $PackageVersion -PropertyType string -Force | Out-Null
                                New-ItemProperty -Path $DockG4RegPath -Name 'ErrorCode' -Value $HPFirmwareTest.ExitCode -PropertyType dword -Force | Out-Null
                                New-ItemProperty -Path $DockG4RegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                                Write-Verbose -Message " Firmware is now updated"
                                Write-Verbose -Message " Installed Version: $PackageVersion"
                                $script:UpdateRequired = $false
                                $script:InstalledFirmwareVersion = $PackageVersion
                                Write-Verbose -Message " Update Successful: Exit 0"
                            }
                            else {
                                New-ItemProperty -Path $DockG4RegPath -Name 'InstalledPackageVersion' -Value "NA" -PropertyType string -Force | Out-Null
                                New-ItemProperty -Path $DockG4RegPath -Name 'ErrorCode' -Value $HPFirmwareTest.ExitCode -PropertyType dword -Force | Out-Null
                                New-ItemProperty -Path $DockG4RegPath -Name 'LastUpdateStatus' -Value "Fail" -PropertyType string -Force | Out-Null
                                Write-Error -Message " Update Failed: Exit $($HPFirmwareTest.ExitCode)"
                            }

                        }
                        else {
                            $script:UpdateRequired = $true
                        }
                    }
                } #IF "HP USB-C Dock G4"
                else {
                    Try {
                        $Error.Clear()
                        $HPFirmwareTest = Start-Process -FilePath "$OutFilePath\$SPNumber\$FirmwareInstallerName" -ArgumentList "-C" -PassThru -Wait -NoNewWindow
                    }
                    Catch {
                        Write-Error -Message $error[0].exception
                        Stop-Transcript
                        return -5
                    }
                    if ( $Dock.Dock_Attached -eq 9 ) {
                        # Essential dock found
                        $VersionFile = "$OutFilePath\$SPNumber\HPFI_Version_Check.txt"
                    }
                    else {
                        $VersionFile = "$OutFilePath\$SPNumber\HPFI_Version_Check.txt"
                    }


        
                    switch ( $HPFirmwareTest.ExitCode ) {
                        0 { 
                            Write-Verbose -Message " Firmware is up to date"
                            $InstalledVersion = Get-PackageVersion $Dock.Dock_Attached $VersionFile
                            Write-Verbose -Message " Installed Version: $InstalledVersion"
                            $script:UpdateRequired = $false
                            $script:InstalledFirmwareVersion = $InstalledVersion
                        } # 0
                        105 {
                            if (!($UIExperience)) { $UIExperience = 'NonInteractive' }
                            $Mode = switch ($UIExperience) {
                                "NonInteractive" { "-ni" }
                                "Silent" { "-s" }
                                "Check" { "-C" }
                                "Force" { "-f" }
                            }
                            Write-Verbose -Message " Update Required"
                            $InstalledVersion = Get-PackageVersion $Dock.Dock_Attached $VersionFile
                            Write-Verbose -Message " Installed Version: $InstalledVersion"
                            
                            $script:InstalledFirmwareVersion = $InstalledVersion
                            if ($InstalledVersion -eq $PackageVersion) {
                                Write-Warning -Message " Exit Code 105, but Versions already match, skipping Update"
                                $script:UpdateRequired = $false
                            }
                            else {
                                $script:UpdateRequired = $true
                                if ( $Update ) {          
                                    $FirmwareArgList = "$Mode"
                                    if (($Dock.Dock_ProductName -eq "HP Thunderbolt Dock G4") -or ($Dock.Dock_ProductName -eq "HP USB-C Dock G5") -or ($Dock.Dock_ProductName -eq "HP USB-C Universal Dock G2")) {
                                        if ($stage) {
                                            $FirmwareArgList = "$Mode -stage"
                                        }
                                    }
                                    Write-Verbose -Message " Starting Dock Firmware Update"
                                    
                                    $HPFirmwareUpdate = Start-Process -FilePath "$OutFilePath\$SPNumber\HPFirmwareInstaller.exe" -ArgumentList "$FirmwareArgList" -PassThru -Wait -NoNewWindow
                                    $ExitInfo = $HPFIrmwareUpdateReturnValues | Where-Object { $_.Code -eq $HPFirmwareUpdate.ExitCode }
                                    if ($ExitInfo.Code -eq "0") {
                                        Write-Verbose -Message " Update Successful!"
                                    }
                                    else {
                                        Write-Error -Message " Update Failed"
                                        Write-Verbose -Message " Exit Code: $($ExitInfo.Code)"
                                        Write-Verbose -Message " $($ExitInfo.Message)"
                                    }
                                }
                            } # if ( $Update )
                        } # 105
                    }
                } # Not HP USB-C Dock G4
                # HP USB-C G5 Essential Dock Registry Items
                if ($Dock.Dock_ProductName -eq "HP USB-C G5 Essential Dock") {
                    $DockEssentialRegPath = "$DockRegPath\HP USB-C G5 Essential Dock"
                    if (!(Test-Path -path $DockEssentialRegPath)) {
                        Write-Verbose -Message " Creating $DockEssentialRegPath Key"
                        New-Item -Path $DockEssentialRegPath -Force | Out-Null
                    }
                    New-ItemProperty -Path $DockEssentialRegPath -Name 'AvailablePackageVersion' -Value $PackageVersion -PropertyType string -Force | Out-Null
                    New-ItemProperty -Path $DockEssentialRegPath -Name 'LastChecked' -Value $(Get-Date -Format "yyyy/MM/dd HH:mm:ss") -PropertyType string -Force | Out-Null
                    New-ItemProperty -Path $DockEssentialRegPath -Name 'InstalledPackageVersion' -Value $InstalledVersion -PropertyType string -Force | Out-Null
                    New-ItemProperty -Path $DockEssentialRegPath -Name 'ErrorCode' -Value $HPFirmwareTest.ExitCode -PropertyType dword -Force | Out-Null
                    New-ItemProperty -Path $DockEssentialRegPath -Name 'MACAddress' -Value $MACAddress -PropertyType string -Force | Out-Null
                    if ($HPFirmwareTest.ExitCode -eq "0") {
                        New-ItemProperty -Path $DockEssentialRegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                    }
                    elseif ($HPFirmwareTest.ExitCode -eq "105") {
                        if ($update) {
                            New-ItemProperty -Path $DockEssentialRegPath -Name 'LastUpdateRun' -Value $(Get-Date -Format "yyyy/MM/dd HH:mm:ss") -PropertyType string -Force | Out-Null
                            if ($ExitInfo.Code -eq "0") {
                                New-ItemProperty -Path $DockEssentialRegPath -Name 'ErrorCode' -Value $ExitInfo.Code -PropertyType dword -Force | Out-Null
                                New-ItemProperty -Path $DockEssentialRegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                                New-ItemProperty -Path $DockEssentialRegPath -Name 'InstalledPackageVersion' -Value $PackageVersion -PropertyType string -Force | Out-Null
                            }
                            else {
                                New-ItemProperty -Path $DockEssentialRegPath -Name 'ErrorCode' -Value $ExitInfo.Code -PropertyType dword -Force | Out-Null
                                New-ItemProperty -Path $DockEssentialRegPath -Name 'LastUpdateStatus' -Value "Fail" -PropertyType string -Force | Out-Null
                            }
                        }
                        else {
                            New-ItemProperty -Path $DockEssentialRegPath -Name 'LastUpdateStatus' -Value "UpdateRequired" -PropertyType string -Force | Out-Null

                        }
                    }

                } #HP USB-C G5 Essential Dock

                #HP E24d G4 FHD Docking Monitor
                if ($Dock.Dock_ProductName -eq "HP E24d G4 FHD Docking Monitor") {
                    [version]$Installed = $script:InstalledFirmwareVersion
                    [version]$Available = $script:SoftPaqVersion
                    if ($Available -gt $Installed) {
                        $script:UpdateRequired = $true
                    }
                } #HP E24d G4 FHD Docking Monitor

                # HP Thunderbolt Dock G2 Registry Items
                if ($Dock.Dock_ProductName -eq "HP Thunderbolt Dock G2") {
                    $DockTB2RegPath = "$DockRegPath\HP Thunderbolt Dock G2"
                    if (!(Test-Path -path $DockTB2RegPath)) {
                        Write-Verbose -Message " Creating $DockTB2RegPath Key"
                        New-Item -Path $DockTB2RegPath -Force | Out-Null
                    }
                    New-ItemProperty -Path $DockTB2RegPath -Name 'MACAddress' -Value $MACAddress -PropertyType string -Force | Out-Null
                    if ($HPFirmwareTest.ExitCode -eq "0") {
                        New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                    }
                    elseif ($HPFirmwareTest.ExitCode -eq "105") {
                        if ($update) {
                            New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateRun' -Value $(Get-Date -Format "yyyy/MM/dd HH:mm:ss") -PropertyType string -Force | Out-Null
                            if ($ExitInfo.Code -eq "0") {
                                New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                                #Run Check to update Current Registry Values
                                $HPFirmwareTest = Start-Process -FilePath "$OutFilePath\$SPNumber\$FirmwareInstallerName" -ArgumentList "-C" -PassThru -Wait -NoNewWindow
                            }
                            else {
                                New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateStatus' -Value "Fail" -PropertyType string -Force | Out-Null
                            }
                        }
                        else {
                            if ($script:UpdateRequired -eq $true) {
                                New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateStatus' -Value "UpdateRequired" -PropertyType string -Force | Out-Null
                            }
                            else {
                                New-ItemProperty -Path $DockTB2RegPath -Name 'LastUpdateStatus' -Value "Success" -PropertyType string -Force | Out-Null
                                New-ItemProperty -Path $DockTB2RegPath -Name 'ErrorCode' -Value 0 -PropertyType dword -Force | Out-Null
                            }

                        }
                    }
                }#HP Thunderbolt Dock G2
            } # if (Test-Path "$OutFilePath\$SPNumber\HPFirmwareInstaller.exe")
            if ($Transcript) {  
                $VerbosePreference = $PreviousVerbose
                $DebugPreference = $PreviousDebug
                Stop-Transcript 
            }
            $Return = [System.Collections.Generic.List[PSObject]]::new()
            $Return.Add([pscustomobject] @{
                    Dock              = $Dock.Dock_ProductName 
                    InstalledFirmware = $script:InstalledFirmwareVersion
                    SoftpaqFirmware   = $script:SoftPaqVersion
                    UpdateRequired    = $script:UpdateRequired
                    SoftpaqNumber     = $SPNumber
                })
            if (!($Update)) { 
                Return $Return 
            }
            else {
                Write-Output "$($ExitInfo.Message)"
            }   
        }
        finally {
            Remove-Item -LiteralPath $OutFilePath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

