using Xunit;
using static Wtf.Tray.Tests.Records;

namespace Wtf.Tray.Tests;

public class TrayHealthTests
{
    static TrayHealth Evaluate(StatusRecord[] records, long now, string service = "Running", string frameProblem = "") =>
        TrayHealth.Evaluate(new HealthInput(records, service, At(now)) { FrameProblem = frameProblem });

    static readonly StatusRecord[] Good = [.. Interval(T0), .. Interval(T0 + 10, hw: 250, written: 120)];

    [Fact]
    public void Healthy_when_the_service_runs_the_status_is_fresh_readings_increase_and_InfluxDB_writes()
    {
        var h = Evaluate(Good, T0 + 15);
        Assert.Equal((HealthState.Healthy, HealthState.Healthy, HealthState.Healthy, HealthState.Healthy), (h.Collector.State, h.Sensors.State, h.InfluxDb.State, h.Overall));
        Assert.Contains("150 readings", h.Sensors.Detail);
    }

    [Fact]
    public void A_stopped_or_missing_service_is_unavailable_and_the_rest_is_not_guessed()
    {
        var h = Evaluate(Good, T0 + 15, "Stopped");
        Assert.Equal((HealthState.Unavailable, "service stopped"), (h.Collector.State, h.Collector.Detail));
        Assert.Equal((HealthState.Unknown, HealthState.Unknown, HealthState.Unavailable), (h.Sensors.State, h.InfluxDb.State, h.Overall));
        Assert.Contains("not installed", Evaluate([], T0, "Missing").Collector.Detail);
    }

    [Fact]
    public void Old_status_is_stale_not_healthy()
    {
        var h = Evaluate(Good, T0 + 200);
        Assert.Equal((HealthState.Stale, HealthState.Unknown), (h.Collector.State, h.InfluxDb.State));
    }

    [Fact]
    public void HWiNFO_is_degraded_when_its_count_stops_increasing()
    {
        var h = Evaluate([.. Interval(T0, hw: 500), .. Interval(T0 + 10, hw: 500, written: 120)], T0 + 12);
        Assert.Equal(HealthState.Degraded, h.Sensors.State);
        Assert.Contains("12 h", h.Sensors.Detail);
    }

    [Fact]
    public void A_counter_reset_is_unknown_not_healthy()
    {
        var h = Evaluate([.. Interval(T0, hw: 5000, written: 4000), .. Interval(T0 + 10, hw: 30, written: 10)], T0 + 12);
        Assert.Equal((HealthState.Unknown, HealthState.Unknown), (h.Sensors.State, h.InfluxDb.State));
    }

    [Fact]
    public void InfluxDB_is_not_healthy_because_the_status_file_is_written()
    {
        var h = Evaluate([.. Interval(T0, written: 100, errors: 2), .. Interval(T0 + 10, hw: 250, written: 100, errors: 3, fileWritten: 40, buffer: 400)], T0 + 12);
        Assert.Equal((HealthState.Degraded, HealthState.Degraded), (h.InfluxDb.State, h.Overall));
        Assert.Matches("cannot write.*40% full", h.InfluxDb.Detail);
    }

    [Fact]
    public void Dropped_data_is_said_and_an_idle_output_is_unknown()
    {
        Assert.Contains("dropped", Evaluate([.. Interval(T0, written: 100), .. Interval(T0 + 10, hw: 250, written: 100, dropped: 50, buffer: 1000)], T0 + 12).InfluxDb.Detail);
        Assert.Equal(HealthState.Unknown, Evaluate([.. Interval(T0, written: 100), .. Interval(T0 + 10, hw: 250, written: 100)], T0 + 12).InfluxDb.State);
    }

    [Fact]
    public void Two_samples_are_needed_and_a_configuration_without_HWiNFO_says_so()
    {
        var h = Evaluate(Interval(T0), T0 + 2);
        Assert.Contains("second sample", h.Sensors.Detail);
        Assert.Contains("second sample", h.InfluxDb.Detail);
        Assert.Equal(HealthState.Unsupported, Evaluate([.. Good.Where(r => r.Tag("alias") != "hwinfo")], T0 + 12).Sensors.State);
        Assert.Contains("no status file", TrayHealth.Evaluate(new HealthInput([], "Running", At(T0)) { StatusFileExists = false }).Collector.Detail);
    }

