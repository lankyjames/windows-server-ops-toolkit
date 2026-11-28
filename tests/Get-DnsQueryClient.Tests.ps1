#Requires -Modules Pester
# Tests run against synthetic log lines only (documentation address ranges).

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/dns-dhcp/Get-DnsQueryClient.ps1')
    $script:SampleLog = Join-Path -Path $PSScriptRoot -ChildPath '../examples/dns-debug-sample.log'
}

Describe 'ConvertFrom-DnsQName' {
    It 'converts length-prefixed labels to a dotted name' {
        ConvertFrom-DnsQName -Name '(3)www(7)example(3)com(0)' | Should -Be 'www.example.com'
    }
    It 'returns the root for (0)' {
        ConvertFrom-DnsQName -Name '(0)' | Should -Be '.'
    }
    It 'returns names that are not in debug notation unchanged' {
        ConvertFrom-DnsQName -Name 'host.example.com' | Should -Be 'host.example.com'
    }
}

Describe 'ConvertTo-ClientAddress' {
    It 'handles <Text>' -ForEach @(
        @{ Text = '192.0.2.5'; Expected = '192.0.2.5' }
        @{ Text = '192.0.2.5:53124'; Expected = '192.0.2.5' }
        @{ Text = '192.0.2.5#53124'; Expected = '192.0.2.5' }
        @{ Text = '[2001:db8::5]:53'; Expected = '2001:db8::5' }
        @{ Text = '2001:db8::5'; Expected = '2001:db8::5' }
        @{ Text = '2001:db8::5#53'; Expected = '2001:db8::5' }
    ) {
        ConvertTo-ClientAddress -Text $Text | Should -Be $Expected
    }
    It 'rejects invalid text' {
        ConvertTo-ClientAddress -Text 'not-an-ip' | Should -BeNullOrEmpty
        ConvertTo-ClientAddress -Text '10.1' | Should -BeNullOrEmpty
        ConvertTo-ClientAddress -Text '999.1.1.1' | Should -BeNullOrEmpty
    }
}

Describe 'ConvertFrom-DnsDebugLogLine' {
    It 'parses a received UDP query' {
        $line = '11/27/2026 9:01:02 AM 0E64 PACKET  000001A2B3C4D5E6 UDP Rcv 192.0.2.25      6e1b   Q [0001   D   NOERROR] A      (3)www(7)example(3)com(0)'
        $r = ConvertFrom-DnsDebugLogLine -Line $line
        $r.ClientIP | Should -Be '192.0.2.25'
        $r.Protocol | Should -Be 'UDP'
        $r.QueryType | Should -Be 'A'
        $r.QueryName | Should -Be 'www.example.com'
        $r.Timestamp | Should -Be '11/27/2026 9:01:02 AM'
    }
    It 'parses a received IPv6 query over TCP' {
        $line = '27.11.2026 09:01:06 0E68 PACKET  000001A2B3C4D900 TCP Rcv 2001:db8::25    0a1e   Q [0001   D   NOERROR] AAAA   (3)app(7)example(3)com(0)'
        $r = ConvertFrom-DnsDebugLogLine -Line $line
        $r.ClientIP | Should -Be '2001:db8::25'
        $r.Protocol | Should -Be 'TCP'
    }
    It 'ignores responses the server sends' {
        $line = '11/27/2026 9:01:02 AM 0E64 PACKET  000001A2B3C4D5E6 UDP Snd 192.0.2.25      6e1b R Q [8081   DR  NOERROR] A      (3)www(7)example(3)com(0)'
        ConvertFrom-DnsDebugLogLine -Line $line | Should -BeNullOrEmpty
    }
    It 'ignores responses received from forwarders' {
        $line = '11/27/2026 9:01:03 AM 0E64 PACKET  000001A2B3C4D600 UDP Rcv 198.51.100.53   91aa R Q [8081   DR  NOERROR] A      (4)mail(7)example(3)net(0)'
        ConvertFrom-DnsDebugLogLine -Line $line | Should -BeNullOrEmpty
    }
    It 'ignores outgoing recursive queries' {
        $line = '11/27/2026 9:01:03 AM 0E64 PACKET  000001A2B3C4D600 UDP Snd 198.51.100.53   91aa   Q [0001   D   NOERROR] A      (4)mail(7)example(3)net(0)'
        ConvertFrom-DnsDebugLogLine -Line $line | Should -BeNullOrEmpty
    }
    It 'parses key/value event text' {
        $r = ConvertFrom-DnsDebugLogLine -Line 'QNAME=host.example.com. QTYPE=AAAA RemoteAddr=192.0.2.77 Port=51000'
        $r.ClientIP | Should -Be '192.0.2.77'
        $r.Format | Should -Be 'KeyValue'
        $r.QueryType | Should -Be 'AAAA'
        $r.QueryName | Should -Be 'host.example.com'
    }
    It 'parses "Remote addr:" with an IPv6 address and port' {
        (ConvertFrom-DnsDebugLogLine -Line 'Remote addr: [2001:db8::9]:5353').ClientIP | Should -Be '2001:db8::9'
    }
    It 'ignores indented detail lines from packet dumps' {
        ConvertFrom-DnsDebugLogLine -Line '    Remote addr 192.0.2.25, port 53124' | Should -BeNullOrEmpty
    }
    It 'ignores header, blank and unrelated lines' {
        ConvertFrom-DnsDebugLogLine -Line '' | Should -BeNullOrEmpty
        ConvertFrom-DnsDebugLogLine -Line 'Message logging key (for packets - other items use a subset of these fields):' | Should -BeNullOrEmpty
        ConvertFrom-DnsDebugLogLine -Line '11/27/2026 9:00:00 AM 0E64 EVENT   The DNS server has started.' | Should -BeNullOrEmpty
    }
}

