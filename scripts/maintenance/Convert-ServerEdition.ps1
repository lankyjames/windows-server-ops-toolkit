#Requires -Version 5.1
<#
.SYNOPSIS
    Converts a Windows Server installation to another edition with DISM, and installs an activation
    key (for example an AVMA key) in a separate step after the restart, without leaving keys behind.

.DESCRIPTION
    Typical use: a new virtual machine built from evaluation media needs to become Standard or
    Datacenter, then activate through Automatic Virtual Machine Activation (AVMA) on a Datacenter
    Hyper-V host.

      1. -ListTargetEdition reports the current edition and the editions DISM can convert to.
      2. -TargetEdition / -ProductKey runs
         "DISM /Online /Set-Edition:<edition> /ProductKey:<key> /AcceptEula /Quiet /NoRestart".
         Afterwards the script removes the product key from the DISM and CBS log files under
         %SystemRoot%\Logs. If a log cannot be cleaned (for example because it is in use), the
         script reports it. With -Restart it then restarts the computer.
      3. After the restart, run the script again with -InstallActivationKey -ActivationKey <key>,
         for example as the post-restart step of your deployment tool. It installs the key with
         slmgr.vbs. The key is never stored in a scheduled task, script file or registry value
         between the two steps.

    Keys still appear in places this script cannot clean: the command line of the running process
    (visible to administrators, and recorded if process-creation auditing with command lines is
    enabled), and the transcript or history of the session that ran the script. Prefer Microsoft's
    public generic (KMS client / GVLK) and AVMA keys with this script. Treat MAK and retail keys as
    secrets and enter them through your normal secure process.

    No product keys are embedded in this script. Microsoft publishes the keys at:
      * KMS client setup keys: https://learn.microsoft.com/windows-server/get-started/kms-client-activation-keys
      * AVMA keys: https://learn.microsoft.com/windows-server/get-started/automatic-vm-activation

    All changes run behind ShouldProcess with ConfirmImpact High.

.PARAMETER ListTargetEdition
    Report the current and possible target editions, then exit without changes.

.PARAMETER TargetEdition
    Edition ID to convert to, as listed by -ListTargetEdition (for example ServerStandard).

.PARAMETER ProductKey
    Product key DISM uses for the conversion (generic, volume or retail key for the target edition).

.PARAMETER Restart
    Restart the computer after a successful conversion.

.PARAMETER InstallActivationKey
    Install -ActivationKey with slmgr.vbs (run after the conversion restart).

.PARAMETER ActivationKey
    Key to install in the -InstallActivationKey step (for example the AVMA key for the edition and version).

.EXAMPLE
    .\Convert-ServerEdition.ps1 -ListTargetEdition

.EXAMPLE
    .\Convert-ServerEdition.ps1 -TargetEdition ServerStandard -ProductKey $conversionKey -Restart
    Converts, removes the key from the DISM/CBS logs, and restarts (after confirmation).

.EXAMPLE
    .\Convert-ServerEdition.ps1 -InstallActivationKey -ActivationKey $avmaKey
    Post-restart step: installs the AVMA key.

.NOTES
    Exit codes: 0 success; 1 failure; 2 already on the target edition; 3 conversion succeeded but a
    log file still contains the key (see output).
    Domain controllers cannot be converted from evaluation editions; the script refuses to run on
    one. Requires an elevated session on Windows Server.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Convert')]
param(
    [Parameter(Mandatory, ParameterSetName = 'List')]
    [switch]$ListTargetEdition,

    [Parameter(Mandatory, ParameterSetName = 'Convert')]
    [ValidatePattern('^Server[A-Za-z]+$')]
    [string]$TargetEdition,

    [Parameter(Mandatory, ParameterSetName = 'Convert')]
    [ValidatePattern('^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$')]
    [string]$ProductKey,

    [Parameter(ParameterSetName = 'Convert')]
    [switch]$Restart,

    [Parameter(Mandatory, ParameterSetName = 'Activate')]
    [switch]$InstallActivationKey,

    [Parameter(Mandatory, ParameterSetName = 'Activate')]
    [ValidatePattern('^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$')]
    [string]$ActivationKey
)

Set-StrictMode -Version Latest

function ConvertFrom-DismEditionOutput {
    <#
    .SYNOPSIS
        Parses DISM /Get-CurrentEdition and /Get-TargetEditions output. Pure function.
    .PARAMETER Text
        DISM output lines.
    .EXAMPLE
        ConvertFrom-DismEditionOutput -Text (dism.exe /Online /Get-TargetEditions)
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][string[]]$Text = @())

    $current = $null
    $targets = New-Object System.Collections.Generic.List[string]
    foreach ($line in $Text) {
        if ($line -match '^\s*Current Edition\s*:\s*(?<e>\S+)') { $current = $Matches['e'] }
        elseif ($line -match '^\s*Target Edition\s*:\s*(?<e>\S+)') { $targets.Add($Matches['e']) }
    }
    [pscustomobject]@{ CurrentEdition = $current; TargetEditions = [string[]]$targets }
}

