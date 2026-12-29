using System.Text.Json;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The sensor choices of <c>--choices</c> (docs/sensor-choices.md). The fixture
/// tests/fixtures/sensor-choices.json is read by tests/SensorChoices.Tests.ps1 too, so that the collector and
/// the PowerShell scripts give a reading the same id and accept the same files.</summary>
public sealed class CollectorChoicesTests : IDisposable
{
    static readonly DateTimeOffset Time = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);
    static readonly JsonElement Fixture = ReadFixture();

    readonly DirectoryInfo dir = Directory.CreateTempSubdirectory("wtf-choices-");

    public void Dispose() => dir.Delete(recursive: true);

    static JsonElement ReadFixture()
    {
        using var document = JsonDocument.Parse(File.ReadAllText(ReferenceData.RepoPath("tests", "fixtures", "sensor-choices.json")));
        return document.RootElement.Clone();
    }

    static string Text(JsonElement element, string name) => element.GetProperty(name).GetString()!;

    static CanonicalReading FromFixture(JsonElement r) => new(
        Enum.Parse<ComponentKind>(Text(r, "component"), ignoreCase: true),
        Text(r, "sensor"),
        Text(r, "reading"),
        Enum.GetValues<CanonicalUnit>().Single(u => LineProtocol.UnitTag(u) == Text(r, "unit")),
        SensorSource.Hwinfo,
        1,
        "sensor",
        "reading",
        r.GetProperty("tags").EnumerateObject().ToDictionary(t => t.Name, t => (string?)t.Value.GetString()));

    static CanonicalReading Reading(string sensor, string reading, string? process = null) => new(
        ComponentKind.Other, sensor, reading, CanonicalUnit.FramesPerSecond, SensorSource.Lhm, 60, sensor, reading,
        process is null ? [] : new Dictionary<string, string?> { ["process"] = process });

    sealed class FixedSource(IReadOnlyList<CanonicalReading> readings) : IReadingSource
    {
        public SensorSource Source => SensorSource.Lhm;

        public SourcePoll Poll() => new(readings, []);
    }

    static string Document(params string[] notCollected) =>
        JsonSerializer.Serialize(new { schemaVersion = 1, notCollected, hiddenSensors = Array.Empty<string>(), hiddenPanels = Array.Empty<string>() });

    static (string[] Lines, string Error) Gather(IReadOnlyList<CanonicalReading> readings, CollectorChoices choices, string? profile = null)
    {
        var loop = new CollectorLoop([new FixedSource(readings)], new CollectorOptions(SensorSource.Lhm, profile, Choices: choices), () => Time);
        var output = new StringWriter();
        var error = new StringWriter();
        loop.Gather(output, error);
        return (output.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries), error.ToString());
    }

    [Fact]
    public void Ids_and_keys_are_those_of_the_shared_fixture()
    {
        var rows = Fixture.GetProperty("readings").EnumerateArray().ToList();
        Assert.NotEmpty(rows);
        foreach (var row in rows)
        {
            var reading = FromFixture(row);
            Assert.Equal(Text(row, "metricKey"), reading.MetricKey);
            Assert.Equal(Text(row, "id"), CollectorChoices.Id(reading));
        }
    }

    [Fact]
    public void The_metricKey_the_profile_lists_is_what_the_collector_compares()
    {
        // Read back from the JSON, escapes and all: what a settings window would take from the profile.
        var readings = Fixture.GetProperty("readings").EnumerateArray().Select(FromFixture).ToList();
        using var profile = JsonDocument.Parse(CollectorProfile.ToJson(CollectorProfile.From(readings), Time));
        var listed = profile.RootElement.GetProperty("readings").EnumerateArray().Select(r => Text(r, "metricKey")).ToList();

        Assert.Equal(readings.Select(r => r.MetricKey).Order(StringComparer.Ordinal), listed);
        var choices = CollectorChoices.Parse(Document([.. listed]));
        Assert.All(readings.Where(r => !r.Tags.ContainsKey("process")), r => Assert.False(choices.Collects(r)));
    }

    [Fact]
    public void A_reading_that_is_off_is_not_written_but_stays_in_the_profile_and_the_health_line_counts_what_was_written()
    {
        var readings = ReferenceData.Lhm.Where(r => r.Value is not null).Select(r => LhmMapper.ToCanonical(r))
            .DistinctBy(r => r.MetricKey).Take(3).ToList();
        var off = readings[1];
        var path = Path.Combine(dir.FullName, "profile-2.json");

        var (all, _) = Gather(readings, CollectorChoices.Everything);
        var (lines, error) = Gather(readings, CollectorChoices.Parse(Document(off.MetricKey, "an id this PC does not have")), path);

        Assert.Equal("", error);
        Assert.Equal(all.Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal) && l != LineProtocol.Format(off, Time)),
            lines.Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)));
        Assert.Contains("readings=3i,written=2i,errors=0i,", lines[^1], StringComparison.Ordinal);
        using var profile = JsonDocument.Parse(File.ReadAllText(path));
        Assert.Equal(3, profile.RootElement.GetProperty("readings").GetArrayLength());
    }

    [Fact]
    public void One_id_turns_a_reading_off_for_every_game_and_for_nothing_else()
    {
        var readings = new[]
        {
            Reading("other[presentmon_a_exe]", "framerate_presented", "a.exe"),
            Reading("other[presentmon_b_exe]", "framerate_presented", "b.exe"),
            Reading("other[presentmon_a_exe]", "framerate_displayed", "a.exe"),
            Reading("other[overlay]", "framerate_presented"),
        };
        var (lines, _) = Gather(readings, CollectorChoices.Parse(Document("presentmon|framerate_presented|fps")));

        var written = lines.Where(l => l.StartsWith("wtf_sensor,", StringComparison.Ordinal)).ToList();
        Assert.Equal(2, written.Count);
        Assert.Contains(written, l => l.Contains("reading=framerate_displayed", StringComparison.Ordinal));
        Assert.Contains(written, l => l.Contains("sensor=other[overlay]", StringComparison.Ordinal));
        // The game's own key is not its id: naming it turns nothing off.
        Assert.True(CollectorChoices.Parse(Document(readings[0].MetricKey)).Collects(readings[0]));
    }

    [Fact]
    public void Ids_are_compared_exactly()
    {
        var reading = Reading("other[Overlay]", "framerate_presented");
        Assert.True(CollectorChoices.Parse(Document(reading.MetricKey.ToLowerInvariant())).Collects(reading));
        Assert.False(CollectorChoices.Parse(Document(reading.MetricKey)).Collects(reading));
    }

    [Fact]
    public void The_files_the_scripts_accept_are_accepted_and_the_ones_they_refuse_are_refused()
    {
        foreach (var file in Fixture.GetProperty("valid").EnumerateArray())
        {
            CollectorChoices.Parse(Text(file, "text"));
        }

        foreach (var file in Fixture.GetProperty("invalid").EnumerateArray())
        {
            var path = Write(Text(file, "text"));
            var error = new StringWriter();
            var choices = CollectorChoices.Load(path, error);
            Assert.True(ReferenceEquals(CollectorChoices.Everything, choices), Text(file, "name"));
            Assert.StartsWith($"choices: '{path}' cannot be used, so every sensor is collected: ", error.ToString(), StringComparison.Ordinal);
            Assert.Single(error.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries));
        }
    }

    [Fact]
    public void Limits_are_5000_entries_of_512_characters()
    {
        var longest = new string('x', CollectorChoices.MaxEntryLength);
        var most = Enumerable.Range(0, CollectorChoices.MaxEntries).Select(i => "s" + i).ToArray();
        CollectorChoices.Parse(Document(longest));
        CollectorChoices.Parse(Document(most));
        Assert.Throws<InvalidDataException>(() => CollectorChoices.Parse(Document(longest + "x")));
        Assert.Throws<InvalidDataException>(() => CollectorChoices.Parse(Document([.. most, "one more"])));
    }

    [Fact]
    public void A_missing_file_means_nothing_is_off_and_nothing_is_said()
    {
        var error = new StringWriter();
        Assert.Same(CollectorChoices.Everything, CollectorChoices.Load(Path.Combine(dir.FullName, "none.json"), error));
        Assert.Same(CollectorChoices.Everything, CollectorChoices.Load(Path.Combine(dir.FullName, "no-folder", "none.json"), error));
        Assert.Equal("", error.ToString());
    }

    [Fact]
    public void A_file_that_cannot_be_read_is_said_and_everything_is_collected()
    {
        var error = new StringWriter();
        Assert.Same(CollectorChoices.Everything, CollectorChoices.Load(dir.FullName, error));   // a folder
        Assert.Contains("every sensor is collected", error.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void An_oversized_file_is_not_read()
    {
        var path = Path.Combine(dir.FullName, "huge.json");
        using (var stream = File.Create(path))
        {
            stream.SetLength(CollectorChoices.MaxFileBytes + 1);
        }

        var error = new StringWriter();
        Assert.Same(CollectorChoices.Everything, CollectorChoices.Load(path, error));
        Assert.Contains("larger than 32 MiB", error.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void A_file_with_a_byte_order_mark_is_read()
    {
        var reading = Reading("other[overlay]", "framerate_presented");
        var path = Path.Combine(dir.FullName, "bom.json");
        File.WriteAllText(path, Document(reading.MetricKey), new System.Text.UTF8Encoding(true));
        var error = new StringWriter();
        Assert.False(CollectorChoices.Load(path, error).Collects(reading));
        Assert.Equal("", error.ToString());
    }

    string Write(string text)
    {
        var path = Path.Combine(dir.FullName, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(path, text);
        return path;
    }
}
