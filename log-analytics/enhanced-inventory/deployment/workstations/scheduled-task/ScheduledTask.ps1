<#
.SYNOPSIS
    Installs the Enhanced Inventory daily scheduled task (Workstations).
.DESCRIPTION
    Must run as SYSTEM; under any other account it does nothing. Saves the inventory
    script and an uninstaller under %ProgramFiles%, where only administrators can write,
    registers a daily SYSTEM task, starts it once and adds an Add/Remove Programs entry.
    A task from an older version is replaced, but only after the new one is registered.
    Run it in 64-bit PowerShell.

    The EnhancedInventory module comes from one zip file (New-ModulePackage.ps1 makes it)
    on an HTTPS server that devices can read without signing in. It is used only when it
    has the SHA-256 value configured below. A new module version therefore needs a new
    address and value here, and this script must be deployed again.

    The installer and the saved script stop when a file or folder in the install folder
    is a junction or symbolic link or has an unexpected owner.

    Logs: %APPDATA%\<company name>\EnhancedInventory of the account that runs it (SYSTEM),
    install_*.log and inventoryrun_*.log, one file per run.
#>
#region CONFIGURATION - set every value before you deploy the script
$CompanyName = "YourCompany"                  # folder, registry and publisher name; same value in every script
$AzureFunctionURL = "https://your-function-app.azurewebsites.net/api/EndpointLogCollector"
# Address and SHA-256 value of the module package, as shown by New-ModulePackage.ps1
$ModulePackageUrl = "https://yourstorageaccount.blob.core.windows.net/packages/EnhancedInventory-<version>.zip"
$ModulePackageSha256 = "0000000000000000000000000000000000000000000000000000000000000000"
$appVersion = "1.3.0.0"                       # raise it with every change here (also a new module package): devices then install again
$urlInfo = "https://support.example.com"      # support link shown in Add/Remove Programs
$iconURL = ""                                 # optional: HTTPS address of an .ico for Add/Remove Programs; empty = no icon
# $true lets the agent install vendor modules from the PowerShell Gallery (Dell BIOS settings, HP docks) and
# download HP's dock firmware package on every run, to read versions. $false: nothing is installed or downloaded.
$AllowVendorDownloads = $false
#endregion CONFIGURATION

# Fixed names. The Cleanup remediation looks for these: change them in both places or not at all.
$schtaskDescription = "Send device inventory to Log Analytics in Azure."
$schtaskName = "AzureDeviceInventory"
$scriptSaveChildPath = "$CompanyName\Enhanced Inventory"     # under the 64-bit Program Files folder
$scriptSavePathName = "AzureDeviceInventory.ps1"
$RegMarker = "HKLM:\SOFTWARE\$CompanyName\EnhancedInventory"

# Add/Remove Programs entry
$iconLocation = "$env:SystemRoot\System32\$CompanyName.ico"
$productCode = "43cf8454-8476-4f43-92c4-21bed3752e60"
$productName = "$CompanyName Device Inventory"
$publisher = $CompanyName

