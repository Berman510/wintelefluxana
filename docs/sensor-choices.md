# Choosing sensors and panels, and starting with Windows (2.0)

[Back to the app design](app-design.md)

Two separate choices, both made in the [settings window](app-design.md#settings) or with `install.ps1`:

- **What is collected.** A sensor that is off is not written to InfluxDB and is not in the dashboard. What was stored before stays.
- **What the dashboard shows.** A panel or a sensor that is hidden is still collected, so it can be shown later with its history.

Everything is on by default. The choices list what is **off**, so a new device or sensor is collected and shown without
asking. They need the 2.0 collector; an install on the 1.x plugin has none.

## The choices file

`<DataDir>\sensor-choices.json`, changeable by administrators only, written by the installer inside its transaction (backed up
and rolled back like `hardware-profile.json`). No file means nothing is off.

```json
{ "schemaVersion": 1, "notCollected": ["<sensor id>"], "hiddenSensors": ["<sensor id>"], "hiddenPanels": ["<panel key>"] }
```

- **Sensor id:** the profile's `metricKey`, compared exactly (ordinal). A game's readings are the exception: their key names the
  process, so the id is `presentmon|<reading>|<unit>` (`reading` and `unit` as in the profile, lower case), one id for every
  game. A reading is a game's when it has the tag `process`.
- **Panel key:** `p<id>` for a panel with a fixed number (`p301`). Panels whose number depends on the hardware get a key made of what they
  show, never the number: `rest|<component>|<unit>`, `games|<unit>`, `device|<component>|<sensor>|<unit>`.
- An id or key that this PC does not have (now) is kept and ignored: the device may come back.
- Lists are sorted (ordinal) without duplicates. At most 5000 entries each, 512 characters an entry, no control characters.
- `src/scripts/SensorChoices.psm1` reads, checks and writes it for PowerShell: `Read-SensorChoice`, `Write-SensorChoice`,
  `Get-SensorChoiceId -Reading`, `New-SensorChoice`. An unreadable file is an error for the installer, never "nothing is off".

## Collector

`Wtf.Collector run ... --choices <file>` reads the file once at start. Readings whose id is in `notCollected` are not written.
The collector's profile (`--profile-out`) still lists them, so they can be turned on again; `wtf_collector_health.written` counts what was
written. A named file that is missing means nothing is off. One that cannot be read or is not valid is reported on
standard error, and everything is collected: losing data silently would be worse. `New-TelegrafConfig.ps1` always passes `--choices` with the 2.0 collector.

## Dashboard

`New-SensorDashboard.ps1 -ChoicesPath <file> -CatalogPath <file>`, passed on by `New-WtfDashboardSet`, so the installer and
**Rescan hardware** build the same dashboard. A sensor in `notCollected` or `hiddenSensors` is in no query, name or list of the
dashboard, also where a query would otherwise match it with others; a panel left without queries, and a row left without panels, is gone.
A hidden sensor does not turn up under "All other sensors" either, and neither do the sensors of a hidden panel. Without
choices the dashboard is exactly what it was. The case display leaves out what is not collected.

- Everything else keeps its panel, its place in a query and its name. Exception: a value that has several possible readings (CPU power in "Peak
  power", a tile of the case display) takes the next one for a hidden one. The catalog lists the first.
- A panel also goes when only limit lines of nvidia-smi are left in it.
- A sensor without a value is listed in "Sensors without a value yet" (`p3900`) when the sensors it shared its panels with are hidden.
- InfluxDB 3 matches nothing for a tag it never stored. So a sensor that is told apart from its namesake only by *not* having a tag
  (`hwinfoReading`) stays empty there if no sensor with that tag was ever collected.

`-CatalogPath` writes what there is to choose from, always complete, whatever is off (`<OutputDir>\dashboard-catalog.json`, copied to `<DataDir>`):

```json
{ "schemaVersion": 1,
  "sensors": [ { "id": "...", "group": "GPU 0 - NVIDIA GeForce RTX 5090", "name": "GPU Temperature", "unit": "°C", "hasValue": true } ],
  "sections": [ { "title": "GPU", "panels": [ { "key": "p301", "title": "GPU temperatures", "sensors": ["<sensor id>"] } ] } ] }
```

Sections and panels are in dashboard order. `group` is the device a person would look for, `name` the source's own name, with what tells it
apart added when a device has it twice. `unit` is as shown to people, and can be empty. A panel of the
Telegraf inputs (Windows, network, events) has no `sensors` member. Panels that are not a choice (the legend) are not listed.

## Installer

- `-ExcludeSensor <ids>`, `-HideSensor <ids>`, `-HidePanel <keys>`: each replaces its list; an empty list turns everything on. A list that is not given is
  kept. Refused (exit code 2, nothing changed) without the 2.0 collector, or when no sensor of the scan would be left to collect.
- `Invoke-Setup.ps1` accepts the three as arrays of strings, and its `state` answers with `choices` (the three lists) and `catalog` (the
  installed catalog), both null without the 2.0 collector or when there is no catalog yet.

## Starting with Windows

The app's tray starts from the PC's startup items, not from a scheduled task.

- Value `wintelefluxana` in `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run`: `"<InstallRoot>\app\wintelefluxana.exe" tray --startup`. Only
  administrators can change it, and it needs nobody's profile to be loaded. It shows in Task Manager under Startup apps.
- `tray --startup` ends at once, without a window, for an account the tray is not for: `tray.json` has `startFor`, the SID of
  the tray's user, or `*` for every account. Started any other way, the tray does not look at it.
- `-TrayStartup` / `-TrayStartup:$false` turns it on or off (`settings.trayStartup`; on by default with the tray, kept by upgrades). Off: the tray is installed, and starts from the Start menu.
- Someone may turn the entry off in Task Manager (`...\Explorer\StartupApproved\Run`, HKLM or HKCU). An upgrade respects that; `state` says so
  in `trayStartup` (`on`, `off`, `disabled`). Giving `-TrayStartup` outright turns it on again.
- An install that has the scheduled task `wintelefluxana-tray` of an earlier version and records it as its own loses it in the same transaction; the rollback
  restores it. Without an app package the PowerShell tray keeps its task.
- The uninstaller removes the value only when it starts this install's program, and says when it left another one.

**Starting the tray after an install** happens in the session of the signed-in user and never with administrator rights. The installer then
checks that the tray is running, still a few seconds later, tries once more if not, and says what is true: started, or that it starts at the next sign-in or from the Start menu.

## Start menu

`wintelefluxana` in the Start menu for every user (`<CommonPrograms>\wintelefluxana.lnk`), with or without the tray, whenever the app is installed:
`app\wintelefluxana.exe open`. It starts the tray if it is not running (not when the tray is turned off in the settings), then opens the settings window. The MSI's own entry,
**wintelefluxana setup**, stays. The installer records the shortcut (`paths.startMenu`), refuses to overwrite one that is not its own, and the uninstaller removes only its own.

## Settings window

- **General:** "Start with Windows" under the tray icon, off and greyed out without the tray. When Task Manager has it disabled, it is unticked and says why.
- **Sensors:** every sensor of the catalog in a tree by `group`, with a box each and one for the group (three states), a search field, "All" and "None", and how many
  of how many are collected. A sensor without a value says so.
- **Dashboard** (a tab of its own, after Sensors): "Panels" (sections, panels) and "Sensors" (as above) to show. A sensor that is not collected is greyed out here and says why. A hidden
  sensor is hidden in every panel. When no dashboard is sent to Grafana, the tab says that the changed `dashboard.json` has to be imported.
- **About:** a link to https://wtfa.bermanoc.net/.
- Only changed lists are sent. Ids that are off and not in the catalog are kept.
