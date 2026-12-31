#!/usr/bin/env bash
###############################################################################
# Enhanced Inventory - Linux server installer
#
# The Linux counterpart of ScheduledTask.ps1. Delivered by Azure Policy through
# the Custom Script Extension for Linux (publisher Microsoft.Azure.Extensions,
# type CustomScript) to both Arc-connected machines and native Azure VMs.
#
# It:
#   1. Installs PowerShell 7 from packages.microsoft.com when it is not present.
#   2. Installs the inventory runner script under /opt.
#   3. Registers a systemd service + timer that runs the inventory daily as root.
#   4. Runs the inventory once immediately so the machine reports without waiting
#      for the first timer fire.
#
# Idempotent by design: Azure Policy re-evaluates and may re-run this at any
# time, so every step is a create-or-update and re-running changes nothing.
#
# Exit codes: 0 success. Non-zero fails the extension, which surfaces in the
# policy compliance view - that is intentional, a silent failure here would look
# like a compliant machine that never reports.
#
# The EnhancedInventory module comes from one zip file (New-ModulePackage.ps1 makes
# it) on an HTTPS server that machines can read without signing in. The runner uses
# it only when it has the SHA-256 value configured below. A new module version
# therefore needs a new address and value here, and this script must run again.
###############################################################################

set -euo pipefail

###############################################################################
# CONFIGURATION - set every value before you deploy the script
###############################################################################
COMPANY_NAME="YourCompany"
# Folder name under /opt, /var/lib and /var/log: lower case, no spaces. Use the
# same name as in the module, which writes its own log to /var/log.
COMPANY_FOLDER="yourcompany"
FUNCTION_URL="https://your-function-app.azurewebsites.net/api/ServerLogCollector"
# Address and SHA-256 value of the module package, as shown by New-ModulePackage.ps1.
# Keep the single quotes: an address can contain special characters.
MODULE_PACKAGE_URL='https://yourstorageaccount.blob.core.windows.net/packages/EnhancedInventory-<version>.zip'
MODULE_PACKAGE_SHA256='0000000000000000000000000000000000000000000000000000000000000000'
# Shown as Documentation= in the systemd unit.
COMPANY_SUPPORT_URL="https://support.example.com"
###############################################################################
# End of CONFIGURATION
###############################################################################

