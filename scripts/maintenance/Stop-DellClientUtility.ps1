#Requires -Version 5.1
<#
.SYNOPSIS
    Stops Dell client utilities (services and processes) before patching, so their installers
    are not blocked by running files.

.DESCRIPTION
    Pre-deployment helper for patch automation on Dell client devices. Dell Command | Update,
    Display Manager, Pair, Power Manager, Optimizer, Trusted Device, SupportAssist and similar
    tools often fail to update while they are running.

    Matching is deliberately conservative:
      * services are matched by exact service name, or by a display name that starts with
        "Dell" and contains a known product name;
      * processes are matched by exact process name, or when the file's company is Dell AND its
        product or description contains a known product name;
      * stopping every process signed by Dell requires the -IncludeAnyDellProcess opt-in;
      * core Windows processes and the current PowerShell process are never stopped.

    Services are stopped first. Processes are then asked to close their main window, given a
    grace period, and force-stopped only if they are still running. Every action runs behind
    ShouldProcess; use -WhatIf to list what would be stopped.

.PARAMETER ExtraProcessName
    Additional exact process names (without .exe) to stop.

.PARAMETER ExtraServiceName
    Additional exact service names to stop.

.PARAMETER IncludeAnyDellProcess
    Also stop any process whose file company name starts with "Dell". Broad; review with -WhatIf first.

.PARAMETER SkipServices
    Do not stop services.

.PARAMETER GracePeriodSeconds
    Time between the polite close request and the forced stop. Default 5.

.PARAMETER LogPath
    Optional text log file (appended).

.EXAMPLE
    .\Stop-DellClientUtility.ps1 -WhatIf
    Lists the matching services and processes.

.EXAMPLE
    .\Stop-DellClientUtility.ps1 -LogPath C:\Windows\Temp\Stop-DellClientUtility.log -Confirm:$false
    Unattended pre-patch step.

.NOTES
    Run as administrator or SYSTEM. Stopped services restart at the next boot or when the updated
    package's installer starts them.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [string[]]$ExtraProcessName = @(),
    [string[]]$ExtraServiceName = @(),
    [switch]$IncludeAnyDellProcess,
    [switch]$SkipServices,
    [ValidateRange(0, 120)]
    [int]$GracePeriodSeconds = 5,
    [string]$LogPath
)

Set-StrictMode -Version Latest

$script:DellProcessNames = @(
    'DellCommandUpdate', 'dcu-cli', 'DellUpdate', 'DellUpdateSupportAssistPlugin',
    'DellDisplayManager', 'DDM', 'DDPM', 'DellPeripheralManager',
    'DellPair', 'DellPowerManager', 'DellOptimizer', 'DellOptimizerUI', 'do-cli',
    'DellTrustedDevice', 'DellTrustedDeviceConsole',
    'SupportAssist', 'SupportAssistAgent', 'SupportAssistUI', 'PCDr', 'DellTechHub', 'DellInstrumentation'
)
$script:DellServiceNames = @(
    'DellClientManagementService', 'DellTechHub', 'DellInstrumentation', 'SupportAssistAgent',
    'DellOptimizer', 'DellTrustedDevice', 'DellPowerManager'
)
$script:DellProductPatterns = @(
    'Command | Update', 'Command Update', 'Display Manager', 'Display and Peripheral Manager', 'Peripheral Manager',
    'Pair', 'Power Manager', 'Optimizer', 'Core Services', 'Trusted Device', 'SafeBIOS',
    'SupportAssist', 'TechHub', 'Client Management'
)
$script:ProtectedProcessNames = @(
    'System', 'Idle', 'Registry', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'lsaiso',
    'svchost', 'fontdrvhost', 'dwm', 'explorer', 'powershell', 'pwsh', 'MsMpEng'
)

function Test-TextContainsAny {
    <#
    .SYNOPSIS
        Returns $true when the text contains any of the fragments (case-insensitive).
    .PARAMETER Text
        Text to search.
    .PARAMETER Fragment
        Fragments to look for.
    .EXAMPLE
        Test-TextContainsAny -Text 'Dell Power Manager Service' -Fragment 'Power Manager'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string[]]$Fragment)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    foreach ($f in $Fragment) {
        if ($Text.IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

function Test-DellUtilityProcess {
    <#
    .SYNOPSIS
        Decides whether a process should be stopped. Pure function.
    .PARAMETER Process
        Object with ProcessName, Id, Company, Product and Description properties (Get-Process output).
    .PARAMETER ExtraProcessName
        Additional exact names.
    .PARAMETER IncludeAnyDellProcess
        Match every process whose company starts with Dell.
    .PARAMETER CurrentProcessId
        Process ID that must never match (the running script).
    .EXAMPLE
        Get-Process | Where-Object { Test-DellUtilityProcess -Process $_ }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Process,
        [string[]]$ExtraProcessName = @(),
        [switch]$IncludeAnyDellProcess,
        [int]$CurrentProcessId = $PID
    )

    $name = [string]$Process.ProcessName
    if ($Process.Id -eq $CurrentProcessId) { return $false }
    if ($script:ProtectedProcessNames -contains $name) { return $false }
    if (($script:DellProcessNames + $ExtraProcessName) -contains $name) { return $true }

    $company = if ($Process.PSObject.Properties['Company']) { [string]$Process.Company } else { '' }
    if ($company -notlike 'Dell*') { return $false }
    if ($IncludeAnyDellProcess) { return $true }
    $product = if ($Process.PSObject.Properties['Product']) { [string]$Process.Product } else { '' }
    $description = if ($Process.PSObject.Properties['Description']) { [string]$Process.Description } else { '' }
    return ((Test-TextContainsAny -Text $product -Fragment $script:DellProductPatterns) -or
        (Test-TextContainsAny -Text $description -Fragment $script:DellProductPatterns))
}

function Test-DellUtilityService {
    <#
    .SYNOPSIS
        Decides whether a service should be stopped. Pure function.
    .PARAMETER Service
        Object with Name and DisplayName properties (Get-Service output).
    .PARAMETER ExtraServiceName
        Additional exact service names.
    .EXAMPLE
        Get-Service | Where-Object { Test-DellUtilityService -Service $_ }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Service, [string[]]$ExtraServiceName = @())

    if (($script:DellServiceNames + $ExtraServiceName) -contains [string]$Service.Name) { return $true }
    $display = [string]$Service.DisplayName
    return ($display -like 'Dell*' -and (Test-TextContainsAny -Text $display -Fragment $script:DellProductPatterns))
}

