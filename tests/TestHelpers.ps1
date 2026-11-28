# Shared helpers for the Pester tests.

function Add-CommandStub {
    <#
    .SYNOPSIS
        Creates a stub function for a Windows-only cmdlet when the cmdlet is not available, so that
        Pester can mock it on any platform. Real cmdlets are left untouched; a stub created by an
        earlier test file is replaced so each file gets the parameters it needs.
    .PARAMETER Name
        Command name.
    .PARAMETER Definition
        Script block with the parameters the scripts under test pass to the command.
    .EXAMPLE
        Add-CommandStub -Name Get-Service -Definition { param([string]$Name) $null = $Name }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Definition
    )

    $existing = Get-Command -Name $Name -ErrorAction SilentlyContinue
    if (-not $existing -or $existing.CommandType -eq 'Function') {
        $null = New-Item -Path "Function:\global:$Name" -Value $Definition -Force
    }
}
