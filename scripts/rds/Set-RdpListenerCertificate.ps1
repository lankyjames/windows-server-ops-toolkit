#Requires -Version 5.1
<#
.SYNOPSIS
    Binds a certificate from the local computer store to the RDP-Tcp listener.

.DESCRIPTION
    Replaces the self-signed Remote Desktop certificate with a CA-issued one by setting
    SSLCertificateSHA1Hash on the Win32_TSGeneralSetting instance for the RDP-Tcp listener.

    Before it changes anything, the script checks that the certificate:
      * is in Cert:\LocalMachine\My;
      * has a private key;
      * is currently valid (NotBefore / NotAfter);
      * allows Server Authentication (EKU 1.3.6.1.5.5.7.3.1), or has no EKU restriction.

    The change runs behind ShouldProcess with ConfirmImpact High and reports the previous and
    new thumbprints. New connections use the new certificate. Existing sessions are not
    disconnected.

    Deployments with an RD Connection Broker manage certificates through the deployment
    properties (Set-RDCertificate). Use this script for standalone session hosts and servers
    that are used for remote administration.

.PARAMETER Thumbprint
    Thumbprint of the certificate to bind (40 hexadecimal characters; spaces are removed).

.PARAMETER Force
    Bind even when the suitability checks fail (not recommended).

.EXAMPLE
    .\Set-RdpListenerCertificate.ps1 -Thumbprint 0123456789ABCDEF0123456789ABCDEF01234567 -WhatIf

.NOTES
    Requires administrative rights. If clients still see the old certificate, check that the
    Remote Desktop Services account (NETWORK SERVICE) can read the certificate's private key.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [string]$Thumbprint,

    [switch]$Force
)

Set-StrictMode -Version Latest

function ConvertTo-NormalizedThumbprint {
    <#
    .SYNOPSIS
        Removes spaces and invisible characters and upper-cases a thumbprint; returns $null if it is not 40 hex characters.
    .PARAMETER Value
        Thumbprint text (often pasted from the certificate dialog).
    .EXAMPLE
        ConvertTo-NormalizedThumbprint -Value '01 23 45 ...'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value)

    $clean = ($Value -replace '[\s\u200E\u200F\uFEFF]', '').ToUpperInvariant()
    if ($clean -notmatch '^[0-9A-F]{40}$') { return $null }
    return $clean
}

function Test-RdpCertificateSuitability {
    <#
    .SYNOPSIS
        Returns a list of reasons the certificate is unsuitable for RDP (empty when suitable). Pure function.
    .PARAMETER Certificate
        Certificate object (X509Certificate2 from the Cert: drive, or an object with the same properties).
    .PARAMETER Now
        Reference time. Default: now.
    .EXAMPLE
        Test-RdpCertificateSuitability -Certificate (Get-Item Cert:\LocalMachine\My\<thumbprint>)
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][object]$Certificate,
        [datetime]$Now = (Get-Date)
    )

    $problems = New-Object System.Collections.Generic.List[string]
    if (-not $Certificate.HasPrivateKey) { $problems.Add('The certificate has no private key.') }
    if ($Certificate.NotBefore -gt $Now) { $problems.Add("The certificate is not valid until $($Certificate.NotBefore).") }
    if ($Certificate.NotAfter -le $Now) { $problems.Add("The certificate expired on $($Certificate.NotAfter).") }
    $eku = @()
    if ($Certificate.PSObject.Properties['EnhancedKeyUsageList'] -and $Certificate.EnhancedKeyUsageList) {
        $eku = @($Certificate.EnhancedKeyUsageList | ForEach-Object { [string]$_.ObjectId })
    }
    if ($eku.Count -gt 0 -and $eku -notcontains '1.3.6.1.5.5.7.3.1') {
        $problems.Add('The certificate does not allow Server Authentication (EKU 1.3.6.1.5.5.7.3.1).')
    }
    [string[]]$problems
}

function Set-RdpCertificateBinding {
    <#
    .SYNOPSIS
        Validates the certificate and updates the RDP-Tcp listener binding.
    .PARAMETER Thumbprint
        Normalized thumbprint.
    .PARAMETER Force
        Ignore failed suitability checks.
    .EXAMPLE
        Set-RdpCertificateBinding -Thumbprint $thumbprint -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Thumbprint, [switch]$Force)

    $certificate = Get-ChildItem -Path 'Cert:\LocalMachine\My' | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
    if (-not $certificate) { throw "No certificate with thumbprint $Thumbprint in Cert:\LocalMachine\My." }
    $problems = @(Test-RdpCertificateSuitability -Certificate $certificate)
    if ($problems.Count -gt 0 -and -not $Force) {
        throw "Certificate is not suitable: $($problems -join ' ') Use -Force to bind it anyway."
    }

    $listener = Get-CimInstance -Namespace 'root/cimv2/TerminalServices' -ClassName Win32_TSGeneralSetting -Filter "TerminalName='RDP-tcp'" -ErrorAction Stop
    $previous = [string]$listener.SSLCertificateSHA1Hash
    if ($previous -eq $Thumbprint) {
        return [pscustomobject]@{ Result = 'AlreadyBound'; Previous = $previous; Current = $Thumbprint; Subject = $certificate.Subject; Warnings = [string[]]$problems }
    }
    if (-not $PSCmdlet.ShouldProcess('RDP-Tcp listener', "Bind certificate '$($certificate.Subject)' ($Thumbprint), replacing $previous")) {
        return [pscustomobject]@{ Result = 'WhatIf'; Previous = $previous; Current = $previous; Subject = $certificate.Subject; Warnings = [string[]]$problems }
    }
    Set-CimInstance -InputObject $listener -Property @{ SSLCertificateSHA1Hash = $Thumbprint } -ErrorAction Stop
    [pscustomobject]@{ Result = 'Bound'; Previous = $previous; Current = $Thumbprint; Subject = $certificate.Subject; Warnings = [string[]]$problems }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        $normalized = ConvertTo-NormalizedThumbprint -Value $Thumbprint
        if (-not $normalized) { throw "'$Thumbprint' is not a 40-character hexadecimal thumbprint." }
        Set-RdpCertificateBinding -Thumbprint $normalized -Force:$Force
    }
    catch {
        Write-Error -Message "Unable to bind the RDP certificate: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
}
