#Requires -Modules Pester
# Tests for the SET switch plan and the cluster network plan. Hyper-V and cluster cmdlets are stubbed.

BeforeAll {
    $dir = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/hyper-v'
    . (Join-Path -Path $dir -ChildPath 'New-SetSwitchHostNetwork.ps1') -UplinkAdapter 'NIC1' -ManagementIPAddress '192.0.2.11/24' -ClusterIPAddress '198.51.100.11/24'
    . (Join-Path -Path $dir -ChildPath 'Set-ClusterMigrationNetwork.ps1') -ManagementSubnet '192.0.2.0/24' -ClusterSubnet '198.51.100.0/24'

    function New-VMSwitch { [CmdletBinding(SupportsShouldProcess)] param($Name, $NetAdapterName, $EnableEmbeddedTeaming, $AllowManagementOS, $MinimumBandwidthMode) if ($PSCmdlet.ShouldProcess($Name)) { $null = $NetAdapterName, $EnableEmbeddedTeaming, $AllowManagementOS, $MinimumBandwidthMode } }
    function Add-VMNetworkAdapter { [CmdletBinding()] param([switch]$ManagementOS, $SwitchName, $Name) $null = $ManagementOS, $SwitchName, $Name }
    function Get-VMMigrationNetwork { [CmdletBinding()] param() }
    function Remove-VMMigrationNetwork { [CmdletBinding(SupportsShouldProcess)] param($Subnet) if ($PSCmdlet.ShouldProcess($Subnet)) { $null = $Subnet } }
    function Get-ClusterResourceType { [CmdletBinding()] param($Name) $null = $Name }
    function Get-ClusterParameter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$InputObject, $Name) process { $null = $InputObject, $Name } }
    function Set-ClusterParameter { [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$InputObject, $Name, $Value) process { if ($PSCmdlet.ShouldProcess($Name)) { $null = $InputObject, $Value } } }

    $script:BaseConfig = @{
        UplinkAdapter       = @('NIC1', 'NIC2')
        ManagementVlanId    = 10
        ManagementIPAddress = '192.0.2.11/24'
        ManagementGateway   = '192.0.2.1'
        ManagementDnsServer = @('192.0.2.5', '192.0.2.6')
        ClusterVlanId       = 20
        ClusterIPAddress    = '198.51.100.11/24'
    }
}

Describe 'ConvertFrom-IPv4Cidr' {
    It 'computes the network for <Cidr>' -ForEach @(
        @{ Cidr = '192.0.2.11/24'; Network = '192.0.2.0'; Subnet = '192.0.2.0/24' }
        @{ Cidr = '198.51.100.130/25'; Network = '198.51.100.128'; Subnet = '198.51.100.128/25' }
        @{ Cidr = '203.0.113.7/32'; Network = '203.0.113.7'; Subnet = '203.0.113.7/32' }
        @{ Cidr = '203.0.113.77/26'; Network = '203.0.113.64'; Subnet = '203.0.113.64/26' }
    ) {
        $r = ConvertFrom-IPv4Cidr -Cidr $Cidr
        $r.NetworkAddress | Should -Be $Network
        $r.Subnet | Should -Be $Subnet
    }
    It 'rejects malformed input' {
        { ConvertFrom-IPv4Cidr -Cidr '192.0.2.11' } | Should -Throw
        { ConvertFrom-IPv4Cidr -Cidr '192.0.2.300/24' } | Should -Throw
        { ConvertFrom-IPv4Cidr -Cidr '192.0.2.1/33' } | Should -Throw
    }
}

