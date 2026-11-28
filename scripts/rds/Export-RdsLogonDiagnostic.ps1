#Requires -Version 5.1
<#
.SYNOPSIS
    Collects a read-only diagnostic bundle for slow or failing logons and Group Policy processing
    on a Remote Desktop Session Host (or any domain member).

.DESCRIPTION
    Gathers, into one timestamped folder:

      summary.txt      OS and uptime, IP and DNS client configuration, DC discovery (nltest),
                       secure channel tests, domain SRV records, SYSVOL / NETLOGON access,
                       DFS referral cache (when dfsutil is installed), key services, sessions,
                       SMB connections, time synchronization, RDS licensing configuration and
                       the RDP listener certificate.
      ports.csv        TCP tests (DNS, Kerberos, RPC, LDAP, SMB, LDAPS, Global Catalog) to each
                       domain controller and additional server.
      events.csv       Events from the System, Application, Group Policy, User Profile Service and
                       TerminalServices logs within the time window that are Critical, Error or
                       Warning, or whose message contains one of the -MatchText values (for
                       example a user name or SID).
      gpresult.txt / gpresult.html   Resultant Set of Policy for the current user (unless -SkipGPResult).
      *.evtx           Full exports of the System, Application and Group Policy logs (-ExportEventLog).
      gpsvc.log        Group Policy service debug log, if debug logging was enabled
                       (see Set-GPSvcDebugLogging.ps1).

    The script does not change configuration and writes nothing outside the output folder. Note
    that "nltest /dsgetdc /force" forces a fresh domain controller lookup (refreshing the locator
    cache), and the port tests send TCP connection attempts to every DC and server listed.

.PARAMETER OutputDirectory
    Parent folder for the bundle. Default: the TEMP folder.

.PARAMETER Domain
    DNS domain name. Default: the USERDNSDOMAIN environment variable.

.PARAMETER DomainController
    Domain controllers to test directly. If omitted, the DC returned by DC discovery is used.

.PARAMETER AdditionalServer
    Other servers to test (file, print or profile servers).

.PARAMETER StartTime
    Start of the event window. Default: 24 hours ago.

.PARAMETER EndTime
    End of the event window. Default: now.

.PARAMETER MatchText
    Text that makes an event relevant regardless of level (user names, SIDs, keywords).

.PARAMETER ExportEventLog
    Also export full .evtx copies of the System, Application and Group Policy logs.

.PARAMETER SkipGPResult
    Do not run gpresult (it can take a while on large policy sets).

.PARAMETER Compress
    Create a .zip of the bundle folder as well.

.EXAMPLE
    .\Export-RdsLogonDiagnostic.ps1 -MatchText 'alex.example' -StartTime (Get-Date).AddHours(-2)

.EXAMPLE
    .\Export-RdsLogonDiagnostic.ps1 -DomainController dc01.corp.example.com, dc02.corp.example.com -AdditionalServer fs01.corp.example.com -ExportEventLog -Compress

.NOTES
    Run elevated for complete event log and service data. The bundle can contain user names,
    host names and IP addresses: handle it as sensitive and review it before sharing.
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$OutputDirectory = $(if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }),

    [string]$Domain = $env:USERDNSDOMAIN,

    [string[]]$DomainController = @(),

    [string[]]$AdditionalServer = @(),

    [datetime]$StartTime = (Get-Date).AddHours(-24),

    [datetime]$EndTime = (Get-Date),

    [string[]]$MatchText = @(),

    [switch]$ExportEventLog,

    [switch]$SkipGPResult,

    [switch]$Compress
)

Set-StrictMode -Version Latest

$script:EventLogNames = @(
    'System'
    'Application'
    'Microsoft-Windows-GroupPolicy/Operational'
    'Microsoft-Windows-User Profile Service/Operational'
    'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'
    'Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational'
)
$script:PortList = [ordered]@{ DNS = 53; Kerberos = 88; RPC = 135; LDAP = 389; SMB = 445; LDAPS = 636; GlobalCatalog = 3268 }