# Stops before anything is changed or contacted while a value is empty or still a
# placeholder. The check is a pattern on purpose: a find-and-replace of the
# placeholders must not change it.
assert_configured() {
    local placeholder_pattern='your-?(company|storageaccount|function-app)|[<>]|^0{64}$|0{8}-(0{4}-){3}0{11}'
    local setting_name setting_value
    local unconfigured=""
    for setting_name in COMPANY_NAME COMPANY_FOLDER FUNCTION_URL MODULE_PACKAGE_URL MODULE_PACKAGE_SHA256; do
        setting_value="${!setting_name:-}"
        setting_value="${setting_value,,}"
        if [[ -z "${setting_value//[[:space:]]/}" || "${setting_value}" =~ ${placeholder_pattern} ]]; then
            unconfigured="${unconfigured} ${setting_name}"
        fi
    done
    if [ -n "${unconfigured}" ]; then
        printf 'ERROR: this installer is not configured; nothing was changed. Set in the CONFIGURATION block:%s\n' "${unconfigured}" >&2
        exit 1
    fi
    if [[ ! "${MODULE_PACKAGE_URL}" =~ ^https://[^/?#[:space:]]+/[^[:space:]]+$ || ! "${MODULE_PACKAGE_SHA256}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf 'ERROR: MODULE_PACKAGE_URL must start with https:// and MODULE_PACKAGE_SHA256 must be 64 hexadecimal characters; nothing was changed.\n' >&2
        exit 1
    fi
}
assert_configured

INSTALL_ROOT="/opt/${COMPANY_FOLDER}/enhancedinventory"
MODULE_ROOT="${INSTALL_ROOT}/module"
RUNNER_SCRIPT="${INSTALL_ROOT}/Invoke-EnhancedInventory.ps1"
STATE_DIR="/var/lib/${COMPANY_FOLDER}/enhancedinventory"
LOG_DIR="/var/log/${COMPANY_FOLDER}/enhancedinventory"
BOOTSTRAP_LOG="${LOG_DIR}/bootstrap.log"

SERVICE_NAME="enhanced-inventory"
SERVICE_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
TIMER_UNIT="/etc/systemd/system/${SERVICE_NAME}.timer"

CUSTOM_LOGS="Servers"

mkdir -p "${LOG_DIR}" "${STATE_DIR}" "${INSTALL_ROOT}"

log() {
    printf '%s  %s\n' "$(date --iso-8601=seconds)" "$*" | tee -a "${BOOTSTRAP_LOG}"
}

fail() {
    log "ERROR: $*"
    exit 1
}

[ "$(id -u)" -eq 0 ] || fail "This installer must run as root (the extension runs as root)."

log "===== Enhanced Inventory Linux bootstrap starting ====="

###############################################################################
# 1. Identify the distribution
###############################################################################
# /etc/os-release is the one identification interface every modern distribution
# implements, so it is preferred over probing for /etc/redhat-release et al.
[ -r /etc/os-release ] || fail "/etc/os-release is missing - cannot identify this distribution."
# shellcheck disable=SC1091
. /etc/os-release

DISTRO_ID="${ID:-unknown}"
DISTRO_VERSION="${VERSION_ID:-unknown}"
DISTRO_LIKE="${ID_LIKE:-}"
log "Distribution: ${PRETTY_NAME:-${DISTRO_ID} ${DISTRO_VERSION}}"

case " ${DISTRO_ID} ${DISTRO_LIKE} " in
    *" debian "* | *" ubuntu "*) PACKAGE_FAMILY="debian" ;;
    *" rhel "* | *" fedora "* | *" centos "*) PACKAGE_FAMILY="redhat" ;;
    *) PACKAGE_FAMILY="unknown" ;;
esac
log "Package family: ${PACKAGE_FAMILY}"

###############################################################################
# 2. Ensure PowerShell 7
###############################################################################
install_powershell_debian() {
    export DEBIAN_FRONTEND=noninteractive

    # Wait for the dpkg lock rather than dying on it. unattended-upgrades runs
    # daily on Ubuntu and holds /var/lib/dpkg/lock-frontend for minutes at a time;
    # without this every apt call is a coin flip: "E: Could not get lock ... It is
    # held by process (apt)" -> apt exit 100 -> the whole extension deployment
    # fails. DPkg::Lock::Timeout is apt 1.9.11+ (present on Ubuntu 20.04 and later);
    # it makes apt block instead of failing fast.
    local apt_options=(-o "DPkg::Lock::Timeout=600")

    # Only touch repository configuration when powershell is not ALREADY reachable
    # from the configured repos. Microsoft's repo may be present already, added by
    # another Microsoft agent, and re-registering would overwrite a file that agent
    # owns for no gain.
    if apt-cache policy powershell 2>/dev/null | grep -q "Candidate: [0-9]"; then
        log "powershell is already available from the configured repositories - not adding one."
    else
        # A new folder that only root can write to. With a fixed name in /tmp, another
        # user could prepare or replace the file that is installed as root below.
        local repo_dir repo_deb
        repo_dir="$(mktemp --directory)"
        repo_deb="${repo_dir}/packages-microsoft-prod.deb"
        local repo_url="https://packages.microsoft.com/config/ubuntu/${DISTRO_VERSION}/packages-microsoft-prod.deb"

        log "Registering the Microsoft package repository for Ubuntu ${DISTRO_VERSION}."
        if ! curl --silent --show-error --fail --location --max-time 120 --output "${repo_deb}" "${repo_url}"; then
            rm --recursive --force "${repo_dir}"
            fail "Could not download ${repo_url} - is Ubuntu ${DISTRO_VERSION} published on packages.microsoft.com?"
        fi

        dpkg --install "${repo_deb}" >>"${BOOTSTRAP_LOG}" 2>&1 || true
        rm --recursive --force "${repo_dir}"
        apt-get "${apt_options[@]}" update >>"${BOOTSTRAP_LOG}" 2>&1
    fi

    if ! apt-get "${apt_options[@]}" install --yes powershell >>"${BOOTSTRAP_LOG}" 2>&1; then
        # Surface the reason in the extension output, not just the host log -
        # otherwise the deployment reports a bare exit code and needs a manual
        # login to diagnose.
        log "apt-get install powershell FAILED. Last lines of the log:"
        tail -15 "${BOOTSTRAP_LOG}" | sed "s/^/    /"
        fail "Could not install PowerShell via apt."
    fi
}

