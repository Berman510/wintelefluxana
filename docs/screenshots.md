# Screenshots

[Back to the README](../README.md)

Screenshots come from a running Grafana with real data, and must not show anything private. Save
them as PNG in `docs/images/`, about 1600 px wide, dark theme. Then add them to the README and the
pages listed below.

## How to take them

- **Browser window:**
  - about 1600 CSS px wide, at 100% zoom (Ctrl+0);
  - on a 150% scaled display, 2400 physical pixels: scale the image down to 1600 px afterwards.
- **URL:** add `&kiosk` to hide the Grafana top bar and the host picker.
- **Time range:**
  - use an absolute range (`from=` and `to=` in epoch milliseconds), so the link always shows the same data;
  - for a single panel, add `&viewPanel=<id>`.
- **Privacy:**
  - pick a host whose name you don't mind showing;
  - collapse the event-log row: it can show user names and file paths;
  - check that no drive serial numbers are visible in legends;
  - crop terminal screenshots so no user folder is visible.

## Status

| File | What it shows | Used in | Status |
|---|---|---|---|
| `docs/images/dashboard-overview.png` | Overview row over ten minutes with a game | README (top), dashboard guide, features | done (real PC, 2.0) |
| `docs/images/gaming.png` | Gaming row, with a benchmark as a region | dashboard guide, features | done (real PC, 2.0) |
| `docs/images/gpu.png` | GPU row around two GPU driver faults | dashboard guide | done (real PC, 1.x) |
| `docs/images/gpu-row.png` | GPU row | dashboard guide | done (real PC, 2.0) |
| `docs/images/cpu.png` | CPU row | dashboard guide | done (real PC, 2.0) |
| `docs/images/memory.png` | System memory & DRAM row | dashboard guide | done (real PC, 2.0) |
| `docs/images/wireview.png` | GPU power connector row (WireView Pro II) | dashboard guide | done (real PC, 2.0) |
| `docs/images/cooling.png` | Power delivery, motherboard & cooling row | dashboard guide | done (real PC, 2.0) |
| `docs/images/other-sensors.png` | First graphs of the All other sensors row, opened | dashboard guide | done (real PC, 2.0) |
| `docs/images/case-display.png` | Wide case display at 1920 wide, without the time picker | dashboard guide | done (real PC, 2.0) |
| `docs/images/setup-*.png` | The setup window; example data (`wintelefluxana.exe setup --snapshot <folder>`) | installation | done |
| `docs/images/settings-*.png` | The settings window: General, Sensors, Dashboard | installation | done (real PC, 2.0) |
| `docs/images/install-tour.png` | Setup, the tray menu and the Canvas overview in turn; an animated PNG made from the pictures in this table, 9 steps, 28 seconds | README | done (example data) |
| `docs/images/phone-overview.png` | The phone overview of a made-up PC (`New-CanvasDashboard.ps1 -Phone -Preview`) | Canvas overview | done (example data) |
| `docs/images/canvas-*.png` | The Canvas overview of a made-up PC: healthy, warnings, critical (`New-CanvasDashboard.ps1 -Preview`; readings from `tests/CanvasScenarios.psm1`) | Canvas overview | done (example data) |
| `docs/images/tray-menu.png`, `benchmark-which-game.png` | The tray menu and the question after a benchmark; example data (`wintelefluxana.exe tray --snapshot <folder>`) | tray icon, benchmarks | done |
| `docs/images/pc-off-region.png` | The shaded region of a PC that was off after an unexpected shutdown | dashboard guide | done (real PC, 1.x) |
| `docs/images/incident-overview.png`, `incident-events.png` | A real incident: GPU driver faults on the Overview row and in the event log | dashboard guide | done (real PC, 1.x) |
| `docs/images/benchmark-sessions.png`, `benchmark-regions.png` | Benchmark sessions table; sessions as purple regions | benchmarks | done (real PC, 1.x) |
| `docs/images/pcie-health.png` | PCIe link health panel: link speed and classified recoveries | dashboard guide | done (1.x) |
| `docs/images/collector-health.png` | Collector & pipeline health across a staged 3-minute InfluxDB outage | dashboard guide | done (1.x) |
| `docs/images/benchmark-comparison.png` | `Compare-Benchmark.ps1` output for two sessions | benchmarks | needs two comparable sessions |

A synthetic demo dataset, so screenshots never show a real PC, is listed under
[future ideas](roadmap.md#future-ideas).