function Hide-ProductKeyText {
    <#
    .SYNOPSIS
        Replaces every occurrence of a product key in a string (case-insensitive). Pure function.
    .PARAMETER Text
        Text to clean.
    .PARAMETER Key
        Product key.
    .EXAMPLE
        Hide-ProductKeyText -Text $line -Key $key
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Key)

    return [regex]::Replace($Text, [regex]::Escape($Key), '<product key removed>', 'IgnoreCase')
}

function Remove-ProductKeyFromLog {
    <#
    .SYNOPSIS
        Removes a product key from log files and reports, per file, whether it was found and cleaned.
    .PARAMETER Key
        Product key to remove.
    .PARAMETER Path
        Log files to check (wildcards allowed).
    .EXAMPLE
        Remove-ProductKeyFromLog -Key $key -Path "$env:SystemRoot\Logs\DISM\*.log"
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string[]]$Path
    )

    foreach ($file in @(Get-Item -Path $Path -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })) {
        $result = [ordered]@{ Path = $file.FullName; ContainedKey = $false; Cleaned = $false; Message = $null }
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            if ($text.IndexOf($Key, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $result.ContainedKey = $true
                if ($PSCmdlet.ShouldProcess($file.FullName, 'Remove product key from log')) {
                    [System.IO.File]::WriteAllText($file.FullName, (Hide-ProductKeyText -Text $text -Key $Key))
                    $result.Cleaned = $true
                }
            }
        }
        catch {
            # The file could not be read or rewritten (often because it is in use). Report it as
            # possibly containing the key so the operator checks it after the restart.
            $result.ContainedKey = $true
            $result.Message = $_.Exception.Message
        }
        [pscustomobject]$result
    }
}

function Invoke-DismCommand {
    <#
    .SYNOPSIS
        Runs dism.exe with the given arguments and returns the exit code and output lines.
    .PARAMETER Argument
        DISM arguments.
    .EXAMPLE
        Invoke-DismCommand -Argument '/Online', '/Get-CurrentEdition'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$Argument)

    $output = & dism.exe @Argument 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = [string[]]@($output | ForEach-Object { [string]$_ }) }
}

function Invoke-SlmgrInstallKey {
    <#
    .SYNOPSIS
        Installs a product key with slmgr.vbs (no dialogs) and returns the exit code and output.
    .PARAMETER Key
        Product key.
    .EXAMPLE
        Invoke-SlmgrInstallKey -Key $key
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Key)

    $slmgr = Join-Path -Path $env:SystemRoot -ChildPath 'System32\slmgr.vbs'
    $output = & cscript.exe //NoLogo $slmgr /ipk $Key 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = [string[]]@($output | ForEach-Object { [string]$_ }) }
}

function Get-ServerEditionInfo {
    <#
    .SYNOPSIS
        Returns the current edition and the possible target editions.
    .EXAMPLE
        Get-ServerEditionInfo
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $current = Invoke-DismCommand -Argument '/Online', '/English', '/Get-CurrentEdition'
    if ($current.ExitCode -ne 0) { throw "DISM /Get-CurrentEdition failed with exit code $($current.ExitCode): $($current.Output -join ' ')" }
    $targets = Invoke-DismCommand -Argument '/Online', '/English', '/Get-TargetEditions'
    if ($targets.ExitCode -ne 0) { throw "DISM /Get-TargetEditions failed with exit code $($targets.ExitCode): $($targets.Output -join ' ')" }
    ConvertFrom-DismEditionOutput -Text (@($current.Output) + @($targets.Output))
}

function Invoke-ComputerRestart {
    <#
    .SYNOPSIS
        Restarts the local computer immediately (wrapper so tests can replace it).
    .EXAMPLE
        Invoke-ComputerRestart
    #>
    [CmdletBinding()]
    param()

    Restart-Computer -Force
}

function Test-IsDomainController {
    <#
    .SYNOPSIS
        Returns $true when the computer is a domain controller (DomainRole 4 or 5).
    .EXAMPLE
        Test-IsDomainController
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    return ((Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).DomainRole -ge 4)
}

function Get-KeyLogPath {
    <#
    .SYNOPSIS
        Returns the log file patterns that DISM edition changes write to.
    .EXAMPLE
        Get-KeyLogPath
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $root = Join-Path -Path $env:SystemRoot -ChildPath 'Logs'
    [string[]]@((Join-Path $root 'DISM\*.log'), (Join-Path $root 'CBS\*.log'))
}

