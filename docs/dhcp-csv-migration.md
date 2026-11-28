# Moving DHCP data with CSV files

Background for `scripts/dns-dhcp/Export-DhcpServerData.ps1` and `Import-DhcpServerData.ps1`.

## When to use these scripts

| Goal | Better tool |
|---|---|
| Move a whole DHCP server (scopes, options, reservations, leases) | `Export-DhcpServer` / `Import-DhcpServer` (XML, built in) |
| Copy only reservations, or a MAC allow/deny list, between servers | These scripts |
| Review or edit records in a spreadsheet before importing | These scripts |
| Seed a MAC filter list from an inventory spreadsheet | `Import-DhcpServerData.ps1 -DataType Filter` with a hand-made CSV |

## CSV formats

The export and import scripts share one schema per data type. Required columns are in bold:

| Data type | Columns |
|---|---|
| Lease | **ScopeId**, **IPAddress**, **ClientId**, HostName, **AddressState**, LeaseExpiryTime, Description |
| Reservation | **ScopeId**, **IPAddress**, **ClientId**, Name, Description, Type |
| Filter | **MacAddress**, Description, List |

Samples with fictional data are in `examples/dhcp-*.example.csv`.

* `ClientId` and `MacAddress` accept `00-00-5E-00-53-01`, `00:00:5e:00:53:01`,
  `0000.5e00.5301` or `00005E005301`. Values are normalized to the dash form.
* `AddressState` must be one of `Active`, `Declined`, `Expired`, `ActiveReservation` or
  `InactiveReservation` (the values `Add-DhcpServerv4Lease` accepts). Leases in other states (for
  example `Offered`) are skipped and reported.
* `LeaseExpiryTime` is written in ISO 8601 round-trip format so that it imports the same way
  under any regional settings.

## The AddressState problem these scripts fix

A common one-liner exports leases with
`Select-Object ScopeId, IPAddress, ClientId, Hostname, Description, LeaseExpiryTime`. That
leaves out `AddressState`, but an import loop that requires `AddressState` then rejects every row,
and an import without validation passes empty values to `Add-DhcpServerv4Lease`. Here, the
export always writes every required column. The import checks the header first and stops with a
clear message (naming the missing column) before it touches the server.

## Lease import caveat

Microsoft's cmdlet reference says `Add-DhcpServerv4Lease` "is only supported for DHCP server
service that runs on Windows Server 2012" and "is for testing purposes only"
([Add-DhcpServerv4Lease](https://learn.microsoft.com/powershell/module/dhcpserver/add-dhcpserverv4lease)). Imported leases only
reproduce what the old server had handed out. Clients renew against the new server as normal.
For devices that must keep their address, import reservations instead.
