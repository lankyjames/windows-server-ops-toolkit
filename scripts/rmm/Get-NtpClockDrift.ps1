#Requires -Version 5.1
<#
.SYNOPSIS
    Measures the local clock offset against an NTP server and classifies it against thresholds.

.DESCRIPTION
    Sends a single SNTP (RFC 4330) client request and calculates the clock offset from the four
    timestamps (client send, server receive, server transmit, client receive), so network delay
    is taken into account. Results:

      LocalClockOffsetSeconds   signed; positive means the local clock is AHEAD of the server
      AbsoluteOffsetSeconds     absolute value, used for the thresholds
      Status                    OK, Warning, Critical or Unknown

    Designed as an RMM custom monitor: it writes one result object and sets the exit code
    (0 OK, 1 Warning, 2 Critical, 3 Unknown / measurement failed). It also reports the state of
    the Windows Time service. It is read-only and makes no changes.

.PARAMETER Server
    NTP server name or address. Default time.windows.com. Use your domain's time source (for
    example the PDC emulator) when monitoring domain members.

.PARAMETER Port
    UDP port. Default 123.

.PARAMETER TimeoutMilliseconds
    Receive timeout. Default 5000.

.PARAMETER WarningSeconds
    Absolute offset at or above which the status is Warning. Default 5.

.PARAMETER CriticalSeconds
    Absolute offset at or above which the status is Critical. Default 60. Kerberos tolerates 300
    seconds of skew by default.

.PARAMETER NoExit
    Do not set the process exit code (useful when calling the script from another script).

.EXAMPLE
    .\Get-NtpClockDrift.ps1 -Server ntp.corp.example.com -WarningSeconds 2 -CriticalSeconds 30

.NOTES
    Outbound UDP 123 to the chosen server must be allowed.
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Server = 'time.windows.com',

    [ValidateRange(1, 65535)]
    [int]$Port = 123,

    [ValidateRange(100, 60000)]
    [int]$TimeoutMilliseconds = 5000,

    [ValidateRange(0.001, 86400)]
    [double]$WarningSeconds = 5,

    [ValidateRange(0.001, 86400)]
    [double]$CriticalSeconds = 60,

    [switch]$NoExit
)

Set-StrictMode -Version Latest

$script:NtpEpoch = [datetime]::new(1900, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)

function ConvertFrom-NtpTimestamp {
    <#
    .SYNOPSIS
        Converts the 64-bit NTP timestamp at the given offset of a packet to a UTC DateTime.
    .PARAMETER Packet
        NTP packet bytes.
    .PARAMETER Offset
        Byte offset of the timestamp (24 originate, 32 receive, 40 transmit).
    .EXAMPLE
        ConvertFrom-NtpTimestamp -Packet $response -Offset 40
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [Parameter(Mandatory)][byte[]]$Packet,
        [Parameter(Mandatory)][ValidateSet(24, 32, 40)][int]$Offset
    )

    if ($Packet.Length -lt ($Offset + 8)) { throw "NTP packet is too short ($($Packet.Length) bytes)." }
    [uint64]$seconds = 0
    [uint64]$fraction = 0
    for ($i = 0; $i -lt 4; $i++) {
        $seconds = ($seconds -shl 8) -bor $Packet[$Offset + $i]
        $fraction = ($fraction -shl 8) -bor $Packet[$Offset + 4 + $i]
    }
    $ticks = [int64]($seconds * [TimeSpan]::TicksPerSecond) + [int64](($fraction * [TimeSpan]::TicksPerSecond) / 4294967296)
    return $script:NtpEpoch.AddTicks($ticks)
}

