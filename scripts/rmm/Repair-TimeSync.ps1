#Requires -Version 5.1
<#
.SYNOPSIS
    Self-healing action for clock drift: makes sure Windows Time is running and forces a resync.

.DESCRIPTION
    Intended as the remediation step paired with Get-NtpClockDrift.ps1 in an RMM policy.

      1. If the Windows Time (W32Time) service is disabled, set it to Automatic (Delayed Start is
         not used so the service is available immediately).
      2. If the service is not running, start it.
      3. Run "w32tm /resync" (with /rediscover unless -NoRediscover is used).
      4. If the resync fails and -NoServiceRestart is not used, restart the service and try once more.

    Every change goes through ShouldProcess, so -WhatIf shows the plan. Returns a result object and
    exit code 0 (success) or 1 (failure).

.PARAMETER NoRediscover
    Run "w32tm /resync" without /rediscover.

.PARAMETER NoServiceRestart
    Do not restart W32Time when the first resync attempt fails.

.PARAMETER SettleSeconds
    Seconds to wait after starting or restarting the service before resyncing. Default 5.

.EXAMPLE
    .\Repair-TimeSync.ps1 -WhatIf

.EXAMPLE
    .\Repair-TimeSync.ps1 -Verbose

.NOTES
    Requires administrative rights (or SYSTEM through an RMM agent). On domain members the time
    source comes from the domain hierarchy; this script does not change the configured source.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [switch]$NoRediscover,
    [switch]$NoServiceRestart,
    [ValidateRange(0, 120)]
    [int]$SettleSeconds = 5
)

Set-StrictMode -Version Latest

function Invoke-W32tmResync {
    <#
    .SYNOPSIS
        Runs w32tm /resync and returns its exit code and output.
    .PARAMETER Rediscover
        Add /rediscover.
    .EXAMPLE
        Invoke-W32tmResync -Rediscover
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$Rediscover)

    $arguments = @('/resync')
    if ($Rediscover) { $arguments += '/rediscover' }
    $output = & w32tm.exe @arguments 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (@($output) -join ' ').Trim() }
}

function Repair-WindowsTimeSync {
    <#
    .SYNOPSIS
        Performs the repair steps and returns a result object.
    .PARAMETER NoRediscover
        Run resync without /rediscover.
    .PARAMETER NoServiceRestart
        Skip the restart-and-retry step.
    .PARAMETER SettleSeconds
        Wait after starting the service.
    .EXAMPLE
        Repair-WindowsTimeSync -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [switch]$NoRediscover,
        [switch]$NoServiceRestart,
        [int]$SettleSeconds = 5
    )

    $steps = New-Object System.Collections.Generic.List[string]
    $status = 'Failed'
    try {
        $service = Get-Service -Name 'W32Time' -ErrorAction Stop
        $steps.Add("W32Time before: Status=$($service.Status); StartType=$($service.StartType)")

        if ([string]$service.StartType -eq 'Disabled') {
            if ($PSCmdlet.ShouldProcess('W32Time', 'Set startup type to Automatic')) {
                Set-Service -Name 'W32Time' -StartupType Automatic -ErrorAction Stop
                $steps.Add('Startup type changed from Disabled to Automatic.')
            }
        }
        if ([string]$service.Status -ne 'Running') {
            if ($PSCmdlet.ShouldProcess('W32Time', 'Start service')) {
                Start-Service -Name 'W32Time' -ErrorAction Stop
                Start-Sleep -Seconds $SettleSeconds
                $steps.Add('Service started.')
            }
        }

        if (-not $PSCmdlet.ShouldProcess('Windows Time', 'Force resynchronization (w32tm /resync)')) {
            return [pscustomobject]@{ Status = 'WhatIf'; ExitCode = 0; Steps = [string[]]$steps }
        }
        $resync = Invoke-W32tmResync -Rediscover:(-not $NoRediscover)
        $steps.Add("Resync exit code $($resync.ExitCode): $($resync.Output)")

        if ($resync.ExitCode -ne 0 -and -not $NoServiceRestart) {
            if ($PSCmdlet.ShouldProcess('W32Time', 'Restart service and retry resync')) {
                Restart-Service -Name 'W32Time' -Force -ErrorAction Stop
                Start-Sleep -Seconds $SettleSeconds
                $resync = Invoke-W32tmResync -Rediscover:(-not $NoRediscover)
                $steps.Add("Retry after restart, exit code $($resync.ExitCode): $($resync.Output)")
            }
        }
        if ($resync.ExitCode -eq 0) { $status = 'Success' }
    }
    catch {
        $steps.Add("Error: $($_.Exception.Message)")
    }
    [pscustomobject]@{
        Status   = $status
        ExitCode = if ($status -eq 'Success') { 0 } else { 1 }
        Steps    = [string[]]$steps
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $result = Repair-WindowsTimeSync -NoRediscover:$NoRediscover -NoServiceRestart:$NoServiceRestart -SettleSeconds $SettleSeconds
    $result.Steps | ForEach-Object { Write-Verbose $_ }
    $result
    exit $result.ExitCode
}
