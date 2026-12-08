# Performance overhead

[Back to the README](../README.md)

## Last measurement

Measured on the author's PC (Ryzen 7 9850X3D, RTX 5090) while gaming, with the configuration of
December 2026 before the collector self-monitoring and larger buffer were added. Average CPU over
several minutes, Task Manager "CPU" column:

| Process | CPU |
|---|---|
| HWiNFO64 | ~0.75% (the largest cost; a longer HWiNFO polling period lowers it) |
| Telegraf | ~0.05% |
| hwinfo-telegraf-plugin | ~0.05% |

The event log input is event-driven: it costs nothing until an event arrives. Memory and the effect
of the current defaults have **not** been measured yet; use the procedure below and add the results
here with the date, hardware and settings.

## How to measure

1. Let the PC settle for 10 minutes after boot with HWiNFO and the service running.
2. Record for 10 minutes idle, then 10 minutes in a repeatable game benchmark:

   ```powershell
   $p = 'telegraf', 'hwinfo-telegraf-plugin', 'HWiNFO64'
   Get-Counter -Counter ($p | ForEach-Object { "\Process($_)\% Processor Time"; "\Process($_)\Working Set - Private" }) `
       -SampleInterval 5 -MaxSamples 120 | Export-Counter -Path .\overhead.blg
   ```

   Divide `% Processor Time` by the number of logical processors to get "% of the whole CPU".
3. Repeat with the service stopped (`Stop-Service wintelefluxana-telegraf`) and compare the game's average and 1% low FPS from a [benchmark session](benchmarks.md) to see whether collection affects frame rates measurably.
4. Buffer memory: stop InfluxDB (or block it with the firewall) for 5 minutes and watch Telegraf's private working set grow; the **Output buffer fill** panel shows how full the buffer is. Record working set at 0% and at the maximum fill reached.
5. Note: Windows and HWiNFO versions, HWiNFO polling period, `-HwinfoInterval`, number of HWiNFO readings (`hardware-profile.json`), `-DiskBuffer`.

Report numbers as measured on that hardware, not as general guarantees.
