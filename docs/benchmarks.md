# Benchmark sessions

A benchmark session is a named, timed run with its results stored. "Did the new driver help?"
or "did the undervolt cost performance?" then becomes a comparison of two sessions instead of a
guess. Use a game's built-in benchmark or a fixed route.

## Running one

```powershell
# 70 s session, sampled FPS from HWiNFO (no extra tools)
.\scripts\Start-Benchmark.ps1 -Name 'Cyberpunk built-in, RT Overdrive' -Game Cyberpunk2077 -DurationSeconds 70 -DelaySeconds 10

# Open-ended: start, play, then stop
.\scripts\Start-Benchmark.ps1 -Name 'Starfield New Atlantis walk' -Notes 'driver 596.02'
.\scripts\Stop-Benchmark.ps1
```

- `-DelaySeconds` gives you time to switch to the game before the timer starts.
- `-Notes` records what is being tested, for example a driver version or a setting.
- `-NoInflux` keeps the session on this PC only.

Each session stores:

- its results;
- a snapshot of the PC's configuration (driver, BIOS, power limit, memory speed and so on, as in
  [change tracking](annotations.md));
- its start and end times.

Sessions are kept in `%LOCALAPPDATA%\wintelefluxana\benchmarks\<id>\session.json`. They are also
written to InfluxDB (`wtf_benchmark`), so they show as markers on the dashboard.

## Exact or sampled FPS

| | Sampled (default) | Exact (`-PresentMonPath`) |
|---|---|---|
| Source | HWiNFO's PresentMon sensor, one value per second | Intel PresentMon capture of every frame |
| Extra tools | none | [PresentMon](https://github.com/GameTechDev/PresentMon/releases) console app (2.x) |
| Values | `sampled_fps_avg`, `sampled_fps_1pct_low` | `fps_avg`, `fps_1pct_low`, `fps_01pct_low`, frame-time percentiles, stutters |
| Good for | trends, big differences | small differences, stutter |

```powershell
.\scripts\Start-Benchmark.ps1 -Name 'CP2077' -Game Cyberpunk2077 -PresentMonPath C:\Tools\PresentMon.exe -DurationSeconds 70
```

PresentMon is not bundled or downloaded; use the official signed build. The script warns when
the file is not validly signed. It captures only the named game, and the CSV is kept with the
session.

Definitions, from per-frame times:

- **fps_avg:** frames divided by total time. This is not the average of per-frame FPS.
- **fps_1pct_low:** 1000 / the 99th-percentile frame time. **fps_01pct_low** uses the 99.9th.
- **stutters:** frames longer than 2.5 times the median and longer than 25 ms.

## Telemetry recorded with every session

These come from InfluxDB for the session window:

- GPU temperature (average and maximum), hot spot, power (average and maximum), clock and load;
- CPU temperature and power;
- peak memory use.

`coverage_pct` shows how much of the window had data. Below 90%, the session is flagged, because
its averages may be misleading.

## Listing and comparing

```powershell
.\scripts\Get-Benchmark.ps1                       # all sessions
.\scripts\Get-Benchmark.ps1 -Id latest -Detail    # results and configuration
.\scripts\Get-Benchmark.ps1 -OutFile sessions.csv # or .json

.\scripts\Compare-Benchmark.ps1 -Baseline 20261201-2030 -Candidate latest
.\scripts\Compare-Benchmark.ps1 -Baseline 20261201-2030 -Candidate latest -OutFile compare.md   # .md, .csv, .json
```

Ids can be shortened to any unique prefix. The comparison shows every metric with its change,
and whether that is **better**, **worse** or **same (within noise)**. It also lists the
configuration differences between the two runs.

Run-to-run variation of game benchmarks is usually 1-3%, so the noise threshold is 2%
(`-NoisePct`). Repeat each side two or three times before drawing conclusions from a small
difference. Keep everything else the same: resolution, settings, background apps, and a similar
room temperature.

The comparison warns when:

- one session is exact and the other sampled;
- the benchmarks have different names;
- a session has incomplete telemetry.

## Data format

```
wtf_benchmark,host=<pc>,benchmark=<name>,session=<id>,status=started text="Benchmark started: <name>"
wtf_benchmark,host=<pc>,benchmark=<name>,session=<id>,status=completed text="...",fps_avg=...,gpu_temp_max_c=...,...
```
