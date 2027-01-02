using System.Text.Json.Nodes;

namespace Wtf.Wizard;

/// <summary>The sensors and panels of a made-up PC, about as many as a large one has (snapshots, tests).</summary>
internal static class SampleCatalog
{
    private static readonly (string Group, string Prefix, string Component, (string Name, string Unit)[] Sensors)[] Devices =
    [
        ("CPU - Example 9 9950", "cpu", "cpu", [("CPU Package Power", "W"), ("CPU (Tctl/Tdie)", "°C"), ("CPU Core Voltage", "V"), ("Total CPU Usage", "%"), ("Average Effective Clock", "MHz"), ("L3 Cache Temperature", "°C"),
            .. Enumerable.Range(0, 16).SelectMany(i => ((string, string)[])[($"Core {i} Clock", "MHz"), ($"Core {i} Effective Clock", "MHz"), ($"Core {i} Usage", "%"), ($"Core {i} Temperature", "°C"), ($"Core {i} Power", "W"), ($"Core {i} VID", "V")])]),
        ("GPU 0 - Example RTX 5090", "gpu0", "gpu", Gpu),
        ("GPU 1 - Example Radeon Graphics", "gpu1", "gpu", Gpu),
        ("Mainboard - Example X870E", "board", "board", [("Vcore", "V"), ("+12V", "V"), ("+5V", "V"), ("+3.3V", "V"), ("Motherboard", "°C"), ("Chipset", "°C"), ("VRM MOS", "°C"), ("Water In", "°C"),
            .. Enumerable.Range(1, 24).Select(i => ($"Chassis Fan {i}", "RPM"))]),
        .. Enumerable.Range(0, 4).Select(i => ($"Memory module {i} - Example 32 GB", $"dimm{i}", "dimm", ((string, string)[])[("SPD Hub Temperature", "°C"), ("VDD Voltage", "V"), ("VDDQ Voltage", "V"), ("VPP Voltage", "V"), ("Total Power", "W")])),
        .. Enumerable.Range(0, 3).Select(i => ($"Drive {(char)('C' + i)}: - Example 990 PRO 2TB", $"drive{i}", "drive", ((string, string)[])[("Drive Temperature", "°C"), ("Drive Remaining Life", "%"), ("Read Rate", "MB/s"), ("Write Rate", "MB/s"), ("Total Activity", "%")])),
        ("Network - Example 10G Ethernet", "nic", "network", [("Current DL rate", "KB/s"), ("Current UP rate", "KB/s"), ("Total DL", "MB"), ("Total UP", "MB")]),
        ("Games (PresentMon)", "presentmon", "gpu", [("Framerate (Presented)", "FPS"), ("Framerate (Displayed)", "FPS"), ("Frame Time", "ms"), ("GPU Busy", "ms"), ("Latency", "ms")]),
        ("Other - Example controller", "other", "other", [.. Enumerable.Range(1, 60).Select(i => ($"Probe {i}", i % 3 == 0 ? "" : "°C"))]),
    ];

    private static (string, string)[] Gpu =>
        [("GPU Temperature", "°C"), ("GPU Hot Spot Temperature", "°C"), ("GPU Memory Junction Temperature", "°C"), ("GPU Power", "W"), ("GPU Clock", "MHz"), ("GPU Memory Clock", "MHz"), ("GPU Core Load", "%"), ("GPU Fan1", "RPM"), ("GPU Core Voltage", "V"),
            .. Enumerable.Range(1, 70).Select(i => ($"GPU Rail {i}", i % 2 == 0 ? "A" : "V"))];

    public static string Id(string device, string name) => $"{device}|{name.ToLowerInvariant()}";

