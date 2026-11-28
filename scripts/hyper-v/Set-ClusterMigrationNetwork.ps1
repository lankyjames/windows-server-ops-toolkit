#Requires -Version 5.1
<#
.SYNOPSIS
    Names failover cluster networks predictably, sets their roles, and restricts VM live
    migration to the cluster / live-migration network.

.DESCRIPTION
    Run once from any node after the cluster has discovered the networks created by
    New-SetSwitchHostNetwork.ps1. The script finds the cluster networks by subnet and then:

      * renames them (for example "Management" and "Cluster-LiveMigration");
      * sets the management network role to ClusterAndClient (3) and the cluster network role
        to Cluster only (1);
      * sets MigrationExcludeNetworks on the "Virtual Machine" resource type to every cluster
        network except the live-migration network.

    Every change is logged with its before and after values and runs behind ShouldProcess
    (ConfirmImpact High). Use -WhatIf to preview.

.PARAMETER ManagementSubnet
    Management / client subnet in CIDR form, for example 192.0.2.0/24.

.PARAMETER ClusterSubnet
    Cluster / live-migration subnet in CIDR form, for example 198.51.100.0/24.

.PARAMETER ManagementNetworkName
    New name for the management cluster network. Default 'Management'.

.PARAMETER ClusterNetworkName
    New name for the cluster network. Default 'Cluster-LiveMigration'.

.PARAMETER SkipRename
    Leave the cluster network names unchanged.

.EXAMPLE
    .\Set-ClusterMigrationNetwork.ps1 -ManagementSubnet 192.0.2.0/24 -ClusterSubnet 198.51.100.0/24 -WhatIf

.NOTES
    Requires the FailoverClusters module and cluster administrator rights.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [string]$ManagementSubnet,

    [Parameter(Mandatory)]
    [string]$ClusterSubnet,

    [ValidateNotNullOrEmpty()]
    [string]$ManagementNetworkName = 'Management',

    [ValidateNotNullOrEmpty()]
    [string]$ClusterNetworkName = 'Cluster-LiveMigration',

    [switch]$SkipRename
)

Set-StrictMode -Version Latest

function ConvertFrom-IPv4Cidr {
    <#
    .SYNOPSIS
        Parses "a.b.c.d/nn" and returns the address, prefix length, network address and subnet.
    .PARAMETER Cidr
        IPv4 address or subnet with prefix length.
    .EXAMPLE
        ConvertFrom-IPv4Cidr -Cidr '192.0.2.0/24'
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

function Get-ClusterNetworkPlan {
    <#
    .SYNOPSIS
        Matches cluster networks to the two subnets and returns the planned changes. Pure function.
    .PARAMETER ClusterNetwork
        Objects with Name, Address and Id properties (Get-ClusterNetwork output).
    .PARAMETER ManagementSubnet
        Management subnet (CIDR).
    .PARAMETER ClusterSubnet
        Cluster subnet (CIDR).
    .EXAMPLE
        Get-ClusterNetworkPlan -ClusterNetwork (Get-ClusterNetwork) -ManagementSubnet 192.0.2.0/24 -ClusterSubnet 198.51.100.0/24
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object[]]$ClusterNetwork,
        [Parameter(Mandatory)][string]$ManagementSubnet,
        [Parameter(Mandatory)][string]$ClusterSubnet
    )

    $mgmt = ConvertFrom-IPv4Cidr -Cidr $ManagementSubnet
    $cluster = ConvertFrom-IPv4Cidr -Cidr $ClusterSubnet
    if ($mgmt.NetworkAddress -eq $cluster.NetworkAddress) { throw 'ManagementSubnet and ClusterSubnet must differ.' }

    $mgmtNetwork = @($ClusterNetwork | Where-Object { [string]$_.Address -eq $mgmt.NetworkAddress })
    $clusterNetworkMatch = @($ClusterNetwork | Where-Object { [string]$_.Address -eq $cluster.NetworkAddress })
    if ($mgmtNetwork.Count -ne 1) { throw "Expected one cluster network with address $($mgmt.NetworkAddress); found $($mgmtNetwork.Count). Has the cluster discovered the networks?" }
    if ($clusterNetworkMatch.Count -ne 1) { throw "Expected one cluster network with address $($cluster.NetworkAddress); found $($clusterNetworkMatch.Count)." }

    $exclude = @($ClusterNetwork | Where-Object { $_.Id -ne $clusterNetworkMatch[0].Id } | ForEach-Object { [string]$_.Id })
    [pscustomobject]@{
        ManagementNetwork       = $mgmtNetwork[0]
        ClusterNetwork          = $clusterNetworkMatch[0]
        MigrationExcludeNetwork = $exclude -join ';'
    }
}

