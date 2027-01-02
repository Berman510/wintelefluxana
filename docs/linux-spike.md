# Linux spike: SteamOS (2027-01-01)

Status: working prototype in [`linux/`](../linux), not part of any package. It answers the first step of
[Linux support](roadmap.md#linux-support) for one SteamOS desktop (Ryzen 7 9800X3D, Radeon RX 9070 XT, ASRock B850
Steel Legend WiFi, kernel 7.3 from Valve). CachyOS, Bazzite, NVIDIA, Intel and the Steam Deck are not tested.

## Result

`ltfa-collect.py` reads the kernel's sensors and writes the [2.x data model](data-model.md) with `source=kernel`: 107
readings a gather. It also writes a sensor scan, from which `New-SensorProfile` and `New-SensorDashboard.ps1` made the
dashboard; the only change they needed was to allow the source name. 42 of the 55 panels worked as they were.
Collector and Telegraf together: about 0.2% of one core and 69 MB (three minutes, idle PC).

The [Canvas overview](canvas-dashboard.md) is made from the same profile and needed less: its uptime and coverage queries,
three labels, and PCIe errors in place of WHEA. GPU driver faults and crashes read "Not known", because nothing reads the
journal yet.

## What needs root

| Reading | Without root | How the spike gets it |
|---|---|---|
| CPU, GPU, NVMe, DIMM and network temperatures; GPU power, clocks, load, VRAM; CPU clocks and load; PCIe errors (AER) | yes | sysfs, procfs |
| Motherboard fans, duty, voltages, temperatures | once the driver is loaded | `modprobe nct6683 force=1`: the driver knows the chip (NCT6686D), not ASRock's vendor id on this board |
| CPU package power | no (root-only since PLATYPUS, CVE-2020-8694) | the root service publishes a 10-second average in `/run/ltfa`; the counters stay root-only |
| Drive health | no | `smartctl` every 5 minutes into `/run/ltfa`, without the serial number |

## SteamOS

- The installation does not touch the read-only system: `~/.local/share/ltfa`, `~/.config/ltfa` and a systemd user unit,
  plus `/opt/ltfa` (on the home partition, owned by root) and `/etc/systemd/system/ltfa-sensors.service`.
- A system update keeps `*.service` and `*.wants` in `/etc/systemd/system`, but not `*.timer` or `/etc/modules-load.d`
  (`/usr/lib/rauc/atomic-update-keep.conf`). That is why one service loads the driver and repeats the drive check.
- An update replaces the system image and resets `/etc` to it, except for the keep list (the old `/etc` is backed up in
  `/var/lib/steamos-atomupd/etc_backup`). `/home` and `/opt` are on another partition and stay. So every part of the spike
  should stay; what can break is what it uses from the image: the kernel's driver, Python, smartctl.
- Flathub is no route for the collector: a Flatpak cannot load a driver or install the root service, and Flathub's
  [requirements](https://docs.flathub.org/docs/for-app-authors/requirements) refuse apps that rely on host components, system
  utilities and apps that are only a tray icon. The sandbox does see `/sys/class` and `/sys/devices`, read-only. The
  per-user tarball with its own installer stays the plan; an app with a real window could be a Flatpak later.
- Python 3, smartctl, MangoHud and `amdgpu.ids` (GPU names) are part of the system.
- Not tested yet: a reboot, a system update, suspend and resume.

## Limits found

- On AMD the kernel's `core` energy counter is of one core, not of all: not collected.
- Board inputs `vin0` and so on are raw: which rail each is, and its divider, differ per board. So no 12 V or 5 V here.
- Frequencies are the kernel's (`scaling_cur_freq`), not HWiNFO's effective clocks.
- The integrated GPU's `PPT` reads 0.03 to 0.08 W when idle: not believable as its power; to check under load.

- A dashboard with a datasource dropdown shows "No data" everywhere when another datasource is selected. The spike's have a
  fixed one.

## What the generator needs for Linux

`linux/adapt-dashboard.py` does these to the finished JSON; they belong in the generator:

- Network, uptime, coverage and disk panels use `win_net`, `win_system` and a drive letter.
- No Linux source yet: event log and crash panels (the journal), link speed, annotations, benchmarks, games' frame
  rates (MangoHud or gamescope).
- New readings: `pcie_aer_*_errors`, `nic_errors_total`, `nic_discards_total`, `nic_temperature`, `media_errors`,
  `unsafe_shutdowns`, `gpu_shared_memory_used`.
