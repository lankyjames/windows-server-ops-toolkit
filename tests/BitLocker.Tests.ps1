#Requires -Modules Pester
# Tests for Enable-RemovableDriveAutoUnlock.ps1 with stubbed BitLocker and CIM cmdlets.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/bitlocker/Enable-RemovableDriveAutoUnlock.ps1')
    function Get-BitLockerVolume { [CmdletBinding()] param([string]$MountPoint) $null = $MountPoint }
    function Enable-BitLockerAutoUnlock { [CmdletBinding()] param([string]$MountPoint) $null = $MountPoint }
    Add-CommandStub -Name Get-CimInstance -Definition { [CmdletBinding()] param([string]$ClassName, [string]$Filter) $null = $ClassName, $Filter }

    function Get-TestVolume([string]$Mount, [string]$Type = 'Data', [string]$Lock = 'Unlocked', [string]$Status = 'FullyEncrypted', [string]$Method = 'XtsAes128', $AutoUnlock = $false, [string]$Protection = 'On') {
        [pscustomobject]@{ MountPoint = $Mount; VolumeType = $Type; LockStatus = $Lock; VolumeStatus = $Status; EncryptionMethod = $Method; AutoUnlockEnabled = $AutoUnlock; ProtectionStatus = $Protection }
    }
    $script:OsVolume = Get-TestVolume -Mount 'C:' -Type 'OperatingSystem'
}

