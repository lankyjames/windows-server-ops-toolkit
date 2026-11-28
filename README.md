# windows-server-ops-toolkit

PowerShell and shell tools for day-to-day Windows Server, Hyper-V, RDS and RMM operations: DNS
and DHCP migration helpers, logon diagnostics, Hyper-V SET networking, BitLocker self-service,
pre-patch cleanup, edition conversion, self-healing monitors and an ESXi NIC collector.

## Overview

Each script is standalone, has comment-based help (`Get-Help .\Script.ps1 -Full`), takes
parameters instead of hard-coded names, and keeps its logic in functions that the Pester tests
exercise. Scripts that change state support `-WhatIf` and `-Confirm`.

## Problem

These are the tasks that come up repeatedly in mixed Windows Server estates and usually end up
as one-off console snippets:

* finding which clients still use a DNS server before you retire it;
* moving DHCP reservations or MAC filter lists between servers without losing fields;
* collecting the same evidence every time an RDS logon hangs on Group Policy;
* building Hyper-V SET networking the same way on every cluster node;
* letting users fix "password alone is not sufficient" on BitLocker USB drives without a ticket;
* stopping vendor utilities that block patch installers;
* converting evaluation VMs and activating them through AVMA after the restart;
* turning RMM alerts for clock drift and wrong network profiles into self-healing actions;
* gathering NIC evidence from ESXi hosts for a vendor support case.

## Audience

Windows Server, Hyper-V and RDS administrators, MSP and RMM operators, and virtualization
engineers who are comfortable reading PowerShell before running it.

## Contents

Status vocabulary: **Tested (unit, mocked)** means automated tests exercise the script's logic
with every Windows, Hyper-V or ESXi call stubbed. No script has been run against real systems for
this release.

| Script | Purpose | Testing status |
|---|---|---|
| `scripts/dns-dhcp/Get-DnsQueryClient.ps1` | List clients that query a DNS server, from its debug log | **Tested (unit, mocked)**: 23 Pester tests on synthetic log lines |
| `scripts/dns-dhcp/Export-DhcpServerData.ps1` | Export leases, reservations or MAC filters to CSV | **Tested (unit, mocked)**: 23 tests shared with the import, including the round trip |
| `scripts/dns-dhcp/Import-DhcpServerData.ps1` | Validate and import those CSVs into a DHCP server | **Tested (unit, mocked)**: see above |
| `scripts/rds/Export-RdsLogonDiagnostic.ps1` | Collect an RDS / Group Policy logon diagnostic bundle | **Partially tested**: helper logic unit-tested (14 tests); the collection itself was not executed (needs a domain member) |
| `scripts/rds/Set-GPSvcDebugLogging.ps1` | Turn Group Policy service debug logging on or off | **Tested (unit, mocked)**: 4 tests |
| `scripts/rds/Set-RdpListenerCertificate.ps1` | Validate and bind a certificate to the RDP listener | **Tested (unit, mocked)**: 5 tests |
| `scripts/hyper-v/New-SetSwitchHostNetwork.ps1` | SET vSwitch with management and cluster/live-migration vNICs; refuses to run remotely over the uplinks | **Tested (unit, mocked)**: 23 tests on plan, execution and the remote-session guard |
| `scripts/hyper-v/Set-ClusterMigrationNetwork.ps1` | Name cluster networks, set roles, restrict live migration | **Tested (unit, mocked)**: 4 tests |
| `scripts/bitlocker/Enable-RemovableDriveAutoUnlock.ps1` | Self-service BitLocker auto-unlock for removable drives | **Tested (unit, mocked)**: 15 tests |
| `scripts/maintenance/Stop-DellClientUtility.ps1` | Stop Dell client utilities before patching | **Tested (unit, mocked)**: 11 tests |
| `scripts/maintenance/Convert-ServerEdition.ps1` | DISM edition conversion that removes the key from DISM/CBS logs; separate post-restart activation key step | **Tested (unit, mocked)**: 16 tests. Real DISM behaviour not verified |
| `scripts/rmm/Get-NtpClockDrift.ps1` | RMM monitor: NTP clock offset with warning / critical thresholds | **Tested (unit, mocked)**: 19 tests; the UDP query is mocked |
| `scripts/rmm/Repair-TimeSync.ps1` | Self-healing: start Windows Time and force a resync | **Tested (unit, mocked)**: 5 tests |
| `scripts/rmm/Repair-NetworkProfile.ps1` | Report (default) or, with `-Remediate`, repair a connection that lost the DomainAuthenticated profile | **Tested (unit, mocked)**: 8 tests |
| `scripts/vmware/collect-esxi-nic-diagnostics.sh` | ESXi physical NIC diagnostics collector (POSIX sh) | **Tested (unit, mocked)**: 22 shell tests with mock esxcli, run under dash. Not run on an ESXi host or under BusyBox |
| `docs/tls-certificate-runbook.md` | Keystore key recovery, OpenSSL 3 legacy PKCS#12, chain building, nginx / PFX | Documentation |
| `docs/hyper-v-set-networking.md` | SET design notes and connectivity warning | Documentation |
| `docs/bitlocker-removable-auto-unlock.md` | Why auto-unlock helps, and when it does not | Documentation |
| `docs/dhcp-csv-migration.md` | CSV formats and when to use the built-in XML export instead | Documentation |
| `docs/esxi-nic-diagnostics.md` | Reading the NIC report; physical vs driver counter problems | Documentation |