Describe 'Get-SetSwitchPlan (vNIC plan construction)' {
    It 'starts with a SET switch on all uplinks in weight mode without a default management vNIC' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        $plan[0].Command | Should -Be 'New-VMSwitch'
        $plan[0].Parameters.NetAdapterName | Should -Be @('NIC1', 'NIC2')
        $plan[0].Parameters.EnableEmbeddedTeaming | Should -BeTrue
        $plan[0].Parameters.AllowManagementOS | Should -BeFalse
        $plan[0].Parameters.MinimumBandwidthMode | Should -Be 'Weight'
    }
    It 'creates both host vNICs with their VLANs and weights' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        @($plan | Where-Object Command -eq 'Add-VMNetworkAdapter').Parameters.Name | Should -Be @('LAN', 'Cluster')
        $vlans = @($plan | Where-Object Command -eq 'Set-VMNetworkAdapterVlan')
        $vlans.Count | Should -Be 2
        ($vlans | Where-Object { $_.Parameters.VMNetworkAdapterName -eq 'Cluster' }).Parameters.VlanId | Should -Be 20
        ($plan | Where-Object { $_.Command -eq 'Set-VMNetworkAdapter' -and $_.Parameters.Name -eq 'LAN' }).Parameters.MinimumBandwidthWeight | Should -Be 60
        ($plan | Where-Object { $_.Command -eq 'Set-VMNetworkAdapter' -and $_.Parameters.Name -eq 'Cluster' }).Parameters.MinimumBandwidthWeight | Should -Be 40
    }
    It 'omits VLAN steps for untagged vNICs' {
        $config = $script:BaseConfig.Clone(); $config.ManagementVlanId = 0; $config.ClusterVlanId = 0
        @(Get-SetSwitchPlan -Configuration $config | Where-Object Command -eq 'Set-VMNetworkAdapterVlan').Count | Should -Be 0
    }
    It 'puts the gateway and DNS on the management vNIC only and disables DNS registration on the cluster vNIC' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        $ips = @($plan | Where-Object Command -eq 'New-NetIPAddress')
        ($ips | Where-Object { $_.Parameters.InterfaceAlias -eq 'LAN' }).Parameters.DefaultGateway | Should -Be '192.0.2.1'
        ($ips | Where-Object { $_.Parameters.InterfaceAlias -eq 'Cluster' }).Parameters.ContainsKey('DefaultGateway') | Should -BeFalse
        ($plan | Where-Object Command -eq 'Set-DnsClientServerAddress').Parameters.InterfaceAlias | Should -Be 'LAN'
        ($plan | Where-Object Command -eq 'Set-DnsClient').Parameters.RegisterThisConnectionsAddress | Should -BeFalse
    }
    It 'renames the vEthernet adapters before addressing them' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        $rename = ($plan | Where-Object { $_.Command -eq 'Rename-NetAdapter' -and $_.Parameters.NewName -eq 'LAN' }).Order
        $address = ($plan | Where-Object { $_.Command -eq 'New-NetIPAddress' -and $_.Parameters.InterfaceAlias -eq 'LAN' }).Order
        $rename | Should -BeLessThan $address
        ($plan | Where-Object { $_.Command -eq 'Rename-NetAdapter' -and $_.Parameters.NewName -eq 'LAN' }).Parameters.Name | Should -Be 'vEthernet (LAN)'
    }
    It 'restricts live migration to the cluster subnet' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        ($plan | Where-Object Command -eq 'Set-VMHost').Parameters.UseAnyNetworkForMigration | Should -BeFalse
        ($plan | Where-Object Command -eq 'Add-VMMigrationNetwork').Parameters.Subnet | Should -Be '198.51.100.0/24'
        $plan[-1].Command | Should -Be 'Add-VMMigrationNetwork'
    }
    It 'skips live migration steps with SkipLiveMigration' {
        $config = $script:BaseConfig.Clone(); $config.SkipLiveMigration = $true
        @(Get-SetSwitchPlan -Configuration $config | Where-Object Command -like '*Migration*').Count | Should -Be 0
    }
    It 'numbers steps sequentially' {
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        $plan.Order | Should -Be (1..$plan.Count)
    }
    It 'rejects <Case>' -ForEach @(
        @{ Case = 'both addresses in one subnet'; Key = 'ClusterIPAddress'; Value = '192.0.2.12/24'; Message = '*different subnets*' }
        @{ Case = 'a gateway outside the management subnet'; Key = 'ManagementGateway'; Value = '198.51.100.1'; Message = '*is not in*' }
        @{ Case = 'duplicate uplinks'; Key = 'UplinkAdapter'; Value = @('NIC1', 'NIC1'); Message = '*duplicate*' }
        @{ Case = 'identical vNIC names'; Key = 'ClusterVnicName'; Value = 'LAN'; Message = '*must differ*' }
    ) {
        $config = $script:BaseConfig.Clone(); $config[$Key] = $Value
        { Get-SetSwitchPlan -Configuration $config } | Should -Throw $Message
    }
}

Describe 'Test-SetSwitchSafety' {
    BeforeAll { $script:InUse = @([pscustomobject]@{ Adapter = 'NIC1'; IPAddress = '192.0.2.11' }) }
    It 'refuses in a remote session when the uplinks carry IP addresses' {
        $r = Test-SetSwitchSafety -UplinkIPConfiguration $script:InUse -IsRemoteSession $true
        $r.Allowed | Should -BeFalse
        $r.Message | Should -Match 'Remove-VMSwitch'
    }
    It 'allows the same situation with -Force' {
        (Test-SetSwitchSafety -UplinkIPConfiguration $script:InUse -IsRemoteSession $true -Force).Allowed | Should -BeTrue
    }
    It 'allows a console session, and a remote session when the uplinks have no IP' {
        (Test-SetSwitchSafety -UplinkIPConfiguration $script:InUse -IsRemoteSession $false).Allowed | Should -BeTrue
        (Test-SetSwitchSafety -UplinkIPConfiguration @() -IsRemoteSession $true).Allowed | Should -BeTrue
    }
}

