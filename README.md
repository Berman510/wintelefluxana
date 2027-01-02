# wintelefluxana

[![CI](https://github.com/Berman510/wintelefluxana/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/Berman510/wintelefluxana/actions/workflows/ci.yml?query=branch%3Amaster)
[![Release](https://github.com/Berman510/wintelefluxana/actions/workflows/release.yml/badge.svg)](https://github.com/Berman510/wintelefluxana/releases/latest)

**Self-hosted observability for Windows gaming PCs.**

Find out what happened before your game crashed, your frame rate dropped, or your PC rebooted.
wintelefluxana continuously records hardware telemetry, gaming performance, Windows events and
configuration changes, so you can investigate problems after they happen instead of relying on
whatever a live overlay happens to show.

Compare drivers, BIOS settings, undervolts, cooling changes and hardware upgrades with repeatable
benchmarks and historical data. Run the entire stack on your PC, or send metrics to your own
InfluxDB and Grafana server.

**On Linux:** [LTFA](docs/linux.md) (beta) is the Linux edition, made for SteamOS with AMD graphics. It records sensors and game
frame rates into the same kind of database and dashboards. It records less than the Windows edition: no system events, crash reports
or change tracking. The Linux package comes with the next release.
<!-- check-before-publishing: remove the last sentence once the latest release carries the Linux package. -->

[Download latest release](https://github.com/Berman510/wintelefluxana/releases/latest) ·
[Installation guide](docs/installation.md) · [Full feature list](docs/features.md)

![Overview row over ten minutes with Overwatch: 153 FPS average and 115 FPS 1% low (sampled), no GPU driver faults, hardware errors or crashes, PCIe Gen 5 x16, peak temperatures up to 70 degrees, 0% of the time limited or throttling, peak power 381 W for the GPU and 91.8 W for the CPU, gauges for VRAM, commit charge, RAM and CPU limits, 5.43 A peak pin current](docs/images/dashboard-overview.png)

More screenshots in the [dashboard guide](docs/dashboard.md).

## Contents

- [Features](#features)
- [Download and install](#download-and-install)
  - [Quick start](#quick-start)
  - [Linux (LTFA, beta)](#linux-ltfa-beta)
- [Architecture](#architecture)
- [Documentation](#documentation)
- [License and credits](#license-and-credits)
  - [HWiNFO licensing](#hwinfo-licensing)

## Features

- **Two sensor sources:** HWiNFO, the default and the most complete, or the open-source LibreHardwareMonitor on a PC without
  HWiNFO, which exposes fewer sensors.
- **Hardware-aware monitoring:** CPU, GPU, RAM, storage, network, power, cooling and optional
  WireView Pro II telemetry, with dashboards generated for the sensors your hardware exposes. Turn off any sensor
  you do not want collected, and hide any panel you do not want to see.
- **Crash and stability investigation:** correlate Windows errors, hardware faults, throttling,
  memory pressure and PCIe link recoveries; generate incident reports that distinguish evidence
  from inference.
- **Gaming performance and benchmarks:** per-game FPS, frame times and CPU/GPU bottleneck
  indicators, plus repeatable sessions that find the game by themselves, optional exact per-frame analysis
  and before/after comparisons.
- **Configuration change tracking:** automatic driver, BIOS, Windows and selected hardware changes,
  plus manual notes to help explain when a problem started or whether a fix helped.
- **Reliable historical data and optional alerts:** visible coverage, collector health, configurable
  outage buffering, event recovery and Grafana alerts for hardware and collection issues.
- **Everyday monitoring:** a full dashboard, an optional Windows tray icon (health at a glance,
  pause/resume collection, start/stop benchmarks), a settings window and compact case-display layouts for small monitors and tablets.
- **Your PC as a picture:** the [Canvas overview](docs/canvas-dashboard.md) draws the motherboard, CPU, memory, drives, GPU and fans with live
  values, and one status card names the most important problem. There is a [phone overview](docs/canvas-dashboard.md#phone-overview) too.
- **Only the dashboards you want:** [choose them](docs/dashboard.md#choosing-dashboards) in setup or later in the settings, or choose none and build your own on the data.
- **Flexible self-hosted deployment:** a setup window for a guided local setup or an existing InfluxDB 1.x, 2.x or 3.x
  server, with multi-PC/multi-GPU dashboards, protected credentials and verified downloads.

**[See the complete feature list →](docs/features.md)** for supported telemetry, diagnostic tools,
installation options, security, customization and compatibility details.

## Download and install

| | Windows | Linux (LTFA, beta) |
|---|---|---|
| Runs on | Windows 10/11 x64 | SteamOS with AMD graphics; [what has been tested](docs/linux.md#what-has-been-tested) |
| Download | [`wintelefluxana.zip`](https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip) or the MSI | [`wintelefluxana-linux-x64.tar.gz`](https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana-linux-x64.tar.gz), which comes with the next release |
| Install | the [one-line command](#quick-start) or the MSI, then the setup window | extract it, then double-click **LTFA Setup** |
| Needs | administrator rights for setup | your account's password, for frame rates and some sensors |
| Guide | [Installation](docs/installation.md) | [LTFA on Linux](docs/linux.md) |

<!-- check-before-publishing: the Linux download link in the table works only once a release carries the Linux package. Then remove
"which comes with the next release" from the table. -->

Linux is described [below](#linux-ltfa-beta); what follows first is Windows.

**Requirements:** Windows 10/11 x64 and administrator rights for setup. The sensor readings come from one of two sources:

- **HWiNFO64** with Shared Memory Support, the default: the most sensors. Setup can help install and configure it.
  HWiNFO Free is suitable for troubleshooting sessions (up to 12 hours of shared memory); HWiNFO Pro is needed for
  continuous monitoring beyond that limit.
- **LibreHardwareMonitor**, included, for a PC without HWiNFO: no time limit, but fewer sensors. CPU, motherboard, fan and memory module
  sensors also need the optional PawnIO driver, which setup offers.

Setup can install InfluxDB and Grafana locally if you do not already run them.
[Requirements and licensing details](docs/installation.md).

- **Download and verify:** [ZIP](https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip) · [SHA-256](https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip.sha256) · [Verify build provenance](docs/security.md#checking-where-a-release-came-from), then follow the steps by hand below.
- **Windows installer (MSI, signed):** `wintelefluxana-<version>.msi` from the [latest release](https://github.com/Berman510/wintelefluxana/releases/latest). Leave **Open wintelefluxana setup now** ticked on its last page: the package only brings the setup files, and setup installs or updates the collector ([details](docs/installation.md#with-the-windows-installer-package)). Windows may still warn about a new download that few people have used yet.
- **Quick install:** the one-line command below. It runs downloaded PowerShell as administrator; it
  checks the release ZIP's SHA-256, but does not itself verify the bootstrapper's provenance
  attestation ([details](docs/security.md#the-one-line-installer-irm-getps1--iex)).

![A tour with example data: the setup window asks where the data goes, where the sensor readings come from and which options you want, shows a summary and finishes; the tray menu shows that everything is healthy; then the Canvas overview of a PC, first healthy, then with warnings for hot parts, then critical because one pin of the GPU power connector carries 9.6 A](docs/images/install-tour.png)

The [Canvas overview](docs/canvas-dashboard.md) at the end is what the tray opens first; the full dashboard is one click away.

### Quick start

In an **elevated** PowerShell (right-click > Run as administrator):

<!-- oneliner:begin (tests/Test-QuickStart.ps1 runs this URL) -->
```powershell
irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1 | iex
```
<!-- oneliner:end -->

This downloads the [latest release](https://github.com/Berman510/wintelefluxana/releases/latest),
checks its SHA-256 and extracts it to `C:\Program Files\wintelefluxana\setup`. Then the
[setup window](docs/installation.md#the-setup-window) opens: it installs InfluxDB and Grafana on this PC (recommended for a first install), or sends
to an InfluxDB and Grafana you already run elsewhere, and asks where the sensor readings come from. With HWiNFO, if it isn't
installed or set up, setup offers to install it through WinGet and
turn on **Shared Memory Support**, asking before every change
([details](docs/installation.md#hwinfo-setup-by-the-installer)). HWiNFO is separate software with
its own license: see [HWiNFO licensing](#hwinfo-licensing).

Coming from 1.x? [What changes, and how to upgrade](docs/release-notes-2.0.0.md#upgrading-from-1x).

With options, which are the same as `install.ps1`'s:

```powershell
$get = [scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))
& $get -Local -SensorSource hwinfo                              # InfluxDB + Grafana on this PC (recommended for a first install)
& $get -Local -SensorSource lhm                                 # the same, without HWiNFO: fewer sensors
& $get -InfluxUrl https://influx.example.lan:8086 -Username telegraf -SensorSource hwinfo   # or: an InfluxDB you already run elsewhere
& $get -Upgrade -SensorSource lhm                               # change to LibreHardwareMonitor
& $get -Upgrade -Tray                                           # add the tray icon (new installs have it)
& $get -Upgrade                                                 # newest version, same settings (from 1.x: with the 2.0 collector)
& $get -Uninstall                                               # remove it again
```

Without `-SensorSource` a new install and an upgrade from 1.x read HWiNFO; later upgrades keep the source the PC has
([details](docs/installation.md#the-collector)).

Add `-GrafanaAnonymous` to a local install to view the dashboard without signing in. That lets
anyone who can reach Grafana run read queries against the datasource, not just view the prebuilt
panels: see [security](docs/security.md#credentials).

| Local (`-Local`) | Remote (your server) |
|---|---|
| Everything installed on this PC; no existing server needed. | Send telemetry to your existing InfluxDB/Grafana, or deploy the included [Compose example](deploy/). |
| Simpler first install; history stored on the PC. | Lower gaming-PC resource use, history from several PCs in one place, dashboard available while the PCs are off if the server stays up. |

Either way, live data is only collected while the PC is running.

Then import the dashboards in `output\` into Grafana, or let the installer do it
([details](docs/installation.md#4-import-the-dashboard)). No InfluxDB yet?
`.\setup-influxdb.ps1` in the setup folder creates the database and accounts on an existing
server, and [`deploy/`](deploy/) has Docker Compose files for one.

<details>
<summary>Prefer to look before running anything? The same steps by hand</summary>

1. Download, check and extract the release. In PowerShell, in an empty folder such as `C:\Tools`:

   <!-- quickstart:begin (tests/Test-QuickStart.ps1 runs these exact lines) -->
   ```powershell
   $url = 'https://github.com/Berman510/wintelefluxana/releases/latest/download'
   $ProgressPreference = 'SilentlyContinue'
   Invoke-WebRequest "$url/wintelefluxana.zip" -OutFile wintelefluxana.zip -UseBasicParsing
   Invoke-WebRequest "$url/wintelefluxana.zip.sha256" -OutFile wintelefluxana.zip.sha256 -UseBasicParsing
   if ((Get-FileHash .\wintelefluxana.zip -Algorithm SHA256).Hash -ne (Get-Content .\wintelefluxana.zip.sha256).Split(' ')[0]) { throw 'Checksum mismatch: delete the download and try again.' }
   Unblock-File .\wintelefluxana.zip
   Expand-Archive .\wintelefluxana.zip -DestinationPath .
   Set-Location .\wintelefluxana
   ```
   <!-- quickstart:end -->

   Or download [wintelefluxana.zip](https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip) in the browser; it extracts to a `wintelefluxana` folder. Each release also has the same file under a versioned name, with its checksum, SBOM and notes. To read the one-line script itself first: [get.ps1](https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1).

2. In an **elevated** PowerShell in the `wintelefluxana` folder:

   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass
   .\install.ps1                                         # the same questions, in the console
   .\install.ps1 -InfluxUrl http://192.168.1.10:8086 -WhatIf   # show what would happen, change nothing
   ```

Developers can `git clone` the repository instead (scripts in `src\`).

</details>

### Linux (LTFA, beta)

LTFA is made for SteamOS on a PC with AMD graphics. CachyOS and Bazzite are planned and not tested yet. A Steam Deck has not been
tried yet.

1. In Desktop Mode, download `wintelefluxana-linux-x64.tar.gz` from the [latest release](https://github.com/Berman510/wintelefluxana/releases/latest).
   The package comes with the next release.
   <!-- check-before-publishing: the release behind this link must carry the Linux package; then remove the sentence above. -->
2. Right-click the file and choose **Extract**, then **Extract here**.
3. Open the new folder and double-click **LTFA Setup**.

Set a password first (`passwd` in Konsole): without one, game frame rates, processor power, motherboard sensors and drive health are
missing. [The LTFA guide](docs/linux.md) covers checking the download, installing by command, the tray icon, the optional
[entry in Steam's side menu](docs/linux.md#in-steams-side-menu), benchmarks, updates, uninstalling and what runs as root.

## Architecture

```mermaid
flowchart LR
    subgraph PC["Gaming PC (Windows)"]
        direction TB
        HW["HWiNFO64 (default)<br/>or LibreHardwareMonitor"] --> COL["Collector<br/>sensors, game FPS"]
        COL --> TG
        WIN["Windows counters<br/>+ Event Log"] --> TG
        NV["nvidia-smi"] --> TG
        TG["Telegraf service<br/>buffering, self-monitoring"]
        SCR["Scripts: annotations,<br/>benchmarks, incident reports"]
        TG -.-> ST["Health status file<br/>(no credentials)"]
        ST -.-> TRAY["wintelefluxana.exe: tray icon<br/>runs as you"]
    end
    subgraph SRV["This PC (-Local) or a server you already run"]
        direction TB
        DB[("InfluxDB<br/>1.x / 2.x / 3.x")] --> GF["Grafana<br/>dashboards + optional alerts"]
    end
    TG -- "metrics, buffered" --> DB
    SCR -- "markers, sessions" --> DB
    DB -- "queries" --> SCR
    TRAY -. "opens in browser" .-> GF
```

The tray never queries InfluxDB or Grafana itself; the scripts need database credentials.

## Documentation

| | |
|---|---|
| [Full feature list](docs/features.md) | Detailed capabilities and supported telemetry |
| [Installation](docs/installation.md) | Prerequisites, remote vs local, InfluxDB versions, install modes and exit codes, upgrade/repair/rollback, migration, credential rotation, backup, uninstall |
| [LTFA on Linux](docs/linux.md) | The Linux edition (beta): what it measures, install, tray, benchmarks, updates, uninstall, privacy |
| [Dashboard guide](docs/dashboard.md) | Every row, collector health, investigating a crash, PCIe recoveries, multiple PCs and GPUs, data reference |
| [Tray icon](docs/tray.md) | Notification-area app (on by default): health, pause/resume, benchmarks, starting with Windows, its limits |
| [Incident reports](docs/incidents.md) | One report for a time window: evidence, inference, redaction |
| [Benchmarks](docs/benchmarks.md) | Repeatable sessions, exact FPS statistics, before/after comparisons |
| [Change tracking](docs/annotations.md) | Manual notes and automatically detected driver/BIOS/Windows/hardware changes |
| [Alerting](docs/alerting.md) | Optional Grafana alert rules |
| [Build your own dashboards](docs/own-dashboards.md) | Metrics without our dashboards: every metric of your PC, queries to copy, tips |
| [Customization](docs/customization.md) | Hardware profile, sensor names, WireView, adding panels, Telegraf settings |
| [Release notes: 2.1.2](docs/release-notes-2.1.2.md) | Benchmarks, notes and reports on PCs with lowercase or long names |
| [Release notes: 2.1.1](docs/release-notes-2.1.1.md) | The Canvas overview opens first, updates from the tray |
| [Release notes: 2.1.0](docs/release-notes-2.1.0.md) | The Canvas overview, a Grafana folder for each PC, shorter dashboard names |
| [Release notes: 2.0.1](docs/release-notes-2.0.1.md) | Stricter checks, better frame times, what behaves differently |
| [Release notes: 2.0.0](docs/release-notes-2.0.0.md) | What is new, what changed, upgrading from 1.x, going back |
| [Operations](docs/operations.md) | Durability and buffering, supported setups, what is verified, known limitations, releases |
| [Security](docs/security.md) | Privileges, credentials, downloads, privacy |
| [Performance](docs/performance.md) | Measured overhead and how to measure it; the [gaming overhead protocol](docs/overhead-protocol.md) |
| [Acceptance checklist](docs/acceptance-checklist.md) | Testing a release by hand on a clean Windows 10/11 install: what CI covers and what it cannot |
| [Troubleshooting](docs/troubleshooting.md) | Symptoms and fixes |
| [Development](docs/development.md) | Tests, linting, dependencies, releases; see also [CONTRIBUTING](.github/CONTRIBUTING.md) |
| [Roadmap](docs/roadmap.md) | What is next and ideas for later |

## License and credits

The name: **Win**dows + **Tele**graf + In**flux**DB + Graf**ana**.

[MIT](LICENSE) for this project's own code and documentation. HWiNFO is **not** covered by it (see below). Built on:

- [Telegraf](https://github.com/influxdata/telegraf) by InfluxData (MIT)
- [LibreHardwareMonitor](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor) (MPL-2.0), its library, unmodified, in the collector
- [PawnIO](https://pawnio.eu) by namazso: optional driver, separately licensed, not included
- [hwinfo-telegraf-plugin](https://github.com/zachstence/hwinfo-telegraf-plugin) by zachstence (MIT), for installs that stay on the 1.x plugin
- [PresentMon](https://github.com/GameTechDev/PresentMon) by Intel (MIT), for exact benchmark frame capture (optional) and for game FPS with LibreHardwareMonitor
- [HWiNFO](https://www.hwinfo.com/) by Martin Malík (REALiX): proprietary, separately licensed, not included
- [InfluxDB](https://github.com/influxdata/influxdb) (MIT / Apache-2.0) and [Grafana](https://github.com/grafana/grafana) (AGPL-3.0) for the local stack

### HWiNFO licensing

HWiNFO is proprietary software developed by REALiX and is not distributed as part of this project.

Our installer can optionally assist users with installing HWiNFO through Windows Package Manager (WinGet) and configuring it for hardware telemetry collection. This integration approach has been confirmed as permissible by the HWiNFO developer.

Users are responsible for complying with the applicable HWiNFO license terms. HWiNFO Pro is required for uninterrupted shared-memory monitoring beyond the free version's 12-hour limitation.

- [Official HWiNFO website](https://www.hwinfo.com/)
- [HWiNFO licensing](https://www.hwinfo.com/licenses/)
- [HWiNFO EULA](https://www.hwinfo.com/files/license.pdf)

This project is independently developed and is not affiliated with or endorsed by REALiX.

**Do I need HWiNFO Pro?** No, and with LibreHardwareMonitor you do not need HWiNFO at all. The free version of HWiNFO is a good fit for "what just happened?" sessions:
start HWiNFO, reproduce the crash, stutter or throttling, and investigate (up to 12 hours of
sensor data per session). Pro adds always-on observability: history for problems you cannot
predict, long-term trends, alerts, and always-on displays. See
[HWiNFO Free or Pro](docs/installation.md#hwinfo-free-or-pro-two-ways-to-use-wintelefluxana).
