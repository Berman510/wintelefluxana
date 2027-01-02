# LTFA: the Linux edition - design

Status: approved on 2027-01-01, with local InfluxDB and Grafana as an option of setup. The build is planned in [PLAN.md](PLAN.md).

## Intent

A Linux gaming PC gets what WTFA gives a Windows PC: install once, then forget it. Sensors and game frame rates are recorded in the
background, and the same dashboards show them. Nobody changes launch options or sets anything up per game.

**Success:** on a clean SteamOS PC, someone follows the README, answers the setup questions once, and sees live dashboards, in Game Mode
and Desktop Mode, after every restart.

**Goals for the next release** (with PRs 129, 128 and 130): a Linux package with installer and uninstaller, a tray icon for Desktop Mode,
an entry of our own in Steam's quick access menu ("..."), docs, README and website.

**Not in this release:** NVIDIA and Intel graphics, distributions other than SteamOS, arm64, Flathub, journal events and crash panels. Sleep/wake and a SteamOS update are in the backlog and are named as untested.

**Would make it a failure:** anything loaded into games; recording that stops because the tray or the side menu broke; Linux files in the
Windows package or the reverse; weaker security than the prototype's.

## Proven ([results](../docs/linux-spike.md))

- 124 readings at about 0.2% of a core for each service; back by itself after a restart.
- Frame rates of Direct3D 12, Direct3D 11 and native games in Game Mode, compared with Steam's overlay.
- The dashboard generator under PowerShell 7 on Linux: same content as on Windows, after small fixes in `Wtf.Common.psm1` (atomic
  rename) and `SensorProfile.psm1` (host facts). The fixes were tried in a copy and are not in the repository yet.
- An entry of our own in the quick access menu beside Decky's, opened by selecting it, with values that update. The test code was
  thrown away.

## Approaches

| | For | Against |
|---|---|---|
| **A. Python services, WTFA's generator with PowerShell included, GTK tray** (chosen) | keeps what was tested; one dashboard generator | about 75 MB larger download; separate tray code |
| B. One .NET app for both systems | most shared code | rewrites the tested services; a new window toolkit |
| C. Everything in Python | smallest | two dashboard generators to keep equal |

Side menu: a Decky plugin was ruled out, because Decky's store does not take mostly AI-written code. Ours uses Steam's own debugging port.

## Parts

