using System.Diagnostics;
using System.Text;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>The engine with real Windows PowerShell and a stand-in for the script: no installer is started.</summary>
public sealed class PowerShellEngineTests : IDisposable
{
    private const string Sentinel = "S3ntinel-Secret-42";
    private readonly string _root = Directory.CreateTempSubdirectory("wtf-engine-").FullName;
    private readonly List<LogLine> _log = [];
    private readonly List<int> _children = [];

    public void Dispose()
    {
        foreach (var id in _children) try { using var p = Process.GetProcessById(id); p.Kill(); p.WaitForExit(5000); } catch (Exception e) when (e is ArgumentException or InvalidOperationException) { }
        for (var i = 0; ; i++)
        {
            try { Directory.Delete(_root, recursive: true); return; }
            catch (IOException) when (i < 20) { Thread.Sleep(100); }
        }
    }

    private PowerShellEngine Engine(string script)
    {
        Directory.CreateDirectory(Path.Combine(_root, "scripts"));
        File.WriteAllText(Path.Combine(_root, "scripts", "Invoke-Setup.ps1"), "$request = [Console]::In.ReadToEnd()\n" + script, new UTF8Encoding(false));
        return new PowerShellEngine(_root);
    }

    private void Log(LogLine l) { lock (_log) _log.Add(l); }

    private const string StartChild = """
        $i = New-Object Diagnostics.ProcessStartInfo "$env:SystemRoot\System32\ping.exe", '-n 60 127.0.0.1'
        $i.UseShellExecute = $false; $i.CreateNoWindow = $true
        $child = [Diagnostics.Process]::Start($i)
        [Console]::Out.WriteLine('{"type":"log","level":"info","text":"child ' + $child.Id + '"}')
        """;

    private int Child()
    {
        lock (_log) { var id = int.Parse(_log.First(l => l.Text.StartsWith("child ", StringComparison.Ordinal)).Text[6..]); _children.Add(id); return id; }
    }

    private static bool Runs(int id)
    {
        try { using var p = Process.GetProcessById(id); return !p.HasExited; } catch (ArgumentException) { return false; }
    }

    [Fact]
    public void Windows_own_powershell_is_started_without_answers()
    {
        var i = PowerShellEngine.StartInfo(@"C:\a b");
        Assert.True(Path.IsPathFullyQualified(i.FileName));
        Assert.True(File.Exists(i.FileName));
        Assert.Equal(["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", @"C:\a b\scripts\Invoke-Setup.ps1"], i.ArgumentList);
        Assert.False(i.UseShellExecute);
    }

    [Fact]
    public async Task The_request_goes_through_standard_input_only()
    {
        var r = new SetupRequest("install") { Secrets = { ["Password"] = Sentinel } };
        var result = await Engine("""
            $o = ConvertFrom-Json $request
            $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").CommandLine
            $inEnv = [bool](Get-ChildItem env: | Where-Object { $_.Value -like '*S3ntinel*' })
            [Console]::Out.WriteLine('{"type":"log","level":"ok","text":"' + $o.secrets.Password.Length + ' ' + ($cmd -like '*S3ntinel*') + ' ' + $inEnv + '"}')
            [Console]::Out.WriteLine('{"type":"result","ok":true,"exitCode":0,"message":"done"}')
            """).RunAsync(r, Log, CancellationToken.None);
        Assert.True(result.Ok);
        Assert.Equal($"{Sentinel.Length} False False", Assert.Single(_log).Text);
    }

    [Fact]
    public async Task Lines_arrive_while_it_works()
    {
        var first = new TaskCompletionSource();
        var go = Path.Combine(_root, "go");
        var run = Engine($$"""
            [Console]::Out.WriteLine('{"type":"log","level":"info","text":"first"}')
            while (-not (Test-Path '{{go}}')) { Start-Sleep -Milliseconds 50 }
            [Console]::Out.WriteLine('{"type":"result","ok":true,"exitCode":0,"message":"done"}')
            """).RunAsync(new("state"), _ => first.TrySetResult(), CancellationToken.None);
        await first.Task.WaitAsync(TimeSpan.FromSeconds(30));
        Assert.False(run.IsCompleted);
        File.WriteAllText(go, "");
        Assert.True((await run).Ok);
    }

