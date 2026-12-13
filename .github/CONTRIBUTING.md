# Contributing

Thanks for helping. Bug reports with a redacted hardware profile are as valuable as code: they are
how the dashboard learns about hardware the maintainers don't own.

## Reporting hardware that doesn't work

Use the **Hardware compatibility** issue template. It asks for:

- `.\scripts\Get-HardwareProfile.ps1 -Redact -OutFile .\profile-redacted.json` (replaces drive serial numbers and the computer name),
- the panels that are empty or wrong,
- HWiNFO, Windows and GPU driver versions.

Never attach the installed `telegraf.conf`, tokens, passwords, or screenshots showing them.

## Development setup

- Windows 10/11 with Windows PowerShell 5.1 (the supported runtime), Git.
- Pester 5.5+ and PSScriptAnalyzer: `Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -SkipPublisherCheck; Install-Module PSScriptAnalyzer -Scope CurrentUser`.
- Optional, for the Telegraf-backed tests: a `telegraf.exe` (`$env:WTF_TELEGRAF = 'C:\path\telegraf.exe'`).

```powershell
.\tests\Invoke-Tests.ps1 -Analyze      # unit tests + lint
.\tests\Invoke-Integration.ps1         # InfluxDB 1/2/3 + Grafana integration tests (downloads pinned servers)
```

More in [docs/development.md](../docs/development.md).

## Changes

- Keep PRs focused; describe what changed, why, and how you tested it (the PR template asks).
- New behaviour needs tests. Telemetry logic (classifiers, queries) needs a synthetic scenario or fixture; no real serial numbers, host names or credentials in fixtures.
- Dashboard changes go into `scripts/New-Dashboard.ps1` (not the JSON) and must keep every query valid: CI checks the generated dashboard.
- Installer changes must keep `-WhatIf` side-effect free and never touch services, files or tasks the manifest doesn't record.
- Dependency updates: see [updating a dependency](../docs/development.md#updating-a-dependency).
- Update `docs/` and [docs/roadmap.md](../docs/roadmap.md) in the same PR.
- A change users can see (a feature, default, parameter, menu name, requirement or compatibility claim) also updates [`website/content.json`](../website/content.json), the facts the project website shows, in the same PR: the **Website content** check fails when a claim no longer matches the docs or code. Internal fixes need no content change. See [website content](../docs/website-content.md).

`master` only changes through pull requests with green CI (squash-merged). To release your change, bump `src/VERSION` in the PR ([semver](https://semver.org): PATCH for fixes, MINOR for features, MAJOR when existing setups need action); the merge then publishes that version. Without a bump the change ships with the next release. Details: [branches, pull requests and versions](../docs/development.md#branches-pull-requests-and-versions).

## Code style

- Must run on Windows PowerShell 5.1: no `??`, `?.`, ternaries, `&&`/`||`, or `-AsHashtable`.
- `Set-StrictMode`-friendly, `$ErrorActionPreference = 'Stop'` in scripts, approved verbs for exported functions.
- Files are UTF-8; keep source ASCII where practical (5.1 reads BOM-less UTF-8 as ANSI).
- Messages tell the user what happened and what to do next.
