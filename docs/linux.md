# LTFA: the Linux edition (beta)

[Back to the README](../README.md) · [Download](https://github.com/Berman510/wintelefluxana/releases/latest)

LTFA is the Linux edition of wintelefluxana (WTFA). It records what your gaming PC is doing, such as temperatures, loads, power,
fan speeds and the frame rates of your games, and keeps the history. You look at it on dashboards in your web browser, also after
the game has stuttered or the PC got hot. The data goes into a database (InfluxDB) and the dashboards are drawn by Grafana. Both
can run on this PC, or on a server you already have.

It is a **beta**: expect rough edges, and please [report what does not work](https://github.com/Berman510/wintelefluxana/issues).

## Contents

- [What has been tested](#what-has-been-tested)
- [What is measured](#what-is-measured)
- [Before you start](#before-you-start)
- [Install](#install)
- [Dashboards and the tray icon](#dashboards-and-the-tray-icon)
- [Benchmarks and exports](#benchmarks-and-exports)
- [Change settings, repair and update](#change-settings-repair-and-update)
- [After a SteamOS update](#after-a-steamos-update)
- [PC names and your history](#pc-names-and-your-history)
- [Uninstall](#uninstall)
- [Problems and what to do](#problems-and-what-to-do)
- [Privacy, and what runs as root](#privacy-and-what-runs-as-root)

## What has been tested

| System | State |
|---|---|
| SteamOS on a PC with AMD graphics | The system LTFA is made for. |
| CachyOS, Bazzite | Planned, **not tested yet**. |
| NVIDIA or Intel graphics | Not supported yet: the graphics card is not measured. |
| Other Linux systems | Not tested. Setup warns that some parts may not work. |

What has been tried on a real PC so far:

- An early prototype ran on one SteamOS desktop PC with an AMD processor and an AMD graphics card
  ([record of that trial](linux-spike.md)). Sensors and frame rates worked, without changing any launch option, also after a
  restart into Game Mode.
- The installer, the setup window, the tray icon, benchmarks and exports are tested automatically on other Linux systems with
  made-up hardware.
  <!-- check-before-publishing: try this package (window, tray, benchmarks, exports, uninstall) on a real SteamOS and update this list. -->
- A **Steam Deck has not been tried yet**. Neither have a SteamOS update and sleep and wake.
  <!-- check-before-publishing: try a Steam Deck, a SteamOS update and sleep and wake. -->

## What is measured

Some things can only be read with the **system services**: two small programs that setup installs with your password.

| What | Readings | Needs the system services |
|---|---|---|
| Processor | temperatures, load, clock speeds | no |
| Processor power | the average over about 10 seconds | yes |
| AMD graphics card | temperatures, clocks, voltages, power, load, fan, video memory, errors on its connection to the PC | no |
| Memory | used and free, swap, temperatures of DDR5 memory modules that have a sensor | no |
| Motherboard | fan speeds, voltages and temperatures, on boards with a sensor chip that Linux knows | yes |
| Drives (NVMe) | temperature, reading and writing speed, used space | no |
| Drive health | spare, life left, hours, errors | yes |
| Network | speed, errors, temperature of the adapter | no |
| Games | frame rates and frame times | yes |

What a PC has depends on its hardware. Setup ends with a list of what is **not measured** on yours, and why. The tray icon shows it
too.
<!-- check-before-publishing: which readings a Steam Deck and other handhelds give (fans, board sensors, power). -->

Compared with the Windows edition, these are **missing**:

- System events: no crash and fault panels, no incident reports, no markers on the graphs.
- Change tracking (driver, BIOS and system changes) and your own notes.
- For games: how long the processor was busy or waiting and the graphics card was waiting, animation error, and two of the frame
  time figures for the frames on screen.
- NVIDIA and Intel graphics cards, and the WireView power connector monitor.
- Effective clock speeds, network link speed and the metrics list file.
- The dashboards of a Linux PC have no benchmark table yet. You can still [measure and compare](#benchmarks-and-exports).

Good to know about frame rates:

- In Game Mode, games are measured without any change to them.
  <!-- check-before-publishing: frame rates in Game Mode with this package, for a Windows game through Proton and a native game. -->
- In Desktop Mode, games that draw with Vulkan or run through Proton are measured. A game that draws with OpenGL may show no
  frame rate there.
  <!-- check-before-publishing: which games show frame rates in Desktop Mode. -->
- A game made for Linux is only recognised when Steam started it.
- The frame rate **on the screen** is only recorded with one screen connected and one game running.

## Before you start

You need:

- A 64-bit PC with SteamOS (on a Steam Deck, everything here is done in **Desktop Mode**: press the Steam button, choose
  **Power**, then **Switch to Desktop**).
  <!-- check-before-publishing: the way to Desktop Mode on the current SteamOS. -->
- An internet connection. Setup downloads the programs it uses: about 170 MB, and about 550 MB more if the database and
  dashboards run on this PC. It checks that there is enough free space first.
- A **password** for your account. SteamOS comes without one. To set it, open the program **Konsole** (the terminal), type
  `passwd`, press Enter, and type your new password twice. Nothing appears while you type; that is normal.
  <!-- check-before-publishing: passwd in Konsole on a fresh SteamOS. -->

You can also skip the password. LTFA then works, but **without** game frame rates, processor power, motherboard sensors and drive
health. You can add them later: set a password and open setup again.

## Install

### Download and check

1. In Desktop Mode, open the [latest release](https://github.com/Berman510/wintelefluxana/releases/latest) in the web browser.
2. Download **`wintelefluxana-linux-x64.tar.gz`**.
   <!-- check-before-publishing: the release must carry this file and its checksum file. The release workflow does not add them yet. -->
3. Optional, but recommended: also download **`wintelefluxana-linux-x64.tar.gz.sha256`** into the same folder. It lets you check that
   the download is complete and unchanged. Open Konsole and type:

   ```bash
   cd ~/Downloads
   sha256sum -c wintelefluxana-linux-x64.tar.gz.sha256
   ```

   The answer must end in `OK`. If it says `FAILED`, delete both files and download them again.

### With the window

1. In the file manager, right-click the downloaded file and choose **Extract**, then **Extract here**.
2. Open the new folder and double-click **LTFA Setup**. If the system asks, choose to execute it or to continue.
   <!-- check-before-publishing: extracting and starting LTFA Setup in the SteamOS file manager, and the window opening there. -->
3. Answer the questions. The window works with a mouse, a keyboard or a controller (B goes back).
   <!-- check-before-publishing: using the window with a controller. -->

| The window asks | What to choose |
|---|---|
| What do you want to do? | **Install InfluxDB + Grafana on this PC** if you are not sure. **Send to an existing InfluxDB server** if you already run them somewhere else. |
| Days of history to keep, sharing with the home network | For "on this PC". 30 days to start with; 0 keeps everything. Sharing lets phones and other PCs open the dashboards, after signing in. |
| The server, its account and Grafana | For an existing server. See [below](#with-an-existing-server). |
| System services | **Install them**. Your system asks for your password once, in a window of its own. |
| This PC's name | Keep it, unless you have several PCs with the same name ([why](#pc-names-and-your-history)). |
| Tray icon and dashboards | Keep what is ticked. |

At the end, **Open the dashboard** opens it in your browser. **Good to know** on that page says where to sign in. **Copy the text**
saves the page for later.

You can then delete the extracted folder and the download.

### With commands

The same setup also runs in Konsole. After extracting, open Konsole **in the new folder** and type:

```bash
sh ltfa-setup
```

To open Konsole there, right-click an empty spot in the folder and choose **Open Terminal**.
<!-- check-before-publishing: the name of this entry in the SteamOS file manager. -->

It asks the questions one by one. With options it does not ask for what you gave. Two examples:

```bash
sh ltfa-setup --local                                                 # InfluxDB and Grafana on this PC
sh ltfa-setup --influx-url http://my-server:8086 --grafana-url http://my-server:3000   # your own server
```

`sh ltfa-setup --help` lists all options, among them `--days` (how much history), `--share-grafana`, `--data-folder` (keep the
database on another drive with a Linux file system, such as ext4; it cannot be moved later), `--pc-name`, `--no-system-services`
and `--no-tray`. Run setup as yourself, **without `sudo`**.

After the install, the command is `~/.local/bin/ltfa`. SteamOS does not look for programs in that folder, so type the whole path.

### With an existing server

You need:

- The address of the **InfluxDB** (1.x, 2.x or 3.x). It must be reachable from this PC. The InfluxDB that the Windows edition
  installs "on this PC" only listens to that Windows PC, so it cannot be used from Linux.
- Either the sign-in of the InfluxDB **administrator**, used once to make two accounts for LTFA and never stored, or two accounts
  that are there already (one that writes, one that reads).
- For the dashboards, your **Grafana** address with a service account token, or a user name and password. The Canvas and phone
  overviews need Grafana 11.6 or newer. Or choose to import the dashboards yourself.

Your own changes are safe: when you edited a dashboard in Grafana, setup leaves it and puts the new one beside it.

## Dashboards and the tray icon

With everything on this PC, open Grafana in a browser (the address is on the last page of setup, usually
`http://127.0.0.1:3000`). The user is `admin`, and the password is in the file
`~/.local/share/ltfa/grafana/secrets/admin-password`. With sharing on, other devices use `http://<address of this PC>:3000`. It is
plain `http`, so use it on your home network only.

The dashboards are the same as the Windows edition's, with the panels a Linux PC can fill:
[Canvas overview](canvas-dashboard.md), the full [dashboard](dashboard.md), a [phone overview](canvas-dashboard.md#phone-overview),
a case display and, with a shared Grafana, **All PCs**. Some panels those guides describe are not there on Linux.

In Desktop Mode, the **tray icon** (the small icon near the clock) shows how LTFA is doing:

- Green: all is well. Amber or red: something needs a look. Grey: paused or not known. A blue arrow: a new version is there.
- Open the dashboard or the case display.
- Pause and resume recording. A pause also lasts after a restart, until you resume.
- Start and stop a benchmark, export diagnostics.
- Check for updates, open the settings, rescan the hardware.
- **Exit** closes the icon only. Recording goes on.

Game Mode has no tray icon. Recording goes on there. If you closed the icon, start **LTFA** from the applications menu.
<!-- check-before-publishing: the tray icon in SteamOS Desktop Mode, the menu entry, and recording in Game Mode. -->

## Benchmarks and exports

A **benchmark** measures one game for a while, and you can compare two of them, for example before and after a change.

- In the tray: **Start benchmark...**. Give it a name. LTFA finds the game by itself, waits 10 seconds so that you can switch to
  it, and records until you choose **Stop benchmark**, or for the length you gave.
- In Konsole:

  ```bash
  ~/.local/bin/ltfa benchmark start before --seconds 300     # five minutes
  ~/.local/bin/ltfa benchmark list
  ~/.local/bin/ltfa benchmark compare before after
  ```

  `~/.local/bin/ltfa benchmark --help` shows the rest. A benchmark that was cut short by a restart can be finished afterwards.

Frame rates need the system services. Results are kept on this PC and sent to InfluxDB. See [benchmarks](benchmarks.md) for what
the figures mean; that page describes the Windows edition, so not everything there applies.

An **export** saves what was recorded as a ZIP file with the readings as tables:

- Tray: **Export diagnostics**. Konsole: `~/.local/bin/ltfa export` (the last 30 minutes).
- **Shareable** is the default. Names of the PC and you, serial numbers and addresses are taken out, and the finished file is
  checked for them. Use this one to ask for help.
- **Full** contains everything, including the PC's name. Do not post it publicly.
- One export covers at most 24 hours. The files are in `~/.local/share/ltfa/exports` (the 10 newest are kept); the tray can open
  that folder. Nothing is uploaded.

## Change settings, repair and update

- **Settings:** in the tray choose **Settings...**, or run `~/.local/bin/ltfa settings`. Choose **Change the settings of this
  install** to change servers, system services, the PC's name, the tray icon or the dashboards.
- **Repair:** the same window, **Repair the existing install**. It also finishes a setup that was cut off. In Konsole:
  `~/.local/bin/ltfa setup`.
- **New hardware** (graphics card, drive, fan controller): **Rescan hardware** in the tray, or `~/.local/bin/ltfa rescan`.
- **Update:** the tray looks once a day whether GitHub has a newer version, and tells you. It does not install it. Download the new
  package, extract it and open its **LTFA Setup**. It upgrades the install and keeps your settings and history.
- **System services on upgrade or repair:** setup downloads them from GitHub again and asks for your password, so you need an
  internet connection.
- **Check that it works:** `~/.local/bin/ltfa status`.

Installing, changing and removing the system services asks for your password. That only works in Desktop Mode: Game Mode has no
password prompt.

## After a SteamOS update

A SteamOS update replaces the system, but keeps your home folder, where LTFA lives. The system services are written so that an
update keeps them.
<!-- check-before-publishing: run a SteamOS update with LTFA installed and write down what stays and what breaks. Not tested yet. -->

After an update, check it:

1. Open Desktop Mode and look at the tray icon, or run `~/.local/bin/ltfa status` in Konsole.
2. If something is wrong or missing, open setup and choose **Repair the existing install**.

Your history is not touched by a SteamOS update.
<!-- check-before-publishing: history after a SteamOS update. -->

## PC names and your history

All data is stored under a **PC name**. By default it is the system's own name; on every Steam Deck that is `steamdeck`. Two PCs
with one name in one database would mix their data.

- Setup notices when another PC has the name, and proposes a name of its own, such as `steamdeck-7f3a`. Type a better one, such as
  `deck-oled`. The system's own name is not changed.
- You can always give a name yourself: choose **Another name** in setup, or `--pc-name NAME`.

**Continuing history.** History can only be continued from a database that still has it.

- **Reinstalled LTFA on the same PC:** when you uninstalled without deleting the data, the next setup uses the same name.
- **Reinstalled SteamOS, with a database on a server:** setup recognises the hardware (with the system services) and asks whether to
  continue that PC's history. If it does not ask, choose **Continue another PC's history...**.
- **Windows and SteamOS on one PC:** most people keep the two apart, with a name for each. To go on with the Windows history, both
  must use the same database on a server; choose **Continue another PC's history...** in setup and pick the Windows name, or run
  `~/.local/bin/ltfa setup --continue-pc NAME`. The dashboards of that name are then made for Linux; run the Windows setup again if
  you want the Windows panels back.
- **Database on this PC:** it is lost when the drive is wiped, unless you made a copy. Then there is nothing to continue.

Continuing moves nothing: what was recorded under another name stays under that name. If another install still sends data under the
name, setup warns you; stop the other one first.

## Uninstall

Open setup and choose **Uninstall**, or run `~/.local/bin/ltfa uninstall` in Konsole. It removes the tray icon, the programs
(also InfluxDB and Grafana on this PC), the settings and the system services (your password is needed for those).

- **Your recorded data stays** in `~/.local/share/ltfa`, with your benchmarks and exports. Installing again uses it.
- **To delete it too:** choose that in the window, or run `~/.local/bin/ltfa uninstall --remove-data`. It asks first, and cannot be
  undone.
- Data, dashboards and accounts on a server of your own are never deleted. Setup lists what stays there.

## Problems and what to do

| What you see | What to do |
|---|---|
| `ltfa: command not found` | Type `~/.local/bin/ltfa` instead. |
| LTFA Setup does not open a window | Open Konsole in the folder and type `sh ltfa-setup`. |
| LTFA Setup says to extract the package first | Extract the whole package, then open LTFA Setup in the new folder. |
| "This account has no password" | Run `passwd` in Konsole, then **Look again** in setup. |
| No password prompt appears | You are in Game Mode. Switch to Desktop Mode. |
| No frame rates | The system services must be installed (see the list under "Not measured"). A game must draw at least 3 frames a second. In Desktop Mode, see [the notes on games](#what-is-measured). |
| No processor power, fans or board voltages | Install the system services. Some processors and motherboards have no sensor Linux knows; the list says so. |
| The tray says collection needs attention | `~/.local/bin/ltfa status` says why. Try **Rescan hardware**, then **Repair**. |
| Setup was cut off | Run `~/.local/bin/ltfa setup` to finish it. |
| The dashboard does not open from a phone | Share Grafana with the home network in the settings, and use the PC's address, not `127.0.0.1`. |
| The server was unreachable for a while | LTFA keeps recent values in memory and sends them later. A long outage, or a restart in between, loses some. |
| Data of two PCs is mixed | They have the same name. Give one its own: `~/.local/bin/ltfa setup --pc-name NAME`. |
| **All PCs** shows no processor load or some games for Linux PCs | A Windows setup sent that dashboard last. Run setup on a Linux PC again. |

Logs, for a report:

```bash
journalctl --user -u ltfa-telegraf
journalctl -u ltfa-sensors -u ltfa-frames
```

When you [report a problem](https://github.com/Berman510/wintelefluxana/issues), add a **shareable** export, and read the logs
before you post them: they can name your PC and your games.

## Privacy, and what runs as root

**What is recorded:** hardware readings with the names of parts, drives and network adapters, the PC name, and the names of the
games (their program names). No system logs, no screen content, nothing you type. With the system services, a scrambled code made
from the PC's hardware ID is stored in your own database, to recognise the PC again. The ID itself is not stored or sent.

**Where it goes:** only to the InfluxDB you chose. There is no account with the project and nothing is sent to it. LTFA uses the
internet to download its programs and releases (each checked against a published SHA-256 before use) and to ask GitHub for new
versions. The usage reporting of Grafana, InfluxDB and PowerShell is switched off.

**Sign-ins** are kept in files that only your user can read.

**What runs as root** (only if you installed the system services):

- `ltfa-sensors`: loads the Linux driver for the motherboard sensor chip if needed, averages the processor's power over 10 seconds,
  and reads drive health.
- `ltfa-frames`: reads timing events from the Linux kernel to measure frames. Nothing is loaded into a game.
- Their files are in `/opt/ltfa` and `/etc/systemd/system`. Both wait and do nothing while LTFA is not recording.

Everything else, including the collector, the tray and the database, runs as your own user. The password you type goes into the
system's own window; LTFA does not see it or store it.

<!-- check-before-publishing
The side menu in Steam is still being built. Publish this section only when it is in the package and has been tried on a real
SteamOS.

## In Steam's side menu

In Game Mode, LTFA has its own entry in the quick access menu (the "..." button), with the status of recording, pause and resume,
benchmarks and diagnostics exports.
-->