function Get-NtpOffset {
    <#
    .SYNOPSIS
        Calculates the local clock offset and round-trip delay from the four NTP timestamps.
    .DESCRIPTION
        offset = ((T2 - T1) + (T3 - T4)) / 2 is the server time minus local time. The value
        returned in LocalClockOffsetSeconds is its negation (local minus server), so positive
        means the local clock is ahead.
    .PARAMETER ClientSend
        T1, local UTC time the request was sent.
    .PARAMETER ServerReceive
        T2, server UTC time the request arrived.
    .PARAMETER ServerTransmit
        T3, server UTC time the reply was sent.
    .PARAMETER ClientReceive
        T4, local UTC time the reply arrived.
    .EXAMPLE
        Get-NtpOffset -ClientSend $t1 -ServerReceive $t2 -ServerTransmit $t3 -ClientReceive $t4
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$ClientSend,
        [Parameter(Mandatory)][datetime]$ServerReceive,
        [Parameter(Mandatory)][datetime]$ServerTransmit,
        [Parameter(Mandatory)][datetime]$ClientReceive
    )

    $serverMinusLocal = (($ServerReceive - $ClientSend).TotalSeconds + ($ServerTransmit - $ClientReceive).TotalSeconds) / 2
    $delay = ($ClientReceive - $ClientSend).TotalSeconds - ($ServerTransmit - $ServerReceive).TotalSeconds
    [pscustomobject]@{
        LocalClockOffsetSeconds = [Math]::Round(-$serverMinusLocal, 3)
        AbsoluteOffsetSeconds   = [Math]::Round([Math]::Abs($serverMinusLocal), 3)
        RoundTripMilliseconds   = [Math]::Round([Math]::Max($delay, 0) * 1000, 1)
    }
}

function Get-DriftStatus {
    <#
    .SYNOPSIS
        Classifies an offset against warning and critical thresholds. Pure function.
    .PARAMETER OffsetSeconds
        Signed or absolute offset in seconds; the absolute value is compared. $null means the
        measurement failed.
    .PARAMETER WarningSeconds
        Warning threshold.
    .PARAMETER CriticalSeconds
        Critical threshold.
    .EXAMPLE
        Get-DriftStatus -OffsetSeconds -7.5 -WarningSeconds 5 -CriticalSeconds 60
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][Nullable[double]]$OffsetSeconds,
        [Parameter(Mandatory)][double]$WarningSeconds,
        [Parameter(Mandatory)][double]$CriticalSeconds
    )

    if ($CriticalSeconds -lt $WarningSeconds) { throw 'CriticalSeconds must be greater than or equal to WarningSeconds.' }
    if ($null -eq $OffsetSeconds -or [double]::IsNaN([double]$OffsetSeconds)) {
        return [pscustomobject]@{ Status = 'Unknown'; ExitCode = 3 }
    }
    $absolute = [Math]::Abs([double]$OffsetSeconds)
    if ($absolute -ge $CriticalSeconds) { return [pscustomobject]@{ Status = 'Critical'; ExitCode = 2 } }
    if ($absolute -ge $WarningSeconds) { return [pscustomobject]@{ Status = 'Warning'; ExitCode = 1 } }
    return [pscustomobject]@{ Status = 'OK'; ExitCode = 0 }
}

function Test-NtpResponse {
    <#
    .SYNOPSIS
        Validates an SNTP reply and returns an error message, or $null when the reply is usable.
    .PARAMETER Packet
        Reply bytes.
    .EXAMPLE
        Test-NtpResponse -Packet $reply
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Packet)

    if ($Packet.Length -lt 48) { return "Reply is too short ($($Packet.Length) bytes)." }
    $leap = ($Packet[0] -shr 6) -band 0x3
    $mode = $Packet[0] -band 0x7
    $stratum = $Packet[1]
    if ($mode -ne 4 -and $mode -ne 5) { return "Unexpected NTP mode $mode in reply." }
    if ($stratum -eq 0) {
        $code = [System.Text.Encoding]::ASCII.GetString($Packet, 12, 4).Trim([char]0)
        return "Server sent a kiss-of-death reply ($code)."
    }
    if ($leap -eq 3) { return 'Server reports it is not synchronized (leap indicator 3).' }
    $transmitZero = $true
    for ($i = 40; $i -lt 48; $i++) { if ($Packet[$i] -ne 0) { $transmitZero = $false } }
    if ($transmitZero) { return 'Reply has an empty transmit timestamp.' }
    return $null
}

