# wintelefluxana

**Win**dows + **Tele**graf + In**flux**DB + Graf**ana**: ship HWiNFO64 sensor data (plus Windows,
NVIDIA and event-log metrics) from a gaming PC into InfluxDB, and get a Grafana dashboard built
for one job: **figuring out why a game stuttered, crashed or the PC rebooted.**

```
 HWiNFO64 (shared memory)                                   ┌──────────────┐
   └─► hwinfo-telegraf-plugin ─┐                            │   Grafana    │
 Windows perf counters ────────┤                            │  dashboard   │
 Windows Event Log ────────────┼─► Telegraf (service) ──►  InfluxDB 1.x ◄─┘
 nvidia-smi ───────────────────┘      + starlark processor
```

The installer:

- reads the sensors HWiNFO exposes on **your** PC,
- generates a Telegraf config for that hardware, and a Grafana dashboard that only shows panels your hardware supports (one dashboard serves all your PCs: pick one in its **Host** dropdown),
- installs Telegraf as a Windows service that starts at boot.

> [!IMPORTANT]
> The files in [`examples/`](examples/) are the author's **personal, known-working** configuration:
> Ryzen 7 9850X3D, RTX 5090, ASUS ROG STRIX B850-F, 2× DDR5, Samsung 980 PRO, Aqua Computer Octo.
> They're there as a reference, **not** to be dropped onto another machine. HWiNFO sensor and
> reading names differ between CPUs, GPUs, motherboards and HWiNFO versions. Let `install.ps1`
> generate your own files, or follow [Customizing](#customizing) to adapt them by hand.

---

## Contents

- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [What the installer does](#what-the-installer-does)
- [The dashboard](#the-dashboard)
- [Multiple PCs](#multiple-pcs)
- [Customizing](#customizing)
- [Data reference](#data-reference)
- [Performance overhead](#performance-overhead)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)
- [Credits](#credits)

## Prerequisites

This project does **not** install HWiNFO, InfluxDB or Grafana. You need:

| Component | Requirement |
|---|---|
| **Windows 10/11** | PowerShell 5.1 (built in). Administrator rights to install the service. |
| **HWiNFO64** | **Pro license** (the free version turns shared memory off after 12 hours), running in sensors mode. See the settings below. |
| **InfluxDB 1.x** | Reachable from the PC, e.g. the Home Assistant InfluxDB add-on, Docker `influxdb:1.8`, or 1.11+. You need a database and a user with **WRITE** on it; [`setup-influxdb.ps1`](#2-create-the-database-and-users-optional) can create both. |
| **Grafana 10+** | With an **InfluxDB datasource using InfluxQL** pointing at that database. Name it **`PC Metrics`** and the dashboard selects it automatically (see [below](#4-import-the-dashboard) for other names). |

> [!NOTE]
> InfluxDB 2.x/3.x (Flux/SQL) are not supported directly. InfluxDB 2.x can work through its
> v1 compatibility API (a DBRP mapping plus a v1 auth user), but that isn't covered here.

### HWiNFO64 settings

In HWiNFO64, open **Settings**:

- **Shared Memory Support**: on. This is required.
- **Sensors-only**: on. HWiNFO then opens straight to the sensors window, which is what publishes shared memory.
- **Auto Start**: on. Telegraf can only collect HWiNFO data while HWiNFO is running.
- **Minimize Sensors on Startup**: optional.
- In the sensors window's settings, the **polling period** controls how often HWiNFO refreshes; 1000–2000 ms is plenty. Telegraf samples every 10 s.
- **For the FPS and frame-time panels:** enable HWiNFO's **PresentMon** support (recent HWiNFO versions, in the sensor settings). It adds a `PresentMon [game.exe]` sensor per app that draws frames.

## Quick start

### 1. Get the files

Clone the repo, or download it as a ZIP and extract it. If you downloaded the ZIP, unblock the scripts first:

```powershell
Get-ChildItem -Recurse .\wintelefluxana | Unblock-File
```

Run everything below from an **elevated** PowerShell in the repo folder. If script execution is
blocked, allow it for this session only:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
```

### 2. Create the database and users (optional)

Skip this if you already have a database and a write user. Otherwise, using an InfluxDB admin
account (or with authentication disabled):

```powershell
.\setup-influxdb.ps1 -InfluxUrl http://192.168.1.10:8086 -AdminUser admin -Database pcmetrics `
                     -TelegrafUser telegraf -GrafanaUser grafana -RetentionDays 365
```

This creates the `pcmetrics` database, a `telegraf` user with WRITE, and a `grafana` user with
READ, then sets data retention. It prompts for the passwords. Add `-WhatIf` to print the
statements without running them.

> On the Home Assistant InfluxDB add-on you can also do this in the add-on's
> Chronograf UI: **InfluxDB Admin → Databases / Users**.

### 3. Install

```powershell
.\install.ps1 -InfluxUrl http://192.168.1.10:8086 -Database pcmetrics -Username telegraf
```

You'll be prompted for the password. Re-run with `-Force` to replace an existing `telegraf` service; the old config is backed up first.

To preview what would be generated **without installing anything**:

```powershell
.\install.ps1 -GenerateOnly -InfluxUrl http://192.168.1.10:8086 -Username telegraf
```

### 4. Import the dashboard

Pick one:

- **Grafana UI:** Dashboards → New → Import → upload `output\dashboard.json`.
- **API:** use a service-account token with the Editor role:

  ```powershell
  .\import-dashboard.ps1 -GrafanaUrl http://grafana.local:3000 -Token (Read-Host -AsSecureString)
  ```

  Or pass `-GrafanaUrl` and `-GrafanaToken` to `install.ps1` so it imports in the same step.

At the top of the dashboard, the **InfluxDB** dropdown picks the Grafana datasource and the
**Host** dropdown picks the PC. Several PCs can share one database, and the dashboard filters by host.

The dashboard opens on the datasource named **`PC Metrics`**. If yours has a different name,
Grafana falls back to your default datasource, which may be the wrong one (for example Home
Assistant's own database). Either:

- generate the dashboard with your name: `.\install.ps1 ... -GrafanaDatasource 'My InfluxDB'`
  (or `New-Dashboard.ps1 ... -Datasource 'My InfluxDB'`), or
- pick it once in the dropdown, then **Save dashboard** with **Update default variable values**
  ticked.

## What the installer does

| Step | Details |
|---|---|
| Preflight | Checks for admin rights and that HWiNFO is running, and warns if HWiNFO isn't set to start with Windows. |
| Discover hardware | [`scripts/Get-HardwareProfile.ps1`](scripts/Get-HardwareProfile.ps1) reads HWiNFO's shared memory directly ([`scripts/HWiNFO.psm1`](scripts/HWiNFO.psm1)). It writes `output\hardware-profile.json` with the GPU, CPU, motherboard, DIMM and drive sensors, VRAM size, GPU power limit, and every available reading. |
| Generate Telegraf config | [`scripts/New-TelegrafConfig.ps1`](scripts/New-TelegrafConfig.ps1) → `output\telegraf.conf`. The NVIDIA input and the PCIe-health processor are only included when the hardware supports them. The password is a placeholder in this copy. |
| Generate dashboard | [`scripts/New-Dashboard.ps1`](scripts/New-Dashboard.ps1) → `output\dashboard.json`. Queries match sensors by generic HWiNFO name patterns (for example `^d?GPU \[#0\]:`, `^CPU \[#0\]:`), not exact model names, so the same dashboard works for any PC. Each query is checked against the readings in the profile(s): queries that would always be empty are dropped, and panels left with nothing are removed. |
| Test InfluxDB | Pings the server and writes one test point (measurement `wintelefluxana_install`) to confirm the credentials and permissions. |
| Download | **Telegraf**: the official zip from `dl.influxdata.com`. The installer refuses it unless `telegraf.exe` carries a **valid InfluxData Authenticode signature**. **hwinfo-telegraf-plugin** v1.2.0 from [GitHub releases](https://github.com/zachstence/hwinfo-telegraf-plugin/releases): the binary is unsigned, so it's **checked against a pinned SHA-256** and rejected if it doesn't match. |
| Install | Copies to `C:\Program Files\Telegraf`. The installed `telegraf.conf` contains the real password and is **readable only by SYSTEM and Administrators**. Registers the `telegraf` service (LocalSystem, delayed auto-start, restarts on failure) and starts it. |
| Verify | Checks that HWiNFO data arrives in InfluxDB. If the user can't read, it checks `telegraf.log` for errors instead. |

Useful `install.ps1` parameters:

| Parameter | Purpose |
|---|---|
| `-ProfilePath` | Reuse a hardware profile you edited by hand instead of detecting again. |
| `-ExtraProfiles` | `hardware-profile.json` files from your other PCs, so the shared dashboard keeps panels they need. See [Multiple PCs](#multiple-pcs). |
| `-Interval` | Collection interval (default `10s`). |
| `-Services` | Windows services to monitor. |
| `-TelegrafVersion` | Telegraf version to download (default `1.40.4`). |
| `-InstallDir` | Install location (default `C:\Program Files\Telegraf`). |
| `-DashboardTitle`, `-DashboardUid` | Name and ID of the generated dashboard. |
| `-OutputDir` | Where the generated files go (default `output\`). |

## The dashboard

The panels are ordered the way you'd work through a problem: an overview first, then the
subsystems, and the raw event log last. Every panel has an **(i)** tooltip explaining how to read
it and what "bad" looks like. Crash-related Windows events appear as **red markers** across every
graph.

| Row | What's in it |
|---|---|
| **Overview** | Game FPS / 1% low; counts of GPU driver faults, WHEA hardware errors and app crashes / power loss; PCIe recoveries under load; PCIe link generation and width; peak GPU and CPU power. Peak-temperature and "% of time limited or throttling" bar charts. Gauges for peak VRAM, commit charge, RAM and CPU power-limit use. |
| **Gaming** | FPS and frame time **per game**, and a **CPU-bound vs GPU-bound** view from PresentMon busy/wait times. |
| **GPU** | Temperatures, power (watts and % of the power limit), clocks with core voltage, utilization, VRAM against the card's total, VRAM module temps, a **limit-reason timeline**, and **PCIe link health**. |
| **GPU power connector (WireView)** | Only with a [Thermal Grizzly WireView Pro II](https://www.thermal-grizzly.com/en/wireview-pro-ii-gpu/s-tg-wv-p2-h19n): current on each of the six 12V-2x6 pins, the spread between the highest and lowest pin, total power and current, connector temperatures and pin voltages. A **Peak pin current** tile joins the Overview. |
| **CPU** | Temperatures, power, PPT/TDC/EDC headroom, total CPU vs busiest thread, effective clocks against the frequency limit, and a throttling timeline. |
| **System memory & DRAM** | Memory pressure, **commit charge vs commit limit**, DIMM temps and voltages, DDR5 PMIC fault flags, and memory clock/timing tiles (they show if the BIOS reset or EXPO/XMP switched off). |
| **Power, board & cooling** | 12 V / 5 V / 3.3 V rails (lowest value per interval, so dips show), CPU and SoC voltages, VRM and board temps, every fan and pump. |
| **Storage** | Drive temperatures, system-drive I/O, SMART health. |
| **Windows Event Log** | Errors and criticals, plus GPU driver, Display (TDR), WHEA and Kernel-Power warnings. |

<details>
<summary><b>How to use it after a crash</b></summary>

1. Set the time picker to the few minutes around the crash. The red event markers show when it happened.
2. **Overview:** any non-zero error tile tells you where to look first.
   - **GPU driver faults** (`nvlddmkm` / `amdkmdag` / Display): the GPU hung.
     - With a GPU overclock or undervolt: go back to stock and test again.
     - If it happens at stock, **at the same spot in the game every time**: it's most likely a game or driver bug. Search for the game and that spot, switch the graphics API (DX12 ↔ Vulkan), and delete the shader cache.
   - **WHEA errors:** CPU, RAM or Infinity Fabric instability (EXPO/XMP, PBO/Curve Optimizer, FCLK).
   - **Kernel-Power 41 with nothing else logged:** an instant power loss or reset. Check the 12 V rails and GPU power transients (PSU, 12VHPWR cable).
   - **PCIe recoveries under load:** the GPU link is unstable (seating, riser, PCIe generation).
3. **Peak temperatures** and **time limited/throttling:** was anything hot or throttling?
4. **Commit charge** near 100% means the game ran out of memory. Enlarge the page file.
5. Check the subsystem rows for the exact moment: clocks collapsing, voltages dipping, fans stopping.

</details>

<details>
<summary><b>About "PCIe recoveries" and "Reliability Voltage"</b></summary>

- **PCIe Recovery Count** (from HWiNFO, NVIDIA GPUs) counts link retrains since boot. It goes up every time the link changes speed for idle power saving, and when the driver resets the GPU. The Telegraf starlark processor classifies each increase:
  - **under load:** GPU above 50% busy, with the link steady at its highest speed seen. That's a real concern.
  - **other:** normal behaviour.
- **Performance Limit – Reliability Voltage** is reported as active **all the time**, even at idle, by recent NVIDIA cards. It's drawn in blue and isn't a problem.

</details>

## Multiple PCs

Every PC writes to the same database with its own `host` tag (the Windows computer name), so data
never mixes. Choose the PC in the dashboard's **Host** dropdown. Old hosts from earlier Windows
installs also appear there for as long as their data is kept.

The dashboard isn't tied to one machine: its queries use generic sensor patterns, and per-card
limits such as VRAM size or GPU power limit are shown as percentages instead of hard-coded maxima.
The only per-machine step is **which panels are kept**: a PC without DDR5 PMIC sensors, for
example, produces a dashboard without that panel. Since every PC generates the same dashboard ID,
the last import wins. To keep panels for all your PCs:

1. Run `install.ps1` on each PC. Each one writes `output\hardware-profile.json`.
2. Copy those profiles to one PC and generate the dashboard from all of them:

   ```powershell
   .\scripts\New-Dashboard.ps1 -ProfilePath .\output\hardware-profile.json, .\pc2-hardware-profile.json -OutFile .\output\dashboard.json
   ```

   Or pass `-ExtraProfiles .\pc2-hardware-profile.json` to `install.ps1`.

   No need to copy files: you can also build a profile for another PC from the data it's already
   sending (it needs to have been running for a few minutes):

   ```powershell
   .\scripts\Get-ProfileFromInflux.ps1 -InfluxUrl http://influx:8086 -Username grafana -HostName PC2 -OutFile .\output\PC2.json
   ```
3. Import that dashboard once. Panels for hardware the selected host doesn't have simply show no data.

Use `-NoPrune` with `New-Dashboard.ps1` to keep every panel regardless of hardware.

The Telegraf config **is** per machine: it's generated on each PC with that PC's exact GPU sensor
name, for the PCIe-health processor.

## Customizing

Treat `examples/` as a working reference: they show **how** the pieces fit together, but the
sensor names in them are specific to one machine.

### Thermal Grizzly WireView Pro II

HWiNFO64 reads the WireView Pro II over USB with no extra setup, and Telegraf already sends every
HWiNFO sensor, so its data starts flowing as soon as HWiNFO sees it. Close the Thermal Grizzly
WireView app (and anything else that talks to the WireView's COM port), because only one program
can hold the device at a time. HWiNFO's WireView readings stop updating while another program has it.

The dashboard adds the **GPU power connector (WireView)** row automatically once a hardware profile
contains a WireView sensor. To add those panels before the device arrives, or before you re-run the
installer, pass `-WireView`:

```powershell
.\install.ps1 -InfluxUrl ... -WireView -Force
.\scripts\New-Dashboard.ps1 -ProfilePath .\output\hardware-profile.json -OutFile .\output\dashboard.json -WireView
```

The panels look for a sensor with "WireView" in its name, then select readings by type: currents,
voltages and power with "Pin" or "Total" in the name, plus every temperature. If your readings are
named differently, adjust the `3b. GPU POWER CONNECTOR` section of `scripts/New-Dashboard.ps1`.

### Regenerate after hardware or HWiNFO changes

Detection runs every time you run the installer:

```powershell
.\install.ps1 -InfluxUrl ... -Force
```

Or regenerate only the files:

```powershell
.\scripts\Get-HardwareProfile.ps1 -OutFile .\output\hardware-profile.json
.\scripts\New-TelegrafConfig.ps1  -ProfilePath .\output\hardware-profile.json -OutFile .\output\telegraf.conf -InfluxUrl http://influx:8086
.\scripts\New-Dashboard.ps1       -ProfilePath .\output\hardware-profile.json -OutFile .\output\dashboard.json
```

### Fix wrong detection

Edit `output\hardware-profile.json` and regenerate with `-ProfilePath` (or run the scripts above):

| Key | What to change |
|---|---|
| `Gpu.Sensor` | The exact HWiNFO sensor name of your discrete GPU, if the wrong GPU was picked. The Telegraf PCIe-health processor uses it. |
| `Readings` | Everything HWiNFO exposed when the profile was made. Used to decide which dashboard panels to keep. |
| `PresentMon.Exclude` | Apps that draw frames but aren't games (browsers, launchers, overlays). They're excluded from the FPS panels. If an app shows up as a "game", add its exe name here **without `.exe`**. Regex rules apply, so escape dots: `Battle\.net`. |

### Find sensor and reading names

```powershell
Import-Module .\scripts\HWiNFO.psm1
Get-HwinfoReadings | Format-Table SensorName, ReadingName, Type, Unit, Value
```

`Type` is the **InfluxDB field** the plugin stores the value in: `temp`, `volt`, `fan`, `current`,
`power`, `clock`, `usage` or `other`. Yes/No flags, FPS and MB values are in `other`. A query for a
reading must use that field, for example:

```sql
SELECT max("temp") FROM "hwinfo"
WHERE $timeFilter AND "host" =~ /^$host$/
  AND "sensorName" = 'CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced' AND "readingName" = 'CPU (Tctl/Tdie)'
GROUP BY time($__interval)
```

If you **rename a sensor or reading in HWiNFO**, the new name is what gets stored. The dashboard
matches sensors by HWiNFO's default name patterns (`GPU [#0]: …`, `CPU [#0]: …`, `DDR5 DIMM …`,
`S.M.A.R.T.: …`, `System: …`, and the motherboard's `(Nuvoton …)`/`(ITE …)` chip), so renaming a
sensor can hide it from the dashboard. Renaming readings is safer. The generic patterns are at the
top of `New-Dashboard.ps1`.

### Add or change panels

Panels are defined in [`scripts/New-Dashboard.ps1`](scripts/New-Dashboard.ps1) using small helpers:

| Helper | What it does |
|---|---|
| `HQ` | Time series for one sensor and a reading regex. |
| `HV` | A single value over the time range. |
| `Q` | A raw query with an explicit "needed" flag. |
| `TS`, `StatP`, `GaugeP`, `BarP`, `StateP` | Visualization types: time series, stat, gauge, bar gauge, state timeline. |

Add a panel there and regenerate, so your changes survive the next hardware change. Editing the
dashboard in Grafana works too, but regenerating overwrites those edits if you use the same UID.

### Telegraf

The generated `telegraf.conf` is a normal Telegraf config. Edit the installed copy at
`C:\Program Files\Telegraf\telegraf.conf` (as Administrator) and restart the service with
`Restart-Service telegraf`. Edit-worthy parts:

- **Windows services:** `[[inputs.win_services]]`, or `-Services` at install time.
- **Event Log filter:** the XPath query in `[[inputs.win_eventlog]]`.
- **Default inputs:** `[[inputs.win_perf_counters]]`. The dashboard doesn't use most of these, but they're cheap and handy for ad-hoc graphs.

## Data reference

| Measurement | Source | Tags | Fields |
|---|---|---|---|
| `hwinfo` | HWiNFO via plugin | `host`, `sensorName`, `readingName`, `sensorNameOrig`, `readingNameOrig`, `sensorType`, `unit`, … | One of `temp`, `volt`, `fan`, `current`, `power`, `clock`, `usage`, `other`, `none` |
| `gpu_pcie_health` | starlark processor | `host` | `recoveries`, `recoveries_under_load`, `recoveries_other`, `gpu_load`, `link_speed_gts` (only written when the counter increases) |
| `win_eventlog` | Event Log subscription | `Source`, `EventID`, `Level`, `LevelText`, `Channel`, `host` | `Message`, `ProcessName`, `Data_*` |
| `nvidia_smi` | nvidia-smi (NVIDIA only) | `name`, `index`, `uuid`, … | clocks, power, temps, `pcie_link_gen_current`, `pcie_link_width_current`, `clocks_event_reasons_*`, … |
| `cpu`, `mem`, `disk`, `diskio`, `net`, `swap`, `system` | Telegraf defaults | | |
| `win_cpu`, `win_mem`, `win_disk`, `win_diskio`, `win_net`, `win_system`, `win_swap` | Windows performance counters | | |
| `win_services` | Service state | `service_name`, `display_name` | `state`, `startup_mode` |


## Performance overhead

Measured on the author's PC while gaming:

| Process | CPU |
|---|---|
| HWiNFO64 | ~0.75% (the largest cost; a longer polling period lowers it) |
| Telegraf | ~0.05% |
| hwinfo-telegraf-plugin | ~0.05% |

The event log input is event-driven: it doesn't poll, so it costs nothing until an event arrives.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `HWiNFO64 shared memory not found` | Start HWiNFO in sensors mode with **Shared Memory Support** on. Shared memory only exists while the sensors window is running (it can be minimized). |
| `marked DEAD` | The free version's 12-hour shared-memory limit was reached, or HWiNFO closed. |
| `401` / `403` / `404` from InfluxDB | Wrong password / the user has no WRITE grant / the database doesn't exist. See [setup-influxdb.ps1](#2-create-the-database-and-users-optional). |
| Dashboard empty | Pick the right **InfluxDB** datasource and **Host** at the top. The datasource must use **InfluxQL**, not Flux. If it keeps opening on the wrong datasource, see [Import the dashboard](#4-import-the-dashboard). |
| A panel is missing | Your hardware or HWiNFO doesn't expose that reading, so the generator dropped it. Check the readings with `Get-HwinfoReadings`. |
| New sensors don't show up after changing HWiNFO settings | Restart Telegraf: `Restart-Service telegraf`. The plugin reads the sensor list when it starts. |
| `E! [inputs.execd] stderr: "... No config found. Loading default config for plugin hwinfo"` in `telegraf.log` | Harmless; the plugin prints this on every start. |
| FPS panels show a desktop app | Add it to `PresentMon.Exclude` in the profile and regenerate. |
| FPS lines are gappy | The game wasn't drawing frames (loading screen, minimized, paused in a launcher overlay). Gaps under 15 s are bridged. |
| Check what Telegraf collects | `& 'C:\Program Files\Telegraf\telegraf.exe' --config 'C:\Program Files\Telegraf\telegraf.conf' --test` (as Administrator) |

## Uninstall

```powershell
.\uninstall.ps1            # removes the service and C:\Program Files\Telegraf
.\uninstall.ps1 -KeepFiles # removes only the service
```

Data in InfluxDB and the Grafana dashboard aren't touched.

## License

[MIT](LICENSE).

## Credits

- [Telegraf](https://github.com/influxdata/telegraf) by InfluxData (MIT)
- [hwinfo-telegraf-plugin](https://github.com/zachstence/hwinfo-telegraf-plugin) by zachstence (MIT)
- [HWiNFO](https://www.hwinfo.com/) by Martin Malík (REALiX)
