#Requires -Version 5.1
<#
.SYNOPSIS
    Turns Group Policy service (gpsvc) debug logging on or off.

.DESCRIPTION
    -Enable sets HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Diagnostics\GPSvcDebugLevel to
    0x30002 and creates %SystemRoot%\debug\usermode, so the Group Policy service writes a detailed
    log to %SystemRoot%\debug\usermode\gpsvc.log. Reproduce the problem (log off and on, or run
    gpupdate), then collect the log, for example with Export-RdsLogonDiagnostic.ps1.

    -Disable removes the value again. Leave debug logging off when you are not troubleshooting:
    the log grows and can contain user and computer names.

    Both actions run behind ShouldProcess and report the value before and after.

.PARAMETER Enable
    Turn debug logging on.

.PARAMETER Disable
    Turn debug logging off.

.EXAMPLE
    .\Set-GPSvcDebugLogging.ps1 -Enable

.EXAMPLE
    .\Set-GPSvcDebugLogging.ps1 -Disable

.NOTES
    Requires administrative rights. The change takes effect for the next policy processing cycle.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Enable')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Enable')]
    [switch]$Enable,

    [Parameter(Mandatory, ParameterSetName = 'Disable')]
    [switch]$Disable
)

Set-StrictMode -Version Latest

$script:DiagnosticsKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Diagnostics'
$script:ValueName = 'GPSvcDebugLevel'
$script:DebugValue = 0x30002

function Get-GPSvcDebugLevel {
    <#
    .SYNOPSIS
        Returns the current GPSvcDebugLevel value, or $null when it is not set.
    .EXAMPLE
        Get-GPSvcDebugLevel
    #>
    [CmdletBinding()]
    param()

    try { (Get-ItemProperty -Path $script:DiagnosticsKey -Name $script:ValueName -ErrorAction Stop).$($script:ValueName) }
    catch { $null }
}

function Set-GPSvcDebugLevel {
    <#
    .SYNOPSIS
        Enables or disables gpsvc debug logging and returns the before/after values.
    .PARAMETER State
        On or Off.
    .EXAMPLE
        Set-GPSvcDebugLevel -State On
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('On', 'Off')][string]$State)

    $before = Get-GPSvcDebugLevel
    $format = { param($v) if ($null -eq $v) { 'not set' } else { '0x{0:X}' -f [int]$v } }
    if ($State -eq 'On') {
        if ($PSCmdlet.ShouldProcess("$($script:DiagnosticsKey)\$($script:ValueName)", "Set to 0x$('{0:X}' -f $script:DebugValue) (was $(& $format $before))")) {
            $logFolder = Join-Path -Path $env:SystemRoot -ChildPath 'debug\usermode'
            if (-not (Test-Path -LiteralPath $logFolder)) { New-Item -Path $logFolder -ItemType Directory -Force | Out-Null }
            if (-not (Test-Path -Path $script:DiagnosticsKey)) { New-Item -Path $script:DiagnosticsKey -Force | Out-Null }
            New-ItemProperty -Path $script:DiagnosticsKey -Name $script:ValueName -PropertyType DWord -Value $script:DebugValue -Force | Out-Null
        }
    }
    elseif ($null -ne $before) {
        if ($PSCmdlet.ShouldProcess("$($script:DiagnosticsKey)\$($script:ValueName)", "Remove value (was $(& $format $before))")) {
            Remove-ItemProperty -Path $script:DiagnosticsKey -Name $script:ValueName -ErrorAction Stop
        }
    }
    $after = Get-GPSvcDebugLevel
    [pscustomobject]@{ Setting = $script:ValueName; Before = & $format $before; After = & $format $after }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        $state = if ($Disable) { 'Off' } else { 'On' }
        Set-GPSvcDebugLevel -State $state
        if ($Enable) { Write-Verbose "Reproduce the issue, then collect $env:SystemRoot\debug\usermode\gpsvc.log. Run with -Disable afterwards." }
    }
    catch {
        Write-Error -Message "Unable to change gpsvc debug logging: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