    [Fact]
    public void A_pause_is_not_a_failure_and_is_over_once_the_collector_runs_again()
    {
        var pause = new CollectionPause(At(T0 - 300), KeepAfterRestart: false, Local: false);
        var h = TrayHealth.Evaluate(new HealthInput([], "Stopped", At(T0)) { Pause = pause });
        Assert.Equal((HealthState.Paused, HealthState.Paused), (h.Overall, h.Collector.State));
        Assert.Contains("not written", h.InfluxDb.Detail);
        Assert.Contains("also after a restart", TrayHealth.Evaluate(new HealthInput([], "Stopped", At(T0)) { Pause = pause with { KeepAfterRestart = true } }).Collector.Detail);
        Assert.Contains("stopped with", TrayHealth.Evaluate(new HealthInput([], "Stopped", At(T0)) { Pause = pause with { Local = true } }).InfluxDb.Detail);
        Assert.Equal(HealthState.Healthy, TrayHealth.Evaluate(new HealthInput(Good, "Running", At(T0 + 15)) { Pause = pause }).Overall);
    }

    [Fact]
    public void Reads_the_pause_record_and_takes_a_missing_or_broken_one_as_not_paused()
    {
        using var d = new TemporaryFolder();
        Assert.Null(CollectionPause.Read(d["collection.json"]));
        Assert.Null(CollectionPause.Read(d.Write("collection.json", "{ not json")));
        Assert.Null(CollectionPause.Read(d.Write("collection.json", """{"state":"running","pausedAt":"2026-12-09T20:15:00Z"}""")));
        Assert.Equal(new CollectionPause(new DateTimeOffset(2026, 12, 9, 20, 15, 0, TimeSpan.Zero), true, true),
            CollectionPause.Read(d.Write("collection.json", """{"state":"paused","pausedAt":"2026-12-09T20:15:00Z","keepAfterRestart":true,"scope":"local"}""")));
    }
}

public class CollectorHealthTests
{
    static TrayHealth Evaluate(StatusRecord[] records, string source = "hwinfo", string frameProblem = "") =>
        TrayHealth.Evaluate(new HealthInput(records, "Running", At(records.Max(r => r.Timestamp) + 2)) { SensorSource = source, FrameProblem = frameProblem });

    [Fact]
    public void Healthy_when_the_collector_writes_readings_named_after_its_source()
    {
        var h = Evaluate([.. Interval2(T0), .. Interval2(T0 + 10)]);
        Assert.Equal((new HealthLine(HealthState.Healthy, "420 readings in the last interval"), HealthState.Healthy, "HWiNFO"), (h.Sensors, h.Overall, h.SensorName));
        h = Evaluate([.. Interval2(T0, source: "lhm"), .. Interval2(T0 + 10, source: "lhm")], "lhm");
        Assert.Equal((HealthState.Healthy, "Sensors"), (h.Sensors.State, h.SensorName));

        // HWiNFO polled more often than it updates: nothing new to write, and nothing wrong.
        Assert.Equal(new HealthLine(HealthState.Healthy, "420 readings in the last interval"), Evaluate([.. Interval2(T0), .. Interval2(T0 + 10, "repeated", 420, 0)]).Sensors);
    }

    [Theory]
    [InlineData("failed", "hwinfo", "HWiNFO closed")]
    [InlineData("failed", "lhm", "LibreHardwareMonitor could not read")]
    [InlineData("empty", "lhm", "LibreHardwareMonitor found no sensors")]
    [InlineData("future", "hwinfo", "clock do not agree")]
    [InlineData("melted", "hwinfo", "does not know")]
    public void Two_gathers_in_a_row_without_readings_are_said(string state, string source, string want)
    {
        StatusRecord[] once = [.. Interval2(T0, source: source), .. Interval2(T0 + 10, state, 0, 0, 1, source)];
        Assert.Equal(HealthState.Healthy, Evaluate(once, source).Sensors.State);
        var h = Evaluate([.. once, .. Interval2(T0 + 20, state, 0, 0, 1, source)], source);
        Assert.Equal((HealthState.Degraded, HealthState.Degraded), (h.Sensors.State, h.Overall));
        Assert.Contains(want, h.Sensors.Detail);
    }

