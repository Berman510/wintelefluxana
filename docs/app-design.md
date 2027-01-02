# The compiled app (2.0)

One program, `wintelefluxana.exe` (project `src/app/Wtf.App`), replaces the PowerShell windows of 1.x. The PowerShell
scripts stay the engine: the installer, its transaction and rollback, benchmarks and exports are not rewritten.

| Command | What it is | Project | Replaces |
|---|---|---|---|
| `wintelefluxana.exe tray` | notification-area icon, as the signed-in user, never elevated | `Wtf.Tray` | `Start-Tray.ps1`, `Tray.psm1` |
| `wintelefluxana.exe setup` | setup wizard; asks Windows for administrator rights itself | `Wtf.Wizard` | `Install-Wizard.ps1` |
| `wintelefluxana.exe settings` | [settings window](#settings) of an install; asks Windows for administrator rights itself | `Wtf.Wizard` | `install.ps1 -ChangeSettings` |
| `wintelefluxana.exe open` | what the Start menu opens: the tray if it is not running, then the settings window | `Wtf.App` | |
| `wintelefluxana.exe update` | installs a newer release, in a window with its progress; the tray starts it as administrator | `Wtf.Tray` | |
| `wintelefluxana.exe --version` | prints the version, for checks | `Wtf.App` | |

Without arguments it is `setup`. Arguments it does not understand end it with exit code 2, without a window.

[Choosing sensors and panels, and starting with Windows](sensor-choices.md) has the contract for those settings, the startup entry and the Start menu.

The logic of each is kept out of the forms, in classes the test projects (`Wtf.Tray.Tests`, `Wtf.Wizard.Tests`) cover.

## Where it lives

- Installed: `<InstallRoot>\app\` (`C:\Program Files\wintelefluxana\app`), changeable only by administrators. The
  PC's startup items start `app\wintelefluxana.exe tray --startup`, the Start menu `app\wintelefluxana.exe open`.
- In a setup folder (the package, the ZIP, `<InstallRoot>\setup`): `app\` next to `install.ps1`. `setup` finds its
  setup folder there, or takes `--setup-dir <folder>`.
- The app package is built like the collector's: `tools/Build-App.ps1` writes a self-contained single file with a
  manifest (`app-manifest.json`: schema version, version, commit, SHA-256 per file). `install.ps1 -AppDir <folder>`
  takes one; without it, `app\` of the setup folder. The same trust rules apply as for the collector.
- A folder named `app` is the package only when it holds `app-manifest.json` or `wintelefluxana.exe`: in a checkout,
  `src\app` is source code.
- The install manifest records it: `settings.app` (`path`, `version`, `commit`, `manifestSha256`, `trust`),
  `settings.allowUntrustedApp`, `paths.appDir` and `dependencies.wtf-app`.
- Without an app package the installer uses the PowerShell tray and wizard, as in 1.x.

## Tray

Reads what `Start-Tray.ps1` reads: `<InstallRoot>\tray\tray.json` (settings) and `<DataRoot>\status\collector.json`
(health). Same menu, same wording, same security model as [the tray](tray.md). Elevated actions start the same scripts,
with the same validated, encoded requests, from the same checked folders.

- It does not run as administrator: it says so and ends. The compiled and the PowerShell tray take the same lock
  (`Local\wintelefluxana-tray`), so a session has one of them.
- **Settings** opens the [settings window](#settings): `<setup folder>\app\wintelefluxana.exe settings`, or the installed
  `<InstallRoot>\app\wintelefluxana.exe` when the setup folder has none. **Finish the update** opens the package's own
  setup window at `--start upgrade`, or its `msi\Open-Setup.ps1` when it has no app. Both start through the UAC prompt, after
  the path check of the whole folder. **Rescan hardware** runs its script.
- **Check for updates** opens the [update window](tray.md#updates). Its **Update** starts the installed
  `app\wintelefluxana.exe update --version <version>` as administrator.
- `tray.json` also has `sensorSource` (`lhm`, `hwinfo`, or empty for the 1.x plugin) and `missingReadings` (the kinds of
  readings this PC has none of, by fixed names).
- `tray --startup` is what Windows' [startup entry](sensor-choices.md#starting-with-windows) runs. It ends at once, without a
  window, when `startFor` of `tray.json` is neither `*` nor this account's SID. Without `startFor` (an older `tray.json`), or when
  the file cannot be read, the tray starts. Started any other way, it does not look at it.
- For development: `tray --root <folder>` uses another install folder, with the user's own state in `<folder>\user`.
  `tray --snapshot <folder>` writes pictures of the menu and dialogs, and starts nothing.

`update --version <version>` is what the tray starts for an [update](security.md#updates-from-the-tray): a window with its progress. It downloads, checks and
installs the package of that release, starts `setup --start upgrade --now` of the new package with the rights it has, and ends at once, because
that install replaces the folder it runs from. With the package of that version already on the PC it only starts setup. It says so and ends
when it does not run as administrator. Exit codes: `0` setup took over, `1` cancelled or failed, `2` arguments not understood.

`open` is the entry in the Start menu. It takes no arguments.

1. The tray starts, as this user, when the install has one (`tray.json` and the installed program are there) and no tray holds the
   lock in this session: also for an account `startFor` does not name. Not when `open` itself runs as administrator, because
   the tray would too. If it cannot be started, a message says so and the settings open all the same.
2. A settings window that is open comes to the front, without a question from Windows. Otherwise it opens as the tray's **Settings**
   does, after the same path check. Without a tray, the program looks for its setup folder as `settings` does.

With the 2.0 collector, `collector.json` also carries its health, one `wtf_collector_health` metric per source: tag
`source` (`lhm`, `hwinfo`), fields `readings`, `written`, `errors`, `poll_ms`, `state`.

## Setup

The wizard asks the questions; `src/scripts/Invoke-Setup.ps1` does the work. The wizard starts it with Windows
PowerShell, writes one JSON request to its standard input and closes it. **Secrets go only through standard input**,
never an argument, environment variable or file.

| Argument | Meaning |
|---|---|
| `--setup-dir <folder>` | the setup folder to use (a full path); without it: the folder around the program, `<InstallRoot>\setup`, or the installed package's |
| `--start change\|upgrade\|repair\|manage\|local\|remote\|generate` | the first answer; the wizard then opens at the next question. `change` opens the settings window instead |
| `--now` | with `--start upgrade`: upgrades without waiting for a click, unless there is a question to answer. The tray's update starts setup so |
| `--snapshot <folder>` | writes pictures of every page, and starts nothing |

Request: `{ "schema": 1, "operation": "...", "parameters": { ... }, "secrets": { ... } }`

| Operation | Does |
|---|---|
| `state` | what is on this PC (below); changes nothing. Takes `HWiNFOPath`, to look for a portable HWiNFO |
| `test-influx` | reaches the InfluxDB server and reports its version |
| `test-grafana` | the installer's own check of the Grafana address, account and data source. With `SavedGrafanaToken`, with the token an earlier install saved, which is used only for the address it was given for |
| `pcs` | `install.ps1 -ListPcs`: [which PC this is](#which-pc-this-is) for the database. Takes what `install` takes; changes nothing |
| `plan` | `install.ps1 -WhatIf` with these parameters. Refused with `GenerateOnly`, which writes its files either way |
| `install` | `install.ps1 -NonInteractive` with these parameters |

`parameters` are `install.ps1` parameter names, from a fixed list in the script; anything else is refused. A value is a text, a
number, a boolean or an array of texts (`ExcludeSensor`, `HideSensor`, `HidePanel`), also an empty one. `secrets`:
`Password`, `Token`, `GrafanaToken`, `GrafanaPassword`, `ReadPassword`, `ReadToken`, turned into secure strings at once.

- `GrafanaPassword` with the parameter `GrafanaCredential` (the user name) is an account of your own Grafana. Alone, it is
  the first admin password of the Grafana a local install sets up.
- `InstallPawnIO` false is a no the installer records: an upgrade or repair does not ask again.
- `AppDir`, `CollectorDir`, `AllowUntrustedApp` and `AllowUntrustedCollector` are accepted. The wizard sends only the last
  two, and only [after a yes](#development-builds): the installer finds the packages of its own folder itself, and so knows
  the ones the PC has already.

`state` answers with: `version` (of the setup files), `pcName` (the name this PC's data is stored under), `elevated`, `needsAdministrator` (an install is there, but its record
cannot be read without administrator rights), `installed` (`version`, `mode`, `installedAt`), `settings` (named ones only, no
secrets), `conflict` (why this copy must not install), `frameCapture`, `localStack`, `grafanaExists`, `grafanaTokenSaved` (that
there is one for the recorded address, never the token), `folders` (`program`, `data`), `app` and `collector` (below),
`hwinfo`, `pawnio`, `sourceNote`, `legacy`, `outputDir`, `trayStartup` (`on`, `off`, `disabled`), and `choices` and `catalog`
([the contract](sensor-choices.md#installer)).

Standard output is UTF-8, one JSON object per line: `{"type":"log","level":"info|ok|warn|error","text":"..."}` while it
works, then one `{"type":"result","ok":true|false,"exitCode":n,"message":"...","data":{...}}`. `exitCode` is the installer's.

### Which PC this is

The decision is the installer's (`PcIdentity.psm1`, [the rules](data-model.md#the-decision)). The windows show its question in its words,
and hand the answer back as `PcName` or `ContinuePc`. `pcs` answers with:

| Member | |
|---|---|
| `checked` | false: no login could read the database, and the window asks for one (`ReadUsername` and `ReadPassword`, or `ReadToken`). With a `question` all the same, the login can read and the look-up failed (`reason`: `look-up-failed`): the window asks that question |
| `lookedBack` | InfluxDB 3: how many days of `registrations` and of `values` it let setup search; null: everything |
| `present` | the name this PC's data has until now, or would get |
| `action`, `reason`, `name` | what an install would do: `keep`, `register`, `continue`, `ask` or `stop`, [why](data-model.md#the-answer), and with which name |
| `message` | with a `PcName` or `ContinuePc` that cannot be used: why |
| `question` | with `action` `ask`: `title`, `text`, `selected` (the name of an option, or null for a name of its own), `proposed` (that name), `options` (`name`, `label`, `description`) and `new` (`label`, `description`) |
| `choose` | the same for somebody who wants to continue another PC; null when the database knows no other |

- **Setup** asks it after the Grafana page of an install that sends to a server, and shows a page only when there is a question.
- An **`install`** that would have to ask stops with exit code 2 before it changes anything, and has the same members in `data`. Setup then
  shows the page, and the settings window goes back to the choice on the **Database** tab.

### Development builds

`state` gives `app` and `collector` the same members: `package` (the folder), `trust` (`pinned`, `signed`, `untrusted`),
`problem` and `consent`; `collector` also has `installed`. They are the installer's own decisions, from the same functions.

- `consent` is true for a package that is neither pinned nor signed and that this install does not have yet. The wizard then
  asks once, on one page, for all such programs this run would install. It names each and says with which rights it runs.
  The box is not ticked in advance. The yes covers the programs named then: if a later answer adds one, it asks again.
- `problem` means the installer would stop at the package, such as files that are not the ones of its manifest. That is never
  a question: the wizard says it on the first page, and offers only to generate the files.

### Replacing the program that runs

Windows does not rename a folder that a running program was started from. An install replaces `<InstallRoot>\app`, and
`<InstallRoot>\setup` unless it runs from there. So:

- The setup or settings window belongs in the setup folder it installs from. Started from the installed `app\`, it hands over to
  `<setup folder>\app\wintelefluxana.exe` when there is one, with the same rights and the same start, and ends.
- An install from `<InstallRoot>\setup` never replaces that folder, so the settings window is not in its own way.
- The window and the scripts it starts have Windows' system folder as their current folder.
- The tray is ended and started again. Another open setup or settings window is not ended: the installer stops before it changes anything
  (exit code 2, `data.reason` `setup-window`), and the wizard asks to close that window, with a **Try again** button.
  **Try again** is there after most failures and sends the same answers.

## Metrics

`wintelefluxana.exe metrics` shows what this PC writes to InfluxDB, with a query for each entry; `--out <file>` writes the list
to a file instead (`.csv`: a table, else text) and opens no window. The settings window opens the same list. Exit codes: 0 done,
1 no list or not saved, 2 arguments not understood.

- **It reads files and asks no database:** the hardware profile, `sensor-choices.json` (what is not collected) and the inputs in
  `telegraf.conf`. They are for administrators, so Windows asks. With `--out`, the program that runs as administrator hands the
  list back through a pipe (`--hand-back`) and the one that was started writes the file, with the rights of who asked.
- **The host tag** is the name Telegraf writes (`GetComputerNameEx`, as `Get-WtfHostName`), not the profile's `ComputerName`.
- **Game readings** are asked for without the `sensor` tag, which names the program with HWiNFO.
- **Two readings of one name:** the query of the first says that the tag only the second has (`hwinfoReading`) is empty.
- In the table, a name that a spreadsheet would take for a formula (`+12V`) starts with an apostrophe.

## Settings

One window with tabs, every setting at once, and **OK**, **Cancel** and **Apply**. It takes `--setup-dir` and `--snapshot`
as setup does. It is not a second way to change an install: `SettingsModel` holds two of the wizard's `SetupModel`s of the
same install, one as recorded and one as edited, and applying is the `install` operation with `Upgrade`.

- **Only what changed is sent.** The request is the wizard's own, less every parameter that is the same in the recorded
  model. The installer keeps the rest. **Apply** is on when something is left to send and nothing is wrong with it; the line
  above the buttons says what applying does, or what is wrong and on which tab.
- **Passwords and tokens** are sent only when they were typed, together with the address they were typed for. The window never
  gets a saved one: an empty field says that it keeps it. The installer uses the saved InfluxDB password when none is given, so
  for another server the window sends an empty one outright (1.x) or asks for a token (2.x, 3.x). Another user name needs its
  password typed.
- **Sending the dashboard** is ticked when a token is saved, which is when an upgrade sends it. Unticking it sends
  `ForgetGrafanaToken`. `DashboardUpdate` is sent only when it is not `Copy`, and is not remembered.
- **A setting that does not apply** is off and says why (`SettingsModel.WhyNot`), or is left out. An install of 1.x stays on
  its plugin until another source is chosen.
- **Sensors and panels** (`Choices.cs`): `ChoiceModel` holds three lists of what is off and sends each only when it changed, whole,
  with the ids that are not in the catalog. A search only decides what is shown. With one, the buttons read **All shown** and
  **None shown**, and they and the box of a group change nothing outside it. Without any sensor left nothing can be applied.
  A `choices` that is not three lists of texts counts as missing: read as empty, it would turn everything on. Without `choices` or
  `catalog` the tabs say why there is no list.
- **Start with Windows** shows `trayStartup`. When Task Manager has it off, the box is not ticked and says so; ticking it sends
  `TrayStartup`. It is sent only when it changed. An install from before this setting (`off`, and nothing in `settings`) shows it
  ticked, because the installer turns it on. Setup does not ask about it.
- **Before the installer starts**, the window makes the wizard's checks: another InfluxDB is asked for its version, changed
  Grafana settings are tried, opening Grafana to the network without signing in is confirmed, and so are
  [development builds](#development-builds), each time. With HWiNFO as the source and no readings from it, nothing can be
  applied, because the installer would stop.
- **Setup keeps** moving between InfluxDB on this PC and a server, upgrades, repairs and new installs. The window links to them.
- **Administrator rights** are asked for once, when it opens: the records are for administrators only. After a no, the window
  says so and can ask again. `needsAdministrator` is never shown as an error.
- **One window for a session** (the lock `Local\wintelefluxana-settings`): opening it again brings the first to the front.