function Get-UnconfiguredSetting {
	# Returns the names of the settings that are empty or still hold a placeholder.
	param ([Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Setting)
	# Kept as a pattern on purpose: a find-and-replace of the placeholders must not change this check.
	$placeholderPattern = 'your-?(company|storageaccount|function-app)|[<>]|^0{64}$|0{8}-(0{4}-){3}0{11}'
	foreach ($name in $Setting.Keys) {
		if ([string]::IsNullOrWhiteSpace($Setting[$name]) -or $Setting[$name] -match $placeholderPattern) { $name }
	}
}

function Expand-PayloadToken {
	# Writes the configuration values into a payload. Every token sits between single
	# quotes in the payload, so a single quote in a value is doubled.
	param (
		[Parameter(Mandatory = $true)] [string] $Text,
		[Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Token
	)
	foreach ($name in $Token.Keys) { $Text = $Text.Replace($name, ([string]$Token[$name]).Replace("'", "''")) }
	return $Text
}

$unconfigured = @(Get-UnconfiguredSetting -Setting ([ordered]@{
			CompanyName         = $CompanyName
			AzureFunctionURL    = $AzureFunctionURL
			ModulePackageUrl    = $ModulePackageUrl
			ModulePackageSha256 = $ModulePackageSha256
		}))
if ($unconfigured.Count -gt 0) {
	throw "Enhanced Inventory installer is not configured; nothing was changed. Set in the CONFIGURATION block: $($unconfigured -join ', ')."
}

if ($ModulePackageUrl -notmatch "^https://[^/?#\s]+/\S+$" -or $ModulePackageSha256 -notmatch "^[0-9a-fA-F]{64}$") {
	throw "ModulePackageUrl must start with https:// and ModulePackageSha256 must be 64 hexadecimal characters; nothing was changed."
}

# Values written into the payloads below when they are saved to disk.
$payloadTokens = [ordered]@{
	"__COMPANYNAME__"   = $CompanyName
	"__FUNCTIONURL__"   = $AzureFunctionURL
	"__PACKAGEURL__"    = $ModulePackageUrl
	"__PACKAGESHA256__" = $ModulePackageSha256
	"__TASKNAME__"      = $schtaskName
	"__PRODUCTCODE__"   = $productCode
	"__REGMARKER__"     = $RegMarker
	"__VENDORDOWNLOADS__" = $AllowVendorDownloads
}

# Functions used by this installer and by the saved inventory script.
$SharedFunctions = {
	function Get-LinkSafeAttribute {
		# Attributes of a file or folder itself, not of the target when it is a junction or symbolic
		# link. Returns nothing when it does not exist.
		param ([Parameter(Mandatory = $true)] [string] $Path)
		try { return [System.IO.File]::GetAttributes($Path) }
		catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { return }
	}

	function Assert-ProtectedPath {
		# Everything loaded from here runs as SYSTEM. Stops when a folder from $Root down to $Path, or
		# anything below $Path, is a junction or symbolic link, or has an owner other than SYSTEM,
		# Administrators or TrustedInstaller. Parts that do not exist yet are fine.
		param (
			[Parameter(Mandatory = $true)] [string] $Root,
			[Parameter(Mandatory = $true)] [string] $Path
		)
		$trustedOwners = @(
			"S-1-5-18",
			"S-1-5-32-544",
			"S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
		)
		$rootPath = [System.IO.Path]::GetFullPath($Root).TrimEnd("\")
		$fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd("\")
		if (-not "$fullPath\".StartsWith("$rootPath\", [System.StringComparison]::OrdinalIgnoreCase)) {
			throw "'$fullPath' is not inside '$rootPath'."
		}

		$pending = New-Object -TypeName "System.Collections.Generic.Queue[string]"
		$current = $rootPath
		$pending.Enqueue($current)
		foreach ($name in $fullPath.Substring($rootPath.Length).Split("\")) {
			if ($name) { $current = "$current\$name"; $pending.Enqueue($current) }
		}

		while ($pending.Count -gt 0) {
			$item = $pending.Dequeue()
			$attribute = Get-LinkSafeAttribute -Path $item
			if ($null -eq $attribute) { continue }
			if ($attribute -band [System.IO.FileAttributes]::ReparsePoint) {
				throw "'$item' is a junction or symbolic link. Nothing is run from it; remove it and run this again."
			}
			$owner = (Get-Acl -LiteralPath $item -ErrorAction Stop).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
			if ($trustedOwners -notcontains $owner) {
				throw "'$item' is owned by $owner, not by SYSTEM, Administrators or TrustedInstaller. Nothing is run from it; check it, then correct the owner or remove it."
			}
			if (($attribute -band [System.IO.FileAttributes]::Directory) -and "$item\".StartsWith("$fullPath\", [System.StringComparison]::OrdinalIgnoreCase)) {
				foreach ($child in [System.IO.Directory]::GetFileSystemEntries($item)) { $pending.Enqueue($child) }
			}
		}
	}

	function New-PrivateFolder {
		# New folder with a random name. It inherits the permissions of Program Files: only
		# administrators can write to it.
		param ([Parameter(Mandatory = $true)] [string] $Parent)
		$path = Join-Path -Path $Parent -ChildPath "new-$([guid]::NewGuid().ToString('N'))"
		New-Item -Path $path -ItemType Directory -Force -ErrorAction Stop | Out-Null
		return $path
	}

	function Get-InstalledModule {
		# Folder of the installed module package with this hash; nothing when it is not installed.
		param (
			[Parameter(Mandatory = $true)] [string] $ModuleRoot,
			[Parameter(Mandatory = $true)] [string] $Sha256
		)
		foreach ($folder in @(Get-ChildItem -LiteralPath $ModuleRoot -Directory -ErrorAction SilentlyContinue)) {
			$record = Join-Path -Path $folder.FullName -ChildPath "package.sha256"
			$manifest = Join-Path -Path $folder.FullName -ChildPath "EnhancedInventory.psd1"
			if ($folder.Name -notlike "new-*" -and [System.IO.File]::Exists($record) -and [System.IO.File]::Exists($manifest) -and
				[System.IO.File]::ReadAllText($record).Trim() -eq $Sha256) { return $folder.FullName }
		}
	}

	function Expand-ModulePackage {
		# Extracts the zip file. Checks every entry before the first file is written.
		param (
			[Parameter(Mandatory = $true)] [string] $PackageFile,
			[Parameter(Mandatory = $true)] [string] $Destination
		)
		Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
		$separator = [string][System.IO.Path]::DirectorySeparatorChar
		$root = [System.IO.Path]::GetFullPath($Destination).TrimEnd($separator) + $separator
		New-Item -Path $root -ItemType Directory -Force -ErrorAction Stop | Out-Null
		$zip = [System.IO.Compression.ZipFile]::OpenRead($PackageFile)
		try {
			$targets = foreach ($entry in $zip.Entries) {
				$name = $entry.FullName.Replace("\", "/")
				$target = [System.IO.Path]::GetFullPath((Join-Path -Path $root -ChildPath $name.TrimStart("/").Replace("/", $separator).Replace(":", "_")))
				if ($name -match "^/|:" -or $name.Split("/") -contains ".." -or -not $target.StartsWith($root, [System.StringComparison]::Ordinal)) {
					throw "The module package contains the path '$($entry.FullName)', which is not allowed. Nothing was extracted."
				}
				@{ Entry = $entry; Path = $target; IsFolder = $name.EndsWith("/") }
			}
			foreach ($item in $targets) {
				$folder = if ($item.IsFolder) { $item.Path } else { [System.IO.Path]::GetDirectoryName($item.Path) }
				[System.IO.Directory]::CreateDirectory($folder) | Out-Null
				if (-not $item.IsFolder) { [System.IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $item.Path, $false) }
			}
		}
		finally { $zip.Dispose() }
	}

	function Install-ModulePackage {
		# Returns the folder of the module package with this hash. Downloads it only when it is not
		# installed yet. The hash is checked before anything is extracted, and the folder gets its
		# final name <version>-<start of the hash> only after every check has passed.
		param (
			[Parameter(Mandatory = $true)] [string] $Url,
			[Parameter(Mandatory = $true)] [string] $Sha256,
			[Parameter(Mandatory = $true)] [string] $ModuleRoot
		)
		if ($Url -notmatch "^https://[^/?#\s]+/\S+$") { throw "The module package address must start with https://." }
		if ($Sha256 -notmatch "^[0-9a-fA-F]{64}$") { throw "The SHA-256 value of the module package must be 64 hexadecimal characters." }

		$installed = Get-InstalledModule -ModuleRoot $ModuleRoot -Sha256 $Sha256
		if ($installed) { return $installed }

		# Shown in messages without the part after "?": it can hold an access token.
		$displayUrl = ($Url -split "[?#]")[0] -replace "//[^/@]*@", "//"
		$workFolder = New-PrivateFolder -Parent $ModuleRoot
		try {
			$packageFile = Join-Path -Path $workFolder -ChildPath "package.zip"
			$ProgressPreference = "SilentlyContinue"
			try { Invoke-WebRequest -Uri $Url -OutFile $packageFile -UseBasicParsing -ErrorAction Stop }
			catch { throw "The module package could not be downloaded from ${displayUrl}: $($_.Exception.Message.Replace($Url, $displayUrl))" }

			$actual = (Get-FileHash -LiteralPath $packageFile -Algorithm SHA256 -ErrorAction Stop).Hash
			if ($actual -ne $Sha256) {
				throw "The module package from $displayUrl does not have the configured SHA-256 value. Expected $Sha256, got $actual. Nothing was extracted or run."
			}

			$content = Join-Path -Path $workFolder -ChildPath "content"
			Expand-ModulePackage -PackageFile $packageFile -Destination $content
			$manifest = Join-Path -Path $content -ChildPath "EnhancedInventory.psd1"
			if (-not [System.IO.File]::Exists($manifest)) { throw "EnhancedInventory.psd1 is not at the top level of the module package." }
			$version = [string](Import-PowerShellDataFile -LiteralPath $manifest -ErrorAction Stop).ModuleVersion
			if ($version -notmatch "^\d+(\.\d+){1,3}$") { throw "The module package has no valid version number." }
			[System.IO.File]::WriteAllText((Join-Path -Path $content -ChildPath "package.sha256"), $Sha256)

			# A folder with this name that was not accepted above is incomplete.
			$target = Join-Path -Path $ModuleRoot -ChildPath "$version-$($Sha256.Substring(0, 12).ToLowerInvariant())"
			if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop }
			for ($try = 1; $true; $try++) {
				# A virus scanner can hold the new files for a moment.
				try { [System.IO.Directory]::Move($content, $target); break }
				catch { if ($try -ge 5) { throw }; Start-Sleep -Seconds 2 }
			}
			return $target
		}
		finally { Remove-Item -LiteralPath $workFolder -Recurse -Force -ErrorAction SilentlyContinue }
	}

	function Remove-OldModule {
		# Removes every other version and leftovers of interrupted downloads, as far as possible.
		param (
			[Parameter(Mandatory = $true)] [string] $ModuleRoot,
			[Parameter(Mandatory = $true)] [string] $Keep
		)
		Get-ChildItem -LiteralPath $ModuleRoot -Force -ErrorAction SilentlyContinue |
			Where-Object { $_.Name -ne (Split-Path -Path $Keep -Leaf) } |
			Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
	}

	function Remove-OldLogFile {
		# Keeps the newest $MaxFiles logs of one kind and none older than $MaxDays. Files in use are skipped.
		param (
			[Parameter(Mandatory = $true)] [string] $LogFolder,
			[Parameter(Mandatory = $true)] [string] $Prefix,
			[int] $MaxFiles = 30,
			[int] $MaxDays = 30
		)
		$oldest = (Get-Date).AddDays(-$MaxDays)
		$logFiles = @(Get-ChildItem -LiteralPath $LogFolder -File -ErrorAction SilentlyContinue |
				Where-Object { $_.Name -match "^$([regex]::Escape($Prefix))_\d{8}_\d{6}_\d+\.log$" } |
				Sort-Object -Property LastWriteTime -Descending)
		for ($i = 0; $i -lt $logFiles.Count; $i++) {
			if ($i -ge $MaxFiles -or $logFiles[$i].LastWriteTime -lt $oldest) {
				try { [System.IO.File]::Delete($logFiles[$i].FullName) } catch { Write-Verbose -Message "Log file in use: $($logFiles[$i].Name)" }
			}
		}
	}

	function Start-InventoryTranscript {
		# One transcript per run: <prefix>_<yyyyMMdd_HHmmss>_<process ID>.log. Returns its path, or
		# nothing when there is no transcript. Never fails the run.
		param (
			[string] $LogFolder,
			[Parameter(Mandatory = $true)] [string] $Prefix
		)
		try {
			if ([string]::IsNullOrWhiteSpace($LogFolder)) { return }
			if (-not (Test-Path -LiteralPath $LogFolder)) { New-Item -ItemType Directory -Path $LogFolder -Force -ErrorAction Stop | Out-Null }
			Remove-OldLogFile -LogFolder $LogFolder -Prefix $Prefix -MaxFiles 29    # plus the new one
			$timeStamp = (Get-Date).ToString("yyyyMMdd_HHmmss", [System.Globalization.CultureInfo]::InvariantCulture)
			$logFile = Join-Path -Path $LogFolder -ChildPath "${Prefix}_${timeStamp}_${PID}.log"
			Start-Transcript -LiteralPath $logFile -Force -ErrorAction Stop | Out-Null
			return $logFile
		}
		catch { Write-Warning -Message "No log file for this run: $($_.Exception.Message)" }
	}

	function Stop-InventoryTranscript {
		# Windows writes the command line of the process into a transcript. An address in it can
		# hold an access token after the "?", so that part is removed.
		param ([string] $LogFile)
		if ([string]::IsNullOrWhiteSpace($LogFile)) { return }
		try {
			Stop-Transcript | Out-Null
			$text = [System.IO.File]::ReadAllText($LogFile)
			$clean = $text -replace "(https?://[^\s'""?]+)\?[^\s'""]+", '$1?[removed]'
			if ($clean -cne $text) { [System.IO.File]::WriteAllText($LogFile, $clean, (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $true)) }
		}
		catch { Write-Verbose -Message "Log file not closed: $($_.Exception.Message)" }
	}
}

# This is the payload saved to disk and executed by the scheduled task each day.
# $SharedFunctions is written in front of it.
# The __NAME__ values are replaced from the configuration block at install time.
$EnhancedInventory = {
	$ErrorActionPreference = 'Stop'

	$CompanyName = '__COMPANYNAME__'
	$AzureFunctionURL = '__FUNCTIONURL__'
	# The 64-bit Program Files folder, also in a 32-bit process.
	$ProgramFilesPath = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
	$CompanyPath = Join-Path -Path $ProgramFilesPath -ChildPath $CompanyName
	$InventoryRoot = Join-Path -Path $CompanyPath -ChildPath "Enhanced Inventory"
	$ModuleRoot = Join-Path -Path $InventoryRoot -ChildPath "Module"
	$AppDataPath = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath("ApplicationData", "DoNotVerify") }
	$LogFolder = if ($AppDataPath) { Join-Path -Path $AppDataPath -ChildPath "$CompanyName\EnhancedInventory" }
	$RegPath = "HKLM:\SOFTWARE\$CompanyName\EnhancedInventory"
	$RegName = 'LastSuccess'

	$LogFile = Start-InventoryTranscript -LogFolder $LogFolder -Prefix "inventoryrun"
	try {
		[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

		# Check the folders before anything is written to them, and everything in them again
		# before the module is loaded.
		Assert-ProtectedPath -Root $CompanyPath -Path $InventoryRoot
		$ModulePath = Install-ModulePackage -Url '__PACKAGEURL__' -Sha256 '__PACKAGESHA256__' -ModuleRoot $ModuleRoot
		Assert-ProtectedPath -Root $CompanyPath -Path $InventoryRoot
		Import-Module -Name (Join-Path -Path $ModulePath -ChildPath "EnhancedInventory.psd1") -Force
		Remove-OldModule -ModuleRoot $ModuleRoot -Keep $ModulePath
		Write-Output "Module: $(Split-Path -Path $ModulePath -Leaf)"

		$result = (Start-EnhancedInventory -Uri $AzureFunctionURL -CollectAll -CustomLogs "Workstations" -AllowVendorDownloads:('__VENDORDOWNLOADS__' -eq 'True') | Out-String).Trim()
		Write-Output $result

		# Record a success marker (and skip it on failure so problems stay visible).
		if (-not [string]::IsNullOrWhiteSpace($result) -and $result -notmatch 'FAIL') {
			if (-not (Test-Path -Path $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
			Set-ItemProperty -Path $RegPath -Name $RegName -Value ((Get-Date).ToString('o'))
		}
	}
	catch {
		Write-Output "Enhanced Inventory run failed: $($_.Exception.Message)"
	}
	finally {
		Stop-InventoryTranscript -LogFile $LogFile
	}
}

# Uninstaller payload. Written to disk during install and referenced by the
# Add/Remove Programs UninstallString. Placeholders are replaced at install time
# so the values always match this deployment.
$UninstallScript = {
	$ErrorActionPreference = 'SilentlyContinue'
	$CompanyName = '__COMPANYNAME__'
	$TaskName    = '__TASKNAME__'
	$ProductCode = '__PRODUCTCODE__'
	$RegMarker   = '__REGMARKER__'
	$ProgramFilesPath = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
	# The task logs in the SYSTEM profile; the module may also have been run by this account.
	$AppDataPaths = @("$env:SystemRoot\System32\config\systemprofile\AppData\Roaming", $env:APPDATA) | Where-Object { $_ }

	function Get-LinkSafeAttribute {
		# Attributes of a file or folder itself, not of the target when it is a junction or symbolic
		# link. Returns nothing when it does not exist.
		param ([Parameter(Mandatory = $true)] [string] $Path)
		try { return [System.IO.File]::GetAttributes($Path) }
		catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { return }
	}

	function Resolve-InventoryPath {
		# Returns <base>\<company>\<child>. Stops when the company name is empty or not a plain folder
		# name, and when a folder above the last one is a junction or symbolic link.
		param (
			[Parameter(Mandatory = $true)] [string] $BasePath,
			[Parameter(Mandatory = $true)] [string] $CompanyName,
			[Parameter(Mandatory = $true)] [string] $ChildPath
		)
		if ($CompanyName -match '[\\/:*?"<>|]' -or $CompanyName.Trim(' .') -eq '') { throw "'$CompanyName' is not a valid folder name." }
		$current = $BasePath.TrimEnd('\')
		$names = @($CompanyName) + $ChildPath.Split('\')
		for ($i = 0; $i -lt $names.Count; $i++) {
			$current = "$current\$($names[$i])"
			if ($i -lt $names.Count - 1 -and ((Get-LinkSafeAttribute -Path $current) -band [System.IO.FileAttributes]::ReparsePoint)) {
				throw "'$current' is a junction or symbolic link; nothing behind it was removed."
			}
		}
		return $current
	}

	function Remove-LinkSafeItem {
		# Deletes a file, or a folder with its contents. A junction or symbolic link is deleted
		# itself; what it points to is not touched.
		param ([Parameter(Mandatory = $true)] [string] $Path)
		$attribute = Get-LinkSafeAttribute -Path $Path
		if ($null -eq $attribute) { return }
		$isFolder = [bool]($attribute -band [System.IO.FileAttributes]::Directory)
		if ($isFolder -and -not ($attribute -band [System.IO.FileAttributes]::ReparsePoint)) {
			foreach ($child in [System.IO.Directory]::GetFileSystemEntries($Path)) {
				# One file in use must not keep the others; deleting the folder below then fails.
				try { Remove-LinkSafeItem -Path $child } catch { Write-Verbose -Message "Not removed: $child" }
			}
		}
		if ($attribute -band [System.IO.FileAttributes]::ReadOnly) {
			[System.IO.File]::SetAttributes($Path, ($attribute -band -bnot [System.IO.FileAttributes]::ReadOnly))
		}
		if ($isFolder) { [System.IO.Directory]::Delete($Path, $false) } else { [System.IO.File]::Delete($Path) }
	}

	function Remove-EmptyFolder {
		# Deletes a folder only when it is a real folder (not a link) and empty.
		param ([Parameter(Mandatory = $true)] [string] $Path)
		try {
			$attribute = Get-LinkSafeAttribute -Path $Path
			if ($null -eq $attribute -or ($attribute -band [System.IO.FileAttributes]::ReparsePoint)) { return }
			if (@([System.IO.Directory]::GetFileSystemEntries($Path)).Count -eq 0) { [System.IO.Directory]::Delete($Path, $false) }
		}
		catch { Write-Verbose -Message "Not removed: $Path" }
	}

	# Stop and remove the scheduled task.
	try { Stop-ScheduledTask -TaskName $TaskName } catch {}
	try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false } catch {}

	# Remove the success marker.
	if (Test-Path -Path $RegMarker) { Remove-Item -Path $RegMarker -Recurse -Force }

	# Remove the Add/Remove Programs entry.
	$arp = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode"
	if (Test-Path -Path $arp) { Remove-Item -Path $arp -Recurse -Force }

	# Remove the logs and everything older versions saved under %ProgramData%. Never follows links.
	$folders = @(
		foreach ($path in $AppDataPaths) { @{ BasePath = $path; ChildPath = 'EnhancedInventory' } }
		@{ BasePath = $env:ProgramData; ChildPath = 'Powershell\Scripts\Enhanced Inventory v2' }
		@{ BasePath = $env:ProgramData; ChildPath = 'EnhancedInventory\logs' }
		# The module and scripts (this folder) last. The running .ps1 is read into memory
		# and not locked, so its own directory can be removed.
		@{ BasePath = $ProgramFilesPath; ChildPath = 'Enhanced Inventory' }
	)
	foreach ($folder in $folders) {
		try { Remove-LinkSafeItem -Path (Resolve-InventoryPath @folder -CompanyName $CompanyName) } catch {}
	}
	foreach ($path in @($env:TEMP, "$env:windir\Temp")) {
		try { [System.IO.File]::Delete("$path\AzureDeviceInventoryLoggingScheduledTask.log") } catch {}
	}

	# Company folders that are now empty. An empty name would point at the folder above.
	if ($CompanyName.Trim(' .')) {
		foreach ($path in $AppDataPaths) { Remove-EmptyFolder -Path "$path\$CompanyName" }
		Remove-EmptyFolder -Path "$env:ProgramData\$CompanyName\EnhancedInventory"
		Remove-EmptyFolder -Path "$ProgramFilesPath\$CompanyName"
	}
}

# Check if running as SYSTEM
function Test-RunningAsSystem {
	[CmdletBinding()]
	param()
	process { return [bool]($(whoami -user) -match "S-1-5-18") }
}

. $SharedFunctions

#region Scheduled Task
if (Test-RunningAsSystem) {
	$AppDataPath = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath("ApplicationData", "DoNotVerify") }
	$logFolder = if ($AppDataPath) { Join-Path -Path $AppDataPath -ChildPath "$CompanyName\EnhancedInventory" }
	$logFile = Start-InventoryTranscript -LogFolder $logFolder -Prefix "install"
	try {
		Write-Output "Running as System --> creating scheduled task which will run daily at noon"

		###########################################################################################
		# Save the inventory payload to the client
		###########################################################################################
		# The 64-bit Program Files folder, also in a 32-bit process.
		$ProgramFilesPath = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
		$scriptSavePath = $(Join-Path -Path $ProgramFilesPath -ChildPath $scriptSaveChildPath)
		Assert-ProtectedPath -Root (Join-Path -Path $ProgramFilesPath -ChildPath $CompanyName) -Path $scriptSavePath
		if (-not (Test-Path $scriptSavePath)) { New-Item -ItemType Directory -Path $scriptSavePath -Force -ErrorAction Stop | Out-Null }

		$scriptPath = $(Join-Path -Path $scriptSavePath -ChildPath $scriptSavePathName)
		$inventoryBody = Expand-PayloadToken -Text ($SharedFunctions.ToString() + $EnhancedInventory.ToString()) -Token $payloadTokens
		Set-Content -Path $scriptPath -Value $inventoryBody -Force -ErrorAction Stop

		# Write the uninstaller referenced by the ARP UninstallString, with this
		# deployment's task name, product code and registry marker baked in.
		$uninstallBody = Expand-PayloadToken -Text $UninstallScript.ToString() -Token $payloadTokens
		Set-Content -Path $(Join-Path -Path $scriptSavePath -ChildPath "EI-Uninstall.ps1") -Value $uninstallBody -Force -ErrorAction Stop

		###########################################################################################
		# Register the scheduled task (SYSTEM, daily). No VBS shim needed: a SYSTEM task runs in
		# session 0 with no visible window, so PowerShell is launched directly (hidden) - this also
		# avoids the 8.3 ShortPath dependency that breaks when 8dot3 name creation is disabled.
		###########################################################################################
		$psPath = Join-Path -Path $env:SystemRoot -ChildPath "System32\WindowsPowerShell\v1.0\powershell.exe"
		$action = New-ScheduledTaskAction -Execute $psPath -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`""
		$trigger = New-ScheduledTaskTrigger -Daily -At 12pm -RandomDelay (New-TimeSpan -Minutes 30)
		$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
		$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
			-StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew

		Register-ScheduledTask -TaskName $schtaskName -Trigger $trigger -Action $action -Principal $principal -Settings $settings -Description $schtaskDescription -Force -ErrorAction Stop | Out-Null

		# Only now remove other tasks that run the inventory script, such as one from an older version
		# with another name or folder. -Force above has already replaced a task with the same name in the
		# root folder. When anything before this point fails, the old task is still there and keeps running.
		$oldTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
				-not ($_.TaskName -eq $schtaskName -and $_.TaskPath -eq "\") -and
				($_.TaskName -eq $schtaskName -or
				($_.Actions | Where-Object { $_.Execute -match "AzureDeviceInventory" -or $_.Arguments -match "AzureDeviceInventory" }))
			})
		foreach ($oldTask in $oldTasks) {
			Stop-ScheduledTask -TaskName $oldTask.TaskName -TaskPath $oldTask.TaskPath -ErrorAction SilentlyContinue
			Unregister-ScheduledTask -TaskName $oldTask.TaskName -TaskPath $oldTask.TaskPath -Confirm:$false -ErrorAction Stop
		}

		Start-ScheduledTask -TaskName $schtaskName | Out-Null
		#endregion Scheduled Task

		#region Tagging Uninstall Path for Revision Tracking
		$parentKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"
		$uninstallPath = Join-Path -Path $parentKey -ChildPath $productCode

		if ($iconURL -and !(Test-Path -Path $iconLocation)) {
			try { Start-BitsTransfer -Source $iconURL -Destination $iconLocation } catch { Write-Output "Icon not downloaded: $($_.Exception.Message)" }
		}
		if (!(Test-Path -Path "$parentKey\$productCode")) { New-Item -Path $parentKey -Name $productCode -Force | Out-Null }

		if ($iconURL) { New-ItemProperty -Path $uninstallPath -Name DisplayIcon -PropertyType String -Value "$iconLocation" -Force | Out-Null }
		New-ItemProperty -Path $uninstallPath -Name DisplayName -PropertyType String -Value "$productName" -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name DisplayVersion -PropertyType String -Value $appVersion -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name EstimatedSize -PropertyType DWORD -Value ([int]((Get-ChildItem -Path $scriptSavePath -Recurse | Measure-Object -Property length -Sum).sum / 1KB)) -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name InstallDate -PropertyType String -Value (Get-Date -Format "yyyyMMdd") -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name InstallLocation -PropertyType String -Value $scriptSavePath -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name InstallSource -PropertyType String -Value $PSScriptRoot -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name Language -PropertyType DWORD -Value 1033 -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name Publisher -PropertyType String -Value "$publisher" -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name UninstallString -PropertyType String -Value "powershell.exe -noprofile -executionpolicy bypass -file `"$scriptSavePath\EI-Uninstall.ps1`"" -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name URLInfoAbout -PropertyType String -Value "$urlInfo" -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name VersionMajor -PropertyType DWORD -Value ([version]$appVersion).Major -Force | Out-Null
		New-ItemProperty -Path $uninstallPath -Name VersionMinor -PropertyType DWORD -Value ([version]$appVersion).Minor -Force | Out-Null
		#endregion Tagging Uninstall Path for Revision Tracking
	}
	catch {
		Write-Output "Installation failed: $($_.Exception.Message)"
		throw
	}
	finally { Stop-InventoryTranscript -LogFile $logFile }
}
#Exit 0

