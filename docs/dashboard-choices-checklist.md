# Choosing dashboards, the phone overview and the metrics list: working checklist

Design and state of the work, kept so that it can resume. Not a user document.

**Goal:** people choose which dashboards setup makes, one of them made for a phone, and people who build their own find every metric of their PC.

## Design

- **Dashboards:** `Canvas`, `Full`, `Phone`, `AllPCs` (only with your own Grafana), `Case` (layout: `-CaseDisplay`). New installs start with
  Canvas and Full. None is allowed: readings still go to InfluxDB.
- **One setting:** `install.ps1 -Dashboards <names>` (`None` for none), recorded as `settings.dashboards`. An install from before it keeps what it
  has: Full, Canvas with the 2.0 collector, AllPCs with its own Grafana, Case unless `caseDisplay` is `None`. `-CaseDisplay` given alone still adds or removes Case.
- **Setup:** the page "Dashboards" takes the place of "Case display", in the window and in the console wizard. The summary says so when none is chosen.
- **Settings window:** the same boxes in the tab Dashboard. "Opens first" offers what is ticked.
- **Unticked later:** removed from Grafana, unless it was edited there: then it stays and is no longer updated.
- **Links:** without Full, Canvas and Phone have no links to it. Canvas links to Phone only when Phone is made.
- **Full is always built**, since the list of sensors and panels to choose from comes from it; not chosen, it is neither kept nor sent.
- **Phone overview:** one Canvas panel 384 px wide in one column, the Canvas overview's queries, formats and states, and a temperature graph. 2.0
  collector and Grafana 11.6 or newer, as for the Canvas overview.
- **Metrics list:** every reading of the PC's hardware profile with its plain name, unit, tags and a query to paste. In a window from the
  settings ("Show this PC's metrics..."), with a button to save it, and as `wintelefluxana.exe metrics [--out <file>]`.
- **Guide:** `docs/own-dashboards.md`.

Approaches not taken: a reflowing Canvas (Grafana has no rule for the screen's width); only general queries in the docs (they cannot name a PC's own
sensors); a dashboard that lists metrics (of no use to those who want none of ours).

## Work

Pull request 1, dashboards:

- [x] 1 Which dashboards: one function for defaults, recorded installs and 1.x (`Dashboards.psm1`), with tests
- [x] 2 Phone overview generator, on the Canvas overview's model and queries; 36 made-up PCs, warning and missing states
- [x] 3 `install.ps1`, `rescan-hardware.ps1`, `import-dashboard.ps1`: make, send, record; home page and tray link
- [x] 4 Removing one that is no longer chosen (own Grafana and local), edited ones kept
- [x] 5 Setup window, settings window, console wizard, `Invoke-Setup.ps1`
- [x] 6 Docs, website content, screenshots from made-up data

Pull request 2, metrics:

- [x] 7 Metrics list: model, window, save, `metrics` command
- [ ] 8 Guide for own dashboards (written; its queries and all 439 of a real PC ran through Grafana on one server; the other InfluxDB versions not tried)

## Inputs to get right

- An upgrade from before the setting changes no one's dashboards.
- Nothing chosen on a local install: Grafana's home must not name a file that is not there.
- Only Phone or only Case chosen: what opens first exists.
- A dashboard edited in Grafana is never deleted.
- A PC without GPU, drives, fans or game readings gets a phone overview without empty cards.
