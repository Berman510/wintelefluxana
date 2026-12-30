// A stand-in for Wtf.Collector.exe in tests (New-CollectorDouble in TestHelpers.psm1 compiles it). It takes the real
// one's commands and does what behaviour.txt next to it says; scan.json next to it is the scan it writes. Both are files
// of the test package, listed in its manifest. It reads no sensors and no other input: nothing in the product knows it.
//   ok       a scan, and health lines with written readings
//   none     the scan finds nothing (exit 1, the real one's message, no file)
//   crash    the scan ends as an access violation does
//   hang     the scan never ends, and has started a process of its own (its id: child.txt next to --out)
//   garbage  the scan writes something that is not a scan, and says it succeeded
//   nofile   the scan says it succeeded and wrote nothing
//   old      a collector without the profile command (exit 2)
//   silent   the scan works; the service's health lines say that nothing was written
//   nogames  the scan works; run is of a collector from before --presentmon: its usage text and exit 2
//   nochoices  the scan works; run is of a collector from before --choices: its usage text and exit 2
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;

static class CollectorDouble
{
    static string Option(string[] args, string name)
    {
        int i = Array.IndexOf(args, name);
        return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
    }

    static int Main(string[] args)
    {
        string home = AppDomain.CurrentDomain.BaseDirectory;
        string behaviour = File.ReadAllText(Path.Combine(home, "behaviour.txt")).Trim();
        string source = Option(args, "--source") ?? "lhm";
        string command = args.Length > 0 ? args[0] : "";
        if (command == "sleep") { Thread.Sleep(600000); return 0; }
        if (command == "profile") return Scan(home, behaviour, source, Option(args, "--out"));
        if (command == "run" && behaviour == "nochoices" && Array.IndexOf(args, "--choices") >= 0)
        {
            Console.Error.WriteLine("usage: Wtf.Collector run [--source lhm|hwinfo] [--profile-out <profile-2.json>]");
            return 2;
        }
        if (command == "run" && behaviour == "nogames" && Array.IndexOf(args, "--presentmon") >= 0)
        {
            Console.Error.WriteLine("usage: Wtf.Collector run [--source lhm|hwinfo] [--profile-out <profile-2.json>] [--choices <sensor-choices.json>]");
            return 2;
        }
        if (command != "run") { Console.Error.WriteLine("usage: a test double"); return 2; }

        Stream output = Console.OpenStandardOutput();
        while (Console.In.ReadLine() != null)
        {
            bool silent = behaviour == "silent";
            var text = new StringBuilder();
            if (!silent)
                text.Append("wtf_sensor,component=cpu,cpuIndex=0,reading=cpu_package_temperature,sensor=cpu,source=" + source + ",unit=celsius value=50.5\n");
            text.Append("wtf_collector_health,source=" + source + (silent ? " readings=0i,written=0i,errors=1i,poll_ms=5,state=\"failed\"\n" : " readings=1i,written=1i,errors=0i,poll_ms=5,state=\"ok\"\n"));
            byte[] bytes = Encoding.UTF8.GetBytes(text.ToString());
            output.Write(bytes, 0, bytes.Length);
            output.Flush();
        }
        return 0;
    }

    static int Scan(string home, string behaviour, string source, string target)
    {
        switch (behaviour)
        {
            case "none":
                Console.Error.WriteLine("no readings from " + source + "; nothing was written");
                return 1;
            case "crash":
                Console.Error.WriteLine("test double: crashing");
                return unchecked((int)0xC0000005);
            case "old":
                Console.Error.WriteLine("usage: Wtf.Collector run|probe");
                return 2;
            case "hang":
                var start = new ProcessStartInfo(Path.Combine(home, "Wtf.Collector.exe"), "sleep");
                start.UseShellExecute = false;
                using (Process child = Process.Start(start))
                    File.WriteAllText(Path.Combine(Path.GetDirectoryName(target), "child.txt"), child.Id.ToString());
                Thread.Sleep(600000);
                return 0;
            case "garbage":
                File.WriteAllText(target, "{ \"kind\": \"something else\" }");
                return 0;
            case "nofile":
                return 0;
        }
        File.WriteAllText(target, File.ReadAllText(Path.Combine(home, "scan.json")).Replace("\"source\": \"lhm\"", "\"source\": \"" + source + "\""));
        Console.Error.WriteLine("warning: a test double made this scan");
        foreach (string name in new[] { "DOTNET_STARTUP_HOOKS", "CORECLR_PROFILER" })
            if (Environment.GetEnvironmentVariable(name) != null) Console.Error.WriteLine("warning: " + name + " is set");
        return 0;
    }
}
