# Troubleshooting

[Back to the README](../README.md)

Start with the dashboard's **Collector & pipeline health** row: it says which part of the pipeline
stopped. The Telegraf log is `C:\ProgramData\wintelefluxana\telegraf\logs\telegraf.log`.

| Symptom | Fix |
|---|---|
| Installer: `HWiNFO64 is not running` / `shared memory not found` | Start HWiNFO in sensors mode with **Shared Memory Support** on. Shared memory only exists while the sensors window runs (it can be minimized). |
| Installer: `HWiNFO's shared memory was last updated N s ago` | HWiNFO is running but not polling (sensors window closed, hung, or the free version's 12-hour shared-memory limit). Open the sensors window or restart HWiNFO. |
| Exit code 2 and "no interactive console: pass -X" | You ran it from a script or remote session; pass that flag. |
| Exit code 3, `401` / `403` / `404` | Wrong password or token / not allowed to write there / database, bucket or 2.x organization doesn't exist. See [setup-influxdb.ps1](installation.md#2-create-the-database-and-credentials-optional). |
| Exit code 6 | Another service or an older install is in the way; the message explains the choice (`-MigrateLegacy`, `-KeepLegacy`, `-Force`). Nothing was changed. |
| Exit code 10 | Installed, but delivery could not be confirmed (often: the write user cannot read). Check the dashboard's Pipeline status, or re-run with `-ReadUsername`/`-ReadToken`. |
| Exit code 4 / 5 | The install failed and was rolled back (4), or the rollback was incomplete (5; the message names the backup folder). |
| Pipeline status: HWiNFO stale, Telegraf OK | HWiNFO closed, hung, or shared memory expired. |
| Pipeline status: everything stale | The PC is off/asleep, the service stopped (`Get-Service wintelefluxana-telegraf`), or InfluxDB/network is down (check the log for output errors). |
| "Dropped / failed writes" not zero | An outage outlasted the buffer. See [durability](operations.md#durability-and-buffering). |
| "not collected" in collector panels | That PC runs a collector from before self-monitoring: `.\install.ps1 -Upgrade`. |
| Dashboard empty | Pick the right **InfluxDB** datasource and **Host**. The datasource must use **InfluxQL**, not Flux or SQL. On 2.x, InfluxQL needs the database-to-bucket mapping (`setup-influxdb.ps1` creates it). |
| A panel is missing | No profile used for the dashboard had that reading. Check `Get-HwinfoReadings`, or regenerate with `-NoPrune`. |
| New sensors don't show up after changing HWiNFO settings | `Restart-Service wintelefluxana-telegraf`: the plugin reads the sensor list when it starts. |
| `E! [inputs.execd] stderr: "... No config found. Loading default config for plugin hwinfo"` | Harmless; the plugin prints it on every start. |
| FPS panels show a desktop app | Add it to `PresentMon.Exclude` in the profile and regenerate. |
| FPS lines are gappy | The game was not drawing frames (loading, minimized, paused). Gaps under 15 s are bridged. |
| See what Telegraf collects | As Administrator: `& 'C:\Program Files\wintelefluxana\telegraf\telegraf.exe' --config 'C:\ProgramData\wintelefluxana\telegraf\telegraf.conf' --test` |

When asking for help, attach a redacted profile (`Get-HardwareProfile.ps1 -Redact`) and the
relevant part of `telegraf.log`, never the installed `telegraf.conf` (it contains the credential).
