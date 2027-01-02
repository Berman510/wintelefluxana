# Build your own dashboards

wintelefluxana can collect the metrics and leave the dashboards to you. This guide shows how to install it that way, how to
find out what your PC sends, and how to turn it into panels.

- [Install without dashboards](#install-without-dashboards)
- [Connect your Grafana](#connect-your-grafana)
- [Find your PC's metrics](#find-your-pcs-metrics)
- [Your first panel](#your-first-panel)
- [Panels to copy](#panels-to-copy)
- [Tips](#tips)
- [When a panel stays empty](#when-a-panel-stays-empty)

## Install without dashboards

In setup, untick everything on the **Dashboards** page. Your PC's readings are still collected and sent to InfluxDB. From a
terminal it is:

```powershell
.\install.ps1 -Dashboards None
```

Changed your mind? Tick dashboards at any time in the tray's **Settings**, on the **Dashboard** tab. It is also fine to keep
ours next to your own: updates change only the dashboards wintelefluxana made. To adapt one of ours, save a copy under
another name and change the copy.

## Connect your Grafana

With Grafana and InfluxDB on this PC (the local install), the data source is there already: choose **PC Metrics**.

With your own Grafana, add a data source of the type **InfluxDB**:

| Setting | InfluxDB 1.x | InfluxDB 2.x and 3.x |
|---|---|---|
| Query language | InfluxQL | InfluxQL |
| URL | `http://<server>:8086` | `http://<server>:8086` (3.x: usually port 8181) |
| Database | `pcmetrics` | the bucket or database, `pcmetrics` unless you chose another |
| Sign-in | a user that may only read | header `Authorization` with the value `Token <read token>` |

Use an account that can only read. [Create the database and credentials](installation.md#2-create-the-database-and-credentials-optional) shows how to make one.

## Find your PC's metrics

Every PC has different sensors, so the best list is your own. Open the tray's **Settings**, go to the **Dashboard** tab and
choose **Show this PC's metrics...**

![The list of a PC's metrics, with a search box and the query of the chosen line](images/metrics-list.png)

- **Search** by words in any order: `gpu temp`, `fan`, `12v`, `watt`.
- Choose a line to see its **query**, ready for a Grafana panel. **Copy query** puts it on the clipboard.
- **Save to a file...** writes the whole list, as a table for a spreadsheet (`.csv`) or as text (`.txt`).

The same from a terminal. Windows asks for administrator rights, because only administrators can read the install's files:

```powershell
& "$env:ProgramFiles\wintelefluxana\app\wintelefluxana.exe" metrics                      # the window
& "$env:ProgramFiles\wintelefluxana\app\wintelefluxana.exe" metrics --out .\metrics.csv  # only the file
```

The list comes from the last hardware scan. After you add or remove hardware, choose **Rescan hardware...** in the tray first.
**State** says when a sensor is turned off in the settings or had no value during the scan. The list can contain serial
numbers of drives, so look through it before you share it.

### How the data is organized

Almost every sensor is in one measurement, `wtf_sensor`, with the number in the field `value`. Tags say which sensor it is:

| Tag | Says | Example |
|---|---|---|
| `host` | which PC | `gaming-pc` |
| `component` | what kind of part | `cpu`, `gpu`, `board`, `dimm`, `drive` |
| `sensor` | which one of them | `gpu[0]` |
| `reading` | what is measured | `gpu_temperature` |
| `unit` | in which unit | `celsius`, `watt`, `rpm`, `mhz`, `percent` |
| others | which core, fan, rail ... | `coreIndex`, `header`, `rail` |

Windows' own numbers (`win_cpu`, `win_mem`, `win_disk` ...) and a few others have a measurement each, with many fields. In the
list, their query shows the fields there are. The [data guide](data-model.md#query-your-data) has the full reference.

## Your first panel

1. In the list of metrics, search `gpu temp`, choose the line with `gpu_temperature` under **Reading** and choose **Copy query**.
2. In Grafana choose **Dashboards > New > New dashboard**, add a visualization and choose your InfluxDB data source.
3. Switch the query editor to text (the pencil icon, **Switch to raw query**), and paste the query.
4. On the right, choose the panel type (**Time series** for a graph, **Stat** for one big number) and, under **Standard
   options > Unit**, the unit: Celsius, watt, RPM and so on.
5. Save the dashboard.

## Panels to copy

Replace `gaming-pc` with your PC's name, in exactly the spelling the list of metrics uses.

**GPU temperature now** (Stat, calculation **Last \***):

```sql
SELECT last("value") FROM "wtf_sensor" WHERE "host" = 'gaming-pc' AND "component" = 'gpu'
  AND "reading" = 'gpu_temperature' AND $timeFilter GROUP BY time($__interval), "sensor" fill(none)
```

**All fans in one graph** (Time series, alias `$tag_sensor $tag_reading $tag_header$tag_fan`):

```sql
SELECT mean("value") FROM "wtf_sensor" WHERE "host" = 'gaming-pc' AND "unit" = 'rpm'
  AND $timeFilter GROUP BY time($__interval), "sensor", "reading", "header", "fan" fill(null)
```

**Hottest moments of every temperature** (Time series, alias `$tag_sensor $tag_reading $tag_probe$tag_coreIndex`). Limits that a
sensor reports, such as a drive's critical temperature, are left out:

```sql
SELECT max("value") FROM "wtf_sensor" WHERE "host" = 'gaming-pc' AND "unit" = 'celsius'
  AND "reading" !~ /limit|critical|warning|resolution/
  AND $timeFilter GROUP BY time($__interval), "sensor", "reading", "probe", "coreIndex", "ccd" fill(null)
```

**Frame rate by game** (Time series, alias `$tag_process`):

```sql
SELECT mean("value") FROM "wtf_sensor" WHERE "host" = 'gaming-pc'
  AND "reading" = 'framerate_presented_avg' AND $timeFilter GROUP BY time($__interval), "process" fill(null)
```

**CPU temperature of all your PCs** (Time series, alias `$tag_host`):

```sql
SELECT mean("value") FROM "wtf_sensor" WHERE "reading" = 'cpu_package_temperature'
  AND $timeFilter GROUP BY time($__interval), "host" fill(null)
```

## Tips

- **Averages hide peaks.** A panel over a day has fewer points than there are readings, so each point covers minutes. `mean`
  shows the trend; use `max` for temperatures and power spikes, `min` for voltages and frame rates.
- **Keep gaps.** `fill(null)` leaves a hole where the PC was off or asleep. `fill(previous)` draws a line through it, as if the
  sensor had been read. In a graph, **Connect null values > Threshold** joins short gaps only.
- **Set a smallest interval.** In the panel's query options, set **Min interval** to your collection interval (`10s` unless you
  changed it). Without it, a close zoom shows dots instead of a line.
- **One dashboard for several PCs.** Under **Settings > Variables** add a query variable `host` with
  `SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"`, and write `"host" =~ /^$host$/` in the panels.
- **Filter by unit as well** when a query covers many sensors. It keeps volts and degrees out of the same graph.
- **Names are exact.** InfluxDB tells upper and lower case apart, in the PC's name too.
- **Group by what differs.** `GROUP BY "coreIndex"` gives a line for each core; without it you get the average of all cores.

To learn from a finished panel, open one of our dashboards, choose **Edit** in a panel's menu and read its query.

## When a panel stays empty

1. Choose a longer time range, such as the last 24 hours. Game readings exist only while a game runs.
2. Compare the PC's name and the tags with the query in the list of metrics, letter by letter.
3. Look at **State** in the list: the sensor may be turned off, or had no value.
4. Check that data arrives at all: the tray icon says so, and [Troubleshooting](troubleshooting.md) goes on from there.
