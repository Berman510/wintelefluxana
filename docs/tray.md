# Tray icon

An icon in the Windows notification area: whether collection is working, links to the dashboards,
pause and resume, benchmarks, settings, and a notice when a new release is out. A new install adds it
by default (since 1.8.1) for whoever is signed in at the console. It is a convenience: everything it shows or
does has a way without it (below), and closing it changes nothing about collection.

Design, security reasoning and the phases after this one: [tray-design.md](tray-design.md).

## Turning it on and off

A new install adds it unless you pass `-Tray:$false` or untick it in the wizard. With nobody signed
in at the console (a remote or scripted install), it is left out and the installer says how to add
it. To add it to an existing install, or remove it, from an elevated PowerShell:

```powershell
.\install.ps1 -Upgrade -Tray                      # for whoever is signed in at the console
.\install.ps1 -Upgrade -Tray -TrayUser alice      # for another account on this PC
.\install.ps1 -Upgrade -Tray:$false               # remove it
```

Run these in `C:\Program Files\wintelefluxana\setup`, or the same through the one-line installer:
`& ([scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))) -Upgrade -Tray`.
The wizard (`.\install.ps1 -ChangeSettings`) has it under **Options**. Upgrades keep the choice:
an install without the tray does not get it by an upgrade.
It starts at that user's sign-in, and right after installing if they are signed in.
`uninstall.ps1` removes it.

## What it shows

The icon is a small bar chart with a status badge: the worst of three lines in its menu.

| Line | Green dot | Amber dot | Red dot | Blue arrow ("starting") |
|---|---|---|---|---|
| **Collector** (the Telegraf service) | running and reporting | | stopped, missing, or no report for 3 intervals (at least 45 s) | not reported yet |
| **HWiNFO** | readings arriving | the count stopped increasing: HWiNFO closed, or the Free version's 12-hour limit | | not configured, or not enough samples yet |
| **InfluxDB** | data written | write errors, data dropped, or the buffer filling | | nothing to write yet, or Telegraf just restarted |

