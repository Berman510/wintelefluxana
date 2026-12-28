using System.Runtime.Versioning;
using System.Text.Json;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The one-shot sensor scan (<c>Wtf.Collector profile</c>), with fake sources and fake time.</summary>
public sealed class ProfileScanTests : IDisposable
{
    static readonly DateTimeOffset Time = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);

    readonly DirectoryInfo dir = Directory.CreateTempSubdirectory("wtf-scan-");

    public void Dispose() => dir.Delete(recursive: true);

    string Out => Path.Combine(dir.FullName, "scan.json");

    /// <summary>Plays one poll after another, then repeats the last.</summary>
    sealed class ScriptedSource(params Func<SourcePoll>[] polls) : IReadingSource
    {
        public int Polls { get; private set; }

        public SensorSource Source => SensorSource.Lhm;

        public SourcePoll Poll() => polls[Math.Min(Polls++, polls.Length - 1)]();
    }

    static CanonicalReading Reading(string rail, double? value, string sourceName = "+12V", IReadOnlyDictionary<string, string?>? tags = null) =>
        new(ComponentKind.Board, "board", "board_voltage", CanonicalUnit.Volt, SensorSource.Lhm, value, "chip", sourceName,
            tags ?? new Dictionary<string, string?> { ["rail"] = rail });

    static Func<SourcePoll> Gives(params CanonicalReading[] readings) => () => new SourcePoll(readings, []);

    static Func<SourcePoll> Fails(string error) => () => new SourcePoll([], [error]);

    sealed record Result(int Exit, string Output, string Error, TimeSpan Elapsed)
    {
        public string[] ErrorLines => Error.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => l.TrimEnd('\r')).ToArray();
    }

    Result Scan(IReadingSource source, int seconds = 2, string? outPath = null, bool requireProtectedFolder = false, TimeSpan pollTakes = default)
    {
        var output = new StringWriter();
        var error = new StringWriter();
        var now = TimeSpan.Zero;
        var timed = pollTakes == default ? source : new SlowSource(source, () => now += pollTakes);
        var exit = ProfileScan.Run(
            timed, new ProfileScan.Request(source.Source, outPath ?? Out, seconds), requireProtectedFolder,
            output, error, () => now, wait => now += wait, () => Time);
        return new Result(exit, output.ToString(), error.ToString(), now);
    }

    sealed class SlowSource(IReadingSource inner, Action spend) : IReadingSource
    {
        public SensorSource Source => inner.Source;

        public SourcePoll Poll()
        {
            spend();
            return inner.Poll();
        }
    }

    JsonElement[] Written()
    {
        using var doc = JsonDocument.Parse(File.ReadAllText(Out));
        return doc.RootElement.GetProperty("readings").EnumerateArray().Select(e => e.Clone()).ToArray();
    }

    Dictionary<string, bool> RailsWithValue() =>
        Written().ToDictionary(r => r.GetProperty("tags").GetProperty("rail").GetString()!, r => r.GetProperty("hasValue").GetBoolean());

    [Fact]
    public void A_reading_seen_in_any_poll_is_listed()
    {
        var result = Scan(new ScriptedSource(Gives(Reading("a", 1), Reading("b", 2)), Gives(Reading("b", 2), Reading("c", 3)), Gives(Reading("d", 4))));

        Assert.Equal(0, result.Exit);
        Assert.Equal(["a", "b", "c", "d"], RailsWithValue().Keys.Order(StringComparer.Ordinal));
        Assert.Equal("", result.Error);
        Assert.Contains("4 readings (4 with a value) from lhm written to " + Out, result.Output, StringComparison.Ordinal);
    }

    [Fact]
    public void HasValue_says_whether_any_poll_gave_a_finite_value()
    {
        var result = Scan(new ScriptedSource(
            Gives(Reading("never", null), Reading("later", null), Reading("once", 1), Reading("nan", double.NaN), Reading("infinite", double.PositiveInfinity)),
            Gives(Reading("never", null), Reading("later", 0), Reading("once", null), Reading("nan", double.NaN), Reading("infinite", double.NegativeInfinity))));

        Assert.Equal(0, result.Exit);
        var rails = RailsWithValue();
        Assert.False(rails["never"]);
        Assert.False(rails["nan"]);
        Assert.False(rails["infinite"]);
        Assert.True(rails["later"]);
        Assert.True(rails["once"]);
        Assert.Contains("5 readings (2 with a value)", result.Output, StringComparison.Ordinal);
    }

    [Fact]
    public void Readings_without_any_value_are_still_a_successful_scan()
    {
        var result = Scan(new ScriptedSource(Gives(Reading("a", null))));
        Assert.Equal(0, result.Exit);
        Assert.False(RailsWithValue()["a"]);
    }

    [Fact]
    public void A_poll_that_throws_between_good_ones_is_a_warning()
    {
        var source = new ScriptedSource(Gives(Reading("a", 1)), () => throw new InvalidOperationException("driver\r\ngone"), Gives(Reading("b", 2)));
        var result = Scan(source);

        Assert.Equal(0, result.Exit);
        Assert.Equal(["a", "b"], RailsWithValue().Keys.Order(StringComparer.Ordinal));
        Assert.Equal(["warning: lhm: InvalidOperationException: driver gone"], result.ErrorLines);
    }

    [Fact]
    public void A_repeated_error_is_warned_once()
    {
        var result = Scan(new ScriptedSource(Fails("disk 1 busy"), Gives(Reading("a", 1)), Fails("disk 2 busy")), seconds: 4);
        Assert.Equal(0, result.Exit);
        Assert.Equal(["warning: lhm: disk 1 busy"], result.ErrorLines);
    }

    public static TheoryData<string, string?> NothingRead => new()
    {
        { "failed", "HWiNFO shared memory not found" },
        { "empty", null },
    };

    [Theory]
    [MemberData(nameof(NothingRead))]
    public void Nothing_read_is_a_failure_that_creates_no_file(string kind, string? error)
    {
        var result = Scan(new ScriptedSource(kind == "failed" ? Fails(error!) : Gives()));

        Assert.Equal(1, result.Exit);
        var line = Assert.Single(result.ErrorLines);
        Assert.StartsWith("no readings from lhm; nothing was written", line, StringComparison.Ordinal);
        if (error is not null)
        {
            Assert.EndsWith(": " + error, line, StringComparison.Ordinal);
        }

        Assert.Equal("", result.Output);
        Assert.Empty(dir.EnumerateFiles());
    }

    [Fact]
    public void Nothing_read_leaves_an_existing_file_as_it_was()
    {
        File.WriteAllText(Out, "previous");
        var written = DateTime.UtcNow.AddHours(-1);
        File.SetLastWriteTimeUtc(Out, written);

        var result = Scan(new ScriptedSource(() => throw new IOException("gone\nfor good")));

        Assert.Equal(1, result.Exit);
        Assert.Single(result.ErrorLines);
        Assert.Equal("previous", File.ReadAllText(Out));
        Assert.Equal(written, File.GetLastWriteTimeUtc(Out));
        Assert.Equal(["scan.json"], dir.EnumerateFiles().Select(f => f.Name));
    }

    [Fact]
    public void A_file_that_cannot_be_written_is_a_one_line_failure()
    {
        var result = Scan(
            new ScriptedSource(Fails("busy"), Gives(Reading("a", 1))),
            outPath: Path.Combine(dir.FullName, "missing", "scan.json"));

        Assert.Equal(1, result.Exit);
        Assert.StartsWith("profile not written: ", Assert.Single(result.ErrorLines), StringComparison.Ordinal);
        Assert.Equal("", result.Output);
        Assert.Empty(dir.EnumerateFileSystemInfos());
    }

    [Fact]
    [SupportedOSPlatform("windows")]
    public void A_privileged_scan_keeps_the_profile_folder_rule()
    {
        File.WriteAllText(Out, "previous");   // the temporary folder is the user's own, not administrators-only
        var result = Scan(new ScriptedSource(Gives(Reading("a", 1))), requireProtectedFolder: true);

        Assert.Equal(1, result.Exit);
        Assert.Contains("not administrators-only", Assert.Single(result.ErrorLines), StringComparison.Ordinal);
        Assert.Equal("previous", File.ReadAllText(Out));
    }

    [Theory]
    [InlineData(1, 0, 2)]
    [InlineData(5, 0, 6)]
    [InlineData(10, 2, 4)]    // slow polls (2 s each): the period still ends the scan
    [InlineData(2, 30, 2)]    // a poll longer than the period: polled twice all the same
    public void The_source_is_polled_over_the_period(int seconds, int pollSeconds, int polls)
    {
        var source = new ScriptedSource(Gives(Reading("a", 1)));
        var result = Scan(source, seconds, pollTakes: TimeSpan.FromSeconds(pollSeconds));

        Assert.Equal(0, result.Exit);
        Assert.Equal(polls, source.Polls);
        Assert.True(result.Elapsed >= TimeSpan.FromSeconds(seconds));
    }

    [Fact]
    public void The_output_does_not_depend_on_the_order_readings_come_in()
    {
        var a = Reading("a", 1);
        var b = Reading("b", null);
        var named = Reading("c", 1, "first name");
        var renamed = Reading("c", 2, "second name");

        Scan(new ScriptedSource(Gives(a, b, named), Gives(renamed, b, a)));
        var first = File.ReadAllText(Out);
        Scan(new ScriptedSource(Gives(a, b, renamed), Gives(named, b, a)));

        Assert.Equal(first, File.ReadAllText(Out));
        Assert.Equal(["a", "b", "c"], Written().Select(r => r.GetProperty("tags").GetProperty("rail").GetString()!));
    }

    [Fact]
    public void Readings_line_protocol_refuses_are_left_out_as_the_collector_leaves_them_out()
    {
        var control = Reading("x", 1, tags: new Dictionary<string, string?> { ["rail"] = "a\nb" });
        var reserved = Reading("y", 1, tags: new Dictionary<string, string?> { ["host"] = "elsewhere" });
        var result = Scan(new ScriptedSource(Gives(control, reserved, Reading("kept", 1))));

        Assert.Equal(0, result.Exit);
        Assert.Equal(["kept"], RailsWithValue().Keys);
        Assert.Equal(2, result.ErrorLines.Length);
        Assert.All(result.ErrorLines, l => Assert.StartsWith("warning: ", l, StringComparison.Ordinal));
    }

    [Fact]
    public void Only_refused_readings_is_nothing_read()
    {
        var refused = Reading("x", 1, tags: new Dictionary<string, string?> { ["rail"] = "a\\" });
        var result = Scan(new ScriptedSource(Gives(refused)));

        Assert.Equal(1, result.Exit);
        Assert.Contains("backslash", Assert.Single(result.ErrorLines), StringComparison.Ordinal);
        Assert.Empty(dir.EnumerateFiles());
    }

    [Fact]
    public void Readings_that_share_an_identity_are_warned_about_and_listed_once()
    {
        var result = Scan(new ScriptedSource(Gives(Reading("a", 1), Reading("a", 2))));

        Assert.Equal(0, result.Exit);
        Assert.Single(Written());
        Assert.Contains("2 readings share the identity", Assert.Single(result.ErrorLines), StringComparison.Ordinal);
    }

    [Fact]
    public void The_scan_lists_what_the_collector_profile_lists_and_marks_itself_as_a_scan()
    {
        IReadingSource Lhm() => new LhmReadingSource(() => (ReferenceData.Lhm, []));
        var collectorPath = Path.Combine(dir.FullName, "collector.json");
        new CollectorLoop([Lhm()], new CollectorOptions(SensorSource.Lhm, collectorPath), () => Time).Gather(new StringWriter(), new StringWriter());

        Assert.Equal(0, Scan(Lhm()).Exit);

        using var collector = JsonDocument.Parse(File.ReadAllText(collectorPath));
        using var scan = JsonDocument.Parse(File.ReadAllText(Out));
        Assert.False(collector.RootElement.TryGetProperty("kind", out _));
        Assert.Equal("scan", scan.RootElement.GetProperty("kind").GetString());
        Assert.Equal(CollectorProfile.SchemaVersion, scan.RootElement.GetProperty("schemaVersion").GetInt32());
        Assert.Equal(collector.RootElement.GetProperty("generatedUtc").GetString(), scan.RootElement.GetProperty("generatedUtc").GetString());

        var listed = collector.RootElement.GetProperty("readings").EnumerateArray().ToList();
        var scanned = scan.RootElement.GetProperty("readings").EnumerateArray().ToList();
        Assert.Equal(listed.Count, scanned.Count);
        foreach (var (expected, actual) in listed.Zip(scanned))
        {
            Assert.False(expected.TryGetProperty("hasValue", out _));
            var properties = actual.EnumerateObject().ToList();
            Assert.Equal("hasValue", properties[^1].Name);
            Assert.Equal(
                expected.EnumerateObject().Select(p => p.Name + "=" + p.Value.GetRawText()),
                properties.Take(properties.Count - 1).Select(p => p.Name + "=" + p.Value.GetRawText()));
        }

        Assert.Equal(
            ReferenceData.Lhm.Count(r => r.Value is double v && double.IsFinite(v)),
            scanned.Count(r => r.GetProperty("hasValue").GetBoolean()));
    }

    [Fact]
    public void The_untrusted_core_vid_is_not_listed()
    {
        var untrusted = LhmReadingSource.IsUntrustedVidCpu("AuthenticAMD", 0x1A, 0x44);   // Zen 5
        Assert.True(untrusted);

        Scan(new LhmReadingSource(() => (ReferenceData.Lhm, []), untrustedCoreVid: false));
        Assert.Contains(Written(), r => r.GetProperty("reading").GetString() == "cpu_core_vid");

        Assert.Equal(0, Scan(new LhmReadingSource(() => (ReferenceData.Lhm, []), untrusted)).Exit);
        Assert.DoesNotContain(Written(), r => r.GetProperty("reading").GetString() == "cpu_core_vid");
    }

    [Fact]
    public void Arguments_are_read_in_any_order_with_five_seconds_by_default()
    {
        var path = Path.Combine(dir.FullName, "scan.json");
        Assert.Equal(new ProfileScan.Request(SensorSource.Lhm, path, 5), ProfileScan.Parse(["--source", "lhm", "--out", path]));
        Assert.Equal(new ProfileScan.Request(SensorSource.Hwinfo, path, 120), ProfileScan.Parse(["--seconds", "120", "--out", path, "--source", "hwinfo"]));
        Assert.Equal(1, ProfileScan.Parse(["--source", "lhm", "--out", path, "--seconds", "1"])!.Seconds);
    }

    [Theory]
    [InlineData]
    [InlineData("--source", "lhm")]
    [InlineData("--out", @"C:\scan.json")]
    [InlineData("--source", "both", "--out", @"C:\scan.json")]
    [InlineData("--source", "LHM", "--out", @"C:\scan.json")]
    [InlineData("--source", "lhm", "--out", "scan.json")]
    [InlineData("--source", "lhm", "--out", @"\scan.json")]
    [InlineData("--source", "lhm", "--out", "C:scan.json")]
    [InlineData("--source", "lhm", "--out", "")]
    [InlineData("--source", "lhm", "--out")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--seconds")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--seconds", "0")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--seconds", "121")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--seconds", "-5")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--seconds", "2.5")]
    [InlineData("--source", "lhm", "--out", @"C:\scan.json", "--verbose")]
    public void Bad_or_missing_arguments_are_refused(params string[] args) => Assert.Null(ProfileScan.Parse(args));
}
