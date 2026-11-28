#Requires -Modules Pester
# Tests for the RMM monitor and self-healing scripts. No network access: the SNTP query is mocked.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Add-CommandStub -Name Get-Service -Definition { [CmdletBinding()] param([string]$Name) $null = $Name }
    Add-CommandStub -Name Set-Service -Definition { [CmdletBinding()] param([string]$Name, [string]$StartupType) $null = $Name, $StartupType }
    Add-CommandStub -Name Start-Service -Definition { [CmdletBinding()] param([string]$Name) $null = $Name }
    Add-CommandStub -Name Restart-Service -Definition { [CmdletBinding()] param([string]$Name, [switch]$Force) $null = $Name, $Force }

    $rmm = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/rmm'
    . (Join-Path -Path $rmm -ChildPath 'Get-NtpClockDrift.ps1')
    . (Join-Path -Path $rmm -ChildPath 'Repair-TimeSync.ps1')
    . (Join-Path -Path $rmm -ChildPath 'Repair-NetworkProfile.ps1')

    function Get-NetConnectionProfile { [CmdletBinding()] param([string]$InterfaceAlias) $null = $InterfaceAlias }
    function Clear-DnsClientCache { [CmdletBinding()] param() }
    function Restart-NetAdapter {
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$Name)
        if ($PSCmdlet.ShouldProcess($Name)) { $null = $Name }
    }

    # Builds an NTP reply whose receive/transmit timestamps equal the given UTC time.
    function Get-TestNtpPacket([datetime]$ServerTime, [byte]$Mode = 4, [byte]$Stratum = 2, [byte]$Leap = 0) {
        $packet = New-Object byte[] 48
        $packet[0] = [byte](($Leap -shl 6) -bor (4 -shl 3) -bor $Mode)
        $packet[1] = $Stratum
        $span = $ServerTime - [datetime]::new(1900, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        [uint64]$seconds = [uint64][Math]::Floor($span.TotalSeconds)
        [uint64]$fraction = [uint64](($span.Ticks % [TimeSpan]::TicksPerSecond) * 4294967296 / [TimeSpan]::TicksPerSecond)
        foreach ($offset in 32, 40) {
            for ($i = 0; $i -lt 4; $i++) {
                $packet[$offset + $i] = [byte](($seconds -shr (8 * (3 - $i))) -band 0xFF)
                $packet[$offset + 4 + $i] = [byte](($fraction -shr (8 * (3 - $i))) -band 0xFF)
            }
        }
        , $packet
    }
}

Describe 'ConvertFrom-NtpTimestamp' {
    It 'decodes the transmit timestamp to UTC within a millisecond' {
        $t = [datetime]::new(2026, 11, 27, 12, 30, 15, 250, [DateTimeKind]::Utc)
        $decoded = ConvertFrom-NtpTimestamp -Packet (Get-TestNtpPacket -ServerTime $t) -Offset 40
        [Math]::Abs(($decoded - $t).TotalMilliseconds) | Should -BeLessThan 1
        $decoded.Kind | Should -Be 'Utc'
    }
    It 'throws on a short packet' {
        { ConvertFrom-NtpTimestamp -Packet ([byte[]]::new(10)) -Offset 40 } | Should -Throw '*too short*'
    }
}

Describe 'Get-NtpOffset' {
    BeforeAll {
        $script:T1 = [datetime]::new(2026, 11, 27, 12, 0, 0, [DateTimeKind]::Utc)
    }
    It 'reports a positive offset when the local clock is ahead' {
        # Local clock 10 s ahead, 100 ms each way, no server processing time.
        $r = Get-NtpOffset -ClientSend $script:T1 -ServerReceive $script:T1.AddSeconds(-9.9) -ServerTransmit $script:T1.AddSeconds(-9.9) -ClientReceive $script:T1.AddSeconds(0.2)
        $r.LocalClockOffsetSeconds | Should -Be 10
        $r.AbsoluteOffsetSeconds | Should -Be 10
        $r.RoundTripMilliseconds | Should -Be 200
    }
    It 'reports a negative offset when the local clock is behind' {
        $r = Get-NtpOffset -ClientSend $script:T1 -ServerReceive $script:T1.AddSeconds(3.05) -ServerTransmit $script:T1.AddSeconds(3.06) -ClientReceive $script:T1.AddSeconds(0.11)
        $r.LocalClockOffsetSeconds | Should -Be -3
        $r.RoundTripMilliseconds | Should -Be 100
    }
}

