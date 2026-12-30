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

// run: the 2.0 collector, as a Telegraf execd input with signal = "STDIN" (docs/data-model.md). Each
// line on standard input is one gather; wtf_sensor lines go to standard output. One source per PC.
if (args.Length > 0 && args[0] == "run")
{
    string? profileOut = null;
    string? choicesPath = null;
    string? presentMon = null;
    var sourceName = "hwinfo";      // the default source (docs/roadmap.md); the installer always names it
    for (int i = 1; i < args.Length; i++)
    {
        if (args[i] == "--profile-out" && i + 1 < args.Length)
        {
            profileOut = args[++i];
        }
        else if (args[i] == "--source" && i + 1 < args.Length)
        {
            sourceName = args[++i];
        }
        else if (args[i] == "--choices" && i + 1 < args.Length)
        {
            choicesPath = args[++i];
        }
        else if (args[i] == "--presentmon" && i + 1 < args.Length)
        {
            presentMon = args[++i];
        }
        else
        {
            Console.Error.WriteLine("usage: Wtf.Collector run [--source lhm|hwinfo] [--profile-out <profile-2.json>] [--choices <sensor-choices.json>] [--presentmon <PresentMon.exe> (source lhm only)]");
            return 2;
        }
    }

    if (sourceName is not ("lhm" or "hwinfo"))
    {
        Console.Error.WriteLine($"unknown source '{sourceName}' (lhm or hwinfo)");
        return 2;
    }

    var kind = sourceName == "lhm" ? SensorSource.Lhm : SensorSource.Hwinfo;
    if (presentMon is not null && kind != SensorSource.Lhm)
    {
        Console.Error.WriteLine("--presentmon is for source lhm: HWiNFO has the games' readings itself");
        return 2;
    }

    var (source, session) = CreateSource(kind);
    using var sessionScope = session;
    // Read once: a change to the file takes effect when Telegraf starts the collector again.
    var choices = choicesPath is null ? null : CollectorChoices.Load(choicesPath, Console.Error);
    // Windows keeps the trace session of a PresentMon that was killed with the collector: this one's own, by its name.
    PresentMonProcess.StopSession(PresentMonProcess.SessionName);
    // The games' frames, which LibreHardwareMonitor does not have (docs/data-model.md, Game readings).
    using var games = presentMon is not null && (choices?.CollectsGames ?? true) ? new GameCapture(() => PresentMonProcess.Start(presentMon, Privileged())) : null;
    if (games is not null)
    {
        source = new SourceWithGames(source, games);
    }

    var loop = new CollectorLoop([source], new CollectorOptions(kind, profileOut, Privileged(), choices));
    var stdout = new StreamWriter(Console.OpenStandardOutput(), new System.Text.UTF8Encoding(false)) { AutoFlush = false };
    loop.Run(Console.In, stdout, Console.Error);
    stdout.Flush();
    return 0;
}

// profile: the PC's sensor list, once, before the collector has run (docs/data-model.md), for the
// installer. It reads the source's sensors for a few seconds and writes one file.
if (args.Length > 0 && args[0] == "profile")
{
    if (ProfileScan.Parse(args[1..]) is not { } request)
    {
        Console.Error.WriteLine(ProfileScan.Usage);
        return ProfileScan.BadArguments;
    }

    var (source, session) = CreateSource(request.Source);
    using var sessionScope = session;
    var scanTime = Stopwatch.StartNew();
    return ProfileScan.Run(source, request, Privileged(), Console.Out, Console.Error, () => scanTime.Elapsed, Thread.Sleep);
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
    hardwareCount = LhmSensors.EnumerateWithSubHardware(computer.Hardware).Count();
    var deadline = Stopwatch.StartNew();
    while (deadline.Elapsed.TotalSeconds < settleSeconds)
    {
        LhmSensors.UpdateSensors(computer, readings, errors, everyInterface: true);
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

// A source as `run` and `profile` read it, with what to dispose when done (LHM's hardware session).
static (IReadingSource Source, IDisposable? Session) CreateSource(SensorSource kind)
{
    if (kind == SensorSource.Hwinfo)
    {
        // HWiNFO updates its table every polling interval (1 s by default); a minute without an
        // update means it is hung or paused, and its values are no longer current.
        return (new HwinfoReadingSource(() => HwinfoSharedMemoryReader.Read(), TimeSpan.FromSeconds(60)), null);
    }

    var lhm = new LhmHardware();
    var (vendor, family, model) = CpuIdentity();
    return (new LhmReadingSource(lhm.Read, LhmReadingSource.IsUntrustedVidCpu(vendor, family, model)), lhm);
}

// SYSTEM (the Telegraf service), or a token with Administrators enabled: the profile is then written
// only into an administrators-only folder (ProfileFile).
static bool Privileged()
{
    using var id = System.Security.Principal.WindowsIdentity.GetCurrent();
    return id.IsSystem || (id.Groups?.Any(g => g.Value == "S-1-5-32-544") ?? false);
}

// CPU vendor, family and model from CPUID (leaf 0 and 1), extended family and model folded in as the
// AMD and Intel manuals define them. Used to decide whether LHM's core VID can be trusted.
static (string Vendor, int Family, int Model) CpuIdentity()
{
    if (!System.Runtime.Intrinsics.X86.X86Base.IsSupported)
    {
        return ("", 0, 0);
    }

    var (_, ebx, ecx, edx) = System.Runtime.Intrinsics.X86.X86Base.CpuId(0, 0);
    var vendor = string.Concat(
        System.Text.Encoding.ASCII.GetString(BitConverter.GetBytes(ebx)),
        System.Text.Encoding.ASCII.GetString(BitConverter.GetBytes(edx)),
        System.Text.Encoding.ASCII.GetString(BitConverter.GetBytes(ecx)));
    var eax = System.Runtime.Intrinsics.X86.X86Base.CpuId(1, 0).Eax;
    var baseFamily = (eax >> 8) & 0xF;
    var family = baseFamily == 0xF ? baseFamily + ((eax >> 20) & 0xFF) : baseFamily;
    var model = (eax >> 4) & 0xF;
    if (baseFamily is 0xF or 0x6)
    {
        model |= ((eax >> 16) & 0xF) << 4;
    }

    return (vendor, family, model);
}
