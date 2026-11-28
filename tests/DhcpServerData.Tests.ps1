#Requires -Modules Pester
# Round-trip tests for Export-DhcpServerData.ps1 and Import-DhcpServerData.ps1 with stubbed DhcpServer cmdlets.

BeforeAll {
    function Get-DhcpServerv4Scope { [CmdletBinding()] param([string]$ComputerName) $null = $ComputerName }
    function Get-DhcpServerv4Lease { [CmdletBinding()] param([string]$ComputerName, [string]$ScopeId) $null = $ComputerName, $ScopeId }
    function Get-DhcpServerv4Reservation { [CmdletBinding()] param([string]$ComputerName, [string]$ScopeId) $null = $ComputerName, $ScopeId }
    function Get-DhcpServerv4Filter { [CmdletBinding()] param([string]$ComputerName, [string]$List) $null = $ComputerName, $List }
    function Add-DhcpServerv4Lease {
        [CmdletBinding()]
        param([string]$ComputerName, [string]$ScopeId, [string]$IPAddress, [string]$ClientId, [string]$AddressState,
            [string]$HostName, [string]$Description, [datetime]$LeaseExpiryTime)
        $null = $ComputerName, $ScopeId, $IPAddress, $ClientId, $AddressState, $HostName, $Description, $LeaseExpiryTime
    }
    function Add-DhcpServerv4Reservation {
        [CmdletBinding()]
        param([string]$ComputerName, [string]$ScopeId, [string]$IPAddress, [string]$ClientId, [string]$Name, [string]$Description, [string]$Type)
        $null = $ComputerName, $ScopeId, $IPAddress, $ClientId, $Name, $Description, $Type
    }
    function Add-DhcpServerv4Filter {
        [CmdletBinding()]
        param([string]$ComputerName, [string]$MacAddress, [string]$List, [string]$Description)
        $null = $ComputerName, $MacAddress, $List, $Description
    }

    $scriptDir = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/dns-dhcp'
    . (Join-Path -Path $scriptDir -ChildPath 'Export-DhcpServerData.ps1') -DataType Lease -Path 'unused.csv'
    $script:ExportSchema = $script:DhcpCsvSchema
    . (Join-Path -Path $scriptDir -ChildPath 'Import-DhcpServerData.ps1') -DataType Lease -Path 'unused.csv'
    $script:ImportSchema = $script:DhcpCsvSchema
    $script:ExampleDir = Join-Path -Path $PSScriptRoot -ChildPath '../examples'
    $script:OldServer = 'dhcp-old.corp.example.com'
    $script:NewServer = 'dhcp-new.corp.example.com'

    $script:LeaseObjects = @(
        [pscustomobject]@{
            ScopeId = [ipaddress]'192.0.2.0'; IPAddress = [ipaddress]'192.0.2.50'; ClientId = '00-00-5e-00-53-01'
            HostName = 'ws-example-01.corp.example.com'; AddressState = 'Active'
            LeaseExpiryTime = [datetime]::new(2026, 12, 4, 9, 0, 0, [DateTimeKind]::Utc); Description = $null; ServerIP = [ipaddress]'192.0.2.1'
        }
        [pscustomobject]@{
            ScopeId = [ipaddress]'192.0.2.0'; IPAddress = [ipaddress]'192.0.2.52'; ClientId = '00-00-5e-00-53-03'
            HostName = $null; AddressState = 'Expired'
            LeaseExpiryTime = [datetime]::new(2026, 11, 20, 12, 0, 0, [DateTimeKind]::Utc); Description = ''; ServerIP = [ipaddress]'192.0.2.1'
        }
    )
}

Describe 'CSV schema' {
    It 'is identical in the export and import scripts' {
        foreach ($type in 'Lease', 'Reservation', 'Filter') {
            ($script:ExportSchema[$type].Columns -join ',') | Should -Be ($script:ImportSchema[$type].Columns -join ',')
            ($script:ExportSchema[$type].Required -join ',') | Should -Be ($script:ImportSchema[$type].Required -join ',')
        }
    }
    It 'exports every column that the import requires (lease export includes AddressState)' {
        foreach ($type in 'Lease', 'Reservation', 'Filter') {
            foreach ($required in $script:ImportSchema[$type].Required) {
                $script:ExportSchema[$type].Columns | Should -Contain $required
            }
        }
        $script:ExportSchema.Lease.Columns | Should -Contain 'AddressState'
    }
}

Describe 'ConvertTo-DhcpMacAddress' {
    It 'normalizes <Value>' -ForEach @(
        @{ Value = '00:00:5e:00:53:01'; Expected = '00-00-5E-00-53-01' }
        @{ Value = '00-00-5E-00-53-01'; Expected = '00-00-5E-00-53-01' }
        @{ Value = '00005e005301'; Expected = '00-00-5E-00-53-01' }
        @{ Value = '0000.5e00.5301'; Expected = '00-00-5E-00-53-01' }
    ) {
        ConvertTo-DhcpMacAddress -Value $Value | Should -Be $Expected
    }
    It 'rejects malformed values' {
        ConvertTo-DhcpMacAddress -Value '00-00-5E-00-53' | Should -BeNullOrEmpty
        ConvertTo-DhcpMacAddress -Value 'ZZ-00-5E-00-53-01' | Should -BeNullOrEmpty
        ConvertTo-DhcpMacAddress -Value '' | Should -BeNullOrEmpty
    }
}

