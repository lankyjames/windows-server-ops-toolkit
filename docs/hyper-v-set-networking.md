# Hyper-V SET networking: design notes

Background for `scripts/hyper-v/New-SetSwitchHostNetwork.ps1` and
`scripts/hyper-v/Set-ClusterMigrationNetwork.ps1`.

## Why Switch Embedded Teaming

Switch Embedded Teaming (SET) builds NIC teaming into the Hyper-V virtual switch. It replaces
the older LBFO team plus vSwitch combination on Windows Server 2016 and later. Some points that
matter for the design:

* **No switch-side configuration.** SET is switch-independent: you do not configure LACP or
  port channels on the physical switches. Each uplink can go to a different switch for
  redundancy, provided the switch ports carry the same VLANs.
* **Identical adapters.** All SET members should have the same make, model, speed and driver.
* **No IP on the physical adapters.** Once an adapter joins the switch, the host talks through
  host vNICs (`vEthernet (...)`), each with its own IP configuration.

## Why two host vNICs on one switch

Management/client traffic and cluster/live-migration traffic share the same physical ports in
this design. A separate cluster vNIC still adds value:

* **Bandwidth guarantees.** With `-MinimumBandwidthMode Weight`, each vNIC gets a relative share
  of bandwidth when the links are saturated (defaults: management 60, cluster 40). A live
  migration can then not starve client traffic, and the reverse.
* **Separate subnets and VLANs.** The cluster network has no default gateway and does not register
  in DNS, so clients never try to reach the host on it.
* **Predictable live migration.** Live migration is limited to the cluster subnet both on the
  host (`Add-VMMigrationNetwork`) and in the cluster (`MigrationExcludeNetworks`).
* **Cluster heartbeat redundancy.** The cluster can use both networks for heartbeats. Clients
  only use the management network (role 3 vs role 1).

## Order of operations

1. On each node, from the console or out-of-band access (iLO, iDRAC, BMC), run
   `New-SetSwitchHostNetwork.ps1` with that node's addresses. Use `-PlanOnly` first and check
   the plan.
2. Validate and create (or join) the cluster.
3. Once the cluster has discovered both networks, run `Set-ClusterMigrationNetwork.ps1` once
   from any node.

## Connectivity warning

Creating the SET switch with `-AllowManagementOS $false` binds the physical adapters to Hyper-V,
and any IP address on them stops working at once. If you run the script over a remote session
that uses those adapters, the session drops and the remaining steps (vNICs, IP addresses) never
run. Always run the host script from the console or an out-of-band connection. The script
refuses to continue in a remote session (PowerShell remoting, RDP or SSH) while the uplinks carry
IP addresses, unless you pass `-Force`. It prompts before every step unless you pass
`-Confirm:$false`. If a run is interrupted, `Remove-VMSwitch -Name <switch>` from the console
returns the physical adapters to the host.

## Joining a cluster whose nodes use a different switch design

Hyper-V live migration needs a virtual switch with the **same name** on the source and
destination hosts for every VM network adapter. Cluster validation also warns about mismatched
network configuration. If you add a node built with this script to an existing cluster, use the
existing switch name (`-SwitchName`) and matching VLAN, subnet and vNIC layout. Otherwise, plan
to rebuild the other nodes the same way.

## Microsoft references

* [Host network requirements, including Switch Embedded Teaming](https://learn.microsoft.com/azure/azure-local/concepts/host-network-requirements)
* [New-VMSwitch](https://learn.microsoft.com/powershell/module/hyper-v/new-vmswitch)
* [Set-VMHost](https://learn.microsoft.com/powershell/module/hyper-v/set-vmhost)
* [Failover cluster networking basics](https://learn.microsoft.com/windows-server/failover-clustering/failover-cluster-networking-basics)
