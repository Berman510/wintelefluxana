# Which PC is this? Names and identity, for Windows and Linux

Status: approved on 2027-01-01.

## Today

Data is stored under the tag `host`, the PC's own name. Dashboards, folders, benchmarks and exports all select by it.

- Two PCs with the same name (every Steam Deck starts as `steamdeck`) mix their data, and nothing says so.
- A reinstalled PC continues its history only when it happens to get exactly the same name, capitals included.

## Solution

**The name stays the key; a hidden ID says whose name it is.** `host` keeps its meaning, so no stored data, dashboard or query changes, and
nobody's history splits. An ID in the tag itself would split every existing PC's history at the update.

1. **PC ID:** a random ID made at install, kept in the settings of the install. Nobody has to see it.
2. **Registration:** setup writes one point to a new measurement `wtf_pc`: tag `host`; fields `id`, `platform`, `os_name` (the PC's own name),
   `hardware` (below), `model` (CPU and GPU, for people to recognise it), `version`. Written again by every install, upgrade and rescan, and
   kept from expiring by the collector writing it once a day.
3. **Name taken:** when another ID has the name, setup proposes `steamdeck-7f3a` (the name and the start of the ID) and lets people type a
   better one, such as `deck-oled`. The system's own name is not changed.
4. **Hardware mark:** a keyed hash of the mainboard's or system's ID, with a random key stored in the same database. It recognises the same
   PC after a reinstall, and is useless for finding that PC anywhere else. It never leaves the user's own database, and exports leave it out.

## What setup does

| It finds | It does |
|---|---|
| its own ID | goes on with the same name |
| no ID here, the same hardware and platform in the database | asks: "This looks like **deck-oled**, last seen 3 days ago. Continue its history?" Yes is preselected. |
| the same hardware, another platform (Windows and SteamOS on one PC) | asks the same; "keep them apart" is preselected |
| the name registered by other hardware | proposes a new name; "this is that PC, with a new mainboard" continues the old one |
| the name has data but was never registered (from before this feature) | asks whether that is this PC; yes is preselected when its recorded CPU and GPU match |
| nothing | registers the name |

- **Continue** takes over the name and its ID. The old install, if it still runs somewhere, has the same ID: when values for that name arrived in
  the last 2 minutes from elsewhere, setup warns and does not continue by itself.
- **Later:** the same choice is in Settings ("Continue another PC's history..."). It works from then on. What was recorded meanwhile stays under
  the other name; it is not moved.
- **Unattended installs** never guess: they continue only for their own ID or the same hardware and platform, otherwise they stop with the
  option to give (`-PcName`, `-ContinuePc`; `--pc-name`, `--continue-pc`).

## Limits

- Setup can look only with a login that can read. With a login that can only write, it asks for the read login or uses Grafana's token; without
  either it says that it could not check.
- On Linux the system's ID can be read by root only, so the root part makes the mark. Without the root part, or on hardware with an empty or
  placeholder ID, setup lists the known PCs and lets people choose.
- A local database on the PC itself is lost with a reinstall unless it was backed up; then there is nothing to continue.

## Build

- **Shared:** the measurement in `docs/data-model.md`, and test cases in one JSON file that both setups must pass.
- **Windows:** `Get-WtfHostName` is the one place that gives the name; it returns the chosen name when there is one, and `telegraf.conf` gets it
  as `hostname`. Setup, settings window and console get the questions. A pull request of its own.
- **Linux:** part of setup (task 6 of [PLAN.md](PLAN.md)).
- **Upgrades:** an install from before registers its present name silently when nobody else has it.
