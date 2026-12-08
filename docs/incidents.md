# Incident reports

After a crash, freeze, black screen or unexpected reboot, one command collects everything
recorded around that time and writes a report:

```powershell
.\scripts\Get-IncidentReport.ps1 -Time '2026-12-08 21:14'                     # 15 min before, 5 after
.\scripts\Get-IncidentReport.ps1 -Time '2026-12-08 21:14' -Before 60 -After 10
.\scripts\Get-IncidentReport.ps1 -Start '2026-12-08 20:00' -End '2026-12-08 22:00'
.\scripts\Get-IncidentReport.ps1 -Time '2026-12-08 21:14' -Redact -Bundle      # to share
```

To find the time, look at the crash markers on the dashboard, or at Windows' Reliability Monitor
(`perfmon /rel`). The report goes to `output\incidents\` as Markdown and JSON.

## What it collects

- **Coverage:** how much of the window has data, and whether Windows restarted (uptime reset).
  When coverage is low, every conclusion is weaker, and the report says so first.
- **Windows events:** GPU driver faults and timeouts (nvlddmkm, amdkmdag, Display 4101), WHEA
  hardware errors, unexpected restarts (Kernel-Power 41, EventLog 6008), planned shutdowns
  (User32 1074), application crashes and hangs.
- **Measurements:**
  - peak temperatures: GPU core, hot spot, memory junction, CPU;
  - peak GPU power and its limit;
  - the lowest 12 V readings (motherboard and GPU);
  - commit charge and VRAM;
  - thermal throttling;
  - [PCIe recoveries](dashboard.md);
  - WireView pin currents, when present.
- **Changes:** [detected changes and your notes](annotations.md) from the 7 days before.

## Evidence and inference

Each finding has three parts:

- **Evidence:** what was measured, with times and values.
- **Inference:** what that is *consistent with*. It never says what *caused* the crash, because
  the data cannot prove that.
- **Next steps:** what to test to tell the possibilities apart.

The rules are deliberately conservative and documented in `scripts/Incident.psm1`. For example:

| Rule | Evidence needed |
|---|---|
| GPU driver fault or timeout | an nvlddmkm, amdkmdag or Display event |
| Hardware errors | a WHEA-Logger event |
| Unexpected restart | Kernel-Power 41 or EventLog 6008, or an uptime reset without a planned-shutdown event |
| 12 V rail below the ATX limit | a 12 V reading under 11.4 V (readings at 0 V are ignored as sensor gaps) |
| Temperature at its limit | GPU at its slowdown temperature, hot spot or memory junction at 100 C or above, CPU at 95 C or above |
| Commit charge nearly exhausted | 95% or more of the commit limit |
| PCIe recoveries under load | recoveries the classifier marked as under load |

"No anomaly found" is a real result. It means the cause is probably outside what is monitored
(a game bug, a mod, the network), or it fell between samples.

## Sharing a report

`-Redact` removes:

- the computer name and your user name;
- user names in file paths;
- e-mail and IP addresses;
- GPU UUIDs.

`-Bundle` adds a ZIP with the report and a CSV of the events.

Read the report before posting it anyway: event messages from third-party software can contain
anything.