    public static JsonObject Catalog()
    {
        var sensors = new JsonArray();
        foreach (var d in Devices)
            foreach (var (name, unit) in d.Sensors)
                sensors.Add(new JsonObject { ["id"] = Id(d.Prefix, name), ["group"] = d.Group, ["name"] = name, ["unit"] = unit, ["hasValue"] = name is not ("Probe 7" or "Water In") });
        string[] Ids(string prefix, string unit) => [.. Devices.Where(d => d.Prefix.StartsWith(prefix, StringComparison.Ordinal)).SelectMany(d => d.Sensors.Where(s => unit.Length == 0 || s.Unit == unit).Select(s => Id(d.Prefix, s.Name)))];
        static JsonObject Section(string title, params (string Key, string Title, string[] Sensors)[] panels) => new()
        {
            ["title"] = title,
            ["panels"] = new JsonArray([.. panels.Select(p => (JsonNode)new JsonObject { ["key"] = p.Key, ["title"] = p.Title, ["sensors"] = new JsonArray([.. p.Sensors.Select(s => (JsonNode)s)]) })]),
        };
        return new JsonObject
        {
            ["schemaVersion"] = 1,
            ["sensors"] = sensors,
            ["sections"] = new JsonArray(
                Section("Overview", ("p101", "CPU temperature", Ids("cpu", "°C")), ("p102", "GPU temperature", Ids("gpu0", "°C")), ("p103", "Frames per second", Ids("presentmon", "FPS")), ("p104", "Windows events", [])),
                Section("GPU", ("p301", "GPU temperatures", Ids("gpu", "°C")), ("p302", "GPU power", Ids("gpu", "W")), ("p303", "GPU clocks", Ids("gpu", "MHz")), ("p304", "GPU rails", Ids("gpu", "V"))),
                Section("CPU", ("p401", "CPU temperatures", Ids("cpu", "°C")), ("p402", "CPU power", Ids("cpu", "W")), ("p403", "CPU clocks", Ids("cpu", "MHz")), ("p404", "CPU usage by core", Ids("cpu", "%"))),
                Section("Games", ("games|fps", "Frame rates by game", Ids("presentmon", "FPS")), ("games|ms", "Frame times by game", Ids("presentmon", "ms"))),
                Section("Memory and drives", ("p501", "Memory module temperatures", Ids("dimm", "°C")), ("p502", "Drive temperatures", Ids("drive", "°C")), ("p503", "Drive activity", Ids("drive", "%"))),
                Section("Network", ("p601", "Network throughput", Ids("nic", ""))),
                Section("All other sensors", ("rest|board|v", "Mainboard voltages", Ids("board", "V")), ("rest|board|rpm", "Mainboard fans", Ids("board", "RPM")), ("rest|other|°c", "Other temperatures", Ids("other", "°C")))),
        };
    }

    /// <summary>The same made-up PC as a list of metrics.</summary>
    public static MetricsReport Metrics()
    {
        static string Unit(string u) => u switch { "\u00b0C" => "celsius", "W" => "watt", "V" => "volt", "A" => "ampere", "%" => "percent", "" => "none", _ => u.ToLowerInvariant() };
        var all = Devices.SelectMany(d => d.Sensors.Select(s =>
        {
            var reading = string.Join('_', s.Name.ToLowerInvariant().Split([' ', '(', ')', '/', '+', '.'], StringSplitOptions.RemoveEmptyEntries));
            var sensor = d.Prefix.StartsWith("gpu", StringComparison.Ordinal) ? $"gpu[{d.Prefix[3..]}]" : d.Prefix;
            return new Metric(d.Group, s.Name, "wtf_sensor", "value", [("component", d.Component), ("sensor", sensor), ("reading", reading), ("unit", Unit(s.Unit))], Unit(s.Unit), s.Name is not ("Probe 7" or "Water In"));
        }));
        return new("EXAMPLE-PC", "2027-01-01T10:00:00Z", [.. all]);
    }

    /// <summary>The recorded choices: what is off.</summary>
    public static JsonObject Off(string[]? notCollected = null, string[]? hiddenSensors = null, string[]? hiddenPanels = null)
    {
        static JsonArray List(string[]? ids) => new([.. (ids ?? []).Select(i => (JsonNode)i)]);
        return new JsonObject { ["notCollected"] = List(notCollected), ["hiddenSensors"] = List(hiddenSensors), ["hiddenPanels"] = List(hiddenPanels) };
    }
}
