# Function to get Managed Device Name
function Get-ManagedDeviceName {
    <#
    .SYNOPSIS
        Get the Managed Device Name from the local device.
    
    .DESCRIPTION
        Get the Managed Device Name from the local device.
    
    .NOTES
        Author : Enhanced Inventory contributors
    #>
    Process {
        #Get Intune DeviceID and ManagedDeviceName
        # Define Cloud Domain Join information registry path
        $ManagedDeviceInfoRegistryKeyPath = "HKLM:SOFTWARE\Microsoft\Enrollments\"
		
        $MSDMServerInfo = @(Get-ChildItem -Path $ManagedDeviceInfoRegistryKeyPath -Recurse | Where-Object -Property PSChildName -EQ 'MS DM Server' )
        if ($MSDMServerInfo) {
            # Determine the managed device properties from the Key.
            $ManagedDeviceInfo = Get-ItemProperty -LiteralPath "Registry::$($MSDMServerInfo)"
            $ManagedDeviceName = $ManagedDeviceInfo.EntDeviceName

            # Handle return value
            return $ManagedDeviceName
        }
        else {
            return $null
        }
    }
} #endfunction 