function Select-DiagnosticEvent {
    <#
    .SYNOPSIS
        Keeps events that are Critical, Error or Warning, or whose message contains a match text. Pure function.
    .PARAMETER InputObject
        Event records (Get-WinEvent output or objects with Level and Message).
    .PARAMETER MatchText
        Case-insensitive literal text to look for in the message.
    .EXAMPLE
        Get-WinEvent -LogName System -MaxEvents 100 | Select-DiagnosticEvent -MatchText 'S-1-5-21-0-0-0-1001'
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(ValueFromPipeline)][AllowNull()][object]$InputObject,
        [string[]]$MatchText = @()
    )

    begin {
        $patterns = @($MatchText | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [regex]::Escape($_) })
        $regex = if ($patterns.Count -gt 0) { [regex]::new(($patterns -join '|'), 'IgnoreCase') } else { $null }
    }
    process {
        if ($null -eq $InputObject) { return }
        $level = if ($InputObject.PSObject.Properties['Level']) { [int]$InputObject.Level } else { 4 }
        # Level 1 = Critical, 2 = Error, 3 = Warning. Level 0 (LogAlways) is not an error.
        if ($level -ge 1 -and $level -le 3) { return $InputObject }
        $message = if ($InputObject.PSObject.Properties['Message']) { [string]$InputObject.Message } else { '' }
        if ($regex -and $message -and $regex.IsMatch($message)) { return $InputObject }
    }
}

function Get-PortTestPlan {
    <#
    .SYNOPSIS
        Returns one entry per target and service port to test. Pure function.
    .PARAMETER ComputerName
        Targets (duplicates and empty values are removed).
    .EXAMPLE
        Get-PortTestPlan -ComputerName dc01.corp.example.com
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][string[]]$ComputerName = @())

    $targets = @($ComputerName | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
    foreach ($target in $targets) {
        foreach ($entry in $script:PortList.GetEnumerator()) {
            [pscustomobject]@{ Target = $target; Service = $entry.Key; Port = [int]$entry.Value }
        }
    }
}

function ConvertTo-LicensingModeName {
    <#
    .SYNOPSIS
        Translates the RDS licensing mode policy value (LicensingMode) to text. Pure function.
    .PARAMETER Value
        Policy value.
    .EXAMPLE
        ConvertTo-LicensingModeName -Value 4
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return 'Not set by policy' }
    switch ([int]$Value) {
        2 { return 'Per Device' }
        4 { return 'Per User' }
        5 { return 'Not configured' }
        default { return "Unknown ($Value)" }
    }
}

function Invoke-CapturedCommand {
    <#
    .SYNOPSIS
        Runs a script block and returns its output as text under a section header; errors become text.
    .PARAMETER Title
        Section title.
    .PARAMETER ScriptBlock
        Commands to run.
    .EXAMPLE
        Invoke-CapturedCommand -Title 'IP CONFIGURATION' -ScriptBlock { ipconfig /all }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock
    )

    $rule = '=' * 78
    $body = try {
        (& $ScriptBlock 2>&1 | Out-String -Width 250).TrimEnd()
    }
    catch {
        "ERROR: $($_.Exception.Message)"
    }
    "`r`n$rule`r`n$Title`r`n$rule`r`n$body"
}

function Test-ServicePort {
    <#
    .SYNOPSIS
        Tests a TCP port and returns a result row.
    .PARAMETER Target
        Host name or address.
    .PARAMETER Service
        Label for the port.
    .PARAMETER Port
        TCP port.
    .EXAMPLE
        Test-ServicePort -Target dc01 -Service LDAP -Port 389
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][string]$Service, [Parameter(Mandatory)][int]$Port)

    try {
        $test = Test-NetConnection -ComputerName $Target -Port $Port -WarningAction SilentlyContinue -ErrorAction Stop
        [pscustomobject]@{ Target = $Target; Service = $Service; Port = $Port; RemoteAddress = [string]$test.RemoteAddress; Success = [bool]$test.TcpTestSucceeded }
    }
    catch {
        [pscustomobject]@{ Target = $Target; Service = $Service; Port = $Port; RemoteAddress = $null; Success = $false }
    }
}

