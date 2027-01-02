# Linux spike: SteamOS (2027-01-01)

This is the record of the first trial. To install and use the Linux edition, read [LTFA on Linux](linux.md).

Status then: working prototype in [`linux/`](../linux), not part of any package. It answers the first step of
[Linux support](roadmap.md#linux-support) for one SteamOS desktop (Ryzen 7 9800X3D, Radeon RX 9070 XT, ASRock B850
Steel Legend WiFi, kernel 7.3 from Valve). CachyOS, Bazzite, NVIDIA, Intel and the Steam Deck are not tested.

## Result

`ltfa/collect.py` reads the kernel's sensors and writes the [2.x data model](data-model.md) with `source=kernel`: 107
readings a gather. It also writes a sensor scan, from which `New-SensorProfile` and `New-SensorDashboard.ps1` made the
dashboard; the only change they needed was to allow the source name. 42 of the 55 panels worked as they were.
Collector and Telegraf together: about 0.2% of one core and 69 MB (three minutes, idle PC).

The [Canvas overview](canvas-dashboard.md) is made from the same profile and needed less: its uptime and coverage queries,
three labels, and PCIe errors in place of WHEA. GPU driver faults and crashes read "Not known", because nothing reads the
journal yet.

## Games: frame rates without launch options

`ltfa-frames.py` (its own root service) measures games from outside them, as PresentMon does on Windows: nothing is loaded into
a game and nobody changes a launch option. It reads two kernel events in a trace instance of its own, filtered in the kernel:

- **Presented frames:** the wake-ups of Mesa's `WSI swapchain q` thread (else vkd3d-proton's `vkd3d-swapchain`) by the thread that
  presents. Wake-ups by anything else do not count: the GPU's interrupt also wakes vkd3d's thread, and doubled the frame rate.
  Generated frames are presented frames.
- **Displayed frames:** amdgpu's display commits; only with one game and one screen, because a commit names no program.
- **GPU busy:** the process's GPU time from `/proc/<pid>/fdinfo`, over its frames.

It gives 17 of the 23 [game readings](data-model.md#game-readings) under the same names, with the formulas of `GameStatistics.cs`.
Missing: CPU busy, CPU wait, GPU wait, animation error, and the two displayed frame-time highs.

Checked with one Direct3D 12 game (Proton, RX 9070 XT), first in the KDE desktop session at the screen's 175 Hz: the thread ran once per
display commit in 1049 of 1049 intervals, and presented and displayed agree at 174.96 FPS. Separate raw recordings of 10 s
agree: 929 frames and 929 display commits at 93 FPS (GPU-bound); with FSR upscaling and frame generation, 304.9 frames and 302.3
display commits per second, where the service gave 301.9 and 302.1. In Game Mode
(gamescope), with frame generation: 286.3 frames per second in the recording, 286.7 from the service, and Steam's performance overlay
appeared to match; displayed is 174.9, because gamescope shows at most one frame per refresh of the screen.

In Game Mode a game has no `WSI swapchain q` thread. There its presenting thread wakes `gamescope-wl` once per frame, which is
counted for games without vkd3d's thread. Checked with a Direct3D 11 game (DXVK): 313 wake-ups and 313 display commits in 10 s, and
31.3 FPS from the service.

A native Linux program counts as a game only when Steam's launcher (`reaper SteamLaunch`) is among its parents, which keeps browsers
and Steam's own windows out. Checked with a native game in Game Mode: 1750 wake-ups and 1750 display commits in 10 s, 175.0 FPS.
A native game started outside Steam is not counted, and one that runs in an interpreter would get the interpreter's name.

**Not checked:** large stutters, OpenGL games, Windows games that use Vulkan, Direct3D 11 and native games in the desktop session,
NVIDIA. `linux/tests/test_ltfa_frames.py` tests the counting.

## What needs root

| Reading | Without root | How the spike gets it |
|---|---|---|
| CPU, GPU, NVMe, DIMM and network temperatures; GPU power, clocks, load, VRAM; CPU clocks and load; PCIe errors (AER) | yes | sysfs, procfs |
| Motherboard fans, duty, voltages, temperatures | once the driver is loaded | `modprobe nct6683 force=1`: the driver knows the chip (NCT6686D), not ASRock's vendor id on this board |
| CPU package power | no (root-only since PLATYPUS, CVE-2020-8694) | the root service publishes a 10-second average in `/run/ltfa`; the counters stay root-only |
| Game frame rates | no (kernel trace events) | `ltfa-frames.service`, which publishes statistics only |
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
- A reboot into Game Mode: both root services started 9 s after boot and Telegraf 1 s later, nothing had to be restarted by hand, the
  sensor driver was loaded again and the first values arrived within 30 s of boot, with all 124 readings while a game ran.
- Telegraf is a user unit without lingering, so it runs while the user is signed in. SteamOS signs in by itself.
- Not tested yet: a system update, suspend and resume.

## Limits found

- On AMD the kernel's `core` energy counter is of one core, not of all: not collected.
- Board inputs `vin0` and so on are raw: which rail each is, and its divider, differ per board. So no 12 V or 5 V here.
- Frequencies are the kernel's (`scaling_cur_freq`), not HWiNFO's effective clocks.
- The integrated GPU's `PPT` reads 0.03 to 0.08 W when idle: not believable as its power; to check under load.

- A dashboard with a datasource dropdown shows "No data" everywhere when another datasource is selected. The spike's had a
  fixed one; the generator's Linux dashboards keep the dropdown, as the Windows ones do.

## Linux in the dashboard generator

The spike changed the finished JSON with a script of its own. The generator now does this itself, for a profile whose source
is `kernel`, whatever system it runs on:

- Network, uptime, coverage, disk and CPU load panels read what the collector and Telegraf write on Linux, and PCIe errors
  take the place of WHEA.
- Left out, with no Linux source yet: event log and crash panels (the journal), link speed, and every marker but those of
  benchmarks. The spike recorded no benchmarks; the [Linux edition](linux.md#benchmarks-and-exports) does, and has their table and markers.
- The game filter takes every game of the source, because native games have no `.exe` in their names.

## Trials for the Linux edition

- **Dashboard generator on Linux:** under PowerShell 7.7.1 on Ubuntu (WSL), from the same scan, 11 generated files had no difference in
  content from those made on Windows, once two places were fixed in a copy: the atomic rename in `Wtf.Common.psm1` (kernel32) and the host
  facts in `SensorProfile.psm1` (`SystemRoot`, `SystemDrive`, `COMPUTERNAME`, CIM). About 3 s and 320 MB of memory; 73 MB to download.
  Not run on SteamOS itself.
- **Entry in Steam's quick access menu:** a throwaway program added an icon beside Decky's through Steam's local debugging port, opened a
  panel when selected, updated it every 2 s and removed it again. The entry has to be added to the list Steam itself keeps, or selecting it
  does nothing. Buttons in the panel, and a window over a running game, were not tried.
