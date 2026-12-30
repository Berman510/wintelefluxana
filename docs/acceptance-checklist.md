# First-install acceptance checklist

[Back to the README](../README.md)

A test of a release on a clean Windows 10 or 11 install, done by a person, step by step, from the
download to the uninstall. CI checks a great deal on every change (below), but not what only a
person at a real Windows desktop sees: the wizard, UAC prompts, the tray, a browser, a game.

Run it in a virtual machine unless a step says otherwise. Snapshots make the destructive steps
(uninstall, restart, upgrade) repeatable, and nothing touches your own PC's install. **Do not run
the uninstall or data-removal steps on a PC whose install you want to keep.**

Write down for each step: pass, fail (what you saw), or not run (why). Note the release, the
Windows edition and build (`winver`), and whether it ran in a VM.

## What CI already checks, and what it cannot

| Checked on every pull request (GitHub-hosted Windows Server and Linux runners) | Needs a person |
|---|---|
| Install, upgrade, repair, rollback after a failed step, uninstall, and a second uninstall, as SYSTEM-level operations (`Install lifecycle`) | The wizard's screens and wording; UAC prompts |
| A real local InfluxDB and Grafana starting, provisioning, rollback (`Local stack`) | Grafana in a browser: sign-in, the first dashboard, panels with real hardware data |
| The dashboards against InfluxDB 1, 2 and 3 and Grafana (`Integration`) | HWiNFO's own installer and license prompt; its shared memory with real sensors |
| The release ZIP built and smoke-tested; its checksum (`Release package`) | The tray icon, its menu, Pause, benchmarks from the tray |
| Unit tests of every module, lint, secret scan, pinned-component inventory | Frame capture in a real game; FPS; a restart or sleep with the PC in use |
| | Windows 10 (CI runs Windows Server 2022/2025) |

**VM limits.** A VM has no real GPU sensors (most GPU, fan and power readings are missing; HWiNFO
shows what the VM exposes). Games and frame capture usually cannot run, and sleep may be
unsupported. Steps that need real hardware are marked **(physical PC)**: run them on a spare PC, or
skip them and say so. Never record a VM result as a physical-hardware result.

## 0. Prepare

1. A Windows 10 22H2 or Windows 11 VM, fully updated, with a local administrator account and
   internet access. Take a snapshot named `clean`.
2. Note the release you test: `https://github.com/Berman510/wintelefluxana/releases/latest`.

## 1. Download and provenance

| Do | Expect |
|---|---|
| Download `wintelefluxana.zip`, `wintelefluxana.zip.sha256` and `get.ps1` from the release page. | The release lists them, plus the SBOM and the notes. |
| `(Get-FileHash .\wintelefluxana.zip -Algorithm SHA256).Hash` and compare it with the `.sha256` file. | They match. |
| With the GitHub CLI (on any PC): `gh attestation verify .\wintelefluxana.zip --repo Berman510/wintelefluxana`, the same for `.\get.ps1`. | `Verification succeeded`, built by this repository's Release workflow. |
| Read `get.ps1` before running it. | It downloads that release's ZIP and checks its SHA-256 before extracting. |

## 2. First install with the wizard

Restore `clean`. In an elevated PowerShell:

| Do | Expect |
|---|---|
| `irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1 \| iex` | The wizard opens. |
| Look at the first choice. | **InfluxDB + Grafana on this PC** is first and preselected, marked as recommended for a first install. |
| Keep it; at the Grafana question choose **Require signing in** and set a password. | Accepted; the summary lists the choices. |
| HWiNFO is not installed: let the wizard offer it. | It asks first. WinGet runs HWiNFO's own installer **interactively**; you accept HWiNFO's license yourself. Nothing accepts it for you. |
| Finish. | It ends without errors, prints the Grafana address, and exits 0 (`$LASTEXITCODE`). |
| `Get-Service wintelefluxana-telegraf`; `Get-ScheduledTask -TaskName 'wintelefluxana*'` | The service is Running; tasks for InfluxDB, Grafana and the tray exist. |
| `Get-Acl C:\ProgramData\wintelefluxana\install-manifest.json \| Format-List Owner, AccessToString` | Owned by Administrators or SYSTEM; no write access for Users. |