Describe 'Invoke-SetSwitchPlan' {
    It 'runs nothing with -WhatIf' {
        Mock New-VMSwitch { }
        $results = @(Invoke-SetSwitchPlan -Plan (Get-SetSwitchPlan -Configuration $script:BaseConfig) -WhatIf)
        Should -Invoke New-VMSwitch -Times 0
        @($results | Where-Object Result -ne 'Skipped').Count | Should -Be 0
    }
    It 'executes steps with their parameters and stops at the first failure' {
        Mock New-VMSwitch { }
        Mock Add-VMNetworkAdapter { throw 'The specified switch was not found.' }
        $plan = Get-SetSwitchPlan -Configuration $script:BaseConfig
        { Invoke-SetSwitchPlan -Plan $plan -Confirm:$false } | Should -Throw '*Step 2*'
        Should -Invoke New-VMSwitch -Times 1 -ParameterFilter { $Name -eq 'vSwitch-SET' -and $MinimumBandwidthMode -eq 'Weight' }
        Should -Invoke Add-VMNetworkAdapter -Times 1
    }
    It 'removes existing migration networks through the helper' {
        Mock Get-VMMigrationNetwork { [pscustomobject]@{ Subnet = '203.0.113.0/24' } }
        Mock Remove-VMMigrationNetwork { }
        $step = [pscustomobject]@{ Order = 1; Target = 'host'; Description = 'remove'; Command = 'Remove-AllVMMigrationNetwork'; Parameters = @{} }
        $null = Invoke-SetSwitchPlan -Plan @($step) -Confirm:$false
        Should -Invoke Remove-VMMigrationNetwork -Times 1 -ParameterFilter { $Subnet -eq '203.0.113.0/24' }
    }
}

Describe 'Cluster network plan and configuration' {
    BeforeEach {
        $script:Networks = @(
            [pscustomobject]@{ Name = 'Cluster Network 1'; Address = '192.0.2.0'; Id = 'id-mgmt'; Role = 3 }
            [pscustomobject]@{ Name = 'Cluster Network 2'; Address = '198.51.100.0'; Id = 'id-lm'; Role = 3 }
            [pscustomobject]@{ Name = 'Cluster Network 3'; Address = '203.0.113.0'; Id = 'id-storage'; Role = 0 }
        )
    }
    It 'finds the networks by subnet and excludes all but the live migration network' {
        $plan = Get-ClusterNetworkPlan -ClusterNetwork $script:Networks -ManagementSubnet '192.0.2.0/24' -ClusterSubnet '198.51.100.0/24'
        $plan.ManagementNetwork.Id | Should -Be 'id-mgmt'
        $plan.ClusterNetwork.Id | Should -Be 'id-lm'
        $plan.MigrationExcludeNetwork | Should -Be 'id-mgmt;id-storage'
    }
    It 'fails clearly when a subnet has not been discovered' {
        { Get-ClusterNetworkPlan -ClusterNetwork $script:Networks -ManagementSubnet '192.0.2.0/24' -ClusterSubnet '198.51.100.128/25' } | Should -Throw '*Expected one cluster network*'
    }
    It 'renames, sets roles and sets the exclusion list, reporting before and after values' {
        Mock Get-ClusterResourceType { [pscustomobject]@{ Name = 'Virtual Machine' } }
        Mock Get-ClusterParameter { [pscustomobject]@{ Value = '' } }
        Mock Set-ClusterParameter { }
        $plan = Get-ClusterNetworkPlan -ClusterNetwork $script:Networks -ManagementSubnet '192.0.2.0/24' -ClusterSubnet '198.51.100.0/24'
        $changes = @(Set-ClusterNetworkConfiguration -Plan $plan -ManagementNetworkName 'Management' -ClusterNetworkName 'Cluster-LiveMigration' -Confirm:$false)
        $script:Networks[0].Name | Should -Be 'Management'
        $script:Networks[1].Name | Should -Be 'Cluster-LiveMigration'
        $script:Networks[1].Role | Should -Be 1
        ($changes | Where-Object Setting -eq 'Role').Before | Should -Be 3
        Should -Invoke Set-ClusterParameter -Times 1 -ParameterFilter { $Value -eq 'id-mgmt;id-storage' }
    }
    It 'changes nothing with -WhatIf' {
        Mock Get-ClusterResourceType { [pscustomobject]@{ Name = 'Virtual Machine' } }
        Mock Get-ClusterParameter { [pscustomobject]@{ Value = '' } }
        Mock Set-ClusterParameter { }
        $plan = Get-ClusterNetworkPlan -ClusterNetwork $script:Networks -ManagementSubnet '192.0.2.0/24' -ClusterSubnet '198.51.100.0/24'
        $null = Set-ClusterNetworkConfiguration -Plan $plan -ManagementNetworkName 'Management' -ClusterNetworkName 'Cluster-LiveMigration' -WhatIf
        $script:Networks[0].Name | Should -Be 'Cluster Network 1'
        Should -Invoke Set-ClusterParameter -Times 0
    }
}
