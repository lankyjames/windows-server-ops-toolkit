#Requires -Version 5.1
<#
.SYNOPSIS
    Imports DHCP leases, reservations or MAC filters from a CSV file into a Windows DHCP server.

.DESCRIPTION
    Reads a CSV produced by Export-DhcpServerData.ps1 (or written by hand with the same columns)
    and adds each row to the target DHCP server:

      Lease        Add-DhcpServerv4Lease        requires ScopeId, IPAddress, ClientId, AddressState
      Reservation  Add-DhcpServerv4Reservation  requires ScopeId, IPAddress, ClientId
      Filter       Add-DhcpServerv4Filter       requires MacAddress

    Before it changes anything, the script checks that the CSV has every required column. Then it
    validates each row (IPv4 syntax, MAC / client ID format, AddressState value, date format).
    Invalid rows are skipped and reported. Each valid row is added inside its own try/catch, so
    one failure does not stop the run. Every row produces a result object (Added, Skipped,
    Failed or WhatIf), and you can also write the results to a CSV.

    Supports -WhatIf and -Confirm.

.PARAMETER DataType
    Lease, Reservation or Filter.

.PARAMETER Path
    CSV file to import.

.PARAMETER ComputerName
    Target DHCP server. Defaults to the local computer.

.PARAMETER FilterList
    Filter import only: list to use when a row has no List value. Default Allow.

.PARAMETER ResultPath
    Optional CSV file for the per-row results.

.EXAMPLE
    .\Import-DhcpServerData.ps1 -DataType Reservation -Path .\reservations.csv -ComputerName dhcp02.corp.example.com -WhatIf

.EXAMPLE
    .\Import-DhcpServerData.ps1 -DataType Filter -Path .\examples\dhcp-filters.example.csv -ResultPath .\filter-import.csv

.NOTES
    Requires the DhcpServer module and DHCP Administrators rights on the target server.
    Microsoft documents Add-DhcpServerv4Lease as "for testing purposes only" and as supported on
    Windows Server 2012 DHCP servers. Prefer reservations, or
    Export-DhcpServer / Import-DhcpServer, for production migrations. Imported leases only reflect
    what the old server had handed out; clients renew normally afterwards.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Lease', 'Reservation', 'Filter')]
    [string]$DataType,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [ValidateNotNullOrEmpty()]
    [string]$ComputerName = $env:COMPUTERNAME,

    [ValidateSet('Allow', 'Deny')]
    [string]$FilterList = 'Allow',

    [string]$ResultPath
)

Set-StrictMode -Version Latest

# Keep this schema identical to the one in Export-DhcpServerData.ps1 (a test enforces it).
$script:DhcpCsvSchema = @{
    Lease       = @{
        Columns  = @('ScopeId', 'IPAddress', 'ClientId', 'HostName', 'AddressState', 'LeaseExpiryTime', 'Description')
        Required = @('ScopeId', 'IPAddress', 'ClientId', 'AddressState')
    }
    Reservation = @{
        Columns  = @('ScopeId', 'IPAddress', 'ClientId', 'Name', 'Description', 'Type')
        Required = @('ScopeId', 'IPAddress', 'ClientId')
    }
    Filter      = @{
        Columns  = @('MacAddress', 'Description', 'List')
        Required = @('MacAddress')
    }
}

# Values accepted by Add-DhcpServerv4Lease -AddressState and Add-DhcpServerv4Reservation -Type.
$script:LeaseAddressStates = @('Active', 'Declined', 'Expired', 'ActiveReservation', 'InactiveReservation')
$script:ReservationTypes = @('Dhcp', 'Bootp', 'Both')

function Test-DhcpCsvHeader {
    <#
    .SYNOPSIS
        Returns the required columns that are missing from the CSV header.
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER Header
        Column names found in the CSV.
    .EXAMPLE
        Test-DhcpCsvHeader -DataType Lease -Header 'ScopeId','IPAddress'
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Header
    )

    [string[]]@($script:DhcpCsvSchema[$DataType].Required | Where-Object { $Header -notcontains $_ })
}

function ConvertTo-DhcpMacAddress {
    <#
    .SYNOPSIS
        Normalizes a MAC address or client ID to the dash-separated upper-case form, or returns $null.
    .PARAMETER Value
        MAC address in 00-00-5E-00-53-01, 00:00:5e:00:53:01, 0000.5e00.5301 or 00005E005301 form.
    .EXAMPLE
        ConvertTo-DhcpMacAddress -Value '00:00:5e:00:53:01'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][AllowNull()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $hex = ($Value.Trim() -replace '[-:.\s]', '').ToUpperInvariant()
    if ($hex -notmatch '^[0-9A-F]{12}$') { return $null }
    return (($hex -split '(.{2})' | Where-Object { $_ }) -join '-')
}

