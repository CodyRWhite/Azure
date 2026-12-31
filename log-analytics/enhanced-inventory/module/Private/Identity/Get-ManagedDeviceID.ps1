# Function to get Managed Device ID
function Get-ManagedDeviceID {
    <#
    .SYNOPSIS
        Get the Managed Device ID from the local device.
    
    .DESCRIPTION
        Get the Managed Device ID from the local device.
    
    .NOTES
        Author : Enhanced Inventory contributors
    #>
    Process {
        #Get Intune DeviceID and ManagedDeviceID
        # Define Cloud Domain Join information registry path
        $ManagedDeviceInfoRegistryKeyPath = "HKLM:SOFTWARE\Microsoft\Enrollments\"
		
        $MSDMServerInfo = @(Get-ChildItem -Path $ManagedDeviceInfoRegistryKeyPath -Recurse | Where-Object -Property PSChildName -EQ 'MS DM Server' )
        if ($MSDMServerInfo) {
            # Determine the managed device properties from the Key.
            $ManagedDeviceInfo = Get-ItemProperty -LiteralPath "Registry::$($MSDMServerInfo)"
            $ManagedDeviceID = $ManagedDeviceInfo.EntDMID

            # Handle return value
            return $ManagedDeviceID
        }
        else {
            return $null
        }
    }
} #endfunction 