    [Fact]
    public async Task No_result_is_a_failure_with_what_was_written()
    {
        var r = await Engine("[Console]::Error.WriteLine('broken'); exit 9").RunAsync(new("state"), Log, CancellationToken.None);
        Assert.Equal((false, SetupResult.NoResult), (r.Ok, r.ExitCode));
        Assert.Contains("exit code 9", r.Message);
        Assert.Contains("broken", r.Message);      // the first look at the PC shows no log
        Assert.Contains(_log, l => l.Level == LogLevel.Warn && l.Text.Contains("broken"));
    }

    [Fact]
    public async Task Stopping_ends_what_the_script_started()
    {
        using var stop = new CancellationTokenSource();
        var r = await Engine(StartChild + "\nStart-Sleep 60").RunAsync(new("install"), l => { Log(l); stop.Cancel(); }, stop.Token).WaitAsync(TimeSpan.FromSeconds(30));
        Assert.Equal(SetupResult.StoppedByUser, r.ExitCode);
        var child = Child();
        for (var i = 0; i < 50 && Runs(child); i++) await Task.Delay(100);
        Assert.False(Runs(child));
    }

    [Fact]
    public async Task Stopping_after_the_result_does_not_hide_it()
    {
        using var stop = new CancellationTokenSource();
        var run = Engine("[Console]::Out.WriteLine('{\"type\":\"result\",\"ok\":true,\"exitCode\":0,\"message\":\"done\"}'); [Console]::Out.Flush(); Set-Content (Join-Path $PSScriptRoot said) x; Start-Sleep 60")
            .RunAsync(new("install"), Log, stop.Token);
        for (var i = 0; i < 300 && !File.Exists(Path.Combine(_root, "scripts", "said")); i++) await Task.Delay(100);
        await Task.Delay(1000);
        stop.Cancel();
        Assert.True((await run.WaitAsync(TimeSpan.FromSeconds(30))).Ok);
    }

    [Fact]
    public async Task What_an_install_leaves_running_goes_on_and_is_not_waited_for()
    {
        var clock = Stopwatch.StartNew();
        // The child has this script's own output, so the output never ends while it runs.
        var r = await Engine(StartChild + "\n[Console]::Out.WriteLine('{\"type\":\"result\",\"ok\":true,\"exitCode\":0,\"message\":\"done\"}')").RunAsync(new("install"), Log, CancellationToken.None);
        Assert.True(r.Ok, r.Message);
        Assert.True(Runs(Child()));
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(40));
    }

    [Fact]
    public async Task A_script_that_dies_is_noticed_while_its_child_holds_the_output()
    {
        var r = await Engine(StartChild + "\nexit 3").RunAsync(new("install"), Log, CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(30));
        Assert.True(Runs(Child()));
        Assert.Contains("exit code 3", r.Message);
    }

    /// <summary>What the installer has started elsewhere, such as the tray through Windows, is not the window's to end. And what the
    /// job ends has another exit code than Stop-Process and Process.Kill give (-1): the two can be told apart afterwards.</summary>
    [Theory]
    [InlineData(true, 1)]
    [InlineData(false, 0)]      // the window goes away without Release
    public async Task The_job_ends_only_what_is_in_it(bool stop, int exitCode)
    {
        Process Start() => Process.Start(new ProcessStartInfo("ping.exe", "-n 60 127.0.0.1") { CreateNoWindow = true, UseShellExecute = false })!;
        using var outside = Start();
        using var inside = Start();
        try
        {
            using (var job = new EngineJob(inside)) if (stop) job.Stop();
            await inside.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(20));
            Assert.Equal(exitCode, inside.ExitCode);
            Assert.False(outside.WaitForExit(500));
        }
        finally { outside.Kill(); }
        Assert.True(outside.WaitForExit(20000));
        Assert.Equal(-1, outside.ExitCode);
    }

    /// <summary>The real script and its read-only look at this PC, understood by the wizard.</summary>
    [Fact]
    public async Task The_real_script_describes_this_pc()
    {
        var r = await new PowerShellEngine(Path.Combine(Repository.Root, "src")).RunAsync(new("state"), Log, CancellationToken.None);
        Assert.True(r.Ok, r.Message);
        var state = new SetupState(r.Data);
        Assert.Matches(@"^\d+\.\d+", state.Version);
        Assert.NotEqual("", state.Hwinfo.State);
        Assert.NotEmpty(state.SourceNote);
        Assert.NotEmpty(new SetupModel(state).Pages());
    }
}