function Test-DhcpIPv4Text {
    <#
    .SYNOPSIS
        Returns $true for a dotted-quad IPv4 address.
    .PARAMETER Value
        Candidate address.
    .EXAMPLE
        Test-DhcpIPv4Text -Value '192.0.2.10'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][AllowNull()][string]$Value)

    if ($Value -notmatch '^\s*(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\s*$') { return $false }
    foreach ($i in 1..4) { if ([int]$Matches[$i] -gt 255) { return $false } }
    return $true
}

function Test-DhcpCsvRow {
    <#
    .SYNOPSIS
        Validates one CSV row and returns a list of problems (empty when the row is valid).
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER Row
        Row object from Import-Csv.
    .EXAMPLE
        Test-DhcpCsvRow -DataType Lease -Row $row
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory)][object]$Row
    )

    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($column in $script:DhcpCsvSchema[$DataType].Required) {
        $value = if ($Row.PSObject.Properties[$column]) { [string]$Row.$column } else { '' }
        if ([string]::IsNullOrWhiteSpace($value)) { $problems.Add("$column is empty") }
    }

    if ($DataType -in @('Lease', 'Reservation')) {
        foreach ($column in @('ScopeId', 'IPAddress')) {
            $value = [string]$Row.$column
            if ($value -and -not (Test-DhcpIPv4Text -Value $value)) { $problems.Add("$column '$value' is not a valid IPv4 address") }
        }
        $clientId = [string]$Row.ClientId
        if ($clientId -and -not (ConvertTo-DhcpMacAddress -Value $clientId)) {
            $problems.Add("ClientId '$clientId' is not a 6-byte MAC address")
        }
    }
    if ($DataType -eq 'Lease') {
        $state = [string]$Row.AddressState
        if ($state -and $script:LeaseAddressStates -notcontains $state) {
            $problems.Add("AddressState '$state' is not one of: $($script:LeaseAddressStates -join ', ')")
        }
        $expiry = if ($Row.PSObject.Properties['LeaseExpiryTime']) { [string]$Row.LeaseExpiryTime } else { '' }
        $parsed = [datetime]::MinValue
        if ($expiry -and -not [datetime]::TryParse($expiry, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
            $problems.Add("LeaseExpiryTime '$expiry' is not a valid date (use ISO 8601)")
        }
    }
    if ($DataType -eq 'Reservation') {
        $type = if ($Row.PSObject.Properties['Type']) { [string]$Row.Type } else { '' }
        if ($type -and $script:ReservationTypes -notcontains $type) {
            $problems.Add("Type '$type' is not one of: $($script:ReservationTypes -join ', ')")
        }
    }
    if ($DataType -eq 'Filter') {
        $mac = [string]$Row.MacAddress
        if ($mac -and -not (ConvertTo-DhcpMacAddress -Value $mac)) { $problems.Add("MacAddress '$mac' is not a valid MAC address") }
        $list = if ($Row.PSObject.Properties['List']) { [string]$Row.List } else { '' }
        if ($list -and $list -notin @('Allow', 'Deny')) { $problems.Add("List '$list' must be Allow or Deny") }
    }
    [string[]]$problems
}

function Get-DhcpRowValue {
    <#
    .SYNOPSIS
        Returns a trimmed column value, or $null when the column is absent or empty.
    .PARAMETER Row
        Row object.
    .PARAMETER Name
        Column name.
    .EXAMPLE
        Get-DhcpRowValue -Row $row -Name HostName
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Row, [Parameter(Mandatory)][string]$Name)

    if (-not $Row.PSObject.Properties[$Name]) { return $null }
    $value = [string]$Row.$Name
    if ([string]::IsNullOrWhiteSpace($value)) { return $null }
    return $value.Trim()
}