    [Fact]
    public void Readings_that_cannot_be_stored_and_errors_are_said()
    {
        var h = Evaluate([.. Interval2(T0), .. Interval2(T0 + 10, "ok", 420, 0, 420)]).Sensors;
        Assert.Equal(HealthState.Degraded, h.State);
        Assert.Contains("420 were read, none could be written", h.Detail);
        h = Evaluate([.. Interval2(T0), .. Interval2(T0 + 10, "ok", 420, 418, 2)]).Sensors;
        Assert.Equal(HealthState.Degraded, h.State);
        Assert.Contains("with 2 errors", h.Detail);
    }

    [Fact]
    public void A_starting_collector_gets_time_then_it_is_said_that_it_does_not_report()
    {
        static StatusRecord[] Quiet(int n, int step) => [.. Enumerable.Range(1, n).SelectMany(i => Interval2(T0 + (step * i), null))];
        Assert.Equal(HealthState.Unknown, Evaluate(Quiet(2, 10)).Sensors.State);
        Assert.Contains("first report", Evaluate(Quiet(5, 1)).Sensors.Detail);
        // The first report was a bad one: that alone is no failure either.
        Assert.Equal((HealthState.Unknown, true), Evaluate(Interval2(T0, "failed", 0, 0, 1)).Sensors is var first ? (first.State, first.Detail.Contains("second report")) : default);
        foreach (var records in new[] { Quiet(6, 10), Quiet(10, 1), [.. Interval2(T0), .. Quiet(6, 10)] })
        {
            var h = Evaluate(records).Sensors;
            Assert.Equal(HealthState.Degraded, h.State);
            Assert.Contains("stopped reporting", h.Detail);
        }
    }

    [Fact]
    public void Another_sources_line_is_not_this_PCs_and_the_misnamed_game_is_still_said()
    {
        Assert.Equal(HealthState.Unknown, Evaluate([.. Interval2(T0), .. Interval2(T0 + 10)], "lhm").Sensors.State);
        Assert.Equal(new HealthLine(HealthState.Degraded, "restart HWiNFO: x"), Evaluate([.. Interval2(T0), .. Interval2(T0 + 10)], frameProblem: "restart HWiNFO: x").Sensors);
    }

    [Fact]
    public void The_scripts_give_the_same_health_for_the_same_status()
    {
        // Every state of the collector, through both programs.
        using var d = new TemporaryFolder();
        string[] states = ["ok", "repeated", "failed", "empty", "future", "out_of_order", "melted"];
        var cases = states.SelectMany(s => new[] { "hwinfo", "lhm" }.Select(source => (s, source))).ToList();
        for (var i = 0; i < cases.Count; i++)
        {
            var (state, source) = cases[i];
            d.Write($"{i}.json", Lines([.. Interval2(T0, source: source), .. Interval2(T0 + 10, state, 420, 418, 2, source), .. Interval2(T0 + 20, state, 420, 418, 2, source)]));
        }

        var now = At(T0 + 22);
        var scripts = Repository.TrayModule($$"""
            $now = [DateTimeOffset]::FromUnixTimeSeconds({{T0 + 22}})
            $all = foreach ($i in 0..{{cases.Count - 1}}) {
                $s = Read-TrayStatusFile -Path (Join-Path $env:WTF_TEST_0 "$i.json") -Now $now
                $h = Get-TrayHealth -Records $s.Records -ServiceState Running -Now $now -SensorSource @('hwinfo', 'lhm')[$i % 2]
                foreach ($l in $h.Collector, $h.HWiNFO, $h.InfluxDB) { "$($l.State): $($l.Detail)" }
                "$($h.SensorName) $($h.Overall)"
            }
            $all
            """, d.Path).EnumerateArray().Select(e => e.GetString()!).ToList();
        var program = cases.SelectMany((c, i) =>
        {
            var h = TrayHealth.Evaluate(new HealthInput(StatusFile.Read(d[$"{i}.json"], now).Records, "Running", now) { SensorSource = c.source });
            return new[] { h.Collector, h.Sensors, h.InfluxDb }.Select(l => $"{l.State}: {l.Detail}").Append($"{h.SensorName} {h.Overall}");
        }).ToList();
        Assert.Equal(scripts, program);
    }