Describe 'Get-AutoUnlockCandidate' {
    It 'treats an unlocked encrypted removable drive reported as Data as eligible' {
        $c = @(Get-AutoUnlockCandidate -BitLockerVolume @($script:OsVolume, (Get-TestVolume -Mount 'E:')) -RemovableDriveLetter 'E:')
        $c.Count | Should -Be 1
        $c[0].Eligible | Should -BeTrue
    }
    It 'ignores fixed drives even when they are BitLocker data volumes' {
        @(Get-AutoUnlockCandidate -BitLockerVolume @((Get-TestVolume -Mount 'D:')) -RemovableDriveLetter 'E:').Count | Should -Be 0
    }
    It 'gives a reason for <Case>' -ForEach @(
        @{ Case = 'a locked drive'; Volume = @{ Lock = 'Locked' }; Reason = '*locked*' }
        @{ Case = 'an unencrypted drive'; Volume = @{ Status = 'FullyDecrypted'; Method = 'None' }; Reason = '*not BitLocker-encrypted*' }
        @{ Case = 'a drive with auto-unlock already on'; Volume = @{ AutoUnlock = $true }; Reason = '*already enabled*' }
    ) {
        $v = Get-TestVolume -Mount 'E:\' @Volume
        $c = Get-AutoUnlockCandidate -BitLockerVolume @($v) -RemovableDriveLetter 'E:'
        $c.Eligible | Should -BeFalse
        $c.Reason | Should -BeLike $Reason
    }
    It 'honours the MountPoint filter' {
        $c = @(Get-AutoUnlockCandidate -BitLockerVolume @((Get-TestVolume -Mount 'E:'), (Get-TestVolume -Mount 'F:')) -RemovableDriveLetter 'E:', 'F:' -MountPoint 'f:\')
        $c.MountPoint | Should -Be @('F:')
    }
}

Describe 'Test-OsVolumeProtected' {
    It 'requires a protected operating system volume' {
        Test-OsVolumeProtected -BitLockerVolume @($script:OsVolume) | Should -BeTrue
        Test-OsVolumeProtected -BitLockerVolume @((Get-TestVolume -Mount 'C:' -Type 'OperatingSystem' -Protection 'Off')) | Should -BeFalse
        Test-OsVolumeProtected -BitLockerVolume @() | Should -BeFalse
    }
}

Describe 'Enable-AutoUnlockForVolume' {
    It 'makes no change with -WhatIf' {
        Mock Enable-BitLockerAutoUnlock { }
        (Enable-AutoUnlockForVolume -MountPoint 'E:' -WhatIf).Result | Should -Be 'WhatIf'
        Should -Invoke Enable-BitLockerAutoUnlock -Times 0
    }
    It 'enables auto-unlock with the cmdlet and verifies it' {
        Mock Enable-BitLockerAutoUnlock { }
        Mock Get-BitLockerVolume { Get-TestVolume -Mount 'E:' -AutoUnlock $true }
        $r = Enable-AutoUnlockForVolume -MountPoint 'E:' -Confirm:$false
        $r.Result | Should -Be 'Enabled'
        $r.Method | Should -Be 'Enable-BitLockerAutoUnlock'
    }
    It 'falls back to manage-bde when the cmdlet fails' {
        Mock Enable-BitLockerAutoUnlock { throw 'The system cannot find the file specified.' }
        Mock Invoke-ManageBdeAutoUnlock { [pscustomobject]@{ ExitCode = 0; Output = 'Automatic unlocking enabled.' } }
        Mock Get-BitLockerVolume { Get-TestVolume -Mount 'E:' -AutoUnlock $true }
        $r = Enable-AutoUnlockForVolume -MountPoint 'E:' -Confirm:$false
        $r.Result | Should -Be 'Enabled'
        $r.Method | Should -Be 'manage-bde'
    }
    It 'reports failure when neither method works' {
        Mock Enable-BitLockerAutoUnlock { throw 'Access is denied.' }
        Mock Invoke-ManageBdeAutoUnlock { [pscustomobject]@{ ExitCode = -1; Output = 'ERROR: Access is denied.' } }
        Mock Get-BitLockerVolume { Get-TestVolume -Mount 'E:' -AutoUnlock $false }
        (Enable-AutoUnlockForVolume -MountPoint 'E:' -Confirm:$false).Result | Should -Be 'Failed'
    }
    It 'skips manage-bde with -NoManageBdeFallback' {
        Mock Enable-BitLockerAutoUnlock { throw 'Access is denied.' }
        Mock Invoke-ManageBdeAutoUnlock { }
        $null = Enable-AutoUnlockForVolume -MountPoint 'E:' -NoManageBdeFallback -Confirm:$false
        Should -Invoke Invoke-ManageBdeAutoUnlock -Times 0
    }
}

Describe 'Invoke-RemovableDriveAutoUnlock' {
    BeforeEach {
        Mock Get-CimInstance { [pscustomobject]@{ DeviceID = 'E:' } }
    }
    It 'returns exit code 11 when the OS volume is not protected' {
        Mock Get-BitLockerVolume { Get-TestVolume -Mount 'C:' -Type 'OperatingSystem' -Protection 'Off'; Get-TestVolume -Mount 'E:' }
        (Invoke-RemovableDriveAutoUnlock -Confirm:$false).ExitCode | Should -Be 11
    }
    It 'returns exit code 10 and the reason when nothing is eligible' {
        Mock Get-BitLockerVolume { $script:OsVolume; Get-TestVolume -Mount 'E:' -Lock 'Locked' }
        $r = Invoke-RemovableDriveAutoUnlock -Confirm:$false
        $r.ExitCode | Should -Be 10
        $r.Summary | Should -Match 'locked'
    }
    It 'returns exit code 0 after enabling auto-unlock' {
        Mock Get-BitLockerVolume -ParameterFilter { -not $MountPoint } { $script:OsVolume; Get-TestVolume -Mount 'E:' }
        Mock Get-BitLockerVolume -ParameterFilter { $MountPoint -eq 'E:' } { Get-TestVolume -Mount 'E:' -AutoUnlock $true }
        Mock Enable-BitLockerAutoUnlock { }
        $r = Invoke-RemovableDriveAutoUnlock -Confirm:$false
        $r.ExitCode | Should -Be 0
        $r.Summary | Should -Match 'Enabled: E:'
    }
}
