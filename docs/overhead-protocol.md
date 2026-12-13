# Gaming overhead: measurement protocol

[Back to performance](performance.md)

How to measure, on a physical gaming PC, whether wintelefluxana changes frame rates and what it
costs in CPU, memory and disk while a game runs. [Performance](performance.md) has the
measurements made so far. **No FPS measurement with and without collection has been made yet**:
until one is, no claim either way about FPS impact is supported. This protocol is for making one.

Run it only on a PC whose owner agreed to it: it stops and starts the collector and changes
settings between runs.

## What is measured

Every FPS number comes from an **independent frame capture**: the PresentMon console app
(the same Intel-signed build the installer pins, run by hand) or another frame-time tool that does
not depend on wintelefluxana. It has to measure the configurations where wintelefluxana's own
collection (and HWiNFO's PresentMon sensor) is off, so the tray's benchmarks cannot be the
measuring instrument.

From each run's frame times (milliseconds, one per presented frame), after the warm-up is cut:

| Metric | Definition |
|---|---|
| Average FPS | frames / total time = 1000 / mean frame time |
| 1% low FPS | 1000 / the 99th percentile frame time, with linear interpolation between the closest ranks (as `Compare-Benchmark.ps1`). State the definition: tools differ (some average the slowest 1% of frames instead) |
| 0.1% low FPS | 1000 / the 99.9th percentile frame time, same method |
| Frame-time percentiles | p50, p90, p99, p99.9 in ms, same method |
| Frame-time consistency | standard deviation of frame times, and stutters: frames longer than 2.5 times the median and longer than 25 ms (the definition `Compare-Benchmark.ps1` uses) |
| CPU | per process (HWiNFO64, telegraf, hwinfo-telegraf-plugin, influxd, grafana, the tray's powershell) and total: `\Process(*)\% Processor Time` / logical processors |
| Memory | private working set of the same processes |
| Disk | `\Process(*)\IO Write Bytes/sec` of the same processes; the local InfluxDB folder's size before and after the session |
| Database growth | bytes per hour of the InfluxDB data folder (`-Local`), or of the database on the server |

`Compare-Benchmark.ps1` computes the same statistics from a capture
([definitions](benchmarks.md#exact-or-sampled-fps)); a script of your own is fine, but use
one method for every run.

## Configurations

| ID | HWiNFO | Collector (Telegraf + plugin) | InfluxDB/Grafana | Tray | Frame capture | Dashboard open |
|---|---|---|---|---|---|---|
| **A0** | off | stopped | stopped | exited | off | no |
| **A1** | on (sensors only) | stopped | stopped | exited | off | no |
| **B** | on | running, remote InfluxDB | none on the PC | exited | off | no |
| **C** | on | running, `-Local` | running | exited | off | no |
| **D** | as C | as C | as C | running | off | no |
| **E** | as D | as D | as D | as D | wintelefluxana benchmark with `-FrameCapture` | no |
| **F** | as D | as D | as D | as D | off | Grafana open in a browser on the same PC, auto-refresh 10 s |

A0 is the baseline without any monitoring. A1 alone isolates HWiNFO's own cost, which any HWiNFO
user pays. B against A1 is what wintelefluxana's collection adds to HWiNFO; C against B is the cost
of the local database. D, E and F add one thing each. Not every pair needs to run; say which did.

How to switch, from an elevated PowerShell:

```powershell
Stop-Service wintelefluxana-telegraf                   # collector off (B -> A1)
Stop-ScheduledTask -TaskName 'wintelefluxana InfluxDB'  # local stack off (C -> B, for -Local installs)
Stop-ScheduledTask -TaskName 'wintelefluxana Grafana'
# ...and Start-Service / Start-ScheduledTask to switch back. Exit the tray from its menu (Exit).
```

Switching B and C on one PC means two installs (remote, then `-Local`): run all B sessions, then
upgrade or reinstall, then all C sessions. Note that this order cannot be randomized.

## Procedure

1. **Fix everything else.** Same game build, settings, resolution, driver, Windows build,
   power plan, background apps closed, Windows Update paused, overlay software off (or the same
   in every run). Note GPU and CPU clocks behaviour (boost settings unchanged; this protocol never
   changes overclocking or Afterburner settings).
2. **A repeatable scene.** The game's built-in benchmark, or a fixed route of 60 to 120 s. Do the
   same thing each run.
3. **Shaders.** Run the scene twice before measuring anything after a driver or game update, so
   shader compilation is not in a measured run. Note it if the game compiles shaders at launch.
4. **Warm-up.** After each switch, wait 5 minutes; run the scene once without measuring. Start
   measuring when the GPU temperature has been within 2 C for 2 minutes (HWiNFO, or the game's
   overlay when HWiNFO is off in A0).
5. **Order.** At least **5 measured runs per configuration**, in an alternating or randomized order
   (for example A1 B A1 B ... or a shuffled list written down before starting), never all runs of
   one configuration in a row: thermal drift and background tasks then look like a difference.
6. **Each run.** Start the frame capture and the counters together, run the scene, stop both. Cut
   the first 5 s of frames. Keep the raw files (CSV, `.blg`), named by run number and configuration.
7. **Record** per run: time, configuration, the metrics above, GPU temperature at start and end.

```powershell
# Counters for one run (adjust the duration to the scene); stop with Ctrl+C if the scene ends early.
$p = 'HWiNFO64', 'telegraf', 'hwinfo-telegraf-plugin', 'influxd', 'grafana', 'powershell'
Get-Counter -Counter ($p | ForEach-Object { "\Process($_)\% Processor Time"; "\Process($_)\Working Set - Private"; "\Process($_)\IO Write Bytes/sec" }) `
    -SampleInterval 1 -MaxSamples 120 -ErrorAction SilentlyContinue | Export-Counter -Path ".\run-$n-$cfg.blg"
```

## Analysis

- Per configuration: the mean and the standard deviation of each metric over its runs.
- Per pair: the difference of the means, and whether it is larger than the run-to-run spread
  (a 95% confidence interval of the difference, or a Welch t-test). With 5 runs each, a difference
  under about 1-2% is usually within the noise.
- Report: "B against A1: average FPS -0.4% (95% CI -1.3% to +0.5%, 6 runs each): no difference
  measurable at this precision", not "no FPS impact". A difference that is real but small is
  reported as measured.
- Give the PC (CPU, GPU, RAM, Windows build), the game and scene, the settings, HWiNFO's version,
  polling period and number of readings, wintelefluxana's version and `-HwinfoInterval`.

## Recording the result

Add the result to [performance](performance.md) with the date, the hardware, the configurations
that ran and the raw data's location. A result applies to that PC and that game; say so.
