#Requires -Version 5.1
<#
.SYNOPSIS
    Builds a Switch Embedded Teaming (SET) virtual switch with management (LAN) and
    cluster / live-migration host vNICs on a Hyper-V host.

.DESCRIPTION
    Run on each Hyper-V node, before or after it joins a cluster. The script:

      1. Creates a SET vSwitch on the given physical adapters with weight-based minimum
         bandwidth and no default management vNIC.
      2. Adds two host vNICs (management and cluster/live migration), tags them with access
         VLANs (optional), and gives them relative bandwidth weights.
      3. Renames the "vEthernet (<name>)" adapters to the vNIC names and assigns static IPv4
         addressing: gateway and DNS on the management vNIC only; no gateway and no DNS
         registration on the cluster vNIC.
      4. Optionally enables live migration, sets its limits, authentication and transport, and
         restricts it to the cluster subnet.

    Build the plan without changing anything with -PlanOnly (it returns the step list), or use
    -WhatIf. Each step runs behind ShouldProcess with ConfirmImpact High, so an interactive run
    asks for confirmation step by step unless you pass -Confirm:$false.

    CONNECTIVITY WARNING: creating the switch binds the physical adapters to Hyper-V. Any IP
    configuration on them stops working until the new management vNIC is configured. Run this
    from the server console or an out-of-band management connection, not over the adapters being
    teamed. The script refuses to run from a remote session (PowerShell remoting, RDP or SSH) while
    the uplinks carry IP addresses, unless -Force is given.

.PARAMETER SwitchName
    Name of the SET vSwitch. Default 'vSwitch-SET'.

.PARAMETER UplinkAdapter
    Physical adapter names to team (Get-NetAdapter). Use identical adapters (same model, speed
    and driver). Two or more are recommended.

.PARAMETER ManagementVnicName
    Host vNIC name for LAN / management / client traffic. Default 'LAN'.

.PARAMETER ClusterVnicName
    Host vNIC name for cluster heartbeat and live migration. Default 'Cluster'.

.PARAMETER ManagementVlanId
    Access VLAN for the management vNIC. 0 (default) leaves it untagged.

.PARAMETER ClusterVlanId
    Access VLAN for the cluster vNIC. 0 (default) leaves it untagged.

.PARAMETER ManagementIPAddress
    Management IPv4 address in CIDR form, for example 192.0.2.11/24.

.PARAMETER ManagementGateway
    Default gateway for the management vNIC (optional).

.PARAMETER ManagementDnsServer
    DNS servers for the management vNIC (optional).

.PARAMETER ClusterIPAddress
    Cluster / live-migration IPv4 address in CIDR form, for example 198.51.100.11/24. Must be on a
    different subnet from the management address.

.PARAMETER ManagementWeight
    Relative minimum-bandwidth weight for the management vNIC (1-100). Default 60.

.PARAMETER ClusterWeight
    Relative minimum-bandwidth weight for the cluster vNIC (1-100). Default 40.

.PARAMETER SkipLiveMigration
    Do not change live migration settings.

.PARAMETER MaximumVirtualMachineMigrations
    Simultaneous live migrations. Default 2.

.PARAMETER MaximumStorageMigrations
    Simultaneous storage migrations. Default 2.

.PARAMETER MigrationAuthentication
    Kerberos (default, requires constrained delegation) or CredSSP.

.PARAMETER MigrationPerformance
    Compression (default), SMB or TCPIP.

.PARAMETER PlanOnly
    Return the planned steps without executing them.

.PARAMETER Force
    Run even from a remote session while the uplinks carry IP addresses. Without it the script
    refuses in that situation, because the session would drop after the first step and leave the
    host without a management address.

.EXAMPLE
    $params = @{
        UplinkAdapter       = 'NIC1', 'NIC2'
        ManagementVlanId    = 10
        ManagementIPAddress = '192.0.2.11/24'
        ManagementGateway   = '192.0.2.1'
        ManagementDnsServer = '192.0.2.5', '192.0.2.6'
        ClusterVlanId       = 20
        ClusterIPAddress    = '198.51.100.11/24'
    }
    .\New-SetSwitchHostNetwork.ps1 @params -PlanOnly | Format-Table Order, Target, Description

