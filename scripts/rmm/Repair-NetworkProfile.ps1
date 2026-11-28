#Requires -Version 5.1
<#
.SYNOPSIS
    Reports whether a domain-joined computer's network connections use the DomainAuthenticated
    profile and, only when asked, tries to repair them.

.DESCRIPTION
    When Network Location Awareness fails to detect the domain at startup, Windows puts the
    connection in the Private or Public profile and domain firewall rules stop applying.

      * Default (report only): checks the profile of each connected interface (or the ones you
        name). Exit codes: 0 all DomainAuthenticated, or the computer is not domain joined;
        1 at least one interface is not DomainAuthenticated; 2 profiles cannot be read.
        Suitable as an RMM monitor. Makes no changes.
      * -Remediate: for interfaces that are not DomainAuthenticated, the script first checks that a
        domain controller can be located (nltest /dsgetdc). It then flushes the DNS client cache,
        restarts each affected network adapter, and waits for the profile to become
        DomainAuthenticated. If no DC can be located (for example, off the corporate network), it
        does not restart anything.

    WARNING: restarting an adapter drops every connection on it for several seconds, including
    remote sessions and the RMM agent's own connection. The script warns when it detects a remote
    session. The restart runs behind ShouldProcess with ConfirmImpact High: interactive runs prompt,
    and unattended RMM runs must pass -Confirm:$false explicitly.

.PARAMETER InterfaceAlias
    Interface(s) to check. Defaults to every interface that has a connection profile.

.PARAMETER Remediate
    Try to repair interfaces that are not DomainAuthenticated (restarts adapters).

.PARAMETER WaitSeconds
    How long to wait for domain detection after the adapter restart. Default 30.

.EXAMPLE
    .\Repair-NetworkProfile.ps1
    Report only (monitor).

.EXAMPLE
    .\Repair-NetworkProfile.ps1 -Remediate -InterfaceAlias Ethernet -Confirm:$false
    Unattended remediation, for example an RMM self-healing action.

.NOTES
    Exit codes: 0 OK / repaired / not domain joined; 1 not DomainAuthenticated / repair failed;
    2 profile unreadable; 3 remediation skipped because no domain controller could be located;
    4 unexpected error during remediation. Remediation requires administrative rights.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string[]]$InterfaceAlias,

    [switch]$Remediate,

    [ValidateRange(5, 600)]
    [int]$WaitSeconds = 30
)

Set-StrictMode -Version Latest

function Get-NetworkProfileStatus {
    <#
    .SYNOPSIS
        Summarizes connection profiles into a status and exit code. Pure function.
    .PARAMETER ConnectionProfile
        Objects with InterfaceAlias and NetworkCategory properties (Get-NetConnectionProfile output).
    .EXAMPLE
        Get-NetworkProfileStatus -ConnectionProfile (Get-NetConnectionProfile)
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$ConnectionProfile)

    $profiles = @($ConnectionProfile | Where-Object { $null -ne $_ })
    if ($profiles.Count -eq 0) {
        return [pscustomobject]@{ Status = 'Unknown'; ExitCode = 2; NonDomain = [string[]]@(); Message = 'No connection profile found.' }
    }
    $nonDomain = @($profiles | Where-Object { [string]$_.NetworkCategory -ne 'DomainAuthenticated' })
    if ($nonDomain.Count -eq 0) {
        return [pscustomobject]@{ Status = 'DomainAuthenticated'; ExitCode = 0; NonDomain = [string[]]@(); Message = 'All interfaces use the DomainAuthenticated profile.' }
    }
    $names = [string[]]@($nonDomain | ForEach-Object { [string]$_.InterfaceAlias })
    $detail = ($nonDomain | ForEach-Object { '{0}={1}' -f $_.InterfaceAlias, $_.NetworkCategory }) -join ', '
    [pscustomobject]@{ Status = 'NotDomainAuthenticated'; ExitCode = 1; NonDomain = $names; Message = "Not domain authenticated: $detail" }
}

function Get-ConnectionProfileSafe {
    <#
    .SYNOPSIS
        Returns connection profiles for the given interfaces (or all), or nothing on error.
    .PARAMETER InterfaceAlias
        Optional interface names.
    .EXAMPLE
        Get-ConnectionProfileSafe -InterfaceAlias Ethernet
    #>
    [CmdletBinding()]
    param([string[]]$InterfaceAlias)

    try {
        if ($InterfaceAlias) { foreach ($alias in $InterfaceAlias) { Get-NetConnectionProfile -InterfaceAlias $alias -ErrorAction Stop } }
        else { Get-NetConnectionProfile -ErrorAction Stop }
    }
    catch { Write-Verbose "Unable to read connection profile: $($_.Exception.Message)" }
}

function Get-DomainMembership {
    <#
    .SYNOPSIS
        Returns whether the computer is domain joined, and the domain name.
    .EXAMPLE
        Get-DomainMembership
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    [pscustomobject]@{ PartOfDomain = [bool]$cs.PartOfDomain; Domain = [string]$cs.Domain }
}

