#Requires -Version 5.1
<#
.SYNOPSIS
    Enables BitLocker auto-unlock on unlocked, BitLocker-encrypted removable drives.

.DESCRIPTION
    Built as a self-service action that an endpoint management tool runs as SYSTEM after a user
    has inserted an approved BitLocker To Go drive and unlocked it with its password.

    Some Group Policy configurations make an unlocked removable drive read-only with the message
    "Group policy requires that for this drive to be writable, either auto-unlock must be set or
    a smart card must be used. A password alone is not sufficient." Enabling auto-unlock on that
    computer satisfies the policy for that drive.

    The script:
      1. Checks that the operating system volume is BitLocker-protected. Windows stores auto-unlock
         keys on the encrypted OS volume, so this is a prerequisite.
      2. Matches BitLocker volumes to drives Windows reports as removable (Win32_LogicalDisk
         DriveType 2). Some USB drives report VolumeType "Data" rather than "RemovableData", so
         VolumeType alone is not used.
      3. Treats a drive as eligible when it is unlocked, encrypted and auto-unlock is not yet
         enabled. It reports the reason for every drive it skips.
      4. Enables auto-unlock with Enable-BitLockerAutoUnlock, falls back to manage-bde if the
         cmdlet fails, and verifies the result.

    Each change runs behind ShouldProcess with ConfirmImpact High. Unattended runs must pass
    -Confirm:$false explicitly.

.PARAMETER MountPoint
    Limit the action to these drive letters (for example E:). Defaults to all eligible removable drives.

.PARAMETER NoManageBdeFallback
    Do not try manage-bde.exe when Enable-BitLockerAutoUnlock fails.

.PARAMETER LogPath
    Optional CSV file for the per-drive results.

.EXAMPLE
    .\Enable-RemovableDriveAutoUnlock.ps1 -WhatIf
    Shows which drives would be changed.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Enable-RemovableDriveAutoUnlock.ps1 -Confirm:$false
    Unattended self-service run (as SYSTEM).

.NOTES
    Exit codes: 0 auto-unlock enabled on every eligible drive; 1 at least one drive failed;
    10 no eligible drive found; 11 the OS volume is not BitLocker-protected; 12 unexpected error.

    Auto-unlock applies to this computer only. Other policies or device control software can still
    block writes. Drives that report as fixed (some USB hard disks) are not handled. On shared
    hosts, any user who can run the action can enable auto-unlock for a drive another user
    unlocked. See docs/bitlocker-removable-auto-unlock.md.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [ValidatePattern('^[A-Za-z]:\\?$')]
    [string[]]$MountPoint,

    [switch]$NoManageBdeFallback,

    [string]$LogPath
)

Set-StrictMode -Version Latest

