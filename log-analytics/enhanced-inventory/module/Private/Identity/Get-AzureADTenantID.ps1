# Function to get Azure AD (Entra) TenantID
function Get-AzureADTenantID {
    <#
    .SYNOPSIS
        Gets the Entra (Azure AD) tenant id from the local device.

    .DESCRIPTION
        Reads the tenant id from the CloudDomainJoin\TenantInfo registry hive, which
        is populated when the device is Entra joined / hybrid joined. Returns $null
        on devices that are not Entra joined.

    .OUTPUTS
        System.String - the tenant GUID, or $null.

    .NOTES
        Author : Enhanced Inventory contributors
        Source : Pattern from MSEndpointMgr "Enhanced Inventory".
    #>
    [CmdletBinding()]
    param ()

    # Cloud Join information registry path.
    $AzureADTenantInfoRegistryKeyPath = "HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\TenantInfo"
    if (-not (Test-Path -Path $AzureADTenantInfoRegistryKeyPath)) {
        return $null
    }
    # The child key name is the Entra tenant id.
    $AzureADTenantID = Get-ChildItem -Path $AzureADTenantInfoRegistryKeyPath -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty "PSChildName"
    return $AzureADTenantID
}#end function