Describe 'Test-DhcpCsvRow' {
    It 'accepts a complete lease row' {
        $row = [pscustomobject]@{ ScopeId = '192.0.2.0'; IPAddress = '192.0.2.50'; ClientId = '00-00-5E-00-53-01'; HostName = ''; AddressState = 'Active'; LeaseExpiryTime = '2026-12-04T09:00:00Z'; Description = '' }
        @(Test-DhcpCsvRow -DataType Lease -Row $row).Count | Should -Be 0
    }
    It 'reports an empty AddressState' {
        $row = [pscustomobject]@{ ScopeId = '192.0.2.0'; IPAddress = '192.0.2.50'; ClientId = '00-00-5E-00-53-01'; HostName = ''; AddressState = ''; LeaseExpiryTime = ''; Description = '' }
        (Test-DhcpCsvRow -DataType Lease -Row $row) -join ';' | Should -Match 'AddressState is empty'
    }
    It 'reports an AddressState the cmdlet does not accept' {
        $row = [pscustomobject]@{ ScopeId = '192.0.2.0'; IPAddress = '192.0.2.50'; ClientId = '00-00-5E-00-53-01'; HostName = ''; AddressState = 'Offered'; LeaseExpiryTime = ''; Description = '' }
        (Test-DhcpCsvRow -DataType Lease -Row $row) -join ';' | Should -Match "AddressState 'Offered'"
    }
    It 'reports invalid addresses, client IDs and dates' {
        $row = [pscustomobject]@{ ScopeId = '192.0.2'; IPAddress = '192.0.2.300'; ClientId = 'nope'; HostName = ''; AddressState = 'Active'; LeaseExpiryTime = 'next tuesday'; Description = '' }
        $problems = Test-DhcpCsvRow -DataType Lease -Row $row
        $problems.Count | Should -Be 4
    }
    It 'validates reservation type and filter list values' {
        (Test-DhcpCsvRow -DataType Reservation -Row ([pscustomobject]@{ ScopeId = '192.0.2.0'; IPAddress = '192.0.2.10'; ClientId = '00-00-5E-00-53-10'; Name = 'x'; Description = ''; Type = 'Static' })) -join ';' | Should -Match 'Type'
        (Test-DhcpCsvRow -DataType Filter -Row ([pscustomobject]@{ MacAddress = '00-00-5E-00-53-20'; Description = ''; List = 'Maybe' })) -join ';' | Should -Match 'List'
    }
}

Describe 'Lease round trip' {
    BeforeEach {
        Mock Get-DhcpServerv4Scope { [pscustomobject]@{ ScopeId = [ipaddress]'192.0.2.0' } }
        Mock Get-DhcpServerv4Lease { $script:LeaseObjects }
        Mock Add-DhcpServerv4Lease { }
        $script:CsvPath = Join-Path -Path $TestDrive -ChildPath 'leases.csv'
    }
    It 'exports leases with AddressState and an ISO 8601 expiry time' {
        $summary = Export-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:OldServer -Force
        $summary.Rows | Should -Be 2
        $rows = @(Import-Csv -LiteralPath $script:CsvPath)
        ($rows[0].PSObject.Properties.Name -join ',') | Should -Be ($script:ExportSchema.Lease.Columns -join ',')
        $rows[0].AddressState | Should -Be 'Active'
        $rows[0].IPAddress | Should -Be '192.0.2.50'
        $rows[0].LeaseExpiryTime | Should -Be '2026-12-04T09:00:00.0000000Z'
    }
    It 'imports the exported file and passes AddressState through to Add-DhcpServerv4Lease' {
        $null = Export-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:OldServer -Force
        $results = @(Import-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:NewServer -Confirm:$false)
        $results.Count | Should -Be 2
        @($results | Where-Object Action -eq 'Added').Count | Should -Be 2
        Should -Invoke Add-DhcpServerv4Lease -Times 1 -ParameterFilter {
            $IPAddress -eq '192.0.2.50' -and $AddressState -eq 'Active' -and $ClientId -eq '00-00-5E-00-53-01' -and
            $HostName -eq 'ws-example-01.corp.example.com' -and $LeaseExpiryTime.ToUniversalTime() -eq [datetime]::new(2026, 12, 4, 9, 0, 0, [DateTimeKind]::Utc) -and
            $ComputerName -eq $script:NewServer
        }
        Should -Invoke Add-DhcpServerv4Lease -Times 1 -ParameterFilter { $IPAddress -eq '192.0.2.52' -and $AddressState -eq 'Expired' -and -not $HostName }
    }
    It 'refuses a CSV from the old export that lacks AddressState' {
        Set-Content -LiteralPath $script:CsvPath -Value @(
            '"ScopeId","IPAddress","ClientId","Hostname","Description","LeaseExpiryTime"'
            '"192.0.2.0","192.0.2.50","00-00-5E-00-53-01","ws-example-01","","12/4/2026 9:00:00 AM"'
        )
        { Import-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:NewServer -Confirm:$false } | Should -Throw '*AddressState*'
        Should -Invoke Add-DhcpServerv4Lease -Times 0
    }
    It 'makes no changes with -WhatIf' {
        $null = Export-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:OldServer -Force
        $results = @(Import-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:NewServer -WhatIf)
        @($results | Where-Object Action -eq 'WhatIf').Count | Should -Be 2
        Should -Invoke Add-DhcpServerv4Lease -Times 0
    }
    It 'refuses to overwrite an existing export without -Force' {
        Set-Content -LiteralPath $script:CsvPath -Value 'x'
        { Export-DhcpServerDataFile -DataType Lease -Path $script:CsvPath -ComputerName $script:OldServer } | Should -Throw '*already exists*'
    }
}

