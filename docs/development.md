# Development

Everything is Windows PowerShell 5.1 (the version built into Windows), with no external modules
at runtime. Run every script from a clone; nothing needs building except a release.

## Layout

| Path | What |
|---|---|
| `install.ps1`, `uninstall.ps1`, `setup-influxdb.ps1`, `import-dashboard.ps1` | Entry points users run |
| `scripts/*.psm1` | Shared modules: `Wtf.Common` (secrets, safe paths, manifest, downloads), `Influx`, `HardwareProfile`, `HWiNFO`, `DashboardKit`, `Wtf.Tui`, `ConfigSnapshot`, `Benchmark`, `Incident` |
| `scripts/*.ps1` | Generators (`New-TelegrafConfig`, `New-Dashboard`, `New-GrafanaAlerts`) and tools (benchmarks, annotations, incident reports, profiles) |
| `scripts/pcie_health.star` | Starlark processor run inside Telegraf |
| `dependencies.json` | Every pinned third-party download and container image |
| `tests/` | Pester tests, fixtures, integration and lifecycle runners |
| `tools/Build-Release.ps1` | Release packaging |
| `deploy/` | Docker Compose examples for the server side |
| `examples/` | Generated from `examples/hardware-profile.json`, kept in git so changes show up in diffs |

## Tests

| Command | What | Needs |
|---|---|---|
| `.\tests\Invoke-Tests.ps1 -Analyze` | Unit tests (Pester 5) and PSScriptAnalyzer | Pester 5.5+, PSScriptAnalyzer; `telegraf.exe` for the Telegraf-backed tests (`$env:WTF_TELEGRAF`) |
| `.\tests\Invoke-Integration.ps1` | Temporary InfluxDB 1.x/2.x/3.x and Grafana: every dashboard query and alert rule, the scripts that read InfluxDB, alert evaluation | Internet for the pinned downloads, or `$env:WTF_DOWNLOAD_CACHE` |
| `.\tests\Invoke-Lifecycle.ps1` | Real install, rollback, upgrade and uninstall of the service | An elevated, throw-away machine; runs in CI |

Install the test tools once:

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser -SkipPublisherCheck
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser
```

The unit tests need no admin rights and no network. The Telegraf-backed tests run Telegraf's
own parser (`telegraf --test`) on generated configs and on the PCIe classifier, so escaping and
Starlark behave as in production.

Test data is synthetic or sanitised: `tests/fixtures/profiles` holds real hardware profiles with
serials and names removed, and `tests/Fixtures.psm1` generates telemetry from a profile. Never
commit real host names, serials, IP addresses or credentials. Issue templates ask users for
`-Redact` output for the same reason.

After changing a generator, regenerate the examples and review the diff:

```powershell
.\scripts\New-TelegrafConfig.ps1 -ProfilePath examples\hardware-profile.json -OutFile examples\telegraf.conf -InfluxUrl http://192.168.1.50:8086 -InfluxVersion 1 -Database pcmetrics -Username telegraf
.\scripts\New-Dashboard.ps1 -ProfilePath examples\hardware-profile.json -OutFile examples\dashboard.json -WireView
```

## CI

`.github/workflows/ci.yml` runs on every push and pull request:

- **test**: unit tests and lint on `windows-latest` (Windows PowerShell 5.1), with the pinned
  Telegraf downloaded and verified like the installer does.
- **integration**: `tests/Invoke-Integration.ps1`. Downloads are cached by the hash of
  `dependencies.json`.
- **lifecycle**: `tests/Invoke-Lifecycle.ps1` on the runner.
- **package**: `tools/Build-Release.ps1 -SmokeTest`. Checks the allowlist, runs the package from
  a clean extraction and generates offline.
- **deploy**: `docker compose config` for every example on `ubuntu-latest`, and an InfluxDB 1.x +
  Grafana stack started for real, with the provisioned datasource checked healthy.

Workflows have read-only permissions by default. Third-party actions are pinned to a commit SHA,
with the version in a comment. To update one, take the new tag's commit:
`git ls-remote --tags https://github.com/actions/checkout.git`.

## Releases

Every push to `master` that passes CI is released automatically by
`.github/workflows/release.yml`:

1. The version is CalVer `YYYY.MM.DD.N` (UTC date; N counts that day's releases from 1),
   tagged `vYYYY.MM.DD.N`.
2. `tools/Build-Release.ps1` builds:
   - `wintelefluxana-<version>.zip`, from an allowlist, with a `VERSION` file;
   - `.zip.sha256`;
   - a CycloneDX SBOM of the pinned downloads and images (`.sbom.cdx.json`);
   - release notes from the commits since the previous tag.
3. The smoke test runs on the built ZIP before anything is published.
4. A GitHub release is created with those files.

To build the same package locally, without publishing:

```powershell
.\tools\Build-Release.ps1 -SmokeTest            # output\release\wintelefluxana-YYYY.MM.DD.0.zip
```

A new file under `scripts/`, `docs/`, `examples/` or `deploy/` fails the build until it is added
to the allowlist in `tools/Build-Release.ps1`. This is deliberate: nothing ships by accident.

## Updating a dependency

All third-party downloads are in `dependencies.json`. The installer refuses anything whose
SHA-256 (and, for Telegraf, Authenticode publisher) does not match.

1. Download the new version from the official URL and compute its hash:
   `(Get-FileHash .\telegraf-1.41.0_windows_amd64.zip -Algorithm SHA256).Hash`
2. Check it against the vendor's published checksum. For example, InfluxData publishes a `.sha256`
   next to each download, and GitHub releases list a digest for each asset.
3. Update `version`, `url` and `sha256`. For container images, update `containerImages` and the
   `image:` lines in `deploy/` (a test checks they match).
4. Read the upstream changelog for breaking changes: Telegraf plugin options, InfluxQL
   behaviour, Grafana dashboard schema.
5. Run the unit tests (with the new `telegraf.exe` as `$env:WTF_TELEGRAF`) and
   `tests/Invoke-Integration.ps1`.
6. Note the update in the commit message; it appears in the release notes and the SBOM.

The HWiNFO plugin is not code-signed upstream, so its pinned SHA-256 is the only check. Review
its source changes before bumping it.

## Style

- PowerShell 5.1 compatible: no `??`, `?.`, ternaries or `&&`. Files containing non-ASCII text
  need a BOM or must be read with `-Encoding UTF8`.
- Secrets stay `SecureString` until the moment they are used. Convert them with
  `ConvertFrom-SecureStringPlain`, and never put them in errors, logs, the manifest or generated
  files.
- Any path deleted recursively goes through `Test-SafeRemovalPath`.
- User-facing text says what was measured, and never claims a cause the data cannot prove.
- Update `docs/` in the same change as the behaviour. Update [the roadmap](roadmap.md) when an
  item lands.
