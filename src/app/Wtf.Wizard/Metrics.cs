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
/// <param name="Without">Tags that only another reading of the same name has: without saying so, a query would mix the two.</param>
internal sealed record Metric(string Device, string Name, string Measurement, string Field, IReadOnlyList<(string Key, string Value)> Tags, string Unit, bool HasValue = true, bool Collected = true, bool ByGame = false, IReadOnlyList<string>? Without = null)
{
    public string Reading => Tags.FirstOrDefault(t => t.Key is "reading" or "readingName").Value ?? "";
    public string State => !Collected ? "not collected" : HasValue ? "" : "no value at the last scan";
    public string TagText => string.Join(", ", Tags.Select(t => $"{t.Key}={t.Value}"));

    /// <summary>InfluxQL for a Grafana panel; for a measurement with many fields, the query that lists them.</summary>
    public string Query(string host)
    {
        if (Field.Length == 0) return $"SHOW FIELD KEYS FROM {Id(Measurement)}";
        var where = Tags.Prepend(("host", host)).Select(t => $"{Id(t.Item1)} = {Text(t.Item2)}").Concat((Without ?? []).Select(k => $"{Id(k)} = ''"));
        var old = Measurement == "hwinfo";      // the 1.x plugin has the program in the sensor's name: PresentMon [<program>]
        if (ByGame && old) where = where.Append("\"sensorName\" =~ /^PresentMon \\[/");
        return $"SELECT mean({Id(Field)}) FROM {Id(Measurement)} WHERE {string.Join(" AND ", where)} AND $timeFilter GROUP BY time($__interval){(ByGame ? old ? ", \"sensorName\"" : ", \"process\"" : "")} fill(null)";
    }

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
    private const string Games = "Games (one series per program)";

    /// <summary>What Telegraf's own inputs write, by the name or alias of the input (or processor) in the configuration.</summary>
    private static readonly (string Input, string Measurement, string What)[] Inputs =
    [
        ("cpu", "cpu", "CPU use"), ("mem", "mem", "Memory use"), ("swap", "swap", "Page file use"), ("disk", "disk", "Space on drives"), ("diskio", "diskio", "Drive reads and writes"),
        ("net", "net", "Network traffic"), ("system", "system", "Uptime and load"), ("nvidia_smi", "nvidia_smi", "What the NVIDIA driver reports"), ("win_services", "win_services", "State of Windows services"),
        ("win_eventlog", "win_eventlog", "Windows events: errors, crashes, restarts"), ("internal", "internal_write", "Telegraf itself: points written and dropped"),
        ("internal", "internal_gather", "Telegraf itself: what each input read"), ("internal", "internal_agent", "Telegraf itself: errors and work done"),
        ("downtime", "wtf_downtime", "When the PC was off or asleep"), ("config-watch", "wtf_annotation", "Changes of drivers, BIOS, Windows and hardware, and your notes"),
        ("pause-marker", "wtf_collection_pause", "Pauses from the tray"), ("starlark", "gpu_pcie_health", "PCIe recoveries of the GPU"),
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
            string[] lines = File.Exists(config) ? File.ReadAllLines(config) : [];
            return Read(profile.RootElement, off, lines) with { Host = ChosenName(lines) ?? HostTag() };
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or FormatException) { throw new MetricsException($"The list of this PC's metrics could not be read: {e.Message}"); }
    }

    internal static MetricsReport Read(JsonElement profile, IReadOnlySet<string> off, IEnumerable<string> config)
    {
        var all = new List<Metric>();
        var second = profile.ValueKind == JsonValueKind.Object && profile.TryGetProperty("SchemaVersion", out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var schema) && schema >= 2;
        var games = !(profile.ValueKind == JsonValueKind.Object && profile.TryGetProperty("PresentMon", out var pm) && pm.ValueKind == JsonValueKind.Object && pm.TryGetProperty("Enabled", out var on) && on.ValueKind == JsonValueKind.False);
        foreach (var r in Objects(profile, "Readings"))
        {
            if (!second && Text(r, "Sensor").StartsWith("PresentMon [", StringComparison.Ordinal))
            {
                // One entry for every game: the profile has the program that ran during the scan.
                if (!all.Any(m => m.ByGame && m.Name == Text(r, "Reading") && m.Field == Text(r, "Field")))
                    all.Add(new(Games, Text(r, "Reading"), "hwinfo", Text(r, "Field"), [("readingName", Text(r, "Reading"))], Text(r, "Unit"), Collected: games, ByGame: true));
                continue;
            }
            if (!second) { all.Add(new(Text(r, "Sensor"), Text(r, "Reading"), "hwinfo", Text(r, "Field"), [("sensorName", Text(r, "Sensor")), ("readingName", Text(r, "Reading"))], Text(r, "Unit"))); continue; }
            var tags = Identity(r);
            if (r.TryGetProperty("tags", out var more) && more.ValueKind == JsonValueKind.Object)
                tags.AddRange(more.EnumerateObject().Where(t => t.Value.ValueKind == JsonValueKind.String).Select(t => (t.Name, t.Value.GetString()!)));
            all.Add(new(Text(r, "sourceSensorName"), Text(r, "sourceReadingName"), "wtf_sensor", "value", tags, Text(r, "unit"),
                !r.TryGetProperty("hasValue", out var has) || has.ValueKind != JsonValueKind.False, !off.Contains(Text(r, "metricKey"))));
        }
        foreach (var r in Objects(profile, "ProcessReadings"))
            // Without the sensor: with HWiNFO it names the program (other[presentmon_<program>]), so it would find one game or none.
            all.Add(new(Games, Text(r, "reading").Replace('_', ' '), "wtf_sensor", "value", [.. Identity(r).Where(t => t.Key != "sensor")], Text(r, "unit"),
                Collected: games && !off.Contains($"presentmon|{Text(r, "reading")}|{Text(r, "unit")}".ToLowerInvariant()), ByGame: true));
        // HWiNFO can list two readings under one name; the second has a tag more (hwinfoReading), and the first matches both.
        foreach (var same in all.Select((m, i) => (Metric: m, Index: i)).Where(x => second && !x.Metric.ByGame).GroupBy(x => string.Join('\n', x.Metric.Tags.Take(4).Select(t => t.Value))).Where(g => g.Count() > 1).Select(g => g.ToArray()).ToArray())
            foreach (var (m, i) in same)
            {
                // Only of one that is collected: on InfluxDB 3, a condition on a tag that was never written finds nothing.
                var more = same.Where(o => o.Index != i && o.Metric.Collected && o.Metric.HasValue && m.Tags.All(o.Metric.Tags.Contains)).SelectMany(o => o.Metric.Tags.Select(t => t.Key)).Except(m.Tags.Select(t => t.Key)).ToArray();
                if (more.Length > 0) all[i] = m with { Without = more };
            }
        all = [.. all.OrderBy(m => m.Device, StringComparer.OrdinalIgnoreCase).ThenBy(m => m.Name, StringComparer.OrdinalIgnoreCase)];

        var inputs = new HashSet<string>(StringComparer.Ordinal); var counters = new SortedSet<string>(StringComparer.Ordinal);
        foreach (var line in config)
        {
            if (Regex.Match(line, @"^\s*\[\[inputs\.([a-z_]+)\]\]") is { Success: true } i) inputs.Add(i.Groups[1].Value);
            else if (Regex.Match(line, @"^\s*alias = ""([a-z-]+)""") is { Success: true } a) inputs.Add(a.Groups[1].Value);
            else if (Regex.IsMatch(line, @"^\s*\[\[processors\.starlark\]\]")) inputs.Add("starlark");
            else if (Regex.Match(line, @"^\s*Measurement = ""(win_[a-z_]+)""") is { Success: true } m) counters.Add(m.Groups[1].Value);
        }
        const string windows = "Windows and Telegraf (many fields each)";
        all.AddRange(Inputs.Where(i => inputs.Contains(i.Input)).Select(i => new Metric(windows, i.What, i.Measurement, "", [], "")));
        all.AddRange(counters.Select(c => new Metric(windows, "Windows performance counters", c, "", [], "")));
        if (second) all.Add(new(windows, "The sensor collector itself: readings, errors", "wtf_collector_health", "", [], ""));
        all.Add(new(windows, "Benchmarks: sessions and results, once there was one", "wtf_benchmark", "", [], ""));
        all.Add(new(windows, "Benchmarks: from start to end, once there was one", "wtf_benchmark_span", "", [], ""));
        return new(Text(profile, "ComputerName"), Text(profile, "GeneratedAt"), all);
    }

    /// <summary>The name chosen in setup for this PC's data: Telegraf writes its "hostname" as the host tag, and Windows' own name when it is empty.</summary>
    internal static string? ChosenName(IEnumerable<string> config) =>
        config.Select(line => Regex.Match(line, @"^\s*hostname = ""([^""\\]+)""\s*$")).FirstOrDefault(m => m.Success)?.Groups[1].Value;

    /// <summary>
    /// Windows' own name of this PC as Telegraf writes it in the host tag, like Get-WtfSystemName of the scripts. Not the profile's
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
    public void Save(string file) => Write(file, IsTable(file) ? ToCsv() : ToText());

    internal static bool IsTable(string file) => Path.GetExtension(file).Equals(".csv", StringComparison.OrdinalIgnoreCase);
    internal static void Write(string file, string content) => File.WriteAllText(file, content, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));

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

    private static IEnumerable<JsonElement> Objects(JsonElement o, string name) => Items(o, name).Where(x => x.ValueKind == JsonValueKind.Object);

    private static string Text(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
}
