#Requires -Version 5.1
<#
.SYNOPSIS
    Lists the clients that send DNS queries to a Windows DNS server, based on its debug log.

.DESCRIPTION
    Parses one or more Windows DNS Server debug log files (dns.log) and reports every source
    address that sent the server a query, with query counts, protocols, query types, and first
    and last seen timestamps.

    Use it before you decommission or re-address a DNS server, to find clients that still
    point at it.

    Two line formats are recognised:
      * Packet summary lines written by DNS debug logging, for example
        "<date> <time> 0E64 PACKET  000001A2B3C4D5E6 UDP Rcv 192.0.2.25  6e1b   Q [0001   D   NOERROR] A  (3)www(7)example(3)com(0)"
        Only received queries are counted ("Rcv" without the "R" response flag), so replies
        from forwarders and root servers are not mistaken for clients.
      * Key/value text such as "RemoteAddr=192.0.2.25" or "Remote addr: 192.0.2.25", as found
        in exported DNS Server audit/analytic events.

    Detailed packet dumps (the multi-line "Remote addr ..., port ..." blocks) repeat the summary
    line and are ignored to avoid double counting.

    The server's own addresses and loopback addresses are excluded by default.

.PARAMETER Path
    One or more debug log files. Wildcards are allowed. Defaults to
    %SystemRoot%\System32\dns\dns.log.

.PARAMETER ExcludeAddress
    Additional client addresses to leave out (for example, monitoring systems).

.PARAMETER IncludeLocalAddress
    Do not exclude the local computer's own IP addresses.

.PARAMETER OutputCsv
    Optional path for a CSV export of the results.

.EXAMPLE
    .\Get-DnsQueryClient.ps1
    Parses the default debug log and lists clients by query count.

.EXAMPLE
    .\Get-DnsQueryClient.ps1 -Path D:\Logs\dns*.log -ExcludeAddress 192.0.2.10 -OutputCsv .\dns-clients.csv

.NOTES
    Enable debug logging first (DNS Manager > server Properties > Debug Logging, with "Log packets
    for debugging", "Incoming", "Queries/Transfers" and "UDP"/"TCP" selected). Debug logging adds
    load and the log can grow quickly. Set a maximum file size and turn it off when you have
    enough data. Reading the log requires administrative rights on the DNS server.
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$Path = @("$(if ($env:SystemRoot) { $env:SystemRoot } else { 'C:\Windows' })\System32\dns\dns.log"),

    [string[]]$ExcludeAddress = @(),

    [switch]$IncludeLocalAddress,

    [string]$OutputCsv
)

Set-StrictMode -Version Latest

$script:PacketLinePattern = [regex]::new(
    '^(?<ts>.*?)\s+(?<thread>[0-9A-Fa-f]{3,8})\s+PACKET\s+(?<ctx>[0-9A-Fa-f]+)\s+(?<proto>UDP|TCP)\s+(?<dir>Rcv|Snd)\s+' +
    '(?<ip>[0-9A-Fa-f:.]+)\s+(?<xid>[0-9A-Fa-f]{1,4})\s+(?<qr>R\s+)?(?<op>[QNU?])\s+\[(?<flags>[^\]]*)\]\s+(?<qtype>\S+)\s+(?<qname>\S+)',
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

$script:KeyValuePattern = [regex]::new(
    '\bRemote\s*Addr(?:ess)?\s*[=:]\s*(?<token>[^\s,;]+)',
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

function ConvertFrom-DnsQName {
    <#
    .SYNOPSIS
        Converts the DNS debug log name notation "(3)www(7)example(3)com(0)" to "www.example.com".
    .PARAMETER Name
        Name as written in the debug log.
    .EXAMPLE
        ConvertFrom-DnsQName -Name '(3)www(7)example(3)com(0)'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    if ($Name -notmatch '^\(\d+\)') { return $Name }
    $labels = [regex]::Matches($Name, '\((\d+)\)([^()]*)') |
        ForEach-Object { $_.Groups[2].Value } |
        Where-Object { $_ -ne '' }
    if (-not $labels) { return '.' }
    return ($labels -join '.')
}

function Test-IPAddressText {
    <#
    .SYNOPSIS
        Returns $true when the text is a valid IPv4 or IPv6 address.
    .PARAMETER Text
        Candidate address.
    .EXAMPLE
        Test-IPAddressText -Text '192.0.2.1'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Text, [ref]$parsed)) { return $false }
    if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        # TryParse accepts shorthand such as "10.1"; require four dotted octets.
        return ($Text -match '^\d{1,3}(\.\d{1,3}){3}$')
    }
    return $true
}

