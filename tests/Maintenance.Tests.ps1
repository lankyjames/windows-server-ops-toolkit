#Requires -Modules Pester
# Tests for Stop-DellClientUtility.ps1 and Convert-ServerEdition.ps1. All keys below are fake placeholders.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Add-CommandStub -Name Get-Service -Definition { [CmdletBinding()] param([string]$Name) $null = $Name }
    Add-CommandStub -Name Stop-Service -Definition { [CmdletBinding()] param([string]$Name, [switch]$Force) $null = $Name, $Force }
    Add-CommandStub -Name Get-CimInstance -Definition { [CmdletBinding()] param([string]$ClassName, [string]$Filter) $null = $ClassName, $Filter }

    $dir = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/maintenance'
    . (Join-Path -Path $dir -ChildPath 'Stop-DellClientUtility.ps1')
    . (Join-Path -Path $dir -ChildPath 'Convert-ServerEdition.ps1') -ListTargetEdition

    $script:FakeKey = 'AAAAA-BBBBB-CCCCC-DDDDD-EEEEE'
    $script:FakeKey2 = 'FFFFF-GGGGG-HHHHH-JJJJJ-KKKKK'

    function Get-TestProcess([string]$Name, [int]$Id = 1000, [string]$Company = '', [string]$Product = '', [string]$Description = '') {
        [pscustomobject]@{ ProcessName = $Name; Id = $Id; Company = $Company; Product = $Product; Description = $Description }
    }
}

Describe 'Test-DellUtilityProcess' {
    It 'matches known utility process names exactly' {
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'DellCommandUpdate') -CurrentProcessId 1 | Should -BeTrue
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'DellTrustedDeviceConsole') -CurrentProcessId 1 | Should -BeTrue
    }
    It 'does not match unrelated processes that merely contain a short pattern' {
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'ADDMService' -Company 'Example Corp') -CurrentProcessId 1 | Should -BeFalse
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'SQLDPMAgent' -Company 'Example Corp') -CurrentProcessId 1 | Should -BeFalse
    }
    It 'matches Dell-signed processes by product name' {
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'Something' -Company 'Dell Inc.' -Product 'Dell Display and Peripheral Manager') -CurrentProcessId 1 | Should -BeTrue
    }
    It 'requires the opt-in to match any Dell-signed process' {
        $p = Get-TestProcess -Name 'DellAudioHelper' -Company 'Dell Inc.' -Product 'Audio Helper'
        Test-DellUtilityProcess -Process $p -CurrentProcessId 1 | Should -BeFalse
        Test-DellUtilityProcess -Process $p -IncludeAnyDellProcess -CurrentProcessId 1 | Should -BeTrue
    }
    It 'never matches protected processes or the current process' {
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'explorer' -Company 'Dell Inc.') -IncludeAnyDellProcess -CurrentProcessId 1 | Should -BeFalse
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'DellCommandUpdate' -Id 42) -CurrentProcessId 42 | Should -BeFalse
    }
    It 'matches extra process names supplied by the caller' {
        Test-DellUtilityProcess -Process (Get-TestProcess -Name 'VendorAgent') -ExtraProcessName 'VendorAgent' -CurrentProcessId 1 | Should -BeTrue
    }
}

Describe 'Test-DellUtilityService' {
    It 'matches exact service names and Dell product display names' {
        Test-DellUtilityService -Service ([pscustomobject]@{ Name = 'DellClientManagementService'; DisplayName = 'x' }) | Should -BeTrue
        Test-DellUtilityService -Service ([pscustomobject]@{ Name = 'xyz'; DisplayName = 'Dell SupportAssist Remediation' }) | Should -BeTrue
    }
    It 'ignores unrelated services' {
        Test-DellUtilityService -Service ([pscustomobject]@{ Name = 'Spooler'; DisplayName = 'Print Spooler' }) | Should -BeFalse
        Test-DellUtilityService -Service ([pscustomobject]@{ Name = 'Example'; DisplayName = 'Example Power Manager' }) | Should -BeFalse
    }
}

