using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Wtf.Wizard;

/// <summary>Finds the settings window another copy of this program has open, and brings it to the front.</summary>
internal static class OpenWindow
{
    private const int Restore = 9;

    /// <summary>False when there is none, or it is minimized and Windows does not let this program restore it.</summary>
    public static bool Show()
    {
        using var self = Process.GetCurrentProcess();
        foreach (var p in Process.GetProcessesByName(self.ProcessName))
        {
            using (p)
            {
                try
                {
                    if (p.Id == self.Id || p.SessionId != self.SessionId || p.MainWindowTitle != SettingsForm.Title) continue;
                    var window = p.MainWindowHandle;
                    if (IsIconic(window)) ShowWindow(window, Restore);
                    if (IsIconic(window)) return false;      // a program without administrator rights may not: the one that gets them does it
                    SetForegroundWindow(GetLastActivePopup(window));      // its question, when it is asking one. Refused, Windows flashes it in the taskbar
                    return true;
                }
                catch (InvalidOperationException) { /* it just ended */ }
            }
        }
        return false;
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsIconic(IntPtr window);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindow(IntPtr window, int command);

    [DllImport("user32.dll")]
    private static extern IntPtr GetLastActivePopup(IntPtr window);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr window);
}
