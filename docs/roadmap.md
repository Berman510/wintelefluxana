# Roadmap

The working plan for wintelefluxana: what is next, what is done, and ideas for later. Work from
**Next up** top to bottom; when something lands, update its row below and move it out of Next up.
New ideas go to [Future ideas](#future-ideas) with a one-line reason.

It started from the production-readiness review of 2026-12-07 (sections 1-18 below follow that
review's numbering). Legend: **done** (implemented and tested), **partial** (implemented, not fully
validated, or reduced scope; see the note), **todo**, **blocked** (needs something not available,
see the note).

Last updated: 2026-12-08

## Next up

1. Watch the first CI run on GitHub and fix what only shows up on a clean runner (lifecycle job: real service install/rollback/uninstall has only run in CI).
2. Confirm the first automatic release (tag, ZIP, checksum, SBOM, notes) and the README download steps against it.
3. Test the alert provisioning *file* path (copy into `provisioning/alerting`): only the API path is exercised by the integration test.
4. Screenshots from a running Grafana (needs the maintainer, see [screenshots](screenshots.md)).
5. Performance measurement on real hardware with the current defaults ([procedure](performance.md)).
6. Try a benchmark session with a real PresentMon capture (`-PresentMonPath`); only the sampled path and synthetic CSVs are tested so far.
7. Dashboard structure tests beyond ids/layout/time bounds (for example every panel description present, units set).

## Future ideas

| Idea | Why |
|---|---|
| Run Telegraf as a virtual service account instead of LocalSystem | Least privilege; needs testing that HWiNFO shared memory and counters stay readable. |
| Verify the WireView panels with a real device | Reading names are from documentation, not observed. |
| Test on AMD and Intel GPUs and an Intel CPU | Patterns follow HWiNFO naming, never seen live. |
| Locale-independent Windows counters (`UseWildcardsExpansion`/counter IDs) | Non-English Windows shows empty Windows-counter panels. |
| Detect hardware/HWiNFO changes automatically and offer `-Upgrade` | Profiles go stale after a GPU swap or HWiNFO update. |
| Sign the release ZIP / scripts (Authenticode) | Lets users verify origin, not only integrity. |
| winget / Scoop package | Easier installs and updates. |
| PowerShell 7 test leg in CI | Scripts mostly work on 7; not tested there. |
| Flux / SQL variants of the dashboard | InfluxQL works everywhere today, but 3.x is SQL-first. |
| Home Assistant sensors/alerts from the same data | Many users already run HA next to InfluxDB. |
| Synthetic demo dataset for screenshots and docs | Screenshots without exposing a real PC's data. |

## Findings from inspecting the repo (before changes)

- Passwords/tokens containing `$` were silently corrupted: Telegraf expands `$VAR`/`${VAR}` and turns `$$` into `$`.
  Verified with Telegraf 1.40.4. Fixed: `ConvertTo-TomlString` escapes `$` as `$$` (tested through Telegraf).
- The HWiNFO plugin sends every reading **every second** (`-poll_interval`, default 1s), independent of
  `[agent] interval`. The user's PC: ~410-440 metrics/s, ~24k points/min. The old fixed `metric_buffer_limit = 10000`
  covered only ~25 s of InfluxDB/network outage.
- `-GenerateOnly` performed a test write; the install stopped the service and replaced files before validating
  the new config; the uninstaller deleted `-InstallDir` without path checks; `ProgramData\wintelefluxana` was
  created with the default (user-writable) ACL; `-ConfigOnly` wrote the Grafana admin password world-readable.
- `Test-SafeRemovalPath` initially accepted the drive-relative path `C:` (it resolves to the current directory);
  caught by the new unit tests and fixed.
- Prompts for missing credentials hung forever when there was no console (scheduled/remote runs); they now
  fail with exit code 2 and name the flag to pass.
- `uninstall.ps1 -WhatIf` failed (`Import-Module -WhatIf:$false` is not a valid parameter); fixed.
- Some old rows in a real database have no `sensorName` tag; `Get-ProfileFromInflux.ps1` now skips them.
- nvidia-smi in Telegraf 1.40.4 does not report `pcie_link_gen_max`, so the PCIe classifier uses the highest
  link speed it has observed as its reference instead.

## 1. Installation lifecycle and service isolation

| Item | Status | Notes |
|---|---|---|
| 1.1 Namespaced service/paths (`wintelefluxana-telegraf`, `Program Files\wintelefluxana\telegraf`, `ProgramData\wintelefluxana\telegraf`) | done | `-ServiceName`, `-InstallDir`, `-DataDir` override |
| 1.1 Never take over an unrelated Telegraf | done | ownership = config header written by the generator; foreign `telegraf` service left alone (verified on a real PC with its own Telegraf: uninstall leaves it, install refuses migration with exit 6) |
| 1.1 Legacy migration | partial | `-MigrateLegacy` (+ `-Force` for a hand-made setup); plan verified with `-WhatIf`; real migration not run here (needs elevation) |
| 1.2 Versioned install manifest (no secrets) | done | refuses credential fields; newer schema refused; unit tested |
| 1.2 Safe-path validation before recursive delete | done | unit tested (roots, system/profile dirs and parents, UNC, wildcards, drive-relative, `-Under`) |
| 1.3 Transactional install + rollback | partial | staging, validation with `telegraf --test`, backup, rollback of files/service/legacy service implemented; not exercised end-to-end (needs elevation) |
| 1.3 Local stack rollback | partial | previous InfluxDB/Grafana folders kept until the new ones answer; `-ConfigOnly` path tested |
| 1.4 Modes | partial | install / `-Upgrade` / `-Repair` / `-GenerateOnly` (offline with `-InfluxVersion`) / `-WhatIf` / `-Validate` / uninstall (`-RemoveData`, `-KeepFiles`, `-WhatIf`). Tested: GenerateOnly, WhatIf, error exits 2/6, uninstall WhatIf |
| Exit codes | done | 0 verified, 10 installed-unverified, 2 params/preflight, 3 InfluxDB, 4 rolled back, 5 rollback incomplete, 6 conflict, 1 other |

## Added during implementation (user requests)

| Item | Status | Notes |
|---|---|---|
| Interactive console UI (TUI) for install.ps1 / uninstall.ps1 / setup-influxdb.ps1; flags pre-populate the selections | done | `scripts/Wtf.Tui.psm1` (arrow keys / Space / number keys / Esc; numbered fallback for ISE and hosts without cursor control). Starts with `-Interactive`, or automatically when the required flags are missing and someone is at the console; `-NonInteractive` (install) / redirected input never prompts. Key handling and the install wizard are unit-tested through the fallback; the arrow-key rendering itself still needs a manual check in a real console |

## 2. Security hardening

| Item | Status | Notes |
|---|---|---|
| ACL applied before writing secrets (config, backups, staging, grafana.ini) | done | ACL set at file/folder creation (`Write-RestrictedFile`, `New-RestrictedDirectory`); install dir ACL checked before use |
| ZeroFreeBSTR after SecureString conversion | done | `ConvertFrom-SecureStringPlain` used by all scripts touched so far |
| TOML/Telegraf escaping of secrets + tests | done | round-trip tests + tests through the real Telegraf parser |
| Secrets never in error messages / manifest / generated files | done | installer scrubs messages; generated config only has `${INFLUX_PASSWORD}`/`${INFLUX_TOKEN}` placeholders |
| HTTPS / private CA / warn on plaintext HTTP | done | `-CaCertificate` -> `tls_ca`; warning on http to a non-local host; TLS validation never disabled |
| Credentials in URLs rejected | done | `Protect-Url` (tested) |
| Privilege model review + docs | done | [security](security.md) |
| Centralised dependency metadata (`dependencies.json`), fail-closed verification | done | SHA-256 for every download, Authenticode for signed ones; `-AllowUnpinnedTelegraf` is explicit |
| Dependency update process doc | done | [development](development.md#updating-a-dependency) |

## 3. Collector health

| Item | Status | Notes |
|---|---|---|
| `inputs.internal` (agent/write/gather), field names verified on 1.40.4 | done | |
| Buffer sizing from sensor count + disk-buffer option | done | `-BufferLimit`, `-OutageMinutes`, `-DiskBuffer`, `-HwinfoInterval` |
| Dashboard health row (fresh / stale / missing, last seen, coverage, drops, buffer fill, gaps, uptime) | done | queries validated against a real InfluxDB 1.13; reads "not collected" on PCs whose collector predates `inputs.internal` |
| Durability documentation | done | [operations](operations.md) |
| Install verification: verified vs unverified, optional read credential, timeout | partial | implemented; not run end-to-end here |

## 4. Hardware discovery and dashboards

| Item | Status | Notes |
|---|---|---|
| Profile schema v1 + validation + migration | done | v0 -> v1 tested on a real legacy profile (sanitised fixture) |
| Shared-memory reader hardening | done | whole mapping copied once; signature/size/count/offset checks; stale data refused (`-MaxAgeSeconds`) |
| PresentMon states + `-PresentMon` override | done | active / inactive / unavailable; `-PresentMon` on install and dashboard |
| Multi-GPU (GPU variable, nvidia-smi index mapping) | done | `$gpu` variable, `${gpu:regex}` filters, nvidia-smi grouped by index; PCIe health tagged per GPU |
| Hardware limit lines (power limit, slowdown temperature, total VRAM) | done | from nvidia-smi |
| Multi-host merging / auto-discovery | done | `Get-ProfileFromInflux.ps1 -AllHosts` builds a schema-v1 profile per host (same builder as local discovery); tested on two real hosts |
| Profile redaction for sharing (`-Redact`) | done | drive serials and computer names |
| Dashboard maintainability | done | `scripts/DashboardKit.psm1` (panel builders, layout, duplicate-id check) |

## 5. PCIe classification

| Item | Status | Notes |
|---|---|---|
| Timestamp-aware, per-GPU, conservative categories | done | under load / link transition / low load / unclassified; counter resets and out-of-order points handled |
| Synthetic tests through real Telegraf | done | 11 scenarios in `tests/fixtures/pcie` |

## 6-10. Queries, alerting, benchmarks, change tracking, incidents

| Item | Status | Notes |
|---|---|---|
| 6 Query correctness review | partial | sampled lows labelled; every query run against a real InfluxDB for two hosts (0 errors); fill(0) only on the gap panel |
| 6.4 WireView wording/safety disclaimers | done | |
| 7 Optional Grafana alert provisioning | done | `scripts/New-GrafanaAlerts.ps1` (9 rules, per-host, no-data = OK; API push or provisioning file); every rule query run on InfluxDB 1/2/3; pushed to Grafana 13.3.2 and evaluated without errors; a planted GPU driver event fires its alert; [docs](alerting.md). File path not exercised yet |
| 8 Benchmark sessions + comparison dashboard + exports | partial | `Start-/Stop-/Get-/Compare-Benchmark.ps1`, `scripts/Benchmark.psm1`; exact statistics from a PresentMon CSV (unit-tested with synthetic captures), sampled values from HWiNFO; telemetry summary queried from a real InfluxDB; config snapshot per session; exports csv/json/md; "Benchmark sessions" table on the dashboard. Not yet run with a real PresentMon capture |
| 9 Config change tracking + Add-Annotation | done | `Watch-ConfigChanges.ps1` runs as a Telegraf `inputs.exec` every 10 min (verified through Telegraf 1.40.4); `Add-Annotation.ps1`; snapshot comparison and line protocol unit-tested; [docs](annotations.md) |
| 10 Incident reports, evidence vs inference, redaction, bundle | done | `Get-IncidentReport.ps1` + rules in `scripts/Incident.psm1` (unit-tested); run against a real InfluxDB with `-Redact -Bundle`; [docs](incidents.md) |

## 11-12. Tests, CI, releases

| Item | Status | Notes |
|---|---|---|
| Pester suite + fixtures | partial | `tests/Invoke-Tests.ps1`; 130 passing (PCIe classifier, TOML and line protocol through Telegraf, safe paths, manifest, profiles, redaction, TUI, snapshots, frame-time statistics, incident rules, doc links and anchors, JSON, dependency pins, generated dashboard structure) |
| PSScriptAnalyzer | done | `PSScriptAnalyzerSettings.psd1` (exclusions explained); 0 errors, 2 known false-positive warnings |
| JSON/TOML/YAML validation | done | every JSON parsed in `tests/Repo.Tests.ps1`; TOML through Telegraf; YAML (`yq`) and compose (`docker compose config`) in CI |
| Integration tests (InfluxDB 1/2/3, Grafana) | done | `tests/Invoke-Integration.ps1`: 110 dashboard queries with 0 errors on 1.13/2.10/3.12 and through Grafana, incident report, benchmark telemetry, annotations, alerts (29 steps) |
| GitHub Actions CI | partial | `.github/workflows/ci.yml`: unit+lint, integration, install lifecycle (`tests/Invoke-Lifecycle.ps1`), package smoke test, compose validation and a live 1.x stack; actions pinned by SHA, read-only permissions. Not yet seen running |
| Automatic releases (CalVer, ZIP, checksums, SBOM, notes, smoke test) | partial | `.github/workflows/release.yml` + `tools/Build-Release.ps1` (allowlist, VERSION, sha256, CycloneDX SBOM, notes); local build + smoke test pass; first real release pending |

## 13-15. Deployment, performance, docs

| Item | Status | Notes |
|---|---|---|
| Docker Compose examples | partial | `deploy/influxdb1`, `2`, `3` with provisioned datasource; images checked against `dependencies.json` by a test; validated and started in CI (not runnable here: no Docker) |
| Performance measurement procedure | done | [performance](performance.md); the measurement itself is in Next up |
| README restructure, release download instructions, architecture diagram | done | README is an overview; details in `docs/` |
| CONTRIBUTING / SECURITY / templates | done | issue forms: bug, hardware compatibility, feature |
| Screenshots | blocked | need the maintainer's Grafana; list in [screenshots](screenshots.md) |
