# PC names and identity: working checklist

State of the work, kept so that it can resume. Not a user document. The contract is in the
[data model](data-model.md#which-pc-is-this), its cases in `tests/fixtures/pc-identity.json`; a Linux setup implements the same.

**Goal:** two PCs with one name do not mix their data, and a reinstalled PC goes on with its history.

## Work (Windows)

- [x] 1 Contract: registration, hardware mark, names, decision, and the cases as data
- [x] 2 The decision as one function (`PcIdentity.psm1`); reading and writing for InfluxDB 1.x, 2.x and 3.x
- [x] 3 One name everywhere: `Get-WtfHostName`, `telegraf.conf`, benchmarks, exports, reports, notes, dashboards, compiled app
- [x] 4 Setup: console, `-PcName`, `-ContinuePc`, `-ListPcs`, setup window, settings window, upgrade, rescan, daily registration, uninstall
- [x] 5 Guides
- [x] 6 Review of the above: uninstall, unknown hardware, an ID that outlives a rollback, failed look-ups, how far back, the order in setup

## Open

- A real install, upgrade, rollback and uninstall with a chosen name (needs administrator rights: the lifecycle test does not cover it yet).
  With them: a first try that fails after it registered the PC, and a second one.
- The look-up through Grafana in the integration script (tried by hand with a temporary InfluxDB 1.x and Grafana; 2.x and 3.x not).
- Screenshots of the new page and of the **Database** tab.
- The Linux setup.

## For the release notes

- **PCs keep their history, and their names apart.** Setup recognises a PC after Windows was installed again and offers to continue its
  history. When another PC in your database has the same name, it suggests a name of its own instead of mixing the data.
  **Continue another PC's history...** in the settings window does the same later. An upgrade keeps the name a PC has and asks nothing,
  unless another PC registered that name first. With an account that can only write to InfluxDB, setup can check this only with one that can read.
- **Going back** to a version before this one: it stores the data under the PC's name in Windows again, also when a name was chosen.
