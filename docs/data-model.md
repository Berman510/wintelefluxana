# 2.0 data model: how readings are stored

2.0 stores every hardware reading the same way, whichever source measured it (LibreHardwareMonitor
or HWiNFO). This page is the storage contract: the collector writes it, and the dashboards, alerts,
benchmarks and case display read it. Which 1.x reading becomes which 2.0 reading is in the
[sensor mapping](sensor-mapping.md). The 1.x `hwinfo` measurement is never deleted or rewritten by
an upgrade.

## One measurement, one field

```text
wtf_sensor,component=cpu,coreIndex=3,cpuIndex=0,host=<pc>,reading=cpu_core_clock,sensor=cpu,source=lhm,unit=mhz value=5225.5 <time>
```

- **Measurement** `wtf_sensor`, for every hardware reading (next to the `wtf_*` measurements 1.x
  already writes: annotations, benchmarks, downtime).
- **Field** `value`, a float. Readings without a finite number (and text readings) are not written.
- **Tags**, the reading's identity:

| Tag | Values | Notes |
|---|---|---|
| `host` | the PC's name | Added by Telegraf, as in 1.x; one PC per value. |
| `component` | `cpu`, `gpu`, `board`, `memory`, `dimm`, `drive`, `system`, `network`, `addon`, `psu`, `battery`, `other` | |
| `sensor` | `cpu`, `gpu[0]`, `dimm[1]`, `drive[C:]`, `nic[ethernet]`, ... | One device; the index or id is in the name. |
| `reading` | `cpu_core_clock`, `gpu_power`, `board_voltage`, ... | The quantity, from the equivalence table. |
| `unit` | `celsius`, `volt`, `ampere`, `watt`, `rpm`, `mhz`, `percent`, `bytes`, `bytes_per_second`, `ms`, `s`, `fps`, `count`, `none` | Fixed per reading; values are converted to it (MB and GB to bytes, MB/s to bytes per second). |
| `source` | `lhm`, `hwinfo` | Which source measured it. |
| instance tags | `coreIndex`, `thread`, `logicalIndex`, `cstate`, `ccd`, `cpuIndex`, `gpuIndex`, `gpuKind`, `chip`, `fan`, `lane`, `engine`, `instance`, `lhmSensor`, `rail`, `probe`, `header`, `dimmSlot`, `driveId`, `op`, `nicName`, `addonVendor`, `process`, `hwinfoReading` | Only where the reading has them; they tell instances of one quantity apart. `hwinfoReading` (HWiNFO's id of the reading) only where a sensor lists two different readings under one name. |

Tags are written sorted by key, and empty tags are left out. `Wtf.Core.LineProtocol` is the code;
its tests check the reference machine's readings from both sources.

## Why this shape

- **Series count.** InfluxDB's cost is the number of series (measurement plus tag set). A series
  here is one quantity on one PC, as in 1.x: the reference machine has about 420 per source, so
  ten PCs are a few thousand series, small for InfluxDB 1, 2 and 3. Tags that never change within
  a series (`unit`, `component`) add no series. A reading has the same series whatever its value.
- **Several PCs.** `host` separates them, as in 1.x; a dashboard's PC list is
  `SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"`.
- **Queries.** A panel selects by `reading` (and `host`) and groups by the instance tags:
  `SELECT mean("value") FROM "wtf_sensor" WHERE "host" =~ /^$host$/ AND "reading" = 'cpu_core_clock' AND $timeFilter GROUP BY time($__interval), "coreIndex"`.
  InfluxDB 1 and 2 find those series through the tag index; InfluxDB 3 stores the measurement as
  one table with a column per tag key, 28 on the reference machine (a test keeps them few).
- **One source per PC.** A PC is set up for LHM (open source, lighter, no time limit; the
  default) or HWiNFO (the most complete readings; freeware, its free version's shared memory stops
  after 12 hours), and the collector reads that one. Running both would double the polling, put two
  programs on the board's embedded controller and SMBus at once, and need a rule for which value
  to keep. A panel groups by the instance tags and ignores `source`, so two sources of one quantity
  would be blended into one line: should two ever report one quantity, the collector writes only
  the PC's source (`Wtf.Core.SourceSelection`). Another program writing `wtf_sensor` for the same
  PC breaks this rule. With LHM on AMD Zen 4 and Zen 5, core VID is left out: LHM misreads it
  ([sensor mapping](sensor-mapping.md#core-vid)).
- **A change of source** (HWiNFO to LHM) starts new series that differ only in `source`; as the
  two do not overlap in time, a panel grouped by the instance tags draws them as one line.
- **Size.** One line per reading, about 140 bytes before compression; a sample of the reference
  machine is about 58 KB, the same order as 1.x's `hwinfo` lines.

A measurement per component with a field per reading was considered: fewer lines, but the
instance tags differ between readings of one component, so the lines barely group, and every query
across components (the transition dashboards, alerts) gets harder.

## The collector

`Wtf.Collector run --source lhm|hwinfo` is a Telegraf `execd` input with `signal = "STDIN"`:
each line Telegraf writes to it asks for one gather. A gather reads every sensor of the PC's source, maps the
readings, and writes one `wtf_sensor` line per reading and one `wtf_collector_health` line, all
stamped with the gather time; Telegraf adds `host`. Errors go to standard error, which Telegraf
logs, each once per run; a hardware item that fails is reported and skipped, never the end of the
run. It ends when Telegraf closes its input.

```text
wtf_collector_health,source=lhm readings=452i,errors=0i,poll_ms=309 <time>
```

`readings` is what the source reported, `errors` the hardware errors of that gather, `poll_ms` how
long it took (on the reference machine about 300 ms with LHM after the first gathers, slow hardware
buses dominating it; about 10 ms with HWiNFO, which polls the hardware itself).

**HWiNFO** is read from its shared memory (Settings > "Shared Memory Support"), copied in one piece
while holding HWiNFO's mutex, every offset checked against the block. No lines are written, and the
reason goes to the log once, when the block is missing, marked DEAD (HWiNFO closed, or the free
version's 12-hour limit), or not updated for a minute (HWiNFO hung or paused): an old value written
as current would draw a flat line where there should be a gap. A sensor can list two different
readings under one name (an NVIDIA GPU's `GPU Core (NVVDD) Output Power`, a WireView's fault
flags); 1.x stored one series for both, so one of them was lost. The one with the lowest HWiNFO id
keeps the key, continuing its 1.x series, and each other gets `hwinfoReading=<id>`.

With `--profile-out <file>` the collector also writes the PC's **2.0 profile**: every reading it
writes (key, component, sensor, reading, unit, source, tags, and the source's own names), rewritten
whole when the set changes. The dashboard generator reads it to decide which panels and lines a PC
gets, as it reads the 1.x hardware profile today.

Checked 2026-12-15 on the reference machine, elevated: with LHM under the pinned Telegraf
(1.40.4), 452 readings per gather, no errors, every line parsed; with HWiNFO, its 459 readings, the
seven listed twice under one name told apart.

## Transition: reading 1.x history

After the upgrade, 1.x history stays in `hwinfo`, and the dashboards read it alongside `wtf_sensor`
so a time range across the upgrade has no gap.

- **The transition map** of a PC (`Wtf.Collector map-profile --profile <hardware-profile.json>
  --out <transition-map.json>`; `Wtf.Core.TransitionMap`) lists each row of its 1.x hardware
  profile (`sensorName`, `readingName`, field) with its 2.0 identity (`reading`, `sensor`, tags) and
  the conversion into the 2.0 unit (`value * factor + offset`: MB to bytes, MB/s to bytes per
  second, Fahrenheit to Celsius). `examples/transition-map.json` is the reference machine's; a test
  keeps it in step with the mapper.
- **One query per line** reads both measurements, as two subqueries:

  ```sql
  SELECT mean("v") FROM
    (SELECT "value" AS "v" FROM "wtf_sensor" WHERE "host" =~ /^$host$/ AND "reading" = 'cpu_core_clock' AND "coreIndex" = '0' AND $timeFilter),
    (SELECT "clock" * 1 + 0 AS "v" FROM "hwinfo" WHERE "host" =~ /^$host$/ AND "sensorName" = '...' AND "readingName" = 'Core 0 Clock (perf #1)' AND $timeFilter)
  WHERE $timeFilter GROUP BY time($__interval) fill(none)
  ```

  InfluxDB 1, 2 and 3 all run it (checked 2026-12-15 on the pinned servers), but return one
  series per measurement, so the query's line comes back in two parts with the same name.
- **A Merge transformation per query** (filtered to that query) joins the two parts into one line.
  Grafana applies transformations in the browser; checked with Grafana 13.3.2's own frames for
  such a query and its own transformation code (`@grafana/data` 13.3.2): each query's two parts
  become one line, sorted by time, its name kept, the queries kept apart.

Once a PC has no 1.x data left in the range anyone looks at, its dashboards can be generated
without the 1.x subqueries.

## Changing the schema

A new instance tag, unit or component is a change to this contract: update this page, the mapping,
and the tag-count test in `LineProtocolTests`, and keep existing tags and values unchanged so
stored history keeps matching the dashboards.
