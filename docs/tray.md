# Tray icon

An icon in the Windows notification area (next to the clock). It shows whether collection is working, opens the dashboards,
pauses and resumes collection, runs benchmarks, exports diagnostics, opens the settings, and tells you when a new
release is out.

A new install adds it by default for whoever is signed in at the console (the PC's own screen and keyboard). It is a
convenience: everything it shows or does can be done [without it](#without-the-tray), and closing it changes nothing
about collection.

The tray is part of the program `wintelefluxana.exe` ([the app](installation.md#the-app)), new in 2.0.
An install without that program, such as one from a source checkout, uses the PowerShell tray of 1.x. It has the same
menu, wording and rules, so this page holds for both. What differs is under [Limits](#limits) and [Security](#security).

Design, security reasoning and later phases: [tray-design.md](tray-design.md).

Words used on this page:

- **Telegraf:** the Windows service that collects the readings and sends them on. It runs with or without the tray.
- **InfluxDB:** the database that stores the readings. **Grafana:** the program that draws the dashboards.
- **UAC:** the Windows prompt that asks for administrator rights.

## What it shows

The icon is a small bar chart with a status badge. The badge shows the worst of the three status lines in its menu.

![The tray icon's menu: collector, HWiNFO and InfluxDB healthy; open the dashboard or the case display, pause, start a benchmark, export diagnostics, check for updates, settings, rescan hardware and exit](images/tray-menu.png)

| Line | Green dot | Amber dot | Red dot | Blue arrow ("starting") |
|---|---|---|---|---|
| **Collector** (the Telegraf service) | running and reporting | | stopped, missing, or no report for 3 intervals (at least 45 s) | not reported yet |
| **HWiNFO** or **Sensors** (the hardware readings) | readings arriving | a problem with the readings (below) | | not configured, or not enough information yet |
| **InfluxDB** | data written | write errors, data dropped, or the buffer filling | | nothing to write yet, or Telegraf just restarted |

- A grey pause badge means collection is [paused](#pausing-collection) on purpose.
- The blue arrow means "not known yet", never "fine". While the collector is not running and reporting,
  the other two lines are unknown too.
- A notification appears when the state goes from green to amber or red, but not while a game or presentation runs full
  screen (Windows' quiet mode).
- Hovering over the icon shows a short form of the three lines.

### When the second line turns amber

On a 2.0 install the line follows the collector's own report. It is called **HWiNFO**, or **Sensors** on a PC that uses
LibreHardwareMonitor instead. It turns amber when:

- two collection rounds in a row gave no readings: HWiNFO is closed (or the Free version's 12 hours are over), LibreHardwareMonitor
  could not read the sensors, or no sensors were found;
- readings were read but could not be stored, or came with errors;
- the collector stopped reporting while Telegraf goes on (said after 45 seconds, or ten intervals when they are shorter);
- a game's frames are recorded under another program's name (HWiNFO only, [below](#a-game-under-the-wrong-name)).

On a 1.x install it turns amber when the number of readings stops increasing (HWiNFO closed, or the Free version's
12-hour limit), when readings arrive with errors, or for the wrong game name.

When the status cannot be read at all, the compiled tray says so in the first line and in the tooltip, and calls the
other two unknown. It never leaves the last known state there.

### "Not measured"

**Not measured: ...** appears below the three lines when the last hardware scan found no value for some kinds of
readings, such as CPU temperatures. It gives the reason, for example that the PawnIO driver (which some sensors need)
is not installed. Choose it for the full list and what to do. It does not change the icon: a PC can be healthy without
those readings.

### A game under the wrong name

HWiNFO can record a game's frames under another program's name (seen with 8.70: hours of a game under
`powershell.exe`). The **Gaming** panels leave desktop programs out, so they are empty although everything seems to work.

Once a minute the tray compares the program HWiNFO names with the one in front. If the one in front keeps the GPU busy
and the named one does not use it, three times in a row, the HWiNFO line turns amber. A notification says so once you
leave the full-screen game.

Restart HWiNFO: from then on the game has its own name. What was recorded before keeps the wrong one.

### The menu

| Item | What it does |
|---|---|
| **Open dashboard** | opens your dashboard; so does a double-click on the icon |
| **Open case display** | the dashboard for a small screen: its [kiosk link](dashboard.md#kiosk-mode-setup) when the installer made one (also for a Grafana server), otherwise the local case display |
| **Pause collection...** / **Resume collection...** | [stops and starts collecting](#pausing-collection) |
| **Start benchmark...** / **Stop benchmark** | [measures a run of a game or test](#benchmarks) |
| **Change the game of the last benchmark...** | shown when more than one program was recorded |
| **Export diagnostics** | [saves this PC's data](#exporting-diagnostics) for a time window as one ZIP file |
| **Check for updates** | [updates](#updates) |
| **Settings...** | the [settings window](#settings) |
| **Rescan hardware...** | reads the PC's hardware again, below |
| **Exit** | closes the tray; collection goes on |

### Rescan hardware

Use **Rescan hardware...** after you add, remove or change hardware (a GPU, a WireView Pro II, a fan controller, a
drive).

1. The tray asks first, then runs `rescan-hardware.ps1` from the setup folder as administrator (a UAC prompt).
2. The script reads the sensors again and lists the devices that came or went.
3. It rebuilds this PC's dashboards with the install's settings, with the panels of every device found and no option to
   set for any of them. A device no panel is made for appears in **All other sensors** (on a 1.x dashboard, under
   **Other devices**).

The service is not touched: it already sends every sensor that is not turned off. A local install's Grafana gets the new
dashboards straight away. With your own Grafana they are sent there when the install has a saved token (given once with
`-GrafanaToken`); otherwise the window says which files to import ([how](installation.md#4-import-the-dashboard)).

The PowerShell window that opens (with the PowerShell tray, **Settings...** too) closes by itself 15 seconds after the
work is done; any key closes it sooner. It stays open until you press Enter when something failed, or when there is
something for you to do, such as files to import.

## Pausing collection

**Pause collection...** stops collecting until you resume. Windows asks for administrator rights.

| Install | Paused | Never touched |
|---|---|---|
| Local (`-Local`) | Telegraf, then the local Grafana and InfluxDB | HWiNFO |
| Remote InfluxDB/Grafana | Telegraf only | HWiNFO, your InfluxDB and Grafana |

- The icon shows the grey pause badge. **Resume collection...** starts everything again (InfluxDB first).
- A pause lasts until you resume it, **also across restarts**. The service and the local tasks are set not to start with
  Windows until you resume, which puts back how they started before.
- To have a restart end a pause instead, untick **Stay paused after a restart** in **Settings...** (the installer option
  `-ResumeAfterRestart`).
- The paused time appears on the dashboard as a grey **Collection paused** region, so the gap does not look like an
  outage. Telegraf writes it once it runs again. An upgrade or repair also ends a pause.

Without the tray, from an elevated PowerShell (one started with **Run as administrator**):

```powershell
& 'C:\Program Files\wintelefluxana\tray\Set-Collection.ps1' -Action Pause
& 'C:\Program Files\wintelefluxana\tray\Set-Collection.ps1' -Action Resume
```

`-KeepAfterRestart:$true` or `:$false` on a pause overrides the install's choice for that pause.

## Benchmarks

A benchmark records one run of a game or test, so that you can compare it with another run. [Benchmarks](benchmarks.md)
explains the numbers.

1. Choose **Start benchmark...** and fill in the fields below.
2. Press **Start (administrator)** and approve the UAC prompt.
3. Switch to the game.
4. Choose **Stop benchmark** when you are done, or let a session with a length stop by itself.
5. A notification shows the result line (FPS, GPU temperature, length), unless a game is full screen.

| Field | What to enter |
|---|---|
| **Name** | the same name before and after a change, to [compare](benchmarks.md#listing-and-comparing) the runs |
| **Game** | leave **Detect automatically**, or pick or type a program (below) |
| **Length** | seconds (5 to 7200); 0 runs until you choose **Stop benchmark** |
| **Delay** | seconds (0 to 600) to switch to the game before the session starts |
| **Notes** | what is being tested, for example a driver version |

### Choosing the game

- **Detect automatically** (the default) finds the game by the frames it draws, also a game or test that opens later, as
  [in 3DMark](benchmarks.md#3dmark-and-other-tests-that-open-their-own-program).
- Or pick an open program from the list, or type a name: the program's name, not the game's title (a window title typed
  in full is recognised). The program of the last benchmark is chosen again while it is running.
- Without [frame capture](benchmarks.md#setting-up-frame-capture) (the option that records every frame), the tray asks
  before it starts for a program that is not running, because that one has FPS only if it starts in time.

### While it runs

- The menu shows **Stop benchmark: name (elapsed)...** and **Cancel benchmark** (the session is kept, marked aborted),
  and the tooltip says a benchmark is running.
- If frame capture is set up but cannot capture this run, the session goes on without exact FPS, and a notification says
  why.
- With frame capture set up (`-FrameCapture`), sessions from the tray capture every frame too, and the temperatures,
  power and load are those of the time the game was drawing.
- You cannot start a benchmark while collection is paused, or pause collection while a benchmark runs: the session would
  have no data.

The session appears on the dashboard as a purple region, and its results in `Get-Benchmark.ps1` and
`Compare-Benchmark.ps1`.

### Which one was the game?

With frame capture every program's frames are recorded. When more than one drew for a while, the tray shows them after
the benchmark, once nothing fills the screen any more: their frames, how long they drew, and their average FPS.

- The [likely one](benchmarks.md#which-program-is-measured) is measured already: **Keep this result**, or closing the
  window, needs nothing more.
- If you pick another one, press **Use the other one (administrator)**. Windows asks for administrator rights once more,
  and its result replaces the session's.
- **Change the game of the last benchmark...** in the menu shows the same choice again.

This choice is in the compiled tray. The PowerShell tray shows the result, and `Stop-Benchmark.ps1 -App` changes it.

### Where sessions are kept

A session is a file on disk, shared with the scripts:

- Benchmarks from the tray: `%ProgramData%\wintelefluxana\users\<your SID>\benchmarks` (your SID is Windows' ID for your
  account). Only administrators can change the folder; you can read it. Whichever account approves the UAC prompt, the
  elevated process writes in no profile.
- Sessions you started without administrator rights, and those from before 2.0.1, are in your profile.
- The tray, `Get-Benchmark.ps1` and `Compare-Benchmark.ps1` list sessions from both places. The tray stops only those in
  the first one; for the others it [says what to do](benchmarks.md#interrupted-sessions).
- Uninstalling keeps the `%ProgramData%` folder unless all local data is removed (`-RemoveData`).
- With [the tray for every user](#for-every-user), a session is for the account whose tray started it.

The database credentials are the reason for the UAC prompt: the session reads the collector's InfluxDB credentials, as
`Start-Benchmark.ps1` does in an elevated PowerShell.

### Restarts and crashes

Because the session is a file, exiting or restarting the tray loses nothing.

If Windows restarted or crashed during a session, the tray says so when it starts and offers **Finish benchmark cut short
by a restart...**. That records it as `interrupted` with the restart time ([details](benchmarks.md#interrupted-sessions)).
The Fast Startup caveat there applies: after a plain **Shut down**, Windows keeps its old boot time, so the session looks
still running; stop it normally.

## Exporting diagnostics

**Export diagnostics** saves this PC's data for a time window as one ZIP file, to look at elsewhere or to send to a
vendor or a forum.

1. Choose what time you want:
   - **Last 30 minutes...**
   - **Around a crash:** up to 15 crash events of the last 24 hours, newest first: GPU driver faults and timeouts,
     hardware errors (WHEA), restarts without a shutdown, application crashes and hangs. These are the sources of the
     dashboard's red markers, read from Windows' own logs. One exports 10 minutes before it to 2 minutes after.
   - **Custom range...:** type the start and end as you would say them: `30 minutes ago`, `now`, `yesterday at 10pm`,
     `last monday 22:30`, `noon`, `3 days ago`, or a date such as `2026-12-08 21:14`. A time of day alone is the most
     recent one (`10pm` typed in the morning is last night's). The dialog shows the times it understood, in local time,
     before anything runs.
2. Choose the kind of export:
   - **Shareable** (the default), for a vendor, a forum or a bug report: hardware readings, event sources and IDs,
     marker kinds. No names, serial numbers, messages or notes.
   - **Full**, for your own analysis: everything recorded for this PC in the window, including its name, event messages
     and serial numbers. Do not post it.
3. Press **Export (administrator)** and approve the UAC prompt (reading InfluxDB needs the collector's credentials). A
   window shows the progress and closes by itself when the export is done.
4. The tray copies the finished ZIP into your exports folder, checks that the copy is identical (SHA-256), and offers to
   show it in File Explorer.

**Open exports folder** opens `%LOCALAPPDATA%\wintelefluxana\exports`. Collection goes on meanwhile. Nothing is uploaded
anywhere.

### What is in the ZIP

| File | What |
|---|---|
| `report.md`, `report.json`, `events.csv` | the [incident report](incidents.md) for the window: findings, Windows events, configuration changes, data coverage |
| `metrics\<measurement>.csv` | the measurements (the database's tables) of the export schema, for this PC only: time in UTC, then tags, then fields |
| `manifest.json` | the export schema version, the privacy mode, the window, per measurement its status, resolution, rows, first and last time and the limits reached, and the SHA-256 of every file |
| `README.txt` | how to read the files, and what was cut short, failed or had no data |

A measurement's status in the manifest is one of:

- `ok`;
- `empty`: no data in the window;
- `truncated`: a limit cut it short (the manifest says which limit and the last time it reaches);
- `failed`: the query failed (the manifest gives the kind of failure, never the error text);
- `absent`: InfluxDB has no such measurement.

A privacy problem is never one of these: it stops the export, and nothing is saved.

### What a shareable export holds, and what it does not

The export schema (version 1) names every measurement exported and, for a shareable export, every tag and text field it
keeps. A tag is a label stored with a reading, such as which GPU it is. Numeric fields are always kept. Everything else is
never queried.

| Measurement | Tags kept | Text kept |
|---|---|---|
| `hwinfo` (1.x) | sensorName, sensorInst, readingName, unit, sensorType | - |
| `wtf_sensor` (2.0) | component, sensor, reading, unit, source and the tags that tell instances apart (GPU, core, rail, drive, process...); not the adapter name | - |
| `wtf_collector_health` (2.0) | source | state |
| `nvidia_smi` | name (GPU model), index, arch, compute_mode, pstate | driver_version, cuda_version, vbios_version, display_active |
| `gpu_pcie_health` (1.x) | gpu | classification |
| `win_cpu`, `win_net` | instance, objectname | - |
| `cpu` / `win_system` / `diskio` | cpu / objectname / name | - |
| `internal_agent`, `internal_write` | version, go_version, wtf_collector (and output) | - |
| `win_eventlog` | Source, EventID, Level, LevelText, Channel | - (no message, no event data) |
| `wtf_annotation`, `wtf_downtime`, `wtf_collection_pause` | category, kind, scope | - (no titles or notes) |
| `wtf_benchmark`, `wtf_benchmark_span` | session, status | coverage_source, gpu_selection, sampled_fps_note, telemetry_window (no benchmark name, notes or game) |

Left out of a shareable export:

- the PC's host name, user and domain names;
- event messages and event data, and the titles and text of notes, changes and benchmarks;
- GPU UUIDs and serial numbers. Drive serial numbers inside HWiNFO drive names (`Drive: <model> (<serial>)`) are replaced
  with `(serial removed)`, and any value equal to one of this PC's identifiers is replaced with `<removed>`;
- in 2.0 data, a network adapter's name (which you can choose in Windows); its sensor is numbered (`nic[adapter 1]`).

The incident report in the ZIP leaves out event messages and the titles and text of changes, and replaces names.

**Checked before it is saved.** The finished ZIP, every file in it and every file name, is read once more and refused if
it holds any of:

- this PC's actual identifiers, collected for the check (never written): its names (NetBIOS, DNS, domain), user names and
  account SIDs, the profile folder, MAC and network addresses, serial numbers and UUIDs from Windows, HWiNFO and
  nvidia-smi, and the addresses of the InfluxDB and Grafana servers and the InfluxDB user name;
- the install's credentials (InfluxDB password or token, Grafana token), checked in a full export as well;
- generic formats: e-mail addresses, IPv6 and MAC addresses, account SIDs, network paths, user profile paths, GPU UUIDs,
  tokens and `password=`-style text.

**What it still holds, and limits of the check:**

- hardware models and driver, firmware and Windows versions; sensor and reading names; game program names in the
  PresentMon readings (PresentMon records frames);
- the times of events and markers (the incident report shows them in this PC's local time), and a random benchmark
  session id;
- any combination of hardware and times can still be distinctive;
- IPv4 addresses are checked as this PC's and its servers' own addresses, not as a pattern (a version number such as
  `10.0.26100.1` looks like one);
- generic account names (`admin`, `telegraf`, `grafana`...) are not treated as identifiers: they identify nobody and are
  words an export holds anyway.

The check is exact. If it ever refuses an export for something that is not personal (a user name that is also a word in a
sensor name), make a full export and share only what you choose.

### Limits

The longest window is 24 hours. How detailed the sensor readings are (hundreds a second in 1.x, hundreds each interval in
2.0) follows the window's length:

| Window | Sensor readings exported |
|---|---|
| up to 15 minutes | every sample |
| up to 1 hour | mean and max of each reading per 10 seconds |
| up to 6 hours | mean and max per minute |
| up to 24 hours | mean and max per 5 minutes |

Everything else is exported as recorded. An export stops at:

- a million rows per measurement;
- 3000 sensor series per measurement (InfluxDB 1.x and 2.x; 3.x cannot limit series, so there the other limits bound it);
- 600 MB from InfluxDB per measurement, and 2 GB in all;
- 10 minutes per query, and 45 minutes in all;
- less than 3 GB free disk at the start (1 GB while it runs).

One export runs at a time.

One example measured on a PC with about 450 HWiNFO readings and InfluxDB 1.x on a Home Assistant box: a shareable export
took about 20 seconds and used about 240 MB of memory for each of these windows:

| Window | Rows | From InfluxDB | ZIP |
|---|---|---|---|
| 10 minutes | 266,000 HWiNFO rows | 27 MB | 3.5 MB |
| 1 hour | 163,000 rows of 10 s means and maxima | | 2.3 MB |
| 6 hours | 140,000 rows of 1-minute means and maxima | | 3.9 MB |

The work folder holds at most one measurement's download at a time.

### Where it is kept

The export works in `%ProgramData%\wintelefluxana\diagnostics`. Only administrators can change it, and it is checked like
the benchmark capture folders before each use.

- `work\` is used while it runs. Raw downloads never leave it, and what an interrupted export left is deleted by the next
  one.
- `exports\` keeps the newest 10 finished ZIPs. A ZIP is written under a temporary name, checked, then renamed into
  `exports\`: a ZIP there is complete.
- `tray\` holds the outcome the tray reads.

The tray's account (only it) gets read access to its own ZIP and outcome, and copies the ZIP to
`%LOCALAPPDATA%\wintelefluxana\exports` itself, not elevated. Uninstalling removes the diagnostics folder unless you keep
reports (`uninstall.ps1 -KeepReports`); your own copies stay either way.

The same export from an elevated PowerShell in the setup folder (any window, and more options):

```powershell
.\scripts\Export-Diagnostics.ps1 -Start '2026-12-08 21:00' -End '2026-12-08 21:20'
.\scripts\Export-Diagnostics.ps1 -Start '2026-12-08 21:00' -End '2026-12-08 21:20' -Privacy Full -OutDir C:\Temp
```

## Updates

About two minutes after sign-in, and then at most once a day, the tray asks GitHub for the latest release
(`api.github.com`, 15-second timeout; nothing about your PC is sent beyond what any web request reveals). The answer is
remembered in `%LOCALAPPDATA%\wintelefluxana\tray-state.json`.

A newer version changes the menu item to **Update available: *version*...**, and a notification says so. After a restart
of the tray a remembered update is back in the menu at once, but the tray asks GitHub again before the notification,
because a newer release may be out by then.

The tray installs nothing by itself. **Check for updates**, **Update available** and a click on the notification open the
update window, which asks GitHub again and then says one of these:

- **You have the latest release**, with its version.
- **Version ... is available**, with the installed and the new version, a link to the release page, and the buttons
  **Update** and **Cancel**.
- **Version ... is not set up yet**: its package is on this PC already. **Finish the update** opens its setup.
- **The versions could not be compared**, with both versions and **Try again**.
- **Could not check for updates**, why, and **Try again**.

**Update** asks for administrator rights with the normal UAC prompt; No returns to the window. Then a window of its own:

1. downloads the release's Windows Installer package from GitHub, with its progress (**Cancel** stops here and leaves
   nothing behind);
2. checks its SHA-256, its signature and publisher, and its version ([how](security.md#updates-from-the-tray));
3. installs the package, without a restart;
4. opens the new version's setup window, which upgrades with your settings right away. It stops for a question only when
   there is one, such as which sensors to use on a PC that still has 1.x, or HWiNFO being closed.

When something fails, the window says why and which version still runs, and offers **Try again**. If the package was
installed but setup did not finish, **Finish the update** is in the menu. A failed upgrade puts the previous version back,
as [every upgrade](installation.md#upgrade-repair-and-rollback) does. When Windows wants a restart first, the window says
so: restart the PC, then choose **Finish the update**.

The PowerShell tray, and a tray of 2.1.0 or older, cannot do this: there the menu item opens the release page, and you
[install the package yourself](installation.md#with-the-windows-installer-package).

**Finish the update to *version*...** appears when the installed Windows Installer package is newer than the collector:
the package brings the setup files, and the collector is updated by setup
([why](installation.md#with-the-windows-installer-package)). It opens that setup, with the normal UAC prompt, and a
notification says so once each time the tray starts. It is gone once setup has finished. The tray is updated by setup too,
so a tray from before 1.14.0 does not have this item.

## Settings

**Settings...** opens the [settings window](installation.md#the-settings-window): tabs with every setting of the install at
once, filled with what is installed now, with one UAC prompt. Applying them runs the installer with what you changed.

The window opens only after a check that its folder and every file in it can be changed only by administrators, and that
no link or junction leads there. If the check fails it says why, and you can run the installer yourself from an elevated
PowerShell.

The PowerShell tray opens the installer's questions in a console instead (`install.ps1 -ChangeSettings`), after the same
check.

## Turning it on and off

A new install adds it unless you pass `-Tray:$false` or untick it in setup.

With nobody signed in at the console (a remote or scripted install), it is left out and the installer says how to add it,
unless the install asks for [the tray for every user](#for-every-user). To add it to an existing install, or remove it,
from an elevated PowerShell:

```powershell
.\install.ps1 -Upgrade -Tray                      # for whoever is signed in at the console
.\install.ps1 -Upgrade -Tray -TrayUser alice      # for another account on this PC
.\install.ps1 -Upgrade -TrayAllUsers              # for every account that signs in to this PC
.\install.ps1 -Upgrade -TrayAllUsers:$false       # back to one account (the one signed in, or -TrayUser)
.\install.ps1 -Upgrade -Tray:$false               # remove it
```

Run these in `C:\Program Files\wintelefluxana\setup`, or the same through the one-line installer:

```powershell
& ([scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))) -Upgrade -Tray
```

- The [settings window](installation.md#the-settings-window) has it on the **General** tab.
- Upgrades keep the choice: an install without the tray does not get it by an upgrade.
- It starts at that user's sign-in, and right after installing if they are signed in.
- `uninstall.ps1` removes it.

### Starting with Windows

The tray is one of the PC's startup items, `wintelefluxana` (Settings > Apps > Startup, or Task Manager >
**Startup apps**), and needs no scheduled task. **wintelefluxana** in the Start menu starts it when it is not running, and
opens its settings.

```powershell
.\install.ps1 -Upgrade -TrayStartup:$false        # do not start it with Windows
.\install.ps1 -Upgrade -TrayStartup               # start it with Windows
```

- The settings window has the same as **Start with Windows**. Upgrades keep the choice.
- Turned off in Windows' own list, it stays off through upgrades, until `-TrayStartup` or the settings window turns it on.
- Windows starts the item for everyone who signs in. For an account the tray is not for, it ends at once, without a
  window or an icon. One you start from the Start menu runs for any account.
- An upgrade from a version with a scheduled task removes that task. If the task was turned off, the tray stays off.
- After an install the installer starts the tray for whoever had one running and whoever it is for, waits a few seconds
  and looks whether it still runs. If it does not, it tries once more and then says so.

The PowerShell tray (an install without the app) keeps its scheduled task; `-TrayStartup:$false` needs the app.

### For every user

With `-TrayAllUsers` (**Tray icon for every user** in setup and the settings), the tray starts at each person's own
sign-in, in their own session, not elevated, from the [startup item](#starting-with-windows) (the PowerShell tray: from a
scheduled task for the **Users** group).

- Everything in it works for each of them: status, links, pausing, benchmarks and diagnostics exports.
- Each action that needs administrator rights still asks Windows for them, and acts for the account whose tray asked: an
  export can be read by that person only, and a benchmark is kept for that person.
- A standard (non-administrator) account gets the same actions: someone types an administrator's password at the prompt
  ([where its benchmarks are kept](#where-sessions-are-kept)).
- It needs nobody signed in at install time, so it also suits remote or scripted installs.
- Upgrades keep the choice.

## Without the tray

The commands in this table run from an elevated PowerShell. Those starting with `.\` run in the setup folder.

| Instead of | Use |
|---|---|
| the status dot | the dashboard's **Collector & pipeline health** row, or `Get-Service wintelefluxana-telegraf` |
| Open dashboard | local install: `http://127.0.0.1:3000/d/wintelefluxana-gaming2` (on the 1.x plugin `wintelefluxana-gaming`). Your own Grafana: its address. A remote install's tray links only to the address you give it (**Settings...** or `-DashboardLink`); without one the item reads **Dashboard: open it in your Grafana**, greyed out |
| Check for updates | the [releases page](https://github.com/Berman510/wintelefluxana/releases), and [the package](installation.md#with-the-windows-installer-package) from there |
| Finish the update | **wintelefluxana setup** in the Start menu |
| Pause / resume | [`Set-Collection.ps1`](#pausing-collection) |
| Start / stop benchmark | `Start-Benchmark.ps1` / `Stop-Benchmark.ps1` ([benchmarks](benchmarks.md)) |
| Change the game of the last benchmark | `Stop-Benchmark.ps1 -Id latest -App <program>` |
| Settings | **wintelefluxana** in the Start menu, or `.\install.ps1 -ChangeSettings` (or `-Interactive`) |
| Rescan hardware | `.\rescan-hardware.ps1` |
| Export diagnostics | `.\scripts\Export-Diagnostics.ps1 -Start ... -End ...` (add `-Privacy Full` for everything) |

## Where the numbers come from

The Telegraf service writes its own counters (readings gathered, written, dropped, errors, buffer size) every interval to
`C:\ProgramData\wintelefluxana\status\collector.json`, kept under 256 KB plus one older file.

Only those counters and the names of the Telegraf plugins are written: no host name, database name, address, credential or
sensor value (an allow-list in the configuration, tested against the real Telegraf program). The tray reads the end of that
file every 15 seconds. It never reads `telegraf.conf` or any credential, and it never queries InfluxDB or Grafana itself.

With the 2.0 collector the file also has the collector's health line (`wtf_collector_health`): which source it reads, how
many readings it read and wrote, its errors, how long it took, and one word for the outcome.

The kinds of readings the PC does not give are in `tray.json` (`sensorSource` and `missingReadings`), written by the
installer and by **Rescan hardware...**: names from a fixed list, no values and no device names. Whether PawnIO is
installed is looked up in Windows' list of installed apps.

The dashboard's **Dropped metrics**, **Write errors** and throughput panels, and the telemetry-dropped alert, count only the
InfluxDB output, so this extra output does not change them.

## Security

- The tray runs as the signed-in user, not elevated (it refuses to run as administrator), one copy per Windows session.
- With `-TrayAllUsers`, it starts for every member of the Users group: still one copy per session, each as that session's
  user, never elevated. There is no privileged helper in this phase.
- The tray's program files (also `C:\Program Files\wintelefluxana\tray`) and the status folder can be read by users and
  changed only by administrators; the installer checks this and rolls back otherwise.
- It opens only `http` and `https` links, without user names or passwords in them.
- The compiled tray needs no console host and no PowerShell while it waits. It starts Windows PowerShell, by its full
  path, only for the actions above. It used about 55 MB working set (memory), of which 14 MB is its own, and 0.2 s of CPU
  time in two minutes (one measurement over 125 s, without a game).
- The PowerShell tray used about 140 MB working set (a Windows PowerShell process with Windows Forms), and under 0.01 % CPU
  of a 16-thread machine at idle (measured over 60 s).
- The PowerShell tray has no console window: its sign-in task starts Windows PowerShell through Windows' own
  `conhost.exe --headless` (Windows 10 2004 and later), because `-WindowStyle Hidden` is ignored when Windows Terminal is
  the default terminal.

## Limits

- One account per PC by default. Fast user switching to another account shows no icon there, unless you add
  [the tray for every user](#for-every-user).
- An uninstall or upgrade ends the running tray abruptly; its icon stays until the pointer passes over it (a Windows
  behaviour).
- The coloured dots of the menu's three lines are drawn grey by the PowerShell tray; the compiled one shows the colours.
  The icon has the right colour in both.
- Each pause, resume, benchmark start and stop asks for administrator rights (UAC). The privileged helper of
  [phase 2](tray-design.md#phase-2-security-proof-of-concept) could remove the prompts later.
- Annotations and incident reports are not in the tray: use `Add-Annotation.ps1` and `Get-IncidentReport.ps1`.
