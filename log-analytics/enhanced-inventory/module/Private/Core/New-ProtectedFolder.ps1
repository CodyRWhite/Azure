function Test-AdministratorRole {
    <#
    .SYNOPSIS
        True when the current process runs with administrator rights (Windows).
    #>
    [CmdletBinding()]
    param ()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-ProtectedFolder {
    <#
    .SYNOPSIS
        Creates a new, randomly named folder with its permissions set from the start.

    .DESCRIPTION
        For files that are run with the caller's rights (SYSTEM for the scheduled agent).
        The permissions are passed to the call that creates the folder, so there is no
        moment at which it carries the ones of its parent. By default only SYSTEM and
        Administrators have access and Administrators are the owner; that needs an
        elevated process. Windows only.

    .PARAMETER Parent
        Existing folder in which the new folder is created.

    .PARAMETER Sddl
        Security descriptor of the new folder.

    .OUTPUTS
        The path of the new folder.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)] [string] $Parent,
        [Parameter(Mandatory = $false)] [string] $Sddl = "O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
    )

    $path = Join-Path -Path $Parent -ChildPath "EnhancedInventory-$([guid]::NewGuid().ToString('N'))"
    if (Test-Path -LiteralPath $path) { throw "'$path' already exists." }

    $security = New-Object -TypeName System.Security.AccessControl.DirectorySecurity
    $security.SetSecurityDescriptorSddlForm($Sddl)
    $folder = New-Object -TypeName System.IO.DirectoryInfo -ArgumentList $path
    if ($PSVersionTable.PSEdition -eq "Core") {
        [System.IO.FileSystemAclExtensions]::Create($folder, $security)
    }
    else {
        $folder.Create($security)
    }
    return $path
}
