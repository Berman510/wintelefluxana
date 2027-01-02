# Roadmap

What is planned for wintelefluxana, in priority order. How this file is kept:

- **Next up** is ordered by priority: work goes from the top. Each item says its target release.
- When an item is released, it moves out of Next up into [Released](#released) as one line, in the
  same pull request. The detailed notes of finished work go to [roadmap history](roadmap-history.md).
- New requests go into Next up (where they belong by priority) or [Later](#later) the day they
  arrive; ideas without a plan go to [Future ideas](#future-ideas) with a one-line reason.

Last updated: 2026-12-31 (2.1.2).

## Next up

Correctness and lifecycle first (product readiness checkpoint, 2026-12-12): what an install,
upgrade or uninstall does to someone's PC, and whether the history shows what was measured, comes
before new features. Done so far: selective uninstall ownership (1.12.2), graph gaps and the
benchmark Start column (1.12.3), a weekly check of the pinned components for known
vulnerabilities ([security scanning](security-scanning.md)), the tray for every user (1.13.0), and
the [website content](website-content.md) contract, so the website takes product facts from each
release instead of a hand-kept copy (first published with 1.13.0).

1. **Dependency updates that mostly run by themselves** (after 2.0.1). The weekly **Security**
   workflow already reports known vulnerabilities, changed downloads, what is compiled into the Go
   programs and newer upstream releases ([security scanning](security-scanning.md)). Left:
   - updates that never reach users (GitHub Actions, test packages, Docker examples) merge
     automatically once every check passes, without a release; a Docker image that no longer matches
     the installer's pin still fails its test and waits for the next point;
   - for what users do get (Grafana, InfluxDB, Telegraf, PresentMon, LibreHardwareMonitor), a weekly
     job opens one pull request with all updates: SHA-256 verified, every place that names the version
     changed, security fixes marked, and only the last number of `src/VERSION` raised (2.0.1 to 2.0.2).
     A larger jump, such as a new Grafana minor version, says that the dashboards need a look first;
   - merging that pull request and the two signing approvals stay manual: the collector runs with
     full system rights, so a compromised upstream release must not reach PCs without a person.
   To decide: pull requests opened by a workflow do not start CI by themselves, so this needs a small
   GitHub App or one click per pull request.
2. **A tested reset for a forgotten local Grafana `admin` password** (1.12.x).
   `-GrafanaAdminPassword` applies only at Grafana's first start. A documented procedure (Grafana's
   `grafana cli admin reset-admin-password` against the install's data folder and config, run
   elevated with Grafana stopped), or an installer option doing the same, with a lifecycle test that
   resets it and signs in. The password never on a command line that other users can read.
3. **Privileged file and manifest recovery review** (1.12.x). The partial review items R2-3.2
   (manifest and journal edge cases), R2-3.3 (full service restore on rollback), R2-4.1 and R2-4.2
   (links and ownership in privileged file operations), and an upgrade killed while swapping the
   setup folder (recovery driven by the manifest, as the PresentMon copy is). Each with a
   negative-path test.
4. **Evidence from real machines** (owner, no release). The
   [acceptance checklist](acceptance-checklist.md) on clean Windows 10 and Windows 11 VMs, and the
   [gaming overhead protocol](overhead-protocol.md) on the physical PC. Results go to
   [operations](operations.md#what-has-been-verified-and-how) and [performance](performance.md);
   failures become items here.
5. **A local install next to an existing InfluxDB or Grafana** (2.x). Find an InfluxDB or
   Grafana already on this PC (services, tasks, ports, WinGet and common folders) and offer to use
   it instead of installing our own copies, as a remote install does on 127.0.0.1. The uninstaller
   never offers to remove it: ownership evidence as for HWiNFO (1.12.2).
6. **Customize the dashboard in the settings window** (2.x). A **Customize dashboard** button in the
   settings window's Dashboard section opens a customizer in its own window, with a mock of how the
   dashboard will look:
   - move sections, and panels within a section;
   - change a panel's type (gauge, time series, bar graph and so on), offering only the types that
     fit its data;
   - hide a panel or a whole section: it moves to **All other sensors, by part and unit**, the section
     that is collapsed by default;
   - add sections of one's own, and add panels to them by hand;
   - **Restore dashboard defaults** brings back the dashboard as it was first generated.

   The mock shows made-up example data, never the PC's own, and says so: "Preview only — example data
   is shown. These readings are not live measurements from your PC." The layout has to survive
   upgrades, **Rescan hardware...** and a change of the sensor source, so what the owner chose is kept
   in files of its own, never in the generated dashboard.
   Decided (2026-12-30): hiding works the same way everywhere. Unticking a panel under **Panels**,
   which leaves it out completely today, will also move it to the collapsed section; removing it
   completely becomes a separate choice. When the dashboard was changed in Grafana itself, the
   customizer asks what to do with those changes before it replaces anything.
   The settings window's **Dashboard** section, which has the choice of the dashboard that opens first
   (Canvas overview, full dashboard or phone overview), then also has **Customize dashboard**, and **Restore generated defaults**. Each
   kind of dashboard is edited in a way of its own. The list above is for the full dashboard; for the
   Canvas overview (item 7):
   - turn parts on and off, and move them;
   - fans: their names, places, airflow, and which header is which; the kind of CPU cooler;
   - the GPU shown in full, the drives shown, and optional devices such as the WireView;
   - the values each part shows, the health rows, and thresholds and colours;
   - restore the generated layout.

   Groundwork that exists: the Canvas generator reads a settings file for hidden parts, the cooler, the
   GPU, drives and fans, and makes the preview with example data
   ([Canvas overview](canvas-dashboard.md#settings)). Still to do: the window itself, moving parts,
   values per part and thresholds.
7. **The Canvas overview on more PCs** (2.x). Setup makes it and it opens first (2.1.1,
   [Canvas overview](canvas-dashboard.md#opening-first)), with Grafana 11.6 or newer. Phones have a [phone overview](canvas-dashboard.md#phone-overview). Left: switching to it
   by itself (in Home Assistant), kiosk use, real PCs with other hardware, and text alternatives.
8. **Say WTFA instead of wintelefluxana** (2.x), where people read the name: the installer and its entry in Windows' apps,
   the setup, settings and update windows, the tray, the Start menu, messages, documentation and the website.
   - The long form becomes **Windows Telemetry and Failure Analysis**. A historical note stays: WinTeleFluxAna was put
     together from Windows, Telegraf, InfluxDB and Grafana.
   - With Linux support (item 10), the Linux edition could be **LTFA**: Linux Telemetry and Failure Analysis, or LinTeleFluxAna.
   - First a list of every place, split into what is only read and what other things depend on. Names that installs,
     scripts and links rely on stay for now: the service, folders, registry keys, `wintelefluxana.exe`, dashboard addresses,
     database names, file names of downloads, and this repository. Changing those belongs to a full rebrand, with a migration.
   - Side note: find a much better name for that full rebrand. WTFA is the step until then.
9. **Tray phase 2: privileged broker proof of concept.** A named-pipe broker
   ([tray design](tray-design.md)) proven on real Windows: server authentication, explicit pipe
   rights, fail-closed impersonation, and authorization of each request against the configured
   tray user. Its scope does not grow (no database action, no settings change) until those are
   proven by tests and a review. It would also remove the UAC prompt for pausing.
10. **Linux in 2.x**, on the 2.0 collector and data model. Its setup follows the contract for [PC names and IDs](data-model.md#which-pc-is-this),
    so a PC and a Steam Deck can share a database without mixing their data. The Windows setup does already.
11. **What 2.0.0 leaves open** ([2.0 plan](#20-plan)):
    - evidence from real PCs: an install on a PC that never had HWiNFO, changes applied in the settings window, the overhead of 2.0;
    - the classification of PCIe link recoveries on the 2.0 collector, for the HWiNFO source;
    - the offer to delete the 1.x dashboard once its data has expired.

## Later

Agreed, not scheduled. Roughly in this order:

- **Silent installs with settings through the MSI** (`msiexec /qn` with properties for the installer's
  parameters). Until then a silent install is two steps: the package, then setup
  ([commands](installation.md#with-the-windows-installer-package)).
- **Alert rules from the installer** (`-GrafanaAlerts` for `-Local`): the rules in
  `scripts\New-GrafanaAlerts.ps1` exist but are never installed; an optional contact point such as
  a Home Assistant webhook; "HWiNFO data stopped" left out with HWiNFO Free. Then the remaining
  proposed alerts (R2-8.3).
- **Several PCs on one dashboard** (R2-10): per-host intervals, thresholds and system drives; no
  dashboard regression when a host is added.
- **Finish the partial review items** (details in [history](roadmap-history.md#second-review-2026-12-08)):
  persisting every option (R2-3.5), benchmarks on multi-GPU PCs (R2-6.2). The privileged-file and
  recovery items are in Next up.
- **Low-risk independent fixes**, each its own small pull request: per-PC dashboard UIDs that
  could collide (below); the public `setup\output\telegraf.conf` naming the InfluxDB address and
  user (move it to the admin-only data folder); the **Telemetry coverage** stat across PCs with
  different intervals.
- **From the review of the diagnostics export** (2026-12-11; not reproduced, low severity):
  per-PC dashboard UIDs could collide for two PC names that differ only in characters outside
  a-z, 0-9 and `-` (check for a UID owned by another host before writing); an upgrade killed while
  swapping the setup folder (now in Next up, item 3); the public `setup\output\telegraf.conf`
  names the InfluxDB address and user name (no password).
- **Small follow-ups** (2.0.2): InfluxDB 3 detection by its response header under PowerShell 7; the
  event log and configuration writers should use the shared line-protocol writer; `-TrayUser` for
  Microsoft Entra (work or school) accounts.
- **Tests:** uninstalling next to another Telegraf service; screenshot packaging and a case display
  screenshot (R2-11.3).
- **P4:** a benchmark comparison dashboard (R2-6.8), minidump metadata (R2-7.5), the rebrand
  readiness review (R2-16).

## Released

One line per release; the full notes are on the
[releases page](https://github.com/Berman510/wintelefluxana/releases) and in
[roadmap history](roadmap-history.md).

| Version | Date | What it brought |
|---|---|---|
| 2.1.2 | 2026-12-31 | **Benchmarks, notes and reports on any PC name.** On a PC whose name has a lowercase letter or more than 15 characters, benchmarks, notes, configuration markers, incident reports and diagnostics exports now use the name the collected data has. Benchmarks recorded before stay hidden until sent again. [Release notes](release-notes-2.1.2.md) |
| 2.1.1 | 2026-12-30 | **The Canvas overview is made by setup and opens first** (Grafana 11.6 or newer; the full dashboard can open first instead). **Check for updates opens a window**: it says that the latest release is installed, or shows the new version with a link to its release page, and **Update** downloads, checks and installs it. [Release notes](release-notes-2.1.1.md) |
| 2.1.0 | 2026-12-30 | **Your PC as a picture**: the [Canvas overview](canvas-dashboard.md), an optional Grafana dashboard that draws the PC's own parts with live values and a status card that names the most important problem; made with a command, not by setup. **A Grafana folder for each PC**, in a folder `WTFA` (an upgrade renames `wintelefluxana` and moves the dashboards; addresses stay the same), shorter dashboard names, and **All PCs** starts with a table of every PC. [Release notes](release-notes-2.1.0.md). |
| 2.0.1 | 2026-12-30 | **Security and reliability hardening.** What runs or is read with administrator rights must be changeable by Windows' administrator identities only, not by a single account: an install whose record or data folder an account owns is refused, with what to change. The installed InfluxDB password or token is used only for the server it was given for (`-ReuseInfluxCredential` allows another), and redirects that would take a credential elsewhere are not followed. Benchmarks run with administrator rights keep their sessions in an administrators-only folder; sessions in your profile are still listed (`Stop-Benchmark.ps1 -ImportFromProfile` takes one over). `-GenerateOnly` and `-WhatIf` leave an install as it is. Game readings with LibreHardwareMonitor count each frame at the time it was drawn, so they are 2 seconds behind the game. A name InfluxDB cannot store unchanged is refused with the reason. The local InfluxDB and Grafana are installed from checked files only, and an upgrade stops when others could have changed their data ([what to do](troubleshooting.md#the-data-of-the-local-influxdb-and-grafana-is-refused)); the first upgrade downloads both once more. **Grafana 13.4.1** for the local stack and the Docker Compose examples. |
| 2.0.0 | 2026-12-29 | **HWiNFO is no longer required, and wintelefluxana is a compiled app**: the project's own collector reads HWiNFO (default) or LibreHardwareMonitor (without HWiNFO; fewer sensors); setup, settings and the tray are one program, `wintelefluxana.exe`; sensors and panels can be turned off; benchmarks find the game that drew, also one that opens later; a new dashboard built from the PC's own sensors, with the 1.x dashboard kept as history. [Release notes](release-notes-2.0.0.md). |
| 1.15.0 | 2026-12-28 | **Windows updates, Microsoft Store app updates and installed, updated or removed programs** are recorded under Configuration changes & notes and as markers on the graphs (Microsoft Defender's definitions in the table only); closing HWiNFO is no longer recorded as a change. **The tray notices when HWiNFO records a game under another program's name**, which left the Gaming panels empty while everything looked healthy, and says to restart HWiNFO. A benchmark for a game that is not running (often its title instead of its program's name) is asked about before it starts, and a window title typed in full is recognised. The installer runs only Windows' own signed WinGet for HWiNFO, not one found through PATH. When Grafana's certificate is why the dashboard was not sent, the installer says so. |
| 1.14.0 | 2026-12-28 | **A signed Windows installer (MSI)**: a normal download from a verified publisher that opens the same setup wizard, with a Start menu entry and an entry in Windows' installed apps whose Uninstall button runs the uninstaller. It takes over an install made with `get.ps1` or the ZIP; both stay supported. The package alone does not update the collector, setup does: the tray offers **Finish the update** until setup has run. The tray can open Settings and Rescan hardware again on installs whose setup folder was closed to it, and asks GitHub again before it announces an update it only remembered. |
| 1.13.1 | 2026-12-27 | **Grafana 13.3.4** for the local stack and the Docker Compose examples (was 13.3.2): security fixes, including CVE-2026-142621 (critical: a Viewer could crash Grafana, and possibly run code in it, through SQL expressions), CVE-2026-130389 and CVE-2026-130388 (high), and CVE-2026-88965 (high; only where user signup is enabled, which the local stack and the examples keep off). |
| 1.13.0 | 2026-12-12 | **The tray for every user**: `-TrayAllUsers` (or **Tray icon for every user** in the wizard) starts the tray at each person's sign-in, in their own session and not elevated, with pausing, benchmarks and diagnostics exports for each; every action that needs administrator rights still asks, and acts only for the account whose tray asked; a standard account's tray works with an administrator's password (its benchmarks kept in an admin-only folder it can read, listed by the tray and the benchmark scripts). The folder trust checks no longer count an entry that only allows reading as a problem. Works with nobody signed in (remote or scripted installs); upgrades keep it, `-TrayAllUsers:$false` goes back to one account. Each release now also publishes the [website content](website-content.md) (`website-content-1.13.0.*`, attested), checked against the docs and code. |
| 1.12.3 | 2026-12-12 | Graph lines break where nothing was collected (PC off or asleep, collection paused, outages) instead of being drawn straight across; the gap follows the install's collection interval, which the telemetry coverage stat now uses too (it assumed 10 s). The benchmark table says `not recorded` for a start runs before 1.7.2 did not save. |
| 1.12.2 | 2026-12-12 | The uninstaller removes only what it can show is wintelefluxana's: the manifest and the record of kept parts must be changeable by administrators only; a service must run exactly the recorded program; a scheduled task or firewall rule must point at a program inside that part's own folders; HWiNFO is offered for removal only while the uninstall entry its install added is unchanged (same entry, folder and version). `-RemoveData` removes only what an install creates in the data folder and keeps the rest. An interrupted uninstall can be run again to finish, and a failed HWiNFO removal is recorded so a later run can retry. Whatever fails a check is kept, with the reason shown. |
| 1.12.1 | 2026-12-12 | The install wizard offers **InfluxDB + Grafana on this PC** first and preselects it, as the recommended choice for a first install; an existing server is for people who already run InfluxDB and Grafana elsewhere. The server URL is no longer pre-filled with `http://`. The commit charge panels say a crash at ~100% is consistent with running out of memory, not proof of it. |
| 1.12.0 | 2026-12-12 | **Choose what the uninstaller removes**: frame capture, the local InfluxDB and Grafana, their history, reports, and HWiNFO when the installer installed it, each kept or removed (a checklist in the menu; `-KeepFrameCapture`, `-KeepLocalStack`, `-KeepReports`, `-RemoveData`, `-RemoveHWiNFO`). What is kept is recorded: running the uninstaller again removes it, installing again takes it over. `-RemoveData` after an uninstall that kept the history works again. |
| 1.11.0 | 2026-12-11 | **Export diagnostics** in the tray: the last 30 minutes, the window around a crash event of the last 24 hours, or a range typed as you would say it ("yesterday at 10pm"), shown back in local time; one ZIP with this PC's measurements as CSV, the markers, the incident report, a README and a manifest (schema version, privacy mode, per-measurement status and limits, hashes). Shareable by default (an allowlist of hardware telemetry, checked for this PC's identifiers and the install's credentials before it is saved) or full; made in an admin-only store and copied by the tray. Incident reports of an install move to an admin-only folder. |
| 1.10.5 | 2026-12-11 | When Grafana's home dashboard (the organization's) is still the shared dashboard that the per-PC dashboards replaced, an upgrade makes **All PCs** the home, so Grafana's home page shows the new dashboards. Without the Admin role it says where to change it. |
| 1.10.4 | 2026-12-11 | The PowerShell window the tray opens for **Settings...** and **Rescan hardware...** closes by itself 15 seconds after the work is done (any key closes it sooner), and stays open until Enter when something failed or there is something to do. |
| 1.10.3 | 2026-12-11 | The tray's **Rescan hardware...** and **Settings...** work after a 1.10.2 upgrade: 1.10.2 made the setup folder's generated files (`output`) unreadable to the signed-in user, so the tray could not check that folder ("Attempted to perform an unauthorized operation"). They get the setup folder's own permissions now: readable by Users, changeable only by administrators. |
| 1.10.2 | 2026-12-11 | Checked with a real WireView Pro II: the fault flags panel shows its over-power and over-temperature flags too, and a new **Pin power** panel shows each pin's power. The tray runs **Rescan hardware...** and **Settings...** again after an upgrade: the generated files in the setup folder (`output`) were left writable by the account that ran the installer, so the tray refused that folder; they are administrators-only now, and the next install, upgrade or rescan repairs them. |
| 1.10.1 | 2026-12-11 | The case display's kiosk link is updated on an upgrade again (1.10.0 stopped with "Read-HardwareProfile is not recognized" after the dashboards were built; the install itself completed). |
| 1.10.0 | 2026-12-11 | **Rescan hardware...** in the tray (`rescan-hardware.ps1`): reads HWiNFO's sensors again, lists the devices that came or went and rebuilds this PC's dashboards, for a local Grafana or your own (with the saved token), without touching the collector. New **Other devices (found by HWiNFO)** row: any device no panel is made for (fan and pump controllers, flow meters, VRM sensors, embedded controllers, batteries, new add-ons) gets panels per kind of reading, so new hardware shows up with no flag. |
| 1.9.1 | 2026-12-11 | Fixes from the first real 1.9.0 upgrade: `get.ps1` passes `-GrafanaToken`, `-Password` and credentials to the installer (encrypted for your Windows account, not as text), and fails when the installer cannot start; the `wintelefluxana` folder is made with an Editor token (Grafana answers 403, not 404, for a folder it may not read), and wintelefluxana's dashboards left at the top level (the per-PC ones, the case display and its kiosk copy, the replaced shared one) move into it; admin-only files are written correctly from PowerShell 7; no kiosk link with an Editor is a note, not a failure |
| 1.9.0 | 2026-12-10 | A dashboard per PC for your own Grafana, built from its own hardware (no Host dropdown, no panels it cannot fill), the shared All PCs overview, all in a `wintelefluxana` folder; the shared dashboard of earlier versions kept and marked replaced; the tray's **Update for new hardware...**; a Grafana token kept admin-only for later upgrades |
| 1.8.1 | 2026-12-10 | Fixes from real installs: `get.ps1` names a mistyped option; the tray always runs an admin-only installer copy (an upgrade from a download or checkout no longer breaks Settings, Pause and benchmarks); Windows PowerShell started from PowerShell 7 can check signatures; a storage budget for frame captures (size, free space, kept captures); legacy migration verified on a real PC and in the lifecycle test |
| 1.8.0 | 2026-12-10 | Exact benchmark FPS from the installer (`-FrameCapture`, hardened after two reviews); one game per FPS stat and a Games table; connect-first remote Grafana with dedicated accounts; dashboard edits kept across upgrades; kiosk links for the case display |
| 1.7.2 | 2026-12-10 | Regions drawn on Grafana 13; Start, End and Duration in the benchmark table |
| 1.7.1 | 2026-12-10 | Tray links to a remote Grafana only as given |
| 1.7.0 | 2026-12-10 | Regions for benchmarks and time off or asleep; markers per PC; CI logs that need no reading |
| 1.6.2 | 2026-12-10 | Faster installs and upgrades |
| 1.6.1 | 2026-12-09 | Moving a local install to a server removes the local stack |
| 1.6.0 | 2026-12-09 | Tray Settings; benchmarks from the tray |
| 1.5.1 | 2026-12-09 | Legend & help row on the dashboard |
| 1.5.0 | 2026-12-09 | Pause and resume collection from the tray |
| 1.4.0-1.4.3 | 2026-12-09 | Tray phase 1 (health, links, update notices); markers on Grafana 13 |
| 1.3.0 | 2026-12-09 | Case display; network row; faster, reproducible releases with attestations; hardware fixtures |
| 1.2.0 | 2026-12-09 | One-line install (`irm .../get.ps1 \| iex`) |
| 1.1.0-1.1.2 | 2026-12-08/09 | Coverage panel fixes; Grafana without signing in; HWiNFO Auto Start checks |
| 1.0.0-1.0.1 | 2026-12-08 | First releases: semver from `VERSION`, released on merge |

## 2.0 plan

**Status:** released as 2.0.0 on 2026-12-29; what it brings is in the [release notes](release-notes-2.0.0.md), and what
it leaves open is item 11 of [Next up](#next-up). The rest of this section is the plan as it was made, with its decisions and dates.

Re-planned 2026-12-09. The goal of 2.0: **monitoring with no manual steps on the PC** (only the parts of a
remote InfluxDB or Grafana that this project cannot control stay manual). HWiNFO64 is today the one
prerequisite wintelefluxana cannot install or license for the user: a separate install, and HWiNFO Pro for
unattended use beyond the free version's 12-hour shared-memory limit. 2.0 makes it optional. A major version because the measurements, the hardware profile and every dashboard query change.

**Kept as they are:** Telegraf as the collector framework (its buffering, outage handling, inputs and
outputs), InfluxDB as the history and Grafana for dashboards and alerts. They are why the data survives
outages and can be read from anywhere; 2.0 changes where sensor readings come from, not that pipeline.

**A compiled app (decided 2026-12-14, owner).** 2.0.0 turns wintelefluxana into a real app: the parts
that are wintelefluxana's own — the collector, the tray, the installer wizard and their shared logic —
move from the PowerShell scripts into a compiled application. Proposed as C# on .NET 10 (LTS): LHM
builds for .NET 10, so a C# collector hosts it as a library; the tray and the wizard keep the WinForms
surface they have today; the code-signing path is proven (a test signature verified 2026-12-14). The
pipeline stays as above: Telegraf, InfluxDB and Grafana are the data plane, not the app. The scripts
remain the shipping mechanism until each compiled replacement is proven on a real PC (phase 1's gate),
and retire after that; nothing is removed on a promise. Phase 1 confirms the language, the runtime
model (self-contained or framework-dependent) and the app's shape, and records the outcome.

**Scope (decided 2026-12-09):** wintelefluxana captures and keeps the PC's telemetry and events as history,
for observability that leads to successful troubleshooting. Every 2.0 item is judged by that. Not planned:
in-game overlays, desktop widgets, per-app internet tracking or other live-only views (an overlay maybe much
later, as its own decision).

**HWiNFO plugin (decided 2026-12-13).** The Telegraf `execd` plugin that reads HWiNFO's shared memory is
built with Go 1.19 and has no CPE, so the weekly Security workflow can only match GitHub advisories
about it ([security scanning](security-scanning.md)). It is replaced rather than kept and patched,
folded into this plan: phase 1 decides the replacement collector and phase 3 builds it, after which the
new collector takes over the sensor readings. Since 2.0.0 the plugin is only for installs that keep it, watched by the
weekly Security workflow.

### What was checked (2026-12-09)

- **[LibreHardwareMonitor](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor) (LHM):** open source,
  **MPL-2.0** (not MIT), actively maintained (v0.9.6, 2026-02; builds for .NET 10). Its library
  (`LibreHardwareMonitorLib.dll`) can ship inside this MIT project **unmodified**, with its license text,
  a link to its source and an SBOM entry. Recent releases added the Thermal Grizzly **WireView Pro II**
  (today read through HWiNFO), NVIDIA core voltage, NVMe thermal sensors and many boards, and a
  Prometheus-format `/metrics` endpoint in its web server.
- **Kernel access: [PawnIO](https://pawnio.eu)** (driver GPL-2.0; its setup is freeware). LHM no longer uses
  WinRing0 (flagged as vulnerable and blocked by Microsoft Defender); it reads CPU and motherboard sensors
  through PawnIO, whose modules ship inside LHM's library (LGPL-2.1). The driver is a separate install:
  WinGet `namazso.PawnIO` (2.2.0), installer validly Authenticode-signed by its author. Without it, GPU,
  drive and some other readings still work; CPU temperatures and Super I/O (fans, voltages) do not.
- **What only HWiNFO gives today**, to check against LHM on real hardware: its PresentMon sensor (done for 2.0: with LHM
  the collector runs PresentMon itself), WHEA error counts as sensors (the event log already gives
  them), DIMM temperatures, and board-specific sensors.

### Phases

1. **Prototype and decision** (no release). On this PC and the test fixtures' hardware: load the LHM library
   (with and without PawnIO), dump every sensor, and compare it reading by reading with HWiNFO: names, units,
   update rate, values under load. Measure the collector's CPU and memory against today's Telegraf + HWiNFO
   plugin ([performance](performance.md)). Decide: LHM as the default with HWiNFO kept as an option (expected),
   or LHM alone. With the compiled-app decision (2026-12-14) it also stands up the app skeleton — one
   .NET solution: the shared library, a collector hosting LHM, the tray and the wizard shells — and
   confirms the proposal by building it: the language and runtime, self-contained or
   framework-dependent, and how today's tray and wizard behaviour maps onto it. Nothing replaces a
   script until the skeleton proves it on this PC.
   Under way: the skeleton is in `src/app/` (`Wtf.Core`, `Wtf.Collector`, `Wtf.Tray`, `Wtf.Wizard`)
   and builds with the .NET 10 SDK. The elevated run is done (PawnIO installed and in use: 460
   sensors from 45 hardware items, no errors, against 360 from 41 not elevated), and
   `tools/Compare-SensorSources.ps1` has made the reading-by-reading comparison against HWiNFO on
   the dev PC. Findings:
   - Values agree where the two are sampled at the same moment: under a controlled load, GPU junction
     temperature and D3D memory usage matched to the reading; the idle-time differences were
     snapshot skew, not wrong values. Readings taken seconds apart (fans, voltages, per-core clocks)
     drifted with load, which is why the comparison runs under load.
   - Coverage: LHM carries the core telemetry (CPU clocks, loads, temperatures, power; GPU
     temperature, fans, power, memory; board fans and voltages; DIMM temperatures and timings; SSD
     temperature and health; the OCTO and WireView add-ons; network). HWiNFO alone has C-state
     residency, PresentMon frame rates, WHEA entries, per-core CCD temperatures, GPU memory-chip
     temperatures and hot spot, per-rail GPU power, PCIe lane error counters and DIMM PMIC voltages;
     LHM alone has per-engine D3D loads, fan control and PCIe throughput. The comparison report lists
     the gaps per component.
   - The 2.0 data model must absorb the naming and unit differences: LHM's Super I/O sensors are
     positional ("Temperature #3"), its system-memory sensors are in GB where HWiNFO reports MB,
     LHM's NVIDIA load "GPU Power" is a percentage of the power limit (its watts are "GPU Package";
     corrected 2026-12-15, it had been read as watts typed as load), and core indices are off by one
     between the sources (HWiNFO 0-based, LHM 1-based). Phase 2's published mapping covers this.
   - One value is wrong, not merely differently named: LHM reports AMD Zen 5 core VID at 0.28-0.31 V
     where HWiNFO reads 1.28-1.32 V, under load and at idle alike. Investigated 2026-12-14: a known
     LibreHardwareMonitor bug, not a hardware difference. LHM 0.9.6 decodes "Core #N VID" as
     1.550 - 0.00625 x bits 21:14 of MSR C001_0293, a Zen 1-4 layout; on Family 1Ah (Zen 5) that
     field no longer holds the VID, so LHM reads ~194-202 counts and reports 0.29-0.34 V where
     HWiNFO's SVI3 TFN read gives 1.25-1.35 V (upstream issues #1684, #2084 and #1626, unfixed;
     LHM also skips its own SVI TFN read-out on Ryzen 7000/9000, and a non-elevated run reports a
     constant, equally wrong 1.55 V). Decision: VID stays out of the default metrics; the mapping
     flags LHM AMD Zen 4/5 VID as untrusted, and any VID display must source it from HWiNFO until
     upstream fixes the decode.
   - Cost is in the 1.x range: a 30-second elevated run under ~63% system CPU load used 2.1 s of CPU
     over 35 s wall (including start-up) and ~116 MB working set, against HWiNFO64's 4% / 171 MB
     baseline ([performance](performance.md)).
   Decision (2026-12-28, replacing the one for LHM as the default): **HWiNFO stays the default source,
   as in 1.x, and LHM is the option for PCs without it.** HWiNFO reads more sensors (422 readings against
   310 on the dev PC). The installer says, before it changes anything, that LHM on its own can show
   fewer sensors.
2. **Source-neutral data model.** Today the hardware profile, the Telegraf measurement `hwinfo` and every
   dashboard query use HWiNFO's sensor and reading names. 2.0 writes one schema of its own (component, sensor,
   reading, unit, tags for the GPU index and the drive), mapped from LHM and from HWiNFO, so dashboards,
   alerts, benchmarks and the case display do not care which source runs.
   **History from 1.x stays usable through the change**, which is the point of the project:
   - the 1.x `hwinfo` measurement is never deleted or rewritten in place by an upgrade;
   - a published mapping from each 1.x HWiNFO sensor and reading name to the new schema (per GPU, drive and
     board), with the readings that have no equivalent listed;
   - dashboards for a transition period read both (the new schema, and 1.x data through the mapping) so a
     time range across the upgrade has no gap, then an optional, resumable conversion of old data into the
     new schema (dry run first; decided in phase 1 by data size and InfluxDB version);
   - **After an upgrade (decided 2026-12-27):** the PC gets a new 2.0 dashboard, and its 1.x dashboard is kept
     as a separate, linked history dashboard. The upgrade says so, and says when the 1.x history runs out,
     from the retention the database really has. A later 2.x upgrade, once that time has passed, checks that
     no `hwinfo` data of this PC is left and only then offers to delete the 1.x dashboard. It never deletes it
     unasked (non-interactive runs keep it), and it keeps the dashboard when the check cannot be made. With
     data kept forever there is no such offer.
   - **Converting 1.x data (to be decided after a trial):** possible for the readings in the transition map,
     which holds the unit conversion; the originals stay until retention removes them. Readings without a 2.0
     equivalent stay 1.x only. With LHM, drives, board temperatures and fans, and add-ons are named
     differently ([sensor mapping](sensor-mapping.md), Known limitations), so they would stay separate lines.
     Most useful for long or unlimited retention; with the local default of 30 days the history dashboard
     covers it. Measure time and disk use on InfluxDB 1/2/3 first;
   - benchmark sessions and their comparisons keep working across the change: results record which source
     measured them, and a comparison across sources says so;
   - tests: the same synthetic history queried through the 1.x and 2.0 dashboards gives the same values.
   Under way (2026-12-14): the schema and both mappers are in `src/app/Wtf.Core`
   (`CanonicalModel.cs`, `SensorNormalizer.cs`, `HwinfoMapper.cs`, `LhmMapper.cs`), covered by
   `src/app/Wtf.Core.Tests` (`dotnet test`). One `CanonicalReading` carries component,
   sensor, reading, unit, source and tags (GPU index and kind, drive, normalised core index, DIMM
   slot, adapter), and its `MetricKey` is the identity shared across sources. The mappers absorb the
   differences listed above: positional Super I/O sensors group as board, data sizes convert to bytes
   (the GB-vs-MB memory case), and core indices normalise to 0-based (HWiNFO 0-based, LHM 1-based).
   The published 1.x-to-2.0 mapping is [sensor mapping](sensor-mapping.md): every reading of the
   reference machine mapped, the no-equivalent readings listed. The equivalence table is done
   (2026-12-15): name-aware rules plus the tags that tell instances apart (rail, memory chip,
   engine, SMT thread, C-state, lane), checked on the reference machine's real readings from both
   sources (HWiNFO's profile and an LHM dump): every reading has its own key, and 92 quantities
   share one key across the sources. The tables are generated and kept current by a test. Drives,
   positional board sensors, add-ons and CPU threads are not joined across sources yet; the
   collector resolves them (the mapping's Known limitations). The storage schema is decided
   (2026-12-15, [data model](data-model.md)): one measurement `wtf_sensor`, one field `value`, the
   reading's identity in tags (`Wtf.Core.LineProtocol`), chosen for series count, several PCs per
   database and InfluxDB 3's table-per-measurement storage. Transition dashboards (2026-12-15):
   a PC's dashboard generated with its transition map reads 1.x history and 2.0 data as one line
   per reading for the sensor queries ([data model](data-model.md#transition-reading-1x-history)),
   checked on InfluxDB 1/2/3 and through Grafana's own transformation code. Remaining in this
   phase: the hand-written 1.x queries (throttling, PresentMon, drives) and benchmarks on 2.0 data.
   The alert rules and the All PCs overview read 1.x and 2.0 PCs together (2026-12-28), checked with
   synthetic data on InfluxDB 1/2/3 and Grafana, not yet on a real 2.0 PC. The dashboard and the case
   display every 2.0 PC gets are built from its
   2.0 hardware profile (2026-12-28, [data model](data-model.md#the-20-dashboard)), by the installer and the
   rescan. PCIe recovery detection comes later (decided 2026-12-27): it needs HWiNFO's error
   counters, which LHM does not have, so it will be for the HWiNFO source only. CI builds the app and runs these
   tests (**App build and tests (.NET)**, locked NuGet restore, warnings as errors), also after each
   merge; building and signing the shipped collector lands with phase 3.
3. **Collector.** Options, decided in phase 1: (a) a small collector of our own that hosts the LHM library and
   writes line protocol, run by Telegraf as an `execd` input (as the HWiNFO plugin is today) or on its own;
   (b) LHM's `/metrics` endpoint read by Telegraf's Prometheus input (needs LHM's application running, so
   less self-contained). Either way: pinned, SHA-256 verified, admin-only folder, run as SYSTEM, and the same
   install transaction and rollback. A collector of our own is a compiled program: building and signing it
   in CI is part of this phase (today the project ships no compiled code of its own). The
   compiled-app decision (2026-12-14) makes option (a) the expected path: the collector is the app's
   core, written in the app's language (C# on .NET 10, proposed) and hosting LHM as a library; phase 1
   confirms it.
   Under way (2026-12-15): `Wtf.Collector run` is the collector on LHM and on HWiNFO's shared memory,
   a Telegraf `execd` input writing `wtf_sensor` and its own health, and the PC's 2.0 profile
   ([data model](data-model.md#the-collector));
   checked under the pinned Telegraf on the reference machine. One source per PC (decided
   2026-12-15): the wizard offers HWiNFO (first and
   preselected, decided 2026-12-28) or LHM, with the notice that LHM can show fewer sensors, not both. The HWiNFO source reads its
   shared memory (`--source hwinfo`), which replaces the 1.x plugin once installed. The install is
   wired the same day: `-SensorSource lhm|hwinfo` with `-CollectorDir` installs the collector
   package — a self-contained build with a per-file SHA-256 manifest the installer verifies before
   touching anything — in the normal transaction, replacing the 1.x plugin; the manifest records the
   source, so a plain `-Upgrade` keeps it
   ([installation](installation.md#the-collector)). CI builds the package on every
   code run, and the elevated lifecycle run drives the 1.x to 2.0 upgrade end to end. The installer
   accepts a package only when it is intact and trusted (its manifest's SHA-256 pinned in
   `dependencies.json`, or a signed build), checked again on the staged copy it installs; until a
   release is pinned or signed, `-AllowUntrustedCollector` installs development builds
   ([security](security.md#the-20-collector-package)). The release workflow builds and signs the collector
   ([the signed package](development.md#the-signed-package)). Remaining in this phase: the tray's collector
   health. The setup wizard asks for the source when the collector is installed or given.
   The scan now becomes the [2.0 hardware profile](data-model.md#the-20-hardware-profile)
   (`SensorProfile.psm1`), and the Telegraf config and the dashboards are generated from it. The installer
   does this (2026-12-28): with `-SensorSource` it scans the PC with the checked collector, so `lhm` needs no
   HWiNFO, and requires the collector to deliver readings
   ([installation](installation.md#the-collector)). An upgrade from 1.x keeps the 1.x
   dashboard and hardware profile as history, next to the 2.0 ones, and records what is needed to offer
   removing them later.
   Next: the first install on a real PC without HWiNFO, the offer to remove the 1.x dashboard once its data
   has expired, and the transition dashboards on the 2.0 profile.
4. **Driver, with consent.** The installer offers PawnIO through WinGet (like HWiNFO today: off unless agreed,
   or `-InstallPawnIO`), explains what it is and what is missing without it, verifies the signature, and
   records that it installed it. Never bundled. Done in the installer and uninstaller (2026-12-28; not yet tried on a
   real PC without PawnIO). The tray says which kinds of readings are missing and why.
5. **Installer, wizard and tray.** HWiNFO stops being required: the preflight, the HWiNFO setup step and its docs
   become the optional path. The wizard asks for the sensor source only when both are possible.
   The code-signed MSI came first, in 1.14.0; 2.0 builds on it. Under the compiled-app decision the wizard
   and the tray are compiled parts of the app; until each is proven on a real PC the MSI wraps the same
   scripts and the PowerShell installer stays the engine ([graphical installer](#graphical-installer-and-tray-app)).
   Signing uses Azure Artifact Signing (account and certificate profile set up 2026-12-14; a test
   signature verified the same day), the same signature the phase 3 collector gets, so Windows shows
   a verified publisher (a new download can still get a SmartScreen warning until it has a reputation).
   The installer installs, upgrades, rolls back and removes the compiled app, and the release and MSI can carry it
   and the collector (2026-12-28, [the 2.0 packages](development.md#the-20-packages)); the install steps are in the CI
   lifecycle run, and were tried on a real PC (2026-12-29). The app is one program: the tray opens its settings window (tabs with every
   setting at once, applied by the same installer; 2026-12-29), setup asks before it
   installs an unsigned build, and `tools/New-TestPackage.ps1` makes a folder to test it by hand (2026-12-28).
   The release workflow builds and signs both, and puts them into the ZIP and the MSI
   ([the signed package](development.md#the-signed-package), 2026-12-29).
6. **Uninstall choices** (the choices exist since 1.12.0; PawnIO joins them): every component wintelefluxana installed, PawnIO included,
   can be kept or removed; what was there before is never offered.
7. **Docs, notices, tests.** A `THIRD-PARTY-NOTICES` file in the release (LHM MPL-2.0, PawnIO modules LGPL-2.1,
   PresentMon MIT, Telegraf MIT, the hwinfo plugin MIT) next to the SBOM (done 2026-12-28); installation and security guides;
   fixtures from LHM dumps of several machines; integration and lifecycle tests with the new collector.

8. **Linux (2.x, after the Windows release; added 2026-12-10).** The source-neutral data model
   (phase 2) is what makes Linux possible: the same schema, dashboards, alerts and benchmarks, fed by
   Linux sources. It ships as a separate Linux build; no code from one platform goes into the other's
   package ([Linux support](#linux-support)). Research and sources are in [Linux support](#linux-support). Two ways to read sensors,
   compared in phase 1's prototype on a Linux machine as well:
   - **LHM on Linux:** not a stated platform today (its README lists Windows drivers and Windows
     Forms), but its library targets .NET 10, Storage was enabled for Linux (merged 2026-08), and the
     HAWK driver it integrated on 2026-12-09 is described as portable to Linux (with DKMS modules).
     Check which readings it gives on Linux without root, and how that changes upstream.
   - **The kernel directly:** hwmon (`/sys/class/hwmon`) through Telegraf's `sensors` input,
     `amdgpu` sysfs and `nvidia_smi` for GPUs, `smart` for drives, AER counters for PCIe, the systemd
     journal for events, MangoHud logs for FPS.
   Decide by coverage, root needs and the install on immutable systems (SteamOS, Bazzite). If one
   collector of our own can host LHM on both, Windows and Linux share it; if not, Linux uses the kernel
   sources with the same schema.

### Improvements to consider for 2.0 or after

Ideas from looking at how other Windows PC monitors present their data (none copied; each needs its own
design here), kept only where they help troubleshooting from history:

- **Plain-language explanations of crashes and incidents:** for each GPU driver reset, WHEA error, blue screen
  or unexpected shutdown, what it probably means, what to try, and what changed before it (the incident report
  and the configuration markers already have the data).
- **Before and after a change:** after a driver, BIOS or Windows change, compare the following days with the
  ones before (temperatures under similar load, crash counts) and say whether it ran hotter or less stable.
- **Fan health over time:** a warning when a fan turns slower than it used to at the same duty cycle (a
  failing bearing, dust), from the history already collected.
- **Per-game heat and power:** how hot and how much power each game runs the PC, and how that changes
  over months (the PresentMon sensor and benchmark sessions already name the game).
- **Records and recaps:** the day's or week's highs, records set, and an optional daily or per-game summary
  notification from the tray.
- **Updates that apply themselves (opt-in):** the tray's [update window](tray.md#updates) installs a new release
  on request; left is doing it without a click, at the next sign-in for example.
- **Footprint figures in the README:** CPU, memory and disk use per day of history, measured as in
  [performance](performance.md), stated up front.
- **Running without admin rights** (read-only, for a standard account): investigate what can be collected
  without elevation; today the service needs it to install.

## Future ideas

| Idea | Why |
|---|---|
| Run Telegraf as a virtual service account instead of LocalSystem | Least privilege; needs testing that HWiNFO shared memory and counters stay readable. |
| Test on AMD and Intel GPUs and an Intel CPU | Patterns follow HWiNFO naming, never seen live. |
| Locale-independent Windows counters (`UseWildcardsExpansion`/counter IDs) | Non-English Windows shows empty Windows-counter panels. |
| Detect hardware/HWiNFO changes automatically and offer `-Upgrade` | Profiles go stale after a GPU swap or HWiNFO update. |
| Sign the release binaries (MSI, collector) | A ZIP cannot carry an Authenticode signature and managed signing does not export keys for scripts; the MSI and the compiled collector are signed instead ([2.0 plan](#phases) phases 3 and 5). |
| winget / Scoop package | Easier installs and updates. |
| Flux / SQL variants of the dashboard | InfluxQL works everywhere today, but 3.x is SQL-first. |
| Home Assistant sensors/alerts from the same data | Many users already run HA next to InfluxDB. |
| Synthetic demo dataset for screenshots and docs | Screenshots without exposing a real PC's data. |
| Guided dashboard customization ([details](#guided-dashboard-customization)) | Choose what is shown, which discovered hardware is used and where panels go, without editing JSON. |
| Graphical installer (MSI) and tray app ([details](#graphical-installer-and-tray-app)) | A normal Windows install and a place to change settings later; silent installs with flags stay. |
| ~~Case display / kiosk dashboard~~ done in 1.3.0 ([notes](#case-display-dashboard)) | A separate small-screen dashboard next to the full one, for a monitor inside the PC case, a wall tablet or a kiosk; a natural use for HWiNFO Pro, `-Local` and `-GrafanaAnonymous`. |
| VictoriaMetrics as an optional `-Local` backend ([details](#victoriametrics-as-an-optional-local-backend)) | Possibly lighter local installs; only if measurement shows the database matters. |
| Linux support, including immutable distros such as SteamOS ([details](#linux-support)) | Linux gaming PCs and Steam Decks; the kernel exposes most sensors, so no HWiNFO. Needs research first. |
| Lighter `-Local` defaults | 2 s HWiNFO interval, skip readings no panel uses, optional downsampling for long retention: cheaper than a new database. |

### Guided dashboard customization

Today the dashboard is generated from the hardware profile with a few switches (`-WireView`,
`-PresentMon`). A guided step (wizard question first, later the tray app):

- Pick rows and panels: overview, gaming, CPU, GPU, PCIe, storage, network, collector health,
  event log; per-panel on/off.
- Review what hardware discovery found and choose: which GPU is "the GPU", which drives,
  fans and temperature sensors are shown, friendly names ("Front intake" instead of "Fan3").
- Order and size: move rows up/down, compact or detailed layout, the case-display layout.
- Saved as a small `dashboard-settings.json` next to the hardware profile, so `-Upgrade` and
  regenerating keep the choices (generated JSON is never hand-edited).
- Preview: render the result in the local Grafana before applying.

### Graphical installer and tray app

Status: the tray is released (1.4.0 onwards, [System tray app](#system-tray-app)); the signed MSI installer
is released (1.14.0).
2.0.0 moved the tray and the wizard into a compiled app, as decided on 2026-12-14 ([2.0 plan](#20-plan)).

- **Installer:** an MSI (WiX Toolset) wrapping the same scripts (an MSIX or winget package stays an
  alternative). The PowerShell installer stays the engine until the compiled wizard replaces it (phase 5), so silent installs keep working
  (`msiexec /i wintelefluxana.msi /qn INFLUXURL=... ` mapping to the same flags, and
  `install.ps1 -NonInteractive ...` as today). Needs code signing or SmartScreen warnings make it
  worse than the ZIP.
- **Tray app:** a small per-user app (no admin while running; asks for elevation only to apply
  changes): status (HWiNFO healthy / collector running / data arriving, from
  `Get-HwinfoStatus` and the coverage queries), open dashboard, start/stop a benchmark session,
  write an annotation, run an incident report for "just now", change settings and the
  dashboard (the guided customization above), upgrade.
- Technology (decided 2026-12-14 with the compiled-app decision; phase 1 confirms): .NET WinForms for
  the Windows app — the tray and the wizard keep their WinForms surface, LHM is a .NET library, and the
  signing path is proven; the cross-platform shell idea is set aside, since Linux ships as a separate
  build with its own installer ([Linux support](#linux-support)). Must not add background CPU load on a
  gaming PC (poll rarely, nothing while a game runs fullscreen).

### Case display dashboard

Small monitors inside PC cases (8.8" bar screens, 5" panels), wall tablets and kiosk screens can
show an always-on view of the PC. Released in 1.3.0; the proposal as written on 2026-12-08:

- **A separate dashboard**, not a mode of the full one: the full dashboard stays as it is for
  investigating, and the kiosk dashboard is generated next to it (its own uid, e.g.
  `wintelefluxana-kiosk`), provisioned into the same Grafana and kept by `-Upgrade`.
- `New-Dashboard.ps1 -Layout CaseDisplay` with presets for common shapes (1920x480, 480x1920,
  800x480, 1024x600): a few large stat/gauge panels (CPU and GPU temperature and load, FPS, GPU
  power, a fan or the power connector), dark, no legends, 5 s refresh, readable from a distance.
- **Customizable on its own**: which tiles, their order and thresholds are chosen separately from
  the full dashboard, through the same `dashboard-settings.json` (one section per dashboard) and
  the [guided customization](#guided-dashboard-customization).
- With `-GrafanaAnonymous` it opens without signing in; the installer can make it the home page
  for that screen.
- Shown with a browser in kiosk mode on that monitor (`--kiosk --app=<dashboard URL>&kiosk`),
  started at logon as a normal user task (never SYSTEM), optionally created by the installer.
- Works for screens Windows sees as a normal monitor; vendor LCDs driven only by their own
  software cannot show a browser. Best with `-Local` (Grafana on the same PC) and HWiNFO Pro
  (with Free the display freezes when the session ends).
- A screenshot for the README.

### Linux support

Status: planned for 2.x ([2.0 plan](#phases), phase 8); not researched yet. Linux gaming PCs (regular distros) and immutable ones such as
SteamOS (Steam Deck, Steam Machines, Bazzite) could send to the same InfluxDB and dashboards.

Decided: **first targets are SteamOS, CachyOS and Bazzite** (x86-64). They shape the first Linux packages:

- **CachyOS** is Arch-based, with a writable system: a native pacman package (`.pkg.tar.zst`) and a
  systemd system service.
- **SteamOS** is Arch-based, but its root file system is read-only and updates replace it, so a
  system package would not survive an update: a per-user install (the tarball) in the home folder,
  with a systemd user unit.
- **Bazzite** is Fedora Atomic: an `.rpm` would have to be layered with rpm-ostree (a reboot each time,
  and it slows updates). So it uses the same per-user tarball install as SteamOS. Sensors that need
  root are listed per device in the research spike.
- `.deb` and other `.rpm` targets (Debian, Ubuntu, Fedora Workstation) come after these three.

Decided: **separate builds for Windows and Linux.**

- Each release has its own artifacts: the Windows ZIP, plus a Linux package with its own name,
  checksums and SBOM.
- No Linux code goes into the Windows package, and no Windows code into the Linux one.
- Code that does not depend on the OS can be shared at build time only if it truly has no OS-specific
  code: dashboard generation and the Grafana and InfluxDB API calls, for example. It is copied into
  each package, never branched on the OS at run time.
- **One consolidated release per platform, architecture and package format, with nothing unused.**
  Examples: Windows x64 and arm64; for Linux first an x86-64 pacman package (CachyOS) and an
  x86-64 per-user tarball (SteamOS, Bazzite), later `.deb` and `.rpm`, and arm64 where there is
  demand.
  - Each holds exactly what that target runs: its installer, the scripts it uses, and pinned
    dependencies for its own architecture only.
  - No binaries for other architectures, no files for other package formats, and nothing chosen at
    install time from a set.
  - Today's Windows ZIP is x64 only: `src/dependencies.json` pins `windows-amd64` downloads.
- **Per-target allowlists.** The release build has one for each target. CI fails if a package contains
  a file of another platform, architecture or format, or a file its target does not use.

What likely replaces HWiNFO (to verify per vendor):

- Sensors from the kernel: hwmon in `/sys/class/hwmon` (CPU `k10temp`/`coretemp`, motherboard
  Super I/O chips, NVMe, fans), read by Telegraf's `sensors` input or directly.
- GPUs: `amdgpu` sysfs (clocks, power, temperature, load), NVIDIA through `nvidia-smi` (Telegraf
  already has `nvidia_smi`; `amd_rocm_smi` exists but ROCm is rarely installed on gaming PCs).
- Drive health: `smart` input (needs root and smartmontools).
- PCIe health: AER error counters in `/sys/bus/pci/devices/*/aer_dev_*`, a close match for the
  Windows WHEA panels.
- FPS and frame times: MangoHud logging, the usual PresentMon counterpart on Linux (ships with SteamOS).
- Events: the systemd journal and kernel log (MCE, GPU resets, OOM kills) instead of the
  Windows event log.

Open questions:

- **Hardware discovery:** an equivalent of the hardware profile from hwmon chip names, `lspci`,
  `/sys/class/drm`, DMI (`/sys/class/dmi/id`) and `lsblk`, without root where possible. The
  same `wtf_*` measurement names, or a mapping layer, so the dashboard generator can be reused.
- **Install on immutable systems:** SteamOS has a read-only root file system, and changes there
  are lost on updates. Telegraf (a static binary) in the user's home with a systemd user unit, or
  a container (Podman/Distrobox) on Bazzite and similar. Some sensors may need root.
- **Installer:** its own, in the Linux package only (a shell script, or PowerShell 7 if that is
  what Linux users have; not a shared installer that branches on the OS).
- Which panels have no Linux source (Windows counters, WHEA) and which only exist there.

First step: a research spike on SteamOS, CachyOS and Bazzite, listing which readings are
available without root and how they map to the current dashboard.

### VictoriaMetrics as an optional local backend

**Gate: measure first** (R2-13). The `-Local` stack's real CPU, RAM and disk use (InfluxDB 1.x
about 100-150 MB RAM, Grafana about 300 MB) is measured on a real PC before anything changes. A
second database only pays off if InfluxDB turns out to be a significant part of the overhead.

Why VictoriaMetrics: a single binary with Windows builds, low RAM, very compact storage, and it
accepts InfluxDB line protocol on `/write`, so Telegraf and the whole collector side stay as they
are. The cost is the read side: everything that queries uses InfluxQL today (dashboard
generator, alert rules, incident reports, benchmark summaries, coverage), and VictoriaMetrics
answers MetricsQL (PromQL-like). Each needs a second, tested variant.

If it goes ahead: `-LocalBackend VictoriaMetrics` as an option, InfluxDB stays the default (it
is what Home Assistant users run, and remote installs keep supporting InfluxDB 1.x/2.x/3.x).
InfluxDB 1.x open source is in maintenance mode, so this also hedges against its end of life.
Considered and not pursued: Prometheus (pull model, heavier), SQLite (poor fit for about 400
readings per second, community Grafana plugin), InfluxDB 3 Core, TimescaleDB and QuestDB (heavier).

### System tray app

Phase 1 is released (1.4.0 onwards: health, links, update notices, pause, Settings, benchmarks; [tray](tray.md)). The design and the decisions behind it are in [tray-design](tray-design.md); the original proposal is in [roadmap history](roadmap-history.md#system-tray-app-planned). Phase 2 is item 9 of [Next up](#next-up). 2.0.0 moved the tray into the compiled app (decided 2026-12-14), with the same behaviour and the same security model; the design's PowerShell-first choice was for the first version.