    /// <summary>What a PC's Telegraf writes in an interval when the collector is silent: a record for each input.</summary>
    static StatusRecord[] WholePc(long time)
    {
        (string, string)[] Tags(string kind, string name) => [("alias", ""), (kind, name), ("wtf_collector", "wintelefluxana")];
        string[] inputs = ["internal", "cpu", "disk", "diskio", "mem", "swap", "system", "net", "win_perf_counters", "win_services", "win_eventlog", "exec", "nvidia_smi", "execd"];
        return
        [
            New("internal_agent", time, [("wtf_collector", "wintelefluxana")], ("gather_errors", 0), ("metrics_dropped", 0), ("metrics_gathered", 123456), ("metrics_written", 123456)),
            .. inputs.Select(n => New("internal_gather", time, Tags("input", n), ("errors", 0), ("metrics_gathered", 123456))),
            .. new[] { "influxdb", "file" }.Select(n => New("internal_write", time, Tags("output", n), ("buffer_limit", 100000), ("buffer_size", 0), ("errors", 0), ("metrics_dropped", 0), ("metrics_written", 100 * (time - T0)), ("write_errors", 0))),
        ];
    }

    [Theory]
    [InlineData(1)]
    [InlineData(5)]
    [InlineData(10)]
    public void Both_trays_read_enough_of_a_real_PCs_file_to_say_that_the_collector_is_silent(int interval)
    {
        using var d = new TemporaryFolder();
        d.Write("collector.json", Lines(Enumerable.Range(1, 60).SelectMany(i => WholePc(T0 + (interval * i)))));
        var now = At(T0 + (interval * 60) + 1);
        var h = TrayHealth.Evaluate(new HealthInput(StatusFile.Read(d["collector.json"], now).Records, "Running", now) { SensorSource = "lhm", IntervalSeconds = interval });
        Assert.Contains("the collector stopped reporting", h.Sensors.Detail);

        // As much as the script reads with the 2.0 collector.
        Assert.Contains($"if ($script:settings.SensorSource) {{ {StatusFile.DefaultMaxBytes} }}", Repository.Read(@"src\scripts\Start-Tray.ps1"));
        var script = Repository.TrayModule($"$now = [DateTimeOffset]::FromUnixTimeSeconds({now.ToUnixTimeSeconds()}); (Get-TrayHealth -Records (Read-TrayStatusFile -Path (Join-Path $env:WTF_TEST_0 'collector.json') "
            + $"-MaxBytes {StatusFile.DefaultMaxBytes} -Now $now).Records -ServiceState Running -Now $now -SensorSource lhm).HWiNFO.Detail", d.Path);
        Assert.Equal(h.Sensors.Detail, script.GetString());
    }