Describe 'Import behaviour per row' {
    BeforeEach {
        Mock Add-DhcpServerv4Lease { }
        Mock Add-DhcpServerv4Reservation { }
        Mock Add-DhcpServerv4Filter { }
    }
    It 'imports the synthetic lease example and skips nothing' {
        $results = @(Import-DhcpServerDataFile -DataType Lease -Path (Join-Path $script:ExampleDir 'dhcp-leases.example.csv') -ComputerName $script:NewServer -Confirm:$false)
        @($results | Where-Object Action -eq 'Added').Count | Should -Be 3
    }
    It 'skips invalid rows, continues after a failure, and reports each row' {
        $csv = Join-Path -Path $TestDrive -ChildPath 'mixed.csv'
        Set-Content -LiteralPath $csv -Value @(
            '"ScopeId","IPAddress","ClientId","Name","Description","Type"'
            '"192.0.2.0","192.0.2.10","00-00-5E-00-53-10","app-example-01","","Dhcp"'
            '"192.0.2.0","","00-00-5E-00-53-11","missing-ip","",""'
            '"192.0.2.0","192.0.2.12","00-00-5E-00-53-12","duplicate","",""'
        )
        Mock Add-DhcpServerv4Reservation -ParameterFilter { $IPAddress -eq '192.0.2.12' } { throw 'The specified IP address or hardware address is being used by another client.' }
        $results = @(Import-DhcpServerDataFile -DataType Reservation -Path $csv -ComputerName $script:NewServer -Confirm:$false -WarningAction SilentlyContinue)
        $results.Action | Should -Be @('Added', 'Skipped', 'Failed')
        $results[1].Message | Should -Match 'IPAddress is empty'
        $results[1].Line | Should -Be 3
    }
    It 'imports filters using the list from each row' {
        $null = Import-DhcpServerDataFile -DataType Filter -Path (Join-Path $script:ExampleDir 'dhcp-filters.example.csv') -ComputerName $script:NewServer -Confirm:$false
        Should -Invoke Add-DhcpServerv4Filter -Times 3 -ParameterFilter { $List -eq 'Allow' }
    }
    It 'imports reservations with name, description and type' {
        $null = Import-DhcpServerDataFile -DataType Reservation -Path (Join-Path $script:ExampleDir 'dhcp-reservations.example.csv') -ComputerName $script:NewServer -Confirm:$false
        Should -Invoke Add-DhcpServerv4Reservation -Times 1 -ParameterFilter { $Name -eq 'camera-example-01' -and $Type -eq 'Both' }
    }
}

Describe 'Reservation and filter export' {
    It 'exports reservations with the schema columns' {
        Mock Get-DhcpServerv4Reservation {
            [pscustomobject]@{ ScopeId = [ipaddress]'192.0.2.0'; IPAddress = [ipaddress]'192.0.2.10'; ClientId = '00-00-5e-00-53-10'; Name = 'app-example-01'; Description = 'App'; Type = 'Dhcp'; AddressState = 'InactiveReservation' }
        }
        $csv = Join-Path -Path $TestDrive -ChildPath 'res.csv'
        $null = Export-DhcpServerDataFile -DataType Reservation -Path $csv -ComputerName $script:OldServer -ScopeId '192.0.2.0' -Force
        $row = Import-Csv -LiteralPath $csv
        ($row.PSObject.Properties.Name -join ',') | Should -Be 'ScopeId,IPAddress,ClientId,Name,Description,Type'
        $row.Name | Should -Be 'app-example-01'
    }
    It 'writes a header-only file when there is nothing to export' {
        Mock Get-DhcpServerv4Filter { }
        $csv = Join-Path -Path $TestDrive -ChildPath 'empty.csv'
        $null = Export-DhcpServerDataFile -DataType Filter -Path $csv -ComputerName $script:OldServer -Force
        Get-Content -LiteralPath $csv -TotalCount 1 | Should -Be '"MacAddress","Description","List"'
    }
}
