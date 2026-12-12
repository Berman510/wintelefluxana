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
| `docs/images/dashboard-overview.png` | Overview row over one hour of a game | README (top), dashboard guide, features | done (real PC) |
| `docs/images/gaming.png` | Gaming row: games in the range, FPS and frame time per game, CPU vs GPU bound | dashboard guide, features | done (real PC) |
| `docs/images/gpu.png` | GPU row around two GPU driver faults | dashboard guide | done (real PC) |
| `docs/images/cpu.png` | CPU row | dashboard guide | done (real PC) |
| `docs/images/memory.png` | System memory & DRAM row | dashboard guide | done (real PC) |
| `docs/images/wireview.png` | GPU power connector row (WireView Pro II) | dashboard guide | done (real PC) |
| `docs/images/case-display.png` | Wide case display at 1920x480 | dashboard guide | done (real PC) |
| `docs/images/pc-off-region.png` | The shaded region of a PC that was off after an unexpected shutdown | dashboard guide | done (real PC) |
| `docs/images/incident-overview.png`, `incident-events.png` | A real incident: GPU driver faults on the Overview row and in the event log | dashboard guide | done (real PC) |
| `docs/images/benchmark-sessions.png`, `benchmark-regions.png` | Benchmark sessions table; sessions as purple regions | benchmarks | done (real PC) |
| `docs/images/pcie-health.png` | PCIe link health panel: link speed and classified recoveries | dashboard guide | done |
| `docs/images/collector-health.png` | Collector & pipeline health across a staged 3-minute InfluxDB outage | dashboard guide | done |
| `docs/images/install-wizard.png`, `install-wizard-options.png`, `install-wizard-summary.png` | `install.ps1` wizard: first question, options, summary (terminal) | installation | done |
| `docs/images/benchmark-comparison.png` | `Compare-Benchmark.ps1` output for two sessions | benchmarks | needs two comparable sessions |

A synthetic demo dataset, so screenshots never show a real PC, is listed under
[future ideas](roadmap.md#future-ideas).