## Requirements

* Windows PowerShell 5.1 or PowerShell 7 on Windows Server 2016 or later (Windows 10/11 for the
  BitLocker and Dell tools).
* Modules by area: `DnsServer` / `DhcpServer` (RSAT), `Hyper-V`, `FailoverClusters`, `NetAdapter`,
  `NetTCPIP`, `DnsClient`, `BitLocker`, `ScheduledTasks` (all built into Windows Server or RSAT).
* Administrative rights for anything that changes state, and for reading the DNS debug log.
* ESXi 7 or 8 shell access for the VMware collector.

## Installation

Clone or download the repository and copy the scripts you need. Each script is self-contained.
If your execution policy blocks downloaded scripts, review them, then unblock them with
`Unblock-File`.

## Configuration

Everything is set through parameters. Run `Get-Help <script> -Full` for the full list. Examples
of inputs:

* `examples/dns-debug-sample.log`: synthetic DNS debug log.
* `examples/dhcp-leases.example.csv`, `dhcp-reservations.example.csv`,
  `dhcp-filters.example.csv`: CSV formats for the DHCP import.

## Usage

```powershell
# DNS: who still queries this server?
.\scripts\dns-dhcp\Get-DnsQueryClient.ps1 -OutputCsv .\dns-clients.csv

# DHCP: copy reservations to a new server, previewing first
.\scripts\dns-dhcp\Export-DhcpServerData.ps1 -DataType Reservation -ComputerName dhcp01.corp.example.com -Path .\res.csv
.\scripts\dns-dhcp\Import-DhcpServerData.ps1 -DataType Reservation -ComputerName dhcp02.corp.example.com -Path .\res.csv -WhatIf

# RDS: enable gpsvc logging, reproduce, collect, disable
.\scripts\rds\Set-GPSvcDebugLogging.ps1 -Enable
.\scripts\rds\Export-RdsLogonDiagnostic.ps1 -MatchText 'alex.example' -StartTime (Get-Date).AddHours(-1) -Compress
.\scripts\rds\Set-GPSvcDebugLogging.ps1 -Disable

# Hyper-V: show the plan for this node, then run it from the console
$node = @{
    UplinkAdapter = 'NIC1', 'NIC2'; ManagementVlanId = 10; ManagementIPAddress = '192.0.2.11/24'
    ManagementGateway = '192.0.2.1'; ManagementDnsServer = '192.0.2.5'; ClusterVlanId = 20
    ClusterIPAddress = '198.51.100.11/24'
}
.\scripts\hyper-v\New-SetSwitchHostNetwork.ps1 @node -PlanOnly | Format-Table Order, Target, Description
.\scripts\hyper-v\New-SetSwitchHostNetwork.ps1 @node

# RMM monitor and self-healing pairs
.\scripts\rmm\Get-NtpClockDrift.ps1 -Server ntp.corp.example.com -WarningSeconds 2 -CriticalSeconds 30
.\scripts\rmm\Repair-TimeSync.ps1 -Confirm:$false
.\scripts\rmm\Repair-NetworkProfile.ps1                               # monitor (report only)
.\scripts\rmm\Repair-NetworkProfile.ps1 -Remediate -Confirm:$false    # self-healing action

# Edition conversion, then the activation key after the restart
.\scripts\maintenance\Convert-ServerEdition.ps1 -TargetEdition ServerStandard -ProductKey $conversionKey -Restart
.\scripts\maintenance\Convert-ServerEdition.ps1 -InstallActivationKey -ActivationKey $avmaKey
```

```sh
# ESXi: two statistics samples two minutes apart for one NIC
sh /tmp/collect-esxi-nic-diagnostics.sh --nic vmnic3 --interval 120
```

## Examples

Exit codes for automation:

