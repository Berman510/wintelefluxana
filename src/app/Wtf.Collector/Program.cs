using System.Diagnostics;
using System.Reflection;
using System.Security.Principal;
using System.Text.Json;
using LibreHardwareMonitor.Hardware;
using Wtf.Core;

// 2.0 phase 1 prototype (docs/roadmap.md, 2.0 plan): open every hardware source LibreHardwareMonitor
// can reach, poll it for a few seconds and dump every sensor reading to JSON, so readings can be
// compared with HWiNFO's shared memory and the collector's cost measured against today's Telegraf.
// It reads the machine and writes one file; it changes no settings and starts no services.

// map-profile: the PC's transition map (docs/data-model.md) from its 1.x hardware profile, for the
// dashboard generator. Reads one file and writes one; no hardware access.
if (args.Length > 0 && args[0] == "map-profile")
{
    string? profilePath = null, mapPath = null;
    for (int i = 1; i < args.Length; i++)
    {
        if (args[i] == "--profile" && i + 1 < args.Length)
        {
            profilePath = args[++i];
        }
        else if (args[i] == "--out" && i + 1 < args.Length)
        {
            mapPath = args[++i];
        }
        else
        {
            profilePath = null;
            break;
        }
    }

    if (profilePath is null || mapPath is null)
    {
        Console.Error.WriteLine("usage: Wtf.Collector map-profile --profile <hardware-profile.json> --out <transition-map.json>");
        return 2;
    }

    var rows = TransitionMap.ReadProfile(File.ReadAllText(profilePath));
    File.WriteAllText(mapPath, TransitionMap.ToJson(TransitionMap.Build(rows), Path.GetFileName(profilePath)), new System.Text.UTF8Encoding(false));
    Console.WriteLine($"{rows.Count} profile rows mapped to {mapPath}");
    return 0;
}

string outPath = Path.Combine(Path.GetTempPath(), "wtfa-lhm-dump.json");
int settleSeconds = 5;
for (int i = 0; i < args.Length; i++)
{
    if (args[i] == "--out" && i + 1 < args.Length)
    {
        outPath = args[++i];
    }
    else if (args[i] == "--seconds" && i + 1 < args.Length
             && int.TryParse(args[i + 1], out int parsed) && parsed is > 0 and <= 120)
    {
        settleSeconds = parsed;
        i++;
    }
    else
    {
        Console.Error.WriteLine("usage: Wtf.Collector [--out <file>] [--seconds <1-120>]");
        return 2;
    }
}

var errors = new HashSet<string>(StringComparer.Ordinal);
var readings = new List<SensorReading>();
var computer = new Computer
{
    IsCpuEnabled = true,
    IsGpuEnabled = true,
    IsMemoryEnabled = true,
    IsMotherboardEnabled = true,
    IsControllerEnabled = true,
    IsStorageEnabled = true,
    IsNetworkEnabled = true,
    IsBatteryEnabled = true,
    IsPsuEnabled = true,
    IsPowerMonitorEnabled = true,
};

var process = Process.GetCurrentProcess();
var cpuBefore = process.TotalProcessorTime;
var watch = Stopwatch.StartNew();
var hardwareCount = 0;
try
{
    computer.Open();
}
catch (Exception ex)
{
    Console.Error.WriteLine($"could not open hardware: {ex.Message}");
    return 1;
}

try
{
    hardwareCount = EnumerateWithSubHardware(computer.Hardware).Count();
    var deadline = Stopwatch.StartNew();
    while (deadline.Elapsed.TotalSeconds < settleSeconds)
    {
        UpdateSensors(computer, readings, errors);
        Thread.Sleep(1000);
    }
}
finally
{
    computer.Close();
}

var cpuMs = Math.Round((process.TotalProcessorTime - cpuBefore).TotalMilliseconds, 1);
var workingSetMb = Math.Round(process.WorkingSet64 / 1024.0 / 1024.0, 1);
var lhmVersion = typeof(Computer).Assembly
    .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
var elevated = new WindowsPrincipal(WindowsIdentity.GetCurrent())
    .IsInRole(WindowsBuiltInRole.Administrator);

var dump = new
{
    generatedUtc = DateTimeOffset.UtcNow.ToString("O"),
    tool = "Wtf.Collector (2.0 phase 1 prototype)",
    lhmVersion,
    elevated,
    settleSeconds,
    elapsedMs = watch.ElapsedMilliseconds,
    workingSetMb,
    processCpuMs = cpuMs,
    hardwareCount,
    sensorCount = readings.Count,
    errors = errors.Order().ToArray(),
    readings = readings.OrderBy(r => r.Hardware).ThenBy(r => r.SensorType).ThenBy(r => r.Name).ToArray(),
};

var directory = Path.GetDirectoryName(Path.GetFullPath(outPath));
if (!string.IsNullOrEmpty(directory))
{
    Directory.CreateDirectory(directory);
}

File.WriteAllText(outPath, JsonSerializer.Serialize(dump, new JsonSerializerOptions { WriteIndented = true }));
Console.WriteLine($"dumped {readings.Count} readings from {hardwareCount} hardware in {watch.ElapsedMilliseconds} ms");
Console.WriteLine($"working set {workingSetMb} MB, process CPU {cpuMs} ms, elevated: {elevated}, LHM {lhmVersion}");
Console.WriteLine($"wrote {Path.GetFullPath(outPath)}");
if (errors.Count > 0)
{
    Console.Error.WriteLine($"{errors.Count} hardware error(s), listed in the dump:");
    foreach (var error in errors.Order().Take(5))
    {
        Console.Error.WriteLine($"  {error}");
    }
}

return 0;

static void UpdateSensors(Computer computer, List<SensorReading> readings, HashSet<string> errors)
{
    readings.Clear();
    foreach (var hardware in EnumerateWithSubHardware(computer.Hardware))
    {
        try
        {
            hardware.Update();
            foreach (var sensor in hardware.Sensors)
            {
                double? value = sensor.Value;
                if (value.HasValue && !double.IsFinite(value.Value))
                {
                    value = null; // NaN/Infinity: the sensor has no valid reading right now
                }

                readings.Add(new SensorReading(
                    hardware.Name,
                    hardware.HardwareType.ToString(),
                    sensor.Identifier.ToString(),
                    sensor.SensorType.ToString(),
                    sensor.Name,
                    value));
            }
        }
        catch (Exception ex)
        {
            errors.Add($"{hardware.Name}: {ex.Message}");
        }
    }
}

static IEnumerable<IHardware> EnumerateWithSubHardware(IList<IHardware> hardware)
{
    foreach (var item in hardware)
    {
        yield return item;
        foreach (var sub in EnumerateWithSubHardware(item.SubHardware))
        {
            yield return sub;
        }
    }
}