**2.0 setup wizard** (`wintelefluxana.exe setup`, from a package that has it). Restore `clean` and install once more with it:

| Do | Expect |
|---|---|
| Start it without administrator rights; keep the first choice; press Next. | Windows asks for administrator rights before any password is asked. Saying no leaves you on the first page with an explanation. |
| With HWiNFO running, press **Only show what would be done** on the summary, before anything is installed. | A list of steps, and no error about InfluxDB; `Get-Service wintelefluxana-telegraf` finds nothing. |
| Let it install HWiNFO. | HWiNFO's own installer opens; the wizard says that it can be behind its window. |
| Close the window while it installs; choose **Keep going**. | It asks first, and the install goes on. |
| Do the whole install with the keyboard, then once with Narrator, a contrast theme, and 200% scaling. | Every question can be read, reached and answered; nothing is cut off. |
| At the end, **Copy the log** and paste it into Notepad. | The whole log, without a password or token. |

**2.0 development build, over an install of 1.x** (`tools\New-TestPackage.ps1`, then `app\wintelefluxana.exe setup` in the
folder it names). Note the version and the dashboard's address first:

| Do | Expect |
|---|---|
| Choose **Upgrade the existing install**. | The next page says that 2.0 reads the sensors differently. HWiNFO is preselected. |
| Press Next on **Install unsigned development builds?** without ticking the box. | Setup stays on the page. The app and the collector are both named. |
| Tick it, then press **Only show what would be done**. | A list of steps. `Get-Service wintelefluxana-telegraf` still runs, and the tray is unchanged. |
| Press **Upgrade**. | "wintelefluxana is set up". One tray icon, not two; its menu says HWiNFO: healthy. |
| Open the 2.0 dashboard, then its **1.x history** menu. | New readings in the first; the earlier ones, up to the upgrade, in the other. With your own Grafana and no saved token, import the new dashboard first: the end of the log names the file. |
| Tray: **Settings...** | One UAC prompt. The settings window opens, with the settings of this install on its tabs. **Apply** is off. |
| Look at the password and token fields. | Empty, and each says that empty keeps the saved one. |
| Tray: **Settings...** again, with the window open. | The open window comes to the front. There is only one. |
| Database: press **Test connection**. Then change the address to `influx`. | It says which InfluxDB answers. Then the line above the buttons says what is wrong, and **Apply** is off. Put the address back: the line is gone. |
| Change **Keep unsent data on disk** and press **Apply**. | The line above the buttons says that collecting restarts briefly. It works, without "Close the other setup window first", and does not ask about development builds again. |
| **Back to the settings**. | The change is there. New readings arrive in Grafana, with no new password typed. |
| Tray: **Settings...**, and answer **No** to Windows. | Nothing opens, or a window that says the settings are for administrators only. Never "Access is denied". |
| Leave that window open, start `app\wintelefluxana.exe setup` of a newer test folder, and upgrade. | "Close the other setup window first", and nothing changed. Close it and press **Try again**: it works. |
| Tray: **Pause collection**, **Resume collection**, **Start benchmark**, **Export diagnostics**, **Rescan hardware...** | As with 1.x. |
| Sign out and in again. | The tray icon comes back. |
| `.\install.ps1 -Repair -SensorSource ''`, elevated, in the setup folder. | The 1.x plugin collects again, on the 1.x dashboard. |
| Uninstall, and look in `C:\Program Files\wintelefluxana`. | The app and the tray are gone, and no `wintelefluxana.exe` runs. |

HWiNFO licensing: the free version stops sharing sensor data after 12 hours. Note whether the
installer explains this, and confirm it never changes HWiNFO's license files.

## 3. Grafana and the first dashboard

| Do | Expect |
|---|---|
| Open `http://localhost:3000`. | A sign-in page (you chose **Require signing in**). |
| Sign in as `admin` with your password. | The PC dashboard opens. |
| Wait 2 minutes; look at CPU, memory, disk and network panels. | Values arrive. GPU and sensor panels may be empty in a VM (note which). |
| Open the **Legend & help** row. | Markers and links explained; links open the docs of this release. |
| From another PC on the network, open `http://<vm>:3000`. | It does **not** open (no `-GrafanaLan`). |
| `Get-NetTCPConnection -LocalPort 8086 -State Listen` | InfluxDB listens on `127.0.0.1` only. |