function Test-DomainControllerReachable {
    <#
    .SYNOPSIS
        Returns $true when a domain controller for the domain can be located (nltest /dsgetdc).
    .PARAMETER Domain
        DNS domain name.
    .EXAMPLE
        Test-DomainControllerReachable -Domain corp.example.com
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Domain)

    $null = & nltest.exe "/dsgetdc:$Domain" 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Test-RemoteSession {
    <#
    .SYNOPSIS
        Returns $true when the current session looks remote (PowerShell remoting, RDP or SSH).
    .EXAMPLE
        Test-RemoteSession
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $remoting = $null -ne (Get-Variable -Name PSSenderInfo -ValueOnly -ErrorAction SilentlyContinue)
    return ($remoting -or [string]$env:SESSIONNAME -like 'RDP-*' -or -not [string]::IsNullOrEmpty($env:SSH_CONNECTION))
}

function Repair-DomainNetworkProfile {
    <#
    .SYNOPSIS
        Runs the report or remediation flow and returns a result object.
    .PARAMETER InterfaceAlias
        Interfaces to check.
    .PARAMETER Remediate
        Restart affected adapters.
    .PARAMETER WaitSeconds
        Maximum wait for domain detection.
    .PARAMETER PollSeconds
        Polling interval while waiting.
    .EXAMPLE
        Repair-DomainNetworkProfile
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [string[]]$InterfaceAlias,
        [switch]$Remediate,
        [int]$WaitSeconds = 30,
        [int]$PollSeconds = 5
    )

    $steps = New-Object System.Collections.Generic.List[string]
    $membership = Get-DomainMembership
    if (-not $membership.PartOfDomain) {
        $steps.Add('The computer is not domain joined; the DomainAuthenticated profile does not apply.')
        return [pscustomobject]@{ Status = 'NotDomainJoined'; ExitCode = 0; Steps = [string[]]$steps }
    }

    $before = Get-NetworkProfileStatus -ConnectionProfile @(Get-ConnectionProfileSafe -InterfaceAlias $InterfaceAlias)
    $steps.Add("Before: $($before.Message)")
    if (-not $Remediate -or $before.ExitCode -ne 1) {
        return [pscustomobject]@{ Status = $before.Status; ExitCode = $before.ExitCode; Steps = [string[]]$steps }
    }

    if (-not (Test-DomainControllerReachable -Domain $membership.Domain)) {
        $steps.Add("No domain controller for $($membership.Domain) can be located (off network or VPN down); adapters were not restarted.")
        return [pscustomobject]@{ Status = 'DomainUnreachable'; ExitCode = 3; Steps = [string[]]$steps }
    }
    if (Test-RemoteSession) {
        Write-Warning 'This looks like a remote session. Restarting an adapter it uses will disconnect you.'
    }

    try {
        if ($PSCmdlet.ShouldProcess('DNS client cache', 'Clear')) {
            Clear-DnsClientCache -ErrorAction Continue
            $steps.Add('DNS client cache cleared.')
        }
        foreach ($alias in $before.NonDomain) {
            if ($PSCmdlet.ShouldProcess($alias, 'Restart network adapter (connections on this adapter will drop)')) {
                Write-Warning "Restarting adapter '$alias'. Connections on it will drop for several seconds."
                Restart-NetAdapter -Name $alias -Confirm:$false -ErrorAction Stop
                $steps.Add("Adapter '$alias' restarted.")
            }
            else { $steps.Add("Adapter '$alias' restart skipped.") }
        }
    }
    catch {
        $steps.Add("Error: $($_.Exception.Message)")
        return [pscustomobject]@{ Status = 'RepairError'; ExitCode = 4; Steps = [string[]]$steps }
    }

    $after = $before
    $elapsed = 0
    while ($elapsed -lt $WaitSeconds) {
        Start-Sleep -Seconds $PollSeconds
        $elapsed += $PollSeconds
        $after = Get-NetworkProfileStatus -ConnectionProfile @(Get-ConnectionProfileSafe -InterfaceAlias $before.NonDomain)
        if ($after.ExitCode -eq 0) { break }
    }
    $steps.Add("After ${elapsed}s: $($after.Message)")
    if ($after.ExitCode -eq 0) { return [pscustomobject]@{ Status = 'Repaired'; ExitCode = 0; Steps = [string[]]$steps } }
    [pscustomobject]@{ Status = 'RepairFailed'; ExitCode = 1; Steps = [string[]]$steps }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Repair-DomainNetworkProfile -InterfaceAlias $InterfaceAlias -Remediate:$Remediate -WaitSeconds $WaitSeconds
        $result.Steps | ForEach-Object { Write-Verbose $_ }
        $result
        exit $result.ExitCode
    }
    catch {
        Write-Error -Message "Network profile check failed: $($_.Exception.Message)" -ErrorAction Continue
        exit 4
    }
}