| Script | Exit codes |
|---|---|
| `Get-NtpClockDrift.ps1` | 0 OK, 1 Warning, 2 Critical, 3 Unknown |
| `Repair-TimeSync.ps1` | 0 success, 1 failure |
| `Repair-NetworkProfile.ps1` | 0 domain authenticated / repaired / not domain joined, 1 not domain authenticated / repair failed, 2 unreadable, 3 no DC reachable (no restart done), 4 error |
| `Enable-RemovableDriveAutoUnlock.ps1` | 0 enabled, 1 a drive failed, 10 no eligible drive, 11 OS volume unprotected, 12 error |
| `Convert-ServerEdition.ps1` | 0 success, 1 failure, 2 already on target edition, 3 converted but a log still contains the key |
| `Import-DhcpServerData.ps1` | 0 success, 1 error, 2 at least one row failed |
| `Stop-DellClientUtility.ps1` | 0 success, 1 at least one item could not be stopped |

## Safety

* **State-changing scripts** use `ShouldProcess`: `-WhatIf` previews every change. Disruptive
  ones (`New-SetSwitchHostNetwork`, `Set-ClusterMigrationNetwork`,
  `Enable-RemovableDriveAutoUnlock`, `Convert-ServerEdition`, `Repair-NetworkProfile`,
  `Set-RdpListenerCertificate`) use `ConfirmImpact = 'High'`. They prompt unless you pass
  `-Confirm:$false`, which unattended RMM or self-service runs must do explicitly.
* **Network changes can disconnect you.** Creating a SET switch takes the uplinks' IP
  configuration away. The script refuses to run from a remote session while the uplinks carry IP
  addresses, unless you pass `-Force`. `Repair-NetworkProfile` only reports by default. With
  `-Remediate` it restarts adapters, but only on domain-joined computers that can locate a domain
  controller, and it warns in remote sessions.
* **BitLocker auto-unlock** lets anyone who can sign in to that computer read the drive without
  its password.
* **Edition conversion** restarts the server (with `-Restart`) and cannot be reversed. The script
  removes the product key from the DISM and CBS logs and never stores keys between steps. Keys
  still appear in process command lines (and audit logs, if command-line auditing is enabled), so
  prefer the public generic and AVMA keys. No product keys are included; get them from Microsoft's
  [KMS client key](https://learn.microsoft.com/windows-server/get-started/kms-client-activation-keys)
  and [AVMA](https://learn.microsoft.com/windows-server/get-started/automatic-vm-activation) pages.
* **DHCP lease import** uses a cmdlet Microsoft documents for testing. Prefer reservations or
  `Export-DhcpServer` / `Import-DhcpServer` for full migrations.
* **`Stop-DellClientUtility`** matches conservatively. `-IncludeAnyDellProcess` is broad, so
  review it with `-WhatIf` first. It runs without a confirmation prompt (pre-patch automation), and
  `Stop-Service -Force` also stops dependent services.
* **BitLocker auto-unlock on shared hosts:** any user who can run the action can enable
  auto-unlock for a drive another user unlocked. Do not publish it on RDS hosts.
* **Diagnostic output** (RDS bundle, ESXi report, DNS client lists) contains host names,
  addresses and user names. Handle it as internal data.

## Limitations

* No script has been run against production systems as part of this release. The tests use
  stubs and mocks, so behaviour that depends on real cmdlets, DISM, firmware or ESXi builds may
  differ.
* `Get-DnsQueryClient.ps1` understands the standard debug log packet format and key/value event
  text. Customized or localized log formats may need regex changes.
* The RDS collector runs many external tools. Sections fail softly (recorded as text) when a tool
  is missing.
* The ESXi collector was tested with dash, not BusyBox `ash` on a real host.
* `Convert-ServerEdition.ps1` does not install the activation key automatically at startup.
  Run the `-InstallActivationKey` step after the restart (for example as a post-restart step in
  your deployment tool), so the key is never stored on the machine in between.
* Nothing in this repository is production-ready. Review and test it in your environment.

## Testing status

* **PowerShell:** 170 Pester tests across 7 test files passed in the maintainer's isolated test
  container (no network, PowerShell 7.5). PSScriptAnalyzer (repository settings) reported no
  findings. The CI workflow repeats both checks on every push.
* **Shell:** `collect-esxi-nic-diagnostics.sh` is shellcheck clean and shfmt formatted. The 22
  tests in `tests/esxi/run.sh` pass with mock commands and synthetic logs; the collector runs under
  dash, Ubuntu's `/bin/sh`.

```powershell
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

```sh
shellcheck -x scripts/vmware/*.sh tests/esxi/run.sh tests/esxi/mocks/*
bash tests/esxi/run.sh
```

## AI-assisted development

These tools were developed with AI assistance. An AI assistant generated the initial
implementations iteratively from the maintainer's requirements. The maintainer then consolidated,
refactored, sanitized and tested them. Review every script before you use it in your environment.

## License

[MIT](LICENSE)
