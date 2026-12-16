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
| WTFA-003 | P0 | open | #75 | Profile writes: predictable `.tmp` name, no path/ACL/reparse checks |
| WTFA-004 | P0 | open | #75 | HWiNFO shared memory: abandoned mutex treated as a clean lock; missing/denied mutex read without a consistency check; layout version not validated |
| WTFA-005 | P0 | open | #75 | Timestamps: `SourcePoll.ObservedAt` not used, lines stamped with gather time; repeated tables reported as errors |
| WTFA-006 | P1 | open | #74 | Fresh LHM install without HWiNFO or `-ProfilePath`; verification against this instance |
| WTFA-007 | P1 | open | #75 | Stable GPU/drive identity across enumeration changes; Arc/iGPU classification |
| WTFA-008 | P1 | open | #75 | `MetricKey` ambiguous with `=`; selection must be order-independent |
| WTFA-009 | P1 | open | #75 | Line protocol: lossy escapes (trailing backslash, control characters) can merge series; timestamp range; Telegraf parsing test |
| WTFA-010 | P1 | open | #75 | Transition map validation and query constraints |
| WTFA-011 | P1 | open | #75 | Collector resilience: unbounded error set, LHM init recovery, health states |
| WTFA-012 | P1 | open | #75 | Sensor normalization fixtures and unknown types |
| WTFA-013 | P1 | open | — | Compare-SensorSources: explicit mappings, coverage report |
| WTFA-014 | P2 | open | — | Supply chain: SBOM, provenance, CI signing job, RID lock files |
| WTFA-015 | P2 | open | — | Windows UI (tray, wizard) review |

## Details

### WTFA-002 trust model (decided 2026-12-16)
Integrity (the manifest's per-file SHA-256) is not provenance. A collector package is accepted only when
one of these holds, checked against the bytes staged in an administrators-only folder, before anything runs:
1. its manifest digest is pinned in `src/dependencies.json` (the installer's own trust root, as for Telegraf);
2. `Wtf.Collector.exe` carries a valid Authenticode signature from the expected publisher (available once the
   CI signing job exists; see WTFA-014);
3. the installer was run with an explicit, logged development opt-in.
Until the CI signing job exists, option 2 cannot be exercised, so WTFA-002 stays `partial` after the code lands.