function Set-ClusterNetworkConfiguration {
    <#
    .SYNOPSIS
        Applies the plan: renames, roles and the live migration exclusion list.
    .PARAMETER Plan
        Output of Get-ClusterNetworkPlan.
    .PARAMETER ManagementNetworkName
        New management network name.
    .PARAMETER ClusterNetworkName
        New cluster network name.
    .PARAMETER SkipRename
        Do not rename.
    .EXAMPLE
        Set-ClusterNetworkConfiguration -Plan $plan -ManagementNetworkName Management -ClusterNetworkName Cluster-LM
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [Parameter(Mandatory)][string]$ManagementNetworkName,
        [Parameter(Mandatory)][string]$ClusterNetworkName,
        [switch]$SkipRename
    )

    $changes = @(
        @{ Network = $Plan.ManagementNetwork; Name = $ManagementNetworkName; Role = 3 },
        @{ Network = $Plan.ClusterNetwork; Name = $ClusterNetworkName; Role = 1 }
    )
    foreach ($change in $changes) {
        $network = $change.Network
        if (-not $SkipRename -and $network.Name -ne $change.Name) {
            $old = $network.Name
            if ($PSCmdlet.ShouldProcess("cluster network $old ($($network.Address))", "Rename to '$($change.Name)'")) {
                $network.Name = $change.Name
                [pscustomobject]@{ Item = "Network $($network.Address)"; Setting = 'Name'; Before = $old; After = $change.Name }
            }
        }
        if ([int]$network.Role -ne $change.Role) {
            $oldRole = [int]$network.Role
            if ($PSCmdlet.ShouldProcess("cluster network $($network.Name) ($($network.Address))", "Set role from $oldRole to $($change.Role)")) {
                $network.Role = $change.Role
                [pscustomobject]@{ Item = "Network $($network.Address)"; Setting = 'Role'; Before = $oldRole; After = $change.Role }
            }
        }
    }

    $resourceType = Get-ClusterResourceType -Name 'Virtual Machine'
    $current = ($resourceType | Get-ClusterParameter -Name MigrationExcludeNetworks).Value
    if ($current -ne $Plan.MigrationExcludeNetwork) {
        if ($PSCmdlet.ShouldProcess("resource type 'Virtual Machine'", "Set MigrationExcludeNetworks to '$($Plan.MigrationExcludeNetwork)'")) {
            $resourceType | Set-ClusterParameter -Name MigrationExcludeNetworks -Value $Plan.MigrationExcludeNetwork
            [pscustomobject]@{ Item = 'Virtual Machine resource type'; Setting = 'MigrationExcludeNetworks'; Before = $current; After = $Plan.MigrationExcludeNetwork }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        $plan = Get-ClusterNetworkPlan -ClusterNetwork @(Get-ClusterNetwork) -ManagementSubnet $ManagementSubnet -ClusterSubnet $ClusterSubnet
        Set-ClusterNetworkConfiguration -Plan $plan -ManagementNetworkName $ManagementNetworkName -ClusterNetworkName $ClusterNetworkName -SkipRename:$SkipRename
    }
    catch {
        Write-Error -Message "Cluster network configuration failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
