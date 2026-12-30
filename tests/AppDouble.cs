// A stand-in for wintelefluxana.exe in tests (New-AppDouble in TestHelpers.psm1 compiles it). "tray", "setup" and "settings" run
// until they are ended (five minutes at most) and keep the program file open, as a .NET single-file program does: Windows then
// refuses to rename or delete its folder. No window, no notification icon.
using System;
using System.IO;
using System.Reflection;
using System.Threading;

static class AppDouble
{
    static int Main(string[] args)
    {
        string command = args.Length > 0 ? args[0] : "setup";
        if (command == "--version") { Console.Out.WriteLine("1.0.0+double"); return 0; }
        if (command != "tray" && command != "setup" && command != "settings") return 2;
        using (new FileStream(Assembly.GetExecutingAssembly().Location, FileMode.Open, FileAccess.Read, FileShare.Read)) Thread.Sleep(300000);
        return 0;
    }
}
