# Screenshots needed

[Back to the README](../README.md)

No screenshots are committed yet: they have to come from a running Grafana with real data, and
must not show anything private. Save them as PNG (about 1600 px wide, dark theme) in
`docs/images/`, then add them to the README and the pages listed below.

Before taking them: pick a host whose name you don't mind showing (or rename it with a Grafana
transformation), hide the **Last seen** and event-log panels if they show user names or file paths,
and make sure no drive serial numbers are visible in legends.

| File | What to show | Used in |
|---|---|---|
| `docs/images/dashboard-overview.png` | Overview row over a few hours with a game session (FPS, peaks, throttling bars) | README (top), dashboard guide |
| `docs/images/gaming.png` | Gaming row: FPS per game, frame time, CPU vs GPU bound | dashboard guide |
| `docs/images/pcie-health.png` | GPU row: PCIe link health panel with link speed and any classified recoveries | dashboard guide |
| `docs/images/wireview.png` | GPU power connector row (needs a WireView Pro II) | dashboard guide |
| `docs/images/collector-health.png` | Collector & pipeline health row, ideally across a short InfluxDB outage | dashboard guide, operations |
| `docs/images/benchmark-comparison.png` | Benchmark comparison dashboard with two sessions | benchmarks |
| `docs/images/incident-correlation.png` | A crash: red event marker lined up with a clock/voltage change, plus a blue change marker | dashboard guide, incidents |
| `docs/images/install-wizard.png` | `install.ps1` interactive menu (terminal) | installation |

A synthetic demo dataset (so screenshots never show a real PC) is listed under
[future ideas](roadmap.md#future-ideas).