    [Fact]
    public void Names_the_kinds_of_readings_this_PC_does_not_give_and_why()
    {
        var s = new TraySettings { SensorSource = "lhm", MissingReadings = ["CPU temperature", "CPU power", "fan speeds from the motherboard"] };
        var gap = SensorGap.Find(s, pawnIoInstalled: false)!;
        Assert.Equal("Not measured: CPU temperature, CPU power and 1 more - the PawnIO driver is not installed", gap.Text);
        Assert.Contains("fan speeds from the motherboard", gap.Detail);
        Assert.Contains("-InstallPawnIO", gap.Detail);
        Assert.Contains("last hardware scan found none", SensorGap.Find(s, pawnIoInstalled: true)!.Text);
        Assert.DoesNotContain("PawnIO", SensorGap.Find(s with { MissingReadings = ["drive temperatures"] }, false)!.Text);
        Assert.Equal("Not measured: drive temperatures - HWiNFO did not list them", SensorGap.Find(s with { SensorSource = "hwinfo", MissingReadings = ["drive temperatures"] }, false)!.Text);
        Assert.Null(SensorGap.Find(s with { MissingReadings = [] }, false));
        Assert.Null(SensorGap.Find(s with { SensorSource = "" }, false));
        Assert.Null(SensorGap.Find(null, false));
    }
}

public class StatusFileTests : IDisposable
{
    readonly TemporaryFolder folder = new();

    public void Dispose() => folder.Dispose();

    StatusFile Read(long now, int maxBytes = StatusFile.DefaultMaxBytes) => StatusFile.Read(folder["collector.json"], At(now), maxBytes);

    [Fact]
    public void Skips_partial_and_malformed_lines_and_keeps_the_rest()
    {
        folder.Write("collector.json", Lines([.. Interval(T0), .. Interval(T0 + 10)]) + "{\"fields\":{\"metrics_wri\nnot json\n[1]\n\"x\"\n{\"name\":\"a\",\"timestamp\":\"soon\",\"fields\":{}}");
        var s = Read(T0 + 20);
        Assert.Equal((true, 8, 5), (s.Exists, s.Records.Count, s.Skipped));
    }

    [Fact]
    public void Reads_only_the_end_of_a_large_file_without_the_line_cut_in_half()
    {
        folder.Write("collector.json", Lines(Enumerable.Range(0, 200).SelectMany(i => Interval(T0 + (10 * i)))));
        var s = Read(T0 + 3000, 4096);
        Assert.InRange(s.Records.Count, 5, 39);
        Assert.Equal((0, T0 + 1990), (s.Skipped, s.Records.Max(r => r.Timestamp)));
    }

    [Fact]
    public void Drops_records_dated_in_the_future()
    {
        folder.Write("collector.json", Lines([.. Interval(T0), .. Interval(T0 + 7200)]));
        var s = Read(T0 + 10);
        Assert.Equal((4, 4), (s.Records.Count, s.Skipped));
    }

    [Fact]
    public void Also_reads_the_newest_rotated_file_when_the_current_one_was_just_started()
    {
        folder.Write("collector.2026-12-09T06-00-00.json", Lines([.. Interval(T0), .. Interval(T0 + 10), .. Interval(T0 + 20)]));
        folder.Write("collector.json", Lines(Interval(T0 + 30)));
        Assert.Equal(4, Read(T0 + 31).Records.Select(r => r.Timestamp).Distinct().Count());

        // Also when the new one has a whole interval of a PC with many inputs: one sample says nothing about InfluxDB.
        folder.Write("collector.json", Lines([.. Interval(T0 + 30), .. Enumerable.Range(0, 20).Select(i => New("internal_gather", T0 + 30, [("input", $"i{i}")], ("errors", 0)))]));
        var records = Read(T0 + 31).Records;
        Assert.Equal(4, records.Select(r => r.Timestamp).Distinct().Count());
        Assert.Equal(records.OrderBy(r => r.Timestamp).Select(r => r.Timestamp), records.Select(r => r.Timestamp));
        // Both together stay within the limit: a full current file leaves nothing for the older one.
        Assert.All(Read(T0 + 31, 1024).Records, r => Assert.Equal(T0 + 30, r.Timestamp));
    }

    [Fact]
    public void Reports_a_missing_file_and_reads_while_Telegraf_writes()
    {
        Assert.False(Read(T0).Exists);
        folder.Write("collector.json", Lines([.. Interval(T0), .. Interval(T0 + 10)]));
        using var telegraf = new FileStream(folder["collector.json"], FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
        Assert.Equal(8, Read(T0 + 12).Records.Count);
    }
}
