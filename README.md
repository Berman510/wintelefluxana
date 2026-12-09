# wintelefluxana

[![CI](https://github.com/Berman510/wintelefluxana/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/Berman510/wintelefluxana/actions/workflows/ci.yml?query=branch%3Amaster)
[![Release](https://github.com/Berman510/wintelefluxana/actions/workflows/release.yml/badge.svg)](https://github.com/Berman510/wintelefluxana/releases/latest)

**Win**dows + **Tele**graf + In**flux**DB + Graf**ana**: continuous hardware and performance history
for a Windows gaming PC, so that when a game stutters or crashes, or the PC reboots, you can find
out afterwards:

- **What happened, and when?** GPU driver faults, WHEA hardware errors, app crashes and unexpected shutdowns, on the same timeline as every sensor.
- **What else was happening at the same time?** Temperatures, power, clocks, throttling, frame times, memory pressure, voltages, PCIe link health, fans.
- **What changed?** Drivers, BIOS, Windows updates, power limits, your own notes as markers on every graph.
- **Is it recurring, and did the fix work?** Weeks of history, repeatable benchmark sessions and before/after comparisons.

It is also a good everyday health and performance dashboard; it just doesn't stop at "the GPU is at 70 C".

![Overview row during a gaming session: FPS, error counts, PCIe link, peak power, peak temperatures, time spent limited, memory gauges](docs/images/dashboard-overview.png)

More screenshots in the [dashboard guide](docs/dashboard.md).

## Features

- **Hardware-aware setup:** reads the sensors HWiNFO64 exposes on your PC and generates a Telegraf config and a Grafana dashboard that only show what your hardware has. One dashboard serves all your PCs and GPUs.
- **Crash investigation:** crash-relevant Windows events drawn on every graph, peak/throttle summaries, a conservative PCIe-recovery classifier, an incident report script that separates evidence from inference.
- **Gaming performance:** FPS, frame times and CPU- vs GPU-bound per game (HWiNFO PresentMon); benchmark sessions with exact statistics and comparisons.
- **Case display:** a second dashboard of large live tiles for a small screen in the case, a bar monitor or a tablet, shown full-screen at logon if you like ([details](docs/dashboard.md#case-display)).
- **Trustworthy data:** a collector-health row shows whether data is fresh, stale or missing; the outage buffer is sized from your PC's real data rate.
- **Tray icon (optional):** a dot in the notification area that says whether collection works, with dashboard links and update notices; runs as you, never elevated, and never sees a credential ([details](docs/tray.md)).
- **Safe to install and remove:** guided setup or flags, a dry-run mode, staged installs with automatic rollback, an uninstaller that only removes what it installed, never touching another Telegraf.
- **Secure by default:** credentials readable only by SYSTEM and Administrators, pinned and verified downloads, TLS with private CAs. See [security](docs/security.md).
- **Any InfluxDB:** 1.x, 2.x or 3.x on a NAS, Home Assistant or Docker, or InfluxDB + Grafana installed on the PC itself.

## Download and install

In an **elevated** PowerShell (right-click > Run as administrator):

<!-- oneliner:begin (tests/Test-QuickStart.ps1 runs this URL) -->
```powershell
irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1 | iex
```
<!-- oneliner:end -->

This downloads the [latest release](https://github.com/Berman510/wintelefluxana/releases/latest),
checks its SHA-256 and extracts it to `C:\Program Files\wintelefluxana\setup`. Then the installer
starts: it asks where your InfluxDB is, or installs one on this PC. HWiNFO64 supplies the sensor
readings. If it isn't installed or set up, the installer offers to install it through WinGet and
turn on **Shared Memory Support**, asking before every change
([details](docs/installation.md#hwinfo-setup-by-the-installer)). HWiNFO is separate software with
its own license: see [HWiNFO licensing](#hwinfo-licensing).

With options, which are the same as `install.ps1`'s:

```powershell
$get = [scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))
& $get -InfluxUrl http://192.168.1.10:8086 -Username telegraf   # your InfluxDB server (recommended)
& $get -Local -GrafanaAnonymous                                 # InfluxDB + Grafana on this PC, no sign-in
& $get -Upgrade                                                 # newest version, same settings
& $get -Uninstall                                               # remove it again
```

Then import `output\dashboard.json` into Grafana, or let the installer do it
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
   .\install.ps1                                         # the same questions
   .\install.ps1 -InfluxUrl http://192.168.1.10:8086 -WhatIf   # show what would happen, change nothing
   ```

Developers can `git clone` the repository instead (scripts in `src\`).

</details>

## Architecture

```mermaid
flowchart LR
    subgraph PC["Gaming PC (Windows)"]
        direction TB
        HW["HWiNFO64<br/>sensors + PresentMon"] --> TG
        WIN["Windows counters<br/>+ Event Log"] --> TG
        NV["nvidia-smi"] --> TG
        TG["Telegraf service<br/>PCIe classifier<br/>self-monitoring"]
        SCR["Scripts: annotations,<br/>benchmarks, incident reports"]
    end
    subgraph SRV["Server (recommended) or this PC (-Local)"]
        direction TB
        DB[("InfluxDB<br/>1.x / 2.x / 3.x")] --> GF["Grafana<br/>dashboards + optional alerts"]
    end
    TG -- "metrics, buffered" --> DB
    SCR -- "markers, sessions" --> DB
    DB -- "queries" --> SCR
```

## Documentation

| | |
|---|---|
| [Installation](docs/installation.md) | Prerequisites, remote vs local, InfluxDB versions, install modes and exit codes, upgrade/repair/rollback, migration, credential rotation, backup, uninstall |
| [Dashboard guide](docs/dashboard.md) | Every row, collector health, investigating a crash, PCIe recoveries, multiple PCs and GPUs, data reference |
| [Alerting](docs/alerting.md) | Optional Grafana alert rules |
| [Benchmarks](docs/benchmarks.md) | Repeatable sessions, exact FPS statistics, before/after comparisons |
| [Change tracking](docs/annotations.md) | Manual notes and automatically detected driver/BIOS/Windows/hardware changes |
| [Incident reports](docs/incidents.md) | One report for a time window: evidence, inference, redaction |
| [Customization](docs/customization.md) | Hardware profile, sensor names, WireView, adding panels, Telegraf settings |
| [Operations](docs/operations.md) | Durability and buffering, supported setups, what is verified, known limitations, releases |
| [Security](docs/security.md) | Privileges, credentials, downloads, privacy |
| [Performance](docs/performance.md) | Measured overhead and how to measure it |
| [Troubleshooting](docs/troubleshooting.md) | Symptoms and fixes |
| [Development](docs/development.md) | Tests, linting, dependencies, releases; see also [CONTRIBUTING](.github/CONTRIBUTING.md) |
| [Roadmap](docs/roadmap.md) | What is next and ideas for later |

## License and credits

[MIT](LICENSE) for this project's own code and documentation. HWiNFO is **not** covered by it (see below). Built on:

- [Telegraf](https://github.com/influxdata/telegraf) by InfluxData (MIT)
- [hwinfo-telegraf-plugin](https://github.com/zachstence/hwinfo-telegraf-plugin) by zachstence (MIT)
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

**Do I need HWiNFO Pro?** No. The free version is a good fit for "what just happened?" sessions:
start HWiNFO, reproduce the crash, stutter or throttling, and investigate (up to 12 hours of
sensor data per session). Pro adds always-on observability: history for problems you cannot
predict, long-term trends, alerts, and always-on displays. See
[HWiNFO Free or Pro](docs/installation.md#hwinfo-free-or-pro-two-ways-to-use-wintelefluxana).
