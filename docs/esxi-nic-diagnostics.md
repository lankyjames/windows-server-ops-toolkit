# ESXi physical NIC diagnostics

Background for `scripts/vmware/collect-esxi-nic-diagnostics.sh`.

## When to use it

Monitoring reports packet drops, errors, a "failed" NIC status or unrealistic throughput on a
vmnic, and the network team sees nothing wrong on the switch ports. The collector gathers
everything needed to tell a physical problem apart from a driver or telemetry problem, in one
file you can attach to a support case.

## Running it

Enable SSH or the ESXi Shell temporarily, copy the script to the host (for example to `/tmp`),
and run:

```sh
sh /tmp/collect-esxi-nic-diagnostics.sh --nic vmnic3 --interval 120
```

The report is written to `/tmp/esxi-nic-diag-<host>-<timestamp>.txt`. Copy it off the host,
delete the script and report from `/tmp`, and disable SSH again.

`--dry-run` lists the commands without running them. All commands are read-only.

## Reading the report

* **Statistics delta.** The two samples are compared counter by counter. Increasing dropped,
  error, CRC, FIFO, missed or frame counters are flagged.
* **Link events.** Real cable, optic or switch problems normally leave link down/up entries in
  `vmkernel.log` and uplink redundancy messages in `vobd.log`.
* **Impossible counters.** If the packet or byte counters rise by implausible amounts, `hostd.log`
  repeatedly shows `Error stats for pnic`, and there are no link events, suspect the NIC driver's
  statistics reporting rather than the network. Some driver versions have reported wrong
  counters. Compare the driver VIB and firmware versions in the report with the VMware
  Compatibility Guide and the NIC vendor's knowledge base, then update or roll back to a
  certified driver/firmware pair on one host first.
* **Compare hosts.** Run the collector on an affected host and an unaffected one. Differences in
  ESXi build, driver VIB or firmware are often the quickest lead.

## Notes

* ESXi ships BusyBox `ash`, not bash. The script is POSIX `sh` for that reason.
* Rotated logs (`vmkernel.0.gz`, ...) are searched as well. The default log directory is
  `/var/run/log`, falling back to `/var/log`.
* The report contains host names, MAC addresses and log excerpts. Treat it as internal data.
