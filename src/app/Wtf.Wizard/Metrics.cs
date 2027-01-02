using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wtf.Wizard;

/// <summary>Why there is no list; said as it is.</summary>
internal sealed class MetricsException(string message) : Exception(message);

/// <summary>One thing this install writes to InfluxDB: where it is, and how to ask for it.</summary>
/// <param name="Device">What it belongs to, in the sensor source's words.</param>
/// <param name="Name">Its name there, as HWiNFO or LibreHardwareMonitor shows it.</param>
/// <param name="Field">Empty for a measurement with many fields of its own, such as Windows' counters.</param>
/// <param name="Tags">The tags that tell it from every other one, without the PC's name.</param>
/// <param name="HasValue">The last hardware scan read a value.</param>
/// <param name="Collected">It was not turned off in the settings.</param>
internal sealed record Metric(string Device, string Name, string Measurement, string Field, IReadOnlyList<(string Key, string Value)> Tags, string Unit, bool HasValue = true, bool Collected = true, bool ByGame = false)
{
    public string Reading => Tags.FirstOrDefault(t => t.Key is "reading" or "readingName").Value ?? "";
    public string State => !Collected ? "not collected" : HasValue ? "" : "no value at the last scan";
    public string TagText => string.Join(", ", Tags.Select(t => $"{t.Key}={t.Value}"));

    /// <summary>InfluxQL for a Grafana panel; for a measurement with many fields, the query that lists them.</summary>
    public string Query(string host) => Field.Length == 0 ? $"SHOW FIELD KEYS FROM {Id(Measurement)}" :
        $"SELECT mean({Id(Field)}) FROM {Id(Measurement)} WHERE {string.Join(" AND ", Tags.Prepend(("host", host)).Select(t => $"{Id(t.Item1)} = {Text(t.Item2)}"))} AND $timeFilter " +
        $"GROUP BY time($__interval){(ByGame ? ", \"process\"" : "")} fill(null)";

    private static string Id(string name) => '"' + name.Replace("\\", "\\\\").Replace("\"", "\\\"") + '"';
    private static string Text(string value) => '\'' + value.Replace("\\", "\\\\").Replace("'", "\\'") + '\'';
}

/// <summary>
/// Everything an install writes: the sensors of the last hardware scan, the game readings, and the measurements of
/// Telegraf's own inputs. Read from the install's files, which only administrators can read; nothing asks the database.
/// </summary>
internal sealed record MetricsReport(string Host, string ScannedAt, IReadOnlyList<Metric> Metrics)
{
    private const long MaxBytes = 32L << 20;

    /// <summary>What Telegraf's own inputs write, by the input's name; the ones that are in the configuration are listed.</summary>
    private static readonly (string Input, string Measurement, string What)[] Inputs =
    [
        ("cpu", "cpu", "CPU use"), ("mem", "mem", "Memory use"), ("swap", "swap", "Page file use"), ("disk", "disk", "Space on drives"), ("diskio", "diskio", "Drive reads and writes"),
        ("net", "net", "Network traffic"), ("system", "system", "Uptime and load"), ("nvidia_smi", "nvidia_smi", "What the NVIDIA driver reports"), ("win_services", "win_services", "State of Windows services"),
        ("win_eventlog", "win_eventlog", "Windows events: errors, crashes, restarts"), ("internal", "internal_write", "Telegraf itself: points written and dropped"),
    ];

    /// <param name="root">The install's data folder, such as C:\ProgramData\wintelefluxana.</param>
    public static MetricsReport Load(string root)
    {
        var folder = DataFolder(root);
        var file = Path.Combine(folder, "hardware-profile.json");
        if (!File.Exists(file)) throw new MetricsException($"There is no hardware scan of this PC yet ({file}). Install first, or run Rescan hardware... in the tray.");
        try
        {
            using var profile = Json(file);
            var choices = Path.Combine(folder, "sensor-choices.json");
            var off = new HashSet<string>(StringComparer.Ordinal);
            if (File.Exists(choices))
            {
                using var c = Json(choices);
                off.UnionWith(Items(c.RootElement, "notCollected").Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!));
            }
            var config = Path.Combine(folder, "telegraf.conf");
            return Read(profile.RootElement, off, File.Exists(config) ? File.ReadLines(config) : []) with { Host = HostTag() };
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { throw new MetricsException($"The list of this PC's metrics could not be read: {e.Message}"); }
    }

