using System.Reflection;
using Wtf.Tray;
using Wtf.Wizard;

namespace Wtf.App;

/// <summary>
/// wintelefluxana.exe, the one signed program of the 2.0 app: <c>tray</c> is the notification-area icon,
/// <c>setup</c> (also without arguments) the setup wizard. It runs as whoever starts it; setup asks Windows for
/// administrator rights itself, the tray never does.
/// </summary>
internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        var rest = args.Length > 0 ? args[1..] : [];
        switch (args.Length > 0 ? args[0] : "setup")
        {
            case "tray": return TrayEntry.Run(rest);
            case "setup": return WizardEntry.Run(rest);
            case "--version":
                Console.Out.WriteLine(Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);
                return 0;
            default: return 2;
        }
    }
}
