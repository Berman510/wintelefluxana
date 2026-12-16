using System.Text.Json;
using System.Text;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The HWiNFO shared-memory reader, on blocks built with HWiNFO's layout from the reference
/// machine's profile (a dump of a real PC's block carries its drive serials, so none is committed).</summary>
public class HwinfoSharedMemoryTests
{
    static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);

    /// <summary>A block in HWiNFO's SM2 layout. <paramref name="sensorSize"/> and <paramref name="readingSize"/>
    /// can be larger than the minimum, as newer HWiNFO versions make them.</summary>
    internal static byte[] Block(
        IReadOnlyList<HwinfoReading> readings,
        DateTimeOffset pollTime,
        uint sensorSize = 264,
        uint readingSize = 316,
        uint signature = 0x53695748,
        Func<string, byte[]>? encode = null)
    {
        encode ??= s => Encoding.UTF8.GetBytes(s);
        var sensors = readings.Select(r => r.SensorName).Distinct().ToList();
        const int header = 44;
        var sOff = (uint)header;
        var rOff = sOff + (sensorSize * (uint)sensors.Count);
        var b = new byte[rOff + (readingSize * (uint)readings.Count)];
        void U32(int o, uint v) => BitConverter.GetBytes(v).CopyTo(b, o);
        void Text(int o, int len, string s)
        {
            var bytes = encode(s);
            Array.Copy(bytes, 0, b, o, Math.Min(bytes.Length, len - 1));
        }

        U32(0, signature);
        U32(4, 2);
        U32(8, 0);
        BitConverter.GetBytes(pollTime.ToUnixTimeSeconds()).CopyTo(b, 12);
        U32(20, sOff); U32(24, sensorSize); U32(28, (uint)sensors.Count);
        U32(32, rOff); U32(36, readingSize); U32(40, (uint)readings.Count);
        for (var i = 0; i < sensors.Count; i++)
        {
            var o = (int)(sOff + (i * sensorSize));
            Text(o + 8, 128, "original " + sensors[i]);
            Text(o + 136, 128, sensors[i]);
        }

        string[] types = ["none", "temp", "volt", "fan", "current", "power", "clock", "usage", "other"];
        for (var i = 0; i < readings.Count; i++)
        {
            var r = readings[i];
            var o = (int)(rOff + (i * readingSize));
            BitConverter.GetBytes(Array.IndexOf(types, r.Type)).CopyTo(b, o);
            U32(o + 4, (uint)sensors.IndexOf(r.SensorName));
            U32(o + 8, r.ReadingId ?? (uint)(0x1000 + i));
            Text(o + 12, 128, "original " + r.ReadingName);
            Text(o + 140, 128, r.ReadingName);
            Text(o + 268, 16, r.Unit);
            BitConverter.GetBytes(r.Value ?? double.NaN).CopyTo(b, o + 284);
        }

        return b;
    }

    static List<HwinfoReading> Reference() =>
        ReferenceData.Hwinfo.Select((r, i) => r with { Value = i + 0.5 }).ToList();

    [Fact]
    public void The_reference_machine_reads_back_as_its_profile()
    {
        var rows = Reference();
        var snap = HwinfoSharedMemory.Parse(Block(rows, Now));

        Assert.Equal(rows, snap.Readings.Select(r => r with { ReadingId = null }));
        Assert.Equal(Enumerable.Range(0, rows.Count).Select(i => (uint?)(0x1000 + i)), snap.Readings.Select(r => r.ReadingId));
        Assert.Equal(Now, snap.PollTime);
        Assert.Equal((2u, 0u), (snap.Version, snap.Revision));
    }

    [Fact]
    public void Larger_elements_of_newer_versions_are_read_by_their_stated_size()
    {
        var rows = Reference();
        Assert.Equal(rows, HwinfoSharedMemory.Parse(Block(rows, Now, sensorSize: 392, readingSize: 460)).Readings.Select(r => r with { ReadingId = null }));
    }

    [Fact]
    public void The_degree_sign_reads_in_utf8_and_in_ansi()
    {
        var row = new HwinfoReading("CPU [#0]: AMD Ryzen 7 9850X3D: Enhanced", "CPU (Tctl/Tdie)", "temp", "°C", 55);
        Assert.Equal("°C", HwinfoSharedMemory.Parse(Block([row], Now)).Readings[0].Unit);
        Assert.Equal("°C", HwinfoSharedMemory.Parse(Block([row], Now, encode: s => Encoding.Latin1.GetBytes(s))).Readings[0].Unit);
    }

    [Theory]
    [InlineData("dead", "marked DEAD")]
    [InlineData("signature", "signature 0x12345678")]
    [InlineData("short", "truncated")]
    [InlineData("small-elements", "Unsupported HWiNFO shared memory layout")]
    [InlineData("past-end", "past the end")]
    [InlineData("counts", "Implausible")]
    [InlineData("version", "Unsupported HWiNFO shared memory layout version")]
    [InlineData("version-3", "Unsupported HWiNFO shared memory layout version")]
    [InlineData("poll-time", "not a plausible Unix timestamp")]
    [InlineData("header-table", "inside the 44-byte header")]
    [InlineData("overlap", "tables overlap")]
    public void A_block_that_is_not_a_usable_table_fails_with_its_reason(string damage, string message)
    {
        var b = Block(Reference(), Now);
        switch (damage)
        {
            case "dead": BitConverter.GetBytes(0x44414544u).CopyTo(b, 0); break;
            case "signature": BitConverter.GetBytes(0x12345678u).CopyTo(b, 0); break;
            case "short": b = b[..40]; break;
            case "small-elements": BitConverter.GetBytes(200u).CopyTo(b, 36); break;
            case "past-end": b = b[..^1]; break;
            case "counts": BitConverter.GetBytes(70000u).CopyTo(b, 40); break;
            case "version": BitConverter.GetBytes(0xFFFF0000u).CopyTo(b, 4); break;
            case "version-3": BitConverter.GetBytes(3u).CopyTo(b, 4); break;      // a layout this reader does not know
            case "poll-time": BitConverter.GetBytes(long.MaxValue).CopyTo(b, 12); break;
            case "header-table": BitConverter.GetBytes(8u).CopyTo(b, 20); break;
            case "overlap":
                // the reading table moved into the sensor table's space (rOff = end of the first sensor)
                BitConverter.GetBytes(BitConverter.ToUInt32(b, 20) + BitConverter.ToUInt32(b, 24)).CopyTo(b, 32);
                break;
        }

        var ex = Assert.Throws<InvalidDataException>(() => HwinfoSharedMemory.Parse(b));
        Assert.Contains(message, ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void A_reading_of_an_unknown_sensor_is_skipped_and_nan_has_no_value()
    {
        var rows = Reference().Take(3).ToList();
        rows[2] = rows[2] with { Value = double.NaN };
        var b = Block(rows, Now);
        var rOff = BitConverter.ToUInt32(b, 32);
        BitConverter.GetBytes(99u).CopyTo(b, (int)rOff + 4);   // the first reading points at sensor 99

        var snap = HwinfoSharedMemory.Parse(b);
        Assert.Equal(2, snap.Readings.Count);
        Assert.Null(snap.Readings[1].Value);
    }

    [Fact]
    public void A_field_without_a_nul_terminator_and_invalid_utf8_still_reads()
    {
        var b = Block(Reference().Take(1).ToList(), Now);
        var field = (int)BitConverter.ToUInt32(b, 20) + 136;      // the sensor's name field
        for (var i = 0; i < 64; i++) b[field + i] = (byte)'A';
        b[field + 64] = 0xFF;                                      // invalid UTF-8: the field falls back to ANSI
        for (var i = 65; i < 128; i++) b[field + i] = (byte)'B';

        var name = Assert.Single(HwinfoSharedMemory.Parse(b).Readings).SensorName;
        Assert.Equal(128, name.Length);                            // no NUL: the whole field is the name
        Assert.Equal(new string('A', 64) + "ÿ" + new string('B', 63), name);
    }

    [Fact]
    public void The_parser_accepts_its_own_maximum_table_within_the_copy_limit()
    {
        // The largest table the parser allows: 4096 sensors and 65536 readings at the minimum element
        // sizes. It must fit the copy limit, or the limit would reject real data.
        const int header = 44, sensorSize = 264, readingSize = 316;
        const uint sensorCount = 4096, readingCount = 65536;
        var rOff = (uint)(header + (long)sensorSize * sensorCount);
        var b = new byte[rOff + (int)(readingSize * readingCount)];
        void U32(int o, uint v) => BitConverter.GetBytes(v).CopyTo(b, o);
        U32(0, 0x53695748); U32(4, 2); U32(8, 0);
        BitConverter.GetBytes(Now.ToUnixTimeSeconds()).CopyTo(b, 12);
        U32(20, header); U32(24, sensorSize); U32(28, sensorCount);
        U32(32, rOff); U32(36, readingSize); U32(40, readingCount);
        for (var i = 0; i < sensorCount; i++)
        {
            Encoding.UTF8.GetBytes($"Sensor {i}").CopyTo(b, header + i * sensorSize + 136);
        }

        for (var i = 0u; i < readingCount; i++)
        {
            var o = rOff + (int)(i * readingSize);
            BitConverter.GetBytes((int)(i % 9)).CopyTo(b, o);                    // type index
            BitConverter.GetBytes((int)(i % sensorCount)).CopyTo(b, o + 4);      // sensor index
            Encoding.UTF8.GetBytes($"Reading {i}").CopyTo(b, o + 140);
            Encoding.UTF8.GetBytes("°C").CopyTo(b, o + 268);
            BitConverter.GetBytes(1.5).CopyTo(b, o + 284);
        }

        Assert.True(b.Length <= HwinfoSharedMemory.MaxBlockBytes,
            $"the copy limit must not reject the parser's own maximum table ({b.Length} bytes)");
        Assert.Equal((int)readingCount, HwinfoSharedMemory.Parse(b).Readings.Count);
    }

    [Fact]
    public void The_source_reports_a_busy_mutex_and_an_unreadable_mapping_as_skipped_polls()
    {
        var busy = new HwinfoReadingSource(() => throw new TimeoutException("the table kept changing"), TimeSpan.FromSeconds(60)).Poll();
        Assert.Empty(busy.Readings);
        Assert.Contains("updating its shared-memory table", Assert.Single(busy.Errors), StringComparison.Ordinal);
        Assert.Contains("the table kept changing", Assert.Single(busy.Errors), StringComparison.Ordinal);   // the reader's reason, not a guess

        var io = new HwinfoReadingSource(() => throw new IOException("the mapping vanished mid-copy"), TimeSpan.FromSeconds(60)).Poll();
        Assert.Contains("cannot be read", Assert.Single(io.Errors), StringComparison.Ordinal);

        var denied = new HwinfoReadingSource(() => throw new UnauthorizedAccessException(), TimeSpan.FromSeconds(60)).Poll();
        Assert.Contains("not accessible", Assert.Single(denied.Errors), StringComparison.Ordinal);
    }

    [Fact]
    public void A_repeated_table_carries_its_own_time_and_the_collector_writes_it_once()
    {
        var current = Block(Reference(), Now);
        var now = Now;
        var source = new HwinfoReadingSource(() => current, TimeSpan.FromSeconds(60), () => now);
        var loop = new CollectorLoop([source], new CollectorOptions(SensorSource.Hwinfo), () => now);
        string Gather()
        {
            var o = new StringWriter();
            var e = new StringWriter();
            loop.Gather(o, e);
            Assert.Equal("", e.ToString());                     // a table HWiNFO has not updated yet is normal, not an error
            return o.ToString();
        }

        var first = Gather();
        Assert.Equal(422, Lines(first).Count(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)));
        Assert.All(Lines(first).Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)), l => Assert.EndsWith(" " + Ns(Now), l, StringComparison.Ordinal));

        now = Now.AddMilliseconds(500);                         // polled again before HWiNFO's next update
        var repeated = Gather();
        Assert.DoesNotContain("wtf_sensor,", repeated, StringComparison.Ordinal);
        Assert.Contains("written=0i", repeated, StringComparison.Ordinal);
        Assert.Contains("state=\"repeated\"", repeated, StringComparison.Ordinal);
        Assert.EndsWith(" " + Ns(now), Lines(repeated).Single(), StringComparison.Ordinal);   // health at gather time

        current = Block(Reference(), Now.AddSeconds(2));        // HWiNFO's next table
        now = Now.AddSeconds(2).AddMilliseconds(300);
        var next = Gather();
        Assert.Equal(422, Lines(next).Count(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)));
        Assert.All(Lines(next).Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)), l => Assert.EndsWith(" " + Ns(Now.AddSeconds(2)), l, StringComparison.Ordinal));
    }

    [Fact]
    public void Out_of_order_future_and_clock_moved_back_observations_are_handled()
    {
        var current = Block(Reference(), Now);
        var now = Now;
        var loop = new CollectorLoop([new HwinfoReadingSource(() => current, TimeSpan.FromSeconds(60), () => now)], new CollectorOptions(SensorSource.Hwinfo), () => now);
        (string Out, string Err) Gather()
        {
            var o = new StringWriter();
            var e = new StringWriter();
            loop.Gather(o, e);
            return (o.ToString(), e.ToString());
        }

        Assert.Contains("wtf_sensor,", Gather().Out, StringComparison.Ordinal);

        // An older table after a newer one (a restarted provider replaying, a corrupt header): not written.
        now = Now.AddSeconds(5);
        current = Block(Reference(), Now.AddSeconds(-3));
        var older = Gather();
        Assert.DoesNotContain("wtf_sensor,", older.Out, StringComparison.Ordinal);
        Assert.Contains("state=\"out_of_order\"", older.Out, StringComparison.Ordinal);
        Assert.Contains("older than the last one written", older.Err, StringComparison.Ordinal);

        // A failed read in between does not move the baseline: the next newer table is written.
        current = [1, 2, 3];
        Assert.Contains("state=\"failed\"", Gather().Out, StringComparison.Ordinal);
        current = Block(Reference(), Now.AddSeconds(5));
        Assert.Contains("wtf_sensor,", Gather().Out, StringComparison.Ordinal);

        // The clock is set back an hour; HWiNFO's table follows the clock. Writing resumes from the new
        // time instead of waiting an hour for the clock to pass the last written observation.
        now = Now.AddHours(-1);
        current = Block(Reference(), Now.AddHours(-1).AddSeconds(-1));
        var back = Gather();
        Assert.Contains("wtf_sensor,", back.Out, StringComparison.Ordinal);
        Assert.Contains("the clock moved back", back.Err, StringComparison.Ordinal);
        Assert.All(Lines(back.Out).Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)),
            l => Assert.EndsWith(" " + Ns(Now.AddHours(-1).AddSeconds(-1)), l, StringComparison.Ordinal));
        // The baseline moved to the new time: the same table again is a repeat, not another clock change.
        var again = Gather();
        Assert.Contains("state=\"repeated\"", again.Out, StringComparison.Ordinal);
        Assert.Equal("", again.Err);
    }

    [Theory]
    [InlineData("out_of_order")]
    [InlineData("future")]
    public void A_rejected_observation_leaves_the_last_written_time_alone(string rejected)
    {
        var current = Block(Reference(), Now);
        var now = Now.AddSeconds(1);
        var loop = new CollectorLoop([new HwinfoReadingSource(() => current, TimeSpan.FromSeconds(60), () => now)], new CollectorOptions(SensorSource.Hwinfo), () => now);
        string Gather()
        {
            var o = new StringWriter();
            loop.Gather(o, new StringWriter());
            return o.ToString();
        }

        Assert.Contains("state=\"ok\"", Gather(), StringComparison.Ordinal);
        current = Block(Reference(), rejected == "future" ? Now.AddSeconds(30) : Now.AddSeconds(-3));
        Assert.Contains($"state=\"{rejected}\"", Gather(), StringComparison.Ordinal);
        current = Block(Reference(), Now);                       // the table written first, again
        var again = Gather();
        Assert.Contains("state=\"repeated\"", again, StringComparison.Ordinal);
        Assert.DoesNotContain("wtf_sensor,", again, StringComparison.Ordinal);
    }

    [Fact]
    public void An_observation_at_the_skew_limit_is_written_and_one_tick_past_it_is_not()
    {
        string Gather(DateTimeOffset at)
        {
            var o = new StringWriter();
            new CollectorLoop([new FixedObservation(at)], new CollectorOptions(SensorSource.Hwinfo), () => Now).Gather(o, new StringWriter());
            return o.ToString();
        }

        Assert.Contains("state=\"ok\"", Gather(Now + CollectorLoop.MaxFutureSkew), StringComparison.Ordinal);
        Assert.Contains("state=\"future\"", Gather(Now + CollectorLoop.MaxFutureSkew + TimeSpan.FromTicks(1)), StringComparison.Ordinal);
    }

    [Fact]
    public void A_gather_that_writes_nothing_leaves_the_profile_as_it_was()
    {
        var dir = Directory.CreateTempSubdirectory("wtf-profile-");
        try
        {
            var path = Path.Combine(dir.FullName, "profile-2.json");
            object current = Block(Reference(), Now);
            var now = Now;
            var loop = new CollectorLoop([new HwinfoReadingSource(() => current is byte[] b ? b : throw new IOException("gone"), TimeSpan.FromSeconds(60), () => now)],
                new CollectorOptions(SensorSource.Hwinfo, ProfilePath: path), () => now);
            void Gather() => loop.Gather(new StringWriter(), new StringWriter());

            Gather();
            var count = JsonDocument.Parse(File.ReadAllText(path)).RootElement.GetProperty("readings").GetArrayLength();
            Assert.Equal(422, count);
            var written = File.GetLastWriteTimeUtc(path).AddHours(-1);
            File.SetLastWriteTimeUtc(path, written);

            now = Now.AddMilliseconds(500);                          // the same table: repeated
            Gather();
            current = "failed";                                      // a failed read
            Gather();

            Assert.Equal(422, JsonDocument.Parse(File.ReadAllText(path)).RootElement.GetProperty("readings").GetArrayLength());
            Assert.Equal(written, File.GetLastWriteTimeUtc(path));
        }
        finally
        {
            dir.Delete(recursive: true);
        }
    }

    [Fact]
    public void An_observation_ahead_of_the_clock_is_not_written()
    {
        var future = new FixedObservation(Now.AddSeconds(30));
        var loop = new CollectorLoop([future], new CollectorOptions(SensorSource.Hwinfo), () => Now);
        var o = new StringWriter();
        var e = new StringWriter();
        loop.Gather(o, e);
        Assert.DoesNotContain("wtf_sensor,", o.ToString(), StringComparison.Ordinal);
        Assert.Contains("state=\"future\"", o.ToString(), StringComparison.Ordinal);
        Assert.Contains("ahead of the clock", e.ToString(), StringComparison.Ordinal);
    }

    sealed class FixedObservation(DateTimeOffset at) : IReadingSource
    {
        public SensorSource Source => SensorSource.Hwinfo;

        public SourcePoll Poll() => new([HwinfoMapper.ToCanonical(Reference()[0])], [], at);
    }

    static string[] Lines(string output) => output.Split('\n', StringSplitOptions.RemoveEmptyEntries);

    static string Ns(DateTimeOffset t) => ((t.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) * 100).ToString(System.Globalization.CultureInfo.InvariantCulture);

    [Fact]
    public void A_clock_jump_reports_a_recent_table_either_stale_or_from_the_future()
    {
        var block = Block(Reference(), Now.AddSeconds(-10));

        // The clock steps backwards an hour: the block, written 10 s ago, is now "from the future".
        var backwards = new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now.AddHours(-1)).Poll();
        Assert.Empty(backwards.Readings);
        Assert.Contains("in the future", Assert.Single(backwards.Errors), StringComparison.Ordinal);
        Assert.Null(backwards.ObservedAt);

        // The clock steps forward an hour: the same block is stale, not current.
        var forwards = new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now.AddHours(1)).Poll();
        Assert.Empty(forwards.Readings);
        Assert.Contains("not been updated", Assert.Single(forwards.Errors), StringComparison.Ordinal);
        Assert.Null(forwards.ObservedAt);

        // Before either jump the same block is fresh, and its observation time is the table's own.
        var fresh = new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now).Poll();
        Assert.Empty(fresh.Errors);
        Assert.Equal(Now.AddSeconds(-10), fresh.ObservedAt);
    }

    [Fact]
    public void The_source_maps_fresh_data_and_reports_stale_or_missing_data()
    {
        var block = Block(Reference(), Now);
        var fresh = new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now.AddSeconds(5)).Poll();
        Assert.Empty(fresh.Errors);
        Assert.Equal(422, fresh.Readings.Count);
        Assert.All(fresh.Readings, r => Assert.Equal(SensorSource.Hwinfo, r.Source));

        var stale = new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now.AddMinutes(5)).Poll();
        Assert.Empty(stale.Readings);
        Assert.Contains("not been updated", Assert.Single(stale.Errors), StringComparison.Ordinal);

        var missing = new HwinfoReadingSource(() => throw new FileNotFoundException(), TimeSpan.FromSeconds(60)).Poll();
        Assert.Contains("Shared Memory Support", Assert.Single(missing.Errors), StringComparison.Ordinal);

        var dead = Block(Reference(), Now, signature: 0x44414544);
        Assert.Contains("DEAD", Assert.Single(new HwinfoReadingSource(() => dead, TimeSpan.FromSeconds(60)).Poll().Errors), StringComparison.Ordinal);
    }

    [Fact]
    public void Readings_listed_twice_under_one_name_are_told_apart_by_their_id()
    {
        var a = new HwinfoReading("dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Core (NVVDD) Output Power", "power", "W", 6.29) { ReadingId = 0x7000021 };
        var b = new HwinfoReading("dGPU [#0]: NVIDIA GeForce RTX 5090", "GPU Core (NVVDD) Output Power", "power", "W", 5.86) { ReadingId = 0x7000020 };
        var mapped = HwinfoReadingSource.Distinguish([a, b]);

        Assert.Equal(2, mapped.Select(r => r.MetricKey).Distinct().Count());
        var plain = Assert.Single(mapped, r => !r.Tags.ContainsKey("hwinfoReading"));
        Assert.Equal(5.86, plain.Value);                       // the lower id keeps the 1.x key
        Assert.Equal(HwinfoMapper.ToCanonical(b).MetricKey, plain.MetricKey);
        Assert.Equal("07000021", Assert.Single(mapped, r => r.Tags.ContainsKey("hwinfoReading")).Tags["hwinfoReading"]);
    }

    [Fact]
    public void Through_the_collector_hwinfo_writes_one_line_per_series()
    {
        var block = Block(Reference(), Now);
        var loop = new CollectorLoop([new HwinfoReadingSource(() => block, TimeSpan.FromSeconds(60), () => Now)], new CollectorOptions(SensorSource.Hwinfo), () => Now);
        var output = new StringWriter();
        loop.Gather(output, new StringWriter());
        var lines = output.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries);

        // The profile's one duplicate row is two readings in shared memory: both are written.
        Assert.Equal(422, lines.Count(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)));
        Assert.Single(lines, l => l.Contains("hwinfoReading=", StringComparison.Ordinal));
        Assert.Contains("wtf_collector_health,source=hwinfo readings=422i,written=422i,errors=0i", output.ToString(), StringComparison.Ordinal);
    }
}
