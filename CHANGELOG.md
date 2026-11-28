# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-11-27

### Added

- `dns-dhcp/Get-DnsQueryClient.ps1`: DNS client inventory from the DNS Server debug log.
- `dns-dhcp/Export-DhcpServerData.ps1` and `Import-DhcpServerData.ps1`: CSV export/import of
  leases, reservations and MAC filters with a shared schema and per-row validation.
- `rds/Export-RdsLogonDiagnostic.ps1`, `rds/Set-GPSvcDebugLogging.ps1`,
  `rds/Set-RdpListenerCertificate.ps1`: RDS / Group Policy logon diagnostics, licensing and
  listener certificate checks.
- `hyper-v/New-SetSwitchHostNetwork.ps1` and `hyper-v/Set-ClusterMigrationNetwork.ps1`: SET
  switch with management and cluster/live-migration vNICs, cluster network roles.
- `bitlocker/Enable-RemovableDriveAutoUnlock.ps1`: self-service auto-unlock for BitLocker
  removable drives.
- `maintenance/Stop-DellClientUtility.ps1`: stop Dell client utilities before patching.
- `maintenance/Convert-ServerEdition.ps1`: DISM edition conversion with product-key removal from
  DISM/CBS logs, and a separate post-restart activation key (AVMA) step.
- `rmm/Get-NtpClockDrift.ps1`, `rmm/Repair-TimeSync.ps1`, `rmm/Repair-NetworkProfile.ps1`: RMM
  monitors and self-healing actions (network profile repair is report-only unless `-Remediate`).
- `vmware/collect-esxi-nic-diagnostics.sh`: ESXi physical NIC diagnostics collector.
- TLS certificate runbook and design notes in `docs/`, synthetic examples, Pester and shell
  tests, CI workflow.
