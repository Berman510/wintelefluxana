# Sensor mapping (1.x to 2.0)

The mapping from each 1.x HWiNFO sensor and reading name to the 2.0 source-neutral schema, one of
the phase 2 deliverables of the [2.0 plan](roadmap.md). 1.x stores HWiNFO data in the Telegraf
measurement `hwinfo`, keyed by the sensor and reading names HWiNFO reports, with the reading type
as the field; 2.0 replaces those names with one schema (component, sensor, reading, unit, tags) so
dashboards, alerts, benchmarks and the case display do not care which source runs. The schema is
`src/app/Wtf.Core/CanonicalModel.cs`; the design rationale lives in the roadmap, not here.

Generated 2026-12-14 from `examples/hardware-profile.json`, the reference machine's profile
("MY-GAMING-PC": AMD Ryzen 7 9850X3D, an NVIDIA GeForce RTX 5090 plus an AMD Radeon iGPU, an ASUS
ROG STRIX B850-F GAMING WIFI board, two G.Skill DDR5 DIMMs, a Samsung SSD 980 PRO 2TB, Intel I226-V
and MediaTek MT7925 network adapters, an Aqua Computer Octo). Its 422 readings were mapped by the
same `Wtf.Core.HwinfoMapper` the 2.0 collector uses, so every row below is what the mapper
produces, not a hand transcription. A different machine yields the same table structure with its
own sensor names; the rules below are what the mapper applies.

## How to read the mapping

- One row per 1.x reading. **1.x reading** is the name HWiNFO reports, exactly; **type** is the
  reading family (temp, volt, fan, clock, usage, power, current, other), the field 1.x stores it
  under; **1.x unit** is the unit HWiNFO reports.
- **2.0 reading** is the canonical quantity the mapper resolves; **2.0 unit** is the canonical
  unit; **tags** lists the tags that vary within the row, `–` meaning none.
- Tags constant across a sensor are stated once above its table (for example `cpuIndex=0`); the
  per-row column repeats only what differs.
- A reading's identity across sources is its `MetricKey`: component, sensor, quantity and the
  sorted non-empty tags (`CanonicalReading.MetricKey`). Readings with the same `MetricKey` are the
  same physical quantity whether LHM or HWiNFO reported them. This document covers the HWiNFO
  side; `Wtf.Core.LhmMapper` resolves LHM readings onto the same keys.
- Each GPU, drive and board sensor has its own subsection, per the roadmap's phase 2 requirement.

## Mapping rules

Component detection works on the sensor name, using the same patterns as the 1.x hardware profile
builder, so a reading 1.x grouped one way lands in the same 2.0 component:

| Sensor name | 2.0 component | Sensor | Tags |
|---|---|---|---|
| `CPU [#N] …` | Cpu | `cpu` | `cpuIndex=N` |
| `dGPU [#N] …`, `iGPU [#N] …`, `GPU [#N] …` | Gpu | `gpu[N]` | `gpuIndex=N`; `gpuKind` is `integrated` for `iGPU`, else `discrete` |
| `DDR5 DIMM [#S] …` | Dimm | `dimm[S]` | `dimmSlot=S` |
| `Drive: …`, `S.M.A.R.T.: …` | Drive | `drive[<id>]` | `driveId` from the trailing `[…]` (for example `C:`) |
| `System: …` | System | `system` | – |
| `Memory Timings` | Memory | `memory` | – |
| `Network: …` | Network | `nic[<adapter>]` | `nicName` is the text after the last ` - ` |
| `PresentMon [<process>]` | Other | `other[presentmon_<process>]` | `process` |
| ending in a board chip: `(Nuvoton …)`, `(ITE …)`, `(Fintek …)`, `(NCT…)`, `(IT####)`, `(F#####)`, `(AMD Chipset …)` | Board | `board` | – |
| starting with a known add-on vendor (Aqua Computer, Corsair Link, Aqua Suite, MoRus, Hardware Info) | Addon | `addon[<name>]` | `addonVendor` |
| anything else | Other | `other[<normalised name>]` | – |

