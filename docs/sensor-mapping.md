# Sensor mapping (1.x to 2.0)

The mapping from each 1.x HWiNFO sensor and reading name to the 2.0 source-neutral schema, one of
the phase 2 deliverables of the [2.0 plan](roadmap.md). 1.x stores HWiNFO data in the Telegraf
measurement `hwinfo`, keyed by the sensor and reading names HWiNFO reports, with the reading type
as the field; 2.0 replaces those names with one schema (component, sensor, reading, unit, tags) so
dashboards, alerts, benchmarks and the case display do not care which source runs. The schema is
`src/app/Wtf.Core/CanonicalModel.cs`; how it is stored in InfluxDB is the [data model](data-model.md).

Generated 2026-12-14 from `examples/hardware-profile.json`, the reference machine's profile
("MY-GAMING-PC": AMD Ryzen 7 9850X3D, an NVIDIA GeForce RTX 5090 plus an AMD Radeon iGPU, an ASUS
ROG STRIX B850-F GAMING WIFI board, two G.Skill DDR5 DIMMs, a Samsung SSD 980 PRO 2TB, Intel I226-V
and MediaTek MT7925 network adapters, an Aqua Computer Octo). Its 422 readings were mapped by the
same `Wtf.Core.HwinfoMapper` the 2.0 collector uses, so every row below is what the mapper
produces, not a hand transcription: a test (`SensorMappingDocTests`) fails when the tables and the
mapper disagree. The LHM side is checked against an LHM 0.9.6 dump of the same machine
(`src/app/Wtf.Core.Tests/Fixtures/lhm-reference.json`). A different machine yields the same table
structure with its own sensor names; the rules below are what the mappers apply.

## How to read the mapping

- One row per 1.x reading. **1.x reading** is the name HWiNFO reports, exactly; **type** is the
  reading family (temp, volt, fan, clock, usage, power, current, other), the field 1.x stores it
  under; **1.x unit** is the unit HWiNFO reports.
- **2.0 reading** is the canonical quantity the mapper resolves; **2.0 unit** is the canonical
  unit; **tags** lists the tags that vary within the row, `–` meaning none.
- Tags constant across a sensor are stated once above its table (for example `cpuIndex=0`); the
  per-row column repeats only what differs.
- A reading's identity across sources is its `MetricKey`: component, sensor, reading, unit and the
  sorted non-empty tags (`CanonicalReading.MetricKey`), with `\`, `|` and `=` escaped. Readings with the
  same `MetricKey` are the same physical quantity whether LHM or HWiNFO reported them; readings that
  differ in component or unit are different quantities and never share a key. This document covers
  the HWiNFO side; `Wtf.Core.LhmMapper` resolves LHM readings onto the same keys.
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
- The canonical quantity comes from the equivalence table (`Wtf.Core.CanonicalQuantity`): rules by
  component, family and name, each naming one physical quantity. Where one quantity has several
  instances, a tag tells them apart: `thread` (SMT thread), `cstate`, `ccd`, `chip` (GPU memory
  chip), `fan`, `lane`, `engine`, `rail` (DIMM and board voltages), `probe` (board temperatures),
  `header` (board fans), `op` (read, write, download, upload). Where the sources spell a quantity
  or an instance differently, the rule lists both spellings, or an alias maps them (HWiNFO `VBAT`
  and LHM `CMOS Battery` are `rail=vbat`). On the reference machine 216 of the 422 readings resolve
  by rule.
- Board sensors are positional in LHM (`Temperature #3`, `Fan #2`), so a board reading gets one
  quantity per family (`board_temperature`, `board_voltage`, `board_fan_speed`) and its name as the
  tag; the rails both sources name (Vcore, VBAT, 3VCC, 3VSB, VTT) share a key. 28 readings.
- A reading no rule covers keeps its normalised source name (lower-cased, runs of
  non-alphanumerics folded to `_`), with its family appended when the name does not already end
  with it (`CPU IOD Hotspot`, a temperature, becomes `cpu_iod_hotspot_temperature`), rather than
  guessing an equivalence. 178 readings, recognisable in the tables because the 2.0 reading starts
  with the normalised 1.x name.

## CPU