    internal static MetricsReport Read(JsonElement profile, IReadOnlySet<string> off, IEnumerable<string> config)
    {
        var all = new List<Metric>();
        var second = profile.ValueKind == JsonValueKind.Object && profile.TryGetProperty("SchemaVersion", out var v) && v.ValueKind == JsonValueKind.Number && v.GetInt32() >= 2;
        foreach (var r in Items(profile, "Readings"))
        {
            if (!second) { all.Add(new(Text(r, "Sensor"), Text(r, "Reading"), "hwinfo", Text(r, "Field"), [("sensorName", Text(r, "Sensor")), ("readingName", Text(r, "Reading"))], Text(r, "Unit"))); continue; }
            var tags = Identity(r);
            if (r.TryGetProperty("tags", out var more) && more.ValueKind == JsonValueKind.Object)
                tags.AddRange(more.EnumerateObject().Where(t => t.Value.ValueKind == JsonValueKind.String).Select(t => (t.Name, t.Value.GetString()!)));
            all.Add(new(Text(r, "sourceSensorName"), Text(r, "sourceReadingName"), "wtf_sensor", "value", tags, Text(r, "unit"),
                !r.TryGetProperty("hasValue", out var has) || has.ValueKind != JsonValueKind.False, !off.Contains(Text(r, "metricKey"))));
        }
        foreach (var r in Items(profile, "ProcessReadings"))
            // Without the sensor: with HWiNFO it names the program (other[presentmon_<program>]), so it would find one game or none.
            all.Add(new("Games (one series per program)", Text(r, "reading").Replace('_', ' '), "wtf_sensor", "value", [.. Identity(r).Where(t => t.Key != "sensor")], Text(r, "unit"),
                Collected: !off.Contains($"presentmon|{Text(r, "reading")}|{Text(r, "unit")}".ToLowerInvariant()), ByGame: true));
        all = [.. all.OrderBy(m => m.Device, StringComparer.OrdinalIgnoreCase).ThenBy(m => m.Name, StringComparer.OrdinalIgnoreCase)];

        var inputs = new HashSet<string>(StringComparer.Ordinal); var counters = new SortedSet<string>(StringComparer.Ordinal);
        foreach (var line in config)
        {
            if (Regex.Match(line, @"^\s*\[\[inputs\.([a-z_]+)\]\]") is { Success: true } i) inputs.Add(i.Groups[1].Value);
            else if (Regex.Match(line, @"^\s*Measurement = ""(win_[a-z_]+)""") is { Success: true } m) counters.Add(m.Groups[1].Value);
        }
        const string windows = "Windows and Telegraf (many fields each)";
        all.AddRange(Inputs.Where(i => inputs.Contains(i.Input)).Select(i => new Metric(windows, i.What, i.Measurement, "", [], "")));
        all.AddRange(counters.Select(c => new Metric(windows, "Windows performance counters", c, "", [], "")));
        if (second) all.Add(new(windows, "The sensor collector itself: readings, errors", "wtf_collector_health", "", [], ""));
        return new(Text(profile, "ComputerName"), Text(profile, "GeneratedAt"), all);
    }

    /// <summary>
    /// This PC's name as Telegraf writes it in the host tag, like Get-WtfHostName of the scripts. Not the profile's
    /// ComputerName: that one is in capitals and cut at 15 characters, and the database tells upper and lower case apart.
    /// </summary>
    internal static string HostTag()
    {
        const int physicalDnsHostname = 5;
        var size = 0u;
        GetComputerNameEx(physicalDnsHostname, null, ref size);
        var name = new char[Math.Max(size, 1)];
        return GetComputerNameEx(physicalDnsHostname, name, ref size) && size > 0 ? new string(name, 0, (int)size) : System.Net.Dns.GetHostName();
    }

    [DllImport("kernel32.dll", EntryPoint = "GetComputerNameExW", CharSet = CharSet.Unicode, SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetComputerNameEx(int format, [Out] char[]? name, ref uint size);

    /// <summary>A table for a spreadsheet when the file's name ends in .csv, else text to read.</summary>
    public void Save(string file) =>
        File.WriteAllText(file, Path.GetExtension(file).Equals(".csv", StringComparison.OrdinalIgnoreCase) ? ToCsv() : ToText(), new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));

    public string ToCsv()
    {
        var b = new StringBuilder("device,name,measurement,field,tags,unit,state,query\r\n");
        foreach (var m in Metrics) b.AppendJoin(',', new[] { m.Device, m.Name, m.Measurement, m.Field, m.TagText, m.Unit, m.State, m.Query(Host) }.Select(Cell)).Append("\r\n");
        return b.ToString();
    }

    public string ToText()
    {
        var b = new StringBuilder($"Metrics of {Host}\r\nHardware scan: {ScannedAt}\r\n{Metrics.Count} entries. Every query is InfluxQL, for a Grafana panel.\r\nThe names can contain serial numbers of drives: look before you share this file.\r\n");
        foreach (var device in Metrics.GroupBy(m => m.Device))
        {
            b.Append($"\r\n== {device.Key}\r\n");
            foreach (var m in device)
                b.Append($"\r\n{m.Name}{(m.Unit.Length > 0 ? $" ({m.Unit})" : "")}{(m.State.Length > 0 ? $" - {m.State}" : "")}\r\n  {m.Query(Host)}\r\n");
        }
        return b.ToString();
    }

    /// <summary>Quoted when it has to be. A name such as "+12V" would be a formula to a spreadsheet: an apostrophe makes it a text.</summary>
    private static string Cell(string text)
    {
        if (text.Length > 0 && "=+-@\t\r".Contains(text[0])) text = "'" + text;
        return text.AsSpan().IndexOfAny("\",\r\n") >= 0 ? $"\"{text.Replace("\"", "\"\"")}\"" : text;
    }

    /// <summary>Where the collector's files are: the install's record says so; without one, the usual place.</summary>
    private static string DataFolder(string root)
    {
        var usual = Path.Combine(root, "telegraf");
        try
        {
            using var manifest = Json(Path.Combine(root, "install-manifest.json"));
            return manifest.RootElement.ValueKind == JsonValueKind.Object && manifest.RootElement.TryGetProperty("settings", out var s) && Text(s, "dataDir") is { Length: > 0 } d && Path.IsPathFullyQualified(d) ? d : usual;
        }
        catch (Exception e) when (e is IOException or JsonException) { return usual; }
    }

    private static JsonDocument Json(string file)
    {
        if (new FileInfo(file) is { Exists: true, Length: > MaxBytes }) throw new IOException($"{file} is too large.");
        return JsonDocument.Parse(File.ReadAllText(file));
    }

    private static List<(string Key, string Value)> Identity(JsonElement r) => [.. ((string[])["component", "sensor", "reading", "unit"]).Select(k => (k, Text(r, k)))];

    private static IEnumerable<JsonElement> Items(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var a) && a.ValueKind == JsonValueKind.Array ? a.EnumerateArray().Where(x => x.ValueKind is JsonValueKind.Object or JsonValueKind.String) : [];

    private static string Text(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
}