Describe 'Get-DriftStatus thresholds' {
    It 'classifies <Offset> s as <Status>' -ForEach @(
        @{ Offset = 0.0; Status = 'OK'; Code = 0 }
        @{ Offset = 4.999; Status = 'OK'; Code = 0 }
        @{ Offset = 5.0; Status = 'Warning'; Code = 1 }
        @{ Offset = -5.0; Status = 'Warning'; Code = 1 }
        @{ Offset = 59.9; Status = 'Warning'; Code = 1 }
        @{ Offset = 60.0; Status = 'Critical'; Code = 2 }
        @{ Offset = -3600.0; Status = 'Critical'; Code = 2 }
    ) {
        $s = Get-DriftStatus -OffsetSeconds $Offset -WarningSeconds 5 -CriticalSeconds 60
        $s.Status | Should -Be $Status
        $s.ExitCode | Should -Be $Code
    }
    It 'returns Unknown when the measurement failed' {
        (Get-DriftStatus -OffsetSeconds $null -WarningSeconds 5 -CriticalSeconds 60).ExitCode | Should -Be 3
    }
    It 'rejects a critical threshold below the warning threshold' {
        { Get-DriftStatus -OffsetSeconds 1 -WarningSeconds 10 -CriticalSeconds 5 } | Should -Throw
    }
}

Describe 'Test-NtpResponse' {
    It 'accepts a normal server reply' {
        Test-NtpResponse -Packet (Get-TestNtpPacket -ServerTime ([datetime]::UtcNow)) | Should -BeNullOrEmpty
    }
    It 'rejects a kiss-of-death reply' {
        Test-NtpResponse -Packet (Get-TestNtpPacket -ServerTime ([datetime]::UtcNow) -Stratum 0) | Should -Match 'kiss-of-death'
    }
    It 'rejects an unsynchronized server' {
        Test-NtpResponse -Packet (Get-TestNtpPacket -ServerTime ([datetime]::UtcNow) -Leap 3) | Should -Match 'not synchronized'
    }
    It 'rejects a client-mode packet' {
        Test-NtpResponse -Packet (Get-TestNtpPacket -ServerTime ([datetime]::UtcNow) -Mode 3) | Should -Match 'mode'
    }
}

Describe 'Measure-NtpClockDrift' {
    BeforeEach {
        Mock Get-TimeServiceState { 'Running' }
    }
    It 'returns Warning for a 7 second offset' {
        Mock Invoke-SntpQuery {
            $sent = [datetime]::new(2026, 11, 27, 12, 0, 0, [DateTimeKind]::Utc)
            [pscustomobject]@{ Packet = (Get-TestNtpPacket -ServerTime $sent.AddSeconds(-7)); ClientSend = $sent; ClientReceive = $sent }
        }
        $r = Measure-NtpClockDrift -Server 'ntp.example.com' -WarningSeconds 5 -CriticalSeconds 60
        $r.Status | Should -Be 'Warning'
        $r.ExitCode | Should -Be 1
        $r.LocalClockOffsetSeconds | Should -BeGreaterThan 6.9
        $r.Message | Should -Match 'ahead of'
    }
    It 'returns Unknown with exit code 3 when the query fails' {
        Mock Invoke-SntpQuery { throw 'A connection attempt failed because the connected party did not properly respond' }
        $r = Measure-NtpClockDrift -Server 'ntp.example.com'
        $r.Status | Should -Be 'Unknown'
        $r.ExitCode | Should -Be 3
        $r.Message | Should -Match 'Measurement failed'
    }
}

Describe 'Repair-WindowsTimeSync' {
    BeforeEach {
        Mock Get-Service { [pscustomobject]@{ Name = 'W32Time'; Status = 'Running'; StartType = 'Automatic' } }
        Mock Set-Service { }
        Mock Start-Service { }
        Mock Restart-Service { }
        Mock Start-Sleep { }
    }
    It 'resyncs without touching a healthy service' {
        Mock Invoke-W32tmResync { [pscustomobject]@{ ExitCode = 0; Output = 'The command completed successfully.' } }
        $r = Repair-WindowsTimeSync -Confirm:$false
        $r.Status | Should -Be 'Success'
        Should -Invoke Start-Service -Times 0
        Should -Invoke Restart-Service -Times 0
    }
    It 'enables and starts a disabled, stopped service' {
        Mock Get-Service { [pscustomobject]@{ Name = 'W32Time'; Status = 'Stopped'; StartType = 'Disabled' } }
        Mock Invoke-W32tmResync { [pscustomobject]@{ ExitCode = 0; Output = 'ok' } }
        $r = Repair-WindowsTimeSync -Confirm:$false
        Should -Invoke Set-Service -Times 1 -ParameterFilter { $StartupType -eq 'Automatic' }
        Should -Invoke Start-Service -Times 1
        $r.ExitCode | Should -Be 0
    }
    It 'restarts the service and retries when the first resync fails' {
        $script:attempt = 0
        Mock Invoke-W32tmResync { $script:attempt++; if ($script:attempt -eq 1) { [pscustomobject]@{ ExitCode = 1; Output = 'no time data' } } else { [pscustomobject]@{ ExitCode = 0; Output = 'ok' } } }
        $r = Repair-WindowsTimeSync -Confirm:$false
        Should -Invoke Restart-Service -Times 1
        $r.Status | Should -Be 'Success'
    }
    It 'reports failure when both attempts fail' {
        Mock Invoke-W32tmResync { [pscustomobject]@{ ExitCode = 1; Output = 'no time data' } }
        (Repair-WindowsTimeSync -Confirm:$false).ExitCode | Should -Be 1
    }
    It 'makes no changes with -WhatIf' {
        Mock Get-Service { [pscustomobject]@{ Name = 'W32Time'; Status = 'Stopped'; StartType = 'Disabled' } }
        Mock Invoke-W32tmResync { }
        $r = Repair-WindowsTimeSync -WhatIf
        $r.Status | Should -Be 'WhatIf'
        Should -Invoke Set-Service -Times 0
        Should -Invoke Start-Service -Times 0
        Should -Invoke Invoke-W32tmResync -Times 0
    }
}