.EXAMPLE
    .\New-SetSwitchHostNetwork.ps1 @params
    Executes the plan, prompting before each step.

.NOTES
    Requires the Hyper-V role and PowerShell module, and the NetAdapter, NetTCPIP and DnsClient
    modules. Run elevated. See docs/hyper-v-set-networking.md for design notes.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [ValidateNotNullOrEmpty()]
    [string]$SwitchName = 'vSwitch-SET',

    [Parameter(Mandatory)]
    [ValidateCount(1, 8)]
    [string[]]$UplinkAdapter,

    [ValidateNotNullOrEmpty()]
    [string]$ManagementVnicName = 'LAN',

    [ValidateNotNullOrEmpty()]
    [string]$ClusterVnicName = 'Cluster',

    [ValidateRange(0, 4094)]
    [int]$ManagementVlanId = 0,

    [ValidateRange(0, 4094)]
    [int]$ClusterVlanId = 0,

    [Parameter(Mandatory)]
    [string]$ManagementIPAddress,

    [string]$ManagementGateway,

    [string[]]$ManagementDnsServer,

    [Parameter(Mandatory)]
    [string]$ClusterIPAddress,

    [ValidateRange(1, 100)]
    [int]$ManagementWeight = 60,

    [ValidateRange(1, 100)]
    [int]$ClusterWeight = 40,

    [switch]$SkipLiveMigration,

    [ValidateRange(1, 64)]
    [int]$MaximumVirtualMachineMigrations = 2,

    [ValidateRange(1, 64)]
    [int]$MaximumStorageMigrations = 2,

    [ValidateSet('Kerberos', 'CredSSP')]
    [string]$MigrationAuthentication = 'Kerberos',

    [ValidateSet('Compression', 'SMB', 'TCPIP')]
    [string]$MigrationPerformance = 'Compression',

    [switch]$PlanOnly,

    [switch]$Force
)

Set-StrictMode -Version Latest

function ConvertFrom-IPv4Cidr {
    <#
    .SYNOPSIS
        Parses "a.b.c.d/nn" and returns the address, prefix length, network address and subnet.
    .PARAMETER Cidr
        IPv4 address with prefix length.
    .EXAMPLE
        ConvertFrom-IPv4Cidr -Cidr '192.0.2.11/24'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Cidr)

    if ($Cidr -notmatch '^\s*(?<ip>\d{1,3}(?:\.\d{1,3}){3})/(?<len>\d{1,2})\s*$') {
        throw "'$Cidr' is not in a.b.c.d/nn form."
    }
    $length = [int]$Matches['len']
    if ($length -lt 1 -or $length -gt 32) { throw "Prefix length in '$Cidr' must be between 1 and 32." }
    $address = $null
    if (-not [System.Net.IPAddress]::TryParse($Matches['ip'], [ref]$address)) { throw "'$($Matches['ip'])' is not a valid IPv4 address." }
    $bytes = $address.GetAddressBytes()
    [uint32]$value = ([uint32]$bytes[0] -shl 24) -bor ([uint32]$bytes[1] -shl 16) -bor ([uint32]$bytes[2] -shl 8) -bor [uint32]$bytes[3]
    [uint32]$mask = if ($length -eq 32) { [uint32]::MaxValue } else { [uint32]([uint64][uint32]::MaxValue - ([uint64][Math]::Pow(2, 32 - $length) - 1)) }
    [uint32]$network = $value -band $mask
    $networkText = '{0}.{1}.{2}.{3}' -f (($network -shr 24) -band 255), (($network -shr 16) -band 255), (($network -shr 8) -band 255), ($network -band 255)
    [pscustomobject]@{
        IPAddress      = $address.IPAddressToString
        PrefixLength   = $length
        NetworkAddress = $networkText
        Subnet         = "$networkText/$length"
    }
}

