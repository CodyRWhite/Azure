<#
.SYNOPSIS
    Remediation - Enhanced Inventory CLEANUP Proactive Remediation.
.DESCRIPTION
    Performs a clean wipe of every scheduled-task-version Enhanced Inventory
    artifact (any version / variant / layout):
      1. Stops and unregisters the AzureDeviceInventory scheduled task (and any
         task whose action references the inventory script).
      2. Removes the Enhanced Inventory folder under %ProgramFiles%\<company name>, the log
         folder %APPDATA%\<company name>\EnhancedInventory of the account that runs this
         script, and the folders of older versions under %ProgramData%\<company name>.
         As SYSTEM this covers the logs in the SYSTEM profile only, not in user profiles.
      3. Removes the known artifact files (AzureDeviceInventory.ps1, the VBS
         helper, EI-Uninstall.ps1, InventoryRun.log) anywhere under ...\Scripts,
         covering the older layout that saved them directly in ...\Scripts.
      4. Removes the HKLM marker key (LastSuccess and any sub-keys).
      5. Removes the Add/Remove Programs entry (product code with and without
         braces, native and WOW6432Node hives).
      6. Removes the old installer log in %TEMP% and %windir%\Temp.

    Junctions and symbolic links are removed themselves; what they point to is not
    touched. Nothing is removed behind a company folder that is itself a link.

    Re-verifies at the end and returns exit 1 if anything could not be removed,
    so Intune retries. Run in SYSTEM context.

    NOTE: only the specific known artifact filenames are removed from ...\Scripts
    (unrelated scripts in that folder are left untouched). An icon downloaded by the
    installer (%SystemRoot%\System32\<company name>.ico) is also intentionally left in
    place. Do not assign to devices that run the inventory Proactive Remediation: it
    uses the same marker key, program folder and log folder.
#>
#region CONFIGURATION - set this value before you upload the script
$CompanyName = 'YourCompany'              # must be the same as in the scheduled-task installers
#endregion CONFIGURATION

$ErrorActionPreference = 'SilentlyContinue'

function Get-UnconfiguredSetting {
    # Returns the names of the settings that are empty or still hold a placeholder.
    param ([Parameter(Mandatory = $true)] [System.Collections.IDictionary] $Setting)
    # Kept as a pattern on purpose: a find-and-replace of the placeholders must not change this check.
    $placeholderPattern = 'your-?(company|storageaccount|function-app)|[<>]|^0{64}$|0{8}-(0{4}-){3}0{11}'
    foreach ($name in $Setting.Keys) {
        if ([string]::IsNullOrWhiteSpace($Setting[$name]) -or $Setting[$name] -match $placeholderPattern) { $name }
    }
}

$unconfigured = @(Get-UnconfiguredSetting -Setting ([ordered]@{ CompanyName = $CompanyName }))
if ($unconfigured.Count -gt 0) {
    Write-Output "Enhanced Inventory cleanup remediation is not configured; nothing was changed. Set in the CONFIGURATION block: $($unconfigured -join ', ')."
    exit 1
}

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

function Test-ItemExists {
    # True for files, folders and links, also when the item cannot be read.
    param ([Parameter(Mandatory = $true)] [string] $Path)
    try { return ($null -ne (Get-LinkSafeAttribute -Path $Path)) } catch { return $true }
}

function Get-ArtifactFile {
    # Known files anywhere below the Scripts folder. Does not enter junctions or symbolic links.
    param (
        [Parameter(Mandatory = $true)] [string] $BasePath,
        [string] $CompanyName,
        [Parameter(Mandatory = $true)] [string] $ChildPath,
        [Parameter(Mandatory = $true)] [string[]] $Name
    )
    try { $start = Resolve-InventoryPath -BasePath $BasePath -CompanyName $CompanyName -ChildPath $ChildPath } catch { return }
    $pending = New-Object -TypeName 'System.Collections.Generic.Queue[string]'
    $pending.Enqueue($start)
    while ($pending.Count -gt 0) {
        $item = $pending.Dequeue()
        try {
            $attribute = Get-LinkSafeAttribute -Path $item
            if ($null -eq $attribute) { continue }
            if (-not ($attribute -band [System.IO.FileAttributes]::Directory)) {
                if ($Name -contains [System.IO.Path]::GetFileName($item)) { $item }
            }
            elseif (-not ($attribute -band [System.IO.FileAttributes]::ReparsePoint)) {
                foreach ($child in [System.IO.Directory]::GetFileSystemEntries($item)) { $pending.Enqueue($child) }
            }
        }
        catch { Write-Verbose -Message "Not readable: $item" }
    }
}

function Get-InventoryFootprint {
    # Every file and folder that is still there. Detection and Remediation use the same function
    # and the same lists, so that they always agree.
    foreach ($folder in $InventoryFolders) {
        $path = Join-Path -Path $folder.BasePath -ChildPath "$CompanyName\$($folder.ChildPath)"
        if (Test-ItemExists -Path $path) { "folder $path" }
    }
    foreach ($file in @(Get-ArtifactFile @ArtifactSearch -CompanyName $CompanyName)) { "file $file" }
    foreach ($file in $OldTranscripts) {
        if ([System.IO.File]::Exists($file)) { "file $file" }
    }
}

