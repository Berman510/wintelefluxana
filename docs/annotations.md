# Change tracking and annotations

"It started after..." is the most useful sentence in a crash investigation. wintelefluxana records what changed on the PC
and draws it as a marker on every graph, next to the crashes and the sensor data.

There are two kinds of marker:

| Kind | Written by | Example |
|---|---|---|
| **detected** | Telegraf, every 10 minutes (`Watch-ConfigChanges.ps1`) | `GPU 0 driver changed: 591.44 -> 596.02` |
| **manual** | you (`Add-Annotation.ps1`) | `Raised the GPU power limit to 110%` |

Detected changes need no setup. The markers are blue. The **Configuration changes & notes** table on the dashboard lists
them, and an [incident report](incidents.md) lists those from the 7 days before.

## Adding your own notes

Anything the PC cannot detect, such as an overclock, a new cable or a reseated GPU, is worth a note. Write it when you make
the change. Run these from PowerShell as administrator, in the setup folder (`C:\Program Files\wintelefluxana\setup`):

```powershell
.\scripts\Add-Annotation.ps1 'Curve Optimizer -20 all cores' -Category overclock
.\scripts\Add-Annotation.ps1 'Reseated GPU power cable' -Text 'after black screen' -Category hardware
.\scripts\Add-Annotation.ps1 'Installed game patch 2.3' -Time '2026-12-08 19:30'
```

- The first value is the title. `-Text` adds detail.
- Without `-Time` the note is for now.
- Categories: `note` (default), `overclock`, `hardware`, `driver`, `gpu-driver`, `bios`, `memory`, `windows`, `software`,
  `game`, `incident`, `fix`, `power-limit`, `other`.

Connection details come from the install manifest and the installed Telegraf configuration, which only administrators can
read. Without an elevated PowerShell, pass `-InfluxUrl` and the credentials (see [troubleshooting](troubleshooting.md)).

## What is detected

| Category | Items |
|---|---|
| `gpu-driver` | GPU driver version (every GPU; NVIDIA through nvidia-smi, others through Windows) |
| `bios` | BIOS version and date, NVIDIA VBIOS |
| `hardware` | CPU model, motherboard model, GPU models |
| `memory` | number of modules, total size, configured speed (for example after enabling EXPO/XMP) |
| `power-limit` | NVIDIA power limit (W) |
| `windows` | Windows build (updates), hardware-accelerated GPU scheduling, power plan |
| `windows` | updates Windows Update installed (from the System log), at the time they were installed |
| `software` | HWiNFO and Telegraf versions; Microsoft Store app updates; programs installed, updated or removed |
| `defender` | Microsoft Defender's definitions: several a day, so only in the table, not on the graphs or in incident reports |

About programs:

- They come from the list Windows shows under installed apps: for the whole PC, and for people who are signed in.
- More than ten changes at once become one marker.
- An update made by a program itself is seen when it updates that list.
- Portable programs are not in the list.
- Games usually give no version there: installing or removing one is seen, a game patch is not.

The first run records a starting point without markers; after that each difference becomes one marker. The state is kept in
`C:\ProgramData\wintelefluxana\telegraf\config-state.json`.

**Privacy.** The watcher collects no serial numbers or user names; it does record the names and versions of installed
programs. Like all wintelefluxana data, its markers carry the computer name (the `host` tag).

## Turning detection off

The check runs inside the Telegraf service (PowerShell, every 10 minutes, with a 2-minute time limit). To turn it off, from
PowerShell as administrator:

```powershell
.\install.ps1 -Upgrade -NoConfigWatch            # off; remembered for later upgrades
.\install.ps1 -Upgrade -NoConfigWatch:$false     # on again
```

If you build the Telegraf configuration yourself, use `.\scripts\New-TelegrafConfig.ps1 -NoConfigWatch`.

To see what is recorded right now, or to test the check without writing anything:

```powershell
.\scripts\Watch-ConfigChanges.ps1 -Show                       # current snapshot
.\scripts\Watch-ConfigChanges.ps1 -LineProtocol -StatePath $env:TEMP\cfg.json   # what Telegraf would receive
```

## Data format

For people who write their own queries. Both kinds of marker are in the `wtf_annotation` measurement.

```
wtf_annotation,host=<pc>,category=gpu-driver,kind=detected title="GPU 0 driver changed",text="591.44 -> 596.02"
```

Tags: `host`, `category`, `kind` (`detected` or `manual`). Fields: `title`, `text`. To use the markers in your own
dashboards, query `SELECT "title", "text" FROM "wtf_annotation" WHERE $timeFilter`.
