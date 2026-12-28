---
name: wtfa-engineering
description: Use for any code change in the wintelefluxana (WTFA) repository: where things live, the 1.x/2.0 boundary, runtime and compatibility rules, branch and release workflow, and which checks to run before a pull request.
---

# wintelefluxana engineering

Read `AGENTS.md`, `.github/CONTRIBUTING.md` and `docs/development.md` first; this skill only points at what is easy to miss.

## Layout and boundaries
- `src/install.ps1`, `src/uninstall.ps1`, `src/scripts/*.ps1|psm1`: the shipping 1.x product (installer, Telegraf config generation, dashboards, tray, benchmarks). Windows PowerShell 5.1 is the supported runtime: no `??`, `?.`, ternaries, `&&`/`||`, `-AsHashtable`. Non-ASCII source files need a BOM in 5.1; new C# files are ASCII only (use `\u` escapes).
- `src/app/` (.NET 10, `Wtf.slnx`): the 2.0 app. `Wtf.Core` is platform-neutral logic (canonical model, mappers, line protocol, collector loop, HWiNFO parser, transition map); `Wtf.Collector` hosts LHM and Windows-only I/O (shared memory, CPUID) and is run by Telegraf as an `execd` input; `Wtf.Tray`, `Wtf.Wizard` are WinForms. Keep provider mapping, canonical telemetry, collection, storage format and visualization separate: mappers never write line protocol, the loop never knows sensor names.
- Telegraf, InfluxDB (1/2/3) and Grafana are the data plane, pinned in `src/dependencies.json` by URL and SHA-256.
- The SYSTEM service (Telegraf) runs everything under the install folder: any file it executes or reads must be administrators-only (`Find-ServiceTrustProblem`, `Protect-Service*` in `Wtf.Common.psm1`).

## Workflow
- 2.0 work: feature/fix branches merged into `2.0-beta`, never `master`. Merging and releasing need the owner's approval.
- `src/VERSION` changes release on merge; docs-only and `website/`-only changes do not.
- Before a PR: `dotnet test src\app\Wtf.slnx -c Release` (warnings are errors, xUnit analyzers on), `.\tests\Invoke-Tests.ps1 -Analyze` (Pester 5 + PSScriptAnalyzer; set `$env:WTF_TELEGRAF` for the Telegraf-backed tests), the secret scan from the owner's notes, and the website content check when docs or `website/content.json` change.
- `tests/Invoke-Integration.ps1` runs real InfluxDB 1/2/3 and Grafana (safe locally with `$env:WTF_DOWNLOAD_CACHE`). `tests/Invoke-Lifecycle.ps1` installs a real service: CI or a throw-away VM only, never the owner's workstation.
- Release allowlist: `tools/Build-Release.ps1` `$allow` must cover every tracked file under `src`, `docs`, `examples`, `deploy` (except `src/app`).
- Generated files kept in step by tests: `docs/sensor-mapping.md` tables, `examples/transition-map.json` (`WTF_UPDATE_TRANSITION_MAP=1`), `examples/dashboard.json`.

## Commits and PRs
- Say what is fixed or added. Never commit host names, serials, tokens or the owner's details; fixtures are sanitized.
