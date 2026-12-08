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
| `docs/images/dashboard-overview.png` | Overview row over a 3DMark session | README (top), dashboard guide | done |
| `docs/images/gaming.png` | Gaming row: FPS per game, frame time, CPU vs GPU bound | dashboard guide | done |
| `docs/images/gpu.png` | GPU row (top part) | dashboard guide | done |
| `docs/images/pcie-health.png` | PCIe link health panel: link speed and classified recoveries | dashboard guide | done |
| `docs/images/collector-health.png` | Collector & pipeline health across a 3-minute InfluxDB outage | dashboard guide | done |
| `docs/images/install-wizard.png` | `install.ps1` interactive menu (terminal) | installation | done |
| `docs/images/wireview.png` | GPU power connector row | dashboard guide | needs a WireView Pro II |
| `docs/images/benchmark-comparison.png` | Benchmark comparison dashboard with two sessions | benchmarks | needs two `Start-Benchmark.ps1` sessions |
| `docs/images/incident-correlation.png` | A crash: red event marker next to a clock or voltage change, plus a blue change marker | dashboard guide, incidents | needs a real incident |

A synthetic demo dataset, so screenshots never show a real PC, is listed under
[future ideas](roadmap.md#future-ideas).
