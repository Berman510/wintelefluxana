# 2.0 remediation checklist

Working state of the 2.0 review backlog (WTFA-001 to WTFA-015). Kept current after each unit of work so
any session can resume from here and `git log`. The work was done on `fix/2.0-review` (PR #75, core
collector) and `feat/collector-install` (PR #74, installer), and released in 2.0.0 (commit a139b54, PR #112).
Statuses were checked again on 2026-12-30 against 2.0.0 and the code for 2.0.1.

Status: `open`, `in progress`, `done` (fixed, regression test added, verified), `partial` (what is left is
listed), `blocked` (needs something outside this repository or an owner decision).

Verification legend: **unit** = `dotnet test src\app\Wtf.slnx -c Release`; **pester** =
`.\tests\Invoke-Tests.ps1 -Analyze`; **integration** = `tests/Invoke-Integration.ps1` (real InfluxDB 1/2/3 +
Grafana); **lifecycle** = `tests/Invoke-Lifecycle.ps1` (CI only, never on a workstation).

Baseline (2026-12-16): #75 head 9793eae, unit 228 passed; #74 head 87b61da; both PRs green in CI.

| ID | Sev | Status | Branch | Summary |
|----|-----|--------|--------|---------|
| WTFA-001 | P0 | done | #74 | Collector install/rollback: reused collector recorded as installed (rollback deletes it); journal `collectorPrevious` never recovered; an existing `collector.previous` deleted before the move |
| WTFA-002 | P0 | partial | #74 | Package trust: hashes come from the package itself; wildcard copy from a user folder; staged bytes not re-verified |
| WTFA-003 | P0 | done | #75 | Profile writes: predictable `.tmp` name, no path/ACL/reparse checks |
| WTFA-004 | P0 | done | #75 | HWiNFO shared memory: abandoned mutex treated as a clean lock; missing/denied mutex read without a consistency check; layout version not validated |
| WTFA-005 | P0 | done | #75 | Timestamps: `SourcePoll.ObservedAt` not used, lines stamped with gather time; repeated tables reported as errors |
| WTFA-006 | P1 | done | #74, #112 | Fresh LHM install without HWiNFO or `-ProfilePath`; verification against this instance |
| WTFA-007 | P1 | partial | #75 | Stable GPU/drive identity across enumeration changes; Arc/iGPU classification |
| WTFA-008 | P1 | done | #75 | `MetricKey` ambiguous with `=`; selection must be order-independent |
| WTFA-009 | P1 | done | #75 | Line protocol: lossy escapes (trailing backslash, control characters) can merge series; timestamp range; Telegraf parsing test |
| WTFA-010 | P1 | partial | #75 | Transition map validation and query constraints |
| WTFA-011 | P1 | partial | #75 | Collector resilience: unbounded error set, LHM init recovery, health states |
| WTFA-012 | P1 | partial | #75 | Sensor normalization fixtures and unknown types |
| WTFA-013 | P1 | done | #75 | Compare-SensorSources: explicit mappings, coverage report |
| WTFA-014 | P2 | partial | #75/#74 | Supply chain: SBOM, provenance, CI signing job, RID lock files |
| WTFA-015 | P2 | done | #75 | Windows UI (tray, wizard) review |

## Details

### WTFA-001 / WTFA-002 (feat/collector-install: 388335a, d7c9439, ca745cf)
- Transaction records reused / installed / replaced; rollback keeps a reused collector, removes only a folder
  the run created, restores a replaced one; interrupted runs recovered from the folders plus the committed
  manifest's collector hash (never deletes the only intact copy; refuses with "Nothing was deleted");
  only `collector`, `collector.previous` and `collector.staging-<hex>` are touched, never through links.
- Trust: integrity, then pinned manifest SHA-256 (`dependencies.json` `collector.pinned`, empty today) or a
  signed build (exe and every .exe/.dll by the configured publisher, exact CN/O) or `-AllowUntrustedCollector`
  (warned, recorded as `untrusted`, not carried into a plain upgrade). Staged into an admin-only
  `collector.staging-<random>` from the staged manifest's file list only, re-verified there, renamed in.
- Evidence: Pester 951 passed / 0 failed / 3 skipped, 0 analyzer findings (Windows PowerShell 5.1, rerun
  by the coordinator); the 55 new tests fail on the previous module. Combined #75+#74: Pester 957/0/3,
  .NET 293/293, collector package builds and smoke-tests; locked restore works there.
- The publisher is configured since feat/2.0-collector-signing (WTFA-014); nothing is pinned.
- Since 2.0.0 releases are signed (`signed-msi.yml`), and before publishing, the installer's own check
  (`Confirm-CollectorPackage`) must take the signed programs as `signed` (`tools/SignedMsi.psm1`,
  `tests/ReleaseSigning.Tests.ps1`).
- Left: an install of a signed release on a real PC is not recorded (the recorded 2.0 upgrade used a
  development build, [operations](operations.md#what-has-been-verified-and-how)); non-program files of a
  pinned package are covered by the manifest hash only; the lifecycle test runs only in CI, and only with
  unsigned packages.

### WTFA-013 (done, fix/2.0-review d78542a)
- Classification by LHM HardwareType and HWiNFO sensor names (any board vendor; `System:` memory; Intel Arc
  A/B/Pro discrete, same regex as LhmMapper); units converted to one per family before comparing
  ("units differ" when they cannot be); matching scores every candidate pair and assigns best-first with
  ordinal tie-breaks (no greedy stealing, input-order independent); tolerance max(absolute, 2% of the
  larger value), symmetric; `-HwinfoSnapshot` for offline runs, `-HwinfoOut` round-trips. Logic in
  `tools/SensorComparison.psm1`. Power absolute floor raised 0.05 W -> 0.5 W.
- Tests: `tests/CompareSensorSources.Tests.ps1` 28 (PowerShell 7 and 5.1); 9 script-level ones fail on the
  previous script.

### WTFA-006 (done, in 2.0.0: a139b54)
- Was: `-SensorSource lhm` without `-ProfilePath` ran `Get-HardwareProfile.ps1`, which needs HWiNFO.
- Now: with a `-SensorSource`, `install.ps1` scans the PC with the checked collector
  (`New-CollectorProfile`), builds the 2.0 profile and dashboards from it, skips every HWiNFO step for
  `lhm`, and verifies delivery by this PC's own readings and the collector's health line.
- Tests: `tests/CollectorInstall.Tests.ps1` 'makes a valid 2.0 hardware profile from the collector's
  scan, without HWiNFO'; lifecycle step '2.0: a first install without HWiNFO: collector, scan,
  dashboards, verified delivery; then uninstalled completely' (real collector, on a CI runner).
- Not verified: a physical PC that never had HWiNFO
  ([operations](operations.md#what-has-been-verified-and-how), roadmap item 11).

### WTFA-003 (done, fix/2.0-review)
- `Wtf.Core/ProfileFile.cs` replaces `CollectorProfile.WriteAtomically` (fixed `<path>.tmp`): absolute path
  only; reparse point anywhere in the path refused; privileged collector (SYSTEM or Administrators enabled,
  `Program.Privileged`) refuses a folder whose owner or allow entries let a non-administrator create,
  replace or delete files or change permissions (same trusted set as `Find-ServiceTrustProblem`); random
  temp name, `CreateNew` + write-through + flush, atomic `File.Move`; temp removed on failure, stale temps
  cleaned. Failed write = reported, previous profile kept, retried next gather. Profile excludes readings
  whose tags line protocol refused.
- Follow-up from the automated security review (check-then-write window): a privileged collector also
  checks every folder above the profile folder for rights that allow renaming, replacing or
  re-permissioning it (`AncestorProblem`, the installer's ancestor rule), so no path component can be
  swapped for a link between the checks and the move. Tests include the real `C:\` and `C:\ProgramData`.
- Tests: `ProfileFileTests` (planted `.tmp` untouched, junction refused, read-only target keeps previous,
  privileged write into user folder refused, ACL cases from SDDL), `CollectorProfileFailureTests`.
- Not tested here: the real SYSTEM service writing into the installer's data folder (lifecycle, CI).

### WTFA-004 / WTFA-005 (done, fix/2.0-review)
- Reader moved to `Wtf.Core/HwinfoSharedMemoryReader.cs` (replaces `Wtf.Collector/HwinfoBlock.cs`):
  abandoned mutex = skipped poll (`InvalidDataException`), held mutex = `TimeoutException`, missing or
  denied mutex = two identical copies required (`Consistent`, 3 attempts); copies only header + tables,
  bounded before allocation. Parser accepts layout versions 1 and 2 only.
- `CollectorLoop` stamps `wtf_sensor` with `SourcePoll.ObservedAt` (gather time when null); per-source gate:
  repeated = nothing written, no error; older = `out_of_order`; > 2 s ahead = `future`; clock set back =
  baseline reset and logged; failed/rejected polls never advance state; profile written only from a gather
  that wrote readings. Health line adds `written` and `state`.
- Tests: `HwinfoSharedMemoryReaderTests` (real named mappings/mutexes: held, abandoned, no mutex, oversize
  header, missing map; deterministic consistency tests), `HwinfoSharedMemoryTests.A_repeated_table_carries_its_own_time...`,
  `...Out_of_order_future_and_clock_moved_back...`, `...An_observation_ahead_of_the_clock...`.
- Evidence: unit 240/240 (3 consecutive runs). Live, read-only on the reference PC (HWiNFO 2.1, 459 readings):
  gathers at 0 / 0.3 / 1.8 s gave `ok` (459 written), `repeated` (0 written, no error), `ok`; line times are
  HWiNFO's whole-second poll times; poll 2-4 ms.

### WTFA-008 (done, fix/2.0-review)
- `MetricKey` escapes `\`, `|` and `=` in names, tag keys and tag values; `SourceSelection.Pick` sorts keys,
  duplicates (by source names, then value) and collisions, so the result is independent of input order.
- Tests: `CrossSourceIdentityTests.An_equals_sign_in_a_tag_cannot_forge_a_tag_boundary`,
  `SourceSelectionTests.The_selection_does_not_depend_on_the_order_readings_come_in` (both fail on the
  previous code, checked). `examples/transition-map.json` unchanged (its consistency test passes). Unit 242/242.

### WTFA-009 (done, fix/2.0-review)
- Evidence that drove it (pinned Telegraf 1.40.4, influx parser): only `\,` `\=` `\ ` are unescaped; any
  other backslash is kept, so the old doubling stored `a\b` as `a\\b`; a trailing backslash (even doubled)
  and a tab fail the line; newlines end it. The old code also turned a trailing `\` into `/` and line
  breaks into spaces (two names could become one series).
- `LineProtocol.Escape` escapes only `,` `=` space and refuses control characters and a trailing backslash
  (`InvalidOperationException`, reported by the loop, reading skipped). Timestamps bounded to
  `MinTime..MaxTime` (1677..2262); out-of-range throws.
- Tests: `Telegraf_parses_every_tag_back_unchanged` and `Telegraf_parses_every_reference_line` run the lines
  through real Telegraf via an execd input (the collector's path; execd keeps ns timestamps, the file
  input would round to seconds); they fail in CI if `WTF_TELEGRAF` is missing (the app job now downloads
  the pinned Telegraf). Plus refusal and time-bound tests. Unit 250/250 with Telegraf.

### WTFA-007 / WTFA-012 (partial, fix/2.0-review)
- Done: LHM classified every Intel GPU as integrated; Arc A/B/Pro discrete cards are now discrete (Arc-
  branded iGPUs stay integrated). GPU indices are sticky for the run (`LhmContext.FromReadings(readings,
  previous)`, kept in `LhmReadingSource`): a GPU that stops reporting no longer shifts the others onto its
  index. Two LHM drives of one model get `#<LHM drive number>` (they collided before: one drive lost).
- Fixtures/tests: `HardwareIdentityTests` (Arc and Intel iGPU names, Arc + NVIDIA + AMD iGPU ordering,
  dual identical GPUs dropping/returning, identical drives, reference ids unchanged). The old code fails
  them by construction (Intel always integrated; per-poll indices; model-only drive id).
- Left: identity across collector restarts when the hardware set changes (no PCI location in LHM's
  readings; would need the collector to persist its map, e.g. in the profile); ordering of discrete GPUs
  of different vendors follows LHM ids, not PCI slots; cross-source drive id (letter vs model) unified by
  the collector later (documented in sensor-mapping.md).

### WTFA-010 (partial, fix/2.0-review)
- Done: `Test-TransitionMap` (DashboardKit) refuses unknown fields/components/units, non-finite numbers,
  tag keys that are not plain identifiers (they were interpolated into InfluxQL unquoted-safe), reserved or
  empty tags, control characters, and a 1.x reading listed twice; `New-Dashboard.ps1` refuses such a map
  with reasons. 2.0 subqueries now constrain `component` and `unit`; one 2.0 identity is read once per
  query when two 1.x names map to it (no double count).
- Tests: Grafana.Tests 'refuses a map whose values would change the queries...', 'constrains every 2.0
  identity tag...'. Evidence: integration 48/48 (InfluxDB 1/2/3, Grafana 13.3.2; 93 transition queries in
  29 panels draw one line each; 186 queries, 0 errors).
- Done in 2.0.0 (a139b54): alerts, benchmarks, incident reports and the case display read 2.0 data too.
  Tests: `tests/Overview.Tests.ps1` (alert rules for 1.x and 2.0 PCs), `tests/Features.Tests.ps1`
  'Benchmark telemetry on 2.0 data (wtf_sensor)' and 'Incident report on 2.0 data',
  `tests/SensorDashboard.Tests.ps1` (dashboard and case display from a 2.0 profile).
- Left: instance tags a row does not carry are not constrained to '' (`Get-TransitionSubquery`; a future
  extra tag on the same series would blend).

### WTFA-014 (partial)
- Already in place (checked): every action pinned by SHA, top-level `permissions: contents: read`, write
  scopes per job only; release builds a CycloneDX SBOM and Sigstore build provenance
  (`actions/attest-build-provenance`); NuGet restored `--locked-mode`; npm `ci --ignore-scripts`.
- Done: Wtf.Core and Wtf.Collector lock files now include the win-x64 graph (`RuntimeIdentifiers`), so the
  self-contained collector publish restores `--locked-mode` and publishes `--no-restore`
  (`tools/Build-Collector.ps1`, #74). CI app job downloads the pinned, verified Telegraf.
- Done (feat/2.0-collector-signing): `.github/workflows/sign-collector.yml` signs the collector with
  Azure Artifact Signing: build without an identity,
  sign without a checkout behind the `release-signing` environment, verify without an identity. Manual,
  `2.0-beta` only, artifact only. `Build-Collector.ps1 -SingleFile` makes the form signed trust needs
  (one program file; the multi-file package for CI and the lifecycle test is unchanged apart from the
  license texts it now carries and the unused `Mono.Posix` files it no longer does); the bundled
  libraries are checked to be the published bytes. Tests: `tests/CollectorSigning.Tests.ps1` (25 ways of
  loosening the workflow are each refused; SHA pins in every workflow; signed-copy, bundle, notices).
- Since 2.0.0 (8710b41 removed `sign-collector.yml`): releases sign the programs in `signed-msi.yml`
  (`tests/ReleaseSigning.Tests.ps1`), the SBOM lists the programs and their NuGet libraries
  (`tools/Build-Release.ps1`, `tests/Release.Tests.ps1`), and the build provenance covers the ZIP and Windows Installer package that hold them (`release.yml`).
- Left: .NET runtime packs come from the SDK pinned in global.json, not the lock file; the signing tools
  the action downloads are pinned by version, not hash.

### WTFA-015 (done, fix/2.0-review)
- Wizard `Main` had no `[STAThread]`; option boxes had no accessible name/description; layout used fixed
  pixel offsets with point-sized fonts, so at >100% scaling titles were clipped by descriptions and the
  header subtitle overlapped (seen in `--snapshot` renders on the reference display); now stacked by
  measured height, descriptions wrap to row width with the scroll bar reserved. Tray disposes menu,
  fonts and icon; it has no manifest, so it runs as the invoking user (asInvoker).
- Tests: `WindowsAppTests` (STA on every WinForms executable). Visual check: `Wtf.Wizard --snapshot` all
  six steps rendered without clipping.

### WTFA-011 (partial)
- Done: `ErrorReporter` (bounded to 256 messages, oldest evicted; numbers masked; repeated at most hourly),
  health `written`/`state`. Tests: `ErrorReporterTests`.
- Done: LHM opened at the first poll through `Reopener<T>` (was in the constructor: a failed `Computer.Open`
  ended the process before any health line, and Telegraf restarted it in a loop); a failed open is
  reported in the health line/log and retried after 30 s doubling to 10 min; a session that throws as a
  whole is closed and reopened. Tests: `ReopenerTests`. Not run live (LHM may load its driver on the
  workstation); CI and the lifecycle test cover it.
- Since 2.0.0 the tray shows the collector's health line (`TrayHealth`, `Wtf.Tray.Tests`).
- Left: a per-poll timeout for a hung driver call (cannot abort a blocked native call safely; would need
  a watchdog that ends the process so Telegraf restarts it). Raw vs emitted counts: `readings` vs `written`.

### WTFA-002 trust model (decided 2026-12-16)
Integrity (the manifest's per-file SHA-256) is not provenance. A collector package is accepted only when
one of these holds, checked against the bytes staged in an administrators-only folder, before anything runs:
1. its manifest digest is pinned in `src/dependencies.json` (the installer's own trust root, as for Telegraf);
2. `Wtf.Collector.exe` carries a valid Authenticode signature from the expected publisher (made by
   `signed-msi.yml`; see WTFA-014);
3. the installer was run with an explicit, logged development opt-in.
WTFA-002 stays `partial` until an install of a signed release on a real PC is recorded.

## Review follow-up (security, test coverage, silent-failure reviews, 2026-12-16)
Fixed on fix/2.0-review:
- A reading with no value and a tag line protocol cannot carry (or a mapper's reserved tag) reached the
  profile and could throw outside any handler: a crash loop with no health line. Tags are now checked for
  every reading; the profile is built inside the guarded block.
- Health `errors` counts readings dropped by an identity collision or refused by line protocol (was 0).
- Reopener: a clock set back no longer holds the LHM retry until it catches up.
- LHM: a poll in which every hardware item failed reopens the session.
- HWiNFO: a timeout reports the reader's reason (mutex held vs table kept changing).
- Profile: a failed stale-temp cleanup no longer reports a successful write as failed; message no longer
  claims a previous profile exists.
- Transition maps: tag keys anchored with `\z` (a final line break passed `$`); duplicate and identity
  sets are ordinal (InfluxDB tags are case-sensitive).
- Tests added: refusal without value, retry of a failed profile write, profile unchanged by a repeated or
  failed gather, rejected observations leave the baseline alone, clock-back baseline, skew boundary,
  version 3 refused, Reopener clock-back and delay reset, case-distinct map rows and series, non-empty
  query assertions.
Fixed on feat/collector-install: see the commit after ca745cf (signed trust refuses packages with
runtimeconfig/deps JSON; exact-case publisher; rollback/undo errors surfaced; staging leftovers warn).
Left, needing a decision or more work (checked again 2026-12-30: unchanged):
- `ErrorReporter` masks digits before rate-limiting, so failures differing only by a model number or
  index share one hourly report.
- `state="ok"` with `written=0` (every value NaN) is possible; dashboards must read `written`.
- A hardware item that fails for a while drops its series from the profile until it recovers.
- `ProfileFile` ancestor check has unit tests on the ACL predicate only; the wiring is untested (needs a
  seam or an elevated test). Wtf.Collector (LhmHardware, Privileged) has no test project.
- #74 recovery decides from folders and the recorded hash, not the journal; affects only PCs that ran
  the unmerged feat/collector-install build.

## CI evidence (2026-12-16)
- feat/collector-install: the first CI run caught `Get-CollectorFolderPath` not exported (every install
  exit 4); fixed in 142471f with a repository test that every module function a script calls is exported.
  Lifecycle then 31/31 on windows-latest, including all eight 2.0 collector steps (refusal before any
  change, untrusted opt-in, rollback of install / reuse / replace, recovery after a killed move).
- Docker Compose examples failed once on both branches with Docker Hub `429 Too Many Requests`; a re-run
  passed (no code change).
- The transition integration check queried a window ending at the step's own time; on a slow runner it
  cut off the fixture's first minutes. Anchored to the fixture's end (01946bb / 9050224); assertion
  unchanged.