function Get-SetSwitchPlan {
    <#
    .SYNOPSIS
        Builds the ordered list of configuration steps (command name plus parameters). Pure function.
    .DESCRIPTION
        Each step has Order, Target, Description, Command and Parameters. Nothing is executed.
        Invoke-SetSwitchPlan runs the steps.
    .PARAMETER Configuration
        Hashtable with the script's parameter values.
    .EXAMPLE
        Get-SetSwitchPlan -Configuration $PSBoundParameters
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Configuration)

    $c = @{
        SwitchName = 'vSwitch-SET'; ManagementVnicName = 'LAN'; ClusterVnicName = 'Cluster'
        ManagementVlanId = 0; ClusterVlanId = 0; ManagementGateway = $null; ManagementDnsServer = @()
        ManagementWeight = 60; ClusterWeight = 40; SkipLiveMigration = $false
        MaximumVirtualMachineMigrations = 2; MaximumStorageMigrations = 2
        MigrationAuthentication = 'Kerberos'; MigrationPerformance = 'Compression'
    }
    foreach ($key in $Configuration.Keys) { $c[$key] = $Configuration[$key] }

    foreach ($required in 'UplinkAdapter', 'ManagementIPAddress', 'ClusterIPAddress') {
        if (-not $c.ContainsKey($required) -or -not $c[$required]) { throw "$required is required." }
    }
    $uplinks = @($c.UplinkAdapter)
    if (@($uplinks | Select-Object -Unique).Count -ne $uplinks.Count) { throw 'UplinkAdapter contains duplicate names.' }
    if ($c.ManagementVnicName -eq $c.ClusterVnicName) { throw 'ManagementVnicName and ClusterVnicName must differ.' }

    $mgmt = ConvertFrom-IPv4Cidr -Cidr $c.ManagementIPAddress
    $cluster = ConvertFrom-IPv4Cidr -Cidr $c.ClusterIPAddress
    if ($mgmt.Subnet -eq $cluster.Subnet) {
        throw "Management ($($mgmt.Subnet)) and cluster ($($cluster.Subnet)) addresses must be on different subnets."
    }
    if ($c.ManagementGateway) {
        $gateway = ConvertFrom-IPv4Cidr -Cidr ('{0}/{1}' -f $c.ManagementGateway, $mgmt.PrefixLength)
        if ($gateway.NetworkAddress -ne $mgmt.NetworkAddress) { throw "Gateway $($c.ManagementGateway) is not in $($mgmt.Subnet)." }
    }

    $steps = New-Object System.Collections.Generic.List[object]
    $add = {
        param($Target, $Description, $Command, $Parameters)
        $steps.Add([pscustomobject]@{
                Order       = $steps.Count + 1
                Target      = $Target
                Description = $Description
                Command     = $Command
                Parameters  = $Parameters
            })
    }

    & $add $c.SwitchName "Create SET switch on $($uplinks -join ', ') (weight bandwidth mode, no default management vNIC)" 'New-VMSwitch' @{
        Name = $c.SwitchName; NetAdapterName = $uplinks; EnableEmbeddedTeaming = $true; AllowManagementOS = $false; MinimumBandwidthMode = 'Weight'
    }
    foreach ($vnic in @(
            @{ Name = $c.ManagementVnicName; Vlan = [int]$c.ManagementVlanId; Weight = [int]$c.ManagementWeight },
            @{ Name = $c.ClusterVnicName; Vlan = [int]$c.ClusterVlanId; Weight = [int]$c.ClusterWeight })) {
        & $add $vnic.Name "Add host vNIC '$($vnic.Name)'" 'Add-VMNetworkAdapter' @{ ManagementOS = $true; SwitchName = $c.SwitchName; Name = $vnic.Name }
        if ($vnic.Vlan -gt 0) {
            & $add $vnic.Name "Tag '$($vnic.Name)' with access VLAN $($vnic.Vlan)" 'Set-VMNetworkAdapterVlan' @{ ManagementOS = $true; VMNetworkAdapterName = $vnic.Name; Access = $true; VlanId = $vnic.Vlan }
        }
        & $add $vnic.Name "Set minimum bandwidth weight $($vnic.Weight) on '$($vnic.Name)'" 'Set-VMNetworkAdapter' @{ ManagementOS = $true; Name = $vnic.Name; MinimumBandwidthWeight = $vnic.Weight }
        & $add $vnic.Name "Rename 'vEthernet ($($vnic.Name))' to '$($vnic.Name)'" 'Rename-NetAdapter' @{ Name = "vEthernet ($($vnic.Name))"; NewName = $vnic.Name }
    }

    $mgmtIp = @{ InterfaceAlias = $c.ManagementVnicName; IPAddress = $mgmt.IPAddress; PrefixLength = $mgmt.PrefixLength }
    if ($c.ManagementGateway) { $mgmtIp.DefaultGateway = $c.ManagementGateway }
    & $add $c.ManagementVnicName "Assign $($c.ManagementIPAddress)$(if ($c.ManagementGateway) { " gateway $($c.ManagementGateway)" })" 'New-NetIPAddress' $mgmtIp
    if (@($c.ManagementDnsServer).Count -gt 0) {
        & $add $c.ManagementVnicName "Set DNS servers $(@($c.ManagementDnsServer) -join ', ')" 'Set-DnsClientServerAddress' @{ InterfaceAlias = $c.ManagementVnicName; ServerAddresses = @($c.ManagementDnsServer) }
    }
    & $add $c.ClusterVnicName "Assign $($c.ClusterIPAddress) (no gateway)" 'New-NetIPAddress' @{ InterfaceAlias = $c.ClusterVnicName; IPAddress = $cluster.IPAddress; PrefixLength = $cluster.PrefixLength }
    & $add $c.ClusterVnicName 'Disable DNS registration' 'Set-DnsClient' @{ InterfaceAlias = $c.ClusterVnicName; RegisterThisConnectionsAddress = $false }

    if (-not $c.SkipLiveMigration) {
        & $add 'Hyper-V host' 'Enable live migration' 'Enable-VMMigration' @{}
        & $add 'Hyper-V host' "Live migration: $($c.MaximumVirtualMachineMigrations) VM / $($c.MaximumStorageMigrations) storage, $($c.MigrationAuthentication), $($c.MigrationPerformance), selected networks only" 'Set-VMHost' @{
            MaximumVirtualMachineMigrations           = [int]$c.MaximumVirtualMachineMigrations
            MaximumStorageMigrations                  = [int]$c.MaximumStorageMigrations
            VirtualMachineMigrationAuthenticationType = $c.MigrationAuthentication
            VirtualMachineMigrationPerformanceOption  = $c.MigrationPerformance
            UseAnyNetworkForMigration                 = $false
        }
        & $add 'Hyper-V host' 'Remove existing live migration networks' 'Remove-AllVMMigrationNetwork' @{}
        & $add 'Hyper-V host' "Allow live migration on $($cluster.Subnet) only" 'Add-VMMigrationNetwork' @{ Subnet = $cluster.Subnet; Priority = 1 }
    }
    $steps.ToArray()
}