Describe 'Network profile monitor and repair' {
    BeforeEach {
        Mock Start-Sleep { }
        Mock Clear-DnsClientCache { }
        Mock Restart-NetAdapter { }
        Mock Get-DomainMembership { [pscustomobject]@{ PartOfDomain = $true; Domain = 'corp.example.com' } }
        Mock Test-DomainControllerReachable { $true }
        Mock Test-RemoteSession { $false }
    }
    It 'Get-NetworkProfileStatus maps profiles to exit codes' {
        (Get-NetworkProfileStatus -ConnectionProfile @([pscustomobject]@{ InterfaceAlias = 'LAN'; NetworkCategory = 'DomainAuthenticated' })).ExitCode | Should -Be 0
        $s = Get-NetworkProfileStatus -ConnectionProfile @(
            [pscustomobject]@{ InterfaceAlias = 'LAN'; NetworkCategory = 'DomainAuthenticated' },
            [pscustomobject]@{ InterfaceAlias = 'LAN2'; NetworkCategory = 'Private' })
        $s.ExitCode | Should -Be 1
        $s.NonDomain | Should -Be @('LAN2')
        (Get-NetworkProfileStatus -ConnectionProfile @()).ExitCode | Should -Be 2
    }
    It 'reports only by default, without changing anything' {
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Public' } }
        $r = Repair-DomainNetworkProfile
        $r.ExitCode | Should -Be 1
        Should -Invoke Restart-NetAdapter -Times 0
        Should -Invoke Clear-DnsClientCache -Times 0
    }
    It 'skips computers that are not domain joined' {
        Mock Get-DomainMembership { [pscustomobject]@{ PartOfDomain = $false; Domain = 'WORKGROUP' } }
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
        $r = Repair-DomainNetworkProfile -Remediate -Confirm:$false
        $r.Status | Should -Be 'NotDomainJoined'
        $r.ExitCode | Should -Be 0
        Should -Invoke Restart-NetAdapter -Times 0
    }
    It 'does not restart adapters when no domain controller can be located' {
        Mock Test-DomainControllerReachable { $false }
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
        $r = Repair-DomainNetworkProfile -Remediate -Confirm:$false
        $r.Status | Should -Be 'DomainUnreachable'
        $r.ExitCode | Should -Be 3
        Should -Invoke Restart-NetAdapter -Times 0
    }
    It 'restarts only the affected adapter with -Remediate and reports success' {
        $script:calls = 0
        Mock Get-NetConnectionProfile {
            $script:calls++
            if ($script:calls -eq 1) { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
            else { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'DomainAuthenticated' } }
        }
        $r = Repair-DomainNetworkProfile -Remediate -Confirm:$false -WaitSeconds 30 -PollSeconds 5 -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Repaired'
        Should -Invoke Restart-NetAdapter -Times 1 -ParameterFilter { $Name -eq 'Ethernet' }
    }
    It 'warns in a remote session before restarting' {
        Mock Test-RemoteSession { $true }
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
        $null = Repair-DomainNetworkProfile -Remediate -Confirm:$false -WaitSeconds 5 -PollSeconds 5 -WarningVariable warnings -WarningAction SilentlyContinue
        ($warnings -join ' ') | Should -Match 'remote session'
    }
    It 'reports failure when the profile does not recover, and a distinct code when the restart fails' {
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
        (Repair-DomainNetworkProfile -Remediate -Confirm:$false -WaitSeconds 10 -PollSeconds 5 -WarningAction SilentlyContinue).ExitCode | Should -Be 1
        Mock Restart-NetAdapter { throw 'Access is denied.' }
        $r = Repair-DomainNetworkProfile -Remediate -Confirm:$false -WarningAction SilentlyContinue
        $r.Status | Should -Be 'RepairError'
        $r.ExitCode | Should -Be 4
    }
    It 'does not restart the adapter with -WhatIf' {
        Mock Get-NetConnectionProfile { [pscustomobject]@{ InterfaceAlias = 'Ethernet'; NetworkCategory = 'Private' } }
        $null = Repair-DomainNetworkProfile -Remediate -WhatIf -WaitSeconds 5 -PollSeconds 5
        Should -Invoke Restart-NetAdapter -Times 0
    }
}