1. **Services.** `ltfa-sensors` and `ltfa-frames` (root, in `/opt/ltfa`, files owned by root) and `ltfa-telegraf` (the user's) as in the
   prototype. Root services only publish results in `/run`; they take no input from the user's programs.
2. **Setup.** One program, as a window (GTK 3) and as a command with the same steps: check the system, ask for InfluxDB and Grafana, test
   both, install, scan, make the dashboards, show the link. Running it again repairs or changes settings. The steps that need root run once,
   through the system's password prompt: they copy the package into a folder only root can write, compare its checksum there, and install
   from that copy, so nothing can be exchanged after the check. They are passed as a fixed command, not as a file the user's programs can
   change. A first install trusts the user's account at that moment, as any `sudo` install does. SteamOS has no password by default: setup says how to set one, or goes
   on without the root services and lists what is then missing (frame rates, CPU power, motherboard sensors, drive health).
   Setup offers two ways, as on Windows:
   - **On this PC** (preselected for a first install): InfluxDB 1.13 and Grafana 13, pinned, downloaded by setup (about 550 MB) and not part
     of the package. They run as services of the user, answer on this PC only, and can share Grafana with the home network when asked. The
     ports are 8086 and 3000, or the next free ones. A pause stops them too. Their data stays at uninstall unless asked otherwise.
   - **Existing servers:** only Telegraf runs here.
   InfluxDB 1.x, 2.x and 3.x, as on Windows. By default a Linux PC uses the same database, Grafana folder and "All PCs" overview as the
   Windows PCs. Setup looks for the PC's name among the recorded ones and asks for another name when a different PC already has it.
3. **Dashboards.** The existing generator, started from PR 130's branch: full dashboard, Canvas, phone overview and case display. What
   `adapt-dashboard.py` does now moves into the generator, chosen by the sensor source `kernel`, never by the operating system. Native games
   have no `.exe` in their names, so the shared game filter also takes every game of the source `kernel`. The metrics list stays Windows-only. PowerShell stays installed for rescans and is never running otherwise.
4. **Control** (`ltfa`, as a command and as a user service on the session's D-Bus). Holds the state and does the actions, for the tray, the
   side menu and the command line alike, so each works the same everywhere and goes on when a menu closes. No action in it needs root: the
   collector, its credentials and its data belong to the user, unlike on Windows. What each menu offers:

   | | Tray, Desktop Mode | Side menu, Game Mode |
   |---|---|---|
   | Status: collector, sensors, InfluxDB, "not measured" with the reason | yes | yes |
   | Live values: game, FPS, 1% low, temperatures, power | - | yes |
   | Start, stop and cancel a benchmark; change its game | yes | yes |
   | Export: last 30 minutes, custom range | shareable or full | shareable only, with ready-made ranges |
   | Pause and resume collection | yes | yes |
   | List and compare this PC's benchmarks | `ltfa` command | - |
   | Rescan hardware | yes | yes |
   | Check for updates | yes, and install | yes; it says to install in Desktop Mode, which needs a password |
   | Settings | window | the same window, or pages in the menu (below) |
   | Open the dashboards, case display and exports folder | yes | no: there may be no browser |

   Rules are those of the Windows tray (docs/tray.md): no benchmark while paused, no pause during a benchmark, a benchmark cut short by a
   restart can be finished, a pause lasts across restarts unless set otherwise.
   A pause stops Telegraf. The root services take no commands; they look whether Telegraf's unit is running, and do nothing while it is not.
5. **Tray** (`ltfa-tray`, Desktop Mode). Icon with the worst of the three states, and the menu above. GTK 3 and the desktop's tray protocol
   over D-Bus; both are on SteamOS.
6. **Side menu** (`ltfa-sidemenu`, a user service, Game Mode). Off until someone turns it on.
   - It connects to Steam's debugging port on this PC only, after checking that Steam owns it, and opens no port of its own. Values go in
     and button presses come back over that connection. **Any program on this PC that can reach
     that port can control Steam's interface and could fake a button press.** So this channel gets only actions that reveal and destroy
     nothing: no full export, no server address or password shown or changed, and a running benchmark or a pause is always visible in the tray.
   - Turning it on creates Steam's debugging switch file when it is missing, and says the above plainly first. Turning it off
     removes that file only if we made it and Decky is not installed; otherwise it stays and setup says so.
   - It is turned on and off in setup, as its last step: a failed setup or upgrade leaves the side menu and the switch file as they were, and
     a side menu that cannot be turned on fails no setup.
   - If Steam changes and the menu cannot be extended, it changes nothing, and the tray says "not supported by this Steam version".
   - **To be proven first:** buttons that work with a controller, and the settings window over a running game in Game Mode. If that window
     is not reliable, the settings are pages in the side menu, and only server addresses and passwords stay in Desktop Mode.
7. **Benchmarks and exports.** The same data in InfluxDB as on Windows, so the dashboards show both. The PowerShell modules depend on
   Windows from their first lines, so Linux gets its own code in the control service, and the shipped Windows modules stay as they are. Test
   data made by the Windows code checks that both calculate the same. Comparing a Linux with a Windows PC is done on the dashboard.
   - Exact FPS: `ltfa-frames` keeps its last 15 reports, numbered, each with every frame's time, so a late reader loses nothing and a gap
     is noticed. It still takes no commands.
   - A shareable export is checked for this PC's own names, addresses, serial numbers and credentials before it is saved, as on Windows,
     with a list made for Linux. If the check cannot run, nothing is saved.
     Serial numbers of the board and the system are readable by root only. The root step uses them once, to make the hardware mark of
     [PC-IDENTITY.md](PC-IDENTITY.md), and neither stores nor passes them on, so they are not in the list.
   - An export has no incident report yet, and its README says that system events were not recorded, not that there were none. Memory and
     uptime, which Linux takes from Telegraf, are added to its measurements.
   - "Around a crash" comes with the journal events, in a later release.
8. **Updates.** Never by themselves. The tray asks for the password and starts the updater in `/opt/ltfa`, which only root can write. That
   downloads the package from the GitHub release itself, compares its checksum and installs it. That trusts GitHub and the connection to it, like the first install does; the Windows package's signature check has
   no counterpart yet.
9. **Uninstall.** Removes the services, files and the switch file we made. Recorded data and dashboards stay unless asked otherwise.

## Package and release

- `wintelefluxana-linux-x64.tar.gz` with its own checksum, SBOM, notices and file allowlist, in the same GitHub release, attested like the
  others. Built in an ubuntu job, reproducibly.
- Linux pins (Telegraf, PowerShell) are in `linux/dependencies.json`, because `src/dependencies.json` ships with Windows. Both are checked
  by the weekly security scan.
- Release tooling expects Linux files only from this version on, so older releases stay valid.
- A test keeps `linux/` and `docs/linux*.md` out of the Windows package, and Windows programs out of the Linux one.
- Shown as **LTFA (beta)**. Tested systems are named: SteamOS with AMD graphics.

## Security

- Code that runs as root is owned by root and not writable by the user. Downloads are pinned by SHA-256.
- InfluxDB and Grafana secrets: files with mode 0600, never in arguments, logs or diagnostics.
- Names of games and devices are data: escaped in line protocol, set as text in windows and in the side menu.
- PowerShell runs with telemetry and update checks off.
- A security review of the root services, setup, the control service, exports and the side menu before the release.

## Tests

- Python unit tests and ShellCheck on ubuntu, as a required job; the generator's tests under PowerShell on Linux.
- Package: contents against the allowlist; install, run again and uninstall in a container with made-up sensors.
- By hand on SteamOS: clean install, both modes, restart, side menu with and without Decky, uninstall leaves nothing.

## Order of work

1. Generator fixes and the source `kernel` in it (on PR 130's branch), Linux pins, package build, CI job.
2. Setup and uninstall.
3. Control, with status, pause, rescan and update check; then the tray on top of it.
4. Side menu, beginning with its two open proofs.
5. Benchmarks, then exports.
6. Docs, README, `website/content.json`, and a pull request for the hand-written website pages.
7. Waiting pull requests in order: 129, 128, 130, then this one. They are squashed, so each branch takes in master before its turn.
8. Reviews, a full test on SteamOS, then the release and the website, each with its own approval.

If a part is not reliable in time, the release goes out without it, in this order: side menu, exports, benchmarks.

## Left to the builder

Window layouts, module boundaries, file names inside the package, log wording, and how the made-up sensors for tests are written.