function Get-RdsLicensingSummary {
    <#
    .SYNOPSIS
        Returns the RDS licensing mode and configured license servers (WMI and policy).
    .EXAMPLE
        Get-RdsLicensingSummary
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $setting = Get-CimInstance -Namespace 'root/cimv2/TerminalServices' -ClassName Win32_TerminalServiceSetting -ErrorAction Stop
    $servers = $null
    try { $servers = (Invoke-CimMethod -InputObject $setting -MethodName GetSpecifiedLicenseServerList -ErrorAction Stop).SpecifiedLSList }
    catch { Write-Verbose "GetSpecifiedLicenseServerList failed: $($_.Exception.Message)" }
    $policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
    $policyMode = $null
    try { $policyMode = (Get-ItemProperty -Path $policyKey -Name LicensingMode -ErrorAction Stop).LicensingMode } catch { $policyMode = $null }
    $policyServers = $null
    try { $policyServers = (Get-ItemProperty -Path "$policyKey\LicenseServers" -ErrorAction Stop).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { $_.Name } } catch { $policyServers = $null }
    [pscustomobject]@{
        LicensingType          = $setting.LicensingType
        LicensingName          = $setting.LicensingName
        ConfiguredServers      = @($servers) -join ', '
        PolicyLicensingMode    = ConvertTo-LicensingModeName -Value $policyMode
        PolicyLicenseServers   = @($policyServers) -join ', '
    }
}

function Get-RdpListenerCertificate {
    <#
    .SYNOPSIS
        Returns the certificate bound to the RDP-Tcp listener and its validity.
    .EXAMPLE
        Get-RdpListenerCertificate
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $listener = Get-CimInstance -Namespace 'root/cimv2/TerminalServices' -ClassName Win32_TSGeneralSetting -Filter "TerminalName='RDP-tcp'" -ErrorAction Stop
    $thumbprint = [string]$listener.SSLCertificateSHA1Hash
    $cert = foreach ($store in 'Cert:\LocalMachine\My', 'Cert:\LocalMachine\Remote Desktop') {
        Get-ChildItem -Path $store -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $thumbprint } | Select-Object -First 1
    }
    $cert = @($cert)[0]
    [pscustomobject]@{
        Thumbprint = $thumbprint
        Subject    = if ($cert) { $cert.Subject } else { 'Certificate not found in LocalMachine\My or Remote Desktop store' }
        Issuer     = if ($cert) { $cert.Issuer } else { $null }
        NotAfter   = if ($cert) { $cert.NotAfter } else { $null }
        DaysLeft   = if ($cert) { [int]($cert.NotAfter - (Get-Date)).TotalDays } else { $null }
    }
}

function Get-DiagnosticEventRecord {
    <#
    .SYNOPSIS
        Reads events from the diagnostic logs in the window and returns the relevant ones as flat rows.
    .PARAMETER StartTime
        Window start.
    .PARAMETER EndTime
        Window end.
    .PARAMETER MatchText
        Extra match text.
    .EXAMPLE
        Get-DiagnosticEventRecord -StartTime (Get-Date).AddHours(-2) -EndTime (Get-Date)
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][datetime]$StartTime, [Parameter(Mandatory)][datetime]$EndTime, [string[]]$MatchText = @())

    foreach ($log in $script:EventLogNames) {
        try {
            Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $StartTime; EndTime = $EndTime } -ErrorAction Stop |
                Select-DiagnosticEvent -MatchText $MatchText |
                ForEach-Object {
                    [pscustomobject]@{
                        TimeCreated = $_.TimeCreated
                        LogName     = $log
                        Id          = $_.Id
                        Level       = $_.LevelDisplayName
                        Provider    = $_.ProviderName
                        ActivityId  = $_.ActivityId
                        Message     = ([string]$_.Message) -replace '\s*\r?\n\s*', ' '
                    }
                }
        }
        catch {
            Write-Verbose "No events read from '$log': $($_.Exception.Message)"
        }
    }
}

