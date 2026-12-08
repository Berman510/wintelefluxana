# Roadmap implementation status

Tracks the production-readiness roadmap (`wintelefluxana_roadmap.txt`, 2026-12-07) section by section.
Legend: **done** (implemented and tested), **partial** (implemented, not fully validated, or a reduced scope;
see the note), **todo** (not started), **blocked** (needs something this environment does not have; see the note).

Last updated: 2026-12-08 (Phase 1 committed; Phase 2 in progress)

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
| Privilege model review + docs | todo | |
| Centralised dependency metadata (`dependencies.json`), fail-closed verification | done | SHA-256 for every download, Authenticode for signed ones; `-AllowUnpinnedTelegraf` is explicit |
| Dependency update process doc | todo | |

## 3. Collector health

| Item | Status | Notes |
|---|---|---|
| `inputs.internal` (agent/write/gather), field names verified on 1.40.4 | done | |
| Buffer sizing from sensor count + disk-buffer option | done | `-BufferLimit`, `-OutageMinutes`, `-DiskBuffer`, `-HwinfoInterval` |
| Dashboard health row (fresh / stale / missing, last seen, coverage, drops, buffer fill, gaps, uptime) | done | queries validated against a real InfluxDB 1.13; reads "not collected" on PCs whose collector predates `inputs.internal` |
| Durability documentation | todo | |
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
| 7 Optional Grafana alert provisioning | todo | |
| 8 Benchmark sessions + comparison dashboard + exports | todo | dashboard already shows `wtf_benchmark` annotations |
| 9 Config change tracking + Add-Annotation | todo | dashboard already shows `wtf_annotation` table + markers |
| 10 Incident reports, evidence vs inference, redaction, bundle | todo | |

## 11-12. Tests, CI, releases

| Item | Status | Notes |
|---|---|---|
| Pester suite + fixtures | partial | `tests/Invoke-Tests.ps1`; 54 passing (PCIe classifier, TOML through Telegraf, safe paths, manifest, profiles, redaction, determinism). Dashboard structure and generation tests todo |
| PSScriptAnalyzer | done | `PSScriptAnalyzerSettings.psd1` (exclusions explained); 0 errors, 2 known false-positive warnings |
| JSON/TOML/YAML validation | todo | |
| Integration tests (InfluxDB 1/2/3, Grafana) | todo | |
| GitHub Actions CI | todo | |
| Automatic releases (CalVer, ZIP, checksums, SBOM, notes, smoke test) | todo | |

## 13-15. Deployment, performance, docs

| Item | Status | Notes |
|---|---|---|
| Docker Compose examples | todo | image tags already pinned in `dependencies.json` |
| Performance measurement procedure | todo | |
| README restructure, release download instructions, architecture diagram | todo | |
| CONTRIBUTING / SECURITY / templates | todo | |
| Screenshots | todo | need the user's Grafana; list of needed shots will go here |
