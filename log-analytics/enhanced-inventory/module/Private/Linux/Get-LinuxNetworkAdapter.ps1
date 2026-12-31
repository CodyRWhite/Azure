function Get-LinuxNetworkAdapter {
    <#
    .SYNOPSIS
        Collects Linux network adapter configuration in the DeviceInventory
        NetworkAdapters shape.

    .DESCRIPTION
        The Linux equivalent of the Get-NetAdapter / Get-NetIPConfiguration pairing
        in Get-DeviceInventory, emitting the same property names so one KQL
        expression works across Windows and Linux rows.

        Interfaces come from "ip -j addr" (iproute2's native JSON output, available
        on every supported distribution). The default gateway per interface comes
        from "ip -j route". Link speed is read from /sys/class/net/<iface>/speed,
        which reports -1 for a virtual or down interface - that is reported as an
        empty string rather than a nonsensical "-1 Mbps".

        Loopback and down interfaces without an address are excluded. Virtual
        interfaces created by container runtimes (docker0, veth*, br-*, cni*) are
        also excluded: on a host running containers these can number in the
        hundreds, churn constantly, and would swamp the inventory record while
        telling nothing about the machine's actual connectivity.

        DNS servers are read from resolvectl when systemd-resolved is in use and
        from /etc/resolv.conf otherwise. The distinction matters on Ubuntu, where
        /etc/resolv.conf is a stub pointing at 127.0.0.53 and would otherwise
        report the loopback resolver for every such host.

    .EXAMPLE
        $Adapters = Get-LinuxNetworkAdapter

    .OUTPUTS
        System.Management.Automation.PSCustomObject[] shaped to match the Windows
        NetworkAdapters array.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param ()

    $NetworkArray = [System.Collections.Generic.List[PSObject]]::new()

    $AddressJson = Invoke-NativeCommand -FilePath "ip" -ArgumentList @("-j", "addr", "show") -TimeoutSeconds 20
    if ([string]::IsNullOrWhiteSpace($AddressJson)) { return @() }

    $Interfaces = $null
    try { $Interfaces = $AddressJson | ConvertFrom-Json -ErrorAction Stop }
    catch {
        Write-Verbose -Message "Get-LinuxNetworkAdapter: could not parse 'ip -j addr' output: $($_.Exception.Message)"
        return @()
    }

    # --- Default gateways, keyed by interface ---------------------------------
    $GatewayByInterface = @{}
    $RouteJson = Invoke-NativeCommand -FilePath "ip" -ArgumentList @("-j", "route", "show", "default") -TimeoutSeconds 20
    if (-not [string]::IsNullOrWhiteSpace($RouteJson)) {
        try {
            foreach ($Route in @($RouteJson | ConvertFrom-Json -ErrorAction Stop)) {
                if ($Route.dev -and $Route.gateway -and -not $GatewayByInterface.ContainsKey($Route.dev)) {
                    $GatewayByInterface[$Route.dev] = "$($Route.gateway)"
                }
            }
        }
        catch { Write-Verbose -Message "Get-LinuxNetworkAdapter: could not parse 'ip -j route' output; gateways will be empty." }
    }

    # --- DNS servers -----------------------------------------------------------
    # Prefer resolvectl: on systemd-resolved hosts /etc/resolv.conf is a stub that
    # points at the local 127.0.0.53 listener rather than the real upstreams.
    $DnsServers = @()
    $ResolvectlOutput = Invoke-NativeCommand -FilePath "resolvectl" -ArgumentList @("dns") -TimeoutSeconds 10 -IgnoreExitCode
    if (-not [string]::IsNullOrWhiteSpace($ResolvectlOutput)) {
        # Lines look like: "Link 2 (eth0): 10.0.0.1 10.0.0.2"
        foreach ($Line in ($ResolvectlOutput -split "`r?`n")) {
            $SeparatorIndex = $Line.IndexOf(":")
            if ($SeparatorIndex -lt 0) { continue }
            $DnsServers += @($Line.Substring($SeparatorIndex + 1) -split "\s+" |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
    }
    if ($DnsServers.Count -eq 0) {
        try {
            if (Test-Path -LiteralPath "/etc/resolv.conf") {
                foreach ($Line in (Get-Content -LiteralPath "/etc/resolv.conf" -ErrorAction Stop)) {
                    if ("$Line".Trim() -match "^nameserver\s+(\S+)") { $DnsServers += $Matches[1] }
                }
            }
        }
        catch { Write-Verbose -Message "Get-LinuxNetworkAdapter: /etc/resolv.conf is unreadable; DNS servers will be empty." }
    }
    $DnsServerList = ($DnsServers | Select-Object -Unique) -join ", "

    # Container-runtime and virtual interfaces: present in the hundreds on a
    # container host and meaningless as machine connectivity.
    $ExcludedNamePatterns = @("veth*", "docker*", "br-*", "cni*", "flannel*", "cali*", "kube-*", "virbr*", "tunl*", "nodelocaldns*")

    foreach ($Interface in @($Interfaces)) {
        $InterfaceName = "$($Interface.ifname)"
        if ([string]::IsNullOrWhiteSpace($InterfaceName) -or $InterfaceName -eq "lo") { continue }

        $IsExcluded = $false
        foreach ($Pattern in $ExcludedNamePatterns) {
            if ($InterfaceName -like $Pattern) { $IsExcluded = $true; break }
        }
        if ($IsExcluded) { continue }

        $IPv4Entry = @($Interface.addr_info | Where-Object { $_.family -eq "inet" }) | Select-Object -First 1
        # Skip an interface that is down AND unaddressed - it carries no information.
        if ($null -eq $IPv4Entry -and "$($Interface.operstate)" -ne "UP") { continue }

        # /sys/class/net/<iface>/speed is in Mbps, or -1 when not applicable.
        $LinkSpeed = ""
        try {
            $SpeedPath = "/sys/class/net/$InterfaceName/speed"
            if (Test-Path -LiteralPath $SpeedPath) {
                $SpeedValue = "$(Get-Content -LiteralPath $SpeedPath -Raw -ErrorAction Stop)".Trim() -as [int]
                if ($SpeedValue -and $SpeedValue -gt 0) { $LinkSpeed = "$SpeedValue Mbps" }
            }
        }
        catch { $LinkSpeed = "" }

        # dynamic_flag on the address entry marks a DHCP-assigned lease.
        $DhcpEnabled = if ($IPv4Entry -and $IPv4Entry.dynamic) { "True" } else { "False" }

        $NetworkArray.Add([pscustomobject]@{
                "NetInterfaceDescription" = "$($Interface.ifalias)"
                "NetProfileName"          = ""
                "NetCategory"             = ""
                "NetIPv4Adress"           = if ($IPv4Entry) { "$($IPv4Entry.local)" } else { "" }
                "NetInterfaceAlias"       = $InterfaceName
                "NetIPv4DefaultGateway"   = if ($GatewayByInterface.ContainsKey($InterfaceName)) { $GatewayByInterface[$InterfaceName] } else { "" }
                "NetDNSServers"           = $DnsServerList
                "NetDHCPEnabled"          = $DhcpEnabled
                "NetLinkSpeed"            = $LinkSpeed
                "MacAddress"              = "$($Interface.address)".ToUpperInvariant().Replace(":", "-")
                "NetOperationalState"     = "$($Interface.operstate)"
                "NetMTU"                  = "$($Interface.mtu)"
            })
    }

    return $NetworkArray.ToArray()
}