### `CPU [#0]: AMD Ryzen 7 9850X3D`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Average Effective Clock | clock | MHz | cpu_average_effective_clock | MHz | – |
| Bus Clock | clock | MHz | cpu_bus_clock | MHz | – |
| Core 0 Clock (perf #2) | clock | MHz | cpu_core_clock | MHz | coreIndex=0 |
| Core 0 Ratio | other | x | cpu_core_ratio | count | coreIndex=0 |
| Core 0 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=0, thread=0 |
| Core 0 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=0, thread=0 |
| Core 0 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=0, thread=0 |
| Core 0 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=0, thread=1 |
| Core 0 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=0, thread=1 |
| Core 0 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=0, thread=1 |
| Core 0 VID | volt | V | cpu_core_vid | V | coreIndex=0 |
| Core 1 Clock (perf #1) | clock | MHz | cpu_core_clock | MHz | coreIndex=1 |
| Core 1 Ratio | other | x | cpu_core_ratio | count | coreIndex=1 |
| Core 1 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=1, thread=0 |
| Core 1 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=1, thread=0 |
| Core 1 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=1, thread=0 |
| Core 1 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=1, thread=1 |
| Core 1 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=1, thread=1 |
| Core 1 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=1, thread=1 |
| Core 1 VID | volt | V | cpu_core_vid | V | coreIndex=1 |
| Core 2 Clock (perf #5) | clock | MHz | cpu_core_clock | MHz | coreIndex=2 |
| Core 2 Ratio | other | x | cpu_core_ratio | count | coreIndex=2 |
| Core 2 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=2, thread=0 |
| Core 2 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=2, thread=0 |
| Core 2 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=2, thread=0 |
| Core 2 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=2, thread=1 |
| Core 2 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=2, thread=1 |
| Core 2 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=2, thread=1 |
| Core 2 VID | volt | V | cpu_core_vid | V | coreIndex=2 |
| Core 3 Clock (perf #1) | clock | MHz | cpu_core_clock | MHz | coreIndex=3 |
| Core 3 Ratio | other | x | cpu_core_ratio | count | coreIndex=3 |
| Core 3 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=3, thread=0 |
| Core 3 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=3, thread=0 |
| Core 3 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=3, thread=0 |
| Core 3 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=3, thread=1 |
| Core 3 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=3, thread=1 |
| Core 3 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=3, thread=1 |
| Core 3 VID | volt | V | cpu_core_vid | V | coreIndex=3 |
| Core 4 Clock (perf #3) | clock | MHz | cpu_core_clock | MHz | coreIndex=4 |
| Core 4 Ratio | other | x | cpu_core_ratio | count | coreIndex=4 |
| Core 4 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=4, thread=0 |
| Core 4 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=4, thread=0 |
| Core 4 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=4, thread=0 |
| Core 4 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=4, thread=1 |
| Core 4 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=4, thread=1 |
| Core 4 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=4, thread=1 |
| Core 4 VID | volt | V | cpu_core_vid | V | coreIndex=4 |
| Core 5 Clock (perf #4) | clock | MHz | cpu_core_clock | MHz | coreIndex=5 |
| Core 5 Ratio | other | x | cpu_core_ratio | count | coreIndex=5 |
| Core 5 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=5, thread=0 |
| Core 5 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=5, thread=0 |
| Core 5 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=5, thread=0 |
| Core 5 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=5, thread=1 |
| Core 5 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=5, thread=1 |
| Core 5 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=5, thread=1 |
| Core 5 VID | volt | V | cpu_core_vid | V | coreIndex=5 |
| Core 6 Clock (perf #7) | clock | MHz | cpu_core_clock | MHz | coreIndex=6 |
| Core 6 Ratio | other | x | cpu_core_ratio | count | coreIndex=6 |
| Core 6 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=6, thread=0 |
| Core 6 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=6, thread=0 |
| Core 6 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=6, thread=0 |
| Core 6 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=6, thread=1 |
| Core 6 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=6, thread=1 |
| Core 6 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=6, thread=1 |
| Core 6 VID | volt | V | cpu_core_vid | V | coreIndex=6 |
| Core 7 Clock (perf #6) | clock | MHz | cpu_core_clock | MHz | coreIndex=7 |
| Core 7 Ratio | other | x | cpu_core_ratio | count | coreIndex=7 |
| Core 7 T0 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=7, thread=0 |
| Core 7 T0 Usage | usage | % | cpu_thread_usage | % | coreIndex=7, thread=0 |
| Core 7 T0 Utility | usage | % | cpu_thread_utility | % | coreIndex=7, thread=0 |
| Core 7 T1 Effective Clock | clock | MHz | cpu_thread_effective_clock | MHz | coreIndex=7, thread=1 |
| Core 7 T1 Usage | usage | % | cpu_thread_usage | % | coreIndex=7, thread=1 |
| Core 7 T1 Utility | usage | % | cpu_thread_utility | % | coreIndex=7, thread=1 |
| Core 7 VID | volt | V | cpu_core_vid | V | coreIndex=7 |
| Max CPU/Thread Usage | usage | % | cpu_max_thread_usage | % | – |
| Total CPU Usage | usage | % | cpu_total_usage | % | – |
| Total CPU Utility | usage | % | cpu_total_utility | % | – |

### `CPU [#0]: AMD Ryzen 7 9850X3D: C-State Residency`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Core 0 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=0, cstate=0 |
| Core 0 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=0, cstate=1 |
| Core 0 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=0, cstate=6 |
| Core 1 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=1, cstate=0 |
| Core 1 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=1, cstate=1 |
| Core 1 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=1, cstate=6 |
| Core 2 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=2, cstate=0 |
| Core 2 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=2, cstate=1 |
| Core 2 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=2, cstate=6 |
| Core 3 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=3, cstate=0 |
| Core 3 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=3, cstate=1 |
| Core 3 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=3, cstate=6 |
| Core 4 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=4, cstate=0 |
| Core 4 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=4, cstate=1 |
| Core 4 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=4, cstate=6 |
| Core 5 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=5, cstate=0 |
| Core 5 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=5, cstate=1 |
| Core 5 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=5, cstate=6 |
| Core 6 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=6, cstate=0 |
| Core 6 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=6, cstate=1 |
| Core 6 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=6, cstate=6 |
| Core 7 C0 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=7, cstate=0 |
| Core 7 C1 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=7, cstate=1 |
| Core 7 C6 Residency | usage | % | cpu_core_cstate_residency | % | coreIndex=7, cstate=6 |
| Package C6 Residency | usage | % | cpu_package_cstate_residency | % | cstate=6 |

### `CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced`

2.0 sensor `cpu`, fixed tags `cpuIndex=0`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Average Active Core Count | other |  | average_active_core_count | – | – |
| Core 0 Power | power | W | cpu_core_power | W | coreIndex=0 |
| Core 1 Power | power | W | cpu_core_power | W | coreIndex=1 |
| Core 2 Power | power | W | cpu_core_power | W | coreIndex=2 |
| Core 3 Power | power | W | cpu_core_power | W | coreIndex=3 |
| Core 4 Power | power | W | cpu_core_power | W | coreIndex=4 |
| Core 5 Power | power | W | cpu_core_power | W | coreIndex=5 |
| Core 6 Power | power | W | cpu_core_power | W | coreIndex=6 |
| Core 7 Power | power | W | cpu_core_power | W | coreIndex=7 |
| Core+SoC+MISC Power (SVI3 TFN) | power | W | core_soc_misc_power_svi3_tfn_power | W | – |
| Core0 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=0 |
| Core1 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=1 |
| Core2 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=2 |
| Core3 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=3 |
| Core4 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=4 |
| Core5 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=5 |
| Core6 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=6 |
| Core7 (CCD1) | temp | °C | cpu_core_temperature | °C | ccd=1, coreIndex=7 |
| CPU (Tctl/Tdie) | temp | °C | cpu_package_temperature | °C | – |
| CPU CCD1 (Tdie) | temp | °C | cpu_ccd_temperature | °C | ccd=1 |
| CPU Core Current (SVI3 TFN) | current | A | cpu_core_current_svi3_tfn_current | A | – |
| CPU Core Power (SVI3 TFN) | power | W | cpu_core_power_svi3_tfn_power | W | – |
| CPU Die (average) | temp | °C | cpu_die_average_temperature | °C | – |
| CPU EDC | current | A | cpu_edc_current | A | – |
| CPU EDC Limit | usage | % | cpu_edc_limit_usage | % | – |
| CPU IOD Average | temp | °C | cpu_iod_average_temperature | °C | – |
| CPU IOD Hotspot | temp | °C | cpu_iod_hotspot_temperature | °C | – |
| CPU Package Power | power | W | cpu_package_power | W | – |
| CPU PPT | power | W | cpu_ppt_power | W | – |
| CPU PPT FAST Limit | usage | % | cpu_ppt_fast_limit_usage | % | – |
| CPU PPT Limit | usage | % | cpu_ppt_limit_usage | % | – |
| CPU SoC Power (SVI3 TFN) | power | W | cpu_soc_power_svi3_tfn_power | W | – |
| CPU TDC | current | A | cpu_tdc_current | A | – |
| CPU TDC Limit | usage | % | cpu_tdc_limit_usage | % | – |
| CPU VDD_MISC Voltage (SVI3 TFN) | volt | V | cpu_vdd_misc_voltage_svi3_tfn_voltage | V | – |
| CPU VDD_MISC VRM (SVI3 TFN) | temp | °C | cpu_vdd_misc_vrm_svi3_tfn_temperature | °C | – |
| CPU VDDCR_SOC Voltage (SVI3 TFN) | volt | V | cpu_vddcr_soc_voltage_svi3_tfn_voltage | V | – |
| CPU VDDCR_SOC VRM (SVI3 TFN) | temp | °C | cpu_vddcr_soc_vrm_svi3_tfn_temperature | °C | – |
| CPU VDDCR_VDD Voltage (SVI3 TFN) | volt | V | cpu_vddcr_vdd_voltage_svi3_tfn_voltage | V | – |
| CPU VDDCR_VDD VRM (SVI3 TFN) | temp | °C | cpu_vddcr_vdd_vrm_svi3_tfn_temperature | °C | – |
| DRAM Read Bandwidth | other | GB/s | dram_read_bandwidth | B/s | – |
| DRAM Write Bandwidth | other | GB/s | dram_write_bandwidth | B/s | – |
| Frequency Limit - Global | clock | MHz | frequency_limit_global_clock | MHz | – |
| Infinity Fabric Clock (FCLK) | clock | MHz | infinity_fabric_clock_fclk_clock | MHz | – |
| L3 Cache (CCD1) | temp | °C | cpu_l3_temperature | °C | ccd=1 |
| L3 Cache (CCD1) | clock | MHz | cpu_l3_clock | MHz | ccd=1 |
| Memory Controller Clock (UCLK) | clock | MHz | memory_controller_clock_uclk_clock | MHz | – |
| MISC Current (SVI3 TFN) | current | A | misc_current_svi3_tfn_current | A | – |
| SoC Current (SVI3 TFN) | current | A | soc_current_svi3_tfn_current | A | – |
| Thermal Limit | usage | % | thermal_limit_usage | % | – |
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
| GPU 12VHPWR Power | power | W | gpu_12vhpwr_power | W | – |
| GPU 12VHPWR Voltage | volt | V | gpu_12vhpwr_voltage | V | – |
| GPU Bus Load | usage | % | gpu_bus_usage | % | – |
| GPU Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Clock (measured) | clock | MHz | gpu_clock_measured_clock | MHz | – |
| GPU Core (NVVDD) Input Power (sum) | power | W | gpu_core_nvvdd_input_power_sum_power | W | – |
| GPU Core (NVVDD) Output Power | power | W | gpu_core_nvvdd_output_power | W | – |
| GPU Core (NVVDD) Output Power | power | W | gpu_core_nvvdd_output_power | W | – |
| GPU Core Load | usage | % | gpu_core_usage | % | – |
| GPU Core Voltage | volt | V | gpu_core_voltage | V | – |
| GPU Crossbar Clock | clock | MHz | gpu_crossbar_clock | MHz | – |
| GPU Crossbar Clock (measured) | clock | MHz | gpu_crossbar_clock_measured_clock | MHz | – |
| GPU D3D Memory Dedicated | other | MB | gpu_d3d_dedicated_memory_used | B | – |
| GPU D3D Memory Dynamic | other | MB | gpu_d3d_shared_memory_used | B | – |
| GPU D3D Usage | usage | % | gpu_d3d_usage | % | – |
| GPU Effective Clock | clock | MHz | gpu_effective_clock | MHz | – |
| GPU Fan1 | other | % | gpu_fan_duty | % | fan=1 |
| GPU Fan1 | fan | RPM | gpu_fan_speed | RPM | fan=1 |
| GPU Fan2 | other | % | gpu_fan_duty | % | fan=2 |
| GPU Fan2 | fan | RPM | gpu_fan_speed | RPM | fan=2 |
| GPU Hot Spot Temperature | temp | °C | gpu_hot_spot_temperature | °C | – |
| GPU Memory A0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=A0 |
| GPU Memory A1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=A1 |
| GPU Memory Allocated | other | MB | gpu_memory_used | B | – |
| GPU Memory Available | other | MB | gpu_memory_free | B | – |
| GPU Memory B0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=B0 |
| GPU Memory B1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=B1 |
| GPU Memory C0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=C0 |
| GPU Memory C1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=C1 |
| GPU Memory Clock | clock | MHz | gpu_memory_clock | MHz | – |
| GPU Memory Clock (measured) | clock | MHz | gpu_memory_clock_measured_clock | MHz | – |
| GPU Memory Controller Load | usage | % | gpu_memory_controller_usage | % | – |
| GPU Memory D0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=D0 |
| GPU Memory D1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=D1 |
| GPU Memory E0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=E0 |
| GPU Memory E1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=E1 |
| GPU Memory F0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=F0 |
| GPU Memory F1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=F1 |
| GPU Memory G0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=G0 |
| GPU Memory G1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=G1 |
| GPU Memory H0 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=H0 |
| GPU Memory H1 Temperature | temp | °C | gpu_memory_chip_temperature | °C | chip=H1 |
| GPU Memory Junction Temperature | temp | °C | gpu_memory_junction_temperature | °C | – |
| GPU Memory Usage | usage | % | gpu_memory_usage | % | – |
| GPU Misc0 Input Power (sum) | power | W | gpu_misc0_input_power_sum_power | W | – |
| GPU MSVDD Input Power (sum) | power | W | gpu_msvdd_input_power_sum_power | W | – |
| GPU MSVDD Output Power | power | W | gpu_msvdd_output_power | W | – |
| GPU MSVDD Output Voltage | volt | V | gpu_msvdd_output_voltage | V | – |
| GPU PCIe +12V Input Power | power | W | gpu_pcie_12v_input_power | W | – |
| GPU PCIe +12V Input Voltage | volt | V | gpu_pcie_12v_input_voltage | V | – |
| GPU Power | power | W | gpu_power | W | – |
| GPU Power Limit (max) | power | W | gpu_power_limit_max_power | W | – |
| GPU Power Limit (rated) | power | W | gpu_power_limit_rated_power | W | – |
| GPU System Domain Clock | clock | MHz | gpu_system_domain_clock | MHz | – |
| GPU Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Total Core Input Power (sum) | power | W | gpu_total_core_input_power_sum_power | W | – |
| GPU Total Core Output Power (sum) | power | W | gpu_total_core_output_power_sum_power | W | – |
| GPU Video Clock | clock | MHz | gpu_video_clock | MHz | – |
| GPU Video Decode 0 Usage | usage | % | gpu_video_decode_0_usage | % | – |
| GPU Video Decode 1 Usage | usage | % | gpu_video_decode_1_usage | % | – |
| GPU Video Encode 0 Usage | usage | % | gpu_video_encode_0_usage | % | – |
| GPU Video Encode 1 Usage | usage | % | gpu_video_encode_1_usage | % | – |
| GPU Video Encode 2 Usage | usage | % | gpu_video_encode_2_usage | % | – |
| GPU Video Engine Load | usage | % | gpu_video_engine_usage | % | – |
| GPU VR Usage | usage | % | gpu_vr_usage | % | – |
| LCRC Error Count | other |  | lcrc_error_count | – | – |
| NAKs Received Count | other |  | naks_received_count | – | – |
| NAKs Sent Count | other |  | naks_sent_count | – | – |
| Non-Fatal Error Count | other |  | non_fatal_error_count | – | – |
| PCIe Lane 0 Errors | other |  | gpu_pcie_lane_errors | – | lane=0 |
| PCIe Lane 1 Errors | other |  | gpu_pcie_lane_errors | – | lane=1 |
| PCIe Lane 10 Errors | other |  | gpu_pcie_lane_errors | – | lane=10 |
| PCIe Lane 11 Errors | other |  | gpu_pcie_lane_errors | – | lane=11 |
| PCIe Lane 12 Errors | other |  | gpu_pcie_lane_errors | – | lane=12 |
| PCIe Lane 13 Errors | other |  | gpu_pcie_lane_errors | – | lane=13 |
| PCIe Lane 14 Errors | other |  | gpu_pcie_lane_errors | – | lane=14 |
| PCIe Lane 15 Errors | other |  | gpu_pcie_lane_errors | – | lane=15 |
| PCIe Lane 2 Errors | other |  | gpu_pcie_lane_errors | – | lane=2 |
| PCIe Lane 3 Errors | other |  | gpu_pcie_lane_errors | – | lane=3 |
| PCIe Lane 4 Errors | other |  | gpu_pcie_lane_errors | – | lane=4 |
| PCIe Lane 5 Errors | other |  | gpu_pcie_lane_errors | – | lane=5 |
| PCIe Lane 6 Errors | other |  | gpu_pcie_lane_errors | – | lane=6 |
| PCIe Lane 7 Errors | other |  | gpu_pcie_lane_errors | – | lane=7 |
| PCIe Lane 8 Errors | other |  | gpu_pcie_lane_errors | – | lane=8 |
| PCIe Lane 9 Errors | other |  | gpu_pcie_lane_errors | – | lane=9 |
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
| Total GPU Power [% of TDP] | other | % | gpu_power_percent_of_tdp | % | – |
| Unsupported Request Count | other |  | unsupported_request_count | – | – |

### `iGPU [#1]: AMD Radeon`

2.0 sensor `gpu[1]`, fixed tags `gpuIndex=1`, `gpuKind=integrated`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| GPU Clock | clock | MHz | gpu_core_clock | MHz | – |
| GPU Clock (Effective) | clock | MHz | gpu_effective_clock | MHz | – |
| GPU Computing (Compute 0) Usage | usage | % | gpu_computing_compute_0_usage | % | – |
| GPU Computing (Compute 1) Usage | usage | % | gpu_computing_compute_1_usage | % | – |
| GPU Computing (High Priority Compute) Usage | usage | % | gpu_computing_high_priority_compute_usage | % | – |
| GPU Core Power (VDDCR_GFX) | power | W | gpu_core_power | W | – |
| GPU Core Voltage (VDDCR_GFX) | volt | V | gpu_core_voltage | V | – |
| GPU D3D Memory Dedicated | other | MB | gpu_d3d_dedicated_memory_used | B | – |
| GPU D3D Memory Dynamic | other | MB | gpu_d3d_shared_memory_used | B | – |
| GPU D3D Usage | usage | % | gpu_d3d_usage | % | – |
| GPU Memory Clock | clock | MHz | gpu_memory_clock | MHz | – |
| GPU Memory Usage | other | MB | gpu_memory_usage | B | – |
| GPU SoC Clock | clock | MHz | gpu_soc_clock | MHz | – |
| GPU Temperature | temp | °C | gpu_temperature | °C | – |
| GPU Utilization | usage | % | gpu_core_usage | % | – |
| GPU VCN Clock | clock | MHz | gpu_vcn_clock | MHz | – |
| GPU Video Decode 0 Usage | usage | % | gpu_video_decode_0_usage | % | – |
| GPU Video Decode 1 Usage | usage | % | gpu_video_decode_1_usage | % | – |
| PCIe Link Speed | other | GT/s | pcie_link_speed | count | – |
| Throttle Reason - Current | other | Yes/No | throttle_reason_current | count | – |
| Throttle Reason - Power | other | Yes/No | throttle_reason_power | count | – |
| Throttle Reason - Thermal | other | Yes/No | throttle_reason_thermal | count | – |

## Board (Super I/O)

### `ASUS ROG STRIX B850-F GAMING WIFI (AMD Chipset)`

2.0 sensor `board`, fixed tags `probe=chipset_1_xhci`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Chipset 1 (xHCI) | temp | °C | board_temperature | °C | – |

### `ASUS ROG STRIX B850-F GAMING WIFI (Nuvoton NCT6701D)`

2.0 sensor `board`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| +12V | volt | V | board_voltage | V | rail=12v |
| +5V | volt | V | board_voltage | V | rail=5v |
| 1.8V Standby | volt | V | board_voltage | V | rail=1_8v_standby |
| 3VCC | volt | V | board_voltage | V | rail=3vcc |
| 3VSB | volt | V | board_voltage | V | rail=3vsb |
| AVSB | volt | V | board_voltage | V | rail=avsb |
| CPU | temp | °C | board_temperature | °C | probe=cpu |
| CPU | fan | RPM | board_fan_speed | RPM | header=cpu |
| CPU Package | temp | °C | board_temperature | °C | probe=cpu_package |
| CPU SOC | volt | V | board_voltage | V | rail=cpu_soc |
| CPU VDDIO / MC | volt | V | board_voltage | V | rail=cpu_vddio_mc |
| CPU_OPT | fan | RPM | board_fan_speed | RPM | header=cpu_opt |
| Motherboard | temp | °C | board_temperature | °C | probe=motherboard |
| VBAT | volt | V | board_voltage | V | rail=vbat |
| Vcore | volt | V | board_voltage | V | rail=vcore |
| VHIF | volt | V | board_voltage | V | rail=vhif |
| VIN12 | volt | V | board_voltage | V | rail=vin12 |
| VIN13 | volt | V | board_voltage | V | rail=vin13 |
| VIN14 | volt | V | board_voltage | V | rail=vin14 |
| VIN3 | volt | V | board_voltage | V | rail=vin3 |
| VIN4 | volt | V | board_voltage | V | rail=vin4 |
| VIN7 | volt | V | board_voltage | V | rail=vin7 |
| VIN8 | volt | V | board_voltage | V | rail=vin8 |
| VIN9 | volt | V | board_voltage | V | rail=vin9 |
| VMISC | volt | V | board_voltage | V | rail=vmisc |
| VRM | temp | °C | board_temperature | °C | probe=vrm |
| VTT | volt | V | board_voltage | V | rail=vtt |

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
| 1.0V VOUT Voltage | volt | V | dimm_voltage | V | rail=1_0v_vout |
| 1.8V VOUT Voltage | volt | V | dimm_voltage | V | rail=1_8v_vout |
| PMIC High Temperature | other | Yes/No | pmic_high_temperature | count | – |
| PMIC Over Voltage | other | Yes/No | pmic_over_voltage | count | – |
| PMIC Under Voltage | other | Yes/No | pmic_under_voltage | count | – |
| SPD Hub Temperature | temp | °C | dimm_temperature | °C | – |
| Total Power | power | W | dimm_power | W | – |
| VDD (SWA) Voltage | volt | V | dimm_voltage | V | rail=vdd |
| VDDQ (SWB) Voltage | volt | V | dimm_voltage | V | rail=vddq |
| VIN Voltage | volt | V | dimm_voltage | V | rail=vin |
| VPP (SWC) Voltage | volt | V | dimm_voltage | V | rail=vpp |

### `DDR5 DIMM [#3]: G.Skill F5-6000J3636F16G (P0 CHANNEL B/DIMM 1)`

2.0 sensor `dimm[3]`, fixed tags `dimmSlot=3`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| 1.0V VOUT Voltage | volt | V | dimm_voltage | V | rail=1_0v_vout |
| 1.8V VOUT Voltage | volt | V | dimm_voltage | V | rail=1_8v_vout |
| PMIC High Temperature | other | Yes/No | pmic_high_temperature | count | – |
| PMIC Over Voltage | other | Yes/No | pmic_over_voltage | count | – |
| PMIC Under Voltage | other | Yes/No | pmic_under_voltage | count | – |
| SPD Hub Temperature | temp | °C | dimm_temperature | °C | – |
| Total Power | power | W | dimm_power | W | – |
| VDD (SWA) Voltage | volt | V | dimm_voltage | V | rail=vdd |
| VDDQ (SWB) Voltage | volt | V | dimm_voltage | V | rail=vddq |
| VIN Voltage | volt | V | dimm_voltage | V | rail=vin |
| VPP (SWC) Voltage | volt | V | dimm_voltage | V | rail=vpp |

## Drives

### `Drive: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]`

2.0 sensor `drive[C:]`, fixed tags `driveId=C:`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Read Activity | usage | % | drive_activity | % | op=read |
| Read Rate | other | MB/s | drive_rate | B/s | op=read |
| Read Total | other | MB | read_total | B | – |
| Total Activity | usage | % | drive_activity | % | op=total |
| Write Activity | usage | % | drive_activity | % | op=write |
| Write Rate | other | MB/s | drive_rate | B/s | op=write |
| Write Total | other | MB | write_total | B | – |

### `S.M.A.R.T.: Samsung SSD 980 PRO 2TB (XXXXXXXXXXXXXXX) [C:]`

2.0 sensor `drive[C:]`, fixed tags `driveId=C:`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Drive Available Spare | usage | % | drive_available_spare | % | – |
| Drive Failure | other | Yes/No | drive_failure | count | – |
| Drive Remaining Life | usage | % | drive_remaining_life | % | – |
| Drive Temperature | temp | °C | drive_temperature | °C | – |
| Drive Temperature 2 | temp | °C | drive_temperature_2_temperature | °C | – |
| Drive Temperature 3 | temp | °C | drive_temperature_3_temperature | °C | – |
| Drive Warning | other | Yes/No | drive_warning | count | – |
| Total Host Reads | other | GB | drive_host_data_total | B | op=read |
| Total Host Writes | other | GB | drive_host_data_total | B | op=write |

## System

### `System: ASUS `

2.0 sensor `system`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Page File Total | other | MB | page_file_total | B | – |
| Page File Usage | other | % | page_file_usage | % | – |
| Page File Used | other | MB | page_file_used | B | – |
| Physical Memory Available | other | MB | system_memory_available | B | – |
| Physical Memory Load | other | % | system_memory_load | % | – |
| Physical Memory Used | other | MB | system_memory_used | B | – |
| Virtual Memory Available | other | MB | system_virtual_memory_available | B | – |
| Virtual Memory Committed | other | MB | system_virtual_memory_used | B | – |
| Virtual Memory Load | other | % | system_virtual_memory_load | % | – |

## Network adapters

### `Network: Intel Ethernet Controller I226-V (Raptor Lake PCH) - Ethernet`

2.0 sensor `nic[ethernet]`, fixed tags `nicName=Ethernet`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | nic_rate | B/s | op=download |
| Current UP rate | other | KB/s | nic_rate | B/s | op=upload |
| Total DL | other | MB | nic_data_total | B | op=download |
| Total UP | other | MB | nic_data_total | B | op=upload |

### `Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Local Area Connection* 2`

2.0 sensor `nic[local_area_connection_2]`, fixed tags `nicName=Local Area Connection* 2`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | nic_rate | B/s | op=download |
| Current UP rate | other | KB/s | nic_rate | B/s | op=upload |
| Total DL | other | MB | nic_data_total | B | op=download |
| Total UP | other | MB | nic_data_total | B | op=upload |

### `Network: MediaTek MT7925 Wi-Fi 7 Wireless LAN Card - Wi-Fi`

2.0 sensor `nic[wi_fi]`, fixed tags `nicName=Wi-Fi`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Current DL rate | other | KB/s | nic_rate | B/s | op=download |
| Current UP rate | other | KB/s | nic_rate | B/s | op=upload |
| Total DL | other | MB | nic_data_total | B | op=download |
| Total UP | other | MB | nic_data_total | B | op=upload |

## Add-on devices

### `Aqua Computer Octo`

2.0 sensor `addon[aqua_computer_octo]`, fixed tags `addonVendor=Aqua Computer`.

| 1.x reading | type | 1.x unit | 2.0 reading | 2.0 unit | tags |
|---|---|---|---|---|---|
| Fan 1 | fan | RPM | fan_1_fan_speed | RPM | – |
| Fan 3 | fan | RPM | fan_3_fan_speed | RPM | – |
| Fan 4 | fan | RPM | fan_4_fan_speed | RPM | – |
| Fan 5 | fan | RPM | fan_5_fan_speed | RPM | – |
| Fan 6 | fan | RPM | fan_6_fan_speed | RPM | – |
| Fan Power 1 | power | W | fan_power_1_power | W | – |
| Fan Power 3 | power | W | fan_power_3_power | W | – |
| Fan Power 4 | power | W | fan_power_4_power | W | – |
| Fan Power 5 | power | W | fan_power_5_power | W | – |
| Fan Power 6 | power | W | fan_power_6_power | W | – |
| Fan Power 7 | power | W | fan_power_7_power | W | – |
| Fan Voltage 1 | volt | V | fan_voltage_1_voltage | V | – |
| Fan Voltage 2 | volt | V | fan_voltage_2_voltage | V | – |
| Fan Voltage 3 | volt | V | fan_voltage_3_voltage | V | – |
| Fan Voltage 4 | volt | V | fan_voltage_4_voltage | V | – |
| Fan Voltage 5 | volt | V | fan_voltage_5_voltage | V | – |
| Fan Voltage 6 | volt | V | fan_voltage_6_voltage | V | – |
| Fan Voltage 7 | volt | V | fan_voltage_7_voltage | V | – |
| Fan Voltage 8 | volt | V | fan_voltage_8_voltage | V | – |
| Flow | other | l/h | flow | count | – |
| Soft. Temperature 1 | temp | °C | soft_temperature_1_temperature | °C | – |
| Soft. Temperature 2 | temp | °C | soft_temperature_2_temperature | °C | – |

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

The `Core N VID` rows above (`cpu_core_vid`) come from HWiNFO and are trustworthy. The equivalent LHM readings are
not, on AMD Zen 4 and Zen 5: LHM 0.9.6 decodes MSR C001_0293 with the Zen 1–4 VID layout, and on
Family 1Ah it reports 0.29–0.34 V where HWiNFO's SVI3 TFN read gives 1.25–1.35 V (the full
investigation and the upstream issues are in the roadmap's 2.0 entry). The mapping therefore flags
LHM AMD Zen 4/5 VID as untrusted rather than defaulting to it: with LHM as the source, the collector
leaves `cpu_core_vid` out on those CPUs (it reads the CPU family with CPUID; `LhmMapper` alone cannot
know it), so VID comes only from HWiNFO until upstream fixes the decode; VID stays out of the default
metrics. The `CPU VDDCR_VDD`, `CPU VDDCR_SOC` and `CPU
VDD_MISC Voltage (SVI3 TFN)` rows are HWiNFO's own SVI3 TFN read and are unaffected.

## Known limitations

**Identity.** Every reading of the reference machine has its own `MetricKey` from either source:
HWiNFO's 422 readings give 421 keys (the duplicate row below is one series), LHM's 310 give 310,
and 92 keys are shared, each a quantity both report (the pairs are listed in
`EquivalenceTableTests`). Tests fail if a mapper change makes two readings share a key.

The collector reads only the network adapters that are hardware in this PC. LibreHardwareMonitor also lists
every filter driver's layer on each adapter, WAN miniports and adapters that are no longer there (33 instead
of 4 on the reference PC, seen 2026-12-28). Windows says which ones are hardware, so nothing is guessed from a name.

**Not matched across the sources yet.** These keep a key per source until the collector (phase 3)
can tell which reading is which:

- **Drives.** HWiNFO names a drive by its letter (`driveId=C:`), LHM by its model, so the same
  drive is two sensors. The collector knows both and will give one id. Two drives of the same model
  on LHM each get LHM's drive number after the model (`#0`, `#1`), so both keep their readings; a
  model only one drive has keeps its plain id.
- **Board temperatures and fans.** LHM's Super I/O names are positional; which `Temperature #N`
  or `Fan #N` is HWiNFO's `CPU`, `VRM` or `CPU_OPT` depends on the board. A per-board table can
  join them later; until then they are separate keys.
- **Add-on devices.** HWiNFO reports the Aqua Computer Octo as `Aqua Computer Octo`, LHM as
  `OCTO`, with different reading names (`Fan 1` against `Fan #1`).
- **CPU threads.** HWiNFO reports each core's threads (`Core 0 T1 Usage`: `coreIndex=0`,
  `thread=1`); LHM reports logical processors (`CPU Core #2` is `logicalIndex=1`). Which logical
  processor is which core's thread depends on the CPU's topology, so they stay separate.
- **GPU numbering.** LHM numbers GPUs per vendor. The LHM mapper numbers discrete GPUs first, then
  integrated ones (`LhmContext`), which matches HWiNFO's `dGPU [#0]`, `iGPU [#1]` on the reference
  machine; a machine where HWiNFO numbers them otherwise needs the collector's own map. Two
  identical GPUs each get their own index: the instance number in LHM's sensor id
  (`/gpu-nvidia/0` against `/gpu-nvidia/1`) tells the cards apart, so both keep their readings.
  Discrete GPUs of different vendors are ordered by LHM's id (`gpu-amd`, `gpu-intel`, `gpu-nvidia`),
  not by slot. An index stays with its GPU for the collector's run: a card that stops reporting
  (a driver reset) does not move the others onto its index. Intel Arc A- and B-series and Arc Pro
  cards are discrete (`gpuKind=discrete`); Intel's integrated GPUs, Arc-branded ones included
  (`Arc(TM) Graphics`, `140V`), are integrated.

**Corrected in the LHM mapper.** The NVIDIA load reading `GPU Power` is a percentage of the power
limit (8.4 in the reference dump, while `GPU Package` drew 47.7 W), not watts typed as a load: it
maps to `gpu_power_percent_of_tdp`, with HWiNFO's `Total GPU Power [% of TDP]`, and `GPU Package`
maps to `gpu_power`, with HWiNFO's `GPU Power`. LHM's DIMMs, system memory (`Total Memory`,
`Virtual Memory`) and network adapters get the component and sensor HWiNFO gives them, and LHM's
data sizes (GB, MB) and HWiNFO's rates (KB/s, MB/s) convert to bytes and bytes per second.

**Same name, different family.** Five reading names appear twice within one sensor: the board's
`CPU` (a temperature and a fan), `L3 Cache (CCD1)` (a temperature and a clock), the GPU's
`GPU Fan1` and `GPU Fan2` (an RPM and a percentage) and `GPU Core (NVVDD) Output Power` (listed
twice, both power — see below). In 1.x storage they are separate series because the field is the
type; in 2.0 each gets its own quantity (`board_temperature` and `board_fan_speed`,
`cpu_l3_temperature` and `cpu_l3_clock`, `gpu_fan_speed` and `gpu_fan_duty`).

**One duplicate row.** `GPU Core (NVVDD) Output Power` (power, W) appears twice on the dGPU sensor
in the reference profile. In 1.x storage that is a single series (same measurement, tags and
field), so nothing is lost; both rows are listed because both are in the profile.

## Regenerating this document

The tables come from `SensorMappingDocTests` in `src/app/Wtf.Core.Tests`: it loads
`examples/hardware-profile.json`, runs each reading through `HwinfoMapper.ToCanonical`, and
compares the result with the tables above (from `## CPU` up to `## Readings with no
hardware-component equivalent`). After a mapper change, regenerate them and review the diff:

```powershell
$env:WTF_UPDATE_SENSOR_MAPPING = '1'
dotnet test src\app\Wtf.slnx --filter FullyQualifiedName~SensorMappingDoc
Remove-Item Env:\WTF_UPDATE_SENSOR_MAPPING
```

The prose (rules, limitations) is written by hand; `EquivalenceTableTests` checks the identity
counts it states. One encoding note: the reference profile stores the degree sign mis-encoded as `Â°C`;
the tables show the normalised `°C`. The profile itself is not changed by this document.
