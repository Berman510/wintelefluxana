# Canvas overview: working checklist

State of the prototype, kept so that work can resume. Not a user document. The default dashboard stays as it is; no plugins.

Done before: artwork, kit, model, generator, settings file, preview, docs, 15 scenarios, tests.

Hardening round (started 2026-12-30). The brief's phases:

- [x] 1 Correctness: one list of conditions for queries and preview. A check is known only when every sensor it needs, that worked at
      the scan, has a current value (a silent drive, pin or GPU memory was "Healthy" before). PCIe link by card name, not by the source's number.
- [x] 2 Health: critical > warning > partly unknown > limited visibility > healthy; "Incomplete" and "No data" per part; telemetry apart
- [x] 3 Status card: the worst condition with sensor and value, the number of others, or why nothing can be said
- [x] 4 One typography table, larger secondary text, explanations in the docs
- [x] 5 Layouts: 36 made-up PCs and moments (tests/CanvasScenarios.psm1)
- [x] 6 WireView: pins of one moment, low load, even but overloaded pins, connector power is not board power
- [x] 7 Links: 32 links clicked in Grafana under a subpath (range, data source and GPU kept, Back works). The "other GPU" link was wrong;
      fixed and tested in the file, not clicked again.
- [x] 8 Game now / in the range / not known; benchmarks. "No game" is not claimed while LibreHardwareMonitor's collector reports errors.
- [x] 9 Sizes: 1536 (small), 1920, 2194, 2560 (normal), 3072, 3440 (large), 3840 (larger). Below about 1500 px drive names wrap. Windows' scaling
      was tried as the width a browser then has, not on a real scaled screen.
- [x] 10 Measured on a local Grafana 13.4.1 at 1920x1080, medians of three (full dashboard in brackets): drawn 1.1 s (1.3 s) after opening, 9 (24)
      requests and 54 (51) queries per refresh, memory 61 (65) MB, compact file 388 (273) KB. The full dashboard asks for its visible part only.
      Before this round: 36 queries, 315 elements, 365 KB; now 43 canvas queries, 329 elements. The canvas's queries take 45-150 ms together.
- [x] 11 `tests/Invoke-CanvasCheck.ps1`: own InfluxDB and Grafana, real queries and drawn text compared with the preview, about a minute
- [x] 12 Settings schema and migration documented; the customizer itself is not built (roadmap item 6)
- [x] 13 Identity line (WTFA, host, source, uptime)
- [x] 14 Documentation and recommendation: stays an optional prototype until it was seen on other hardware and Grafana 10-12
- [x] 15 Grafana folders and names: `WTFA` / one folder per PC / All PCs with a table of all PCs. Upgrade, repeat, edited and moved
      dashboards rehearsed on a local Grafana 13.4.1. Not tried: Grafana 10-12 for real, a file-provisioned alert folder.

Open: release notes have to name the new folder, the new dashboard names and that alert rule files must be made again. A local install (`-Local`)
keeps its dashboards without a folder. The installer does not make or send the canvas.

At release (not before): canvas pictures in the documentation and on the website, made from the simulated PCs (never a real
host name), with the preview line visible or a caption that says the data is an example. The website takes them through
`website/content.json` and its picture list.
