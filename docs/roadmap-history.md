# Roadmap history

The roadmap as it was kept until 2026-12-10, unchanged: the detailed notes of finished work, the review status tables and the decisions behind them. The current plan is in [roadmap](roadmap.md).

The working plan for wintelefluxana: what is next, what is done, and ideas for later. Work from
**Next up** top to bottom; when something lands, update its row below and move it out of Next up.
New ideas go to [Future ideas](#future-ideas) with a one-line reason.

It started from the production-readiness review of 2026-12-07 (sections 1-18 of the status tables
below follow that review's numbering). A second review on 2026-12-08 (through commit `00d115a`)
set the current priority: **stabilise before adding features**. Its findings are tracked in
[Second review](#second-review-2026-12-08) with IDs like `R2-2.1`; **Next up** follows its
execution order (P0 first; P4 must not delay P0-P2).

Legend: **done** (implemented and tested; the note says whether with synthetic data, integration
tests or physical hardware), **partial** (implemented, not fully validated, or reduced scope; see
the note), **todo**, **blocked** (needs something not available, see the note).

Last updated: 2026-12-08

## Next up

Reconciled 2026-12-08 with the third review. P0 (release readiness) is done:

- **Releases:** v1.0.0 to v1.2.0 were published from merged PRs. Each carries the CI-tested package, checksums and an SBOM, and the quick-start test (manual steps and the one-line `get.ps1`) ran against every real release.
- **First real `-Local` install:** it found two bugs and a security gap, all fixed:
  - the crash on a new InfluxDB;
  - the coverage panel on Grafana 13;
  - writes through Grafana's datasource. InfluxDB now requires authentication, and Grafana's account is read-only.
- **Real PC, 2026-12-08:**
  - **reboot:** the collector, InfluxDB and Grafana started by themselves, and HWiNFO's own logon task started HWiNFO, with readings back about 1.5 min after boot;
  - **overhead measured:** see [performance](performance.md).

Now (in order):

**1.3.0 published 2026-12-09** (e1a8719), through the fast path: about 1.5 minutes after the PR #10
merge, from PR #10's CI run, which had tested the identical tree; the rebuilt ZIP matched the tested
one byte for byte; attestations verified with `gh attestation verify`. (The `master` run for the
1.3.0 merge itself, cfc393c, had missed the download cache and timed out, so 1.3.0 shipped with PR #10.)

1. ~~Keep HWiNFO running when its window is closed~~ **done (1.3.0):** the installer offers HWiNFO's "Minimize Sensors instead of closing" (`MinimalizeSensorsClose=1`, seen written by HWiNFO 8.60), or gives a tip when HWiNFO already runs; the not-running message says collection stopped.
2. ~~Network row~~ **done (1.3.0):** throughput per physical adapter, peak, errors/discards, link speed (new `Current Bandwidth` counter: Telegraf's `net` input reports `speed=-1` on Windows). Checked against a real PC's data and loaded into its Grafana.
3. **Third review, correctness:**
   - ~~**HWiNFO INI write**~~ **done (1.3.0):** refuses junctions/links in the path and hard-linked files, writes a new file and swaps it in atomically (`File.Replace`), keeps encoding (BOM or ANSI), line endings and the final newline; the backup and the new file get the INI's own access rules. Unit-tested.
   - ~~**Coverage panel**~~ **done (1.3.0):** the per-minute bucket average read 80.6% for a fully covered "last 5 minutes" on the real PC (partial first and last buckets). Now samples x interval / the selected range (`${__from}`/`${__to}`, which Grafana 13 fills in, unlike `$__range_s`); integration test on InfluxDB 1.x/2.x/3.x with mid-minute edges, a gap and the whole range, and through Grafana.
   - ~~**`-Local` rollback**~~ **done (1.3.0):** existing tasks get their previous definition and state back (disabled stays disabled, stopped stays stopped); the firewall rule is never changed for an existing install and the auth mode lives in the restored config files. Local-stack test rolls back a real upgrade.
4. ~~Upgrade backups~~ **done (1.3.0):** the last 3 are kept, the program files (~350 MB) only in the newest (`Invoke-BackupPrune`, unit-tested).
5. ~~Legacy migration on a real PC~~ **dropped (2026-12-08):** the second PC will be uninstalled and installed fresh instead. `-MigrateLegacy` stays as it is: its plan was checked with `-WhatIf`, but no real migration has run and no test covers it.
6. ~~Case display~~ **done (1.3.0):** a second, kiosk dashboard of large live tiles (CPU/GPU temperature, FPS, loads, power) in three shapes, chosen in the installer (`-CaseDisplay`) and checked tile by tile against a real PC during a game. `Register-CaseDisplay.ps1` opens it full screen on a chosen screen at logon; that part is **not** verified (no second screen here).
7. ~~Release provenance (R2-2.5)~~ **done (1.3.0):** GitHub build attestations for every published file.
8. ~~Hardware fixtures (R2-14)~~ **done (1.3.0):** a real Intel Core i9-12900K + RTX 4080 profile, rebuilt from that PC's InfluxDB history, plus synthetic Radeon and laptop profiles, with tests of what each gets. The real Intel data found three bugs, fixed: core thermal throttling is reported per core (the Overview, the CPU throttling timeline and the incident report missed it), and E-core effective clocks and E-core threads were not matched. AMD GPUs now show their throttle reasons.
9. ~~Hygiene~~ **done (1.3.0):** README claims checked against evidence (R2-12.4, [operations](operations.md#what-has-been-verified-and-how)), installer questions documented (R2-12.3), badges (R2-12.2), Dependabot for Actions and the Compose images (now pinned by digest), a PowerShell 7 test job (it found five incompatibilities, fixed), test summaries on the run page, SBOM checks with dependency classes (R2-11.4).

Then (agreed 2026-12-08; order confirmed by the PR #10 review):
1. ~~**PR #10 review fixes**~~ **done:** the malformed `ci.yml` (checked with actionlint 1.7.12); the installation ZIP now depends only on the file tree and version, so identical trees build identical bytes (tested with two commits); one required-job list for releases, every CI job, tested against `ci.yml`; a CI concurrency group per `master` commit (a shared group drops pending runs); exact workflow-path and PR-head checks for the fast path; `get.ps1` hardened ([security](security.md#the-one-line-installer-irm-getps1--iex)).
2. ~~CI download cache~~ **done:** it was keyed on the whole `dependencies.json`, so an unrelated change (the Compose image digests in 1.3.0) missed the cache and the local stack job ran out of time downloading Grafana. Now keyed on the pinned downloads only (name, URL, SHA-256), with the newest cache restored on a miss (every file is SHA-256 checked anyway).
   - ~~**Faster releases**~~ **done, validated end to end:** a merge whose exact file tree its pull request's CI tested is released from that run within minutes, instead of waiting about 30 minutes for CI on `master` to repeat the same tests (`Test-PullRequestRunTrust`; [development](development.md#releases)). Checked on the 1.3.0 merge: the squash commit's tree equals the tree PR #9's checks tested, and a test builds identical ZIPs from two commits with the same tree. First real use: 1.3.0, published from PR #10's run.
3. **[System tray app](#system-tray-app-planned)**: design done ([tray-design](tray-design.md)). **Phase 1 implemented** ([tray](tray.md); `-Tray`): health from an allow-listed Telegraf status file (tested against the real binary), dashboard links, update notices, the elevated Settings launch after an admin-only path check; started as a standard user here, install/upgrade/rollback/removal covered by the CI lifecycle test. Since 1.5.0: pause and resume collection (local: Telegraf, Grafana and InfluxDB; remote: Telegraf; never HWiNFO) through a UAC prompt, optionally kept after a restart, with a "Collection paused" dashboard region; the bar-chart icon with status badges. Next: the phase 2 named-pipe security proof of concept, which would also remove the UAC prompt for pausing. No database actions before the real Windows privilege-boundary tests pass.
4. ~~**R2-6.7**~~ **done, 2026-12-09:** a benchmark session left open across a real full shutdown (Fast Startup bypassed, so Windows really booted again) was marked `interrupted` by `Stop-Benchmark.ps1`, with the restart time in its record, the 10.7-hour gap flagged (telemetry coverage 0.2 %), saved locally and synced to InfluxDB. The tray also started by itself at sign-in after that boot.

Next (added 2026-12-09), in order:
1. ~~**Dashboard legend**~~ **done (1.5.1):** a collapsed **Legend & help** row at the top of the dashboard: what each marker means, a short how-to, links to the guides and the project. A test keeps it in step with the markers. Also fixed: a collapsed row no longer leaves a gap the height of its hidden panels.
2. ~~**Tray Settings**~~ **done (1.6.0):** one **Settings...** item opens the installer at the new **Change the settings of this install** (`-ChangeSettings`): options, tray, case display and, for local installs, history and Grafana access, pre-filled from the install and applied as an upgrade. "Stay paused after a restart" is now an install option there, **on by default** (`-ResumeAfterRestart` turns it off), instead of a tray-only preference.
3. ~~**Benchmarks from the tray**~~ **done (1.6.0):** start (name, game, length, delay, notes) and stop or cancel, through UAC like pause; the session state lives on disk, so a tray restart, a reboot or a crash never loses it, and a session cut short by a restart is shown and can be finished as `interrupted`. Ahead of the Phase 2 broker, recorded as a decision in [tray-design](tray-design.md). CI runs a timed session through the elevated script; it found that `Stop-Benchmark.ps1` failed on any PC lacking one of the summary readings (strict mode on an empty InfluxDB result), now fixed and unit-tested. The form and menu still need a check on the real PC.
4. ~~**Spans on the graphs**~~ **done (1.7.0):** benchmark sessions and the time the PC was off or asleep are shaded regions from start to end.
   - **Benchmark sessions:** `Stop-Benchmark.ps1` (and `-Resync`) writes one `wtf_benchmark_span` point per session. A session cut short by a restart ends at the restart. The old start and end lines stay available, off by default.
   - **Off or asleep:** `Get-DowntimeEvent.ps1`, run by Telegraf every minute, writes one `wtf_downtime` point per span, once:
     - **sleep:** from the sleep and wake times Windows logs (Fast Startup counts as sleep);
     - **shutdown:** from the logged shutdown to the boot;
     - **crash or no log:** from the collector's last run to the boot.
   - Crash events stay instant markers.
   - **Correction (1.7.2):** 1.7.0 said every marker now showed only the PC chosen in **Host** and that the others' markers showed before. That was wrong: the markers' time filter (`$TF`) already included the host. 1.7.0 added the filter a second time, which 1.7.2 removes.
   - **Regions fixed in 1.7.2:** in 1.7.0 every region (benchmark, off or asleep, pause) was drawn as a line on a real Grafana 13. Its InfluxDB plugin names each annotation column `<measurement>.<field>` and matches the end-time and title columns exactly, so a bare `time_end` never matched (found in the plugin's `src/response_parser.ts`). The columns now carry their full name, and an integration step applies the plugin's matching rules to Grafana's own response, the step the 1.7.0 tests skipped. The **Benchmark sessions** table now starts with **Start**, **End** and **Duration** (the start is stored with results from 1.7.2 on).
   - **Tests:** unit tests with simulated sleep, shutdown and crash events; integration on InfluxDB 1, 2 and 3 runs every marker query and checks another PC's markers are left out.
   - **Not yet seen on a real PC:** the first region appears after the next sleep or restart following the upgrade.
5. **Export diagnostics from the tray** (added 2026-12-09): a tray submenu **Export diagnostics** that saves the metrics of a time window as a file to analyse elsewhere or share with other developers and vendors.
   - **Three choices:**
     - **Last 30 minutes.**
     - **Incident time window:** the submenu lists the known incidents (the crash events behind the red dashboard markers: GPU driver faults and timeouts, WHEA errors, app crashes, unexpected shutdowns), newest first. Each drops out of the list after 24 hours, and **Older incident...** opens a picker. Each one exports the window around it, with the same defaults as `Get-IncidentReport.ps1` (`-Before 30 -After 5`).
     - **Custom time range...:** **From** and **To** fields that accept natural-language times, such as "last monday at 10pm", "Dec 4, 10:09 PM", "December 4, 10:11 PDT" and "2 hours ago". The form shows the interpreted local time before exporting.
   - **What is exported:** only the measurements, sensors and readings this install's dashboard uses, derived from the installed hardware profile and generated dashboard queries, not everything HWiNFO emits. The Windows events and markers in the window are included too. The file is a ZIP with one CSV per measurement, a manifest (time range, host, version, the query list, SHA-256 per file) and an optional redaction pass, reusing the incident report's bundle and redaction code.
   - **How it runs:** reading InfluxDB needs the collector's credentials, so this goes through UAC like pause and benchmarks. The tray passes only a validated request (choice, From/To as UTC instants, the incident id). The ZIP goes to the user's Downloads folder, and the tray offers to open the folder. A CLI equivalent (`Export-Diagnostics.ps1 -From -To`) comes first; the tray calls it.
   - **Time parsing (decided 2026-12-09):** start with a small built-in parser for the common forms: absolute dates in any order, "N minutes/hours/days ago", "yesterday/today at", "last <weekday> at", and US time-zone abbreviations. Test it against a fixed list of phrasings, and show the interpreted time before exporting. [Microsoft.Recognizers.Text.DateTime](https://github.com/microsoft/Recognizers-Text) (MIT) is approved as the more robust follow-up. It would come from nuget.org at a pinned version with SHA-256 in `dependencies.json`, its DLLs checked for Microsoft's Authenticode signature, and the size and the netstandard2.0 load under Windows PowerShell 5.1 measured first. Dependabot covers only GitHub Actions and the Compose images today and cannot read `dependencies.json`. So a small NuGet manifest (`packages.config` or a project file) would list the same pins for Dependabot's `nuget` ecosystem, with a test that the two agree.
   - **Limits to state:** the export covers what InfluxDB holds (retention, gaps), and a long range is capped in rows and size, with a warning.
6. **Shipping and updating the dashboard on a remote Grafana** (added 2026-12-09). Today remote mode imports the dashboard only when given `-GrafanaUrl` and a service-account `-GrafanaToken`, overwriting the old copy, and otherwise writes `dashboard.json` and says to import it.
   - **Connect first, then fall back:** before installing, test the URL and the credential: Grafana reachable, the credential accepted, allowed to create and overwrite dashboards (and to read the InfluxDB datasource the dashboard needs). If that fails, or the user prefers, generate the dashboard JSON and show exactly where it is and how to import it. A failed import never fails an otherwise good install.
   - **Credentials:** a service-account token with the Editor role (recommended: it can be revoked and does nothing else), or a named user and password with permission to create dashboards. Neither is stored. The connection test names which permission is missing.
   - **Updates:** the token is not kept, so `-Upgrade` cannot resend the dashboard by itself. The upgrade says when the generated dashboard changed and offers to send it (asking for the credential again), or leaves the new JSON with the same import instructions. The dashboard carries its wintelefluxana version, so a stale remote copy can be spotted.
   - **Done for 1.8.0 (connect first, credentials, updates):** `Grafana.psm1` checks the address (finding the root behind a proxy), the credential, the dashboard permissions (Grafana's permission list, or the org role on older versions) and the datasource, without changing anything. The wizard checks on the spot (try again, or import by hand); with flags a failed check is a warning and the install goes on. `-GrafanaCredential` (a user, https only) next to `-GrafanaToken`. An upgrade without a credential says when the generated dashboard changed. Checked against the Home Assistant Grafana 13.3; CI runs it against a real Grafana (wrong token and Viewer refused before sending).
   - **Grafana behind a proxy:** the Home Assistant Grafana add-on is reached through ingress. Its direct port (off by default) redirects to `/api/hassio_ingress/<token>/`, and Grafana's API lives under that path. **Done (1.7.0):** `Resolve-GrafanaRoot` follows the redirects to Grafana's `/api/health` without signing in. The installer uses the root it finds for the import. **Tray links (1.7.1):** a link built from that root broke the add-on: Grafana refuses a browser session signed in on the direct port ("origin not allowed", every origin, checked), and the cookie, shared across ports, broke the add-on in Home Assistant's sidebar too. Remote installs now link only to an address the user gives (`-DashboardLink`, used as given), otherwise the tray shows a greyed-out "Dashboard: open it in your Grafana". For Home Assistant that is the panel address with the dashboard as Grafana's home dashboard (a deep link through Home Assistant reaches only the dashboard list; the raw ingress address needs a live ingress session, 401 otherwise). Still to do: the connection test itself, which should sign in as a browser does (session cookie and Origin) before recommending any address. Its HTTPS certificate is checked as usual, and its login is separate from Home Assistant's (an auth proxy signs Home Assistant users in).
   - **Tested 2026-12-09 against a Home Assistant Grafana 13.3:** through the add-on's direct port and ingress path, a dedicated org account imported the generated dashboard (new, `overwrite` off), read it back, and queried the PC Metrics datasource. Findings:
     - `import-dashboard.ps1` takes only a token. Add `-Credential` (a user with Editor access), sent as Basic authentication over HTTPS only.
     - Grafana's reply `url` already includes its sub-path. Build the link from the base URL's origin, or show the path as is, rather than adding it to the base URL.
     - Setup notes for dedicated accounts and the add-on port are in [installation](installation.md#accounts-wintelefluxana-uses-on-your-servers) (done).
   - **Upgrade run from another folder:** `install.ps1 -Upgrade` records its own folder as the tray's setup folder. Run from a downloaded copy in a user-writable folder, the tray's path check then refuses every elevated action (safe, but Settings, Pause and benchmarks stop working). The installed `setup` folder also stays at the old version, so **Settings...** would open an installer that lacks `-ChangeSettings`. The fix: keep the installed `setup` folder as the tray's, and refresh it from the verified release (as `get.ps1` does), or refuse with the `get.ps1` command to use instead. Seen on a real install; rerunning the upgrade through `get.ps1` repairs it.
   - **Also:** `install.ps1` failed its preflight when Windows PowerShell was started from PowerShell 7 (it inherits PowerShell 7's module path, so `Get-AuthenticodeSignature` cannot load). The installer should reset `PSModulePath` to Windows PowerShell's own, or say what to do.
   - ~~Moving a local install to the server~~ **done (1.6.1):** an upgrade that names a remote InfluxDB used to leave the local InfluxDB and Grafana running and unrecorded, so uninstall missed them. Now they are removed once the new install works (data kept; the wizard asks, default yes) or kept with `-KeepLocalStack` and still recorded ([installation](installation.md#moving-a-local-install-to-your-server)). Still open: copying the local history to the server as part of the move.
   - ~~Slow downloads~~ **fixed (1.6.2):** Grafana (500 MB) took about 5 minutes to download and unpack while `dl.grafana.com` delivers it in under 3 s. A module's functions do not see the calling script's `$ProgressPreference`, and `get.ps1` starts the installer in a way that left the progress bar on in them. That made Windows PowerShell 5.1's `Invoke-WebRequest` 50 times slower (183 s instead of 3.5 s) and `Expand-Archive` 4 times slower (116 s instead of 27 s). Both modules now turn it off, and tests check every module and the `get.ps1` launch. Also in 1.6.2: an upgrade no longer downloads and reinstalls InfluxDB and Grafana when their pinned version is unchanged. Each program folder carries a stamp with the version and SHA-256 it was installed from; `-Repair` still reinstalls. ZIPs are unpacked with .NET's `ZipFile` after checking that every entry stays inside the target folder (Grafana: 14 s instead of 27 s).

7. **Keep dashboard edits across upgrades** (added 2026-12-09). Today an upgrade silently replaces an edited dashboard. A local install rewrites the provisioned file, and Grafana reloads it within 30 s. A remote import uses `overwrite: true`. Grafana's version history still holds the edits, but nothing says so.
   - **Detect:** record a hash of the dashboard as shipped, in the manifest and in the dashboard's own metadata (with the wintelefluxana version). Before replacing it, read the live dashboard from Grafana, normalized: without `id`, `version`, the time range and the variable selections. A different hash means someone edited it.
   - **Choose:** when it was edited, the upgrade asks:
     - keep the edited dashboard (do not update it);
     - add the new version as a separate dashboard ("... (wintelefluxana 1.7.0)", its own uid), leaving the edited one alone;
     - replace it (the edited one stays restorable from Grafana's version history, and the message says which version).
   - **Default:** `-NonInteractive` and the tray's Settings use "add as a separate dashboard", so nothing is lost silently. Add `-DashboardUpdate Keep|Copy|Replace`. An unedited dashboard is still replaced without asking.
   - **Local installs:** stop reloading the provisioned file over UI edits. Import through Grafana's API with the same check, or provision into a separate folder that is never edited in place.
   - **Done for 1.8.0 (remote):** detection compares the live dashboard with the newest version wintelefluxana saved (its save message, or version 1: Grafana 13 records every first save as "Initial save"), ignoring id, version, time range, refresh and variable selections, instead of a stored hash. `-DashboardUpdate Ask|Keep|Copy|Replace` on `install.ps1` and `import-dashboard.ps1`; the copy has uid `<uid>-new`, replaced by the next copy. **Next:** local installs, which need a Grafana credential kept by the install (also needed for item 9).
   - **Done for 1.8.0 (local):** the local stack keeps a Grafana token of its own (service account `wintelefluxana`, role Admin, admin-only file), made with the admin password when one is at hand (first start, the generated password file, `-GrafanaAdminPassword`). Before an upgrade replaces a provisioned file, `Update-ProvisionedDashboard` compares the dashboard in Grafana with that file (keys sorted: Grafana returns them sorted). Checked on Grafana 13.3.2: a changed file is reloaded over an edit within the provider's interval (the edit stays in the history); an unchanged file leaves it alone. Keep leaves the file; Copy sends `<uid>-new` through the API (deletable in Grafana, unlike a provisioned copy). Installs made before 1.8.0 with a chosen password get the token after one run with `-GrafanaAdminPassword`.
8. ~~**CI logs that need no reading**~~ **done (1.7.0):** a green run now means nothing in its log needs explaining.
   - Every PSScriptAnalyzer finding fails the job. The 5 warnings it had were fixed: two false positives suppressed with the reason, an empty catch, a deliberate `iex` test, and one in the new code.
   - The output of steps that test a failure on purpose is labelled `expected |`.
   - The Grafana wait loop in the Compose job no longer prints its retries.
   - The local stack job checks that its second run kept the programs instead of unpacking them again.
   - Reviewing the logs of the PR #21 and #22 runs found no failure hidden behind a green run.
9. **Case display on a remote Grafana** (added 2026-12-09). The kiosk screen needs a dashboard that opens without signing in. Locally, `-GrafanaAnonymous` does that. On a remote Grafana, two Grafana features could:
   - **Anonymous viewing** (`GF_AUTH_ANONYMOUS_ENABLED=true`, role Viewer; for the Home Assistant add-on under `env_vars`): every dashboard of that organization, read-only, for anyone who can reach Grafana. With no session cookie, the origin check that breaks signed-in sessions on the add-on's direct port should not apply; verify before documenting it as working.
   - **Public (shared) dashboards:** a secret link to one dashboard, no account. They do not support dashboard variables, and the case display uses Host and GPU, so this needs a case display generated for this PC with those fixed.
   - Then `Register-CaseDisplay.ps1` takes the address as given (like the tray's link) and the docs state the trade-off: anonymous viewing exposes all telemetry (process names, event messages, hardware) to the network.
   - **Tested 2026-12-09 on the Home Assistant Grafana 13.3:** public dashboards are on by default there. A case display with this PC's host, GPU and datasource written in (no variables left) was shared through the API with the wintelefluxana account (Editor-level, org Admin). Opened through the add-on's port 3000 with no session or cookie, with a browser's Origin header: the page loaded, and 6 of 7 panels returned data (FPS was empty only because no game was running). A browser that already holds a Grafana session cookie for that host still gets "origin not allowed"; a dedicated kiosk browser never signs in.
   - **Plan (1.8.0):** public links by default, remote and local (`ConvertTo-FixedDashboard`, `Set-GrafanaPublicDashboard` in `Grafana.psm1`), created with the credential the install already has; `Register-CaseDisplay.ps1` gets the link from the install; locally this replaces opening all of Grafana to anonymous viewers for the kiosk. Anonymous viewing documented as the fallback in a "Kiosk mode setup" section, for a Grafana with public dashboards turned off.
   - **Done for 1.8.0:** `Publish-KioskDashboard` saves the case display fixed to this PC (uid `wintelefluxana-kiosk-<pc>`, one per PC on a shared Grafana) and shares it; the link is recorded (kept by upgrades without a credential) and given to the tray and `Register-CaseDisplay.ps1` (`-Url` for any address). Local: through the install's token. Remote: through the checked connection, which must be an org Admin: checked on Grafana 13.3.2 that an Editor may not create public links (`dashboards.public:write`), so the connection check reports `CanShare` and the installer says why there is no link. `-NoKioskLink` opts out. Docs: "Kiosk mode setup" in the dashboard guide, with anonymous viewing as the fallback.
10. **A Canvas view of the PC** (added 2026-12-09): Grafana's Canvas panel (built in since Grafana 10, so nothing to install; the Home Assistant add-on's 13.3 and the local install have it) as an optional view, or a replacement for the overview and case display.
    - **Goal:** the PC laid out spatially (CPU, GPU, memory, drives, fans, the WireView connector) with live values, colour thresholds and links into the detailed panels. Optional at first (`-Canvas`), so the current dashboard stays as it is.
    - **Work:** Canvas elements are positioned (x/y, size, data bindings, connections), not grid panels, so the generator needs a layout model per hardware profile (one or two GPUs, any number of drives and fans). The Host and GPU variables must keep working, and integration has to prove every element's query returns data, as it does for panels.
    - **Check first:** small screens and kiosk mode (the case display's use); whether the Canvas JSON stays stable across Grafana 10-13; performance with many live elements; text alternatives, which positioned elements lack.
    - **First step:** a hand-built prototype in a real Grafana for one hardware profile, to judge whether it is worth the rebuild before any generator work.
11. **Choose what the uninstaller removes** (added 2026-12-09). Today `uninstall.ps1` removes everything the manifest records (the collector, the tray, the local InfluxDB and Grafana programs; their data only with `-RemoveData`) with no choice per component, and it never removes HWiNFO.
    - **Goal:** a list of the components this install added (the collector, the tray, frame capture, the local InfluxDB, the local Grafana, their data, HWiNFO if the installer installed it through WinGet), each one kept or removed; flags for the same without a console.
    - **Only what we installed:** a component that was on the PC before (HWiNFO, PresentMon, an InfluxDB or Grafana) is never offered and never removed. The installer has to record which components it added, and whether a component was there before (HWiNFO's install is not recorded today).
12. **A local install on a PC that already runs InfluxDB or Grafana** (added 2026-12-09). Today `-Local` always installs its own pinned copies in its own folders. An existing InfluxDB or Grafana is noticed only when it holds port 8086, 8088 or 3000: the install then stops and asks for other ports. One on other ports, or not running, is not noticed, so the PC ends up with two.
    - **Goal:** before installing, find an InfluxDB or Grafana already on this PC (services, scheduled tasks, listening ports, WinGet and common install folders) and offer to use it instead: the collector then writes to it as a remote install does (on 127.0.0.1), and the dashboard is sent to that Grafana through the checked connection. Installing alongside on other ports stays possible.
    - **Then:** item 11 never offers to remove it.
13. **2.0: no HWiNFO64 prerequisite.** See [2.0 plan](#20-plan) below.

**Done for 1.8.0 (added 2026-12-09): accounts and an organization just for wintelefluxana.** The installation guide strongly recommends them, with the steps for a Grafana organization of its own (its datasource, a service account that is Admin there only, so the kiosk link's Admin role never covers anyone else's dashboards). The wizard says so where it asks for the InfluxDB and Grafana accounts; the connection check reports the organization, and the installer and wizard recommend one of its own when the dashboards would go to Grafana's first organization. The guide also lists what wintelefluxana changes in Grafana (its dashboards and the kiosk link, never users, datasources, organization settings or home dashboards). Checked on Grafana 13.3.2: a service account made in a second organization reports it, may share, and the check passes.

**Done for 1.8.0 (added 2026-12-09): exact benchmark FPS from the installer.** The benchmark table's exact columns were always empty: they need a PresentMon capture of every frame, which only `Start-Benchmark.ps1 -PresentMonPath` made, with a PresentMon the user had to download, and never from the tray. Now `-FrameCapture` (a wizard option, off by default) sets up Intel's PresentMon console app: a copy already on the PC (WinGet, PATH; Intel-signed) is used, else the pinned 2.6.1 is downloaded (SHA-256 and signature verified); either way copied into an admin-only folder. Every benchmark then captures, from the tray too, with or without a game name. The dashboard's exact columns are generated only with it. Also: the table's dates in one format, column widths that fit, sampled columns first. Checked: a real 8 s capture with 2.6.1 on this PC (the game found among launcher, dwm and Discord frames); the lifecycle test installs, captures, keeps, removes and uninstalls it on the CI runner.
Hardened after review (2026-12-09): the elevated benchmark never runs a program or reads a capture named in the user-writable session file (each session copies PresentMon into its own admin-only capture folder, found from the validated session id; links in the session folder are refused); one application for the exact and the sampled values, the busiest stream only, with notes for ambiguous attribution and incomplete captures; the CSV read as a stream (about 3 s per million rows), a capture time limit and a free-space check; setting up or removing it is part of the install transaction (rolled back with it, recovered after a killed run); the manifest records version, SHA-256 and source, and upgrades replace the copy only when its source changed; an unsupported version is refused; the choice is recorded (off stays off); the dashboard's exact columns follow what was really installed and stay once it was. The lifecycle test now measures real frames of a test window without a game name, plants a tampered session file and a junction, fails upgrades that turn it on and off, and keeps it off with PresentMon on PATH.
Second review (2026-12-09): the capture folder and every folder above it must be admin-only (fails closed); Stop trusts the capture's own record in that folder (process id, start time, game), not the session file (whose link checks cannot rule out a change between check and read: documented); recovering a killed install decides from the committed manifest's SHA-256, not from which folders exist (unit tests of each interrupted state); comparisons name each session's application and warn first about different applications, ambiguous attribution and incomplete captures; capture coverage counts the time of every excluded frame; both FPS stats choose by the same count, so they name the same game; the table's time played is labelled an estimate.
Later (follow-up from the second review): **a hard storage budget for captures**: today a capture is bounded by its time limit and a free-space check at the start, not by the bytes written; a watcher that ends PresentMon when the CSV passes a size budget or free space drops below a floor (and notes it), plus a budget for the 10 kept capture folders.

**Done for 1.8.0 (added 2026-12-09): one game per FPS stat.** With several games in the range, the overview's Game FPS and 1% low stats showed one small value per game (and any other app HWiNFO's PresentMon sensor saw). Each now shows one value, for the game played longest in the range, named under it; a new **Games in this range** table lists every game, longest first, with time played, average FPS and 1% low. Checked in Grafana 13.3.2 with three games over three hours (plus excluded desktop apps).
Later: **keep the pinned downloads current**: Dependabot reads only the Actions and Compose files, not `src/dependencies.json` (Telegraf, InfluxDB, Grafana, the HWiNFO plugin, Gitleaks); a weekly workflow that compares each pin with its latest upstream release and opens an issue or PR (hash verified, CI decides) would close that gap. Also later: alert rules set up by the installer (`-GrafanaAlerts` for `-Local`: the rules file in Grafana's provisioning folder, an optional contact point such as a Home Assistant webhook, "HWiNFO data stopped" left out with HWiNFO Free; the rules exist today in `scripts\New-GrafanaAlerts.ps1` but are never installed); `Test-AdminOnlyAcl` and `Find-ServiceTrustProblem` count read-only entries as write access (their mask includes `Modify`, which contains the read bits: stricter than needed, not unsafe; `get.ps1` uses the exact write bits); R2-10 multi-host consistency; R2-11.3 screenshot packaging and a case display screenshot; a test of uninstalling next to another Telegraf service; P4: comparison dashboard, minidump metadata, more alerts, the R2-16 rebrand review.

### System tray app (planned)

A small menu in the notification area as a frontend to what the scripts already do. Decided:

- **PowerShell first** (a WinForms tray icon), no compiled binary. Authenticode signing of the
  PowerShell scripts and modules stays on the roadmap on its own merits, whether or not an .exe
  comes later; not a phase 1 blocker. SignPath Foundation needs proof of wide adoption the project
  does not have yet; Microsoft's Trusted Signing (about $10/month) is the likely route.
- **Optional in the installer** (a wizard question and a switch, off by default for
  `-NonInteractive`), removed by the uninstaller like everything else.
- **Runs as the signed-in user, never elevated**, and never sees a credential (see the design).

Proposed menu, and how to do the same without the tray (the docs must say this):

| Tray item | Without the tray |
|---|---|
| Collector / HWiNFO / InfluxDB health | `scripts\Get-HwinfoStatus.ps1`; the dashboard's Pipeline status row |
| Open dashboard, open case display (local or remote Grafana) | the URLs `install.ps1` prints at the end |
| Start / stop benchmark | `scripts\Start-Benchmark.ps1`, `scripts\Stop-Benchmark.ps1` |
| Investigate recent incident | `scripts\Get-IncidentReport.ps1` |
| Add annotation | `scripts\Add-Annotation.ps1` |
| Pause collection | stop the collector service (`Stop-Service`, elevated) |
| Settings | run `install.ps1` again (the wizard, or `-Upgrade` with changed options) |
| Check for updates | compare with the latest release; update with the one-line installer or `install.ps1 -Upgrade` (never silently: upgrades run elevated) |
| Exit | |

The benchmark, annotation and incident scripts need the InfluxDB credentials: as parameters, or
from the install manifest when run elevated.

**Design: [tray-design](tray-design.md)** (after an external security review, 2026-12-08). The tray and a privileged broker are separate, optional parts; phase 1 is the tray alone (health from a Telegraf status file, links, update check), with no privileged process. Database actions later go through a privileged broker on an authenticated, local-only named pipe for an explicit operator group; that broker is gated on a real-Windows security proof of concept (server authentication without debug privilege, explicit pipe rights, fail-closed impersonation) before any database operation. The first proposal's request inbox and user-startable SYSTEM task are dropped.
HWiNFO prerequisites: **implemented** (H-1 to H-10). Real PC, 2026-12-08:
- **Install and start:** WinGet install on a PC without HWiNFO, the INI changes and the start were verified (fresh readings).
- **Fixed:** right after installing, HWiNFO (started by its own installer) has no INI yet. That was reported as "could not be read" instead of "Shared Memory Support off".
- **Auto Start (1.1.2):** HWiNFO registers its own logon task when started with Auto Start on. The installer and `Get-HwinfoStatus.ps1` check that task: it is enabled, starts the installed HWiNFO, runs as the right user and has no Task Scheduler time limit.
- **Reboot:** verified across a real reboot ([HWiNFO prerequisites](#hwinfo-prerequisites-2026-12-08)).

Added 2026-12-08:

- **Network row on the dashboard** (next feature release). The data is already collected (`win_net`:
  bytes, packets, errors and discards per adapter) but nothing shows it. Proposed: throughput per
  adapter (virtual adapters such as Hyper-V/VPN/loopback hidden by default), errors and discards,
  and optionally latency and packet loss to the gateway and one internet host (Telegraf `ping`
  input, opt-in) so "was it lag or the PC?" can be answered next to FPS and frame times.
## 2.0 plan

Re-planned 2026-12-09. The goal of 2.0: **monitoring with no manual steps on the PC** (only the parts of a
remote InfluxDB or Grafana that this project cannot control stay manual). HWiNFO64 is today the one
prerequisite wintelefluxana cannot install or license for the user: a separate install, and HWiNFO Pro for
unattended use beyond the free version's 12-hour shared-memory limit. 2.0 replaces it as the default sensor
source. A major version because the measurements, the hardware profile and every dashboard query change.

**Kept as they are:** Telegraf as the collector framework (its buffering, outage handling, inputs and
outputs), InfluxDB as the history and Grafana for dashboards and alerts. They are why the data survives
outages and can be read from anywhere; 2.0 changes where sensor readings come from, not that pipeline.

**Scope (decided 2026-12-09):** wintelefluxana captures and keeps the PC's telemetry and events as history,
for observability that leads to successful troubleshooting. Every 2.0 item is judged by that. Not planned:
in-game overlays, desktop widgets, per-app internet tracking or other live-only views (an overlay maybe much
later, as its own decision).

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
- **What only HWiNFO gives today**, to check against LHM on real hardware: its PresentMon sensor (sampled FPS;
  frame capture, done for 1.8.0, can replace it), WHEA error counts as sensors (the event log already gives
  them), DIMM temperatures, and board-specific sensors.

### Phases

1. **Prototype and decision** (no release). On this PC and the test fixtures' hardware: load the LHM library
   (with and without PawnIO), dump every sensor, and compare it reading by reading with HWiNFO: names, units,
   update rate, values under load. Measure the collector's CPU and memory against today's Telegraf + HWiNFO
   plugin ([performance](performance.md)). Decide: LHM as the default with HWiNFO kept as an option (expected),
   or LHM alone.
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
   - benchmark sessions and their comparisons keep working across the change: results record which source
     measured them, and a comparison across sources says so;
   - tests: the same synthetic history queried through the 1.x and 2.0 dashboards gives the same values.
3. **Collector.** Options, decided in phase 1: (a) a small collector of our own that hosts the LHM library and
   writes line protocol, run by Telegraf as an `execd` input (as the HWiNFO plugin is today) or on its own;
   (b) LHM's `/metrics` endpoint read by Telegraf's Prometheus input (needs LHM's application running, so
   less self-contained). Either way: pinned, SHA-256 verified, admin-only folder, run as SYSTEM, and the same
   install transaction and rollback. A collector of our own is a compiled program: building and signing it
   in CI is part of this phase (today the project ships no compiled code of its own).
4. **Driver, with consent.** The installer offers PawnIO through WinGet (like HWiNFO today: off unless agreed,
   or `-InstallPawnIO`), explains what it is and what is missing without it, verifies the signature, and
   records that it installed it. Never bundled. The tray's health shows which readings are missing and why.
5. **Installer and wizard.** HWiNFO stops being required: the preflight, the HWiNFO setup step and its docs
   become the optional path. The wizard asks for the sensor source only when both are possible.
6. **Uninstall choices** (roadmap item 11 first): every component wintelefluxana installed, PawnIO included,
   can be kept or removed; what was there before is never offered.
7. **Docs, notices, tests.** A `THIRD-PARTY-NOTICES` file in the release (LHM MPL-2.0, PawnIO modules LGPL-2.1,
   PresentMon MIT, Telegraf MIT, the hwinfo plugin MIT) next to the SBOM; installation and security guides;
   fixtures from LHM dumps of several machines; integration and lifecycle tests with the new collector.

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
- **Updates that apply themselves (opt-in):** the tray already sees a new release; downloading it, verifying
  it (SHA-256, the release's checksums) and upgrading at the next sign-in or on request.
- **Registered with Windows Apps:** an entry in **Settings > Apps** that runs the uninstaller, so people find
  it where they look first.
- **Footprint figures in the README:** CPU, memory and disk use per day of history, measured as in
  [performance](performance.md), stated up front.
- **Running without admin rights** (read-only, for a standard account): investigate what can be collected
  without elevation; today the service needs it to install.
## Future ideas

| Idea | Why |
|---|---|
| Run Telegraf as a virtual service account instead of LocalSystem | Least privilege; needs testing that HWiNFO shared memory and counters stay readable. |
| Verify the WireView panels with a real device | Reading names are from documentation, not observed. |
| Test on AMD and Intel GPUs and an Intel CPU | Patterns follow HWiNFO naming, never seen live. |
| Locale-independent Windows counters (`UseWildcardsExpansion`/counter IDs) | Non-English Windows shows empty Windows-counter panels. |
| Detect hardware/HWiNFO changes automatically and offer `-Upgrade` | Profiles go stale after a GPU swap or HWiNFO update. |
| Sign the release ZIP / scripts (Authenticode) | Lets users verify origin, not only integrity. |
| winget / Scoop package | Easier installs and updates. |
| PowerShell 7 test leg in CI | Scripts mostly work on 7; not tested there. |
| Flux / SQL variants of the dashboard | InfluxQL works everywhere today, but 3.x is SQL-first. |
| Home Assistant sensors/alerts from the same data | Many users already run HA next to InfluxDB. |
| Synthetic demo dataset for screenshots and docs | Screenshots without exposing a real PC's data. |
| Guided dashboard customization ([details](#guided-dashboard-customization)) | Choose what is shown, which discovered hardware is used and where panels go, without editing JSON. |
| Graphical installer (MSI) and tray app ([details](#graphical-installer-and-tray-app)) | A normal Windows install and a place to change settings later; silent installs with flags stay. |
| Case display / kiosk dashboard ([details](#case-display-dashboard)) | A separate small-screen dashboard next to the full one, for a monitor inside the PC case, a wall tablet or a kiosk; a natural use for HWiNFO Pro, `-Local` and `-GrafanaAnonymous`. |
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

- **Installer:** an MSI (WiX Toolset) or an MSIX/winget package wrapping the same scripts. The
  PowerShell installer stays the engine, so silent installs keep working
  (`msiexec /i wintelefluxana.msi /qn INFLUXURL=... ` mapping to the same flags, and
  `install.ps1 -NonInteractive ...` as today). Needs code signing (see "Sign the release ZIP") or
  SmartScreen warnings make it worse than the ZIP.
- **Tray app:** a small per-user app (no admin while running; asks for elevation only to apply
  changes): status (HWiNFO healthy / collector running / data arriving, from
  `Get-HwinfoStatus` and the coverage queries), open dashboard, start/stop a benchmark session,
  write an annotation, run an incident report for "just now", change settings and the
  dashboard (the guided customization above), upgrade.
- Technology to decide: .NET (WinForms/WPF, small, Windows-only) vs. a cross-platform shell
  that could also serve the [Linux](#linux-support) idea. Must not add background CPU load on a
  gaming PC (poll rarely, nothing while a game runs fullscreen).

### Case display dashboard

Small monitors inside PC cases (8.8" bar screens, 5" panels), wall tablets and kiosk screens can
show an always-on view of the PC. Proposed (2026-12-08):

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

Status: idea, not researched. Linux gaming PCs (regular distros) and immutable ones such as
SteamOS (Steam Deck, Steam Machines, Bazzite) could send to the same InfluxDB and dashboards.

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
- **Installer:** a shell script or a cross-platform PowerShell 7 script.
- Which panels have no Linux source (Windows counters, WHEA) and which only exist there.

First step: a research spike on a SteamOS device and one regular distro, listing which readings
are available without root and how they map to the current dashboard.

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

## Review of the diagnostics export (2026-12-11)

An independent review of the 1.11.0 pull request, before it was released. Confirmed = seen in the
code or reproduced; hypothesis = possible, not reproduced.

| # | Finding | Status | What was done |
|---|---|---|---|
| 1 | Privileged writes into the user's profile (ZIP, outcome file), recursive deletes there | Confirmed (design); no escalation reproduced | The export works only in `%ProgramData%\wintelefluxana\diagnostics` (admin-only, checked like the capture folders, links refused, interrupted work deleted by the next export, one export at a time). The elevated side writes nothing in the profile: the tray's account gets read access to its own ZIP and outcome, and the tray copies the ZIP itself, checked by SHA-256, under a name not taken yet. |
| 2 | Redaction by patterns is not a privacy model | Confirmed | An export schema (version 1) with an allowlist of tags and text fields per measurement; privacy modes Shareable (default) and Full, recorded in the manifest; no free text (event messages, notes, titles, benchmark names) in a shareable export; documented in [tray](tray.md#what-a-shareable-export-holds-and-what-it-does-not). Never uploaded. |
| 3 | Raw downloads and partial ZIPs could be left behind | Confirmed | Raw files stay in the protected work folder and are deleted after each measurement and in `finally`; leftovers are deleted at the next export; the ZIP is written under a temporary name, checked, then renamed into `exports\`. Free disk is checked before and during. |
| 4 | Line regexes over CSV: quoting, multiline values, IPv4 regex corrupting versions, formulas | Confirmed | A streaming RFC 4180 parser and writer (`DiagnosticsCsv.cs`): columns by name, tags from the aggregated `tags` column, times normalized to UTC, malformed rows and times refused, formulas disarmed (numbers kept), values replaced only when equal to a known identifier. Row counts and hashes describe the final files. |
| 5 | Resource limits; `LIMIT` with `GROUP BY` is per series; silent fallback to raw | Confirmed | Rows, series (`SLIMIT`), bytes per query and in all, query timeout, overall deadline, free disk; no fallback; truncation recorded per measurement with the last time it reaches. |
| 6 | One redaction policy for every file and name; final check independent of the redaction | Confirmed | `Test-DiagnosticsArchive` reads the finished ZIP (names and contents) for this PC's actual identifiers and the install's credentials (values, not patterns) and generic formats; any hit fails the export. Failures are recorded as a category, never the error text. |
| 7 | Host scope, empty vs failed, HTTP 200 errors, versioned schema | Confirmed in part (host was already restricted) | Every query names `host` and the window; status ok, empty, truncated, failed, absent; JSON errors, CSV error columns and answers without a time column are refused; resolution per measurement; the dashboard no longer decides what is exported. |
| 8 | Duplicate `Find-UnredactedText`; analyzer failure | Confirmed | Removed; the parameters were already removed. |
| 9a | The 1.10.5 home dashboard change | Documented | [Installation](installation.md): only an organization home that is still the replaced shared dashboard is changed, and only with the token's Admin role. |
| 9b | Preferences kept by the PATCH/PUT fallback | Confirmed safe | Covered by the Grafana tests (theme and timezone kept). |
| 9c | Grafana token readable by users | Not reproduced | `grafana-token.json` is SYSTEM and Administrators only; tokens are now also checked for in every export. |
| 9d | Private files in the Users-readable `setup\output` | Confirmed for incident reports | Reports of an install now go to the admin-only `%ProgramData%\wintelefluxana\incidents`; existing ones are moved there on upgrade and rescan. `telegraf.conf` there names the InfluxDB address and user name, no password: in Later. |
| 9e | Per-PC UID collisions | Hypothesis | In Later. |
| 9f | Setup folder recovery after an interrupted upgrade | Hypothesis | In Later. |

## Second review (2026-12-08)

Status of each finding. "Verified" notes say whether the finding was confirmed in the code first.

| ID | Finding | Priority | Status | Notes |
|---|---|---|---|---|
| R2-1 | Lifecycle CI job failing | P0 | done (green on every PR and master run since 2026-12-08) | Run 1: no password for an auth-requiring installer (fixed `00d115a`). Run 2 found a real bug: on the runner, objects made by an elevated admin are owned by the *user*, so `Program Files\wintelefluxana` inherited a `CREATOR OWNER` full-control entry for that user and the install dir check (correctly) refused it. Fix: install folders and every missing parent are created admin-only and owned by Administrators; the check now also checks the owner; an older install's folder recorded in the manifest is repaired. Unit-tested (synthetic, non-elevated locally; nested case runs elevated in CI). Run 3 then reached service creation and found another: Windows PowerShell 5.1 does not escape quotes inside native arguments, so `sc create binPath= "\"...telegraf.exe\" --config ..."` was split apart. `Invoke-Native` now builds the command line itself (`ConvertTo-WindowsArgument`, round-trip-tested against `CommandLineToArgvW`). Also fixed: the integration fixture went stale (>3 min) before the 3.x queries on a slow runner; it is now regenerated per server. Awaiting a green run |
| R2-2.1 | Release concurrency may drop queued runs | P0 | done | Docs checked 2026-12-08: default queue holds 1 pending run and replaces it; `queue: max` holds 100 (FIFO). Release uses `queue: max`; CI cancels an older run when a newer commit arrives (2026-12-08, on request: fewer stale runs; the newest commit, containing the older ones, is released) and skips docs-only pushes; manual `workflow_dispatch -f ci_run_id=` reconciles anything missed. Real release v2026.12.08.10 (2026-12-08) of c286f02:  three release runs queued behind each other and each ran (none dropped) |
| R2-2.2 | Out-of-order CI completion could mark an older commit latest | P0 | done (v1.0.0 to v1.2.0 published in order, latest set by ancestry) | "latest" set explicitly by git ancestry (`Test-ShouldBeLatest`); scenario tests (out of order, drafts, same-day versions) pass on synthetic history. Real release v2026.12.08.10 (2026-12-08) of c286f02:  set as latest explicitly (the only release so far, so the out-of-order case is still only tested on synthetic history) |
| R2-2.3 | Release publication not idempotent; tag-count versions can be reused | P0 | done | Version = semver from the `VERSION` file, bumped in the PR (since 2026-12-08; replaced commit date + CI run number); a merge without a bump releases nothing; same version and bytes on retry; deterministic build verified byte-identical; draft -> upload -> download-and-hash -> publish; resume/repair/complete/conflict decisions unit-tested; recovery documented in [development](development.md#recovering-a-failed-release). Real release v2026.12.08.10 (2026-12-08) of c286f02:  the CI hash matched the rebuild; the first attempt left a draft (R2-F5), and re-running it took the resume path and published it |
| R2-2.4 | Stable `wintelefluxana.zip` asset name | P0 | done | Built with identical bytes and its own `.sha256`; README links `releases/latest/download/wintelefluxana.zip`. Real release v2026.12.08.10 (2026-12-08) of c286f02:  `wintelefluxana.zip` (254176 bytes, same as the versioned ZIP) and `.sha256` published; the README quick-start step passed against releases/latest |
| R2-2.5 | Release payload is a rebuild, not the CI-validated artifact | P3 | done | the rebuilt ZIP must equal the CI-tested one by hash, or nothing is published; 1.3.0: `actions/attest-build-provenance` (pinned) attests the ZIPs, `get.ps1` and the SBOM; `gh attestation verify` in the release notes and [security](security.md#checking-where-a-release-came-from) |
| R2-2.6 | `workflow_run` trust checks | P0 | done | Job `if` checks event, branch, head repository and conclusion before checkout; `Publish-Release.ps1` re-checks repo, head repo, event, branch, SHA, workflow file and every required job via the API (unit-tested); inputs passed through env, checkout without persisted credentials; ran for real on the workflow_run trigger |
| R2-3.1 | Local stack installed outside the Telegraf transaction | P1 | done | `LocalStack.psm1`: Install-LocalStack.ps1 records what existed and keeps replaced program folders/configs aside instead of deleting them; install.ps1 completes them at commit or undoes the stack on any failure (restore, remove what was new, restart old tasks; data kept). Unit tests on real folders (synthetic, no tasks). End to end since 1.0.1: `tests/Invoke-LocalStackTest.ps1` (CI job "Local stack") really starts InfluxDB and Grafana, checks them and rolls back. The first real-PC run (2026-12-08, v1.0.0) found two bugs no mocked test could: a fresh InfluxDB has no databases (internal monitoring off) and `SHOW DATABASES` crashed the install; and rollback could not delete Grafana while its plugin process still held its exe. Both fixed with regression tests |
| R2-3.2 | Manifest written after commit | P1 | partial | Manifest now written inside the transaction (previous kept as `.previous`; restored on rollback only if this run wrote it). A journal (`install-transaction.json`) is written before anything changes and removed on commit or clean rollback; the next run warns about a leftover one. Legacy cleanup, backup pruning and dashboard provisioning after commit only warn. Lifecycle test checks manifest unchanged and no journal after a failed upgrade (CI). Failure injection at each point: todo |
| R2-3.3 | Rollback does not restore service account, description, recovery actions, profile | P1 | partial | Previous service captured fully (binary, start mode, delayed start, account, description, recovery actions decoded from the registry; decoder unit-tested against real services' values) and restored with `sc`, then re-read: any remaining difference makes the rollback report incomplete (exit 5). A service under a custom account is refused before any change. Hardware profile backed up; files the failed run added are removed. Lifecycle test sets a distinctive description and recovery actions and checks they come back (CI) |
| R2-3.4 | `Write-RestrictedFile` deletes before writing (not atomic) | P1 | done | `Write-AtomicBytes`: temp file in the same folder (admin-only ACL from creation), flushed write-through, `MoveFileEx` replace; optional backup. Used by `Write-RestrictedFile` (manifest, telegraf.conf) and `Write-Utf8File` (benchmark sessions, profiles); the config-watch state uses `File.Replace` inline. Unit tests: replace, failed replace keeps old content, no temp leftovers, backup (synthetic) |
| R2-3.5 | Some options (`OutageMinutes`, `NoConfigWatch`, custom Telegraf version...) not persisted | P1 | partial | `-OutageMinutes` and `-NoConfigWatch` were not even install options: added, passed to the config, saved and restored (explicit `-X:$false` overrides). Telegraf version recorded, deliberately not restored (upgrade = pinned). `Repo.Tests` fails if a new install parameter is neither saved+restored nor listed as one-off with a reason. Still todo: an upgrade round-trip in the lifecycle test; a custom `-DataDir` must be passed again to find its manifest |
| R2-4.1 | Reparse points/junctions in privileged file operations | P1 | partial | `Test-SafeRemovalPath` refuses paths with a junction/link anywhere in their existing ancestry, ADS syntax and `\\?\` prefixes; `Remove-SafePath` deletes without ever entering a link (removes links as links; 5.1's `Remove-Item -Recurse` could delete through a junction). Unit tests with real junctions in a temp folder; symlink case runs where links can be created (elevated CI). Still todo: reparse checks before *writing* (restricted dirs/files) |
| R2-4.2 | Deletion authorised by path syntax, not recorded ownership | P1 | partial | The installer refuses an existing `-InstallDir`/`-DataDir` holding files it did not create unless the manifest records it as ours (lifecycle test: exit 2, foreign file untouched); uninstall deletes only our names from a folder that also holds foreign files and keeps it (`Get-UnownedEntry`, unit-tested). Local-stack folders: todo |
| R2-4.3 | ACLs of every file the SYSTEM service runs | P1 | done | `Find-ServiceTrustProblem`: every file/folder in the install and data folders (owner + write-type entries; links reported, not followed) fails the install (rollback); folders above checked for delete/delete-child/permission/ownership rights (warning). Copied files get the admin-only ACL and owner. Unit tests with real ACLs and a junction; lifecycle asserts a real install has no problem; standard Windows ancestors pass on the author's PC |
| R2-5.1 | Old `telegraf.log` errors can cause a false rollback | P1 | done | `Get-TelegrafLogError` counts only output errors timestamped after this service start (timezone-aware, malformed lines ignored, shared read); unit-tested with a synthetic log. Rotation during verification can only hide errors, not invent them (documented in the function) |
| R2-5.2 | Verification could be satisfied by another collector's data | P1 | done | Internal statistics tagged `wtf_collector` (constant: no series growth); verification needs this collector's HWiNFO `metrics_gathered` > 0 *and* new HWiNFO data. Integration on InfluxDB 1/2/3: an untagged collector's data is ignored, the tagged marker is found. The success path with real HWiNFO is not run in CI (no HWiNFO on runners) |
| R2-5.3 | Only `--input-filter cpu` is tested before install | P1 | done | All inputs except exec/execd/internal are gathered once; E! lines parsed per input (`Get-TelegrafTestError`, unit-tested on real Telegraf output); event log failure stops the install, others warn. 11 inputs, 1.3 s, no errors on the author's PC (read-only run) |
| R2-6.1 | Benchmark coverage assumes 1 s sampling and caps at 100% | P2 | done | Interval recorded at start (`-HwinfoIntervalSec` / manifest / assumed 1 s, noted); coverage = share of polling intervals with data (duplicates cannot hide gaps) plus `largest_gap_s`; CPU temperature as reference (iGPU-only / no GPU temp). Unit tests: 1/2/10 s, mid-session hole, duplicates, empty (synthetic); integration: 100% at 10 s on InfluxDB 1/2/3 |
| R2-6.2 | Benchmark (and incident) queries assume GPU 0 | P2 | partial | Benchmarks: `-Gpu`, else busiest by load; `ambiguous` flagged with a note; recorded as `gpu_index`/`gpu_selection` (unit-tested; integration on a 1-GPU fixture). Incident reports: still todo (R2-7.3) |
| R2-6.3 | Sampled FPS can average unrelated PresentMon apps | P2 | done | One app only: `-Game`, else the busiest after the dashboard's exclusion list; `sampled_fps_app` recorded (unit-tested) |
| R2-6.4 | Stop-Benchmark may kill a reused PID | P2 | done | PresentMon path and start time recorded; stopped only if both match; sessions without a start time are never touched (unit-tested with fake processes) |
| R2-6.5 | Session vs capture duration conflated (`duration_s`) | P2 | done | `session_duration_s` (wall clock) and `capture_duration_s` (frames); `duration_s` no longer written |
| R2-6.6 | Frames >= 10 s silently dropped; percentile method undocumented | P2 | done | `-MaxFrameTimeMs` (0 = keep all); `frames_excluded`, `excluded_max_ms`, `frames_invalid` and a note; percentile method and cross-tool caveat in docs/benchmarks.md |
| R2-6.7 | Interrupted session recovery | P2 | done | Reboot during a session -> `interrupted`; local record saved atomically before InfluxDB; `synced` flag and `-Resync` (idempotent overwrite); failed telemetry queries listed. Tested end to end with a real shutdown and boot on 2026-12-09 (a PresentMon crash is unit-tested only) |
| R2-6.8 | Dedicated benchmark comparison dashboard | P4 | todo | |
| R2-7.1 | Failed incident queries look like absent evidence | P2 | done | Every query is named; failures listed in the report/JSON and as a finding; "no anomaly" is never claimed with failed queries (unit-tested) |
| R2-7.2 | Coverage only from `win_system` | P2 | done | Per source (Telegraf, HWiNFO) at each polling interval from epoch-aligned `GROUP BY time` buckets, with largest gap; headline = lowest (unit-tested; integration on InfluxDB 1/2/3) |
| R2-7.3 | GPU evidence and limits not attributed per GPU | P2 | done | GPU values per sensor with attribution in evidence/table/JSON; NVIDIA limit and slowdown used only for a uniquely name-matched GPU; sampled FPS from one app (unit + integration) |
| R2-7.4 | Event/change limits truncate silently | P2 | done | Crash-related events queried separately (limit 1000) so others cannot crowd them out; others 300, changes 100; reaching a limit is reported as a finding (unit-tested) |
| R2-7.5 | Minidump metadata | P4 | todo | |
| R2-7.6 | Redaction consistency across md/json/csv/zip; bundle manifest | P2 | done | Same redaction for all outputs (incl. finding titles, GPU attribution, drive serials); leak check over every file before writing (refuses to write); bundle manifest with SHA-256. Integration: synthetic event with host name, user path and IP checked in every bundled file |
| R2-8.1 | Optional expected-online freshness alerting | P2 | done | `-ExpectOnline`: "Collector offline" (fill(0) over 24 h per host, noData = Alerting); integration: fires for a synthetic PC silent for 40 min, runs on InfluxDB 1/2/3 |
| R2-8.2 | Per-input failure detection | P2 | done | "Telegraf input failing" (per-input `errors` increases) and "HWiNFO data stopped" (flat `metrics_gathered` of the aliased HWiNFO execd while Telegraf runs; behaviour verified with real Telegraf 1.40.4). Plugin aliases added to the config. Integration: fire for a planted PC, not for the healthy one |
| R2-8.3 | Remaining proposed alerts | P4 | todo | |
| R2-8.4 | `spread(metrics_dropped)` not reset-aware | P2 | done | Sum of per-minute `non_negative_difference`; integration: no false alarm on the healthy PC |
| R2-8.5 | Temperature thresholds presented as universal; sustained-duration semantics | P2 | done | Exact semantics in rule text and docs ("every 30 s window for 3 min, then 2 min"); typical-limit table; per-PC limitation documented |
| R2-8.6 | Provisioning-file alert path untested | P2 | done | Integration starts Grafana with a provisioned datasource and the generated alert file; all rules load and evaluate |
| R2-9 | Event log events lost while Telegraf is down (`from_beginning = false`) | P2 | done | `Sync-EventLog.ps1` (inputs.exec, 2 min): record-id state per log, sends events created before the agent started; one shared query definition (EventLog.psm1). Same series and timestamp as win_eventlog verified against real Telegraf 1.40.4 output (37/37 identical; automated test). Unit tests: baseline, continue, cleared log, escaping, agent-start cut-off (real event log). Not yet observed across a real crash/reboot |
| R2-10.x | Multi-host intervals, thresholds, system drives, dashboard regression when adding a host | P3 | todo | |
| R2-11.1 | Real secret scanning in CI | P1 | done (required check on master; history, package and generated config scanned on every run) | Gitleaks 8.30.1 (pinned SHA-256) in CI: whole git history, the extracted release package and the config generated from it; `--redact` so values never reach logs; `.gitleaks.toml` for narrowly scoped exceptions. Awaiting the first CI run |
| R2-11.2 | Example sanitisation test | P1 | done | `Repo.Tests`: examples and fixtures use only documentation/loopback/generic-LAN IPs, placeholder host names, no profile/UNC paths, e-mails or serials, credential placeholders in the example config (synthetic checks; generic rules, no list of real identifiers) |
| R2-11.3 | Screenshot packaging | P3 | todo | |
| R2-11.4 | SBOM schema validation, dependency classes, image digests | P3 | done | 1.3.0: Compose images pinned by tag and digest (purl with digest in the SBOM); every component has a CycloneDX scope and a `wintelefluxana:class` (installer, local-stack, test-only, deploy-example); structure tested in Release.Tests |
| R2-12.1 | README extraction path wrong for the versioned top-level folder | P0 | done (the quick start ran against every real release) | ZIP now extracts to `wintelefluxana/`; README quick start is one copy-paste block ending in that folder, run verbatim by `tests/Test-QuickStart.ps1` in CI against the built ZIP (passes locally) and after publishing against the real URL |
| R2-12.2 | Badges | P3 | done | 1.3.0: CI and Release status badges (GitHub's own) |
| R2-12.3 | Document the interactive installer | P3 | done | 1.3.0: [installation](installation.md#the-questions): every wizard question, its keys and when it appears |
| R2-12.4 | README claims vs validation | P3 | done | 1.3.0: [operations](operations.md#what-has-been-verified-and-how) maps every README claim to real-hardware evidence and tests; it found two claims without a test (buffer sizing, now tested; uninstall next to another Telegraf service, still untested) |
| R2-13 | Real-world performance and outage testing | P3 | partial (`-Local` measured on a real PC 2026-12-08, see performance.md; FPS impact not yet measured) | Unblocked 2026-12-08: the maintainer's PC is available for a clean ``-Local`` install. Measure the local stack's CPU, RAM and disk (InfluxDB vs Grafana vs Telegraf) over a gaming session: the gate for [VictoriaMetrics](#victoriametrics-as-an-optional-local-backend) |
| R2-14 | More hardware fixtures with semantic assertions | P3 | done | 1.3.0: real Intel i9-12900K + RTX 4080 profile (from InfluxDB history, sanitized), synthetic Intel + Radeon and laptop profiles (`tests/fixtures/New-SyntheticProfiles.ps1`), `tests/Hardware.Tests.ps1`; every fixture's queries run in integration |
| R2-15 | Dependabot, branch rules, release recovery doc, test summaries, PS 7 leg | P3 | done | repo settings applied 2026-12-08 (fork-PR approval, 14-day log retention); release recovery documented, incl. attestation re-runs; 1.3.0: Dependabot (Actions, Compose), PowerShell 7 test job, test summaries on the run page. Branch rules: the `master` ruleset (PR, required checks, no force push or deletion) |
| R2-16 | Rebrand readiness review (no rename) | P4 | todo | |
| R2-F1 | Found by CI: a stale NVIDIA profile (GPU swapped, driver removed, profile from another PC) stopped Telegraf from starting (`nvidia_smi` input) | P1 | done | `startup_error_behavior = "ignore"` on that input; reproduced and verified with Telegraf 1.40.4 and nvidia-smi off PATH; regression test runs the real agent. Install failure messages now quote Telegraf's own error |
| R2-F2 | Found while testing R2-9: `Watch-ConfigChanges.ps1` failed on every run after the first (`File.Replace` given `$null` as backup path, which PowerShell passes as "") | P1 | done | `[NullString]::Value`; regression test runs the watcher twice (fails on the old code) |
| R2-F3 | Found by the first automatic release run: the expected "no release yet" HTTP 404 from `gh` was thrown by Windows PowerShell 5.1 (stderr + `Stop`) before it could be handled. The deterministic rebuild before it matched the CI hash | P0 | done | Native calls decide by exit code (local `Continue`); `Invoke-Gh` moved to Release.psm1 and tested with a fake `gh` (fails on the old code); dry run against the real CI run plans `create` |
| R2-F5 | Found by the second release run (v2026.12.08.10): the 404 fix worked and the draft and its 5 assets were uploaded, but the immediate re-read of the releases list did not show the new draft yet (read-after-write lag; a draft has no tag to look up), so verification failed and the draft was left | P0 | done | Verification re-reads the list up to 7 times, 10 s apart, before failing; a conflict still fails at once. The left-over draft was completed by re-running that release run (the list shows it by then) |
| R2-F6 | On request (2026-12-08): calver releases on every master commit made many near-identical releases; move to semver and a PR flow | P0 | done | `VERSION` file (first release v1.0.0), Version check job (semver, higher than master and every release), released only on a merge that bumps it; feature branches + PRs, `master` protected (PR + green CI), squash merges; docs-only changes skip the long jobs but still report so PRs can merge; the 9 calver releases and tags deleted |
| R2-F4 | Found while doing R2-5.3: `telegraf --test` exits 0 even when inputs fail (bad counter, rejected event log query, failing exec; checked with Telegraf 1.40.4), so the old check only proved the config parses | P1 | done | Covered by R2-5.3 |

## HWiNFO prerequisites (2026-12-08)

**Permission confirmed (2026-12-08):** the maintainer asked the HWiNFO author (REALiX) whether an easy install and setup could be part of this project. The answer, by e-mail: such usage is OK and does not violate the license terms; each user is responsible for their own HWiNFO license if one is required. HWiNFO is still never bundled: it is installed from the official WinGet package, interactively, so the user sees its terms.

From the HWiNFO prerequisite plan. HWiNFO is proprietary (REALiX EULA): never bundled, no license keys,
never bypass or reset the free version's 12-hour shared-memory limit, never auto-accept its license,
never uninstalled by our uninstaller.

| ID | Item | Status | Notes |
|---|---|---|---|
| H-1 | Discovery module (`scripts/HWiNFO.Setup.psm1`): uninstall registry, running process path, standard locations, `-HWiNFOPath`, version, signature, shared memory present and fresh, WinGet present; no Win32_Product, no filesystem crawl, reuse the existing shared-memory reader | done | Real run on the author's PC (HWiNFO 8.61, installed edition, signed, healthy, INI byte-identical afterwards); unit tests with mocks and temp folders |
| H-2 | Wizard integration: launch if not running, explain shared memory, offer locate / official download page / exit; re-check after | done | Preflight `Invoke-HwinfoPrerequisite`, up to 6 rounds of check -> offer -> re-check; unit tests per path (mocked prompts). Not yet run on a PC without HWiNFO |
| H-3 | `winget install --id REALiX.HWiNFO --exact --source winget --interactive`; never auto-upgrade | done | Permission confirmed by the HWiNFO author 2026-12-08 (see above). Interactive only (no license acceptance on the user's behalf); refused when any HWiNFO exists; winget missing / not found / failure / reboot handled. Arguments unit-tested; the real WinGet install has not been run (needs a PC without HWiNFO) |
| H-4 | Configuration assistance: only validated keys (`[Settings] SensorsSM=1` documented by the developer); show, consent, back up, change only that, verify, restore on failure; never re-enable expired shared memory | done | Keys limited to ones HWiNFO 8.x itself wrote on the author's PC (`SensorsSM`, `SensorsOnly`, `Autorun`, `ShowWelcomeAndProgress`, `MinimalizeSensors`; `MinimalizeSensorsClose` added 1.3.0 after watching HWiNFO 8.60 write it for "Minimize Sensors instead of closing"); hwinfo.com blocks automated reads, so no official key list could be quoted. Only while HWiNFO is closed; preserved-lines, backup and read-back tested. PresentMon: no known key, guidance only. Real INI change + Auto Start registration not yet run on a PC |
| H-5 | Correct user context (elevated admin != gaming user, no/multiple logged-in users, boot before login); no SYSTEM HWiNFO service/task | done | Started only when this process runs in the active console session **as the console user** (1.1.2: elevating with another administrator's account is refused, since HWiNFO and its Auto Start would belong to that account) (`WTSGetActiveConsoleSessionId`); no console user = `waiting-for-login`; HWiNFO's own Auto Start, never a task of ours |
| H-6 | Non-interactive switches (`-ConfigureHWiNFO`, `-HWiNFOPath`, later `-InstallHWiNFO`); never change third-party apps without explicit consent; `-WhatIf`/`-GenerateOnly` touch nothing | done | `-HWiNFOPath`, `-InstallHWiNFO`, `-ConfigureHWiNFO`; `-WhatIf` plans, `-GenerateOnly` reports (verified on the author's PC: INI unchanged) |
| H-7 | Collector health states: missing, not running, waiting for login, shared memory unavailable/possibly expired/stale, healthy, PresentMon inactive; never claim license expiry as certain | done | `scripts/Get-HwinfoStatus.ps1` (local, read-only) + installer messages; classifier unit-tested |
| H-8 | Uninstall leaves HWiNFO, its license and settings untouched; document changes made | done | Test: uninstall.ps1 references no WinGet/HWiNFO files; changes printed and recorded in the manifest |
| H-9 | Pester coverage with mocks for every scenario in the plan; no HWiNFO install on public CI | done | `tests/HWiNFO.Setup.Tests.ps1` (48 tests); nothing installs or starts HWiNFO |
| H-10 | Docs: HWiNFO as an external proprietary prerequisite, links to download/license/EULA, 12-hour limit and Pro | done | README "HWiNFO licensing", installation, security, troubleshooting, operations |
## Findings from inspecting the repo (before changes)

- Passwords/tokens containing `$` were silently corrupted: Telegraf expands `$VAR`/`${VAR}` and turns `$$` into `$`.
  Verified with Telegraf 1.40.4. Fixed: `ConvertTo-TomlString` escapes `$` as `$$` (tested through Telegraf).
- The HWiNFO plugin sends every reading **every second** (`-poll_interval`, default 1s), independent of
  `[agent] interval`. The user's PC: ~410-440 metrics/s, ~24k points/min. The old fixed `metric_buffer_limit = 10000`
  covered only ~25 s of InfluxDB/network outage.
- `-GenerateOnly` performed a test write; the install stopped the service and replaced files before validating
  the new config; the uninstaller deleted `-InstallDir` without path checks; `ProgramData\wintelefluxana` was
  created with the default (user-writable) ACL; `-ConfigOnly` wrote the Grafana admin password world-readable.
- `Test-SafeRemovalPath` initially accepted the drive-relative path `C:` (it resolves to the current directory);
  caught by the new unit tests and fixed.
- Prompts for missing credentials hung forever when there was no console (scheduled/remote runs); they now
  fail with exit code 2 and name the flag to pass.
- `uninstall.ps1 -WhatIf` failed (`Import-Module -WhatIf:$false` is not a valid parameter); fixed.
- Some old rows in a real database have no `sensorName` tag; `Get-ProfileFromInflux.ps1` now skips them.
- nvidia-smi in Telegraf 1.40.4 does not report `pcie_link_gen_max`, so the PCIe classifier uses the highest
  link speed it has observed as its reference instead.

## 1. Installation lifecycle and service isolation

| Item | Status | Notes |
|---|---|---|
| 1.1 Namespaced service/paths (`wintelefluxana-telegraf`, `Program Files\wintelefluxana\telegraf`, `ProgramData\wintelefluxana\telegraf`) | done | `-ServiceName`, `-InstallDir`, `-DataDir` override |
| 1.1 Never take over an unrelated Telegraf | done | ownership = config header written by the generator; foreign `telegraf` service left alone (verified on a real PC with its own Telegraf: uninstall leaves it, install refuses migration with exit 6) |
| 1.1 Legacy migration | partial | `-MigrateLegacy` (+ `-Force` for a hand-made setup); plan verified with `-WhatIf`; real migration not run here (needs elevation) |
| 1.2 Versioned install manifest (no secrets) | done | refuses credential fields; newer schema refused; unit tested |
| 1.2 Safe-path validation before recursive delete | done | unit tested (roots, system/profile dirs and parents, UNC, wildcards, drive-relative, `-Under`) |
| 1.3 Transactional install + rollback | partial | staging, validation with `telegraf --test`, backup, rollback of files/service/legacy service implemented; not exercised end-to-end (needs elevation) |
| 1.3 Local stack rollback | partial | previous InfluxDB/Grafana folders kept until the new ones answer; `-ConfigOnly` path tested |
| 1.4 Modes | partial | install / `-Upgrade` / `-Repair` / `-GenerateOnly` (offline with `-InfluxVersion`) / `-WhatIf` / `-Validate` / uninstall (`-RemoveData`, `-KeepFiles`, `-WhatIf`). Tested: GenerateOnly, WhatIf, error exits 2/6, uninstall WhatIf |
| Exit codes | done | 0 verified, 10 installed-unverified, 2 params/preflight, 3 InfluxDB, 4 rolled back, 5 rollback incomplete, 6 conflict, 1 other |

## Added during implementation

| Item | Status | Notes |
|---|---|---|
| Interactive console UI (TUI) for install.ps1 / uninstall.ps1 / setup-influxdb.ps1; flags pre-populate the selections | done | `scripts/Wtf.Tui.psm1` (arrow keys / Space / number keys / Esc; numbered fallback for ISE and hosts without cursor control). Starts with `-Interactive`, or automatically when the required flags are missing and someone is at the console; `-NonInteractive` (install) / redirected input never prompts. Key handling and the install wizard are unit-tested through the fallback; the arrow-key rendering itself still needs a manual check in a real console |
| `-Local` without having to sign in to Grafana (kiosk displays, no password to remember) | done (1.1.0) | `-GrafanaAnonymous` / wizard question "Signing in to Grafana": Grafana's anonymous Viewer role (read-only), a random admin password saved to an admin-only file, `http://127.0.0.1:3000` opens the PC dashboard. Kept by `-Upgrade`. Tested for real by `tests/Invoke-LocalStackTest.ps1` (anonymous viewer can search but not list datasources; sign-in mode answers 401) |
| Tidy repository root: only README, LICENSE, .gitignore and folders | done (1.1.1) | shipped files in `src/` (the release ZIP layout is unchanged: the build maps `src/` to the package top and rewrites Markdown links); CONTRIBUTING, SECURITY and the Gitleaks config in `.github/`; analyzer settings in `tests/` |

## 2. Security hardening

| Item | Status | Notes |
|---|---|---|
| ACL applied before writing secrets (config, backups, staging, grafana.ini) | done | ACL set at file/folder creation (`Write-RestrictedFile`, `New-RestrictedDirectory`); install dir ACL checked before use |
| ZeroFreeBSTR after SecureString conversion | done | `ConvertFrom-SecureStringPlain` used by all scripts touched so far |
| TOML/Telegraf escaping of secrets + tests | done | round-trip tests + tests through the real Telegraf parser |
| Secrets never in error messages / manifest / generated files | done | installer scrubs messages; generated config only has `${INFLUX_PASSWORD}`/`${INFLUX_TOKEN}` placeholders |
| HTTPS / private CA / warn on plaintext HTTP | done | `-CaCertificate` -> `tls_ca`; warning on http to a non-local host; TLS validation never disabled |
| Credentials in URLs rejected | done | `Protect-Url` (tested) |
| Privilege model review + docs | done | [security](security.md) |
| Centralised dependency metadata (`dependencies.json`), fail-closed verification | done | SHA-256 for every download, Authenticode for signed ones; `-AllowUnpinnedTelegraf` is explicit |
| Dependency update process doc | done | [development](development.md#updating-a-dependency) |

## 3. Collector health

| Item | Status | Notes |
|---|---|---|
| `inputs.internal` (agent/write/gather), field names verified on 1.40.4 | done | |
| Buffer sizing from sensor count + disk-buffer option | done | `-BufferLimit`, `-OutageMinutes`, `-DiskBuffer`, `-HwinfoInterval` |
| Dashboard health row (fresh / stale / missing, last seen, coverage, drops, buffer fill, gaps, uptime) | done | queries validated against a real InfluxDB 1.13; reads "not collected" on PCs whose collector predates `inputs.internal` |
| Durability documentation | done | [operations](operations.md) |
| Install verification: verified vs unverified, optional read credential, timeout | partial | implemented; not run end-to-end here |

## 4. Hardware discovery and dashboards

| Item | Status | Notes |
|---|---|---|
| Profile schema v1 + validation + migration | done | v0 -> v1 tested on a real legacy profile (sanitised fixture) |
| Shared-memory reader hardening | done | whole mapping copied once; signature/size/count/offset checks; stale data refused (`-MaxAgeSeconds`) |
| PresentMon states + `-PresentMon` override | done | active / inactive / unavailable; `-PresentMon` on install and dashboard |
| Multi-GPU (GPU variable, nvidia-smi index mapping) | done | `$gpu` variable, `${gpu:regex}` filters, nvidia-smi grouped by index; PCIe health tagged per GPU |
| Hardware limit lines (power limit, slowdown temperature, total VRAM) | done | from nvidia-smi |
| Multi-host merging / auto-discovery | done | `Get-ProfileFromInflux.ps1 -AllHosts` builds a schema-v1 profile per host (same builder as local discovery); tested on two real hosts |
| Profile redaction for sharing (`-Redact`) | done | drive serials and computer names |
| Dashboard maintainability | done | `scripts/DashboardKit.psm1` (panel builders, layout, duplicate-id check) |

## 5. PCIe classification

| Item | Status | Notes |
|---|---|---|
| Timestamp-aware, per-GPU, conservative categories | done | under load / link transition / low load / unclassified; counter resets and out-of-order points handled |
| Synthetic tests through real Telegraf | done | 11 scenarios in `tests/fixtures/pcie` |

## 6-10. Queries, alerting, benchmarks, change tracking, incidents

| Item | Status | Notes |
|---|---|---|
| 6 Query correctness review | partial | sampled lows labelled; every query run against a real InfluxDB for two hosts (0 errors); fill(0) only on the gap panel |
| 6.4 WireView wording/safety disclaimers | done | |
| 7 Optional Grafana alert provisioning | done | `scripts/New-GrafanaAlerts.ps1` (9 rules, per-host, no-data = OK; API push or provisioning file); every rule query run on InfluxDB 1/2/3; pushed to Grafana 13.3.2 and evaluated without errors; a planted GPU driver event fires its alert; [docs](alerting.md). File path not exercised yet |
| 8 Benchmark sessions + comparison dashboard + exports | partial | `Start-/Stop-/Get-/Compare-Benchmark.ps1`, `scripts/Benchmark.psm1`; exact statistics from a PresentMon CSV (unit-tested with synthetic captures), sampled values from HWiNFO; telemetry summary queried from a real InfluxDB; config snapshot per session; exports csv/json/md; "Benchmark sessions" table on the dashboard. Not yet run with a real PresentMon capture |
| 9 Config change tracking + Add-Annotation | done | `Watch-ConfigChanges.ps1` runs as a Telegraf `inputs.exec` every 10 min (verified through Telegraf 1.40.4); `Add-Annotation.ps1`; snapshot comparison and line protocol unit-tested; [docs](annotations.md) |
| 10 Incident reports, evidence vs inference, redaction, bundle | done | `Get-IncidentReport.ps1` + rules in `scripts/Incident.psm1` (unit-tested); run against a real InfluxDB with `-Redact -Bundle`; [docs](incidents.md) |

## 11-12. Tests, CI, releases

| Item | Status | Notes |
|---|---|---|
| Pester suite + fixtures | partial | `tests/Invoke-Tests.ps1`; 130 passing (PCIe classifier, TOML and line protocol through Telegraf, safe paths, manifest, profiles, redaction, TUI, snapshots, frame-time statistics, incident rules, doc links and anchors, JSON, dependency pins, generated dashboard structure) |
| PSScriptAnalyzer | done | `PSScriptAnalyzerSettings.psd1` (exclusions explained); 0 errors, 2 known false-positive warnings |
| JSON/TOML/YAML validation | done | every JSON parsed in `tests/Repo.Tests.ps1`; TOML through Telegraf; YAML (`yq`) and compose (`docker compose config`) in CI |
| Integration tests (InfluxDB 1/2/3, Grafana) | done | `tests/Invoke-Integration.ps1`: 110 dashboard queries with 0 errors on 1.13/2.10/3.12 and through Grafana, incident report, benchmark telemetry, annotations, alerts (29 steps) |
| GitHub Actions CI | partial | `.github/workflows/ci.yml`: unit+lint, integration, install lifecycle (`tests/Invoke-Lifecycle.ps1`), package smoke test, compose validation and a live 1.x stack; actions pinned by SHA, read-only permissions. Not yet seen running |
| Automatic releases (CalVer, ZIP, checksums, SBOM, notes, smoke test) | partial | `.github/workflows/release.yml` + `tools/Build-Release.ps1` (allowlist, VERSION, sha256, CycloneDX SBOM, notes); local build + smoke test pass; first real release pending |

## 13-15. Deployment, performance, docs

| Item | Status | Notes |
|---|---|---|
| Docker Compose examples | partial | `deploy/influxdb1`, `2`, `3` with provisioned datasource; images checked against `dependencies.json` by a test; validated and started in CI (not runnable here: no Docker) |
| Performance measurement procedure | done | [performance](performance.md); the measurement itself is in Next up |
| README restructure, release download instructions, architecture diagram | done | README is an overview; details in `docs/` |
| CONTRIBUTING / SECURITY / templates | done | issue forms: bug, hardware compatibility, feature |
| Screenshots | done (2026-12-08) | overview, gaming, GPU, PCIe, collector health during an outage, install wizard; still missing in [screenshots](screenshots.md): WireView, benchmark comparison, incident correlation |

## Done for 1.14.0: the signed MSI installer

**A signed MSI installer** (1.14.0; decided 2026-12-27, brought forward from 2.0). A normal Windows
download with a verified publisher, which also proves the signing and the MSI before 2.0 depends on
them. The MSI stays thin: it installs WTFA's signed files in Program Files, a Start menu entry and
the entry in Windows' installed apps, then opens today's setup wizard. The PowerShell installer
stays the engine, with its own transaction and rollback, and does not run inside the MSI's.

- The PowerShell scripts in it are signed as well as the MSI, with Azure Artifact Signing.
- Uninstalling from Windows' installed apps runs WTFA's uninstaller, with its choices of what to keep.
- It takes over an install made with `get.ps1` or the ZIP, never leaving two copies; both stay supported.
- Signing needs the owner's approval, once for the scripts and once for the MSI, so the build tools never
  run next to the signing identity. The whole release waits for it and no longer publishes by itself on merge.
- The release workflow for this is in place ([how](development.md#the-signed-package)); the signing pilot
  of 2026-12-28 signed and verified a test package, with two separate approvals.
- The docs do not promise the absence of SmartScreen warnings: a new download has to earn reputation.
- Built with WiX Toolset 7 (its licence is accepted; its fee does not apply to this project).
- The MSI owns only its own folder, `C:\Program Files\wintelefluxana-setup`; the PowerShell installer
  keeps owning everything it installs. `get.ps1` and the ZIP refuse on a PC the MSI manages and link to it.
- Tests: the MSI's lifecycle on a CI runner
  (install, upgrade, take-over, repair, uninstall, failure at each step).
- Left for a later 1.14.x: silent installs with settings (`msiexec /qn`).
- The package alone does not update the collector; setup does. The tray says when setup still has to run
  (2026-12-28), and [the docs](installation.md#with-the-windows-installer-package) give both steps for
  silent installs. The tray of 1.13.1 and older cannot say it, so **the 1.14.0 release notes must**.

Otherwise unchanged in 1.14.0: the wizard, the tray, the collector and the dashboards. Those are 2.0.
