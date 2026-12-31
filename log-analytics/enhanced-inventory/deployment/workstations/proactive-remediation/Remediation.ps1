<#
.SYNOPSIS
    Remediation - Enhanced Inventory (Endpoints) Proactive Remediation.
.DESCRIPTION
    Installs the EnhancedInventory PowerShell module package when it is not installed
    yet, then collects and uploads device inventory via the EndpointLogCollector
    function. On success, records the timestamp the
    detection script reads. Returns exit 0 only when the upload succeeded so
    Intune reports accurate remediation status. Run in SYSTEM context.

    The EnhancedInventory module comes from one zip file (New-ModulePackage.ps1 makes it)
    on an HTTPS server that devices can read without signing in. It is used only when it
    has the SHA-256 value configured below. A new module version therefore needs a new
    address and value here, and this script must be deployed again.

    The module is kept under %ProgramFiles%, where only administrators can write. The run
    stops before the module is loaded when a file or folder there is a junction or
    symbolic link or has an unexpected owner.
#>
#region CONFIGURATION - set every value before you upload the script
$CompanyName      = "YourCompany"              # folder and registry name; must be the same as in Detection.ps1
$AzureFunctionURL = "https://your-function-app.azurewebsites.net/api/EndpointLogCollector"
# Address and SHA-256 value of the module package, as shown by New-ModulePackage.ps1
$ModulePackageUrl    = "https://yourstorageaccount.blob.core.windows.net/packages/EnhancedInventory-<version>.zip"
$ModulePackageSha256 = "0000000000000000000000000000000000000000000000000000000000000000"
# $true lets the agent install vendor modules from the PowerShell Gallery (Dell BIOS settings, HP docks) and
# download HP's dock firmware package on every run, to read versions. $false: nothing is installed or downloaded.
$AllowVendorDownloads = $false
#endregion CONFIGURATION

function Get-UnconfiguredSetting {
	# Returns the names of the settings that are empty or still hold a placeholder.
	param ([Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Setting)
	# Kept as a pattern on purpose: a find-and-replace of the placeholders must not change this check.
	$placeholderPattern = 'your-?(company|storageaccount|function-app)|[<>]|^0{64}$|0{8}-(0{4}-){3}0{11}'
	foreach ($name in $Setting.Keys) {
		if ([string]::IsNullOrWhiteSpace($Setting[$name]) -or $Setting[$name] -match $placeholderPattern) { $name }
	}
}

$unconfigured = @(Get-UnconfiguredSetting -Setting ([ordered]@{
			CompanyName         = $CompanyName
			AzureFunctionURL    = $AzureFunctionURL
			ModulePackageUrl    = $ModulePackageUrl
			ModulePackageSha256 = $ModulePackageSha256
		}))
if ($unconfigured.Count -gt 0) {
	Write-Output "Enhanced Inventory remediation is not configured; nothing was changed. Set in the CONFIGURATION block: $($unconfigured -join ', ')."
	exit 1
}

if ($ModulePackageUrl -notmatch "^https://[^/?#\s]+/\S+$" -or $ModulePackageSha256 -notmatch "^[0-9a-fA-F]{64}$") {
	Write-Output "ModulePackageUrl must start with https:// and ModulePackageSha256 must be 64 hexadecimal characters; nothing was changed."
	exit 1
}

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

# Enable TLS 1.2 support
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# The 64-bit Program Files folder, also in a 32-bit process.
$ProgramFilesPath = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$CompanyPath = Join-Path -Path $ProgramFilesPath -ChildPath $CompanyName
$InventoryRoot = Join-Path -Path $CompanyPath -ChildPath "Enhanced Inventory"
$ModuleRoot = Join-Path -Path $InventoryRoot -ChildPath "Module"

$RegPath = "HKLM:\SOFTWARE\$CompanyName\EnhancedInventory"
$RegName = 'LastSuccess'

$ErrorActionPreference = 'Stop'
try {
	# Check the folders before anything is written to them, and everything in them again
	# before the module is loaded.
	Assert-ProtectedPath -Root $CompanyPath -Path $InventoryRoot
	$ModulePath = Install-ModulePackage -Url $ModulePackageUrl -Sha256 $ModulePackageSha256 -ModuleRoot $ModuleRoot
	Assert-ProtectedPath -Root $CompanyPath -Path $InventoryRoot
	Import-Module -Name (Join-Path -Path $ModulePath -ChildPath "EnhancedInventory.psd1") -Force
	Remove-OldModule -ModuleRoot $ModuleRoot -Keep $ModulePath

	# Collect and upload. Start-EnhancedInventory returns the function's per-log
	# response string (e.g. "... OK: _DeviceInventory 204:... OK: _AppInventory ...").
	$result = (Start-EnhancedInventory -Uri $AzureFunctionURL -CollectAll -CustomLogs "Workstations" -AllowVendorDownloads:("$AllowVendorDownloads" -eq "True") | Out-String).Trim()
	Write-Output $result

	if ([string]::IsNullOrWhiteSpace($result)) {
		# No data sent (e.g. device still within its post-join provisioning window).
		# Not a failure - leave the marker unset so it retries next cycle.
		Write-Output "No inventory sent (skipped this cycle)."
		exit 0
	}

	if ($result -match 'FAIL') {
		Write-Output "Inventory upload reported one or more failures."
		exit 1
	}

	# Success - record the timestamp the detection script checks.
	if (-not (Test-Path -Path $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
	Set-ItemProperty -Path $RegPath -Name $RegName -Value ((Get-Date).ToString('o'))
	Write-Output "Inventory uploaded successfully."
	exit 0
}
catch {
	Write-Output "Enhanced Inventory remediation failed: $($_.Exception.Message)"
	exit 1
}

