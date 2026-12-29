using System.Text;
using System.Text.Json;

namespace Wtf.Core;

/// <summary>What the collector does not write: the <c>notCollected</c> ids of <c>sensor-choices.json</c>
/// (<c>--choices</c>, docs/sensor-choices.md). The installer writes the file and src/scripts/SensorChoices.psm1
/// checks it by the same rules; both are tested against tests/fixtures/sensor-choices.json. The file's other
/// lists (what the dashboard hides) are checked but not used here.</summary>
public sealed class CollectorChoices
{
    public const int SchemaVersion = 1;
    public const int MaxEntries = 5000;
    public const int MaxEntryLength = 512;

    /// <summary>More than a file within those limits can be: a larger one is not read.</summary>
    public const long MaxFileBytes = 32 * 1024 * 1024;

    /// <summary>Nothing is off.</summary>
    public static readonly CollectorChoices Everything = new([]);

    // Ordinal, as InfluxDB compares tags: names that differ only in case are different sensors.
    readonly HashSet<string> notCollected;

    CollectorChoices(IEnumerable<string> ids) => notCollected = new HashSet<string>(ids, StringComparer.Ordinal);

    /// <summary>The id a choice names a reading by: its <see cref="CanonicalReading.MetricKey"/> (the profile's
    /// <c>metricKey</c>). A game's reading (tag <c>process</c>) has a key of its own for every process, so its id
    /// is <c>presentmon|reading|unit</c>, one for every game.</summary>
    public static string Id(CanonicalReading reading)
    {
        ArgumentNullException.ThrowIfNull(reading);
        return reading.Tags.TryGetValue("process", out var process) && !string.IsNullOrEmpty(process)
            ? $"presentmon|{reading.Reading.ToLowerInvariant()}|{LineProtocol.UnitTag(reading.Unit)}"
            : reading.MetricKey;
    }

    /// <summary>Whether any reading of the games is written: if none is, their frames need not be captured.</summary>
    public bool CollectsGames => GameStatistics.Kinds().Any(Collects);

    /// <summary>Whether the reading is written.</summary>
    public bool Collects(CanonicalReading reading) => notCollected.Count == 0 || !notCollected.Contains(Id(reading));

    /// <summary>The choices in a file. A missing file means nothing is off. One that cannot be read or is not
    /// valid is said on <paramref name="error"/> and everything is collected: losing data silently would be
    /// worse than collecting what was turned off. Never throws for the file.</summary>
    public static CollectorChoices Load(string path, TextWriter error)
    {
        ArgumentNullException.ThrowIfNull(path);
        ArgumentNullException.ThrowIfNull(error);
        try
        {
            return Parse(ReadText(path));
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            return Everything;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            var reason = string.Join(' ', ex.Message.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries));
            error.WriteLine($"choices: '{path}' cannot be used, so every sensor is collected: {reason}");
            return Everything;
        }
    }

    /// <summary>The choices in a file's text.</summary>
    /// <exception cref="JsonException">It is not JSON.</exception>
    /// <exception cref="InvalidDataException">It is not a valid choices file.</exception>
    public static CollectorChoices Parse(string json)
    {
        ArgumentNullException.ThrowIfNull(json);
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new InvalidDataException("it is not a JSON object.");
        }

        if (!(root.TryGetProperty("schemaVersion", out var version) && version.ValueKind == JsonValueKind.Number
            && version.TryGetInt32(out var number) && number == SchemaVersion))
        {
            throw new InvalidDataException($"its schemaVersion is not {SchemaVersion}.");
        }

        var ids = List(root, "notCollected");
        // Checked all the same: the file is valid or not as a whole, here as for the installer.
        List(root, "hiddenSensors");
        List(root, "hiddenPanels");
        return new CollectorChoices(ids);
    }

    static List<string> List(JsonElement root, string name)
    {
        // All three must be there: a misspelled or lost list is not an empty one.
        if (!root.TryGetProperty(name, out var list) || list.ValueKind != JsonValueKind.Array)
        {
            throw new InvalidDataException($"{name} is missing or not a list.");
        }

        if (list.GetArrayLength() > MaxEntries)
        {
            throw new InvalidDataException($"{name} has more than {MaxEntries} entries.");
        }

        var entries = new List<string>(list.GetArrayLength());
        foreach (var item in list.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.String || item.GetString() is not { Length: > 0 and <= MaxEntryLength } entry || entry.Any(char.IsControl))
            {
                throw new InvalidDataException($"{name} has an entry that is not a text of 1 to {MaxEntryLength} characters without control characters.");
            }

            entries.Add(entry);
        }

        return entries;
    }

    static string ReadText(string path)
    {
        // Shared for replacing: the installer may move a new file over this one while it is read.
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (stream.Length > MaxFileBytes)
        {
            throw new InvalidDataException($"it is larger than {MaxFileBytes / (1024 * 1024)} MiB.");
        }

        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }
}