function Remove-AllVMMigrationNetwork {
    <#
    .SYNOPSIS
        Removes every host live migration network entry.
    .EXAMPLE
        Remove-AllVMMigrationNetwork -Confirm:$false
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param()

    foreach ($network in @(Get-VMMigrationNetwork)) {
        if ($PSCmdlet.ShouldProcess($network.Subnet, 'Remove live migration network')) {
            Remove-VMMigrationNetwork -Subnet $network.Subnet -Confirm:$false
        }
    }
}

function Get-UplinkIPConfiguration {
    <#
    .SYNOPSIS
        Returns IPv4 addresses currently bound to the given adapters (used for the connectivity warning).
    .PARAMETER UplinkAdapter
        Adapter names.
    .EXAMPLE
        Get-UplinkIPConfiguration -UplinkAdapter NIC1, NIC2
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$UplinkAdapter)

    foreach ($name in $UplinkAdapter) {
        Get-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } |
            ForEach-Object { [pscustomobject]@{ Adapter = $name; IPAddress = $_.IPAddress } }
    }
}

function Test-RemoteSession {
    <#
    .SYNOPSIS
        Returns $true when the current session looks remote (PowerShell remoting, RDP or SSH).
    .EXAMPLE
        Test-RemoteSession
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $remoting = $null -ne (Get-Variable -Name PSSenderInfo -ValueOnly -ErrorAction SilentlyContinue)
    return ($remoting -or [string]$env:SESSIONNAME -like 'RDP-*' -or -not [string]::IsNullOrEmpty($env:SSH_CONNECTION))
}