function Invoke-SntpQuery {
    <#
    .SYNOPSIS
        Sends one SNTP request and returns the reply bytes with local send and receive times.
    .PARAMETER Server
        NTP server.
    .PARAMETER Port
        UDP port.
    .PARAMETER TimeoutMilliseconds
        Receive timeout.
    .EXAMPLE
        Invoke-SntpQuery -Server time.windows.com
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Server,
        [int]$Port = 123,
        [int]$TimeoutMilliseconds = 5000
    )

    $request = New-Object byte[] 48
    $request[0] = 0x1B   # LI = 0, version = 3, mode = 3 (client)
    $client = New-Object System.Net.Sockets.UdpClient
    try {
        $client.Client.ReceiveTimeout = $TimeoutMilliseconds
        $client.Connect($Server, $Port)
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $sent = [datetime]::UtcNow
        [void]$client.Send($request, $request.Length)
        $reply = $client.Receive([ref]$remote)
        $received = [datetime]::UtcNow
    }
    finally {
        $client.Close()
    }
    [pscustomobject]@{ Packet = $reply; ClientSend = $sent; ClientReceive = $received }
}

function Get-TimeServiceState {
    <#
    .SYNOPSIS
        Returns the Windows Time service status, or 'NotFound'.
    .EXAMPLE
        Get-TimeServiceState
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $service = Get-Service -Name 'W32Time' -ErrorAction SilentlyContinue
    if ($service) { return [string]$service.Status }
    return 'NotFound'
}

function Measure-NtpClockDrift {
    <#
    .SYNOPSIS
        Queries the server and returns the classified result object.
    .PARAMETER Server
        NTP server.
    .PARAMETER Port
        UDP port.
    .PARAMETER TimeoutMilliseconds
        Receive timeout.
    .PARAMETER WarningSeconds
        Warning threshold.
    .PARAMETER CriticalSeconds
        Critical threshold.
    .EXAMPLE
        Measure-NtpClockDrift -Server time.windows.com -WarningSeconds 5 -CriticalSeconds 60
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Server,
        [int]$Port = 123,
        [int]$TimeoutMilliseconds = 5000,
        [double]$WarningSeconds = 5,
        [double]$CriticalSeconds = 60
    )

    $offset = $null
    $message = $null
    try {
        $query = Invoke-SntpQuery -Server $Server -Port $Port -TimeoutMilliseconds $TimeoutMilliseconds
        $problem = Test-NtpResponse -Packet $query.Packet
        if ($problem) { throw $problem }
        $offset = Get-NtpOffset -ClientSend $query.ClientSend `
            -ServerReceive (ConvertFrom-NtpTimestamp -Packet $query.Packet -Offset 32) `
            -ServerTransmit (ConvertFrom-NtpTimestamp -Packet $query.Packet -Offset 40) `
            -ClientReceive $query.ClientReceive
    }
    catch {
        $message = "Measurement failed: $($_.Exception.Message)"
    }

    $signed = if ($offset) { $offset.LocalClockOffsetSeconds } else { $null }
    $status = Get-DriftStatus -OffsetSeconds $signed -WarningSeconds $WarningSeconds -CriticalSeconds $CriticalSeconds
    if (-not $message) {
        $direction = if ($signed -gt 0) { 'ahead of' } elseif ($signed -lt 0) { 'behind' } else { 'in step with' }
        $message = 'Local clock is {0} s {1} {2} (round trip {3} ms).' -f [Math]::Abs($signed), $direction, $Server, $offset.RoundTripMilliseconds
    }
    [pscustomobject][ordered]@{
        ComputerName            = $env:COMPUTERNAME
        Server                  = $Server
        Status                  = $status.Status
        ExitCode                = $status.ExitCode
        LocalClockOffsetSeconds = $signed
        AbsoluteOffsetSeconds   = if ($offset) { $offset.AbsoluteOffsetSeconds } else { $null }
        RoundTripMilliseconds   = if ($offset) { $offset.RoundTripMilliseconds } else { $null }
        WarningSeconds          = $WarningSeconds
        CriticalSeconds         = $CriticalSeconds
        TimeService             = Get-TimeServiceState
        Message                 = $message
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($CriticalSeconds -lt $WarningSeconds) {
        Write-Error -Message 'CriticalSeconds must be greater than or equal to WarningSeconds.' -ErrorAction Continue
        if (-not $NoExit) { exit 3 }
        return
    }
    $result = Measure-NtpClockDrift -Server $Server -Port $Port -TimeoutMilliseconds $TimeoutMilliseconds `
        -WarningSeconds $WarningSeconds -CriticalSeconds $CriticalSeconds
    $result
    if (-not $NoExit) { exit $result.ExitCode }
}