A grey pause badge means collection is paused on purpose (below). The blue arrow means "not known
yet", never "fine". A balloon appears when the state goes from green to amber or
red, not while a game or presentation runs full screen (Windows' quiet mode).

The menu also has **Open dashboard**, **Open case display** (its [kiosk link](dashboard.md#kiosk-mode-setup) when the installer made one, also for a Grafana server; otherwise the local case display), **Pause collection** /
**Resume collection**, **Start benchmark** / **Stop benchmark**, **Export diagnostics**, **Check for updates**, **Settings...**, **Rescan hardware...** and **Exit**. Double-click
opens the dashboard. Hovering shows the three lines.

**Rescan hardware...** is for after you add, remove or change hardware (a GPU, a WireView Pro II,
a fan controller, a drive): it asks first, then runs `rescan-hardware.ps1` as administrator (a UAC
prompt) from the setup folder. That reads HWiNFO's sensors again, lists the devices that came or
went, and rebuilds this PC's dashboards with the install's settings: the panels of every device
found, with no flag for any of them (one no panel is made for appears under **Other devices**). The
collector is not touched: it already sends every HWiNFO sensor. A local install's Grafana gets the
new dashboards straight away; with your own Grafana they are sent there when the install has a
saved token (given once with `-GrafanaToken`), otherwise the window says which files to import
([how](installation.md#4-import-the-dashboard)).

The window that **Settings...** and **Rescan hardware...** open closes by itself 15 seconds after
the work is done (any key closes it sooner). It stays open until you press Enter when something
failed, or when it ends with something for you to do, such as files to import.

## Pausing collection

**Pause collection...** stops collecting until you resume (Windows asks for administrator rights):

| Install | Paused | Never touched |
|---|---|---|
| Local (`-Local`) | Telegraf, then the local Grafana and InfluxDB | HWiNFO |
| Remote InfluxDB/Grafana | Telegraf only | HWiNFO, your InfluxDB and Grafana |

The icon shows the grey pause badge. **Resume collection...** starts everything again (InfluxDB
first). A pause lasts until you resume it, **also across restarts**: the service and the local
tasks are set not to start at boot until you resume, which puts back how they started. To have a
restart end a pause instead (everything starts at boot as usual), untick **Stay paused after a
restart** in **Settings...** (the installer option `-ResumeAfterRestart`).

The paused span appears on the dashboard as a grey **Collection paused** region (written by
Telegraf once it runs again, so the gap does not look like an outage). An upgrade or repair also
ends a pause.

Without the tray, from an elevated PowerShell:
`& 'C:\Program Files\wintelefluxana\tray\Set-Collection.ps1' -Action Pause` (`-KeepAfterRestart:$false` or `:$true` overrides the install's choice for that pause),
and `-Action Resume`.

## Benchmarks

**Start benchmark...** asks for:

| Field | What for |
|---|---|
| **Name** | use the same name before and after a change, to [compare](benchmarks.md#listing-and-comparing) the runs |
| **Game** | its process name (listed from open windows, optional): sampled FPS comes from it |
| **Length** | seconds; 0 runs until you choose **Stop benchmark** |
| **Delay** | seconds to switch to the game before the session starts |
| **Notes** | what is being tested, for example a driver version |

Windows then asks for administrator rights: the session reads the collector's InfluxDB credentials,
as `Start-Benchmark.ps1` does in an elevated PowerShell. It must be the tray's own account approving
the prompt (the sessions are saved in your profile); another administrator account is refused.

While it runs, the menu shows **Stop benchmark: name (elapsed)...** and **Cancel benchmark** (kept,
marked aborted), and the tooltip says a benchmark is running. A session with a length stops by
itself. When it ends, a notification shows the result line (FPS, GPU temperature, length), unless a
game is full screen. The session appears on the dashboard as a purple region, and its results in
`Get-Benchmark.ps1` / `Compare-Benchmark.ps1`.

**Restarts and crashes:** the session is a file in `%LOCALAPPDATA%\wintelefluxana\benchmarks`
(shared with the scripts), so the tray always shows what is on disk: exiting or restarting the tray
loses nothing. If Windows restarted or crashed during a session, the tray says so when it starts
and offers **Finish benchmark cut short by a restart...**, which records it as `interrupted` with
the restart time ([details](benchmarks.md#interrupted-sessions)). The Fast Startup caveat there
applies: a plain **Shut down** keeps Windows' boot time, so that session looks still running; stop
it normally.

You cannot start a benchmark while collection is paused, or pause collection while a benchmark
runs: the session would have no data. With [frame capture](benchmarks.md#setting-up-frame-capture)
set up (`-FrameCapture`), sessions from the tray capture every frame too (the tray runs them
elevated); name the game process for the most reliable result.

## Exporting diagnostics

**Export diagnostics** saves this PC's data for a time window as one ZIP, to look at elsewhere or to
send to a vendor or a forum:

- **Last 30 minutes...**
- **Around a crash:** the crash events of the last 24 hours, newest first: GPU driver faults and
  timeouts, WHEA hardware errors, restarts without a shutdown, application crashes and hangs (the
  sources of the dashboard's red markers, read from Windows' own logs). One exports 10 minutes
  before it to 2 minutes after.
- **Custom range...:** type the start and end as you would say them: `30 minutes ago`, `now`,
  `yesterday at 10pm`, `last monday 22:30`, `noon`, `3 days ago`, or a date such as
  `2026-12-08 21:14`. A time of day alone is the most recent one (`10pm` in the morning is last
  night's). The dialog shows the times it understood, in local time, before anything runs.
- **Open exports folder:** `%LOCALAPPDATA%\wintelefluxana\exports`.

Each opens the same dialog, filled in. **Remove this PC's name, your user name and serial numbers**
is ticked by default: every file then has the PC and user names, drive serial numbers, user-profile
paths, e-mail and IP addresses and GPU UUIDs replaced, and every line is checked before it is kept
(if anything is left, nothing is written). Reading InfluxDB needs the collector's credentials, so
**Export (administrator)** asks through UAC and opens a window that shows the progress; it closes
by itself when the ZIP is saved, and the tray offers to show it in File Explorer. Collection goes on
meanwhile.

The ZIP holds:

| File | What |
|---|---|
| `report.md`, `report.json`, `events.csv` | the [incident report](incidents.md) for the window: findings, Windows events, configuration changes, data coverage |
| `metrics\<measurement>.csv` | every measurement this PC's dashboard uses, and the markers (changes, benchmarks, pauses, PC off), as InfluxDB returns them, for this PC only |
| `manifest.json` | the window, the resolution, row counts, limits reached, and the SHA-256 of every file |
| `README.txt` | how to read the files, and what was left out or cut short |

HWiNFO readings (hundreds a second) follow the window's length so an export stays a size InfluxDB
can serve in a few minutes: every sample up to 15 minutes; the mean and the max of each reading per
10 seconds up to 1 hour, per minute up to 6 hours, per 5 minutes up to 24 hours (the longest window).
Everything else is collected every 10 seconds or less often and is exported as recorded, up to a
million rows per measurement (README.txt says when that cut one short). On a PC with about 450
HWiNFO readings and InfluxDB on a Home Assistant box, 10 minutes took about 3 minutes and made a
5 MB ZIP.

The same from an elevated PowerShell in the setup folder (any window, other options):

```powershell
.\scripts\Export-Diagnostics.ps1 -Start '2026-12-08 21:00' -End '2026-12-08 21:20' -Redact
```

## Where the numbers come from

The Telegraf service writes its own counters (readings gathered, written, dropped, errors, buffer
size) every interval to `C:\ProgramData\wintelefluxana\status\collector.json`, kept under 256 KB
plus one older file. Only those counters and the names of the Telegraf plugins are written: no
host name, database name, address, credential or sensor value (an allow-list in the config, tested
against the real Telegraf binary). The tray reads the end of that file every 15 seconds; it never
reads `telegraf.conf` or any credential, and it never queries InfluxDB or Grafana itself.

The dashboard's **Dropped metrics**, **Write errors** and throughput panels, and the
telemetry-dropped alert, count only the InfluxDB output, so this extra output does not change them.

## Updates

About two minutes after sign-in, and then at most once a day, it asks GitHub for the latest release
(`api.github.com`, 15-second timeout; nothing about your PC is sent beyond what any web request
reveals). The answer is remembered in `%LOCALAPPDATA%\wintelefluxana\tray-state.json`. A newer
version changes the menu item to **Update available**, which opens the release page. The tray never
downloads or installs anything: updating needs administrator rights, see
[installation](installation.md#upgrade-repair-and-rollback).

## Settings

**Settings...** opens the installer's settings window (the installed `install.ps1 -ChangeSettings`,
with the normal UAC prompt) at **Change the settings of this install**: the options (gaming panels,
GPU power connector panels, keep unsent data on disk, tray icon, **stay paused after a restart**),
the case display and, for a local install, history and Grafana access, all pre-filled with what is
installed now. Applying them upgrades the install in place with those settings. It opens only after
checking that its folder and every file in it can be changed only by
administrators and that no link or junction leads there. If the check fails it says why, and you
can run the installer yourself from an elevated PowerShell.

## Without the tray

| Instead of | Use |
|---|---|
| the status dot | the dashboard's **Collector & pipeline health** row, or `Get-Service wintelefluxana-telegraf` |
| Open dashboard | `http://127.0.0.1:3000/d/wintelefluxana-gaming` (local install), or your Grafana. A remote install links only to the address you give it (**Settings...** or `-DashboardLink`); without one the item reads **Dashboard: open it in your Grafana**, greyed out |
| Check for updates | the [releases page](https://github.com/Berman510/wintelefluxana/releases) |
| Pause / resume | `Set-Collection.ps1 -Action Pause` / `-Action Resume` from an elevated PowerShell (above) |
| Start / stop benchmark | `Start-Benchmark.ps1` / `Stop-Benchmark.ps1` ([benchmarks](benchmarks.md)) |
| Settings | `.\install.ps1 -ChangeSettings` (or `-Interactive`) from an elevated PowerShell in the setup folder |
| Rescan hardware | `.\rescan-hardware.ps1` from an elevated PowerShell in the setup folder |
| Export diagnostics | `.\scripts\Export-Diagnostics.ps1 -Start ... -End ... -Redact` from an elevated PowerShell in the setup folder |

## Security

- Runs as the signed-in user, not elevated (it refuses to run as administrator), one copy per
  Windows session. There is no privileged helper in this phase.
- No console window: the sign-in task starts Windows PowerShell through Windows' own
  `conhost.exe --headless` (Windows 10 2004 and later), because `-WindowStyle Hidden` is ignored
  when Windows Terminal is the default terminal.
- Its program files (`C:\Program Files\wintelefluxana\tray`) and the status folder can be read by
  users and changed only by administrators; the installer checks this and rolls back otherwise.
- It opens only `http` and `https` links, without user names or passwords in them.
- Memory: about 140 MB working set (a Windows PowerShell process with Windows Forms); CPU at idle
  under 0.01 % of a 16-thread machine (measured over 60 s).

## Limits

- One account per PC. Fast user switching to another account shows no icon there.
- An uninstall or upgrade ends the running tray abruptly; its icon stays until the pointer passes
  over it (a Windows behaviour).
- Each pause, resume, benchmark start and stop asks for administrator rights (UAC). The privileged
  helper of [phase 2](tray-design.md#phase-2-security-proof-of-concept) could remove the prompts later.
- Annotations and incident reports are not in the tray: use `Add-Annotation.ps1` and
  `Get-IncidentReport.ps1`.
