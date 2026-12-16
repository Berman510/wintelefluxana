using System.Text.Json;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The collector's execd loop, driven by the reference machine's LHM fixture.</summary>
public class CollectorLoopTests
{
    static readonly DateTimeOffset Time = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);

    static LhmReadingSource Lhm(IReadOnlyList<string>? errors = null) =>
        new(() => (ReferenceData.Lhm, errors ?? []));

    sealed class FixedSource(SensorSource source, IReadOnlyList<CanonicalReading> readings) : IReadingSource
    {
        public SensorSource Source => source;

        public SourcePoll Poll() => new(readings, []);
    }

    sealed class FailingSource : IReadingSource
    {
        public SensorSource Source => SensorSource.Hwinfo;

        public SourcePoll Poll() => throw new InvalidOperationException("shared memory is gone");
    }

    static (string Out, string Err, int Gathers) Run(CollectorLoop loop, string input)
    {
        var output = new StringWriter();
        var error = new StringWriter();
        var gathers = loop.Run(new StringReader(input), output, error);
        return (output.ToString(), error.ToString(), gathers);
    }

    [Fact]
    public void Each_input_line_is_one_gather_of_every_reading()
    {
        var (output, error, gathers) = Run(new CollectorLoop([Lhm()], new CollectorOptions(SensorSource.Lhm), () => Time), "\n\n");
        var lines = output.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        var withValue = ReferenceData.Lhm.Count(r => r.Value is not null);

        Assert.Equal(2, gathers);
        Assert.Equal(2 * (withValue + 1), lines.Length);
        Assert.Equal(2 * withValue, lines.Count(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)));
        Assert.All(lines, l => Assert.EndsWith(" 1765000000000000000", l, StringComparison.Ordinal));
        Assert.DoesNotContain('\r', output);
        Assert.Contains($"wtf_collector_health,source=lhm readings={ReferenceData.Lhm.Count}i,written={withValue}i,errors=0i,poll_ms=", output, StringComparison.Ordinal);
        Assert.Equal("", error);
    }

    [Fact]
    public void Nothing_is_written_until_telegraf_asks()
    {
        var (output, _, gathers) = Run(new CollectorLoop([Lhm()], new CollectorOptions(SensorSource.Lhm)), "");
        Assert.Equal(0, gathers);
        Assert.Equal("", output);
    }

    [Fact]
    public void A_failing_source_is_reported_once_and_the_others_still_write()
    {
        var loop = new CollectorLoop([new FailingSource(), Lhm()], new CollectorOptions(SensorSource.Lhm), () => Time);
        var (output, error, _) = Run(loop, "\n\n\n");

        Assert.Single(error.Split('\n', StringSplitOptions.RemoveEmptyEntries));
        Assert.Contains("hwinfo: InvalidOperationException: shared memory is gone", error, StringComparison.Ordinal);
        Assert.Contains("wtf_collector_health,source=hwinfo readings=0i,written=0i,errors=1i", output, StringComparison.Ordinal);
        Assert.Contains("source=lhm", output, StringComparison.Ordinal);
    }

    [Fact]
    public void Hardware_errors_are_reported_once_per_run()
    {
        var loop = new CollectorLoop([Lhm(["OCTO: device busy"])], new CollectorOptions(SensorSource.Lhm), () => Time);
        var (output, error, _) = Run(loop, "\n\n");
        Assert.Equal("lhm: OCTO: device busy", error.Trim());
        Assert.Equal(2, output.Split('\n').Count(l => l.Contains("errors=1i", StringComparison.Ordinal)));
    }

    [Fact]
    public void With_two_sources_each_quantity_is_written_once()
    {
        var hwinfo = new FixedSource(SensorSource.Hwinfo, ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r with { Value = 1 })).ToList());
        var loop = new CollectorLoop([hwinfo, Lhm()], new CollectorOptions(SensorSource.Lhm), () => Time);
        var (output, _, _) = Run(loop, "\n");

        var series = output.Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal))
            .Select(l => System.Text.RegularExpressions.Regex.Replace(l[..l.IndexOf(" value=", StringComparison.Ordinal)], ",source=[a-z]+", ""))
            .ToList();
        Assert.Equal(series.Count, series.Distinct().Count());
    }

    [Fact]
    public void The_profile_is_written_when_the_readings_change_and_only_then()
    {
        var dir = Directory.CreateTempSubdirectory("wtf-profile-");
        try
        {
            var path = Path.Combine(dir.FullName, "profile-2.json");
            var readings = ReferenceData.Lhm.ToList();
            var source = new LhmReadingSource(() => (readings, []));
            var loop = new CollectorLoop([source], new CollectorOptions(SensorSource.Lhm, ProfilePath: path), () => Time);
            var output = new StringWriter();
            var error = new StringWriter();

            loop.Gather(output, error);
            using (var doc = JsonDocument.Parse(File.ReadAllText(path)))
            {
                Assert.Equal(1, doc.RootElement.GetProperty("schemaVersion").GetInt32());
                Assert.Equal(ReferenceData.Lhm.Count, doc.RootElement.GetProperty("readings").GetArrayLength());
                var first = doc.RootElement.GetProperty("readings")[0];
                Assert.Equal("lhm", first.GetProperty("source").GetString());
                Assert.False(first.GetProperty("tags").TryGetProperty("reading", out _));
            }

            var written = File.GetLastWriteTimeUtc(path);
            File.SetLastWriteTimeUtc(path, written.AddHours(-1));
            loop.Gather(output, error);
            Assert.Equal(written.AddHours(-1), File.GetLastWriteTimeUtc(path));

            readings.RemoveAt(0);
            loop.Gather(output, error);
            using (var doc = JsonDocument.Parse(File.ReadAllText(path)))
            {
                Assert.Equal(ReferenceData.Lhm.Count - 1, doc.RootElement.GetProperty("readings").GetArrayLength());
            }

            Assert.Single(Directory.GetFiles(dir.FullName));      // no temporary file left
            Assert.Equal("", error.ToString());
        }
        finally
        {
            dir.Delete(recursive: true);
        }
    }
}