function ConvertTo-ClientAddress {
    <#
    .SYNOPSIS
        Extracts an IP address from text that may carry brackets or a port ("[2001:db8::5]:53",
        "192.0.2.5:53", "192.0.2.5#53"). Returns $null when no valid address is found.
    .PARAMETER Text
        Address token.
    .EXAMPLE
        ConvertTo-ClientAddress -Text '[2001:db8::5]:5353'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $candidate = $Text.Trim()
    if ($candidate -match '^\[(?<a>[^\]]+)\](?:[:#]\d+)?$') { $candidate = $Matches['a'] }
    elseif ($candidate -match '^(?<a>\d{1,3}(?:\.\d{1,3}){3})(?:[:#]\d+)?$') { $candidate = $Matches['a'] }
    elseif ($candidate -match '^(?<a>[0-9A-Fa-f:.]+)#\d+$') { $candidate = $Matches['a'] }
    if (Test-IPAddressText -Text $candidate) { return $candidate }
    return $null
}

function ConvertFrom-DnsDebugLogLine {
    <#
    .SYNOPSIS
        Parses one DNS debug log line. Returns $null for lines that are not client queries.
    .PARAMETER Line
        A single line of the log.
    .EXAMPLE
        ConvertFrom-DnsDebugLogLine -Line $line
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)

    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }

    $m = $script:PacketLinePattern.Match($Line)
    if ($m.Success) {
        $isResponse = $m.Groups['qr'].Success
        if ($m.Groups['dir'].Value -ne 'Rcv' -or $isResponse) { return $null }
        $ip = $m.Groups['ip'].Value
        if (-not (Test-IPAddressText -Text $ip)) { return $null }
        return [pscustomobject]@{
            Format    = 'Packet'
            Timestamp = $m.Groups['ts'].Value.Trim()
            Protocol  = $m.Groups['proto'].Value.ToUpperInvariant()
            ClientIP  = $ip
            Opcode    = $m.Groups['op'].Value
            QueryType = $m.Groups['qtype'].Value
            QueryName = ConvertFrom-DnsQName -Name $m.Groups['qname'].Value
        }
    }

    # Lines from detailed packet dumps start with whitespace and repeat the summary line.
    if ($Line -match '^\s+Remote addr') { return $null }

    $kv = $script:KeyValuePattern.Match($Line)
    if ($kv.Success) {
        $ip = ConvertTo-ClientAddress -Text $kv.Groups['token'].Value
        if (-not $ip) { return $null }
        $qtype = if ($Line -match '\bQTYPE\s*[=:]\s*(?<t>\w+)') { $Matches['t'] } else { $null }
        $qname = if ($Line -match '\bQNAME\s*[=:]\s*(?<n>[^\s,;]+)') { $Matches['n'].TrimEnd('.') } else { $null }
        return [pscustomobject]@{
            Format    = 'KeyValue'
            Timestamp = $null
            Protocol  = $null
            ClientIP  = $ip
            Opcode    = $null
            QueryType = $qtype
            QueryName = $qname
        }
    }
    return $null
}