# Fixed names. These must match the scheduled-task installers, and must be the same in
# Detection.ps1 and Remediation.ps1.
$ProgramFilesPath = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$AppDataPath = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData', 'DoNotVerify') }
# Each folder is <BasePath>\<company name>\<ChildPath>.
$InventoryFolders = @(
    @{ BasePath = $ProgramFilesPath; ChildPath = 'Enhanced Inventory' }                         # scripts and module
    @{ BasePath = $AppDataPath; ChildPath = 'EnhancedInventory' }                               # logs of the running account
    @{ BasePath = $env:ProgramData; ChildPath = 'Powershell\Scripts\Enhanced Inventory v2' }    # from here on: older versions
    @{ BasePath = $env:ProgramData; ChildPath = 'Powershell\Scripts\Enhanced Inventory' }
    @{ BasePath = $env:ProgramData; ChildPath = 'Powershell\Scripts\cache\Modules\EnhancedInventory' }
    @{ BasePath = $env:ProgramData; ChildPath = 'EnhancedInventory\logs' }
) | Where-Object { $_.BasePath }
$ArtifactSearch = @{
    BasePath  = $env:ProgramData
    ChildPath = 'Powershell\Scripts'
    Name      = @('AzureDeviceInventory.ps1', 'AzureDeviceInventory-VBSHelper.vbs', 'EI-Uninstall.ps1', 'InventoryRun.log')
}
$OldTranscripts = @($env:TEMP, "$env:windir\Temp") | Where-Object { $_ } |
    ForEach-Object { Join-Path -Path $_ -ChildPath 'AzureDeviceInventoryLoggingScheduledTask.log' } | Sort-Object -Unique
$RegKey = "HKLM:\SOFTWARE\$CompanyName\EnhancedInventory"
$ProductCodes = @('{43cf8454-8476-4f43-92c4-21bed3752e60}', '43cf8454-8476-4f43-92c4-21bed3752e60')
$ArpRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)

$removed = [System.Collections.Generic.List[string]]::new()
$problems = [System.Collections.Generic.List[string]]::new()

# 1. Scheduled task(s)
$tasks = Get-ScheduledTask | Where-Object {
    $_.TaskName -eq 'AzureDeviceInventory' -or
    ($_.Actions | Where-Object {
        $_.Execute -match 'AzureDeviceInventory' -or
        $_.Arguments -match 'AzureDeviceInventory|Enhanced Inventory'
    })
}
foreach ($t in $tasks) {
    Stop-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath
    Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false
    $removed.Add("task '$($t.TaskName)'")
}

# 2. Program, log and older folders
foreach ($folder in $InventoryFolders) {
    $path = Join-Path -Path $folder.BasePath -ChildPath "$CompanyName\$($folder.ChildPath)"
    if (-not (Test-ItemExists -Path $path)) { continue }
    try {
        Remove-LinkSafeItem -Path (Resolve-InventoryPath @folder -CompanyName $CompanyName)
        $removed.Add("folder '$path'")
    }
    catch { $problems.Add($_.Exception.Message) }
}

# 3. Known artifact files anywhere under ...\Scripts (covers the old flat layout)
foreach ($file in @(Get-ArtifactFile @ArtifactSearch -CompanyName $CompanyName)) {
    try { Remove-LinkSafeItem -Path $file; $removed.Add("file '$file'") } catch { $problems.Add($_.Exception.Message) }
}
# Prune folders that are now empty.
foreach ($path in @(
        "$env:ProgramData\$CompanyName\Powershell\Scripts\cache\Modules"
        "$env:ProgramData\$CompanyName\Powershell\Scripts\cache"
        "$env:ProgramData\$CompanyName\EnhancedInventory"
        "$ProgramFilesPath\$CompanyName"
        if ($AppDataPath) { "$AppDataPath\$CompanyName" }
    )) { Remove-EmptyFolder -Path $path }

# 4. Registry marker key (recurse covers LastSuccess + sub-keys such as Server)
if (Test-Path -Path $RegKey) {
    Remove-Item -Path $RegKey -Recurse -Force
    $removed.Add("regkey '$RegKey'")
}

# 5. Add/Remove Programs entries (both product-code forms, both hives)
foreach ($root in $ArpRoots) {
    foreach ($pc in $ProductCodes) {
        if (Test-Path -Path "$root\$pc") {
            Remove-Item -Path "$root\$pc" -Recurse -Force
            $removed.Add("arp '$root\$pc'")
        }
    }
}

# 6. Old installer log
foreach ($file in $OldTranscripts) {
    if ([System.IO.File]::Exists($file)) {
        try { [System.IO.File]::Delete($file); $removed.Add("log '$file'") } catch { $problems.Add($_.Exception.Message) }
    }
}

Write-Output ("Removed: " + $(if ($removed.Count) { $removed -join ', ' } else { 'nothing (already clean)' }))

# Re-verify - report any residue so Intune retries.
$residue = [System.Collections.Generic.List[string]]::new()
if (Get-ScheduledTask -TaskName 'AzureDeviceInventory' -ErrorAction SilentlyContinue) { $residue.Add('scheduled task') }
foreach ($item in @(Get-InventoryFootprint)) { $residue.Add($item) }
if (Test-Path -Path $RegKey) { $residue.Add('registry key') }
foreach ($root in $ArpRoots) {
    foreach ($pc in $ProductCodes) {
        if (Test-Path -Path "$root\$pc") { $residue.Add("arp $pc") }
    }
}

if ($residue.Count -gt 0) {
    Write-Output ("Cleanup incomplete, residue remains: " + ($residue -join ', ') + $(if ($problems.Count) { ". Errors: " + ($problems -join ' ') }))
    exit 1
}

Write-Output "Enhanced Inventory cleanup complete."
exit 0

