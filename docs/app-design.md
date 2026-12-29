# The compiled app (2.0)

One program, `wintelefluxana.exe` (project `src/app/Wtf.App`), replaces the PowerShell windows of 1.x. The PowerShell
scripts stay the engine: the installer, its transaction and rollback, benchmarks and exports are not rewritten.

| Command | What it is | Project | Replaces |
|---|---|---|---|
| `wintelefluxana.exe tray` | notification-area icon, as the signed-in user, never elevated | `Wtf.Tray` | `Start-Tray.ps1`, `Tray.psm1` |
| `wintelefluxana.exe setup` | setup wizard; asks Windows for administrator rights itself | `Wtf.Wizard` | `Install-Wizard.ps1` |
| `wintelefluxana.exe --version` | prints the version, for checks | `Wtf.App` | |

The logic of each is kept out of the forms, in classes the test projects (`Wtf.Tray.Tests`, `Wtf.Wizard.Tests`) cover.

## Where it lives

- Installed: `<InstallRoot>\app\` (`C:\Program Files\wintelefluxana\app`), changeable only by administrators. The
  tray's scheduled task starts `app\wintelefluxana.exe tray`.
- In a setup folder (the package, the ZIP, `<InstallRoot>\setup`): `app\` next to `install.ps1`. `setup` finds its
  setup folder there, or takes `--setup-dir <folder>`.
- The app package is built like the collector's: `tools/Build-App.ps1` writes a self-contained single file with a
  manifest (`app-manifest.json`: schema version, version, commit, SHA-256 per file). `install.ps1 -AppDir <folder>`
  takes one; without it, `app\` of the setup folder. The same trust rules apply as for the collector.
- Without an app package the installer uses the PowerShell tray and wizard, as in 1.x.

## Tray

Reads what `Start-Tray.ps1` reads: `<InstallRoot>\tray\tray.json` (settings) and `<DataRoot>\status\collector.json`
(health). Same menu, same wording, same security model as [the tray](tray.md). Elevated actions start the same scripts,
with the same validated, encoded requests, from the same checked folders.

With the 2.0 collector, `collector.json` also carries its health, one `wtf_collector_health` metric per source: tag
`source` (`lhm`, `hwinfo`), fields `readings`, `written`, `errors`, `poll_ms`, `state`.

## Setup

The wizard asks the questions; `src/scripts/Invoke-Setup.ps1` does the work. The wizard starts it with Windows
PowerShell, writes one JSON request to its standard input and closes it. **Secrets go only through standard input**,
never an argument, environment variable or file.

Request: `{ "schema": 1, "operation": "...", "parameters": { ... }, "secrets": { ... } }`

| Operation | Does |
|---|---|
| `state` | the installed version, recorded settings (no secrets), whether a collector package is there; changes nothing |
| `test-influx` | reaches the InfluxDB server and reports its version |
| `test-grafana` | the installer's own check of the Grafana address, account and data source |
| `plan` | `install.ps1 -WhatIf` with these parameters |
| `install` | `install.ps1 -NonInteractive` with these parameters |

`parameters` are `install.ps1` parameter names, from a fixed list in the script; anything else is refused. `secrets`:
`Password`, `Token`, `GrafanaToken`, `GrafanaPassword`, turned into secure strings at once.

Standard output is UTF-8, one JSON object per line: `{"type":"log","level":"info|ok|warn|error","text":"..."}` while it
works, then one `{"type":"result","ok":true|false,"exitCode":n,"message":"...","data":{...}}`.
