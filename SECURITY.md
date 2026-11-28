# Security policy

## Supported versions

Only the latest release receives fixes.

## Reporting a vulnerability

Please report security problems privately through GitHub's
[private vulnerability reporting](https://docs.github.com/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)
for this repository rather than opening a public issue. Include the affected script, the
version, and steps to reproduce. This is a volunteer-maintained project; responses are best effort.

## Handling output

Several scripts produce output that can contain host names, IP and MAC addresses, user names
and log excerpts (the RDS diagnostic bundle, the ESXi NIC report, DNS client lists, DHCP exports).
Do not attach such output to public issues; reproduce problems with synthetic data instead.

## Scope notes

Scripts that change state (Hyper-V networking, BitLocker, edition conversion, DHCP import,
service and adapter restarts) support `-WhatIf` and prompt for confirmation. Review them before
running them unattended.