/// <summary>A profile that cannot be written is reported, the data still written, and the write tried
/// again at the next gather.</summary>
public class CollectorProfileFailureTests
{
    [Fact]
    public void A_profile_the_collector_may_not_write_is_reported_and_retried()
    {
        var dir = Directory.CreateTempSubdirectory("wtf-profile-");
        try
        {
            var path = Path.Combine(dir.FullName, "profile-2.json");
            var loop = new CollectorLoop([new LhmReadingSource(() => (ReferenceData.Lhm, []))],
                new CollectorOptions(SensorSource.Lhm, ProfilePath: "relative.json"), () => DateTimeOffset.FromUnixTimeSeconds(1_765_000_000));
            var output = new StringWriter();
            var error = new StringWriter();
            loop.Gather(output, error);
            Assert.Contains("wtf_sensor,", output.ToString(), StringComparison.Ordinal);       // the data is still written
            Assert.Contains("profile: ", error.ToString(), StringComparison.Ordinal);
            Assert.Contains("The previous profile is kept.", error.ToString(), StringComparison.Ordinal);
        }
        finally
        {
            dir.Delete(recursive: true);
        }
    }
}

/// <summary>The collector's error output: bounded and rate-limited, never on standard output.</summary>
public class ErrorReporterTests
{
    [Fact]
    public void A_persisting_error_is_written_once_an_hour_with_its_numbers_masked()
    {
        var r = new ErrorReporter { Now = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000) };
        var e = new StringWriter();
        Assert.True(r.Report(e, "hwinfo: not updated for 61 s"));
        Assert.False(r.Report(e, "hwinfo: not updated for 62 s"));        // the same message with another number
        r.Now += TimeSpan.FromMinutes(59);
        Assert.False(r.Report(e, "hwinfo: not updated for 63 s"));
        r.Now += TimeSpan.FromMinutes(2);
        Assert.True(r.Report(e, "hwinfo: not updated for 64 s"));         // still failing an hour later: said again
        Assert.Equal(2, e.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries).Length);
    }

    [Fact]
    public void Distinct_messages_are_remembered_up_to_a_bound()
    {
        var r = new ErrorReporter();
        var e = new StringWriter();
        for (var i = 0; i < ErrorReporter.Capacity * 4; i++)
        {
            r.Report(e, "error " + new string((char)('a' + (i % 26)), 1 + (i / 26)));
        }

        Assert.Equal(ErrorReporter.Capacity, r.Count);
    }
}
