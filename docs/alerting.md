# Alerting (optional)

The dashboard is for looking back. Alerts tell you while it happens, or when you are away from
the PC. Alerting is optional and off unless you set it up. It runs in Grafana, so Grafana must be
running all the time; on a NAS or home server it usually is.

## The rules

| Rule | Fires when | Severity |
|---|---|---|
| GPU driver fault or timeout | an nvlddmkm, amdkmdag or Display event in the last 10 min | critical |
| Hardware error (WHEA) | a WHEA-Logger event in the last 10 min | warning |
| Unexpected restart | Kernel-Power 41 or EventLog 6008 in the last 15 min | critical |
| GPU hot spot or memory at its limit | hot spot or memory junction at 100 C or above for 2 min (`-GpuHotC`) | warning |
| CPU at its temperature limit | Tctl/Tdie or package at 95 C or above for 2 min (`-CpuHotC`) | warning |
| 12 V rail below the ATX limit | any 12 V reading under 11.4 V (`-Rail12vMinV`; 0 V sensor gaps ignored) | warning |
| PCIe link recoveries under load | the [PCIe classifier](dashboard.md) counted a recovery under load | warning |
| Telemetry being dropped | Telegraf's buffer overflowed in the last 15 min | warning |
| GPU power connector pin above its rating | with `-WireView`: a pin above 9.2 A for 30 s | critical |

Rules work per PC: each host alerts on its own. **No data means OK**, because a PC that is off is
not a problem. A failing query, such as a deleted data source, shows as an error in Grafana.

The alert text says what was measured, not what caused it. As on the dashboard, a GPU driver
fault is *consistent with* an unstable overclock or a driver bug. For the context, run
[Get-IncidentReport.ps1](incidents.md) for that time.

## Installing the rules

### Through the Grafana API (recommended)

You need a service account token with the Editor role: in Grafana, go to **Administration >
Users and access > Service accounts > Add service account**, then add a token.

```powershell
.\scripts\New-GrafanaAlerts.ps1 -GrafanaUrl http://192.168.1.10:3000 -GrafanaToken (Read-Host 'Token' -AsSecureString)
```

- The rules go to the **wintelefluxana** folder, group **PC health**.
- They stay editable in Grafana.
- Re-running the script replaces the whole group, so changes made in the UI are lost; set the
  options here instead.
- The datasource is looked up by name (`-Datasource`, default `PC Metrics`), or given with
  `-DatasourceUid`.

The local stack (`install.ps1 -Local`) has Grafana on `http://127.0.0.1:3000`; use
`-GrafanaCredential (Get-Credential admin)` there.

### As a provisioning file

```powershell
.\scripts\New-GrafanaAlerts.ps1 -DatasourceUid <uid> -OutFile .\output\wintelefluxana-alerts.yaml
```

Copy the file to Grafana's `provisioning/alerting/` folder and restart Grafana. With Docker,
mount it there (see [deploy/](../deploy/)). Provisioned rules are read-only in the UI. To find
the datasource uid, open the datasource in Grafana: it is the last part of the URL. The local
stack uses `wintelefluxana-pc-metrics`.

### Options

```powershell
-HostRegex '^GAMING-PC$'                      # only some PCs
-Exclude telemetry-dropped, cpu-hot           # leave rules out
-GpuHotC 95 -CpuHotC 90 -Rail12vMinV 11.5     # thresholds
-WireView                                     # add the WireView pin-current rule
```

## Where alerts go

The rules use Grafana's default notification policy. Set up a contact point in Grafana under
**Alerting > Contact points**: e-mail, Discord, Telegram, ntfy, or a webhook into Home Assistant.
Then select it in **Notification policies > Default policy**.

Every rule carries the labels `source=wintelefluxana`, `severity` and `rule`. To send only these
alerts somewhere, add a nested policy matching `source = wintelefluxana`.

## Testing

`tests/Invoke-Integration.ps1` pushes the rules to a temporary Grafana and checks that all of
them evaluate without errors. It also checks that a planted GPU driver event fires its alert,
and runs every rule query against InfluxDB 1.x, 2.x and 3.x.

To check your own setup and contact point, lower a threshold temporarily (for example
`-GpuHotC 60` while gaming). Once the alert has arrived, run the script again with the normal
values.