Describe 'Stop-DellUtility' {
    BeforeEach {
        Mock Get-Service { [pscustomobject]@{ Name = 'DellTechHub'; DisplayName = 'Dell TechHub'; Status = 'Running' }; [pscustomobject]@{ Name = 'Spooler'; DisplayName = 'Print Spooler'; Status = 'Running' } }
        Mock Stop-Service { }
        Mock Stop-Process { }
        Mock Start-Sleep { }
        Mock Get-Process -ParameterFilter { -not $Id } { Get-TestProcess -Name 'DellPair' -Id 2001; Get-TestProcess -Name 'notepad' -Id 2002 }
    }
    It 'lists matches without stopping anything under -WhatIf' {
        $r = @(Stop-DellUtility -WhatIf)
        $r.Name | Should -Be @('DellTechHub', 'DellPair')
        ($r.Action | Select-Object -Unique) | Should -Be 'WhatIf'
        Should -Invoke Stop-Service -Times 0
        Should -Invoke Stop-Process -Times 0
    }
    It 'stops matching services and force-stops processes that did not close' {
        Mock Get-Process -ParameterFilter { $Id -eq 2001 } { Get-TestProcess -Name 'DellPair' -Id 2001 }
        $r = @(Stop-DellUtility -Confirm:$false)
        Should -Invoke Stop-Service -Times 1 -ParameterFilter { $Name -eq 'DellTechHub' }
        Should -Invoke Stop-Process -Times 1 -ParameterFilter { $Id -eq 2001 }
        ($r | Where-Object Name -eq 'DellPair').Action | Should -Be 'Stopped'
    }
    It 'does not force-stop a process that closed gracefully' {
        Mock Get-Process -ParameterFilter { $Id -eq 2001 } { }
        $r = @(Stop-DellUtility -Confirm:$false -SkipServices)
        Should -Invoke Stop-Process -Times 0
        $r.Action | Should -Be @('Closed')
    }
}

Describe 'ConvertFrom-DismEditionOutput' {
    It 'parses current and target editions' {
        $text = @(
            'Deployment Image Servicing and Management tool'
            'Image Version: 10.0.20348.1'
            ''
            'Current Edition : ServerStandardEval'
            ''
            'Editions that can be upgraded to:'
            ''
            'Target Edition : ServerStandard'
            'Target Edition : ServerDatacenter'
            'The operation completed successfully.'
        )
        $r = ConvertFrom-DismEditionOutput -Text $text
        $r.CurrentEdition | Should -Be 'ServerStandardEval'
        $r.TargetEditions | Should -Be @('ServerStandard', 'ServerDatacenter')
    }
}

Describe 'Product key log clean-up' {
    It 'Hide-ProductKeyText removes the key case-insensitively' {
        Hide-ProductKeyText -Text "Command line: dism /ProductKey:$($script:FakeKey.ToLower()) /AcceptEula" -Key $script:FakeKey | Should -Not -Match 'AAAAA'
    }
    It 'cleans every log that contains the key and leaves others untouched' {
        $dir = Join-Path $TestDrive 'Logs'
        $null = New-Item -Path $dir -ItemType Directory -Force
        Set-Content -Path (Join-Path $dir 'dism.log') -Value "2026-11-27 Info DISM Command line: dism.exe /Online /Set-Edition:ServerStandard /ProductKey:$($script:FakeKey) /AcceptEula"
        Set-Content -Path (Join-Path $dir 'other.log') -Value 'nothing to see'
        $r = @(Remove-ProductKeyFromLog -Key $script:FakeKey -Path (Join-Path $dir '*.log') -Confirm:$false)
        ($r | Where-Object { $_.Path -like '*dism.log' }).Cleaned | Should -BeTrue
        ($r | Where-Object { $_.Path -like '*other.log' }).ContainedKey | Should -BeFalse
        Get-Content -Path (Join-Path $dir 'dism.log') -Raw | Should -Not -Match $script:FakeKey
        Get-Content -Path (Join-Path $dir 'dism.log') -Raw | Should -Match 'product key removed'
    }
    It 'reports, but does not change, logs under -WhatIf' {
        $file = Join-Path $TestDrive 'whatif.log'
        Set-Content -Path $file -Value "key $($script:FakeKey)"
        $r = Remove-ProductKeyFromLog -Key $script:FakeKey -Path $file -WhatIf
        $r.ContainedKey | Should -BeTrue
        $r.Cleaned | Should -BeFalse
        Get-Content -Path $file -Raw | Should -Match $script:FakeKey
    }
}

