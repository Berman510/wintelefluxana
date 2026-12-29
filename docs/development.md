# Development

Everything is Windows PowerShell 5.1 (the version built into Windows), with no external modules
at runtime. Run every script from a clone (`src\install.ps1`, `src\scripts\...`); nothing needs building except a release
and [the Windows Installer package](#the-windows-installer-package).

## Layout

The repository root holds only `README.md`, `LICENSE`, `.gitignore` and folders. Everything that
ships is in `src/`, which becomes the top of the release ZIP: users still find `install.ps1` at
the top and `scripts\` next to it, so user-facing docs use those package paths.

| Path | What |
|---|---|
| `src/install.ps1`, `uninstall.ps1`, `setup-influxdb.ps1`, `import-dashboard.ps1` | Entry points users run |
| `src/scripts/*.psm1` | Shared modules: `Wtf.Common` (secrets, safe paths, manifest, downloads), `Influx`, `HardwareProfile`, `HWiNFO`, `DashboardKit`, `Wtf.Tui`, `ConfigSnapshot`, `Benchmark`, `Incident` |
| `src/scripts/*.ps1` | Generators (`New-TelegrafConfig`, `New-Dashboard`, `New-GrafanaAlerts`) and tools (benchmarks, annotations, incident reports, profiles) |
| `src/scripts/pcie_health.star` | Starlark processor run inside Telegraf |
| `src/dependencies.json` | Every pinned third-party download and container image |
| `src/VERSION` | The version; bumping it in a PR releases it on merge |
| `src/get.ps1` | The one-line installer (`irm` piped to `iex`). Published as a release asset with that release's version and ZIP hash written in; not in the ZIP |
| `msi/` | [The Windows Installer package](#the-windows-installer-package): its WiX source, project (pinned WiX, lock file) and own scripts (`msi/scripts`). Not in the ZIP |
| `docs/` | Documentation (also in the release ZIP); `docs/images/` screenshots |
| `tests/` | Pester tests, fixtures, integration and lifecycle runners, `PSScriptAnalyzerSettings.psd1` |
| `tools/` | Release packaging and publishing; `tools/traffic/`: the daily record of the repository's GitHub traffic ([its README](../tools/traffic/README.md)) |
| `deploy/` | Docker Compose examples for the server side |
| `examples/` | Generated from `examples/hardware-profile.json`, kept in git so changes show up in diffs |
| `.github/` | Workflows, issue forms, `CONTRIBUTING.md`, `SECURITY.md`, `gitleaks.toml` |

## Tests

| Command | What | Needs |
|---|---|---|
| `.\tests\Invoke-Tests.ps1 -Analyze` | Unit tests (Pester 5) and PSScriptAnalyzer | Pester 5.5+, PSScriptAnalyzer; `telegraf.exe` for the Telegraf-backed tests (`$env:WTF_TELEGRAF`) |
| `.\tests\Invoke-Integration.ps1` | Temporary InfluxDB 1.x/2.x/3.x and Grafana: every dashboard query and alert rule, the scripts that read InfluxDB, alert evaluation | Internet for the pinned downloads, or `$env:WTF_DOWNLOAD_CACHE` |
| `.\tests\Invoke-Lifecycle.ps1` | Real install, rollback, upgrade and uninstall of the service | An elevated, throw-away machine; runs in CI |
| `.\tests\Invoke-MsiLifecycle.ps1` | Two test versions of the Windows Installer package really installed, upgraded, repaired, failed and uninstalled with a collector, and the take-over of a published release | An elevated, throw-away machine with the .NET SDK; runs in CI |
| `.\tests\Invoke-LocalStackTest.ps1` | Real download, start and rollback of the `-Local` InfluxDB and Grafana (own folders, ports 18086/13000, own task names) | An elevated machine; runs in CI. Here: `-AllowOnThisMachine` |

Install the test tools once:

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser -SkipPublisherCheck
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser
```

The unit tests need no admin rights and no network. One exception: `tests/Msi.Tests.ps1` builds the
Windows Installer package to read its tables, which needs the .NET SDK (and nuget.org the first
time); without the SDK those tests are skipped, except in CI. The Telegraf-backed tests run Telegraf's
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
  Telegraf downloaded and verified like the installer does. Every PSScriptAnalyzer finding fails
  the job, warnings included; suppress a false positive where it occurs, with the reason
  (`[Diagnostics.CodeAnalysis.SuppressMessageAttribute]`).

A passing run's log has nothing to explain: no lint warnings, no retry noise, and the output of a
step that tests a failure on purpose is labelled `expected |`. Only the deliberate skips remain (a
test that cannot run elevated, an input Telegraf itself drops), and the run's summary lists them.
- **integration**: `tests/Invoke-Integration.ps1`. Downloads are cached by the hash of
  `dependencies.json`.
- **localstack**: `tests/Invoke-LocalStackTest.ps1`: the `-Local` InfluxDB and Grafana really started, checked and rolled back.
- **lifecycle-parts**: `tests/Invoke-Lifecycle.ps1`, one job per `-Part`, at the same time. Each prints what its installer
  runs spent their time on. **lifecycle** is the check branch protection requires: it passes only when all of them do.
- **msi-lifecycle**: `tests/Invoke-MsiLifecycle.ps1` on the runner. Its packages are unsigned, are
  not uploaded and are published nowhere.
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

## The Windows Installer package

CI builds it unsigned, to test it. Releases from 1.14.0 on have it, signed
([how](#the-signed-package)).

It is per machine and x64, and thin: it puts the release's files (the ZIP's list, byte for byte) and
`msi/scripts` in `C:\Program Files\wintelefluxana-setup`, records itself in
`HKLM\SOFTWARE\wintelefluxana\Package` (what `Get-WtfPackage` reads), and adds a Start menu entry and
its own entry in installed apps. It installs no collector: that is `install.ps1`, run from that
folder. The UpgradeCode never changes, and the ProductCode is derived from the version.

| Windows Installer | What runs |
|---|---|
| Install, repair, upgrade | No script with administrator rights, and the collector is not touched. With the full interface only, a checkbox on the last page opens setup, which asks for those rights itself |
| Downgrade | Refused |
| Uninstall (`msiexec /x`, also `/qn`) | For a collector the package set up (below), `uninstall.ps1 -NonInteractive` as SYSTEM before any file is removed; if it fails, so does the removal. Not when an upgrade removes the old version |
| The Uninstall button in installed apps | `msi/Remove-Package.ps1`: for a collector the package set up, `uninstall.ps1 -Interactive`, then `msiexec /x` only if that succeeded and the manifest is gone. Otherwise only `msiexec /x` |

Removing the package uninstalls only a collector it set up. `install.ps1` records
`installedFromPackage` in the install manifest at the end of each install, upgrade or repair: true
when it ran from the package's folder. So a collector installed from a ZIP or `get.ps1` stays, with
its tray and setup folder, when the package is installed over it and removed without running setup,
and after a take-over that did not finish. So does one recorded as newer than the package. The
removal says what stays (in its window, or in the Windows Installer log).

Both removal scripts look for the manifest in the default data folder and, for an install with its
own `-DataDir`, beside the folder the collector service reads its config from. A collector service
with no manifest is reported as possibly remaining. A manifest that cannot be read, or that
non-administrators can change, stops the removal of the package.

To build it you need the .NET SDK. [WiX Toolset](https://wixtoolset.org) is restored from nuget.org
by the project, at the version and hashes it pins; nothing is installed on the machine. The project
accepts WiX 7's licence (`AcceptEula`): read its terms before building it for something that earns
money.

```powershell
.\tools\Build-Release.ps1 -OutDir output\release
Import-Module .\tools\Msi.psm1
$v = (Get-Content .\src\VERSION).Trim()
New-WtfMsiPayload -ReleaseStage output\release\wintelefluxana-$v -Destination output\msi-payload
.\tools\Build-Msi.ps1 -PayloadDir output\msi-payload -OutDir output\msi
```

The result is `wintelefluxana-<version>-unsigned.msi`, its `.sha256`, and `.payload.sha256` with the
hash of every file in it. The package holds the payload folder as it is, so a release puts the signed
scripts there before `Build-Msi.ps1`.

A new WiX version: change it in the `Sdk` attribute and both `PackageReference`s of
`msi/wintelefluxana.wixproj`, then write the lock file again with
`dotnet restore msi\wintelefluxana.wixproj --force-evaluate -p:RestoreLockedMode=false`.

## Releases

### Branches, pull requests and versions

`master` only changes through pull requests (branch protection: a PR, with every CI check green).
Work on a branch, push it, open a PR; CI runs on the PR and again on `master` after the merge.
Pull requests are squash-merged, so each PR is one commit on `master`.

The version is the `src/VERSION` file ([semver](https://semver.org) `MAJOR.MINOR.PATCH`). A PR that
should be released bumps it: PATCH for fixes, MINOR for new features, MAJOR when existing setups
need action (renamed parameters, data, dashboard or config changes that break them). The
**Version check** job requires a changed VERSION to be semver and higher than `master`'s and than
every release. A PR that leaves VERSION alone (docs, tests, refactoring) merges without a release;
its changes ship with the next release.

Changes to Markdown files, screenshots in `docs/images`, `LICENSE` or the wiki workflow alone skip the long CI jobs (reported as
skipped, so the PR can still merge); the secret scan of the git history always runs.

A merge that bumps VERSION is released by `.github/workflows/release.yml`, which runs
`tools/Publish-Release.ps1`: its `prepare` job steps 1 to 4, its `publish` job steps 5 to 7. Before
1.14.0 that takes minutes and needs nobody. From 1.14.0 on the release has the signed Windows Installer
package too, and [waits between the two for its signatures](#the-signed-package).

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

Release runs queue (`queue: max`, up to 100 pending) instead of replacing each other. A release that
waits for an approval holds that queue: the runs of later merges start when it is done or rejected.

### The signed package

From 1.14.0 on a release also has `wintelefluxana-<version>.msi` and its `.sha256`. Nothing is
published until the package is signed and checked. A merge that does not change VERSION asks for no
approval and starts no signing job, also when an earlier release is still unfinished.

| Job | What it does | Rights |
|---|---|---|
| Prepare | Steps 1 to 4 above, and the package's files | Reads CI runs and draft releases (GitHub shows drafts only to a token that can write) |
| Sign the scripts | **Approval 1 of 2.** Signs the `.ps1`, `.psm1` and `.psd1` files of the package | The signing identity, nothing else |
| Build the package | Checks the signed scripts, builds the package from them, checks it | Reads the code |
| Sign the package | **Approval 2 of 2.** Signs the `.msi` | The signing identity, nothing else |
| Verify | Checks the signed package, runs its files offline, keeps it as `verified-msi-<version>-<commit>` | Reads the code |
| Publish | Steps 5 to 7, for all files together | Writes the release |

The middle four are `.github/workflows/signed-msi.yml`. Its two signing jobs check out nothing and run no
code of this repository: they check that they got exactly the files the job before made, sign them,
and pass them on. No build tool runs next to the signing identity.

**To release:** merge the change of VERSION, open the **Release** run, and approve *Sign the scripts*
(**Review deployments**, `release-signing`). Some minutes later the run asks again, for *Sign the
package*. The CI run on `master` starts a second Release run for the same commit. It waits its turn,
finds everything published, signs nothing and changes nothing.

What is checked, by `tools/SignedMsi.psm1`:

- **The scripts:** each is the release's script, byte for byte, plus one signature block at the end. Only
  the package has signed scripts; the ZIP and `get.ps1` stay unsigned and reproducible.
- **The signatures:** valid, by this project's certificate profile (its name and its identity in the
  certificate), and with a timestamp. The certificates live about three days; without a timestamp the
  signatures would end with them.
- **The package:** the built one plus a signature, this version's product, and exactly the ZIP's files
  and `msi/scripts`.

A script must be plain ASCII and end with a new line, or the prepare job stops: a signature on other text
may not be valid on every PC.

**Waiting.** GitHub fails a job that nobody approved within
[30 days](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments).
Nothing is published then. In practice the limit is shorter: the files wait as workflow artifacts, which
this repository keeps for 14 days (Settings > Actions > General). Approve within that time.

#### Trying the signing without a release

The **Signing pilot** workflow (by hand, on `master` only) sends the scripts of `master` through the
same signing workflow, with both approvals, and keeps the result as an artifact:

```powershell
gh workflow run signing-pilot.yml
```

It cannot publish: no job of it can write to the repository. Its package has the version
`0.0.<run number>`, lower than every release. It is really signed, so do not pass it on, and install it
only on a throw-away machine.

### Recovering a failed release

Everything is safe to repeat: re-run the failed **Release** run, or start it by hand for a CI run:

```powershell
gh workflow run Release -f ci_run_id=<CI run id>
```

Start it by hand on `master`. A release that signs is started by itself only for the merge that changed
VERSION; when a later merge has to be released instead (a fix for a failed release), this is how.

| From 1.14.0 on, this failed | Do |
|---|---|
| Prepare | Fix the cause, re-run all jobs |
| You rejected an approval, or it ran out | Nothing was published. Re-run the failed jobs to be asked again. The second run for the same commit asks as well: reject or cancel it if there is to be no release |
| Sign the scripts, or Sign the package | Re-run the failed jobs. It asks for that approval again |
| Build or Verify | Read what it found first. For a passing fault, re-run the failed jobs; otherwise fix it and release the fix |
| Publish | Re-run the failed jobs. It uses the package signed before, with no approval |
| "Artifact not found" (more than 14 days later) | Re-run the CI run of that commit, then re-run all jobs of the Release run (within 30 days of its start), or start it by hand |

**A version is signed once.** A package built again for the same version is another package to Windows,
which refuses it over the first one (error 1638). So every attempt looks for the package an earlier one
made for this version and commit, in the workflow's artifacts and in the release, checks it again and
uses it. If a published release has lost its package and no copy is left, the run stops: release a new
version.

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
and re-run: the same version is rebuilt. From 1.14.0 on, release a new version instead: PCs may have
the package already.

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