install_powershell_redhat() {
    local package_manager="yum"
    command -v dnf >/dev/null 2>&1 && package_manager="dnf"

    # Only touch repository configuration when powershell is not ALREADY reachable
    # from the configured repos. /etc/yum.repos.d/microsoft-prod.repo (repo id
    # packages-microsoft-com-prod) may be present already, added by another Microsoft
    # agent, and blindly overwriting a file that agent owns risks clobbering its
    # settings.
    if ${package_manager} --quiet list available powershell >/dev/null 2>&1; then
        log "powershell is already available from the configured repositories - not adding one."
    else
        local major_version="${DISTRO_VERSION%%.*}"
        local repo_url="https://packages.microsoft.com/config/rhel/${major_version}/prod.repo"

        log "Registering the Microsoft package repository for RHEL ${major_version}."
        if ! curl --silent --show-error --fail --location --max-time 120 \
            --output /etc/yum.repos.d/microsoft-prod.repo "${repo_url}"; then
            fail "Could not download ${repo_url}."
        fi
    fi

    if ! ${package_manager} install --assumeyes powershell >>"${BOOTSTRAP_LOG}" 2>&1; then
        log "${package_manager} install powershell FAILED. Last lines of the log:"
        tail -15 "${BOOTSTRAP_LOG}" | sed "s/^/    /"
        fail "Could not install PowerShell via ${package_manager}."
    fi
}

if command -v pwsh >/dev/null 2>&1; then
    log "PowerShell already present: $(pwsh --version)"
else
    log "PowerShell not found - installing."
    case "${PACKAGE_FAMILY}" in
        debian) install_powershell_debian ;;
        redhat) install_powershell_redhat ;;
        *) fail "Unsupported distribution '${DISTRO_ID}' - install PowerShell 7 manually, then re-run." ;;
    esac

    command -v pwsh >/dev/null 2>&1 || fail "PowerShell installation completed but pwsh is still not on PATH."
    log "PowerShell installed: $(pwsh --version)"
fi

PWSH_PATH="$(command -v pwsh)"

###############################################################################
# 3. Install the inventory runner
###############################################################################
# The runner installs the module package and invokes it. It is written here rather
# than fetched so the extension needs exactly one download (itself).
mkdir -p "${MODULE_ROOT}"
# Module folder of older versions; nothing uses it any more.
rm --recursive --force "${INSTALL_ROOT}/cache"

cat > "${RUNNER_SCRIPT}" <<'RUNNER_EOF'
<#
    Enhanced Inventory - Linux runner.

    Invoked by the enhanced-inventory.service systemd unit. Installs the
    EnhancedInventory module package when it is not installed yet, imports the
    module, and uploads a full inventory to ServerLogCollector.
