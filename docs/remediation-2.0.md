# 2.0 remediation checklist

Working state of the 2.0 review backlog (WTFA-001 to WTFA-015). Kept current after each unit of work so
any session can resume from here and `git log`. Branches: `fix/2.0-review` (PR #75, core collector) and
`feat/collector-install` (PR #74, installer). Planned merge order: #75, then #74 rebased or merged on top.

Status: `open`, `in progress`, `done` (fixed, regression test added, verified), `partial` (what is left is
listed), `blocked` (needs something outside this repository or an owner decision).

Verification legend: **unit** = `dotnet test src\app\Wtf.slnx -c Release`; **pester** =
`.\tests\Invoke-Tests.ps1 -Analyze`; **integration** = `tests/Invoke-Integration.ps1` (real InfluxDB 1/2/3 +
Grafana); **lifecycle** = `tests/Invoke-Lifecycle.ps1` (CI only, never on a workstation).

Baseline (2026-12-16): #75 head 9793eae, unit 228 passed; #74 head 87b61da; both PRs green in CI.

| ID | Sev | Status | Branch | Summary |
|----|-----|--------|--------|---------|
| WTFA-001 | P0 | open | #74 | Collector install/rollback: reused collector recorded as installed (rollback deletes it); journal `collectorPrevious` never recovered; an existing `collector.previous` deleted before the move |
| WTFA-002 | P0 | open | #74 | Package trust: hashes come from the package itself; wildcard copy from a user folder; staged bytes not re-verified |
| WTFA-003 | P0 | done | #75 | Profile writes: predictable `.tmp` name, no path/ACL/reparse checks |
| WTFA-004 | P0 | done | #75 | HWiNFO shared memory: abandoned mutex treated as a clean lock; missing/denied mutex read without a consistency check; layout version not validated |
| WTFA-005 | P0 | done | #75 | Timestamps: `SourcePoll.ObservedAt` not used, lines stamped with gather time; repeated tables reported as errors |
| WTFA-006 | P1 | open | #74 | Fresh LHM install without HWiNFO or `-ProfilePath`; verification against this instance |
| WTFA-007 | P1 | partial | #75 | Stable GPU/drive identity across enumeration changes; Arc/iGPU classification |
| WTFA-008 | P1 | done | #75 | `MetricKey` ambiguous with `=`; selection must be order-independent |
| WTFA-009 | P1 | done | #75 | Line protocol: lossy escapes (trailing backslash, control characters) can merge series; timestamp range; Telegraf parsing test |
| WTFA-010 | P1 | open | #75 | Transition map validation and query constraints |
| WTFA-011 | P1 | partial | #75 | Collector resilience: unbounded error set, LHM init recovery, health states |
| WTFA-012 | P1 | partial | #75 | Sensor normalization fixtures and unknown types |
| WTFA-013 | P1 | open | — | Compare-SensorSources: explicit mappings, coverage report |
| WTFA-014 | P2 | open | — | Supply chain: SBOM, provenance, CI signing job, RID lock files |
| WTFA-015 | P2 | open | — | Windows UI (tray, wizard) review |

## Details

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

### WTFA-011 (partial)
- Done: `ErrorReporter` (bounded to 256 messages, oldest evicted; numbers masked; repeated at most hourly),
  health `written`/`state`. Tests: `ErrorReporterTests`.
- Done: LHM opened at the first poll through `Reopener<T>` (was in the constructor: a failed `Computer.Open`
  ended the process before any health line, and Telegraf restarted it in a loop); a failed open is
  reported in the health line/log and retried after 30 s doubling to 10 min; a session that throws as a
  whole is closed and reopened. Tests: `ReopenerTests`. Not run live (LHM may load its driver on the
  workstation); CI and the lifecycle test cover it.
- Left: a per-poll timeout for a hung driver call (cannot abort a blocked native call safely; would need
  a watchdog that ends the process so Telegraf restarts it). Raw vs emitted counts: `readings` vs `written`.

### WTFA-002 trust model (decided 2026-12-16)
Integrity (the manifest's per-file SHA-256) is not provenance. A collector package is accepted only when
one of these holds, checked against the bytes staged in an administrators-only folder, before anything runs:
1. its manifest digest is pinned in `src/dependencies.json` (the installer's own trust root, as for Telegraf);
2. `Wtf.Collector.exe` carries a valid Authenticode signature from the expected publisher (available once the
   CI signing job exists; see WTFA-014);
3. the installer was run with an explicit, logged development opt-in.
Until the CI signing job exists, option 2 cannot be exercised, so WTFA-002 stays `partial` after the code lands.
