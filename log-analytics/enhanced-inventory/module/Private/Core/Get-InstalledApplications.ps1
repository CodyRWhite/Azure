function Get-InstalledApplications {
    <#
    .SYNOPSIS
        Enumerates Win32/MSI ("Add or Remove Programs") applications from the
        uninstall registry hives for the machine and a specific user.

    .DESCRIPTION
        Reads the standard uninstall keys under HKLM (and WOW6432Node on 64-bit)
        plus the supplied user's HKU hive. For each application it resolves the
        best available install date:

            1. The "InstallDate" registry value (yyyyMMdd) when present.
            2. Otherwise the uninstall registry key's last-write time, obtained via
               RegQueryInfoKey. This is why many apps that previously exported a
               blank AppInstallDate now report a real date.

        All dates are normalised to yyyy-MM-dd. Each record is tagged AppType =
        "Win32" so the caller can merge it with UWP/Store apps.

    .PARAMETER UserSid
        SID of the interactive user whose HKU uninstall hive should also be read.
        May be empty/null on servers with no interactive session.

    .OUTPUTS
        PSObject[] with DisplayName, DisplayVersion, Publisher, UninstallString,
        InstallDate, AppType and PSPath.

    .NOTES
        Author   : Enhanced Inventory contributors
        Based on : MSEndpointMgr "Enhanced Inventory" application helper.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "", Justification = "Established function name; renaming would break existing callers")]
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$UserSid
    )

    # Lightweight P/Invoke helper to read a registry key's LastWriteTime, which the
    # PowerShell registry provider does not surface. Compiled once per session.
    # The literal here-string ('@...@') is REQUIRED - it carries embedded C#.
    if (-not ("EnhancedInventory.RegTime" -as [type])) {
        try {
            Add-Type -Namespace "EnhancedInventory" -Name "RegTime" -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern int RegQueryInfoKey(
    Microsoft.Win32.SafeHandles.SafeRegistryHandle hKey, System.Text.StringBuilder lpClass,
    ref uint lpcbClass, System.IntPtr lpReserved, out uint lpcSubKeys, out uint lpcbMaxSubKeyLen,
    out uint lpcbMaxClassLen, out uint lpcValues, out uint lpcbMaxValueNameLen,
    out uint lpcbMaxValueLen, out uint lpcbSecurityDescriptor, out System.Runtime.InteropServices.ComTypes.FILETIME lpftLastWriteTime);

public static System.DateTime GetLastWriteTime(Microsoft.Win32.RegistryKey key) {
    System.Text.StringBuilder sb = new System.Text.StringBuilder(255);
    uint cbClass = 255, subKeys, maxSubKey, maxClass, values, maxValueName, maxValueLen, secDesc;
    System.Runtime.InteropServices.ComTypes.FILETIME ft;
    int r = RegQueryInfoKey(key.Handle, sb, ref cbClass, System.IntPtr.Zero, out subKeys,
        out maxSubKey, out maxClass, out values, out maxValueName, out maxValueLen, out secDesc, out ft);
    if (r != 0) { return System.DateTime.MinValue; }
    long high = (uint)ft.dwHighDateTime; long low = (uint)ft.dwLowDateTime;
    long fileTime = (high << 32) | (low & 0xffffffffL);
    return System.DateTime.FromFileTime(fileTime);
}
'@ -ErrorAction Stop
        }
        catch {
            # If compilation fails we simply lose the LastWriteTime fallback.
            Write-Verbose "RegTime type compilation failed; LastWriteTime fallback unavailable."
        }
    }

    # Normalises various raw install-date forms to yyyy-MM-dd (or "" when unknown).
    function ConvertTo-InstallDate {
        param([string]$Raw)
        if ([string]::IsNullOrWhiteSpace($Raw)) { return "" }
        $formats = @("yyyyMMdd", "yyyy/MM/dd", "MM/dd/yyyy", "M/d/yyyy", "yyyy-MM-dd")
        foreach ($dateFormat in $formats) {
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParseExact($Raw, $dateFormat, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
                return $parsed.ToString("yyyy-MM-dd")
            }
        }
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($Raw, [ref]$parsed)) { return $parsed.ToString("yyyy-MM-dd") }
        return ""
    }

    New-PSDrive -PSProvider Registry -Name "HKU" -Root HKEY_USERS -ErrorAction SilentlyContinue | Out-Null

    $regpath = @("HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*")
    if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
        $regpath += "HKU:\$UserSid\Software\Microsoft\Windows\CurrentVersion\Uninstall\*"
    }
    if (-not ([IntPtr]::Size -eq 4)) {
        $regpath += "HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
        if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
            $regpath += "HKU:\$UserSid\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
        }
    }

    $propertyNames = "DisplayName", "DisplayVersion", "Publisher", "UninstallString", "InstallDate"
    $rawApps = Get-ItemProperty -Path $regpath -Name $propertyNames -ErrorAction SilentlyContinue |
        Where-Object -Property DisplayName -NE $null

    $results = foreach ($app in $rawApps) {
        $installDate = ConvertTo-InstallDate $app.InstallDate

        # Fallback: use the uninstall key's last-write time when InstallDate is blank.
        if ([string]::IsNullOrWhiteSpace($installDate) -and ("EnhancedInventory.RegTime" -as [type])) {
            try {
                $regItem = Get-Item -LiteralPath $app.PSPath -ErrorAction Stop
                $keyLastWriteTime = [EnhancedInventory.RegTime]::GetLastWriteTime($regItem)
                if ($keyLastWriteTime -gt [datetime]::MinValue) { $installDate = $keyLastWriteTime.ToString("yyyy-MM-dd") }
            }
            catch { Write-Verbose "Key last-write time lookup failed; InstallDate left blank." }
        }

        [pscustomobject]@{
            DisplayName     = $app.DisplayName
            DisplayVersion  = $app.DisplayVersion
            Publisher       = $app.Publisher
            UninstallString = $app.UninstallString
            InstallDate     = $installDate
            AppType         = "Win32"
            PSPath          = ($app.PSPath -replace "^Microsoft\.PowerShell\.Core\\Registry::", "")
        }
    }

    Remove-PSDrive -Name "HKU" -ErrorAction SilentlyContinue | Out-Null
    return ($results | Sort-Object DisplayName)
}