function Get-AutoUnlockCandidate {
    <#
    .SYNOPSIS
        Classifies BitLocker volumes on removable drives as eligible or not, with a reason. Pure function.
    .PARAMETER BitLockerVolume
        Get-BitLockerVolume output.
    .PARAMETER RemovableDriveLetter
        Drive letters (for example 'E:') that Windows reports as removable.
    .PARAMETER MountPoint
        Optional filter of drive letters.
    .EXAMPLE
        Get-AutoUnlockCandidate -BitLockerVolume (Get-BitLockerVolume) -RemovableDriveLetter 'E:'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyCollection()][object[]]$BitLockerVolume = @(),
        [AllowEmptyCollection()][string[]]$RemovableDriveLetter = @(),
        [string[]]$MountPoint
    )

    $removable = @($RemovableDriveLetter | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\').ToUpperInvariant() })
    $filter = @($MountPoint | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\').ToUpperInvariant() })

    foreach ($volume in $BitLockerVolume) {
        $mount = ([string]$volume.MountPoint).TrimEnd('\').ToUpperInvariant()
        if (-not $mount -or $removable -notcontains $mount) { continue }
        if ($filter.Count -gt 0 -and $filter -notcontains $mount) { continue }

        $reason = $null
        if ([string]$volume.LockStatus -ne 'Unlocked') { $reason = 'Drive is locked; unlock it with its password first.' }
        elseif ([string]$volume.VolumeStatus -eq 'FullyDecrypted' -or [string]$volume.EncryptionMethod -eq 'None') { $reason = 'Drive is not BitLocker-encrypted.' }
        elseif ($volume.AutoUnlockEnabled -eq $true) { $reason = 'Auto-unlock is already enabled.' }

        [pscustomobject]@{
            MountPoint        = $mount
            Eligible          = ($null -eq $reason)
            Reason            = if ($reason) { $reason } else { 'Eligible' }
            VolumeType        = [string]$volume.VolumeType
            VolumeStatus      = [string]$volume.VolumeStatus
            LockStatus        = [string]$volume.LockStatus
            AutoUnlockEnabled = $volume.AutoUnlockEnabled
        }
    }
}

function Test-OsVolumeProtected {
    <#
    .SYNOPSIS
        Returns $true when the operating system volume is encrypted and protection is on. Pure function.
    .PARAMETER BitLockerVolume
        Get-BitLockerVolume output.
    .EXAMPLE
        Test-OsVolumeProtected -BitLockerVolume (Get-BitLockerVolume)
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][object[]]$BitLockerVolume = @())

    $os = @($BitLockerVolume | Where-Object { [string]$_.VolumeType -eq 'OperatingSystem' })
    if ($os.Count -eq 0) { return $false }
    return ([string]$os[0].ProtectionStatus -eq 'On' -and [string]$os[0].VolumeStatus -ne 'FullyDecrypted')
}

function Invoke-ManageBdeAutoUnlock {
    <#
    .SYNOPSIS
        Runs "manage-bde -autounlock -enable <drive>" and returns its exit code and output.
    .PARAMETER MountPoint
        Drive letter.
    .EXAMPLE
        Invoke-ManageBdeAutoUnlock -MountPoint E:
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$MountPoint)

    $exe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\manage-bde.exe'
    $output = & $exe -autounlock -enable $MountPoint 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (@($output) -join ' ').Trim() }
}

function Enable-AutoUnlockForVolume {
    <#
    .SYNOPSIS
        Enables auto-unlock on one drive and verifies it.
    .PARAMETER MountPoint
        Drive letter.
    .PARAMETER NoManageBdeFallback
        Do not try manage-bde on failure.
    .EXAMPLE
        Enable-AutoUnlockForVolume -MountPoint E: -Confirm:$false
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$MountPoint,
        [switch]$NoManageBdeFallback
    )

    $result = [ordered]@{ MountPoint = $MountPoint; Result = 'Skipped'; Method = $null; Message = $null }
    if (-not $PSCmdlet.ShouldProcess($MountPoint, 'Enable BitLocker auto-unlock on this computer')) {
        $result.Result = 'WhatIf'
        return [pscustomobject]$result
    }

    $firstError = $null
    try {
        Enable-BitLockerAutoUnlock -MountPoint $MountPoint -ErrorAction Stop | Out-Null
        if ((Get-BitLockerVolume -MountPoint $MountPoint -ErrorAction Stop).AutoUnlockEnabled -eq $true) {
            $result.Result = 'Enabled'
            $result.Method = 'Enable-BitLockerAutoUnlock'
            $result.Message = 'AutoUnlockEnabled changed from False to True.'
            return [pscustomobject]$result
        }
        $firstError = 'The cmdlet completed but AutoUnlockEnabled is still False.'
    }
    catch {
        $firstError = $_.Exception.Message
    }

    if ($NoManageBdeFallback) {
        $result.Result = 'Failed'
        $result.Message = $firstError
        return [pscustomobject]$result
    }

    Write-Verbose "Enable-BitLockerAutoUnlock failed for ${MountPoint}: $firstError. Trying manage-bde."
    $bde = Invoke-ManageBdeAutoUnlock -MountPoint $MountPoint
    $enabled = $false
    try { $enabled = (Get-BitLockerVolume -MountPoint $MountPoint -ErrorAction Stop).AutoUnlockEnabled -eq $true }
    catch { Write-Verbose "Unable to verify ${MountPoint}: $($_.Exception.Message)" }
    if ($enabled) {
        $result.Result = 'Enabled'
        $result.Method = 'manage-bde'
        $result.Message = "Cmdlet error: $firstError; manage-bde succeeded."
    }
    else {
        $result.Result = 'Failed'
        $result.Method = 'manage-bde'
        $result.Message = "Cmdlet error: $firstError; manage-bde exit code $($bde.ExitCode): $($bde.Output)"
    }
    [pscustomobject]$result
}