function Get-DnsClientSummary {
    <#
    .SYNOPSIS
        Aggregates parsed query records per client address.
    .PARAMETER Record
        Output of ConvertFrom-DnsDebugLogLine.
    .PARAMETER ExcludeAddress
        Addresses to leave out. Loopback addresses are always excluded.
    .EXAMPLE
        $records | Get-DnsClientSummary -ExcludeAddress 192.0.2.53
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(ValueFromPipeline)][AllowNull()][pscustomobject[]]$Record,
        [string[]]$ExcludeAddress = @()
    )

    begin {
        $excluded = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($a in @($ExcludeAddress) + @('127.0.0.1', '::1')) { if ($a) { [void]$excluded.Add($a) } }
        $clients = @{}
    }
    process {
        foreach ($r in $Record) {
            if ($null -eq $r -or $excluded.Contains($r.ClientIP)) { continue }
            if (-not $clients.ContainsKey($r.ClientIP)) {
                $clients[$r.ClientIP] = [pscustomobject]@{
                    Count     = 0
                    Protocols = New-Object 'System.Collections.Generic.HashSet[string]'
                    Types     = @{}
                    Names     = @{}
                    First     = $r.Timestamp
                    Last      = $r.Timestamp
                }
            }
            $c = $clients[$r.ClientIP]
            $c.Count++
            if ($r.Protocol) { [void]$c.Protocols.Add($r.Protocol) }
            if ($r.QueryType) { $c.Types[$r.QueryType] = 1 + [int]$c.Types[$r.QueryType] }
            if ($r.QueryName) { $c.Names[$r.QueryName] = 1 + [int]$c.Names[$r.QueryName] }
            if ($r.Timestamp) {
                if (-not $c.First) { $c.First = $r.Timestamp }
                $c.Last = $r.Timestamp
            }
        }
    }
    end {
        $summary = foreach ($ip in $clients.Keys) {
            $c = $clients[$ip]
            [pscustomobject][ordered]@{
                ClientIP     = $ip
                QueryCount   = $c.Count
                Protocols    = (@($c.Protocols) | Sort-Object) -join ','
                QueryTypes   = (($c.Types.GetEnumerator() | Sort-Object -Property Value -Descending | ForEach-Object { '{0}({1})' -f $_.Key, $_.Value }) -join ' ')
                UniqueNames  = $c.Names.Count
                TopNames     = (($c.Names.GetEnumerator() | Sort-Object -Property Value -Descending | Select-Object -First 3 | ForEach-Object { $_.Key }) -join ', ')
                FirstSeen    = $c.First
                LastSeen     = $c.Last
            }
        }
        $summary | Sort-Object -Property @{ Expression = 'QueryCount'; Descending = $true }, @{ Expression = 'ClientIP'; Descending = $false }
    }
}

function Get-LocalIPAddressList {
    <#
    .SYNOPSIS
        Returns the local computer's IP addresses, or an empty list when they cannot be read.
    .EXAMPLE
        Get-LocalIPAddressList
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    try {
        return [string[]]@(Get-NetIPAddress -ErrorAction Stop | ForEach-Object { ($_.IPAddress -split '%')[0] })
    }
    catch {
        Write-Verbose "Unable to read local IP addresses: $($_.Exception.Message)"
        return [string[]]@()
    }
}

function Invoke-DnsQueryClientReport {
    <#
    .SYNOPSIS
        Reads the log files and returns the per-client summary.
    .PARAMETER Path
        Log files (wildcards allowed).
    .PARAMETER ExcludeAddress
        Addresses to exclude.
    .PARAMETER IncludeLocalAddress
        Do not exclude the local computer's own addresses.
    .EXAMPLE
        Invoke-DnsQueryClientReport -Path .\dns.log
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [string[]]$ExcludeAddress = @(),
        [switch]$IncludeLocalAddress
    )

    $files = @(foreach ($p in $Path) { Get-Item -Path $p -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } })
    if ($files.Count -eq 0) {
        throw "No log file found at '$($Path -join "', '")'. Check that DNS debug logging is enabled and the path is correct."
    }

    $exclude = @($ExcludeAddress)
    if (-not $IncludeLocalAddress) { $exclude += Get-LocalIPAddressList }

    $lineCount = 0
    $records = New-Object System.Collections.Generic.List[object]
    foreach ($file in $files) {
        Write-Verbose "Parsing $($file.FullName)"
        Get-Content -LiteralPath $file.FullName -ReadCount 2000 | ForEach-Object {
            foreach ($line in $_) {
                $lineCount++
                $r = ConvertFrom-DnsDebugLogLine -Line $line
                if ($r) { $records.Add($r) }
            }
        }
    }
    Write-Verbose ('Scanned {0:N0} lines and found {1:N0} client queries.' -f $lineCount, $records.Count)
    if ($records.Count -eq 0) {
        Write-Warning 'No client queries found. Make sure debug logging records incoming query packets.'
        return
    }
    $records | Get-DnsClientSummary -ExcludeAddress $exclude
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        $results = @(Invoke-DnsQueryClientReport -Path $Path -ExcludeAddress $ExcludeAddress -IncludeLocalAddress:$IncludeLocalAddress)
        if ($OutputCsv -and $results.Count -gt 0) {
            $results | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8
            Write-Verbose "Results written to $OutputCsv"
        }
        $results
    }
    catch {
        Write-Error -Message "DNS client report failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
