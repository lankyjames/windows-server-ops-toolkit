# Contributing

Thanks for considering a contribution.

## Ground rules

- One script per task, in `scripts/<area>/Verb-Noun.ps1`, using approved PowerShell verbs.
- Comment-based help (SYNOPSIS, DESCRIPTION, PARAMETER, EXAMPLE, NOTES) for every script and function.
- `Set-StrictMode -Version Latest`; parameters instead of hard-coded names, addresses or paths.
- Anything that changes state uses `[CmdletBinding(SupportsShouldProcess)]` and `$PSCmdlet.ShouldProcess()`.
  Disruptive changes (network, encryption, edition, restarts) use `ConfirmImpact = 'High'`.
- Keep the logic in functions so tests can dot-source the script; guard the entry point with
  `if ($MyInvocation.InvocationName -ne '.') { ... }`.
- No credentials, real host names, domains, IP addresses (use 192.0.2.0/24, 198.51.100.0/24,
  203.0.113.0/24, 2001:db8::/32) or customer data in code, tests, examples or issues.
- Shell scripts: shellcheck clean and formatted with `shfmt -i 2 -ci`.

## Tests

Add or update Pester tests in `tests/` for the logic you change. Windows-only cmdlets are
stubbed (see `tests/TestHelpers.ps1`) and mocked. Run locally:

```powershell
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

```sh
shellcheck -x scripts/vmware/*.sh tests/esxi/run.sh tests/esxi/mocks/*
bash tests/esxi/run.sh
```

## Pull requests

Describe the problem, the change and how you tested it. Mention whether you ran the script
against real systems (and which versions) or only against the tests.