function Invoke-RemovableDriveAutoUnlock {
    <#
    .SYNOPSIS
        Runs the whole flow and returns a summary with the exit code and per-drive results.
    .PARAMETER MountPoint
        Optional drive letter filter.
    .PARAMETER NoManageBdeFallback
        Do not try manage-bde on failure.
    .EXAMPLE
        Invoke-RemovableDriveAutoUnlock -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [string[]]$MountPoint,
        [switch]$NoManageBdeFallback
    )

    $volumes = @(Get-BitLockerVolume -ErrorAction Stop)
    $removable = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 2' -ErrorAction Stop | ForEach-Object { [string]$_.DeviceID })
    Write-Verbose "Removable drives: $($removable -join ', ')"

    if (-not (Test-OsVolumeProtected -BitLockerVolume $volumes)) {
        return [pscustomobject]@{
            ExitCode = 11; Summary = 'The operating system volume is not BitLocker-protected, so auto-unlock cannot be enabled.'
            Candidates = @(); Results = @()
        }
    }

    $candidates = @(Get-AutoUnlockCandidate -BitLockerVolume $volumes -RemovableDriveLetter $removable -MountPoint $MountPoint)
    $eligible = @($candidates | Where-Object Eligible)
    if ($eligible.Count -eq 0) {
        $detail = if ($candidates.Count -gt 0) { ($candidates | ForEach-Object { "$($_.MountPoint): $($_.Reason)" }) -join ' ' } else { 'No BitLocker-encrypted removable drive is connected.' }
        return [pscustomobject]@{ ExitCode = 10; Summary = "No eligible drive. $detail"; Candidates = $candidates; Results = @() }
    }

    $results = @(foreach ($candidate in $eligible) {
            Enable-AutoUnlockForVolume -MountPoint $candidate.MountPoint -NoManageBdeFallback:$NoManageBdeFallback
        })
    $failed = @($results | Where-Object Result -eq 'Failed')
    $enabled = @($results | Where-Object Result -eq 'Enabled')
    [pscustomobject]@{
        ExitCode   = if ($failed.Count -gt 0) { 1 } else { 0 }
        Summary    = "Enabled: $(($enabled | ForEach-Object { $_.MountPoint }) -join ', '); failed: $(($failed | ForEach-Object { $_.MountPoint }) -join ', '); what-if: $(@($results | Where-Object Result -eq 'WhatIf').Count)"
        Candidates = $candidates
        Results    = $results
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $exitCode = 12
    try {
        Write-Verbose "Running as $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
        $outcome = Invoke-RemovableDriveAutoUnlock -MountPoint $MountPoint -NoManageBdeFallback:$NoManageBdeFallback
        $exitCode = $outcome.ExitCode
        if ($LogPath -and @($outcome.Results).Count -gt 0) {
            $outcome.Results | Export-Csv -Path $LogPath -NoTypeInformation -Append -Encoding UTF8
        }
        $outcome
    }
    catch {
        Write-Error -Message "Auto-unlock tool failed: $($_.Exception.Message)" -ErrorAction Continue
    }
    exit $exitCode
}
