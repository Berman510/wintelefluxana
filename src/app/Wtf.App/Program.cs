using System.Reflection;
using Wtf.Tray;
using Wtf.Wizard;

namespace Wtf.App;

/// <summary>
/// wintelefluxana.exe, the one signed program of the 2.0 app: <c>tray</c> is the notification-area icon,
/// <c>setup</c> (also without arguments) the setup wizard, <c>settings</c> the settings window of an install,
/// <c>metrics</c> the list of what this PC writes to InfluxDB,
/// <c>open</c> what the Start menu opens: the tray if it is not running, then the settings, and <c>update</c> what the
/// tray starts as administrator to install a newer release. It runs as whoever starts it; setup and settings ask Windows
/// for administrator rights themselves, the tray never does.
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
            case "settings": return WizardEntry.RunSettings(rest);
            case "metrics": return MetricsEntry.Run(rest);
            case "update": return UpdateEntry.Run(rest);
            case "open": return OpenEntry.Run(rest, WizardEntry.ShowOpenSettings, () => WizardEntry.RunSettings([]));
            case "--version":
                Console.Out.WriteLine(Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);
                return 0;
            default: return 2;
        }
    }
}
