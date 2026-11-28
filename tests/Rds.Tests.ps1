#Requires -Modules Pester
# Tests for the RDS scripts with stubbed Windows cmdlets and synthetic events.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Add-CommandStub -Name Get-CimInstance -Definition { [CmdletBinding()] param($Namespace, $ClassName, $Filter) $null = $Namespace, $ClassName, $Filter }
    Add-CommandStub -Name Set-CimInstance -Definition { [CmdletBinding()] param($InputObject, [hashtable]$Property) $null = $InputObject, $Property }
    Add-CommandStub -Name Test-NetConnection -Definition { [CmdletBinding()] param($ComputerName, $Port) $null = $ComputerName, $Port }

    $dir = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/rds'
    . (Join-Path -Path $dir -ChildPath 'Export-RdsLogonDiagnostic.ps1')
    . (Join-Path -Path $dir -ChildPath 'Set-GPSvcDebugLogging.ps1') -Enable
    . (Join-Path -Path $dir -ChildPath 'Set-RdpListenerCertificate.ps1') -Thumbprint ('A' * 40)
    $script:Thumb = '0123456789ABCDEF0123456789ABCDEF01234567'
}

Describe 'Select-DiagnosticEvent' {
    BeforeAll {
        $script:Events = @(
            [pscustomobject]@{ Id = 1; Level = 2; Message = 'The processing of Group Policy failed.' }
            [pscustomobject]@{ Id = 2; Level = 4; Message = 'Group Policy processing for user CORP\alex.example completed.' }
            [pscustomobject]@{ Id = 3; Level = 4; Message = 'Starting user logon policy processing for S-1-5-21-1000-2000-3000-1105.' }
            [pscustomobject]@{ Id = 4; Level = 4; Message = 'Unrelated information.' }
            [pscustomobject]@{ Id = 5; Level = 3; Message = 'Slow link detected.' }
            [pscustomobject]@{ Id = 6; Level = 0; Message = 'Log always event.' }
        )
    }
    It 'keeps only errors and warnings by default' {
        @($script:Events | Select-DiagnosticEvent).Id | Should -Be @(1, 5)
    }
    It 'adds informational events that mention a match text, case-insensitively' {
        @($script:Events | Select-DiagnosticEvent -MatchText 'ALEX.EXAMPLE', 'S-1-5-21-1000-2000-3000-1105').Id | Should -Be @(1, 2, 3, 5)
    }
    It 'treats match text literally rather than as a regular expression' {
        @($script:Events | Select-DiagnosticEvent -MatchText '.*').Id | Should -Be @(1, 5)
    }
}

Describe 'Get-PortTestPlan' {
    It 'creates one test per port per unique target' {
        $plan = @(Get-PortTestPlan -ComputerName 'dc01.corp.example.com', 'DC01.corp.example.com ', '', 'fs01.corp.example.com')
        $plan.Count | Should -Be 14
        ($plan | Where-Object Service -eq 'LDAP').Port | Select-Object -First 1 | Should -Be 389
    }
    It 'returns nothing without targets' {
        @(Get-PortTestPlan -ComputerName @()).Count | Should -Be 0
    }
}

Describe 'ConvertTo-LicensingModeName' {
    It 'maps <Value> to <Name>' -ForEach @(
        @{ Value = 2; Name = 'Per Device' }
        @{ Value = 4; Name = 'Per User' }
        @{ Value = 5; Name = 'Not configured' }
        @{ Value = 9; Name = 'Unknown (9)' }
    ) {
        ConvertTo-LicensingModeName -Value $Value | Should -Be $Name
    }
    It 'reports a missing policy value' {
        ConvertTo-LicensingModeName -Value $null | Should -Be 'Not set by policy'
    }
}

Describe 'Invoke-CapturedCommand' {
    It 'captures output under a section title' {
        $text = Invoke-CapturedCommand -Title 'SAMPLE' -ScriptBlock { 'line one'; 'line two' }
        $text | Should -Match 'SAMPLE'
        $text | Should -Match 'line two'
    }
    It 'turns a terminating error into text' {
        Invoke-CapturedCommand -Title 'FAIL' -ScriptBlock { throw 'boom' } | Should -Match 'ERROR: boom'
    }
}

Describe 'Test-ServicePort' {
    It 'reports success and failure' {
        Mock Test-NetConnection { [pscustomobject]@{ RemoteAddress = '192.0.2.10'; TcpTestSucceeded = $true } }
        (Test-ServicePort -Target 'dc01' -Service 'LDAP' -Port 389).Success | Should -BeTrue
        Mock Test-NetConnection { throw 'Name resolution failed' }
        (Test-ServicePort -Target 'dc01' -Service 'LDAP' -Port 389).Success | Should -BeFalse
    }
}

