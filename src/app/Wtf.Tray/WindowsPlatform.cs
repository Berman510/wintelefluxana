using System.ComponentModel;
using System.Diagnostics;
using System.Net.Http.Headers;
using System.Security.Principal;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Win32;
using Wtf.Core;

namespace Wtf.Tray;

/// <summary>This PC, for real.</summary>
/// <param name="web">What answers the update check; Windows' own network when null.</param>
internal sealed class WindowsPlatform(HttpMessageHandler? web = null) : ITrayPlatform, IDisposable
{
    const string LatestRelease = "https://api.github.com/repos/Berman510/wintelefluxana/releases/latest";
    const int UserCancelled = 1223;      // ERROR_CANCELLED: the UAC prompt was answered with No

    /// <summary>The uninstall entries LibreHardwareMonitor itself looks for (Test-PawnIOInstalled, CollectorInstall.psm1).</summary>
    public static readonly string[] PawnIoKeys =
    [
        @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO", @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO",
    ];

    // Made on the first check, on whichever thread that is: one that was given up may still be under way.
    readonly Lazy<HttpClient> http = new(() =>
    {
        var client = new HttpClient(web ?? new SocketsHttpHandler()) { Timeout = TimeSpan.FromSeconds(15), MaxResponseContentBufferSize = 4 * 1024 * 1024 };
        client.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("wintelefluxana-tray", null));
        client.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/vnd.github+json"));
        return client;
    });

    public DateTimeOffset Now => DateTimeOffset.UtcNow;

    public string Sid { get; } = CurrentSid();

    public DateTimeOffset? BootTime => NativeMethods.BootTime();

    public bool IsQuiet => NativeMethods.IsQuiet();

    public int ForegroundProcess => NativeMethods.ForegroundProcess();

    public string ServiceState(string name) => NativeMethods.ServiceState(name);

    public bool PawnIoInstalled => PawnIoKeys.Any(k => ReadMachineKey(k, _ => true));

    public PackageRecord? InstalledPackage => ReadPackageRecord();

    internal static PackageRecord? ReadPackageRecord() => ReadMachineKey(PackageRecord.RegistryKey, k => new PackageRecord($"{k.GetValue("InstallFolder")}", $"{k.GetValue("Version")}"));

    public string? FindPathProblem(string folder) => PathTrust.FindProblem(folder);

    public IReadOnlyList<CrashEvent> ReadCrashes() => CrashEvent.ReadNewest();

    public Task<T> Slow<T>(Func<T> work) => Task.Run(work);

    public void OpenLink(Uri link) => Process.Start(new ProcessStartInfo(link.AbsoluteUri) { UseShellExecute = true })?.Dispose();

    public bool IsRunning(int processId, string name)
    {
        try
        {
            using var p = Process.GetProcessById(processId);
            return FrameFact.SameProgram(p.ProcessName, name);
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException)
        {
            return false;
        }
    }

    public FrameFact? ReadFrames(int foregroundProcess)
    {
        try
        {
            if (FrameFact.LabelOf(HwinfoSharedMemory.Parse(HwinfoSharedMemoryReader.Read()).Readings) is not { } label)
            {
                return null;
            }

            string name;
            using (var front = Process.GetProcessById(foregroundProcess))
            {
                name = front.ProcessName;
            }

            return FrameFact.From(label, foregroundProcess, name, GpuShare, ProcessesNamed);
        }
        catch (Exception ex) when (ex is IOException or TimeoutException or InvalidDataException or UnauthorizedAccessException or ArgumentException or InvalidOperationException or Win32Exception)
        {
            return null;      // HWiNFO not running, no counters, the program ended: nothing known
        }
    }

    static List<int> ProcessesNamed(string name)
    {
        var ids = new List<int>();
        foreach (var p in Process.GetProcessesByName(name))
        {
            using (p)
            {
                ids.Add(p.Id);
            }
        }

        return ids;
    }

    /// <summary>Share of the GPU's 3D and compute engines (percent) per process, from Windows' own counters between two reads a second apart.</summary>
    static Dictionary<int, double> GpuShare()
    {
        const string counter = "Utilization Percentage";
        var category = new PerformanceCounterCategory("GPU Engine");
        var before = category.ReadCategory()[counter];
        Thread.Sleep(1000);
        var after = category.ReadCategory()[counter];
        var share = new Dictionary<int, double>();
        if (before is null || after is null)
        {
            return share;
        }

        foreach (InstanceData engine in after.Values)
        {
            if (Regex.Match(engine.InstanceName, "^pid_([0-9]+)_.*engtype_(3D|Compute|Graphics)", RegexOptions.IgnoreCase) is { Success: true } m && before[engine.InstanceName] is { } was)
            {
                var id = int.Parse(m.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture);
                share[id] = share.GetValueOrDefault(id) + CounterSample.Calculate(was.Sample, engine.Sample);
            }
        }

        return share;
    }

    /// <summary>Through the shell, which can ask for administrator rights, but finds out how to start a program from what the account registered,
    /// and any program of the account can change that. So only for a program that is not elevated.</summary>
    public IStartedProgram? Start(LaunchCommand command)
    {
        var start = new ProcessStartInfo(command.File, command.Arguments)
        {
            UseShellExecute = true,
            Verb = command.AsAdministrator ? "runas" : "",
            WindowStyle = command.Hidden ? ProcessWindowStyle.Hidden : ProcessWindowStyle.Normal,
            WorkingDirectory = command.WorkingFolder ?? "",
        };
        try
        {
            return Process.Start(start) is { } p ? new StartedProgram(p) : null;
        }
        catch (Win32Exception ex) when (ex.NativeErrorCode == UserCancelled)
        {
            return null;
        }
    }

    sealed class StartedProgram(Process process) : IStartedProgram
    {
        public bool HasExited
        {
            get
            {
                try
                {
                    return process.HasExited;
                }
                catch (Win32Exception)
                {
                    return false;      // not ours to ask: the time limit ends the wait
                }
            }
        }

        public int? ExitCode
        {
            get
            {
                try
                {
                    return process.HasExited ? process.ExitCode : null;
                }
                catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
                {
                    return null;
                }
            }
        }

        public void Dispose() => process.Dispose();
    }

    /// <summary>Off the caller's thread: finding a proxy can take seconds before the request itself starts.</summary>
    public Task<string> LatestReleaseAsync(CancellationToken cancel) => Task.Run(() => AskAsync(cancel), cancel).WaitAsync(cancel);

    async Task<string> AskAsync(CancellationToken cancel)
    {
        using var json = JsonDocument.Parse(await http.Value.GetStringAsync(new Uri(LatestRelease), cancel));
        return JsonText.Text(json.RootElement, "tag_name");
    }

    public void Dispose()
    {
        if (http.IsValueCreated)
        {
            http.Value.Dispose();
        }
    }

    static string CurrentSid()
    {
        using var me = WindowsIdentity.GetCurrent();
        return me.User?.Value ?? "";
    }

    /// <summary>A key of the 64-bit machine registry, which only administrators write; default without it.</summary>
    static T? ReadMachineKey<T>(string key, Func<RegistryKey, T> read)
    {
        using var machine = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
        using var k = machine.OpenSubKey(key);
        return k is null ? default : read(k);
    }
}
