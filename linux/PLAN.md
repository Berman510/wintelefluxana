# LTFA build plan

**Goal:** the Linux edition of [DESIGN.md](DESIGN.md), in five parts that each work on their own.

**Parts:** 1. package, setup and uninstall (below, in full). 2. Control service and tray. 3. Side menu, starting with its two proofs.
4. Benchmarks, then exports. 5. Docs, README, website. [Where the later parts are](#parts-2-to-5).

**Stack:** Python 3.11+ with the standard library only (GTK 3 through `gi` for windows), POSIX tools of SteamOS, systemd, PowerShell 7.7.1 for
the dashboard generator, Telegraf 1.40.4, InfluxDB 1.13.2, Grafana 13.4.1.

## Rules for every task

- Python: type hints on public functions, no third-party packages, tests with `unittest` in `linux/tests/`, run by
  `python -m unittest discover -s linux/tests -t linux`. Tests that need Linux skip elsewhere with the reason.
- Secrets: files with mode 0600, never in arguments, logs, exceptions or test output.
- Code run by root is owned by root, and reads nothing a user can write except the one package it has copied and checked.
- Shipped Windows behaviour does not change: the output for the sources `lhm` and `hwinfo` stays byte for byte the same.
- No addresses, host names or account names of real PCs in files. Text for people: short, plain English.
- Nothing in `linux/` goes into the Windows package. `VERSION` is not changed.

## Files

| File | Holds |
|---|---|
| `linux/ltfa/paths.py` | every path, from `$HOME`, `$XDG_*`, `/opt/ltfa`, `/run` |
| `linux/ltfa/downloads.py`, `linux/dependencies.json` | pins, download, check, unpack |
| `linux/ltfa/influx.py`, `linux/ltfa/grafana.py` | the two HTTP clients |
| `linux/ltfa/localstack.py` | InfluxDB and Grafana on this PC |
| `linux/ltfa/rootpart.py`, `linux/root/` | the one step as root, and what it installs |
| `linux/ltfa/settings.py`, `setup.py`, `cli.py`, `setup_window.py` | settings, the steps, the command, the window |
| `tools/build_linux.py` | the package |

On the PC: program `~/.local/share/ltfa/app/<version>` with the link `current`, tools in `~/.local/share/ltfa/tools`, settings in
`~/.config/ltfa` (`settings.json`, `secrets.json`), command `~/.local/bin/ltfa`, root part in `/opt/ltfa`.

## Part 1

- [x] **1. Source `kernel` in the generator.** `SensorProfile.psm1` (host facts on Linux), `Wtf.Common.psm1` (atomic rename), `SensorQuery.psm1`
  (`Get-GameFilter`), `Dashboards.psm1`, `New-SensorDashboard.ps1`, `New-CanvasDashboard.ps1`, phone overview. Everything `adapt-dashboard.py`
  does, except its spike title and fixed datasource, happens for a profile whose source is `kernel`; then the script is deleted.
  Tests: a made-up `kernel` profile in `examples/`, no `win_`, `hwinfo` or `nvidia_smi` query in any dashboard made from it, a native game
  passes the filter, the Windows examples unchanged, `New-WtfDashboardSet` runs under PowerShell on Linux.
- [x] **2. Downloads.** `fetch(name: str, into: Path, progress: Callable[[int, int], None] | None = None) -> Path` downloads over HTTPS only, checks
  size and SHA-256 before unpacking, unpacks into a new folder and moves it into place. `pins() -> dict[str, Pin]`.
  Tests: wrong hash, short download, an archive member outside the folder, a link leaving it, a second run that finds it done.
- [x] **3. Clients.** `Influx(url, user, password, token, org)`: `.version() -> tuple[int, ...]`, `.query(db, q) -> list[dict]`, `.databases()`,
  `.create_database(name, days)`, `.create_user(name, password, db, right)`, `.hosts(db) -> dict[str, str]` (name and the source that wrote it).
  `Grafana(url, token | user + password)`: `.health()`, `.ensure_datasource(...) -> str` (uid), `.ensure_folder(uid, title)`, `.publish(dashboard, folder)`.
  InfluxDB 1, 2 and 3 as `Influx.psm1` does. Errors say what to do, and never hold a secret.
  Tests against a local `http.server`: each version, refused login, redirect to another host (not followed with the secret), timeout.
- [x] **4. Root part.** `install_root_part(package: Path, sha256: str)` and `remove_root_part()`, through `pkexec`. The fixed command copies the package
  into a new root-only folder, compares the checksum of the copy, unpacks from it, installs `/opt/ltfa` and the units, starts them, and
  removes the copy. `/opt/ltfa/update` does the same for a package it downloads itself from the release. `ltfa-sensors` and
  `ltfa-frames` do nothing while `ltfa-telegraf` is not running.
  Tests in a container: a package exchanged during the copy is refused, owners and modes, install twice, remove leaves nothing.
- [x] **5. Local servers.** `install(lan: bool) -> Stack` (urls, users), `start()`, `stop()`, `remove(data: bool)`. User units `ltfa-influxdb` and
  `ltfa-grafana`; bound to 127.0.0.1, Grafana to all addresses only with `lan`; logins on, random passwords, sign-up and usage reports off;
  next free port when one is taken; the units start in order and Telegraf after them.
  Tests: the configuration files, port choice, `lan` off and on; live in a container: write, read, restart, remove with and without data.
- [x] **6. Setup.** `run(choices: Choices, report: Callable[[Step], None]) -> Result`, used by `ltfa setup [--local | --influx-url ...]`, `ltfa status`,
  `ltfa rescan` and `ltfa uninstall [--remove-data]`. A failed step undoes what this run did and says what to do. Running it again keeps the
  settings. Without the root part it goes on and lists what is missing. Another PC's name in the database is asked about.
  Tests: both ways end to end with stand-ins, failure in every step, upgrade, name taken, paths with spaces.
- [x] **7. Package and CI.** `tools/build_linux.py --out DIR` makes `wintelefluxana-linux-x64.tar.gz`, its `.sha256` and SBOM, the same bytes every
  time, from an allowlist. CI job "Linux edition" on ubuntu: tests, ShellCheck, generator tests, build, install and uninstall in a container.
  Tests: two builds are equal, a file outside the list fails the build, no Linux file in the Windows package.
- [ ] **8. Setup window.** The same steps in GTK 3, opened by `LTFA Setup.desktop` and by `ltfa settings`.
  Checked by hand on SteamOS: first install local, then remote, then uninstall.
  Built and tested on a screen of its own, without SteamOS. Each page fits the window of 980x680 or scrolls in it, and a controller's
  arrow keys reach everything. **Open: the check by hand.**

Tasks 1, 2, 3 and 4 do not depend on each other. 5 needs 2 and 3; 6 needs 1 to 5; 7 needs 6; 8 needs 6.

## Parts 2 to 5

They were built before the first install on SteamOS, not one after another as planned, and tested with stand-ins for Steam, games and the
desktop. **Open for each: the check by hand on SteamOS** ([DESIGN.md](DESIGN.md), Tests).

- [ ] **2. Control service and tray.** Setup installs both as its last step. When they fail, the install stays and the reason is named.
- [ ] **3. Side menu.** `ltfa/sidemenu.py`, connected to setup: off until somebody ticks it on the page Options or gives `--side-menu`. Its warning
  is beside the tick, and the command shows it and asks, with No as the answer of Enter. Like the tray it is part of the last step, so a
  setup that fails before changes neither it nor Steam's switch file. An uninstall takes it along. Its two proofs are open.
- [ ] **4. Benchmarks and exports.** `ltfa/benchmark.py` and `ltfa/export.py`, in the command, the tray and the side menu.
- [ ] **5. Docs, README, website.** The guide is [docs/linux.md](../docs/linux.md).

Decided in the last round before the first install:

- **A first install that was cut off is finished as it was chosen**, unless something else is chosen then. The choices that no settings hold
  (days of history, folder for the data, name, tray icon, side menu) are in the note for going back, `setup-undo.json`, and, as a failure
  deletes that note, with the settings in `setup-chosen.json` until an install has worked or LTFA is uninstalled. Before, the next run
  made the database with 30 days, which deletes what is older, and in the home folder. The days only count for a database that is made now.
- **A folder that holds a database counts as recorded data**, also when this home folder does not know it yet: fewer days are asked about.
- **While setup works, `ltfa status` says so**, and not that it was cut off. It works on when its window is gone.
- **The package's README says "Made for SteamOS with AMD graphics"** until it was tested there.

## Open before the first install on a real PC

- [x] **Repairing the root part takes nothing from the user's folder.** When one is installed, a repair of the same version goes through
  `/opt/ltfa/update` too, which downloads and checks the release itself; only `--package` (a file the person names) is the exception. A first
  install has to trust the package the person started, as any installer does: a program that could change that package could change the
  command behind the password prompt as well. Test: a changed file in the program folder never reaches `/opt/ltfa` in a repair.

## Review focus

- A PC without a password for `sudo`, as SteamOS comes: setup must not end half done.
- A full disk or a broken download in the middle of the 550 MB: the old install keeps working.
- Ports 8086 or 3000 already used by something else: nothing of it is touched.
- The same PC name on two PCs, or one PC with Windows and SteamOS: no data mixed without asking.
- Uninstall when a service is already gone: it still removes the rest and keeps the data.