Describe 'Set-GPSvcDebugLevel' {
    BeforeEach {
        Mock Test-Path { $true }
        Mock New-Item { }
        Mock New-ItemProperty { }
        Mock Remove-ItemProperty { }
    }
    It 'sets 0x30002 and reports before and after' {
        $savedSystemRoot = $env:SystemRoot
        if (-not $env:SystemRoot) { $env:SystemRoot = $TestDrive }
        $script:value = $null
        Mock Get-ItemProperty { if ($null -eq $script:value) { throw 'not found' } [pscustomobject]@{ GPSvcDebugLevel = $script:value } }
        Mock New-ItemProperty { $script:value = 0x30002 }
        $r = Set-GPSvcDebugLevel -State On -Confirm:$false
        Should -Invoke New-ItemProperty -Times 1 -ParameterFilter { $Name -eq 'GPSvcDebugLevel' -and $Value -eq 0x30002 -and $PropertyType -eq 'DWord' }
        $r.Before | Should -Be 'not set'
        $r.After | Should -Be '0x30002'
        $env:SystemRoot = $savedSystemRoot
    }
    It 'removes the value when disabling' {
        Mock Get-ItemProperty { [pscustomobject]@{ GPSvcDebugLevel = 0x30002 } }
        $null = Set-GPSvcDebugLevel -State Off -Confirm:$false
        Should -Invoke Remove-ItemProperty -Times 1
    }
    It 'does nothing when disabling an unset value' {
        Mock Get-ItemProperty { throw 'not found' }
        $null = Set-GPSvcDebugLevel -State Off -Confirm:$false
        Should -Invoke Remove-ItemProperty -Times 0
    }
    It 'makes no change with -WhatIf' {
        Mock Get-ItemProperty { throw 'not found' }
        $null = Set-GPSvcDebugLevel -State On -WhatIf
        Should -Invoke New-ItemProperty -Times 0
    }
}

Describe 'RDP listener certificate' {
    BeforeAll {
        function Get-TestCertificate([bool]$Key = $true, [int]$DaysLeft = 200, [string[]]$Eku = @('1.3.6.1.5.5.7.3.1')) {
            [pscustomobject]@{
                Thumbprint = $script:Thumb; Subject = 'CN=rdsh01.corp.example.com'; HasPrivateKey = $Key
                NotBefore = (Get-Date).AddDays(-10); NotAfter = (Get-Date).AddDays($DaysLeft)
                EnhancedKeyUsageList = @($Eku | ForEach-Object { [pscustomobject]@{ ObjectId = $_ } })
            }
        }
    }
    It 'normalizes pasted thumbprints and rejects invalid ones' {
        ConvertTo-NormalizedThumbprint -Value ('01 23 45 67 89 ab cd ef 01 23 45 67 89 AB CD EF 01 23 45 67') | Should -Be $script:Thumb
        ConvertTo-NormalizedThumbprint -Value 'xyz' | Should -BeNullOrEmpty
        ConvertTo-NormalizedThumbprint -Value ('G' * 40) | Should -BeNullOrEmpty
    }
    It 'accepts a valid server authentication certificate' {
        @(Test-RdpCertificateSuitability -Certificate (Get-TestCertificate)).Count | Should -Be 0
    }
    It 'reports missing key, expiry and wrong EKU' {
        $p = Test-RdpCertificateSuitability -Certificate (Get-TestCertificate -Key $false -DaysLeft -1 -Eku '1.3.6.1.5.5.7.3.2')
        $p.Count | Should -Be 3
    }
    It 'binds the certificate and reports the previous thumbprint' {
        Mock Get-ChildItem { Get-TestCertificate }
        Mock Get-CimInstance { [pscustomobject]@{ SSLCertificateSHA1Hash = 'F' * 40 } }
        Mock Set-CimInstance { }
        $r = Set-RdpCertificateBinding -Thumbprint $script:Thumb -Confirm:$false
        $r.Result | Should -Be 'Bound'
        $r.Previous | Should -Be ('F' * 40)
        Should -Invoke Set-CimInstance -Times 1 -ParameterFilter { $Property.SSLCertificateSHA1Hash -eq $script:Thumb }
    }
    It 'refuses an unsuitable certificate without -Force and changes nothing with -WhatIf' {
        Mock Get-ChildItem { Get-TestCertificate -Key $false }
        Mock Get-CimInstance { [pscustomobject]@{ SSLCertificateSHA1Hash = 'F' * 40 } }
        Mock Set-CimInstance { }
        { Set-RdpCertificateBinding -Thumbprint $script:Thumb -Confirm:$false } | Should -Throw '*not suitable*'
        Mock Get-ChildItem { Get-TestCertificate }
        (Set-RdpCertificateBinding -Thumbprint $script:Thumb -WhatIf).Result | Should -Be 'WhatIf'
        Should -Invoke Set-CimInstance -Times 0
    }
}

Describe 'Export-RdsDiagnosticBundle' {
    It 'rejects an inverted time window before collecting anything' {
        { Export-RdsDiagnosticBundle -OutputDirectory $TestDrive -StartTime (Get-Date) -EndTime (Get-Date).AddHours(-1) } | Should -Throw '*later than*'
    }
}
