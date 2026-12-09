# Server side with Docker Compose

These examples run InfluxDB and Grafana on a home server or NAS, for one or more gaming PCs to
report to. Pick one InfluxDB version:

| Folder | InfluxDB | Choose it when |
|---|---|---|
| [`influxdb1/`](influxdb1/) | 1.13 | Simplest, smallest; username/password. Recommended if you have no preference. |
| [`influxdb2/`](influxdb2/) | 2.10 | You already use InfluxDB 2 or want its UI; tokens. |
| [`influxdb3/`](influxdb3/) | 3 Core | You want the newest engine; tokens. Core keeps recent data efficiently; check its retention limits for long histories. |

Each folder has:

- `docker-compose.yml`;
- `.env.example`;
- Grafana provisioning: the **PC Metrics** datasource, with the uid the dashboard and the alert
  rules expect, a dashboard folder, and an empty alerting folder.

Image versions are pinned (see `containerImages` in [dependencies.json](../src/dependencies.json)).
Nothing is exposed beyond the two ports.

Already running InfluxDB, for example the Home Assistant add-on? You don't need these files: run
`setup-influxdb.ps1` against your server (see [installation](../docs/installation.md)).

## InfluxDB 1.x

```sh
cd deploy/influxdb1
cp .env.example .env        # set the four passwords
docker compose up -d
```

On first start, the database `pcmetrics` is created with three users:

- `admin`;
- `telegraf`, which can write;
- `grafana`, which can read.

On the PC:

```powershell
.\install.ps1 -InfluxUrl http://<server>:8086 -Username telegraf   # asks for TELEGRAF_PASSWORD
```

## InfluxDB 2.x

```sh
cd deploy/influxdb2
cp .env.example .env        # set the admin password and a long random admin token
docker compose up -d
```

This creates the org `home` and the bucket `pcmetrics`. Then create the Telegraf (write) and
Grafana (read) tokens from the PC:

```powershell
.\setup-influxdb.ps1 -InfluxUrl http://<server>:8086 -Organization home   # asks for the admin token
```

Put the READ token in `.env` as `GRAFANA_INFLUX_TOKEN` and run `docker compose up -d grafana`.
Until then, Grafana uses the admin token.

## InfluxDB 3 Core

```sh
cd deploy/influxdb3
cp .env.example .env        # set the Grafana admin password
docker compose up -d influxdb
docker compose exec influxdb influxdb3 create token --admin
```

Copy the token into `.env` as `INFLUXDB_TOKEN`, then:

```sh
docker compose up -d
```

On the PC, create the database and tokens:

```powershell
.\setup-influxdb.ps1 -InfluxUrl http://<server>:8181
```

Then run `.\install.ps1 -InfluxUrl http://<server>:8181` with the Telegraf token.

## Dashboard and alerts

Copy `output\dashboard.json` from the PC to `grafana/provisioning/dashboards/` (any name ending
in `.json`). Grafana picks it up within a minute. You can also import it in Grafana, or run
`import-dashboard.ps1`.

For [alerts](../docs/alerting.md), write the rules into the alerting folder, then run
`docker compose restart grafana`:

```powershell
.\scripts\New-GrafanaAlerts.ps1 -DatasourceUid wintelefluxana-pc-metrics -OutFile deploy\influxdb1\grafana\provisioning\alerting\wintelefluxana.yaml
```

## Security notes

- `.env` holds passwords and tokens. It is ignored by git; keep it readable only by you
  (`chmod 600 .env`).
- The ports are plain HTTP. Keep them on your LAN; for anything else, put a reverse proxy with
  TLS in front, then use `https://` and, for a private CA, `-CaCertificate` on the PC
  ([security](../docs/security.md)).
- Change the Grafana admin password after the first login if `.env` was ever shared.

## Backups

The data is in the named volumes (`docker volume ls`). Stop the stack and archive the volume, or
use `influxd backup` (1.x) or `influx backup` (2.x). See [operations](../docs/operations.md).