## 4. Tray

| Do | Expect |
|---|---|
| Sign out and back in. | The tray icon appears; hovering shows its status lines. |
| Menu: **Open dashboard**. | Grafana opens in the browser. |
| **Pause collection...** (UAC prompt), wait 5 minutes, **Resume collection**. | A grey region for the pause on the graphs, and the lines break there (1.12.3 and later). |
| **Export diagnostics > Last 30 minutes...**, kind **Shareable** (the default) | A UAC prompt, then a ZIP in `%LOCALAPPDATA%\wintelefluxana\exports`. Search every file in it for the PC name, your user name and disk serials (`Select-String`): none found. No passwords or tokens. `manifest.json` says `shareable` ([tray](tray.md#exporting-diagnostics)). |

## 5. Benchmarks and FPS **(physical PC for FPS)**

| Do | Expect |
|---|---|
| Tray: **Start benchmark**, wait 2 minutes, **Stop benchmark**. | The **Benchmark sessions** table has the run, with Start, End and Duration; a purple region on the graphs. |
| On a physical PC with a game: `.\install.ps1 -Upgrade -FrameCapture`, then a benchmark during the game. | Exact FPS columns filled; PresentMon is Intel-signed ([benchmarks](benchmarks.md)). |
| In a VM: skip the game part. | Record "not run: VM". |

## 6. Restart, sleep and resume

| Do | Expect |
|---|---|
| Restart the VM. Sign in. | Service and tray start; Grafana opens; data continues. A slate region covers the time off, and the lines break across it. |
| Sleep, if the VM supports it, for 10 minutes; wake it. | A slate region for the sleep. If the VM cannot sleep, record "not run". |
| Restart while a benchmark runs. | After the restart, stopping it marks it `interrupted`; its region ends at the restart. |

## 7. Upgrade

Restore `clean`. Install the **previous** release (its own `get.ps1` from its release page), let
it collect for 10 minutes, then upgrade with the current `get.ps1 -Upgrade`.

| Expect |
|---|
| The upgrade ends without errors and keeps the settings (Grafana sign-in, intervals, tray). |
| History from before the upgrade is still in Grafana. |
| `install-manifest.json` shows the new version. |

## 8. Selective uninstall, data retention and recovery

Take a snapshot `installed` first. Run each case from `installed`.

| Do | Expect |
|---|---|
| `.\uninstall.ps1 -WhatIf` in `C:\Program Files\wintelefluxana\setup` | A list of what would go; nothing changes. |
| `.\uninstall.ps1` (defaults) | Service, tasks, tray and program folders go. History in `C:\ProgramData\wintelefluxana\influxdb` and `grafana` is **kept**. HWiNFO is **kept**. Exit code 0. |
| Put a file of your own in `C:\ProgramData\wintelefluxana\` before uninstalling with `-RemoveData`. | Everything wintelefluxana made goes; your file stays, and the uninstall says it kept it (1.12.2 and later). |
| From `installed`: `.\uninstall.ps1 -RemoveHWiNFO` | HWiNFO's own uninstaller opens through WinGet (only because the installer installed it). |
| From `clean`: install HWiNFO yourself first, then wintelefluxana, then `.\uninstall.ps1 -RemoveHWiNFO`. | HWiNFO is **not** removed: the uninstall says the installer did not install it. |
| From `installed`: uninstall with defaults, then install again with `-Local`. | The kept InfluxDB and Grafana are taken over with their history. |
| Run `.\uninstall.ps1` a second time. | "No wintelefluxana installation found" (or the kept parts offered), exit 0. |

## 9. Recovery

| Do | Expect |
|---|---|
| Stop the InfluxDB task for 5 minutes, start it again. | Telegraf buffers; no data lost (the **Collector & pipeline health** row shows the buffer filling and draining). |
| A forgotten Grafana `admin` password. | Not covered yet: no tested reset procedure exists ([roadmap](roadmap.md)). Record as a known gap. |

## Report

Per step: pass, fail or not run, with a short note. Attach screenshots only after checking them for
the PC's name, user name, serial numbers and network addresses. Open an issue for each failure.
