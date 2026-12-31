# =============================================================================
#  EnhancedInventory - root module loader
# -----------------------------------------------------------------------------
#  Dot-sources every function under Private/ and Public/ (recursively) and then
#  exports only the Public functions. Private helpers (logging, device context,
#  Azure AD / managed-device lookups, vendor module bootstrappers, Linux fact
#  readers) remain internal to the module.
#
#  Load order: Private is dot-sourced before Public so that shared helpers such
#  as Write-Log and Get-DeviceContext are defined before any collector that may
#  reference them. (All functions are defined at import time, so this only
#  matters for code that executes during dot-sourcing.)
#
#  CROSS-PLATFORM: every path here is built with Join-Path rather than an
#  embedded backslash. A literal "$PSScriptRoot\Private\*.ps1" does NOT resolve
#  on Linux - the backslash is a legal filename character there, so the wildcard
#  matches nothing and the module would import with zero exported functions and
#  no error at all.
# =============================================================================

# --- Module-scoped configuration ---------------------------------------------
# Platform flag, used by Get-LogFilePath.
$script:EnhancedInventoryIsWindows = if ($null -ne $PSVersionTable.Platform) {
    $PSVersionTable.Platform -eq "Win32NT"
}
else {
    # Windows PowerShell 5.1 does not populate $PSVersionTable.Platform.
    $true
}

# Module version (read from the manifest) and payload schema version - stamped on the
# CollectionMetadata record so run health and schema drift are queryable in Log Analytics.
$script:EnhancedInventoryModuleVersion = try {
    (Import-PowerShellDataFile -Path (Join-Path -Path $PSScriptRoot -ChildPath "EnhancedInventory.psd1")).ModuleVersion
}
catch { "0.0.0" }
$script:EnhancedInventorySchemaVersion = "2"

# --- Discover function files --------------------------------------------------
$PrivateRoot = Join-Path -Path $PSScriptRoot -ChildPath "Private"
$PublicRoot = Join-Path -Path $PSScriptRoot -ChildPath "Public"
$Private = @(Get-ChildItem -Path $PrivateRoot -Filter "*.ps1" -Recurse -File -ErrorAction SilentlyContinue)
$Public = @(Get-ChildItem -Path $PublicRoot -Filter "*.ps1" -Recurse -File -ErrorAction SilentlyContinue)

# --- Import (Private first, then Public) -------------------------------------
foreach ($Import in @($Private + $Public)) {
    try {
        . $Import.FullName
    }
    catch {
        Write-Error -Message "Failed to import function $($Import.FullName): $_"
    }
}

# --- Logging ------------------------------------------------------------------
# One CMTrace log file per run in the profile of the running account (SYSTEM or root
# for scheduled runs); see Get-LogFilePath in Private/Core/Write-Log.ps1. Logs over 30
# files or 30 days are pruned here. Neither step may stop the module from loading.
$script:EnhancedInventoryLogFile = try { Get-LogFilePath } catch { $null }
if ($script:EnhancedInventoryLogFile) {
    Remove-ExpiredLog -Directory (Split-Path -Path $script:EnhancedInventoryLogFile -Parent)
}

# --- Export public functions --------------------------------------------------
# Public file BaseName matches the contained function name by convention.
Export-ModuleMember -Function $Public.BaseName