function Export-RdsDiagnosticBundle {
    <#
    .SYNOPSIS
        Creates the bundle folder and returns a summary object.
    .PARAMETER OutputDirectory
        Parent folder.
    .PARAMETER Domain
        DNS domain name.
    .PARAMETER DomainController
        DCs to test.
    .PARAMETER AdditionalServer
        Other servers to test.
    .PARAMETER StartTime
        Event window start.
    .PARAMETER EndTime
        Event window end.
    .PARAMETER MatchText
        Extra event match text.
    .PARAMETER ExportEventLog
        Export full .evtx copies.
    .PARAMETER SkipGPResult
        Skip gpresult.
    .PARAMETER Compress
        Zip the bundle.
    .EXAMPLE
        Export-RdsDiagnosticBundle -OutputDirectory C:\Temp
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$Domain,
        [string[]]$DomainController = @(),
        [string[]]$AdditionalServer = @(),
        [datetime]$StartTime = (Get-Date).AddHours(-24),
        [datetime]$EndTime = (Get-Date),
        [string[]]$MatchText = @(),
        [switch]$ExportEventLog,
        [switch]$SkipGPResult,
        [switch]$Compress
    )

    if ($EndTime -le $StartTime) { throw 'EndTime must be later than StartTime.' }
    $bundle = Join-Path -Path $OutputDirectory -ChildPath ('RDS-Diag-{0}-{1:yyyyMMdd-HHmmss}' -f $env:COMPUTERNAME, (Get-Date))
    New-Item -Path $bundle -ItemType Directory -Force | Out-Null
    $summaryPath = Join-Path -Path $bundle -ChildPath 'summary.txt'

    $dcs = @($DomainController | Where-Object { $_ })
    if ($dcs.Count -eq 0 -and $Domain) {
        try {
            $discovered = (nltest.exe "/dsgetdc:$Domain" 2>$null | Select-String -Pattern '^\s*DC:\s*\\\\(?<dc>\S+)').Matches
            if ($discovered) { $dcs = @($discovered[0].Groups['dc'].Value) }
        }
        catch { Write-Verbose "DC discovery failed: $($_.Exception.Message)" }
    }

    $sections = New-Object System.Collections.Generic.List[string]
    $sections.Add(('RDS / Group Policy diagnostics for {0}, collected {1:s}. Event window {2:s} to {3:s}. Domain: {4}. DCs tested: {5}.' -f $env:COMPUTERNAME, (Get-Date), $StartTime, $EndTime, $Domain, ($dcs -join ', ')))
    $sections.Add((Invoke-CapturedCommand -Title 'OPERATING SYSTEM AND UPTIME' -ScriptBlock {
                Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber, LastBootUpTime, @{ Name = 'Uptime'; Expression = { (Get-Date) - $_.LastBootUpTime } } | Format-List
            }))
    $sections.Add((Invoke-CapturedCommand -Title 'IP CONFIGURATION' -ScriptBlock { ipconfig.exe /all }))
    $sections.Add((Invoke-CapturedCommand -Title 'DNS CLIENT SERVERS' -ScriptBlock { Get-DnsClientServerAddress -AddressFamily IPv4 | Format-Table InterfaceAlias, ServerAddresses -AutoSize }))
    $sections.Add((Invoke-CapturedCommand -Title 'NETWORK PROFILES' -ScriptBlock { Get-NetConnectionProfile | Format-Table InterfaceAlias, NetworkCategory -AutoSize }))
    if ($Domain) {
        $sections.Add((Invoke-CapturedCommand -Title 'DOMAIN CONTROLLER DISCOVERY' -ScriptBlock { nltest.exe "/dsgetdc:$Domain" /force }))
        $sections.Add((Invoke-CapturedCommand -Title 'SECURE CHANNEL' -ScriptBlock { nltest.exe "/sc_verify:$Domain"; Test-ComputerSecureChannel }))
        $sections.Add((Invoke-CapturedCommand -Title 'DOMAIN SRV RECORDS' -ScriptBlock {
                    Resolve-DnsName -Type SRV -Name "_ldap._tcp.dc._msdcs.$Domain" | Format-Table -AutoSize
                    Resolve-DnsName -Type SRV -Name "_kerberos._tcp.$Domain" | Format-Table -AutoSize
                }))
        $sections.Add((Invoke-CapturedCommand -Title 'SYSVOL AND NETLOGON ACCESS' -ScriptBlock {
                    Get-ChildItem -Path "\\$Domain\SYSVOL" -ErrorAction Stop | Select-Object -First 20 FullName
                    Get-ChildItem -Path "\\$Domain\NETLOGON" -ErrorAction Stop | Select-Object -First 20 FullName
                }))
    }
    else {
        $sections.Add('No domain name available (USERDNSDOMAIN is empty and -Domain was not given); domain checks skipped.')
    }
    foreach ($dc in $dcs) {
        $sections.Add((Invoke-CapturedCommand -Title "DIRECT SYSVOL ACCESS: $dc" -ScriptBlock { Get-ChildItem -Path "\\$dc\SYSVOL" -ErrorAction Stop | Select-Object -First 20 FullName }))
    }
    if (Get-Command -Name dfsutil.exe -ErrorAction SilentlyContinue) {
        $sections.Add((Invoke-CapturedCommand -Title 'DFS REFERRAL CACHE' -ScriptBlock { dfsutil.exe /pktinfo }))
    }
    $sections.Add((Invoke-CapturedCommand -Title 'KEY SERVICES' -ScriptBlock {
                Get-CimInstance -ClassName Win32_Service | Where-Object Name -in 'NlaSvc', 'Netlogon', 'gpsvc', 'ProfSvc', 'TermService', 'LanmanWorkstation', 'Spooler' |
                    Format-Table Name, State, StartMode, ProcessId -AutoSize
            }))
    $sections.Add((Invoke-CapturedCommand -Title 'SESSIONS' -ScriptBlock { qwinsta.exe }))
    $sections.Add((Invoke-CapturedCommand -Title 'SMB CONNECTIONS' -ScriptBlock { Get-SmbConnection | Format-Table -AutoSize }))
    $sections.Add((Invoke-CapturedCommand -Title 'TIME SYNCHRONIZATION' -ScriptBlock { w32tm.exe /query /status; w32tm.exe /query /source }))
    $sections.Add((Invoke-CapturedCommand -Title 'RDS LICENSING' -ScriptBlock { Get-RdsLicensingSummary | Format-List }))
    $sections.Add((Invoke-CapturedCommand -Title 'RDP LISTENER CERTIFICATE' -ScriptBlock { Get-RdpListenerCertificate | Format-List }))

    $ports = @(Get-PortTestPlan -ComputerName (@($dcs) + @($AdditionalServer)) | ForEach-Object { Test-ServicePort -Target $_.Target -Service $_.Service -Port $_.Port })
    if ($ports.Count -gt 0) { $ports | Export-Csv -Path (Join-Path $bundle 'ports.csv') -NoTypeInformation -Encoding UTF8 }

    $events = @(Get-DiagnosticEventRecord -StartTime $StartTime -EndTime $EndTime -MatchText $MatchText | Sort-Object -Property TimeCreated)
    if ($events.Count -gt 0) { $events | Export-Csv -Path (Join-Path $bundle 'events.csv') -NoTypeInformation -Encoding UTF8 }

    if (-not $SkipGPResult) {
        $sections.Add((Invoke-CapturedCommand -Title 'GPRESULT /R' -ScriptBlock { gpresult.exe /r }))
        $null = gpresult.exe /h (Join-Path $bundle 'gpresult.html') /f 2>&1
    }
    if ($ExportEventLog) {
        foreach ($log in @('System', 'Application', 'Microsoft-Windows-GroupPolicy/Operational')) {
            $file = Join-Path -Path $bundle -ChildPath (($log -replace '[\\/]', '-') + '.evtx')
            $null = wevtutil.exe epl $log $file 2>&1
        }
    }
    $gpsvc = Join-Path -Path $env:SystemRoot -ChildPath 'debug\usermode\gpsvc.log'
    if (Test-Path -LiteralPath $gpsvc) { Copy-Item -LiteralPath $gpsvc -Destination $bundle -ErrorAction SilentlyContinue }

    $sections | Set-Content -Path $summaryPath -Encoding UTF8
    $zip = $null
    if ($Compress) {
        $zip = "$bundle.zip"
        Compress-Archive -Path (Join-Path $bundle '*') -DestinationPath $zip -Force
    }
    [pscustomobject]@{
        BundlePath     = $bundle
        ZipPath        = $zip
        EventCount     = $events.Count
        PortTests      = $ports.Count
        FailedPorts    = @($ports | Where-Object { -not $_.Success } | ForEach-Object { "$($_.Target):$($_.Port)" }) -join ', '
        DomainTested   = $Domain
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        Export-RdsDiagnosticBundle -OutputDirectory $OutputDirectory -Domain $Domain -DomainController $DomainController `
            -AdditionalServer $AdditionalServer -StartTime $StartTime -EndTime $EndTime -MatchText $MatchText `
            -ExportEventLog:$ExportEventLog -SkipGPResult:$SkipGPResult -Compress:$Compress
    }
    catch {
        Write-Error -Message "Diagnostic collection failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
