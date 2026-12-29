using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Wtf.Tray;

internal static class NativeMethods
{
    const uint ScManagerConnect = 1, ServiceQueryStatus = 4;
    const int ServiceDoesNotExist = 1060, SystemTimeOfDay = 3;

    [StructLayout(LayoutKind.Sequential)]
    struct ServiceStatus
    {
        public uint Type, State, ControlsAccepted, Win32ExitCode, ServiceExitCode, CheckPoint, WaitHint;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct TimeOfDay
    {
        public long BootTime, CurrentTime, TimeZoneBias;
        public uint TimeZoneId, Reserved;
        public ulong BootTimeBias, SleepTimeBias;
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool DestroyIcon(IntPtr handle);

    [DllImport("user32.dll")]
    static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    [DllImport("shell32.dll")]
    static extern int SHQueryUserNotificationState(out int state);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr OpenSCManagerW(string? machine, string? database, uint access);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr OpenServiceW(IntPtr manager, string name, uint access);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool QueryServiceStatus(IntPtr service, out ServiceStatus status);

    [DllImport("advapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CloseServiceHandle(IntPtr handle);

    [DllImport("ntdll.dll")]
    static extern int NtQuerySystemInformation(int kind, out TimeOfDay information, int length, out int needed);

    public static int ForegroundProcess()
    {
        _ = GetWindowThreadProcessId(GetForegroundWindow(), out var id);
        return (int)id;
    }

    /// <summary>2 busy (full screen), 3 Direct3D full screen, 4 presentation, 6 quiet time.</summary>
    public static bool IsQuiet() => SHQueryUserNotificationState(out var state) == 0 && state is 2 or 3 or 4 or 6;

    /// <summary>The state of a service, with Windows' names for it.</summary>
    /// <exception cref="Win32Exception">Windows does not say.</exception>
    public static string ServiceState(string name)
    {
        var manager = OpenSCManagerW(null, null, ScManagerConnect);
        if (manager == IntPtr.Zero)
        {
            throw new Win32Exception();
        }

        try
        {
            var service = OpenServiceW(manager, name, ServiceQueryStatus);
            if (service == IntPtr.Zero)
            {
                return Marshal.GetLastWin32Error() == ServiceDoesNotExist ? TrayHealth.ServiceMissing : throw new Win32Exception();
            }

            try
            {
                if (!QueryServiceStatus(service, out var status))
                {
                    throw new Win32Exception();
                }

                return status.State switch
                {
                    1 => "Stopped", 2 => "StartPending", 3 => "StopPending", 4 => TrayHealth.ServiceRunning,
                    5 => "ContinuePending", 6 => "PausePending", 7 => "Paused", _ => "Unknown",
                };
            }
            finally
            {
                CloseServiceHandle(service);
            }
        }
        finally
        {
            CloseServiceHandle(manager);
        }
    }

    /// <summary>When Windows started, as it reports it itself (Win32_OperatingSystem.LastBootUpTime): a shutdown with Fast Startup
    /// does not count as a restart.</summary>
    public static DateTimeOffset? BootTime() =>
        NtQuerySystemInformation(SystemTimeOfDay, out var t, Marshal.SizeOf<TimeOfDay>(), out _) == 0 && t.BootTime > 0
            ? new DateTimeOffset(DateTime.FromFileTimeUtc(t.BootTime)) : null;
}