function Test-SetSwitchSafety {
    <#
    .SYNOPSIS
        Decides whether it is safe to create the switch from the current session. Pure function.
    .PARAMETER UplinkIPConfiguration
        Output of Get-UplinkIPConfiguration.
    .PARAMETER IsRemoteSession
        Output of Test-RemoteSession.
    .PARAMETER Force
        Accept the risk.
    .EXAMPLE
        Test-SetSwitchSafety -UplinkIPConfiguration $inUse -IsRemoteSession $true
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyCollection()][object[]]$UplinkIPConfiguration = @(),
        [bool]$IsRemoteSession,
        [switch]$Force
    )

    $inUse = @($UplinkIPConfiguration | Where-Object { $null -ne $_ })
    $list = ($inUse | ForEach-Object { "$($_.Adapter)=$($_.IPAddress)" }) -join ', '
    if ($inUse.Count -gt 0 -and $IsRemoteSession -and -not $Force) {
        return [pscustomobject]@{
            Allowed = $false
            Message = "Refusing to continue: this is a remote session and the uplinks carry IP addresses ($list). Creating the switch would disconnect the session after the first step. Run from the console or out-of-band access, or use -Force. Recovery if a run is interrupted: from the console, Remove-VMSwitch -Name <switch> restores the physical adapters."
        }
    }
    $message = if ($inUse.Count -gt 0) { "These uplinks carry IP addresses that stop working when the switch is created: $list." }
    else { 'Creating the SET switch interrupts traffic on the uplink adapters.' }
    [pscustomobject]@{ Allowed = $true; Message = $message }
}

function Invoke-SetSwitchPlan {
    <#
    .SYNOPSIS
        Executes the plan steps in order, each behind ShouldProcess. Stops at the first failure.
    .PARAMETER Plan
        Output of Get-SetSwitchPlan.
    .EXAMPLE
        Invoke-SetSwitchPlan -Plan $plan
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object[]]$Plan)

    foreach ($step in $Plan) {
        $result = [ordered]@{ Order = $step.Order; Target = $step.Target; Description = $step.Description; Result = 'Skipped' }
        if ($PSCmdlet.ShouldProcess($step.Target, $step.Description)) {
            $parameters = $step.Parameters.Clone()
            try {
                Write-Verbose "Step $($step.Order): $($step.Command)"
                if ($step.Command -eq 'Remove-AllVMMigrationNetwork') {
                    Remove-AllVMMigrationNetwork -Confirm:$false
                }
                else {
                    $parameters['ErrorAction'] = 'Stop'
                    & $step.Command @parameters | Out-Null
                }
                $result.Result = 'Done'
            }
            catch {
                $result.Result = "Failed: $($_.Exception.Message)"
                [pscustomobject]$result
                throw "Step $($step.Order) ($($step.Description)) failed: $($_.Exception.Message). Later steps were not run."
            }
        }
        [pscustomobject]$result
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        $configuration = @{}
        foreach ($key in $PSBoundParameters.Keys) {
            if ($key -notin @('PlanOnly', 'Force', 'WhatIf', 'Confirm', 'Verbose', 'Debug', 'ErrorAction', 'WarningAction', 'InformationAction')) {
                $configuration[$key] = $PSBoundParameters[$key]
            }
        }
        $plan = Get-SetSwitchPlan -Configuration $configuration
        if ($PlanOnly) {
            $plan
            return
        }
        $safety = Test-SetSwitchSafety -UplinkIPConfiguration @(Get-UplinkIPConfiguration -UplinkAdapter $UplinkAdapter) -IsRemoteSession (Test-RemoteSession) -Force:$Force
        if (-not $safety.Allowed) { throw $safety.Message }
        Write-Warning "$($safety.Message) Run from the console or out-of-band access."
        Invoke-SetSwitchPlan -Plan $plan
    }
    catch {
        Write-Error -Message "SET switch configuration failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
