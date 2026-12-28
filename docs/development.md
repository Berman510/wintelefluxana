# Development

The installer and scripts are Windows PowerShell 5.1 (the version built into Windows), with no
external modules at runtime. Run every script from a clone (`src\install.ps1`, `src\scripts\...`).
The 2.0 app (`src/app/`) is the exception: C# on .NET 10, built with `dotnet build src\app\Wtf.slnx`
(needs the .NET 10 SDK) — it does not ship yet, the scripts remain the shipping mechanism until the
app replaces them piece by piece (the [2.0 plan](roadmap.md#20-plan)). Its NuGet packages are pinned
in each project's `packages.lock.json` (CI restores with `--locked-mode`): after changing a package,
run `dotnet restore src\app\Wtf.slnx` and commit the lock files. Compiler warnings are errors
(`src/app/Directory.Build.props`). CI's **App build and tests (.NET)** job builds and tests it.

## Layout

The repository root holds only `README.md`, `LICENSE`, `.gitignore` and folders. Everything that
ships is in `src/`, which becomes the top of the release ZIP: users still find `install.ps1` at
the top and `scripts\` next to it, so user-facing docs use those package paths.

| Path | What |
|---|---|
| `src/install.ps1`, `uninstall.ps1`, `setup-influxdb.ps1`, `import-dashboard.ps1` | Entry points users run |
| `src/scripts/*.psm1` | Shared modules: `Wtf.Common` (secrets, safe paths, manifest, downloads), `Influx`, `HardwareProfile` (the 1.x profile), `SensorProfile` (the 2.0 one), `HWiNFO`, `DashboardKit`, `SharedPanels` (the panels that do not depend on the sensor source), `SensorQuery` (queries on the 2.0 measurement), `Wtf.Tui`, `ConfigSnapshot`, `Benchmark`, `Incident` |
| `src/scripts/*.ps1` | Generators (`New-TelegrafConfig`, `New-Dashboard`, `New-SensorDashboard` for a 2.0 profile, `New-GrafanaAlerts`) and tools (benchmarks, annotations, incident reports, profiles) |
| `src/scripts/ReadingSchema.ps1` | The components, units and tag checks a 2.0 reading must pass, dot-sourced by `DashboardKit` and `SensorProfile` |
| `src/scripts/pcie_health.star` | Starlark processor run inside Telegraf |
| `src/dependencies.json` | Every pinned third-party download and container image |
| `src/VERSION` | The version; bumping it in a PR releases it on merge |
| `src/get.ps1` | The one-line installer (`irm` piped to `iex`). Published as a release asset with that release's version and ZIP hash written in; not in the ZIP |
| `src/app/` | The 2.0 compiled app: a .NET 10 solution (`Wtf.Core`, `Wtf.Collector`, `Wtf.Tray`, `Wtf.Wizard`), built with `dotnet build src\app\Wtf.slnx`, not yet shipped |
| `docs/` | Documentation (also in the release ZIP); `docs/images/` screenshots |
| `tests/` | Pester tests, fixtures, integration and lifecycle runners, `PSScriptAnalyzerSettings.psd1` |
| `tools/` | Release packaging and publishing; building the 2.0 collector (`Build-Collector.ps1`) and finishing a signed one (`Complete-SignedCollector.ps1`); `tools/traffic/`: the daily record of the repository's GitHub traffic ([its README](../tools/traffic/README.md)) |
| `deploy/` | Docker Compose examples for the server side |
| `examples/` | Generated from `examples/hardware-profile.json` (`sensor-profile-lhm.json` from the LHM reference scan, `sensor-dashboard-lhm.json` from that profile), kept in git so changes show up in diffs |
| `.github/` | Workflows, issue forms, `CONTRIBUTING.md`, `SECURITY.md`, `gitleaks.toml` |

## Tests

| Command | What | Needs |
|---|---|---|
| `.\tests\Invoke-Tests.ps1 -Analyze` | Unit tests (Pester 5) and PSScriptAnalyzer | Pester 5.5+, PSScriptAnalyzer; `telegraf.exe` for the Telegraf-backed tests (`$env:WTF_TELEGRAF`) |
| `dotnet test src\app\Wtf.slnx` | The 2.0 app's build and unit tests (xUnit) | The .NET 10 SDK (`src/app/global.json`) |
| `.\tests\Invoke-Integration.ps1` | Temporary InfluxDB 1.x/2.x/3.x and Grafana: every dashboard query and alert rule, the scripts that read InfluxDB, alert evaluation | Internet for the pinned downloads, or `$env:WTF_DOWNLOAD_CACHE` |
| `.\tests\Invoke-Lifecycle.ps1` | Real install, rollback, upgrade and uninstall of the service | An elevated, throw-away machine; runs in CI |
| `.\tests\Invoke-LocalStackTest.ps1` | Real download, start and rollback of the `-Local` InfluxDB and Grafana (own folders, ports 18086/13000, own task names) | An elevated machine; runs in CI. Here: `-AllowOnThisMachine` |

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
.\scripts\New-SensorDashboard.ps1 -ProfilePath examples\sensor-profile-lhm.json -OutFile examples\sensor-dashboard-lhm.json
```

`examples/sensor-profile-lhm.json` is the 2.0 hardware profile of the same machine. Its scan is
`tests/fixtures/scans/lhm-reference-scan.json`, kept in step with the collector by a .NET test
(`$env:WTF_UPDATE_SENSOR_SCAN = '1'` rewrites it); `tests/SensorProfile.Tests.ps1` keeps the example
in step with the scan (`$env:WTF_UPDATE_SENSOR_PROFILE = '1'` rewrites it). Review the diff.
`tests/SensorDashboard.Tests.ps1` checks that `examples/sensor-dashboard-lhm.json` is what the
generator makes from that profile.

## CI

`.github/workflows/ci.yml` runs on every push and pull request:

- **test**: unit tests and lint on `windows-latest` (Windows PowerShell 5.1), with the pinned
  Telegraf downloaded and verified like the installer does. Every PSScriptAnalyzer finding fails
  the job, warnings included; suppress a false positive where it occurs, with the reason
  (`[Diagnostics.CodeAnalysis.SuppressMessageAttribute]`).

A passing run's log has nothing to explain: no lint warnings, no retry noise, and the output of a
step that tests a failure on purpose is labelled `expected |`. Only the deliberate skips remain (a
test that cannot run elevated, an input Telegraf itself drops), and the run's summary lists them.
- **integration**: `tests/Invoke-Integration.ps1`. Downloads are cached by the hash of
  `dependencies.json`.
- **localstack**: `tests/Invoke-LocalStackTest.ps1`: the `-Local` InfluxDB and Grafana really started, checked and rolled back.
- **lifecycle**: `tests/Invoke-Lifecycle.ps1` on the runner.
- **package**: `tools/Build-Release.ps1 -SmokeTest`, which builds the
  same version and bytes the release will have. It checks the allowlist, runs the package from a
  clean extraction and generates offline, then runs the README quick start verbatim
  (`tests/Test-QuickStart.ps1`) against the built ZIP. The ZIP checksum is kept as the
  `release-checksum` artifact.
- **secrets**: Gitleaks (pinned version and SHA-256) over the whole git history, the extracted
  release package and the config generated from it, with `--redact` so no value is printed.
  Exceptions go in `.github/gitleaks.toml`, each scoped to one file with the reason. If it finds a real
  secret, treat it as exposed: rotate it. Removing it from the latest commit does not remove it
  from history or from anyone who already cloned.
- **deploy**: `docker compose config` for every example on `ubuntu-latest`, and an InfluxDB 1.x +
  Grafana stack started for real, with the provisioned datasource checked healthy.
- **traffic-tools**: the unit tests of `tools/traffic/traffic_stats.py` (synthetic data, no token).
  The collector itself runs from `.github/workflows/traffic-stats.yml`, daily and on the default
  branch only, and writes to the `traffic-stats` branch, never to `master`.

`.github/workflows/sign-collector.yml` is started by hand only ([signing the 2.0 collector](#signing-the-20-collector)).

Repository settings (Settings > Actions > General):

- the default `GITHUB_TOKEN` is read-only;
- Actions cannot approve pull requests;
- workflows from outside contributors' pull requests wait for maintainer approval;
- logs and artifacts are kept for 14 days.

Run history is public, as for any public repository. Logs must never contain real host names,
credentials or user data: tests use synthetic data and per-run random passwords.

CI runs for pull requests and for `master`; pushes to other branches alone start nothing (open a
PR, or use **Run workflow**). On a PR, a new push cancels the run still going for the older
commit, so only the newest commit is tested. Runs on `master` are never cancelled: each merge's
run decides its own release, and a later docs-only merge (long jobs skipped) cannot release a
version, so cancelling could lose the release of a VERSION bump.

Workflows have read-only permissions by default. Third-party actions are pinned to a commit SHA,
with the version in a comment. To update one, take the new tag's commit:
`git ls-remote --tags https://github.com/actions/checkout.git`.

## Releases

### Branches, pull requests and versions

`master` only changes through pull requests (branch protection: a PR, with every CI check green).
Work on a branch, push it, open a PR; CI runs on the PR and again on `master` after the merge.
Pull requests are squash-merged, so each PR is one commit on `master`.

2.0 work integrates on **`2.0-beta`**: feature branches and fixes for 2.0 open PRs against
`2.0-beta` rather than `master`, which stays the 1.x release channel until 2.0 ships. Merging to
`2.0-beta` never triggers a release — `release.yml` runs only for `master` and re-checks through
the API — and 2.0 work leaves `src/VERSION` alone until it is ready to release. Bring a 1.x release
into `2.0-beta` with a PR merged by a merge commit, not a squash; the **Version check** accepts
`master`'s released version there, and only there.

The version is the `src/VERSION` file ([semver](https://semver.org) `MAJOR.MINOR.PATCH`). A PR that
should be released bumps it: PATCH for fixes, MINOR for new features, MAJOR when existing setups
need action (renamed parameters, data, dashboard or config changes that break them). The
**Version check** job requires a changed VERSION to be semver and higher than `master`'s and than
every release. A PR that leaves VERSION alone (docs, tests, refactoring) merges without a release;
its changes ship with the next release.

Changes to Markdown files, screenshots in `docs/images`, `LICENSE` or the wiki workflow alone skip the long CI jobs (reported as
skipped, so the PR can still merge); the secret scan of the git history always runs.

A merge that bumps VERSION is released automatically by `.github/workflows/release.yml`, which
runs `tools/Publish-Release.ps1`:

1. **Trust.** One of two kinds of CI run, with every required job green, from
   `.github/workflows/ci.yml` of this repository (exactly that file). Required means every job of
   `ci.yml`: one list, `Get-ReleaseRequiredJob` in `tools/Release.psm1`, which a test compares with
   the workflow, so a new CI job cannot be left out by accident. A skipped or missing job fails it.
   - **Fast path (minutes after the merge):** on the push to `master`, a CI run of the merged pull
     request (never a fork's) that tested **exactly the merged file tree**. Pull request runs test
     GitHub's merge of the PR into `master`; a squash merge lands the same tree unless `master`
     moved in between. The CI package job records the tested tree (`tested-tree.txt` in its
     `release-checksum` artifact). Same tree means the same code, tests and workflows, so that run
     is as good as one on the merge commit. The run must be a successful `pull_request` run of the
     merged PR's final head commit (GitHub's record of the merged PR, not anything the PR says
     about itself), from this repository, of the latest attempt. Stale runs, other heads, forks,
     a moved `master` (different tree), missing artifacts and skipped jobs all fall back to the
     normal path. The rebuild on the merge commit must still equal that run's ZIP by hash.
   - **Normal path:** the `push` CI run on `master` at the commit being released. When no pull
     request run matches (`master` moved, or the PR ran before the tree was recorded), the fast
     path does nothing and this run releases about 30 minutes later.

   The job's `if` checks the trigger before any checked-out code runs; the script checks the run
   again through the API. Both paths go through the same steps below, so whichever comes second
   finds the identical release and changes nothing.
2. **Version.** From `VERSION`, tagged `v<VERSION>`. When that tag already exists on an older
   commit, the merge did not bump VERSION and nothing is released (before any other check). A
   retry computes the same version, so it finishes the release instead of making another.
3. **Build.** `tools/Build-Release.ps1` is deterministic. The installation payload (both ZIPs,
   their `.sha256` files and `get.ps1`) depends only on the file tree and the version: fixed entry
   order and one fixed entry time, nothing from the commit. So a pull request's test merge and its
   squash merge (same tree, different commit id and time) build byte-identical ZIPs, which is what
   lets the fast path check its rebuild against the ZIP CI tested; a test builds two such commits
   and compares. The commit itself (id and time) goes only into the SBOM and the release notes, which
   describe the published commit, and the attestation records it; these are deterministic per
   commit, so retrying a release rebuilds them identically. It produces:
   - `wintelefluxana-<version>.zip` with a `VERSION` file, extracting to a `wintelefluxana` folder;
   - `wintelefluxana.zip`, the same bytes under a stable name, for
     `https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip`;
   - a `.sha256` file for each;
   - a CycloneDX SBOM of the pinned downloads and images (`.sbom.cdx.json`);
   - release notes from the commits since the newest released ancestor.
4. **Provenance.** The rebuilt ZIP's hash must equal the one the CI package job built and tested
   (`release-checksum` artifact). Otherwise nothing is published.
5. **Publish.** A draft release is created and every asset uploaded, downloaded back and compared
   by hash. Only then is it published, which creates the tag at the commit.
6. **Latest.** Set explicitly by git ancestry: a release becomes "latest" unless a newer commit
   is already released. A CI run that finishes late for an older commit never becomes latest.
7. **Check.** When the release is latest, the README quick start runs against the real download
   URL.

Release runs queue (`queue: max`, up to 100 pending) instead of replacing each other.

### Recovering a failed release

Everything is safe to repeat: re-run the failed **Release** run, or start it by hand for a CI run:

```powershell
gh workflow run Release -f ci_run_id=<CI run id>
```

The script picks up where the last attempt stopped:

| Found | Action |
|---|---|
| no release | create the draft, upload, verify, publish |
| a draft (interrupted attempt) | upload the missing or different assets, verify, publish |
| published, assets missing | upload only the missing ones |
| published, identical | nothing (latest is re-applied) |
| published with different bytes, extra assets, or tag on another commit | **stop**, change nothing |

The provenance attestation runs after every one of these except "stop", so a run that failed while
attesting is also fixed by re-running it (an extra attestation for the same bytes is harmless).
Check with `gh attestation verify <file> --repo Berman510/wintelefluxana`.

A "stop" means a release does not match its commit. Investigate before deleting anything. Never
replace the assets of a published release. If a release is really wrong, delete it and its tag
and re-run: the same version is rebuilt.

`.\tools\Publish-Release.ps1 -CiRunId <id> -Repository Berman510/wintelefluxana -DryRun` shows
the decision without publishing (it needs `gh` logged in).
To build the same package locally, without publishing:

```powershell
.\tools\Build-Release.ps1 -SmokeTest            # output\release\wintelefluxana-<VERSION>.zip
.\tests\Test-QuickStart.ps1 -BaseUrl ([uri](Resolve-Path output\release).Path).AbsoluteUri   # README steps on it
```

A new file under `src/`, `docs/`, `examples/` or `deploy/` fails the build until it is added
to the allowlist in `tools/Build-Release.ps1`. This is deliberate: nothing ships by accident.
The build puts `src/` at the top of the package, `.github/SECURITY.md` and `CONTRIBUTING.md` next
to the README, and rewrites Markdown links that point there.

## Signing the 2.0 collector

`install.ps1` takes a collector package without `-AllowUntrustedCollector` when it is a signed
single-file build ([security](security.md#the-20-collector-package)). The **Sign collector** workflow
(`.github/workflows/sign-collector.yml`) makes one, with Azure Artifact Signing. It is the only
workflow with a cloud identity. It is started by hand, runs on `2.0-beta` only, never for a push or a
pull request, and its result is a workflow artifact, not a release. Its three jobs keep the project's
code and the identity apart:

| Job | Has | Does |
|---|---|---|
| **build** | read access to the code | `tools/Build-Collector.ps1 -SingleFile`: one unsigned executable and the license texts, smoke-tested; records their SHA-256 |
| **sign** | the `release-signing` environment and GitHub's OIDC token (`id-token: write`); no checkout | after the owner's approval: checks that the one file it got has the build job's hash, signs it with an RFC 3161 timestamp, records the new hash |
| **verify** | read access to the code | `tools/Complete-SignedCollector.ps1`: the file is the built one plus a signature and nothing else, Windows finds the signature valid and timestamped, `collector-manifest.json` is written over the signed files, `Confirm-CollectorPackage` accepts it as signed, smoke test; then uploads `wtf-collector-signed` |

No secret is stored: the job exchanges GitHub's token for a short-lived Azure one, and that identity
can only sign with the project's one certificate profile. The repository variables `AZURE_CLIENT_ID`,
`AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` name it. `tests/CollectorSigning.Tests.ps1` fails when the
triggers, permissions, environment, steps or signing inputs change, or when any workflow uses an
action without a full commit SHA. Changing the design means changing that test in the same pull request.

**The publisher** is `collector.signature.publisher` in `src/dependencies.json`, exactly the CN or O of
the certificates' subject. Artifact Signing issues a new certificate about every day, each valid for
three days (which is why the timestamp is required), all with the same subject:

```powershell
az artifact-signing certificate-profile show -g <resource group> --account-name wtfa -n wtfa-public --query "certificates[?status=='Active'].[subjectName, enhancedKeyUsage]"
```

Someone else can have the same name, so `collector.signature.publisherEku` must match too: the ID
(`1.3.6.1.4.1.311.97.` and four more numbers) that Artifact Signing puts in every certificate of one
certificate profile, unchanged across renewals
([Microsoft's description](https://learn.microsoft.com/azure/artifact-signing/concept-certificate-management)).
**Do not delete the certificate profile:** a new one gets a new ID, and installers already released
would refuse everything signed with it.

**Before the first run** (once, by the owner):

1. GitHub starts a workflow by hand only when its file is on the default branch too. Put the same
   file on `master` in a pull request of its own; its jobs still run on `2.0-beta` only.
2. The Azure app registration's federated credential must name the subject GitHub really sends. This
   repository uses GitHub's immutable form, which includes the owner's and the repository's numeric ids:

   ```powershell
   (gh api repos/Berman510/wintelefluxana/actions/oidc/customization/sub --jq .sub_claim_prefix) + ':environment:release-signing'
   ```

   A credential for `repo:Berman510/wintelefluxana:environment:release-signing` does not match it, and
   the login fails with `AADSTS700213`.

**Each run:** wait until CI is green on the `2.0-beta` commit, then

```powershell
gh workflow run sign-collector.yml --ref 2.0-beta
```

The build job runs; the run then waits for approval (**Review deployments** on its page). Check there
that it is the commit you mean before approving. `wtf-collector-signed` holds the ZIP and its
`.sha256`.

**Third-party code in the signed file.** The executable contains LibreHardwareMonitorLib and its
dependencies exactly as published: the build compares each with its NuGet package, so trimming,
ReadyToRun and compression, which would change them, stay off. They are not signed one by one. Their
licenses and source links are in `THIRD-PARTY-NOTICES.txt` and `licenses\` next to the executable;
`src/app/Wtf.Collector/THIRD-PARTY-NOTICES.txt` must name the versions in the lock file (a test
checks). `Mono.Posix.NETStandard`, which LibreHardwareMonitorLib's Windows build does not reference,
is left out.

**What this does not cover.** The signing action downloads Microsoft's signing tools from the PowerShell
Gallery and NuGet at versions it fixes, without a hash; the action itself is pinned by SHA and its cache is off.
Signed packages have no build provenance attestation yet: that needs `id-token` in another job.

## Updating a dependency

All third-party downloads are in `src/dependencies.json`. The installer refuses anything whose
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
7. A new component also needs an entry in `tools/security/sources.json` (where its advisories are
   looked up; CI's `Pinned components inventory` fails without one). The pull request runs the
   **Security** workflow: advisories for the new version, the download hash again, and govulncheck
   ([security scanning](security-scanning.md)).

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
