# 2.0 data model: how readings are stored

This is reference material for people who write their own queries or work on the code. To just look at your data, use the
[dashboard](dashboard.md).

2.0 stores every hardware reading the same way, whichever source measured it (LibreHardwareMonitor or HWiNFO). This page is
the storage contract: the collector (the program that reads the sensors) writes it, and the dashboards, alerts, benchmarks
and case display read it. Which 1.x reading becomes which 2.0 reading is in the [sensor mapping](sensor-mapping.md). The
1.x `hwinfo` measurement is never deleted or rewritten by an upgrade.

- [Query your data](#query-your-data): measurements, tags, common readings and examples.
- [One measurement, one field](#one-measurement-one-field): the 2.0 format in detail.
- [The collector](#the-collector), [game readings](#game-readings), [hardware profile](#the-20-hardware-profile),
  [dashboard](#the-20-dashboard), [1.x history](#transition-reading-1x-history).

## Query your data

Words used here: a **measurement** is a table in InfluxDB. A **tag** is a label stored with a value, which you can filter
and group by. A **field** is the value itself.

### Measurements

| Measurement | What it holds | Tags | Fields |
|---|---|---|---|
| `wtf_sensor` | every hardware reading (2.0) | `host`, `component`, `sensor`, `reading`, `unit`, `source`, [instance tags](#one-measurement-one-field) | `value` |
| `wtf_collector_health` | one point per collection, how it went (2.0) | `host`, `source` | `readings`, `written`, `errors`, `poll_ms`, `state` |
| `wtf_annotation` | [change and note markers](annotations.md#data-format) | `host`, `category`, `kind` | `title`, `text` |
| `wtf_benchmark`, `wtf_benchmark_span` | [benchmark sessions](benchmarks.md#data-format) | `host`, `benchmark`, `session`, `status` | results; `title`, `text`, `time_end` |
| `wtf_downtime` | times the PC was off or asleep | `host`, `kind` | `title`, `text`, `time_end` |
| `wtf_collection_pause` | pauses from the tray | `host`, `scope` | `title`, `text`, `time_end` |
| `wtf_pc`, `wtf_pc_key` | [which PC a name belongs to](#which-pc-is-this) | `host` | `id`, `platform`, `os_name`, `hardware`, `model`, `version`; `key`, `created` |
| `hwinfo` | 1.x hardware readings | `host`, `sensorName`, `readingName` and more | one per kind of value (`temp`, `volt`, `current`, `other`, ...) |

Windows counters and events come from Telegraf's own inputs (for example `cpu`, `mem`, `diskio`, `win_cpu`, `win_eventlog`,
and `nvidia_smi` on a PC with an NVIDIA GPU).

### Common readings

The `reading` tag names the quantity. These are common ones in `wtf_sensor`; which ones a PC has depends on its hardware and
sensor source.

| What | `component` | `reading` | `unit` |
|---|---|---|---|
| CPU temperature | `cpu` | `cpu_package_temperature` | `celsius` |
| CPU power | `cpu` | `cpu_package_power` | `watt` |
| CPU load | `cpu` | `cpu_total_usage` | `percent` |
| GPU temperature | `gpu` | `gpu_temperature` | `celsius` |
| GPU hot spot | `gpu` | `gpu_hot_spot_temperature` | `celsius` |
| GPU power | `gpu` | `gpu_power` | `watt` |
| GPU load | `gpu` | `gpu_core_usage` | `percent` |
| GPU memory used | `gpu` | `gpu_memory_used` | `bytes` |
| Motherboard 12 V rail | `board` | `board_voltage`, with the tag `rail` = `12v` | `volt` |
| Memory load | `system` | `system_memory_load` | `percent` |
| Drive temperature | `drive` | `drive_temperature` | `celsius` |
| Game frame rate | `other` | `framerate_presented_avg`, with the tag `process` | `fps` |

### Example queries

[Build your own dashboards](own-dashboards.md) shows how to get the query for each of your own sensors. The examples are InfluxQL. Replace `MY-GAMING-PC` with your PC's name as the `host` tag has it (upper and lower case count).

Which PCs send data, and which readings there are:

```sql
SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"
SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "reading"
```

GPU temperature over the last hour, one line per GPU:

```sql
SELECT max("value") FROM "wtf_sensor" WHERE "host" = 'MY-GAMING-PC' AND "reading" = 'gpu_temperature' AND time > now() - 1h GROUP BY time(1m), "sensor" fill(null)
```

The lowest value of the motherboard's 12 V rail per minute:

```sql
SELECT min("value") FROM "wtf_sensor" WHERE "host" = 'MY-GAMING-PC' AND "reading" = 'board_voltage' AND "rail" = '12v' AND time > now() - 1h GROUP BY time(1m) fill(null)
```

In a Grafana panel, one line per CPU core:

```sql
SELECT mean("value") FROM "wtf_sensor" WHERE "host" =~ /^$host$/ AND "reading" = 'cpu_core_clock' AND $timeFilter GROUP BY time($__interval), "coreIndex"
```

Group by the tags that tell instances apart (`sensor`, `coreIndex`, ...), or several instances are mixed into one line.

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
| `host` | the PC's name | Added by Telegraf, as in 1.x; one PC per value. It is the Windows DNS host name, in its own case and in full, or the name [chosen in setup](#which-pc-is-this), and InfluxDB tells `gaming-pc` from `GAMING-PC`: the scripts that write or query it spell it the same way, not as `%COMPUTERNAME%` does (usually capitals, at most 15 characters). |
| `component` | `cpu`, `gpu`, `board`, `memory`, `dimm`, `drive`, `system`, `network`, `addon`, `psu`, `battery`, `other` | |
| `sensor` | `cpu`, `gpu[0]`, `dimm[1]`, `drive[C:]`, `nic[ethernet]`, ... | One device; the index or id is in the name. |
| `reading` | `cpu_core_clock`, `gpu_power`, `board_voltage`, ... | The quantity, from the equivalence table. |
| `unit` | `celsius`, `volt`, `ampere`, `watt`, `rpm`, `mhz`, `percent`, `bytes`, `bytes_per_second`, `ms`, `s`, `fps`, `count`, `none` | Fixed per reading; values are converted to it (MB and GB to bytes, MB/s to bytes per second). |
| `source` | `lhm`, `hwinfo` | Which source measured it. |
| instance tags | `coreIndex`, `thread`, `logicalIndex`, `cstate`, `ccd`, `cpuIndex`, `gpuIndex`, `gpuKind`, `chip`, `fan`, `lane`, `engine`, `instance`, `lhmSensor`, `rail`, `probe`, `header`, `name`, `dimmSlot`, `driveId`, `op`, `nicName`, `addonVendor`, `process`, `hwinfoReading` | Only where the reading has them; they tell instances of one quantity apart. `hwinfoReading` (HWiNFO's id of the reading) only where a sensor lists two different readings under one name. |

How tags are written (line protocol, InfluxDB's text format):

- Tags are sorted by key, and empty tags are left out.
- A comma, equals sign or space in a tag takes a backslash; nothing else is escaped, because Telegraf keeps every other
  backslash as it is (checked on the pinned 1.40.4: `a\b` doubled would be stored as `a\\b`).
- A tag that line protocol cannot carry unchanged (a line break or another control character, a trailing backslash, half of
  a surrogate pair) is not altered into another series: that reading is not written, and the log says why.
- Times are in nanoseconds, 1677 to 2262.

`Wtf.Core.LineProtocol` is the code; its tests parse the reference machine's readings from both sources, and every escaping
case, with the pinned Telegraf and compare what it holds.

The scripts that write annotations and benchmarks (`ConvertTo-LineProtocol` in `Influx.psm1`) follow the same rules, and one table of
cases is run through both (`tests/fixtures/line-protocol-cases.json`). They also write text fields, which keep everything:
a line break in a note stays in it, because InfluxDB 1, 2 and 3 and Telegraf read a line break between quotes as text
(checked on 1.13.2, 2.10.3, 3.12.4 and 1.40.4). InfluxDB 3 alone refuses a tag with a backslash right before a comma or a
space; the others store it.

## Which PC is this

The tag `host` is the key of all data: the name people see in the dashboards. Two PCs with one name would mix their data, and a
PC that is installed afresh would start again from nothing. So each install also has a hidden ID, and the database says whose
name is whose. This section is the contract for every setup, on Windows and on Linux;
[`tests/fixtures/pc-identity.json`](../tests/fixtures/pc-identity.json) holds its cases, and each setup passes all of them. The
file's `schemaVersion` is raised whenever a rule, an answer or a field changes, and each setup's tests name the one they were made
for, so a change is noticed.

**Capitals and white space** mean those of ASCII everywhere in this section: only A to Z and a to z change into each other, and
white space is the space, tab, line feed, carriage return, form feed and vertical tab. Every other character stays as it is and
is compared as it is (an accented letter written as one character and as two are different). So all languages give one answer.

### The registration: `wtf_pc`

| | Type | What it holds |
|---|---|---|
| tag `host` | | the name the PC's data is stored under |
| `id` | text | the **PC ID**: a random UUID (version 4) in lowercase, made at install and kept in the install's settings |
| `platform` | text | `windows` or `linux` |
| `os_name` | text | the system's own name of the PC, which can differ from `host` |
| `hardware` | text | the [hardware mark](#the-hardware-mark): 64 hexadecimal digits in lowercase; empty on a PC without a usable hardware ID, and when the key could not be read |
| `model` | text | CPU and GPU, for people: `<CPU>; <GPU>`; empty when neither is known |
| `version` | text | the version of this program |

**Every field is always written**, also when it is empty. Telegraf drops a point that only has a field more than the one before it, so
a model that is found later would otherwise wait for a day. Readers treat an empty text and a missing field the same: not known.

Every install, upgrade and hardware rescan writes it. The collector service writes it again within 10 minutes of starting, and then
once a day, so that it does not expire with the data (Windows: Telegraf reads the lines from `pc-registration.lp` every 10 minutes
and drops what it sent in the last 24 hours). The latest point for a `host` and `id` counts. Registrations of one ID under several names
are one PC that was renamed: only the newest of them can be continued without naming it.

Data from before this existed has no registration. It is left as it is, and nothing is moved between names.

**An install that fails** after it wrote the registration, and is undone, keeps the ID and the name it used where only an
administrator can change them (Windows: `HKLM\SOFTWARE\wintelefluxana\Pc`, values `PendingId` and `PendingName`). The next try takes the ID
for its own, unless the install that is there has one, or goes by another name than the kept one. The ID is removed once an install
works, and by an uninstall.

### The hardware mark

It recognises a PC after a reinstall, and is useless outside the database it is in: an HMAC-SHA-256 with a random key that is
stored in the same database, written as 64 hexadecimal digits in lowercase.

**The key** is in the measurement `wtf_pc_key`: tag `host` (the PC that wrote it), fields `key` (32 random bytes as 64
hexadecimal digits in lowercase) and `created` (integer: when it was made, in nanoseconds since 1970 UTC).

- A setup that finds none makes one, writes it, and reads again after a moment (Windows: 1.5 seconds).
- Of several keys the one with the smallest `created` is **the** key; of two made in the same nanosecond, the smaller text.
  So installs that each made one at the same moment choose the same. A key in capitals is made lowercase first. One that is not
  exactly 64 hexadecimal digits, or whose `created` is missing or negative, does not count.
- New marks are made with the key. A PC is compared under **every** key in the database, so a mark made with the one that lost
  is still found.
- Each install writes the key again together with its registration, with the same `created`, so it does not expire either.
- A setup that cannot read the database makes no key, and registers without a mark.

**The message** that is hashed, in UTF-8, lines separated by one line feed and none at the end:

1. When the system's UUID is usable: `wtf-pc-v1`, `uuid`, the UUID. Windows: `UUID` of `Win32_ComputerSystemProduct`; Linux:
   `/sys/class/dmi/id/product_uuid` (root only). Trim spaces and braces, make it lowercase. It must have the form of a UUID.
   Systems read its first three groups in one byte order or the other, so also take the text with the bytes of each of these
   groups reversed (`4c4c4544-0051-3610-...` and `44454c4c-5100-1036-...`), and use the smaller of the two texts.
2. Otherwise, when the mainboard's serial number is usable: `wtf-pc-v1`, `board`, vendor, product, serial number. Windows:
   `Manufacturer`, `Product`, `SerialNumber` of `Win32_BaseBoard`; Linux: `board_vendor`, `board_name`, `board_serial`. Of each
   text: runs of white space become one space, trim, make a to z uppercase (`ß` and `é` stay). Vendor and product may be empty.
3. Otherwise the PC has no mark.

**No mark says nothing.** When a registration or this PC has none (or something that is not exactly 64 hexadecimal digits in
lowercase), nobody can tell whether the hardware is the same: it is neither the same nor another PC.

**Placeholders count as empty**, as they are the same on thousands of PCs:

- a UUID whose 16 bytes are all the same (all zeros, all F), `03000200-0400-0500-0006-000700080009`,
  `12345678-1234-5678-90ab-cddeefaabbcc` and `01234567-89ab-cdef-0123-456789abcdef`. The first is compared after choosing the
  smaller text: `00020003-0004-0005-0006-000700080009`;
- a serial number that, with only its letters A to Z and digits kept, has fewer than 4 characters or the same one throughout, is
  a part of `0123456789` or `1234567890`, or is one of `NONE`, `DEFAULTSTRING`, `TOBEFILLED`, `TOBEFILLEDBYOEM`, `SERIALNUMBER`
  (also after `SYSTEM`, `BASEBOARD`, `BOARD` or `CHASSIS`), `NOTAPPLICABLE`, `NOTSPECIFIED`, `NOTAVAILABLE`, `NOTDEFINED`,
  `NOTSET`, `UNKNOWN`, `INVALID`, `EMPTY`, `BLANK`, `NULL`, `UNDEFINED`, `OEM`.

### Looking PCs up

- **Registrations and keys:** all points of `wtf_pc` and `wtf_pc_key`, by `host`.
- **Names with data:** the values of the tag `host` of `wtf_sensor`, `hwinfo`, `wtf_collector_health` and `internal_agent`.
- **When a PC sent last:** the time of the last `readings` of `wtf_collector_health`, and of the last `metrics_gathered` of
  `internal_agent`; the later of the two. The time of a registration does not say that a PC is running.
- **How far back:** everything, except with InfluxDB 3, which refuses a query that would open too many files. There a setup asks for
  registrations and keys of the last 365 days, and for names and last values of 30 days. Only when the error says that it is the limit of
  files, it asks for less: 90, 30, 7, 3 and 1 days, or 14, 7, 3 and 1. Setup says how many days it was: a PC that sent nothing
  in them does not exist for it.
- **A login that cannot read** is one whose query of the data itself is refused. InfluxDB 2 answers `SHOW MEASUREMENTS` of a write-only
  token with an empty list, and the next query with "database not found".
- **Before it continues a PC that is running**, without somebody to ask and with the same hardware, a setup waits: after an uninstall,
  a PC's own last values look the same. It looks again every few seconds (Windows: 10). As soon as there is a newer value, something
  still sends, and it stops. When the last value is more than 2 minutes old, or nothing new came for 2 minutes, it goes on. A look that fails
  says nothing. A collector that sends less often than every 2 minutes is not noticed.

### Names

A name that people give, and one that is continued, has 1 to 64 characters: letters, digits, `-`, `_` and `.`, and starts and
ends with a letter or a digit. Letters and digits of every language are allowed: Unicode's classes L (letters), M (combining
marks, such as the accent in `e` + U+0301) and N (numbers, also `²` and `Ⅷ`), within the basic plane (up to U+FFFF). A name
starts with one of L or N, and ends with one of L, M or N. The system's own name is used as it is when nobody is asked, as before,
and so is the name of an install that is there.

InfluxDB tells capitals apart, and two accented letters that only look the same. Setup does so too for an install that is
there: only the exact spelling is its name. A **new** name, and a proposed one, is also taken when it differs from a known one in
capitals only. A PC that is continued keeps the stored spelling.

The **proposed name** is the system's own when it is free (each character a name cannot have becomes a hyphen, one outside the basic
plane a single one; then everything that cannot start or end a name is cut off; `pc` when nothing is left). Otherwise it is that
name with a hyphen and the first four characters of the PC ID: `steamdeck-7f3a`. While that is taken too, it gets a fifth
character, and so on. A long name is cut so that the result has 64 characters at most.

### What is shown

Whoever can write to the database can put any text into it, and a setup runs with administrator rights. Before people see
`model`, or a CPU or GPU of the data, runs of white space, control and format characters (Unicode's classes C and Z) become one
space, and the text is trimmed and cut at 120 characters. `platform` is shown as Windows, Linux or "another system".

### The decision

"Running" means that values for a name arrived in the last 2 minutes; those under the name of the install on this very PC do not
count. A platform other than `windows` and `linux` counts as another one, and a registration without a usable name or ID does not
count: its name counts only when there is data under it. Times are compared in whole microseconds.

| What setup finds | With somebody to ask | Unattended |
|---|---|---|
| the ID of this install, registered or not | goes on with its name | the same |
| an install from before IDs, and nobody registered exactly its name | registers the name silently | the same |
| the same, and this very PC registered it (an ID that was lost) | goes on with that ID | the same |
| the same hardware and platform | asks; "continue" preselected, unless that PC is running | continues, unless it is running |
| the same, under several names | asks; the system's own name preselected, else the newest | continues the one with the system's own name, else stops |
| the same hardware, another platform | asks; "keep them apart" preselected | stops |
| the name registered by other hardware (both have a mark, and they differ) | asks; the proposed name preselected | stops |
| the name registered, and no mark on one side | asks; "continue" preselected when CPU and GPU and the platform match and it is not running | stops |
| data under the name that was never registered | asks; "continue" preselected when its CPU and GPU match and it is not running | stops |
| a PC without a hardware mark, and other PCs in the database | lists them too; "new" preselected | registers the name when it is free |
| nothing of this | registers the system's own name | the same |
| the look-up failed, and no install is here | asks for a name; the proposed name preselected | stops, and says why |

- **An install that has its ID** never stops. Setup warns when another ID registered exactly its name in the last 3 days, or when
  only other IDs did: both mix their data.
- **An ID without an install** (kept from an install that failed after it registered) goes on with the name that ID registered,
  the one that sent or registered last of several. When the database does not know it, the PC is a new one with that ID.
- **Continuing** takes over the name and its ID, in the stored spelling. Of several IDs of one name the one registered last counts, and
  of two registered at the same time the smaller one.
- **PCs are listed** with the one that sent or registered last first; of two with the same time, or none, by name (its UTF-16 code
  units). Those with this platform come before the others, and PCs of the name that was looked for before all others, the exact
  spelling first.
- **A given PC to continue** (`-ContinuePc`, `--continue-pc`) is continued whatever its hardware is, also while it is running
  (setup says so). It must be in the database, registered or with data. Capitals do not matter, unless the database has the name in
  several spellings and none is the one given: that stops.
- **A given name** (`-PcName`, `--pc-name`) is registered when it is free. It is continued when this PC had it: when its own ID
  registered it, or when the same hardware and platform did and is not running. It never takes another PC's name, or one that
  nobody can tell about: that stops, and says which option does.
- **CPU and GPU match** when at least one of them is named and none differs. Data names them by themselves; of a registration's `model`,
  each part between semicolons has to be this PC's CPU or GPU. Names are compared in this order: make them lowercase; `(r)`, `(tm)`,
  `(c)` and every character outside ASCII become a space; cut off ` @` and what follows, and the words `with radeon` and what
  follows; take out the core count (`8-core`); then compare the words of a to z, 0 to 9 and `.` that are left, without `amd`, `ati`,
  `intel`, `nvidia`, `corporation`, `cpu`, `processor` and `graphics`.
- **A login that cannot read** leaves the database unchecked: setup says so, and goes on with the install's own name, a given
  one, or the system's. `-ContinuePc` stops.
- **A look-up that failed** although the login can read is tried once more. An install that is there goes on, with a warning, and so
  does a given name. A new one without somebody to ask, and `-ContinuePc`, stop.

### The answer

The fixture's cases give what is known here and what the database holds, and name these fields of the answer:

| Field | What it says |
|---|---|
| `action` | `keep` (go on with the install's name and ID), `register` (write this name with this ID), `continue` (take over this name and ID), `ask`, `stop` |
| `reason` | see below |
| `name`, `id` | what this PC's data gets; with `ask` and `stop`: the proposed name, and the ID it would get |
| `options` | with `ask` and `stop`: the names of the PCs that can be continued, in the order in which they are listed |
| `selected` | with `ask`: the preselected one of `options`; null: the new name |
| `running` | the names among `options`, or the one that is continued, that are running |
| `checked` | false when the database was not searched |
| `shared` | with `keep`: another ID registers this name too (see above) |

| `reason` | |
|---|---|
| `own-id` | the ID of this install, or one of its names |
| `upgrade` | an install from before IDs registers its name |
| `new` | the database knows neither this PC nor its name |
| `given` | the name or PC was given |
| `same-hardware`, `other-platform`, `no-hardware-id` | as in the table |
| `name-taken` | registered by other hardware |
| `unregistered-data` | the name is in the database, and nobody can tell whose it is: never registered, or registered with no mark on one side |
| `still-running`, `several` | the same hardware, and why it is not continued unattended |
| `not-found` | the PC to continue is not in the database, or in several spellings; `options`: those that are |
| `bad-name` | the given name is not allowed |
| `not-checked` | no login can read the database |
| `look-up-failed` | the login can read, and the look-up failed |

## The collector

`Wtf.Collector run --source lhm|hwinfo` is a Telegraf `execd` input with `signal = "STDIN"`: each line Telegraf writes to
it asks for one gather (one round of reading).

- A gather reads every sensor of the PC's source, maps the readings, and writes one `wtf_sensor` line per reading and one
  `wtf_collector_health` line; Telegraf adds `host`.
- A `wtf_sensor` line is stamped with when its value was observed: LHM's at the gather (it reads the hardware then),
  HWiNFO's with the poll time of HWiNFO's table.
- HWiNFO stamps its table in whole seconds, so polled faster than it updates, a gather often finds the table it already
  wrote: that writes no `wtf_sensor` lines and is not an error.
- A table older than the last one written, or more than 2 s ahead of the clock, is not written either (the log says why);
  when the clock is set back, writing continues from the new time.
- The health line is stamped with the gather time.
- Errors go to standard error, which Telegraf logs: each once, then at most once an hour while it persists. A hardware item
  that fails is reported and skipped, never the end of the run.
- The collector ends when Telegraf closes its input.

```text
wtf_collector_health,source=lhm readings=452i,written=452i,errors=0i,poll_ms=309,state="ok" <time>
```

| Field | |
|---|---|
| `readings` | what the source reported |
| `written` | the `wtf_sensor` lines that gather wrote for it |
| `errors` | the errors of that gather: the source's own, plus readings it reported that were not written (one of several sharing an identity, or a tag line protocol cannot carry) |
| `poll_ms` | how long it took (on the reference machine about 300 ms with LHM after the first gathers, slow hardware buses dominating it; about 3 ms with HWiNFO, which polls the hardware itself) |
| `state` | `ok` (written), `repeated` (the same table as the last gather), `out_of_order`, `future`, `failed` (no readings, errors logged) or `empty` |

**HWiNFO** is read from its shared memory (Settings > "Shared Memory Support" in HWiNFO):

- The collector copies the header, then only the bytes its tables use, while holding HWiNFO's mutex (a lock), and checks
  every offset against the copy.
- If HWiNFO holds the mutex for half a second, or ended while holding it (the table may be half written), that poll is
  skipped. If the mutex cannot be opened, the table is copied without it and taken only when two consecutive copies are
  identical.
- Layout versions 1 and 2 are read (2.1 checked); another version is refused with its number.
- No lines are written, and the reason goes to the log, when the block is missing, marked DEAD (HWiNFO closed, or the free
  version's 12-hour limit), or not updated for a minute (HWiNFO hung or paused): an old value written as current would draw
  a flat line where there should be a gap.
- A sensor can list two different readings under one name (an NVIDIA GPU's `GPU Core (NVVDD) Output Power`, a WireView's
  fault flags); 1.x stored one series for both, so one of them was lost. The one with the lowest HWiNFO id keeps the key,
  continuing its 1.x series, and each other gets `hwinfoReading=<id>`.

With `--profile-out <file>` the collector also writes the PC's **2.0 profile**: every reading it writes (key, component,
sensor, reading, unit, source, tags, and the source's own names).

- It is rewritten whole when the set changes: to a new temporary file with an unpredictable name, flushed, then moved over
  the profile, so a failed write keeps the previous one.
- The path must be absolute with no link or junction in it. When the collector runs as SYSTEM or elevated, its folder must
  be administrators-only (as the installer makes the data folder); otherwise the log says why and the profile is not
  written.
- The dashboard generator reads it to decide which panels and lines a PC gets; before the collector has run, the
  [2.0 hardware profile](#the-20-hardware-profile) is built from the scan below.

With `--choices <file>` the collector does not write the readings whose id is in that file's
`notCollected` ([which sensors are collected](sensor-choices.md), also the file's format and the ids).
It reads the file once, when it starts. Its profile still lists those readings, so they can be turned
on again; `readings` in the health line counts them, `written` does not. A file that is not there
means nothing is off; one that cannot be read or is not valid is said in the log and every reading is
collected. `New-TelegrafConfig.ps1` always passes `<DataDir>\sensor-choices.json`. The scan below
takes no choices: it lists what there is to choose from.

Checked 2026-12-15 on the reference machine, elevated: with LHM under the pinned Telegraf
(1.40.4), 452 readings per gather, no errors, every line parsed; with HWiNFO, its 459 readings, the
seven listed twice under one name told apart.

### The scan

`Wtf.Collector profile --source lhm|hwinfo --out <file> [--seconds 5]` lists the PC's readings once, without the collector
having run: the installer uses it to decide what a PC gets.

- It reads the source about once a second for `--seconds` (1 to 120; at least twice) and writes every reading seen in any
  poll.
- The format is the profile's, with three additions: `"kind": "scan"` at the top (the collector's profile has no `kind`);
  `processReadings`, the kinds of [game readings](#game-readings) this source can have without a game running (all 23 with
  LHM, none with HWiNFO, which lists them itself); and `hasValue` on each reading, true when any poll gave it a finite
  value.
- It leaves out what the collector leaves out, by the same code (core VID on AMD Zen 4 and Zen 5 with LHM, a second reading
  under one identity, tags line protocol cannot carry).
- It writes the file under the profile's rules above: an absolute path, and an administrators-only folder when run elevated.
- It exits 0 only when at least one reading was read and the file written; polls that failed are then warnings on standard
  error. Otherwise it exits 1 with one line on standard error and creates or replaces nothing; bad arguments exit 2 with the
  usage.
- Give it its own file, not the collector's `--profile-out`: a running collector rewrites that only when its readings change.

```json
{
  "schemaVersion": 1,
  "kind": "scan",
  "generatedUtc": "2026-12-27T12:00:00.0000000+00:00",
  "readings": [
    {
      "metricKey": "Cpu|cpu|cpu_core_clock|Mhz|coreIndex=0|cpuIndex=0",
      "component": "cpu",
      "sensor": "cpu",
      "reading": "cpu_core_clock",
      "unit": "mhz",
      "source": "lhm",
      "tags": { "coreIndex": "0", "cpuIndex": "0" },
      "sourceSensorName": "<cpu name>",
      "sourceReadingName": "Core #1",
      "hasValue": true
    }
  ]
}
```

### How often, and the tray

**Gather rate.** Telegraf writes one line, so one gather, per collection interval (`-Interval`, default 10s): a 2.0 PC
reports each sensor about every ten seconds, where the 1.x plugin polled the hardware every second. With `--source hwinfo`
the readings are as fresh as HWiNFO's own polling: the collector copies the shared-memory block, it does not poll the
hardware itself.

**The tray** watches the 1.x plugin's `internal_gather` lines (`alias = hwinfo`), and in collector mode the collector's own
health line (`wtf_collector_health`), which the generated configuration also writes to the tray's status file
([what the tray shows](tray.md#what-it-shows)). How the collector is installed is in
[installation](installation.md#the-collector).

### Game readings

A game's frame rate and frame times are readings with the tag `process`. HWiNFO gives them itself, in its
PresentMon sensor. LibreHardwareMonitor has none, so with that source the collector runs Intel's PresentMon and makes the
same 23 readings, with the same `sensor`, `reading` and `unit`; only `source` differs (`lhm`).

```text
Wtf.Collector run --source lhm --presentmon "C:\Program Files\wintelefluxana\presentmon\PresentMon.exe"
```

- **With LibreHardwareMonitor only.** `--presentmon` with `--source hwinfo` is refused. The installer passes it unless game
  readings are turned off (`-PresentMon:$false`, or **Gaming panels** in setup and settings); the choice is recorded and an upgrade keeps it. If
  every game reading is in `--choices`, PresentMon is not started.
- **What is started.** A local file named `PresentMon.exe`, signed by Intel Corporation, in a folder only administrators can change. It is
  checked before each start. It runs with the collector's account but without its privileges, except the one that lets it
  read other accounts' program names (`SeDebugPrivilege`) and the ordinary right to pass through folders. It cannot start other programs, has a
  memory limit of 256 MB, and Windows ends it when the collector ends, however that happens.
- **Its own ETW session,** `wintelefluxana_games`. The collector stops a session of that name left behind by a crash, and never
  another one: HWiNFO's and a benchmark's captures run next to it.
- **When it fails,** the sensors are still written. The log says what is wrong, the health line counts it in `errors`, and PresentMon is tried
  again after 30 seconds, then after longer waits, up to 10 minutes.

**Which programs.** The ones that are not on the list of desktop programs (`dwm`, browsers, launchers, the same list as the tray's), with at least 3
frames a second over the time measured, at most 4 at a time, the ones with the most frames. If a program has more than one swap chain, the
busiest counts.

**Over which time.** Every reading covers the frames since the last gather, at least 1 second and at most 60. HWiNFO's cover about the last second before
it is read. At a 10-second interval a stutter between two gathers is therefore in the lows here, and may be missed by HWiNFO; the averages
are steadier.

**When a frame was.** A frame counts at the time it was handed to Windows (PresentMon's `TimeInQPC`, the PC's performance counter), not when
PresentMon reported it: Windows passes the events on about once a second, so frames come in bursts and not quite in order. A gather therefore
has the frames up to 2 seconds before it, and the readings, which carry the time of the gather, are 2 seconds behind the game.

- **Late frames.** One that comes when its time was gathered already is left out, not counted in a later reading. A few always are:
  PresentMon holds a frame until the next one is shown, so the last one before a pause comes late, and so do the frames of a window that was covered.
- **Too many.** At most 65536 frames are kept, 60 seconds at about 1000 a second. When there are more, the oldest go, and the reading is of the time that is left.
- **A capture that ends.** The frames it gave until then count in the gather for their time. After them there are no readings until PresentMon runs
  again; a last value is not repeated.
- **Sleep.** The performance counter goes on while the PC sleeps, so frames from before it do not count as frames after it.

Frames left out because there were too many, and late ones that were shown, at 3 a second or more, are counted: the log says how many (the same message at most once an hour), and the health line has an error for each such gather. Frames PresentMon itself lost are not
known until it ends; its message is then in the log. So these are readings of a running game, not an exact count of its frames; for that there are [benchmarks](benchmarks.md).

**Presented and displayed.** Presented is every frame handed to Windows, displayed every change of the screen to one of them. PresentMon
is not asked which frames were generated by the driver or a library (its `FrameType`), so the readings do not tell them apart.

**How each is calculated.** HWiNFO does not publish its definitions. These were found by comparing its values with a PresentMon capture of the
same time (2026-12-29), and the same are used here. A percentile is interpolated linearly between the two nearest frames.

| Reading | From the frames' times |
|---|---|
| `framerate_presented_avg` | 1000 / mean time between presents (`MsBetweenPresents`) |
| `framerate_presented_1`, `_0_1`, `_99` | 1000 / the 99th, 99.9th and 1st percentile of it |
| `framerate_presented_1_low`, `_0_1_low` | 1000 / the mean of the longest 1% and 0.1% (at least one frame) |
| `framerate_displayed_*` | the same six, from the time between screen updates (`MsBetweenDisplayChange`) of the frames that were shown |
| `frame_time_presented_avg`, `_99`, `_1`, `_0_1` | the mean, and the 99th, 1st and 0.1st percentile, of the time between frame starts (`MsBetweenAppStart`), in ms |
| `frame_time_displayed_1_high`, `_0_1_high` | the mean of the longest 1% and 0.1% of it, of the frames that were shown |
| `cpu_*`, `gpu_*` busy and wait | the mean of PresentMon's column, in ms |
| `animation_error_avg` | the mean of the error's size, without its sign, in ms |

These lows are not a benchmark's: `fps_1pct_low` there is one value over every frame of the session ([benchmarks](benchmarks.md#which-program-is-measured)).

## The 2.0 hardware profile

The scan (above) becomes the PC's 2.0 hardware profile, `hardware-profile.json` with
`SchemaVersion` 2 (`src/scripts/SensorProfile.psm1`). `install.ps1 -SensorSource` and
`rescan-hardware.ps1` do this ([installation](installation.md#the-collector)); by hand
it is the commands below. The [2.0 dashboard](#the-20-dashboard) is generated from it. The 1.x hardware profile (`SchemaVersion` 0 and 1) and its
readers stay as they are, and each reader refuses the other's file (`Get-ProfileSchemaVersion` tells
them apart). [`examples/sensor-profile-lhm.json`](../examples/sensor-profile-lhm.json) is the
reference machine's with LHM.

```powershell
Import-Module .\scripts\SensorProfile.psm1
$p = New-SensorProfile -ScanPath <scan.json> -HostFacts (Get-SensorProfileHostFact)
Write-SensorProfile -Profile $p -Path <hardware-profile.json>
```

| Property | What |
|---|---|
| `SchemaVersion`, `GeneratedBy`, `GeneratorVersion`, `GeneratedAt` | As in 1.x; `GeneratedAt` is the scan's time (UTC). |
| `ComputerName`, `SystemDrive`, `LogicalProcessors` | Facts about the host, not read from the sensors (`Get-SensorProfileHostFact`). |
| `Source` | `lhm` or `hwinfo`: the one source every reading came from. A scan that mixes them is refused. |
| `Gpus` | Each GPU: `Sensor` (`gpu[0]`), `GpuIndex`, `Name`, `Vendor` (`NVIDIA`, `AMD`, `Intel`, `Unknown`), `Integrated`, `Readings` (how many), `HasPcieCounters`. |
| `Gpu` | The primary GPU (the discrete one with the most readings, else any), with `ShortName` and `NvidiaSmi` (NVIDIA, and `nvidia-smi` answers). On a PC without a GPU its `Sensor` is `null`. |
| `Cpu` | `Name`, `ShortName`, `Vendor` (`AMD`, `Intel`, `Unknown`), from the CPU readings' source names. |
| `PresentMon` | `Enabled`, `State` and `Exclude`, as in 1.x (below). |
| `Readings` | The scan's readings (`metricKey`, `component`, `sensor`, `reading`, `unit`, `source`, `tags`, `sourceSensorName`, `sourceReadingName`, `hasValue`), in ordinal order of `metricKey`, without the per-process ones. |
| `ProcessReadings` | The kinds (`component`, `sensor`, `reading`, `unit`) of the per-process readings (below). |

**PresentMon** (game readings). `Enabled`: the PC has game readings (the scan saw some, or its `processReadings` lists them);
`false` when they are [turned off](#game-readings). `State`: `active` (a game was running), `inactive` (none was) or
`unavailable`.

**ProcessReadings** are the readings with the tag `process`.

- With LibreHardwareMonitor they are the scan's `processReadings`, so the gaming panels are there before a game has run.
- They come and go with the running program, so they are not listed as sensors, and no program name is kept.
- `sensor` is the family, `other[presentmon]`: stored series are `other[presentmon_<process>]`, so a query selects them by
  `component`, `reading`, `unit` and `process`, not by `sensor`.

Shortened:

```json
{
  "SchemaVersion": 2,
  "ComputerName": "MY-GAMING-PC",
  "SystemDrive": "C:",
  "LogicalProcessors": 16,
  "Source": "lhm",
  "Gpu": { "Sensor": "gpu[0]", "GpuIndex": 0, "Name": "NVIDIA GeForce RTX 5090", "ShortName": "RTX 5090",
    "Vendor": "NVIDIA", "Integrated": false, "NvidiaSmi": true, "HasPcieCounters": false },
  "Cpu": { "Name": "AMD Ryzen 7 9850X3D", "ShortName": "Ryzen 7 9850X3D", "Vendor": "AMD" },
  "PresentMon": { "Enabled": false, "State": "unavailable", "Exclude": ["dwm", "explorer"] },
  "Readings": [
    { "metricKey": "Cpu|cpu|cpu_core_clock|Mhz|coreIndex=0|cpuIndex=0", "component": "cpu", "sensor": "cpu",
      "reading": "cpu_core_clock", "unit": "mhz", "source": "lhm", "tags": { "coreIndex": "0", "cpuIndex": "0" },
      "sourceSensorName": "AMD Ryzen 7 9850X3D", "sourceReadingName": "Core #1", "hasValue": true }
  ],
  "ProcessReadings": []
}
```

Its values end up in InfluxQL, so the profile is checked before it is written or used
(`Test-SensorProfile`, as strict as the transition map's check and with the same lists,
`src/scripts/ReadingSchema.ps1`): known components and units, tag keys of letters, digits and `_`,
no control characters, no reading listed twice (keys compared case-sensitively, as InfluxDB compares
tags), and one source. Quotes, slashes and backslashes in names are data and are kept: whatever
builds a query must quote and escape them. The file holds the source's own sensor names, which with
HWiNFO can include drive serial numbers, as the 1.x profile does.

`New-TelegrafConfig.ps1` takes either profile. A 2.0 one gives a config that runs the 2.0 collector
with the profile's source; `-SensorSource` with another source is refused.

## The 2.0 dashboard

`New-SensorDashboard.ps1` makes a PC's dashboard from its 2.0 hardware profile, with the rows of the
1.x dashboard the PC has readings for. `New-CaseDisplayDashboard.ps1` makes the case display from
either profile. The installer and the rescan run both.
[`examples/sensor-dashboard-lhm.json`](../examples/sensor-dashboard-lhm.json) is the reference
machine's with LHM.

```powershell
.\scripts\New-SensorDashboard.ps1 -ProfilePath <hardware-profile.json> -OutFile <dashboard.json> -HostName <PC>
.\scripts\New-CaseDisplayDashboard.ps1 -ProfilePath <hardware-profile.json> -OutFile <case-display.json>
```

Both take `-ChoicesPath`, the sensors and panels to leave out ([sensor choices](sensor-choices.md#dashboard)).

Its default uid is `wintelefluxana-gaming2`, and `wintelefluxana-pc2-<host>` with `-HostName`, so it
never replaces a 1.x dashboard. Its queries (`src/scripts/SensorQuery.psm1`) follow these rules:

- Each names one component, one unit and its readings, and filters by the PC. `source` is not used.
- A line is one reading of one instance: every instance tag the profile knows is in `GROUP BY`. One
  value for several instances is only ever their highest or lowest, never an average.
- Names are data: quoted or escaped, and a name with `$` or `[[` in it is written so that Grafana does
  not fill in a variable.
- PresentMon readings are selected by component, reading, unit and `process`, not by `sensor`.

What gets a panel:

- A panel is made when at least one of its readings had a value in the scan (`hasValue`). The others
  of its readings are in its queries, so they appear once they report.
- Readings none of whose companions had a value get no panel. They are listed by name under **Sensors
  without a value yet**; scan the hardware again once they report.
- Every other reading without a panel of its own is in the collapsed row **All other sensors, by part
  and unit**, under its name in the database.
- There are no PCIe error panels: LHM has no error counters. With HWiNFO as the source, its counters
  are in that last row as plain readings.

## Transition: reading 1.x history

After the upgrade, 1.x history stays in `hwinfo`, and the dashboards read it alongside `wtf_sensor`
so a time range across the upgrade has no gap.

- **The transition map** of a PC (`Wtf.Collector map-profile --profile <hardware-profile.json>
  --out <transition-map.json>`; `Wtf.Core.TransitionMap`) lists each row of its 1.x hardware
  profile (`sensorName`, `readingName`, field) with its 2.0 identity (`reading`, `sensor`, tags) and
  the conversion into the 2.0 unit (`value * factor + offset`: MB to bytes, MB/s to bytes per
  second, Fahrenheit to Celsius). `examples/transition-map.json` is the reference machine's; a test
  keeps it in step with the mapper.
- **The PC's own dashboard with its map** (`New-Dashboard.ps1 -HostName <pc> -TransitionMapPath
  <map>`): each sensor query of the 1.x dashboard becomes one query per 1.x reading of the PC,
  named as in 1.x and in the 1.x unit, that reads both measurements as subqueries:

  ```sql
  SELECT min("v") FROM
    (SELECT "value" AS "v" FROM "wtf_sensor" WHERE $timeFilter AND "host" =~ /^$host$/
       AND "component" = 'board' AND "sensor" = 'board' AND "reading" = 'board_voltage' AND "unit" = 'volt'
       AND "rail" = '12v' AND ("hwinfoReading" = '' OR "source" = 'lhm')),
    (SELECT "volt" AS "v" FROM "hwinfo" WHERE $timeFilter AND "host" =~ /^$host$/
       AND "sensorName" = '<board> (Nuvoton NCT6701D)' AND "readingName" = '+12V')
  WHERE $timeFilter GROUP BY time($__interval) fill(null)
  ```

  - A 2.0 value is converted back into the 1.x unit (`("value" - offset) / factor`), so panels, thresholds and legends stay
    as they were.
  - Every identity tag is constrained (component, sensor, reading, unit, the row's instance tags), so no other series is
    blended in; `"hwinfoReading" = ''` leaves out a second reading HWiNFO lists under the same name.
  - In InfluxDB 3 a condition on a tag that no PC in the database ever sent matches nothing, so the query also takes every
    LibreHardwareMonitor reading: that source never sends this tag. One case is left: on InfluxDB 3, an HWiNFO PC's 2.0 half
    stays empty while no PC in the database has such a second reading.
  - When two 1.x readings map to one 2.0 series (a reading HWiNFO renamed), that series is read once per query, not counted
    twice.
  - A map is checked before use (known fields, components and units, finite numbers, tag keys of letters, digits and `_`,
    no 1.x reading twice); a map that fails is refused with the reasons.
- **InfluxDB returns one series per measurement**, so the line comes back in two parts. Each
  query's panel joins them: a `joinByField` transformation (outer join on time, filtered to the
  query) and a `calculateField` that keeps each row's first value under the query's name. That
  keeps the gaps of `fill(null)` (PC off, collection paused) as gaps. A plain Merge does not: it
  keeps both parts' rows, a null next to each value, which breaks the line when zoomed out. A
  peak over the range (stat, gauge, bar) reads the higher of the two parts' peaks.
- **The GPU dropdown** of a transition dashboard lists the PC's GPUs from its map, by index (the
  `n` of HWiNFO's `GPU [#n]`, which 2.0 carries as `gpuIndex`). It does not depend on what the
  database still holds, so it keeps working after 1.x data ages out.
- **Checked by the integration test** on the pinned InfluxDB 1, 2 and 3 and Grafana: each
  reading of the reference machine gets 10 minutes of 1.x points and then 10 minutes of 2.0
  points; every transition query must read both, and only its own readings' values. Grafana's
  own transformation code (`@grafana/data` at the shipped Grafana version, `tests/grafana-data`)
  then applies each panel's transformations to Grafana's answer: one line per query, unbroken
  across the upgrade.
- **The queries written by hand** read both too:
  - **Share of time throttled or limited:** one line per limiter over both measurements (one
    InfluxQL value cannot span two), and the panel takes the mean of its intervals. So the share is
    of the time with data, and 1.x and 2.0 data count by time, not by number of samples.
  - **Differences** (PCIe error counters, the spread between a WireView's pins) are worked out in
    each measurement on its own and then joined.
  - **Game FPS** is not mapped row by row: a new game has no row. 2.0 games are selected by
    component, reading, unit and `process`, and named as 1.x names them
    (`PresentMon [<process>]`), so a graph draws a game's two lines in one colour. The tables list a
    game once for its 1.x data and once for its 2.0 data; a game's one-value panels pick the one
    played longest. With LibreHardwareMonitor the FPS after the upgrade come from Intel's PresentMon, which
    the collector runs.
  - **SMART failure flags** have a panel of their own, so that a flag set at any time in the range
    shows while remaining life shows the latest value.
  - **Freshness and gaps** read the collector's `wtf_collector_health`.

Benchmark results, incident reports and the diagnostics export read both measurements as well. Benchmarks and incident
reports group by `hwinfoReading` and leave out the second readings themselves, so they work on every InfluxDB. The
All PCs overview and the [alert rules](alerting.md#1x-and-20-pcs) read `wtf_sensor` and
`wtf_collector_health` next to `hwinfo`, for every PC on the server. The case display of an upgraded
PC is the 2.0 one, made from its 2.0 profile. A transition dashboard reads the PC's 1.x names, so it
is a bridge: once a PC has no 1.x data left in the range anyone looks at, it should get a 2.0
dashboard without the 1.x subqueries, before its 1.x retention runs out.

## A benchmark's result

A finished session is one `wtf_benchmark` point (tags `host`, `benchmark`, `session`, `status`; its time is the session's end)
and one `wtf_benchmark_span`. Besides the FPS and the telemetry, its fields say what they are about:

| Field | |
|---|---|
| `app`, `app_source` | the measured program, and how it was chosen: `named`, `capture`, `chosen` or `sampled` ([which one](benchmarks.md#which-program-is-measured)) |
| `telemetry_window` | `drawing`: temperatures, power, clocks, load and the coverage are of the time that program was drawing; `session`, or no such field in older results: of the whole session |
| `telemetry_window_s`, `window_idle_s` | the length of that time, and the seconds without frames in it (gaps over 10 s) |
| `start_ms`, `session_duration_s` | the whole session's, always |

Measuring another program of the session afterwards replaces the point: same tags, same time. On InfluxDB 3, which cannot delete
rows, a field that only the earlier result had is 0, `false` or empty. Counts (`frames`, `stutters`, `samples`, ...) are integers and every
other number is a float, also when a stored result is sent again.

`session.json` has the same results, and next to them `window` (the measured time in UTC) and `candidates` (the recorded
programs: name, frames, seconds, average FPS). These two are for showing only: what a program did is always read from the
capture itself.

## Why this shape

- **Series count.** InfluxDB's cost is the number of series (measurement plus tag set). A series
  here is one quantity on one PC, as in 1.x: the reference machine has about 420 per source, so
  ten PCs are a few thousand series, small for InfluxDB 1, 2 and 3. Tags that never change within
  a series (`unit`, `component`) add no series. A reading has the same series whatever its value.
- **Several PCs.** `host` separates them, as in 1.x; a dashboard's PC list is
  `SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"`.
- **Queries.** A panel selects by `reading` (and `host`) and groups by the instance tags
  ([examples](#example-queries)). InfluxDB 1 and 2 find those series through the tag index; InfluxDB 3 stores the
  measurement as one table with a column per tag key, 28 on the reference machine (a test keeps them few).
- **One source per PC.** A PC is set up for HWiNFO (the most complete readings and the default; freeware, its free
  version's shared memory stops after 12 hours) or LHM (LibreHardwareMonitor: open source, no time limit, fewer readings),
  and the collector reads that one.
  - Running both would double the polling, put two programs on the board's embedded controller and SMBus at once, and need
    a rule for which value to keep.
  - A panel groups by the instance tags and ignores `source`, so two sources of one quantity would be blended into one line:
    should two ever report one quantity, the collector writes only the PC's source (`Wtf.Core.SourceSelection`). Another
    program writing `wtf_sensor` for the same PC breaks this rule.
  - With LHM on AMD Zen 4 and Zen 5, core VID is left out: LHM misreads it ([sensor mapping](sensor-mapping.md#core-vid)).
- **A change of source** (HWiNFO to LHM) starts new series that differ only in `source`; as the
  two do not overlap in time, a panel grouped by the instance tags draws them as one line.
- **Size.** One line per reading, about 140 bytes before compression; a sample of the reference
  machine is about 58 KB, the same order as 1.x's `hwinfo` lines.

A measurement per component with a field per reading was considered: fewer lines, but the
instance tags differ between readings of one component, so the lines barely group, and every query
across components (the transition dashboards, alerts) gets harder.

## Changing the schema

A new instance tag, unit or component is a change to this contract: update this page, the mapping,
the lists in `src/scripts/ReadingSchema.ps1` (a test compares them with the collector's) and the
tag-count test in `LineProtocolTests`, and keep existing tags and values unchanged so stored history
keeps matching the dashboards.
