#Requires -Version 5.1
<#
.SYNOPSIS
    Exports Windows DHCP Server leases, reservations or MAC filters to a CSV file that
    Import-DhcpServerData.ps1 can read back.

.DESCRIPTION
    Writes one CSV per data type, with a fixed column set that matches what the import script
    requires:

      Lease        ScopeId, IPAddress, ClientId, HostName, AddressState, LeaseExpiryTime, Description
      Reservation  ScopeId, IPAddress, ClientId, Name, Description, Type
      Filter       MacAddress, Description, List

    LeaseExpiryTime is written in ISO 8601 round-trip format so it imports correctly on servers
    with any regional settings.

    For a complete server migration, Microsoft's Export-DhcpServer / Import-DhcpServer cmdlets
    (XML) are the better tool. This script is for selective, reviewable moves, for example
    copying reservations from one scope to another server or seeding a MAC allow list.

.PARAMETER DataType
    Lease, Reservation or Filter.

.PARAMETER Path
    Output CSV path.

.PARAMETER ComputerName
    DHCP server to read from. Defaults to the local computer.

.PARAMETER ScopeId
    Limit lease and reservation exports to these IPv4 scope IDs. Defaults to all scopes.

.PARAMETER FilterList
    Filter export only: Allow (default) or Deny.

.PARAMETER Force
    Overwrite an existing output file.

.EXAMPLE
    .\Export-DhcpServerData.ps1 -DataType Reservation -ComputerName dhcp01.corp.example.com -Path .\reservations.csv

.EXAMPLE
    .\Export-DhcpServerData.ps1 -DataType Lease -ScopeId 192.0.2.0 -Path .\leases.csv

.NOTES
    Requires the DhcpServer module (RSAT DHCP tools) and read access to the DHCP server.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Lease', 'Reservation', 'Filter')]
    [string]$DataType,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [ValidateNotNullOrEmpty()]
    [string]$ComputerName = $env:COMPUTERNAME,

    [string[]]$ScopeId,

    [ValidateSet('Allow', 'Deny')]
    [string]$FilterList = 'Allow',

    [switch]$Force
)

Set-StrictMode -Version Latest

# Keep this schema identical to the one in Import-DhcpServerData.ps1 (a test enforces it).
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

function ConvertTo-DhcpCsvRecord {
    <#
    .SYNOPSIS
        Converts a DHCP server object into a CSV row with the schema's columns, in order.
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER InputObject
        Object returned by Get-DhcpServerv4Lease, Get-DhcpServerv4Reservation or Get-DhcpServerv4Filter.
    .PARAMETER FilterList
        Value written to the List column for filters when the object does not carry one.
    .EXAMPLE
        Get-DhcpServerv4Reservation -ScopeId 192.0.2.0 | ConvertTo-DhcpCsvRecord -DataType Reservation
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory, ValueFromPipeline)][object]$InputObject,
        [string]$FilterList = 'Allow'
    )

    process {
        $row = [ordered]@{}
        foreach ($column in $script:DhcpCsvSchema[$DataType].Columns) {
            $value = $null
            if ($InputObject.PSObject.Properties[$column]) { $value = $InputObject.$column }
            switch ($column) {
                'LeaseExpiryTime' {
                    if ($value -is [datetime]) { $value = $value.ToString('o') }
                }
                'List' {
                    if (-not $value) { $value = $FilterList }
                }
            }
            if ($null -ne $value -and $value -isnot [string]) { $value = [string]$value }
            $row[$column] = $value
        }
        [pscustomobject]$row
    }
}

function Get-DhcpServerDataRecord {
    <#
    .SYNOPSIS
        Reads the requested data type from the DHCP server and returns CSV-ready rows.
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER ComputerName
        DHCP server name.
    .PARAMETER ScopeId
        Optional scope IDs (Lease and Reservation).
    .PARAMETER FilterList
        Allow or Deny (Filter).
    .EXAMPLE
        Get-DhcpServerDataRecord -DataType Lease -ComputerName dhcp01
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory)][string]$ComputerName,
        [string[]]$ScopeId,
        [ValidateSet('Allow', 'Deny')][string]$FilterList = 'Allow'
    )

    if ($DataType -eq 'Filter') {
        return Get-DhcpServerv4Filter -ComputerName $ComputerName -List $FilterList -ErrorAction Stop |
            ConvertTo-DhcpCsvRecord -DataType Filter -FilterList $FilterList
    }

    if (-not $ScopeId) {
        $ScopeId = @(Get-DhcpServerv4Scope -ComputerName $ComputerName -ErrorAction Stop | ForEach-Object { [string]$_.ScopeId })
    }
    foreach ($scope in $ScopeId) {
        Write-Verbose "Reading $DataType data from scope $scope on $ComputerName"
        if ($DataType -eq 'Lease') {
            Get-DhcpServerv4Lease -ComputerName $ComputerName -ScopeId $scope -ErrorAction Stop |
                ConvertTo-DhcpCsvRecord -DataType Lease
        }
        else {
            Get-DhcpServerv4Reservation -ComputerName $ComputerName -ScopeId $scope -ErrorAction Stop |
                ConvertTo-DhcpCsvRecord -DataType Reservation
        }
    }
}

function Export-DhcpServerDataFile {
    <#
    .SYNOPSIS
        Exports the requested data type to CSV and returns a summary object.
    .PARAMETER DataType
        Lease, Reservation or Filter.
    .PARAMETER Path
        Output CSV path.
    .PARAMETER ComputerName
        DHCP server name.
    .PARAMETER ScopeId
        Optional scope IDs.
    .PARAMETER FilterList
        Allow or Deny.
    .PARAMETER Force
        Overwrite an existing file.
    .EXAMPLE
        Export-DhcpServerDataFile -DataType Reservation -Path .\r.csv -ComputerName dhcp01
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lease', 'Reservation', 'Filter')][string]$DataType,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ComputerName,
        [string[]]$ScopeId,
        [ValidateSet('Allow', 'Deny')][string]$FilterList = 'Allow',
        [switch]$Force
    )

    if ((Test-Path -LiteralPath $Path) -and -not $Force) {
        throw "Output file '$Path' already exists. Use -Force to overwrite it."
    }
    $rows = @(Get-DhcpServerDataRecord -DataType $DataType -ComputerName $ComputerName -ScopeId $ScopeId -FilterList $FilterList)
    if ($PSCmdlet.ShouldProcess($Path, "Write $($rows.Count) $DataType row(s) from $ComputerName")) {
        if ($rows.Count -gt 0) {
            $rows | Select-Object -Property $script:DhcpCsvSchema[$DataType].Columns |
                Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
        }
        else {
            # Write the header so the file is still a valid, importable (empty) CSV.
            Set-Content -LiteralPath $Path -Value (($script:DhcpCsvSchema[$DataType].Columns | ForEach-Object { '"{0}"' -f $_ }) -join ',') -Encoding UTF8
        }
    }
    [pscustomobject]@{ DataType = $DataType; ComputerName = $ComputerName; Path = $Path; Rows = $rows.Count }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue)) {
            throw 'The DhcpServer module is not available. Install the RSAT DHCP Server tools.'
        }
        Export-DhcpServerDataFile -DataType $DataType -Path $Path -ComputerName $ComputerName -ScopeId $ScopeId -FilterList $FilterList -Force:$Force
    }
    catch {
        Write-Error -Message "DHCP export failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