Describe 'Get-DnsClientSummary' {
    It 'aggregates per client, excludes loopback and listed addresses, and sorts by count' {
        $records = @(
            [pscustomobject]@{ ClientIP = '192.0.2.25'; Protocol = 'UDP'; QueryType = 'A'; QueryName = 'a.example.com'; Timestamp = 't1' }
            [pscustomobject]@{ ClientIP = '192.0.2.25'; Protocol = 'TCP'; QueryType = 'SRV'; QueryName = 'b.example.com'; Timestamp = 't3' }
            [pscustomobject]@{ ClientIP = '192.0.2.26'; Protocol = 'UDP'; QueryType = 'A'; QueryName = 'a.example.com'; Timestamp = 't2' }
            [pscustomobject]@{ ClientIP = '127.0.0.1'; Protocol = 'UDP'; QueryType = 'A'; QueryName = 'localhost'; Timestamp = 't4' }
            [pscustomobject]@{ ClientIP = '192.0.2.99'; Protocol = 'UDP'; QueryType = 'A'; QueryName = 'x.example.com'; Timestamp = 't5' }
        )
        $s = @($records | Get-DnsClientSummary -ExcludeAddress '192.0.2.99')
        $s.Count | Should -Be 2
        $s[0].ClientIP | Should -Be '192.0.2.25'
        $s[0].QueryCount | Should -Be 2
        $s[0].Protocols | Should -Be 'TCP,UDP'
        $s[0].UniqueNames | Should -Be 2
        $s[0].FirstSeen | Should -Be 't1'
        $s[0].LastSeen | Should -Be 't3'
    }
}

Describe 'Invoke-DnsQueryClientReport' {
    BeforeEach {
        Mock Get-LocalIPAddressList { @('192.0.2.53') }
    }
    It 'reports the clients in the synthetic sample log' {
        $result = @(Invoke-DnsQueryClientReport -Path $script:SampleLog)
        $result.ClientIP | Should -Contain '192.0.2.25'
        $result.ClientIP | Should -Contain '192.0.2.26'
        $result.ClientIP | Should -Contain '2001:db8::25'
        $result.ClientIP | Should -Contain '192.0.2.30'
        $result.ClientIP | Should -Not -Contain '198.51.100.53'
        $result.ClientIP | Should -Not -Contain '127.0.0.1'
        ($result | Where-Object ClientIP -eq '192.0.2.25').QueryCount | Should -Be 2
    }
    It 'excludes local addresses unless asked not to' {
        $log = Join-Path -Path $TestDrive -ChildPath 'local.log'
        Set-Content -Path $log -Value '11/27/2026 9:01:02 AM 0E64 PACKET  000001A2B3C4D5E6 UDP Rcv 192.0.2.53      6e1b   Q [0001   D   NOERROR] A      (3)www(7)example(3)com(0)'
        @(Invoke-DnsQueryClientReport -Path $log -WarningAction SilentlyContinue).Count | Should -Be 0
        @(Invoke-DnsQueryClientReport -Path $log -IncludeLocalAddress).Count | Should -Be 1
    }
    It 'throws a helpful error when the log does not exist' {
        { Invoke-DnsQueryClientReport -Path (Join-Path $TestDrive 'missing.log') } | Should -Throw '*debug logging*'
    }
}