#>
[CmdletBinding()]
param (
    [Parameter()] [string] $Uri = '__FUNCTION_URL__',
    [Parameter()] [string] $CustomLogs = '__CUSTOM_LOGS__',
    [Parameter()] [string] $ModulePackageUrl = '__MODULE_PACKAGE_URL__',
    [Parameter()] [string] $ModulePackageSha256 = '__MODULE_PACKAGE_SHA256__',
    [Parameter()] [string] $ModuleRoot = '__MODULE_ROOT__',
    [Parameter()] [string] $StatePath = '__STATE_DIR__'
)

$ErrorActionPreference = "Stop"

function New-PrivateFolder {
    # New folder with a random name that only root can open (mode 0700).
    param ([Parameter(Mandatory = $true)] [string] $Parent)
    New-Item -Path $Parent -ItemType Directory -Force -ErrorAction Stop | Out-Null
    $path = & mktemp --directory (Join-Path -Path $Parent -ChildPath "new-XXXXXXXXXXXX")
    if ($LASTEXITCODE -ne 0 -or -not $path) { throw "Could not create a folder in '$Parent'." }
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

$StateFile = Join-Path -Path $StatePath -ChildPath "last-success"

try {
    Write-Output "Enhanced Inventory run starting: $(Get-Date -Format o)"

    $ModulePath = Install-ModulePackage -Url $ModulePackageUrl -Sha256 $ModulePackageSha256 -ModuleRoot $ModuleRoot
    Import-Module -Name (Join-Path -Path $ModulePath -ChildPath "EnhancedInventory.psd1") -Force
    Remove-OldModule -ModuleRoot $ModuleRoot -Keep $ModulePath
    Write-Output "Module: $(Split-Path -Path $ModulePath -Leaf)"

    $Result = (Start-EnhancedInventory -Uri $Uri -CollectAll -CustomLogs $CustomLogs | Out-String).Trim()
    Write-Output $Result

    # Only stamp success when the upload actually succeeded, matching the Windows
    # installer's registry marker semantics.
    if (-not [string]::IsNullOrWhiteSpace($Result) -and $Result -notmatch "FAIL") {
        if (-not (Test-Path -LiteralPath $StatePath)) { New-Item -Path $StatePath -ItemType Directory -Force | Out-Null }
        Set-Content -LiteralPath $StateFile -Value ((Get-Date).ToString("o")) -Encoding utf8NoBOM
    }
    else {
        Write-Output "Upload reported a failure; last-success marker not updated."
        exit 1
    }
}
catch {
    Write-Output "Enhanced Server Inventory run failed: $($_.Exception.Message)"
    Write-Output $_.ScriptStackTrace
    exit 1
}
RUNNER_EOF

# Substitute the deployment values into the runner. Each one sits between single quotes
# there, so a single quote is doubled. Characters that are special to sed are escaped;
# "|" is the delimiter because the values contain "/".
runner_value() {
    printf '%s' "$1" | sed -e "s/'/''/g" -e 's/[\\|&]/\\&/g'
}
sed --in-place \
    -e "s|__FUNCTION_URL__|$(runner_value "${FUNCTION_URL}")|g" \
    -e "s|__CUSTOM_LOGS__|$(runner_value "${CUSTOM_LOGS}")|g" \
    -e "s|__MODULE_PACKAGE_URL__|$(runner_value "${MODULE_PACKAGE_URL}")|g" \
    -e "s|__MODULE_PACKAGE_SHA256__|$(runner_value "${MODULE_PACKAGE_SHA256}")|g" \
    -e "s|__MODULE_ROOT__|$(runner_value "${MODULE_ROOT}")|g" \
    -e "s|__STATE_DIR__|$(runner_value "${STATE_DIR}")|g" \
    "${RUNNER_SCRIPT}"

chmod 0700 "${RUNNER_SCRIPT}"
log "Runner installed at ${RUNNER_SCRIPT}"

###############################################################################
# 4. systemd service + timer
###############################################################################
# The equivalent of the Windows "AzureDeviceInventory" scheduled task: daily,
# as root, with a randomised delay so a fleet on one schedule does not stampede
# the Consumption-plan Function App.
cat > "${SERVICE_UNIT}" <<SERVICE_EOF
[Unit]
Description=${COMPANY_NAME} Enhanced Inventory (server inventory upload to Log Analytics)
Documentation=${COMPANY_SUPPORT_URL}
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
# Matches the Windows scheduled task's 1 hour ExecutionTimeLimit. A collector that
# hangs is killed rather than left to block the next run.
TimeoutStartSec=3600
ExecStart=${PWSH_PATH} -NoProfile -NonInteractive -File ${RUNNER_SCRIPT}
StandardOutput=append:${LOG_DIR}/InventoryRun.log
StandardError=append:${LOG_DIR}/InventoryRun.log
SERVICE_EOF

cat > "${TIMER_UNIT}" <<TIMER_EOF
[Unit]
Description=${COMPANY_NAME} Enhanced Inventory daily schedule

[Timer]
# Daily at noon, matching the Windows server scheduled task.
OnCalendar=*-*-* 12:00:00
# 30 minute jitter, the systemd equivalent of the task's RandomDelay.
RandomizedDelaySec=1800
# Run on next boot if the machine was off at the scheduled time - the equivalent
# of the task's StartWhenAvailable.
Persistent=true
Unit=${SERVICE_NAME}.service

[Install]
WantedBy=timers.target
TIMER_EOF

log "Reloading systemd and enabling the timer."
systemctl daemon-reload
systemctl enable --now "${SERVICE_NAME}.timer" >>"${BOOTSTRAP_LOG}" 2>&1

###############################################################################
# 5. First run
###############################################################################
# Run once now so the machine appears in Log Analytics without waiting up to a
# day for the first timer fire. A failure here is reported but does NOT fail the
# bootstrap: the timer is installed and will retry, and failing the extension
# would make a correctly-installed machine show as non-compliant.
log "Triggering the first inventory run."
if systemctl start "${SERVICE_NAME}.service"; then
    log "First run completed. See ${LOG_DIR}/InventoryRun.log for the upload result."
else
    log "WARNING: the first inventory run failed. The timer is installed and will retry."
    log "         Diagnose with: journalctl -u ${SERVICE_NAME}.service -n 50"
fi

# On a NATIVE AZURE VM the first run above is expected to be rejected with HTTP 403.
# ServerLogCollector requires properties.provisioningState == 'Succeeded', but this
# script is executing INSIDE the Custom Script Extension deployment, so the VM
# necessarily reports 'Updating' until the extension finishes. The install is fine
# and the identity is correct; only the timing is wrong.
#
# Arc machines are unaffected - the collector checks the machine's Connected status
# there, and installing an extension does not change it.
#
# Scheduling a transient one-shot decouples the retry from this deployment: it fires
# once the extension has completed and the VM is back to 'Succeeded', so the host
# reports within minutes instead of waiting for the next daily timer.
if command -v systemd-run >/dev/null 2>&1; then
    systemctl reset-failed "${SERVICE_NAME}-firstrun.service" 2>/dev/null || true
    if systemd-run --on-active=10min --unit="${SERVICE_NAME}-firstrun"         systemctl start "${SERVICE_NAME}.service" >>"${BOOTSTRAP_LOG}" 2>&1; then
        log "Scheduled a follow-up run in 10 minutes (covers the Azure VM provisioningState race)."
    else
        log "Could not schedule the follow-up run; the daily timer still applies."
    fi
fi

log "Timer status: $(systemctl is-enabled ${SERVICE_NAME}.timer 2>/dev/null || echo unknown)"
log "Next run: $(systemctl list-timers ${SERVICE_NAME}.timer --no-pager --no-legend 2>/dev/null | head -1 || echo unknown)"
log "===== Enhanced Inventory Linux bootstrap complete ====="
exit 0