- Readings named `Core N …` carry `coreIndex=N`; HWiNFO counts cores 0-based and the index is kept
  as-is (LHM's 1-based indices are normalised by its own mapper).
- Units classify from the reading type and unit into the canonical unit set. Data sizes convert to
  bytes (MB/s becomes B/s, MB becomes B) so the same quantity reported in different units by
  different sources compares equal — the memory GB-versus-MB case the roadmap lists. `Yes/No` flags
  and multipliers (`x`) become counts.
- The canonical quantity resolves from component, family and name
  (`Wtf.Core.CanonicalQuantity`). Curated seeds cover the quantities the phase 1 comparison
  already matched; a reading with no rule keeps its normalised source name (lower-cased, runs of
  non-alphanumerics folded to `_`) rather than guessing. On the reference machine 152 of the 422
  readings use such a name; they are recognisable in the tables because the 2.0 reading equals the
  normalised 1.x name.

## CPU

### `CPU [#0]: AMD Ryzen 7 9850X3D`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Average Effective Clock | clock | MHz | cpu_clock | MHz | – |
| Bus Clock | clock | MHz | cpu_bus_clock | MHz | – |
| Core 0 Clock (perf #2) | clock | MHz | cpu_core_clock | MHz | coreIndex=0 |
| Core 0 Ratio | other | x | core_0_ratio | count | coreIndex=0 |
| Core 0 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=0 |
| Core 0 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=0 |
| Core 0 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 VID | volt | V | cpu_voltage | V | coreIndex=0 |
| Core 1 Clock (perf #1) | clock | MHz | cpu_core_clock | MHz | coreIndex=1 |
| Core 1 Ratio | other | x | core_1_ratio | count | coreIndex=1 |
| Core 1 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=1 |
| Core 1 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=1 |
| Core 1 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 VID | volt | V | cpu_voltage | V | coreIndex=1 |
| Core 2 Clock (perf #5) | clock | MHz | cpu_core_clock | MHz | coreIndex=2 |
| Core 2 Ratio | other | x | core_2_ratio | count | coreIndex=2 |
| Core 2 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=2 |
| Core 2 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=2 |
| Core 2 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 VID | volt | V | cpu_voltage | V | coreIndex=2 |
| Core 3 Clock (perf #1) | clock | MHz | cpu_core_clock | MHz | coreIndex=3 |
| Core 3 Ratio | other | x | core_3_ratio | count | coreIndex=3 |
| Core 3 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=3 |
| Core 3 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=3 |
| Core 3 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 VID | volt | V | cpu_voltage | V | coreIndex=3 |
| Core 4 Clock (perf #3) | clock | MHz | cpu_core_clock | MHz | coreIndex=4 |
| Core 4 Ratio | other | x | core_4_ratio | count | coreIndex=4 |
| Core 4 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=4 |
| Core 4 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=4 |
| Core 4 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 VID | volt | V | cpu_voltage | V | coreIndex=4 |
| Core 5 Clock (perf #4) | clock | MHz | cpu_core_clock | MHz | coreIndex=5 |
| Core 5 Ratio | other | x | core_5_ratio | count | coreIndex=5 |
| Core 5 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=5 |
| Core 5 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=5 |
| Core 5 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 VID | volt | V | cpu_voltage | V | coreIndex=5 |
| Core 6 Clock (perf #7) | clock | MHz | cpu_core_clock | MHz | coreIndex=6 |
| Core 6 Ratio | other | x | core_6_ratio | count | coreIndex=6 |
| Core 6 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=6 |
| Core 6 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=6 |
| Core 6 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 VID | volt | V | cpu_voltage | V | coreIndex=6 |
| Core 7 Clock (perf #6) | clock | MHz | cpu_core_clock | MHz | coreIndex=7 |
| Core 7 Ratio | other | x | core_7_ratio | count | coreIndex=7 |
| Core 7 T0 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=7 |
| Core 7 T0 Usage | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 T0 Utility | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 T1 Effective Clock | clock | MHz | cpu_core_clock | MHz | coreIndex=7 |
| Core 7 T1 Usage | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 T1 Utility | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 VID | volt | V | cpu_voltage | V | coreIndex=7 |
| Max CPU/Thread Usage | usage | % | cpu_usage | % | – |
| Total CPU Usage | usage | % | cpu_total_usage | % | – |
| Total CPU Utility | usage | % | cpu_total_usage | % | – |

### `CPU [#0]: AMD Ryzen 7 9850X3D: C-State Residency`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Core 0 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 0 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=0 |
| Core 1 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 1 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=1 |
| Core 2 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 2 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=2 |
| Core 3 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 3 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=3 |
| Core 4 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 4 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=4 |
| Core 5 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 5 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=5 |
| Core 6 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 6 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=6 |
| Core 7 C0 Residency | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 C1 Residency | usage | % | cpu_core_usage | % | coreIndex=7 |
| Core 7 C6 Residency | usage | % | cpu_core_usage | % | coreIndex=7 |
| Package C6 Residency | usage | % | cpu_usage | % | – |

### `CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Average Active Core Count | other |  | average_active_core_count | – | – |
| Core 0 Power | power | W | cpu_package_power | W | coreIndex=0 |
| Core 1 Power | power | W | cpu_package_power | W | coreIndex=1 |
| Core 2 Power | power | W | cpu_package_power | W | coreIndex=2 |
| Core 3 Power | power | W | cpu_package_power | W | coreIndex=3 |
| Core 4 Power | power | W | cpu_package_power | W | coreIndex=4 |
| Core 5 Power | power | W | cpu_package_power | W | coreIndex=5 |
| Core 6 Power | power | W | cpu_package_power | W | coreIndex=6 |
| Core 7 Power | power | W | cpu_package_power | W | coreIndex=7 |
| Core+SoC+MISC Power (SVI3 TFN) | power | W | cpu_package_power | W | – |
| Core0 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=0 |
| Core1 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=1 |
| Core2 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=2 |
| Core3 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=3 |
| Core4 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=4 |
| Core5 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=5 |
| Core6 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=6 |
| Core7 (CCD1) | temp | °C | cpu_core_temperature | °C | coreIndex=7 |
| CPU (Tctl/Tdie) | temp | °C | cpu_package_temperature | °C | – |
| CPU CCD1 (Tdie) | temp | °C | cpu_package_temperature | °C | – |
| CPU Core Current (SVI3 TFN) | current | A | cpu_current | A | – |
| CPU Core Power (SVI3 TFN) | power | W | cpu_package_power | W | – |
| CPU Die (average) | temp | °C | cpu_package_temperature | °C | – |
| CPU EDC | current | A | cpu_current | A | – |
| CPU EDC Limit | usage | % | cpu_usage | % | – |
| CPU IOD Average | temp | °C | cpu_temperature | °C | – |
| CPU IOD Hotspot | temp | °C | cpu_temperature | °C | – |
| CPU Package Power | power | W | cpu_package_power | W | – |
| CPU PPT | power | W | cpu_package_power | W | – |
| CPU PPT FAST Limit | usage | % | cpu_usage | % | – |
| CPU PPT Limit | usage | % | cpu_usage | % | – |
| CPU SoC Power (SVI3 TFN) | power | W | cpu_package_power | W | – |
| CPU TDC | current | A | cpu_current | A | – |
| CPU TDC Limit | usage | % | cpu_usage | % | – |
| CPU VDD_MISC Voltage (SVI3 TFN) | volt | V | cpu_voltage | V | – |
| CPU VDD_MISC VRM (SVI3 TFN) | temp | °C | cpu_temperature | °C | – |
| CPU VDDCR_SOC Voltage (SVI3 TFN) | volt | V | cpu_voltage | V | – |
| CPU VDDCR_SOC VRM (SVI3 TFN) | temp | °C | cpu_temperature | °C | – |
| CPU VDDCR_VDD Voltage (SVI3 TFN) | volt | V | cpu_voltage | V | – |
| CPU VDDCR_VDD VRM (SVI3 TFN) | temp | °C | cpu_temperature | °C | – |
| DRAM Read Bandwidth | other | GB/s | dram_read_bandwidth | B/s | – |
| DRAM Write Bandwidth | other | GB/s | dram_write_bandwidth | B/s | – |
| Frequency Limit - Global | clock | MHz | cpu_clock | MHz | – |
| Infinity Fabric Clock (FCLK) | clock | MHz | cpu_clock | MHz | – |
| L3 Cache (CCD1) | temp | °C | cpu_temperature | °C | – |
| L3 Cache (CCD1) | clock | MHz | cpu_clock | MHz | – |
| Memory Controller Clock (UCLK) | clock | MHz | cpu_clock | MHz | – |
| MISC Current (SVI3 TFN) | current | A | cpu_current | A | – |
| SoC Current (SVI3 TFN) | current | A | cpu_current | A | – |
| Thermal Limit | usage | % | cpu_usage | % | – |
| Thermal Throttling (HTC) | other | Yes/No | thermal_throttling_htc | count | – |
| Thermal Throttling (PROCHOT CPU) | other | Yes/No | thermal_throttling_prochot_cpu | count | – |
| Thermal Throttling (PROCHOT EXT) | other | Yes/No | thermal_throttling_prochot_ext | count | – |

## GPU

### `dGPU [#0]: NVIDIA GeForce RTX 5090`

2.0 sensor `gpu[0]`, fixed tags `gpuIndex=0`, `gpuKind=discrete`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Bad DLLP Count | other |  | bad_dllp_count | – | – |
| Bad TLP Count | other |  | bad_tlp_count | – | – |
| Correctable Error Count | other |  | correctable_error_count | – | – |
| Fatal Error Count | other |  | fatal_error_count | – | – |
| GPU 12VHPWR Power | power | W | gpu_power | W | – |
| GPU 12VHPWR Voltage | volt | V | gpu_voltage | V | – |
| GPU Bus Load | usage | % | gpu_usage | % | – |
| GPU Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Clock (measured) | clock | MHz | gpu_core_clock | MHz | – |
| GPU Core (NVVDD) Input Power (sum) | power | W | gpu_power | W | – |
| GPU Core (NVVDD) Output Power | power | W | gpu_power | W | – |
| GPU Core (NVVDD) Output Power | power | W | gpu_power | W | – |
| GPU Core Load | usage | % | gpu_usage | % | – |
| GPU Core Voltage | volt | V | gpu_voltage | V | – |
| GPU Crossbar Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Crossbar Clock (measured) | clock | MHz | gpu_core_clock | MHz | – |
| GPU D3D Memory Dedicated | other | MB | gpu_d3d_memory_dedicated | B | – |
| GPU D3D Memory Dynamic | other | MB | gpu_d3d_memory_dynamic | B | – |
| GPU D3D Usage | usage | % | gpu_usage | % | – |
| GPU Effective Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Fan1 | other | % | gpu_fan1 | % | – |
| GPU Fan1 | fan | RPM | gpu_fan_speed | RPM | – |
| GPU Fan2 | other | % | gpu_fan2 | % | – |
| GPU Fan2 | fan | RPM | gpu_fan_speed | RPM | – |
| GPU Hot Spot Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory A0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory A1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory Allocated | other | MB | gpu_memory_allocated | B | – |
| GPU Memory Available | other | MB | gpu_memory_available | B | – |
| GPU Memory B0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory B1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory C0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory C1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Memory Clock (measured) | clock | MHz | gpu_core_clock | MHz | – |
| GPU Memory Controller Load | usage | % | gpu_usage | % | – |
| GPU Memory D0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory D1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory E0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory E1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory F0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory F1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory G0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory G1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory H0 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory H1 Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory Junction Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Memory Usage | usage | % | gpu_usage | % | – |
| GPU Misc0 Input Power (sum) | power | W | gpu_power | W | – |
| GPU MSVDD Input Power (sum) | power | W | gpu_power | W | – |
| GPU MSVDD Output Power | power | W | gpu_power | W | – |
| GPU MSVDD Output Voltage | volt | V | gpu_voltage | V | – |
| GPU PCIe +12V Input Power | power | W | gpu_power | W | – |
| GPU PCIe +12V Input Voltage | volt | V | gpu_voltage | V | – |
| GPU Power | power | W | gpu_power | W | – |
| GPU Power Limit (max) | power | W | gpu_power | W | – |
| GPU Power Limit (rated) | power | W | gpu_power | W | – |
| GPU System Domain Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Total Core Input Power (sum) | power | W | gpu_power | W | – |
| GPU Total Core Output Power (sum) | power | W | gpu_power | W | – |
| GPU Video Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Video Decode 0 Usage | usage | % | gpu_usage | % | – |
| GPU Video Decode 1 Usage | usage | % | gpu_usage | % | – |
| GPU Video Encode 0 Usage | usage | % | gpu_usage | % | – |
| GPU Video Encode 1 Usage | usage | % | gpu_usage | % | – |
| GPU Video Encode 2 Usage | usage | % | gpu_usage | % | – |
| GPU Video Engine Load | usage | % | gpu_usage | % | – |
| GPU VR Usage | usage | % | gpu_usage | % | – |
| LCRC Error Count | other |  | lcrc_error_count | – | – |
| NAKs Received Count | other |  | naks_received_count | – | – |
| NAKs Sent Count | other |  | naks_sent_count | – | – |
| Non-Fatal Error Count | other |  | non_fatal_error_count | – | – |
| PCIe Lane 0 Errors | other |  | pcie_lane_0_errors | – | – |
| PCIe Lane 1 Errors | other |  | pcie_lane_1_errors | – | – |
| PCIe Lane 10 Errors | other |  | pcie_lane_10_errors | – | – |
| PCIe Lane 11 Errors | other |  | pcie_lane_11_errors | – | – |
| PCIe Lane 12 Errors | other |  | pcie_lane_12_errors | – | – |
| PCIe Lane 13 Errors | other |  | pcie_lane_13_errors | – | – |
| PCIe Lane 14 Errors | other |  | pcie_lane_14_errors | – | – |
| PCIe Lane 15 Errors | other |  | pcie_lane_15_errors | – | – |
| PCIe Lane 2 Errors | other |  | pcie_lane_2_errors | – | – |
| PCIe Lane 3 Errors | other |  | pcie_lane_3_errors | – | – |
| PCIe Lane 4 Errors | other |  | pcie_lane_4_errors | – | – |
| PCIe Lane 5 Errors | other |  | pcie_lane_5_errors | – | – |
| PCIe Lane 6 Errors | other |  | pcie_lane_6_errors | – | – |
| PCIe Lane 7 Errors | other |  | pcie_lane_7_errors | – | – |
| PCIe Lane 8 Errors | other |  | pcie_lane_8_errors | – | – |
| PCIe Lane 9 Errors | other |  | pcie_lane_9_errors | – | – |
| PCIe Link Speed | other | GT/s | pcie_link_speed | count | – |
| Performance Limit - Max Operating Voltage | other | Yes/No | performance_limit_max_operating_voltage | count | – |
| Performance Limit - Power | other | Yes/No | performance_limit_power | count | – |
| Performance Limit - Reliability Voltage | other | Yes/No | performance_limit_reliability_voltage | count | – |
| Performance Limit - SLI GPUBoost Sync | other | Yes/No | performance_limit_sli_gpuboost_sync | count | – |
| Performance Limit - Thermal | other | Yes/No | performance_limit_thermal | count | – |
| Performance Limit - Utilization | other | Yes/No | performance_limit_utilization | count | – |
| Receiver Errors | other |  | receiver_errors | – | – |
| Recovery Count | other |  | recovery_count | – | – |
| Replay Count | other |  | replay_count | – | – |
| Replay Rollover Count | other |  | replay_rollover_count | – | – |
| Total GPU Power (normalized) [% of TDP] | other | % | total_gpu_power_normalized_of_tdp | % | – |
| Total GPU Power [% of TDP] | other | % | total_gpu_power_of_tdp | % | – |
| Unsupported Request Count | other |  | unsupported_request_count | – | – |

### `iGPU [#1]: AMD Radeon`

2.0 sensor `gpu[1]`, fixed tags `gpuIndex=1`, `gpuKind=integrated`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| GPU Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Clock (Effective) | clock | MHz | gpu_core_clock | MHz | – |
| GPU Computing (Compute 0) Usage | usage | % | gpu_usage | % | – |
| GPU Computing (Compute 1) Usage | usage | % | gpu_usage | % | – |
| GPU Computing (High Priority Compute) Usage | usage | % | gpu_usage | % | – |
| GPU Core Power (VDDCR_GFX) | power | W | gpu_power | W | – |
| GPU Core Voltage (VDDCR_GFX) | volt | V | gpu_voltage | V | – |
| GPU D3D Memory Dedicated | other | MB | gpu_d3d_memory_dedicated | B | – |
| GPU D3D Memory Dynamic | other | MB | gpu_d3d_memory_dynamic | B | – |
| GPU D3D Usage | usage | % | gpu_usage | % | – |
| GPU Memory Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Memory Usage | other | MB | gpu_memory_usage | B | – |
| GPU SoC Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Utilization | usage | % | gpu_usage | % | – |
| GPU VCN Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Video Decode 0 Usage | usage | % | gpu_usage | % | – |
| GPU Video Decode 1 Usage | usage | % | gpu_usage | % | – |
| PCIe Link Speed | other | GT/s | pcie_link_speed | count | – |
| Throttle Reason - Current | other | Yes/No | throttle_reason_current | count | – |
| Throttle Reason - Power | other | Yes/No | throttle_reason_power | count | – |
| Throttle Reason - Thermal | other | Yes/No | throttle_reason_thermal | count | – |

## Board (Super I/O)

### `ASUS ROG STRIX B850-F GAMING WIFI (AMD Chipset)`

2.0 sensor `board`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Chipset 1 (xHCI) | temp | °C | board_temperature | °C | – |

### `ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)`

2.0 sensor `board`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| +12V | volt | V | board_voltage | V | – |
| +5V | volt | V | board_voltage | V | – |
| 1.8V Standby | volt | V | board_voltage | V | – |
| 3VCC | volt | V | board_voltage | V | – |
| 3VSB | volt | V | board_voltage | V | – |
| AVSB | volt | V | board_voltage | V | – |
| CPU | temp | °C | board_temperature | °C | – |
| CPU | fan | RPM | board_fan_speed | RPM | – |
| CPU Package | temp | °C | board_temperature | °C | – |
| CPU SOC | volt | V | board_voltage | V | – |
| CPU VDDIO / MC | volt | V | board_voltage | V | – |
| CPU_OPT | fan | RPM | board_fan_speed | RPM | – |
| Motherboard | temp | °C | board_temperature | °C | – |
| VBAT | volt | V | board_voltage | V | – |
| Vcore | volt | V | board_voltage | V | – |
| VHIF | volt | V | board_voltage | V | – |
| VIN12 | volt | V | board_voltage | V | – |
| VIN13 | volt | V | board_voltage | V | – |
| VIN14 | volt | V | board_voltage | V | – |
| VIN3 | volt | V | board_voltage | V | – |
| VIN4 | volt | V | board_voltage | V | – |
| VIN7 | volt | V | board_voltage | V | – |
| VIN8 | volt | V | board_voltage | V | – |
| VIN9 | volt | V | board_voltage | V | – |
| VMISC | volt | V | board_voltage | V | – |
| VRM | temp | °C | board_temperature | °C | – |
| VTT | volt | V | board_voltage | V | – |

## Memory

### `Memory Timings`

2.0 sensor `memory`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Command Rate | other | T | command_rate | count | – |
| Memory Clock | clock | MHz | memory_clock | MHz | – |
| Memory Clock Ratio | other | x | memory_clock_ratio | count | – |
| Tcas | other | T | tcas | count | – |
| Tras | other | T | tras | count | – |
| Trc | other | T | trc | count | – |
| Trcd | other | T | trcd | count | – |
| Trfc | other | T | trfc | count | – |
| Trp | other | T | trp | count | – |

## DIMM

### `DDR5 DIMM [#1]: G.Skill F5-6000J3636F16G (P0 CHANNEL A/DIMM 1)`

2.0 sensor `dimm[1]`, fixed tags `dimmSlot=1`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| 1.0V VOUT Voltage | volt | V | memory_voltage | V | – |
| 1.8V VOUT Voltage | volt | V | memory_voltage | V | – |
| PMIC High Temperature | other | Yes/No | pmic_high_temperature | count | – |
| PMIC Over Voltage | other | Yes/No | pmic_over_voltage | count | – |
| PMIC Under Voltage | other | Yes/No | pmic_under_voltage | count | – |
| SPD Hub Temperature | temp | °C | memory_temperature | °C | – |
| Total Power | power | W | memory_power | W | – |
| VDD (SWA) Voltage | volt | V | memory_voltage | V | – |
| VDDQ (SWB) Voltage | volt | V | memory_voltage | V | – |
| VIN Voltage | volt | V | memory_voltage | V | – |
| VPP (SWC) Voltage | volt | V | memory_voltage | V | – |

### `DDR5 DIMM [#3]: G.Skill F5-6000J3636F16G (P0 CHANNEL B/DIMM 1)`

2.0 sensor `dimm[3]`, fixed tags `dimmSlot=3`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| 1.0V VOUT Voltage | volt | V | memory_voltage | V | – |
| 1.8V VOUT Voltage | volt | V | memory_voltage | V | – |
| PMIC High Temperature | other | Yes/No | pmic_high_temperature | count | – |
| PMIC Over Voltage | other | Yes/No | pmic_over_voltage | count | – |
| PMIC Under Voltage | other | Yes/No | pmic_under_voltage | count | – |
| SPD Hub Temperature | temp | °C | memory_temperature | °C | – |
| Total Power | power | W | memory_power | W | – |
| VDD (SWA) Voltage | volt | V | memory_voltage | V | – |
| VDDQ (SWB) Voltage | volt | V | memory_voltage | V | – |
| VIN Voltage | volt | V | memory_voltage | V | – |
| VPP (SWC) Voltage | volt | V | memory_voltage | V | – |

## Drives

### `Drive: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]`

2.0 sensor `drive[C:]`, fixed tags `driveId=C:`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Read Activity | usage | % | drive_used | % | – |
| Read Rate | other | MB/s | drive_other | B/s | – |
| Read Total | other | MB | drive_other | B | – |
| Total Activity | usage | % | drive_used | % | – |
| Write Activity | usage | % | drive_used | % | – |
| Write Rate | other | MB/s | drive_other | B/s | – |
| Write Total | other | MB | drive_other | B | – |

### `S.M.A.R.T.: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]`

2.0 sensor `drive[C:]`, fixed tags `driveId=C:`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Drive Available Spare | usage | % | drive_used | % | – |
| Drive Failure | other | Yes/No | drive_other | count | – |
| Drive Remaining Life | usage | % | drive_used | % | – |
| Drive Temperature | temp | °C | drive_temperature | °C | – |
| Drive Temperature 2 | temp | °C | drive_temperature | °C | – |
| Drive Temperature 3 | temp | °C | drive_temperature | °C | – |
| Drive Warning | other | Yes/No | drive_other | count | – |
| Total Host Reads | other | GB | drive_other | B | – |
| Total Host Writes | other | GB | drive_other | B | – |

## System

### `System: ASUS `

2.0 sensor `system`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Page File Total | other | MB | page_file_total | B | – |
| Page File Usage | other | % | page_file_usage | % | – |
| Page File Used | other | MB | page_file_used | B | – |
| Physical Memory Available | other | MB | physical_memory_available | B | – |
| Physical Memory Load | other | % | physical_memory_load | % | – |
| Physical Memory Used | other | MB | physical_memory_used | B | – |
| Virtual Memory Available | other | MB | virtual_memory_available | B | – |
| Virtual Memory Committed | other | MB | virtual_memory_committed | B | – |
| Virtual Memory Load | other | % | virtual_memory_load | % | – |

## Network adapters

### `Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet`

2.0 sensor `nic[ethernet]`, fixed tags `nicName=Ethernet`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | current_dl_rate | B/s | – |
| Current UP rate | other | KB/s | current_up_rate | B/s | – |
| Total DL | other | MB | total_dl | B | – |
| Total UP | other | MB | total_up | B | – |

### `Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Local Area Connection* 2`

2.0 sensor `nic[local_area_connection_2]`, fixed tags `nicName=Local Area Connection* 2`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | current_dl_rate | B/s | – |
| Current UP rate | other | KB/s | current_up_rate | B/s | – |
| Total DL | other | MB | total_dl | B | – |
| Total UP | other | MB | total_up | B | – |

### `Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Wi-Fi`

2.0 sensor `nic[wi_fi]`, fixed tags `nicName=Wi-Fi`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | current_dl_rate | B/s | – |
| Current UP rate | other | KB/s | current_up_rate | B/s | – |
| Total DL | other | MB | total_dl | B | – |
| Total UP | other | MB | total_up | B | – |

## Add-on devices

### `Aqua Computer Octo`

2.0 sensor `addon[aqua_computer_octo]`, fixed tags `addonVendor=Aqua Computer`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Fan 1 | fan | RPM | fan_1 | RPM | – |
| Fan 3 | fan | RPM | fan_3 | RPM | – |
| Fan 4 | fan | RPM | fan_4 | RPM | – |
| Fan 5 | fan | RPM | fan_5 | RPM | – |
| Fan 6 | fan | RPM | fan_6 | RPM | – |
| Fan Power 1 | power | W | fan_power_1 | W | – |
| Fan Power 3 | power | W | fan_power_3 | W | – |
| Fan Power 4 | power | W | fan_power_4 | W | – |
| Fan Power 5 | power | W | fan_power_5 | W | – |
| Fan Power 6 | power | W | fan_power_6 | W | – |
| Fan Power 7 | power | W | fan_power_7 | W | – |
| Fan Voltage 1 | volt | V | fan_voltage_1 | V | – |
| Fan Voltage 2 | volt | V | fan_voltage_2 | V | – |
| Fan Voltage 3 | volt | V | fan_voltage_3 | V | – |
| Fan Voltage 4 | volt | V | fan_voltage_4 | V | – |
| Fan Voltage 5 | volt | V | fan_voltage_5 | V | – |
| Fan Voltage 6 | volt | V | fan_voltage_6 | V | – |
| Fan Voltage 7 | volt | V | fan_voltage_7 | V | – |
| Fan Voltage 8 | volt | V | fan_voltage_8 | V | – |
| Flow | other | l/h | flow | count | – |
| Soft. Temperature 1 | temp | °C | soft_temperature_1 | °C | – |
| Soft. Temperature 2 | temp | °C | soft_temperature_2 | °C | – |

## Other (no hardware component)

### `PresentMon [dwm.exe]`

2.0 sensor `other[presentmon_dwm_exe]`, fixed tags `process=dwm.exe`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Animation Error (avg) | other | ms | animation_error_avg | ms | – |
| CPU Busy (avg) | other | ms | cpu_busy_avg | ms | – |
| CPU Wait (avg) | other | ms | cpu_wait_avg | ms | – |
| Frame Time Displayed (0.1% high) | other | ms | frame_time_displayed_0_1_high | ms | – |
| Frame Time Displayed (1% high) | other | ms | frame_time_displayed_1_high | ms | – |
| Frame Time Presented (0.1%) | other | ms | frame_time_presented_0_1 | ms | – |
| Frame Time Presented (1%) | other | ms | frame_time_presented_1 | ms | – |
| Frame Time Presented (99%) | other | ms | frame_time_presented_99 | ms | – |
| Frame Time Presented (avg) | other | ms | frame_time_presented_avg | ms | – |
| Framerate Displayed (0.1% low) | other | FPS | framerate_displayed_0_1_low | FPS | – |
| Framerate Displayed (0.1%) | other | FPS | framerate_displayed_0_1 | FPS | – |
| Framerate Displayed (1% low) | other | FPS | framerate_displayed_1_low | FPS | – |
| Framerate Displayed (1%) | other | FPS | framerate_displayed_1 | FPS | – |
| Framerate Displayed (99%) | other | FPS | framerate_displayed_99 | FPS | – |
| Framerate Displayed (avg) | other | FPS | framerate_displayed_avg | FPS | – |
| Framerate Presented (0.1% low) | other | FPS | framerate_presented_0_1_low | FPS | – |
| Framerate Presented (0.1%) | other | FPS | framerate_presented_0_1 | FPS | – |
| Framerate Presented (1% low) | other | FPS | framerate_presented_1_low | FPS | – |
| Framerate Presented (1%) | other | FPS | framerate_presented_1 | FPS | – |
| Framerate Presented (99%) | other | FPS | framerate_presented_99 | FPS | – |
| Framerate Presented (avg) | other | FPS | framerate_presented_avg | FPS | – |
| GPU Busy (avg) | other | ms | gpu_busy_avg | ms | – |
| GPU Wait (avg) | other | ms | gpu_wait_avg | ms | – |

### `Windows Hardware Errors (WHEA)`

2.0 sensor `other[windows_hardware_errors_whea]`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Total Errors | other |  | total_errors | – | – |

## Readings with no hardware-component equivalent

Every one of the 422 reference readings maps to a 2.0 identity; the mapping drops none. Two sensor
groups have no hardware-component equivalent and map to `ComponentKind.Other`:

- `Windows Hardware Errors (WHEA)` — one reading, `Total Errors` (a count with no unit), sensor
  `other[windows_hardware_errors_whea]`.
- `PresentMon [<process>]` — 23 frame-time and present-time readings for `dwm.exe` on the
  reference machine, sensor `other[presentmon_dwm_exe]`, tagged with the process.

As decided in phase 1 these are option-only: the 1.x history keeps them and the mapping gives them
an identity, but they stay out of the default 2.0 metrics until a later phase decides what to do
with them. The remaining HWiNFO-only readings (C-state residency, per-core CCD temperatures, GPU
memory-chip temperatures and hot spot, per-rail GPU power, PCIe error counters, DIMM PMIC voltages)
map to their components; the per-source gaps are listed in the roadmap.

## Core VID

The `Core N VID` rows above come from HWiNFO and are trustworthy. The equivalent LHM readings are
not, on AMD Zen 4 and Zen 5: LHM 0.9.6 decodes MSR C001_0293 with the Zen 1–4 VID layout, and on
Family 1Ah it reports 0.29–0.34 V where HWiNFO's SVI3 TFN read gives 1.25–1.35 V (the full
investigation and the upstream issues are in the roadmap's 2.0 entry). The mapping therefore flags
LHM AMD Zen 4/5 VID as untrusted rather than defaulting to it, and any VID display sources it from
HWiNFO until upstream fixes the decode; VID stays out of the default metrics. Neither mapper can
carry the flag itself — `LhmMapper` cannot know the CPU family — so the verdict lives here, in the
published mapping, as the roadmap places it. The `CPU VDDCR_VDD`, `CPU VDDCR_SOC` and `CPU
VDD_MISC Voltage (SVI3 TFN)` rows are HWiNFO's own SVI3 TFN read and are unaffected.

## Known limitations

**MetricKey collisions.** The reference machine's 417 distinct sensor-and-reading pairs produce
219 distinct `MetricKey`s, and 40 of those keys are shared by more than one reading — 243 readings
in total. The cause is in `CanonicalQuantity`: its seeds are family-level (the first cut, covering
the quantities phase 1 already matched), so distinct physical quantities inside one family share a
quantity name, and where the tags do not separate them the `MetricKey` collides. The worst cases:

- `board_voltage` — all 21 Super I/O rails (+12V, +5V, Vcore, VBAT, VIN3…VIN14, VMISC, VTT and the
  rest) share one key; `board_temperature` covers the CPU, CPU package, motherboard and VRM
  sensors plus the chipset sensor's reading; `board_fan_speed` covers both fan headers.
- The discrete GPU's `gpu_temperature` covers the core, hot spot and junction temperatures and all
  16 memory-chip temperatures; `gpu_power` covers board power, the 12VHPWR connector, per-rail
  input and output powers and the power limits; `gpu_usage` covers core, D3D, VR, memory-controller,
  video encode/decode and bus loads; `gpu_core_clock` covers the graphics, memory, crossbar, video
  and system-domain clocks, requested and measured.
- Per-core `cpu_core_usage` covers each core's two SMT threads' usage and utility together with
  that core's C0, C1 and C6 residency; `cpu_usage` covers the maximum CPU/thread usage, package C6
  residency and the EDC, PPT, TDC and thermal limit percentages.
- Per-DIMM `memory_voltage` covers the two VOUT rails and the four PMIC rails (VDD, VDDQ, VIN,
  VPP) together.
- `drive_used` covers the activity percentages and two S.M.A.R.T. percentages; `drive_other`
  covers the throughput readings and the S.M.A.R.T. flags and totals; `drive_temperature` covers
  the three temperature sensors.

The fix is the equivalence-table refinement the roadmap stages next: name-aware quantity rules
plus the tags that separate them (rail, memory chip, engine, SMT thread, C-state). Until then,
transition dashboards must not assume `MetricKey` uniqueness for these families; 1.x history stays
identifiable through the source sensor and reading names, which the mapping keeps alongside every
canonical reading.

**Same name, different family.** Five reading names appear twice within one sensor: the board's
`CPU` (a temperature and a fan), `L3 Cache (CCD1)` (a temperature and a clock), the GPU's
`GPU Fan1` and `GPU Fan2` (a percentage and an RPM) and `GPU Core (NVVDD) Output Power` (listed
twice, both power — see below). In 1.x storage they are separate series because the field is the
type; in 2.0 they get distinct quantities wherever a rule exists (`board_temperature` vs
`board_fan_speed`, `gpu_fan1` vs `gpu_fan_speed`, `cpu_temperature` vs `cpu_clock`), and share a
fallback quantity where none does.

**One duplicate row.** `GPU Core (NVVDD) Output Power` (power, W) appears twice on the dGPU sensor
in the reference profile. In 1.x storage that is a single series (same measurement, tags and
field), so nothing is lost; both rows are listed because both are in the profile.

## Regenerating this document

The tables were produced by a throwaway console app that references `Wtf.Core`: it loads
`examples/hardware-profile.json`, runs each reading through `HwinfoMapper.ToCanonical`, and writes
the tables above plus a summary (counts, duplicate names, fallback quantities, distinct
`MetricKey`s and the colliding ones that feed Known limitations). The app is not part of the
repository; to regenerate after a mapper change, rebuild it against `Wtf.Core` and re-run it over
the profile — the summary it prints feeds Known limitations above. One encoding note: the reference
profile stores the degree sign mis-encoded as `Â°C`; the tables show the normalised `°C`. The
profile itself is not changed by this document.