Describe 'Convert-WindowsServerEdition' {
    BeforeEach {
        Mock Test-IsDomainController { $false }
        Mock Get-ServerEditionInfo { [pscustomobject]@{ CurrentEdition = 'ServerStandardEval'; TargetEditions = @('ServerStandard', 'ServerDatacenter') } }
        Mock Invoke-ComputerRestart { }
        Mock Invoke-DismCommand { [pscustomobject]@{ ExitCode = 3010; Output = @('The operation completed successfully.') } }
        Mock Remove-ProductKeyFromLog { [pscustomobject]@{ Path = 'dism.log'; ContainedKey = $true; Cleaned = $true; Message = $null } }
        Mock Get-KeyLogPath { @('dism-logs/*.log') }
    }
    It 'makes no changes with -WhatIf' {
        $r = Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Restart -WhatIf
        $r.Status | Should -Be 'WhatIf'
        Should -Invoke Invoke-DismCommand -Times 0
        Should -Invoke Invoke-ComputerRestart -Times 0
    }
    It 'runs DISM with /NoRestart, cleans the logs and does not restart without -Restart' {
        $r = Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Confirm:$false
        $r.Status | Should -Be 'RestartRequired'
        $r.ExitCode | Should -Be 0
        Should -Invoke Invoke-DismCommand -Times 1 -ParameterFilter { ($Argument -contains '/Set-Edition:ServerStandard') -and ($Argument -contains '/NoRestart') }
        Should -Invoke Remove-ProductKeyFromLog -Times 1 -ParameterFilter { $Key -eq $script:FakeKey }
        Should -Invoke Invoke-ComputerRestart -Times 0
    }
    It 'returns exit code 3 and warns when a log still contains the key' {
        Mock Remove-ProductKeyFromLog { [pscustomobject]@{ Path = 'CBS.log'; ContainedKey = $true; Cleaned = $false; Message = 'in use' } }
        $r = Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Confirm:$false -WarningAction SilentlyContinue
        $r.ExitCode | Should -Be 3
        $r.LogsWithKey | Should -Be @('CBS.log')
    }
    It 'restarts only when -Restart is given' {
        (Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Restart -Confirm:$false).Status | Should -Be 'Restarting'
        Should -Invoke Invoke-ComputerRestart -Times 1
    }
    It 'cleans the logs and keeps the key out of the error when DISM fails' {
        Mock Invoke-DismCommand { [pscustomobject]@{ ExitCode = 1168; Output = @("Error: 1168 for /ProductKey:$($script:FakeKey)") } }
        $err = $null
        try { Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Confirm:$false } catch { $err = $_.Exception.Message }
        $err | Should -Match '1168'
        $err | Should -Not -Match $script:FakeKey
        Should -Invoke Remove-ProductKeyFromLog -Times 1
    }
    It 'refuses a target edition that DISM does not offer' {
        { Convert-WindowsServerEdition -TargetEdition ServerAzureEdition -ProductKey $script:FakeKey -Confirm:$false } | Should -Throw '*cannot convert*'
    }
    It 'reports nothing to do when already on the target edition' {
        Mock Get-ServerEditionInfo { [pscustomobject]@{ CurrentEdition = 'ServerStandard'; TargetEditions = @('ServerDatacenter') } }
        (Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Confirm:$false).ExitCode | Should -Be 2
    }
    It 'refuses to run on a domain controller' {
        Mock Test-IsDomainController { $true }
        { Convert-WindowsServerEdition -TargetEdition ServerStandard -ProductKey $script:FakeKey -Confirm:$false } | Should -Throw '*domain controller*'
    }
}

Describe 'Install-ServerActivationKey' {
    It 'installs the key and masks it in the output' {
        Mock Invoke-SlmgrInstallKey { [pscustomobject]@{ ExitCode = 0; Output = @("Installed product key $($script:FakeKey2) successfully.") } }
        $r = Install-ServerActivationKey -ActivationKey $script:FakeKey2 -Confirm:$false
        $r.Status | Should -Be 'KeyInstalled'
        $r.Message | Should -Not -Match 'FFFFF-GGGGG'
        $r.Message | Should -Match 'KKKKK'
    }
    It 'reports a failure' {
        Mock Invoke-SlmgrInstallKey { [pscustomobject]@{ ExitCode = 1; Output = @('Error: 0xC004F069') } }
        (Install-ServerActivationKey -ActivationKey $script:FakeKey2 -Confirm:$false).ExitCode | Should -Be 1
    }
    It 'makes no change with -WhatIf' {
        Mock Invoke-SlmgrInstallKey { }
        $null = Install-ServerActivationKey -ActivationKey $script:FakeKey2 -WhatIf
        Should -Invoke Invoke-SlmgrInstallKey -Times 0
    }
}

Describe 'Edition script parameters' {
    It 'does not expose scheduled-task parameters' {
        $cmd = Get-Command -Name (Join-Path $PSScriptRoot '../scripts/maintenance/Convert-ServerEdition.ps1')
        $cmd.Parameters.Keys | Should -Not -Contain 'TaskName'
        $cmd.Parameters.Keys | Should -Contain 'InstallActivationKey'
    }
}