function Import-DhcpServerDataFile {
    <#
    .SYNOPSIS
        Validates and imports every row of the CSV, returning one result object per row.
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER Path
        CSV path.
    .PARAMETER ComputerName
        Target DHCP server.
    .PARAMETER FilterList
        Default list for filter rows without a List value.
    .EXAMPLE
        Import-DhcpServerDataFile -DataType Reservation -Path .\r.csv -ComputerName dhcp02 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ComputerName,
        [ValidateSet('Allow', 'Deny')][string]$FilterList = 'Allow'
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw "CSV file '$Path' was not found." }
    $rows = @(Import-Csv -LiteralPath $Path)
    $header = @()
    if ($rows.Count -gt 0) {
        $header = @($rows[0].PSObject.Properties.Name)
    }
    else {
        $firstLine = Get-Content -LiteralPath $Path -TotalCount 1
        if ($firstLine) { $header = @($firstLine -split ',' | ForEach-Object { $_.Trim().Trim('"') }) }
    }
    $missing = @(Test-DhcpCsvHeader -DataType $DataType -Header $header)
    if ($missing.Count -gt 0) {
        throw "The CSV is missing required column(s): $($missing -join ', '). Re-export it with Export-DhcpServerData.ps1 -DataType $DataType."
    }
    if ($rows.Count -eq 0) {
        Write-Warning "The CSV '$Path' has a header but no data rows."
        return
    }

    $lineNumber = 1
    foreach ($row in $rows) {
        $lineNumber++
        $key = if ($DataType -eq 'Filter') { [string]$row.MacAddress } else { '{0} in scope {1}' -f $row.IPAddress, $row.ScopeId }
        $result = [ordered]@{ Line = $lineNumber; DataType = $DataType; Item = $key; Action = $null; Message = $null }

        $problems = @(Test-DhcpCsvRow -DataType $DataType -Row $row)
        if ($problems.Count -gt 0) {
            $result.Action = 'Skipped'
            $result.Message = $problems -join '; '
            Write-Warning "Line ${lineNumber}: skipped $key ($($result.Message))"
            [pscustomobject]$result
            continue
        }

        $splat = @{ ComputerName = $ComputerName; ErrorAction = 'Stop' }
        switch ($DataType) {
            'Lease' {
                $splat.ScopeId = $row.ScopeId.Trim()
                $splat.IPAddress = $row.IPAddress.Trim()
                $splat.ClientId = ConvertTo-DhcpMacAddress -Value $row.ClientId
                $splat.AddressState = $row.AddressState.Trim()
                $hostName = Get-DhcpRowValue -Row $row -Name 'HostName'
                if ($hostName) { $splat.HostName = $hostName }
                $description = Get-DhcpRowValue -Row $row -Name 'Description'
                if ($description) { $splat.Description = $description }
                $expiry = Get-DhcpRowValue -Row $row -Name 'LeaseExpiryTime'
                if ($expiry) {
                    $splat.LeaseExpiryTime = [datetime]::Parse($expiry, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                }
                $action = "Add lease (state $($splat.AddressState)) on $ComputerName"
            }
            'Reservation' {
                $splat.ScopeId = $row.ScopeId.Trim()
                $splat.IPAddress = $row.IPAddress.Trim()
                $splat.ClientId = ConvertTo-DhcpMacAddress -Value $row.ClientId
                $name = Get-DhcpRowValue -Row $row -Name 'Name'
                if ($name) { $splat.Name = $name }
                $description = Get-DhcpRowValue -Row $row -Name 'Description'
                if ($description) { $splat.Description = $description }
                $type = Get-DhcpRowValue -Row $row -Name 'Type'
                if ($type) { $splat.Type = $type }
                $action = "Add reservation on $ComputerName"
            }
            'Filter' {
                $splat.MacAddress = ConvertTo-DhcpMacAddress -Value $row.MacAddress
                $list = Get-DhcpRowValue -Row $row -Name 'List'
                $splat.List = if ($list) { $list } else { $FilterList }
                $description = Get-DhcpRowValue -Row $row -Name 'Description'
                if ($description) { $splat.Description = $description }
                $action = "Add to $($splat.List) filter list on $ComputerName"
            }
        }

        if (-not $PSCmdlet.ShouldProcess($key, $action)) {
            $result.Action = 'WhatIf'
            $result.Message = $action
            [pscustomobject]$result
            continue
        }
        try {
            switch ($DataType) {
                'Lease' { Add-DhcpServerv4Lease @splat | Out-Null }
                'Reservation' { Add-DhcpServerv4Reservation @splat | Out-Null }
                'Filter' { Add-DhcpServerv4Filter @splat | Out-Null }
            }
            $result.Action = 'Added'
            $result.Message = $action
            Write-Verbose "Line ${lineNumber}: added $key"
        }
        catch {
            $result.Action = 'Failed'
            $result.Message = $_.Exception.Message
            Write-Warning "Line ${lineNumber}: failed to add $key ($($result.Message))"
        }
        [pscustomobject]$result
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Get-Command -Name Add-DhcpServerv4Reservation -ErrorAction SilentlyContinue)) {
            throw 'The DhcpServer module is not available. Install the RSAT DHCP Server tools.'
        }
        $results = @(Import-DhcpServerDataFile -DataType $DataType -Path $Path -ComputerName $ComputerName -FilterList $FilterList)
        if ($ResultPath -and $results.Count -gt 0) {
            $results | Export-Csv -LiteralPath $ResultPath -NoTypeInformation -Encoding UTF8
        }
        $results
        $failed = @($results | Where-Object { $_.Action -eq 'Failed' }).Count
        $skipped = @($results | Where-Object { $_.Action -eq 'Skipped' }).Count
        Write-Verbose "Rows: $($results.Count); skipped: $skipped; failed: $failed"
        if ($failed -gt 0) { exit 2 }
    }
    catch {
        Write-Error -Message "DHCP import failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
