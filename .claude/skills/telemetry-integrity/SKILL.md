---
name: telemetry-integrity
description: Use when changing how WTFA turns hardware sensors into stored data or reads it back: LHM/HWiNFO mappers, CanonicalReading and MetricKey, units and conversions, GPU/drive/device identity, source selection, collector timestamps and freshness, line protocol, the transition map, or dashboard/alert queries.
---

# Telemetry integrity

The contract is `docs/data-model.md`; the mapping tables are `docs/sensor-mapping.md`. Change them together with the code.

## Identity
- A stored series is `wtf_sensor` + tags `component, sensor, reading, unit, source` + instance tags (+ `host` from Telegraf). `CanonicalReading.MetricKey` is the in-process identity; it must be injective (no two distinct readings with the same key) and must agree with the serialized line-protocol series key. If serialization would merge two identities, report it; never merge silently.
- Physical identity beats display names and enumeration order. GPU and drive indices must be stable across restarts, hotplug and missing devices; ambiguity (identical devices with no distinguishing id) is surfaced, not guessed.
- One source per PC (LHM default, HWiNFO optional). `SourceSelection` is a guard: deterministic, independent of enumeration order, valid primary data first, then valid fallback, collisions reported.

## Values and units
- Canonical units only (`docs/data-model.md`); conversions are linear (`value * factor + offset`) and live in the mappers / transition map. Unknown or ambiguous sensor types are not emitted as canonical data. Non-finite values are never written.
- Intentional suppression: LHM core VID on AMD Zen 4/5 (decoded wrongly by LHM 0.9.6).

## Time
- A line's timestamp is when the value was observed, not when it was gathered: HWiNFO's table poll time, LHM's read time. Repeated snapshots are expected (HWiNFO stamps whole seconds) and write nothing; a snapshot older than the freshness limit is a stale/hung provider; out-of-order or future observations are rejected; a clock moved backwards resets the baseline instead of stalling. Failed reads never advance state.

## Line protocol
- LF line endings, nanosecond timestamps in range, escapes per InfluxDB's rules; any transformation that is not reversible must be treated as an identity change and checked for collisions. Verify with real Telegraf parsing, not only string comparison.

## Dashboards and migration
- 1.x history (`hwinfo`) is never rewritten. Transition dashboards read both measurements per 1.x reading, joined per query (`joinByField` + `calculateField firstNotNull`), validated by the integration test with `@grafana/data` pinned to the shipped Grafana.
- Queries must constrain every identity tag (component, unit, instance tags, absent tags as `= ''`) so a second series cannot be blended or double counted.