function Write-UtilityLog {
    <#
    .SYNOPSIS
        Writes a message to the verbose stream and, when a path is set, appends it to the log file.
    .PARAMETER Message
        Message text.
    .PARAMETER Path
        Optional log file.
    .EXAMPLE
        Write-UtilityLog -Message 'Starting' -Path $LogPath
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message, [string]$Path)

    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Verbose $line
    if ($Path) { Add-Content -Path $Path -Value $line -Encoding UTF8 }
}

function Stop-DellUtility {
    <#
    .SYNOPSIS
        Stops matching services and processes and returns one result object per item.
    .PARAMETER ExtraProcessName
        Additional exact process names.
    .PARAMETER ExtraServiceName
        Additional exact service names.
    .PARAMETER IncludeAnyDellProcess
        Match every Dell-signed process.
    .PARAMETER SkipServices
        Leave services running.
    .PARAMETER GracePeriodSeconds
        Wait between close request and forced stop.
    .PARAMETER LogPath
        Optional log file.
    .EXAMPLE
        Stop-DellUtility -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [string[]]$ExtraProcessName = @(),
        [string[]]$ExtraServiceName = @(),
        [switch]$IncludeAnyDellProcess,
        [switch]$SkipServices,
        [int]$GracePeriodSeconds = 5,
        [string]$LogPath
    )

    Write-UtilityLog -Message 'Dell utility shutdown started.' -Path $LogPath

    if (-not $SkipServices) {
        $services = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { Test-DellUtilityService -Service $_ -ExtraServiceName $ExtraServiceName } | Sort-Object -Property Name -Unique)
        foreach ($service in $services) {
            $result = [ordered]@{ Type = 'Service'; Name = [string]$service.Name; Id = $null; Action = $null; Detail = [string]$service.DisplayName }
            if ([string]$service.Status -ne 'Running') {
                $result.Action = 'NotRunning'
            }
            elseif ($PSCmdlet.ShouldProcess("$($service.DisplayName) [$($service.Name)]", 'Stop service')) {
                try {
                    Stop-Service -Name $service.Name -Force -ErrorAction Stop
                    $result.Action = 'Stopped'
                }
                catch {
                    $result.Action = 'Failed'
                    $result.Detail = $_.Exception.Message
                }
            }
            else {
                $result.Action = 'WhatIf'
            }
            Write-UtilityLog -Message "Service $($result.Name): $($result.Action)" -Path $LogPath
            [pscustomobject]$result
        }
    }

    $processes = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { Test-DellUtilityProcess -Process $_ -ExtraProcessName $ExtraProcessName -IncludeAnyDellProcess:$IncludeAnyDellProcess } |
            Sort-Object -Property Id -Unique)
    $pending = New-Object System.Collections.Generic.List[object]
    foreach ($process in $processes) {
        $target = "$($process.ProcessName) (PID $($process.Id))"
        if ($PSCmdlet.ShouldProcess($target, 'Close, then force-stop if still running')) {
            try { $null = $process.CloseMainWindow() } catch { Write-Verbose "CloseMainWindow failed for ${target}: $($_.Exception.Message)" }
            $pending.Add($process)
        }
        else {
            Write-UtilityLog -Message "Process ${target}: WhatIf" -Path $LogPath
            [pscustomobject]@{ Type = 'Process'; Name = [string]$process.ProcessName; Id = $process.Id; Action = 'WhatIf'; Detail = [string]$process.Product }
        }
    }
    if ($pending.Count -gt 0 -and $GracePeriodSeconds -gt 0) { Start-Sleep -Seconds $GracePeriodSeconds }

    foreach ($process in $pending) {
        $result = [ordered]@{ Type = 'Process'; Name = [string]$process.ProcessName; Id = $process.Id; Action = $null; Detail = [string]$process.Product }
        $still = Get-Process -Id $process.Id -ErrorAction SilentlyContinue
        if (-not $still) {
            $result.Action = 'Closed'
        }
        else {
            try {
                Stop-Process -Id $process.Id -Force -ErrorAction Stop
                $result.Action = 'Stopped'
            }
            catch {
                $result.Action = 'Failed'
                $result.Detail = $_.Exception.Message
            }
        }
        Write-UtilityLog -Message "Process $($result.Name) (PID $($result.Id)): $($result.Action)" -Path $LogPath
        [pscustomobject]$result
    }
    Write-UtilityLog -Message 'Dell utility shutdown finished.' -Path $LogPath
}

if ($MyInvocation.InvocationName -ne '.') {
    $results = @(Stop-DellUtility -ExtraProcessName $ExtraProcessName -ExtraServiceName $ExtraServiceName `
            -IncludeAnyDellProcess:$IncludeAnyDellProcess -SkipServices:$SkipServices -GracePeriodSeconds $GracePeriodSeconds -LogPath $LogPath)
    $results
    # A failure to stop one utility should not block patching; report it through the exit code.
    if (@($results | Where-Object Action -eq 'Failed').Count -gt 0) { exit 1 }
    exit 0
}
