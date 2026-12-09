# Tray icon

An optional icon in the Windows notification area: whether collection is working, links to the
dashboards, and a notice when a new release is out. It is a convenience: everything it shows or
does has a way without it (below), and closing it changes nothing about collection.

Design, security reasoning and the phases after this one: [tray-design.md](tray-design.md).

## Turning it on and off

```powershell
.\install.ps1 -Upgrade -Tray                      # for whoever is signed in at the console
.\install.ps1 -Upgrade -Tray -TrayUser alice      # for another account on this PC
.\install.ps1 -Upgrade -Tray:$false               # remove it
```

The wizard (`.\install.ps1 -Interactive`) has it under **Options**. Upgrades keep the choice.
It starts at that user's sign-in, and right after installing if they are signed in.
`uninstall.ps1` removes it.

## What it shows

The dot is the worst of three lines in its menu:

| Line | Green | Amber | Red | Grey |
|---|---|---|---|---|
| **Collector** (the Telegraf service) | running and reporting | | stopped, missing, or no report for 3 intervals (at least 45 s) | not reported yet |
| **HWiNFO** | readings arriving | the count stopped increasing: HWiNFO closed, or the Free version's 12-hour limit | | not configured, or not enough samples yet |
| **InfluxDB** | data written | write errors, data dropped, or the buffer filling | | nothing to write yet, or Telegraf just restarted |

Grey means "not known", never "fine". A balloon appears when the state goes from green to amber or
red, not while a game or presentation runs full screen (Windows' quiet mode).

The menu also has **Open dashboard**, **Open case display** (when generated), **Check for updates**,
**Settings (administrator)...** and **Exit**. Double-click opens the dashboard.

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

**Settings (administrator)...** runs the installed `install.ps1 -Interactive` with the normal UAC
prompt, only after checking that its folder and every file in it can be changed only by
administrators and that no link or junction leads there. If the check fails it says why, and you
can run the installer yourself from an elevated PowerShell.

## Without the tray

| Instead of | Use |
|---|---|
| the status dot | the dashboard's **Collector & pipeline health** row, or `Get-Service wintelefluxana-telegraf` |
| Open dashboard | `http://127.0.0.1:3000/d/wintelefluxana-gaming` (local install) or your Grafana |
| Check for updates | the [releases page](https://github.com/Berman510/wintelefluxana/releases) |
| Settings | `.\install.ps1 -Interactive` from an elevated PowerShell |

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
- Benchmark and database actions are not in the tray yet: they need the privileged helper of
  [phase 2](tray-design.md#phase-2-security-proof-of-concept) and later.