function Convert-WindowsServerEdition {
    <#
    .SYNOPSIS
        Performs the conversion and log clean-up, and returns a result object.
    .PARAMETER TargetEdition
        Target edition ID.
    .PARAMETER ProductKey
        Conversion key.
    .PARAMETER Restart
        Restart when done.
    .EXAMPLE
        Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $key -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$TargetEdition,
        [Parameter(Mandatory)][string]$ProductKey,
        [switch]$Restart
    )

    $steps = New-Object System.Collections.Generic.List[string]
    if (Test-IsDomainController) {
        throw 'This computer is a domain controller. Edition conversion is not supported; see the Microsoft documentation.'
    }
    $info = Get-ServerEditionInfo
    $steps.Add("Current edition: $($info.CurrentEdition)")
    if ($info.CurrentEdition -eq $TargetEdition) {
        return [pscustomobject]@{ Status = 'AlreadyTargetEdition'; ExitCode = 2; Steps = [string[]]$steps; LogsWithKey = @() }
    }
    if ($info.TargetEditions -notcontains $TargetEdition) {
        throw "DISM cannot convert $($info.CurrentEdition) to $TargetEdition. Possible targets: $($info.TargetEditions -join ', ')."
    }
    if (-not $PSCmdlet.ShouldProcess("$($info.CurrentEdition) -> $TargetEdition", 'Change the Windows Server edition with DISM (requires restart)')) {
        return [pscustomobject]@{ Status = 'WhatIf'; ExitCode = 0; Steps = [string[]]$steps; LogsWithKey = @() }
    }

    $dism = Invoke-DismCommand -Argument '/Online', "/Set-Edition:$TargetEdition", "/ProductKey:$ProductKey", '/AcceptEula', '/Quiet', '/NoRestart'
    $steps.Add("DISM exit code: $($dism.ExitCode)")

    # Clean the logs whether or not DISM succeeded; DISM logs the command line in both cases.
    $logs = @(Remove-ProductKeyFromLog -Key $ProductKey -Path (Get-KeyLogPath) -Confirm:$false)
    $remaining = @($logs | Where-Object { $_.ContainedKey -and -not $_.Cleaned })
    foreach ($log in @($logs | Where-Object Cleaned)) { $steps.Add("Removed the product key from $($log.Path).") }
    foreach ($log in $remaining) {
        $steps.Add("Could not clean $($log.Path): $($log.Message). Remove the key from it manually after the restart.")
        Write-Warning "The product key is still in $($log.Path)."
    }

    if ($dism.ExitCode -notin @(0, 3010)) {
        $safeOutput = ($dism.Output | Select-Object -Last 5 | ForEach-Object { Hide-ProductKeyText -Text $_ -Key $ProductKey }) -join ' '
        throw "DISM /Set-Edition failed with exit code $($dism.ExitCode): $safeOutput"
    }

    $exitCode = if ($remaining.Count -gt 0) { 3 } else { 0 }
    if ($Restart -and $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Restart computer to finish the edition change')) {
        $steps.Add('Restarting. Run the -InstallActivationKey step afterwards if you need to install an activation key.')
        Invoke-ComputerRestart
        return [pscustomobject]@{ Status = 'Restarting'; ExitCode = $exitCode; Steps = [string[]]$steps; LogsWithKey = [string[]]@($remaining | ForEach-Object { $_.Path }) }
    }
    $steps.Add('Restart the computer to complete the conversion, then run the -InstallActivationKey step if needed.')
    [pscustomobject]@{ Status = 'RestartRequired'; ExitCode = $exitCode; Steps = [string[]]$steps; LogsWithKey = [string[]]@($remaining | ForEach-Object { $_.Path }) }
}

function Install-ServerActivationKey {
    <#
    .SYNOPSIS
        Installs an activation key with slmgr.vbs and returns a result object.
    .PARAMETER ActivationKey
        Key to install.
    .EXAMPLE
        Install-ServerActivationKey -ActivationKey $avmaKey
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ActivationKey)

    $masked = 'XXXXX-XXXXX-XXXXX-XXXXX-' + $ActivationKey.Substring($ActivationKey.Length - 5)
    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Install activation key $masked")) {
        return [pscustomobject]@{ Status = 'WhatIf'; ExitCode = 0; Message = $masked }
    }
    $r = Invoke-SlmgrInstallKey -Key $ActivationKey
    $output = ($r.Output | ForEach-Object { Hide-ProductKeyText -Text $_ -Key $ActivationKey }) -join ' '
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'Failed'; ExitCode = 1; Message = "slmgr.vbs /ipk failed with exit code $($r.ExitCode): $output" }
    }
    [pscustomobject]@{ Status = 'KeyInstalled'; ExitCode = 0; Message = "Installed $masked. $output" }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        if ($ListTargetEdition) {
            Get-ServerEditionInfo
            exit 0
        }
        $result = if ($InstallActivationKey) { Install-ServerActivationKey -ActivationKey $ActivationKey }
        else { Convert-WindowsServerEdition -TargetEdition $TargetEdition -ProductKey $ProductKey -Restart:$Restart }
        $result
        exit $result.ExitCode
    }
    catch {
        Write-Error -Message "Edition conversion failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
