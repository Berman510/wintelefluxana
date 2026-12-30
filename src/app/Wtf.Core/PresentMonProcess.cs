using System.ComponentModel;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Wtf.Core;

/// <summary>Intel's PresentMon, started for the collector's game readings:
/// <list type="bullet">
/// <item>only the file <see cref="PresentMonFile"/> accepts;</item>
/// <item>with this process's rights less every privilege but one: it needs to be an administrator to trace frames, and the
/// privilege to look at other accounts' programs to name them (without it, their frames are "&lt;unknown&gt;"'s);</item>
/// <item>in a job from its first instruction: it ends when this process does, however that ends, can start no other
/// program, and has a memory limit;</item>
/// <item>with a trace session of its own, <see cref="SessionName"/>. One that was left behind (Windows keeps a session whose
/// program was killed) is replaced; no other session, HWiNFO's or a benchmark's, is touched.</item>
/// </list></summary>
[SupportedOSPlatform("windows")]
public sealed class PresentMonProcess : ICaptureProcess
{
    public const string SessionName = "wintelefluxana_games";

    const long MaxMemory = 256 * 1024 * 1024;

    readonly AnonymousPipeServerStream output;
    readonly AnonymousPipeServerStream messages;
    readonly SafeFileHandle job;
    readonly SafeProcessHandle process;

    PresentMonProcess(AnonymousPipeServerStream output, AnonymousPipeServerStream messages, SafeFileHandle job, SafeProcessHandle process)
    {
        this.output = output;
        this.messages = messages;
        this.job = job;
        this.process = process;
    }

    public Stream Output => output;

    public Stream Messages => messages;

    /// <summary>Its options: every program's frames except those that are not games, as CSV to standard output.</summary>
    public static IReadOnlyList<string> Arguments() =>
    [
        "--output_stdout", "--no_console_stats", "--qpc_time", "--no_track_input",
        "--session_name", SessionName, "--stop_existing_session",
        .. GamePrograms.NotGameFiles().SelectMany(f => new[] { "--exclude", f }),
    ];

    /// <summary>Starts it.</summary>
    /// <param name="path">PresentMon.exe.</param>
    /// <param name="requireProtectedFolder">As <see cref="PresentMonFile.Problem"/>.</param>
    /// <exception cref="IOException">The file may not be started.</exception>
    /// <exception cref="Win32Exception">Windows did not start it.</exception>
    public static PresentMonProcess Start(string path, bool requireProtectedFolder)
    {
        if (PresentMonFile.Problem(path, requireProtectedFolder) is { } problem)
        {
            throw new IOException(problem);
        }

        return Start(Path.GetFullPath(path), Arguments());
    }

    /// <summary>Starts a program that is known to be the right one.</summary>
    internal static PresentMonProcess Start(string path, IReadOnlyList<string> arguments)
    {
        AnonymousPipeServerStream? output = null, messages = null;
        SafeFileHandle? job = null;
        try
        {
            output = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable, 64 * 1024);
            messages = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable, 4 * 1024);
            job = CreateJob();
            var process = Create(path, arguments, job, output.ClientSafePipeHandle, messages.ClientSafePipeHandle);
            output.DisposeLocalCopyOfClientHandle();      // or the pipes would not end with the process
            messages.DisposeLocalCopyOfClientHandle();
            return new PresentMonProcess(output, messages, job, process);
        }
        catch
        {
            job?.Dispose();
            messages?.Dispose();
            output?.Dispose();
            throw;
        }
    }

    /// <summary>Ends its trace session, on which it ends by itself; if it does not, the job ends it.</summary>
    public void Stop()
    {
        if (WaitForExit(TimeSpan.Zero) is not null)
        {
            return;
        }

        StopSession(SessionName);
        if (WaitForExit(TimeSpan.FromSeconds(2)) is null && !job.IsClosed)
        {
            TerminateJobObject(job, 1);
        }
    }

    public int? WaitForExit(TimeSpan wait)
    {
        if (process.IsClosed)
        {
            return 0;
        }

        return WaitForSingleObject(process, (uint)wait.TotalMilliseconds) == 0 && GetExitCodeProcess(process, out var code) ? code : null;
    }

    public void Dispose()
    {
        Stop();
        job.Dispose();      // ends whatever is left of it
        output.Dispose();
        messages.Dispose();
        process.Dispose();
    }

    /// <summary>Ends the trace session of this name, if there is one. Windows keeps it when the program that began it was killed.</summary>
    /// <returns>Whether there was one, and it was ended.</returns>
    public static bool StopSession(string name)
    {
        ArgumentNullException.ThrowIfNull(name);
        // EVENT_TRACE_PROPERTIES, then room for the names of the session and its log file, which Windows fills in.
        const int size = 120, names = 1024 * sizeof(char);
        var properties = Marshal.AllocHGlobal(size + (2 * names));
        try
        {
            Marshal.Copy(new byte[size + (2 * names)], 0, properties, size + (2 * names));
            Marshal.WriteInt32(properties, 0, size + (2 * names));      // Wnode.BufferSize
            Marshal.WriteInt32(properties, 112, size + names);          // LogFileNameOffset
            Marshal.WriteInt32(properties, 116, size);                  // LoggerNameOffset
            return ControlTraceW(0, name, properties, 1) == 0;          // EVENT_TRACE_CONTROL_STOP
        }
        finally
        {
            Marshal.FreeHGlobal(properties);
        }
    }

    static SafeFileHandle CreateJob()
    {
        var job = CreateJobObjectW(0, null);
        if (job.IsInvalid)
        {
            throw Failed("create a job");
        }

        var limits = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            // JOB_OBJECT_LIMIT_ACTIVE_PROCESS, PROCESS_MEMORY, DIE_ON_UNHANDLED_EXCEPTION, KILL_ON_JOB_CLOSE
            LimitFlags = 0x8 | 0x100 | 0x400 | 0x2000,
            ActiveProcessLimit = 1,
            ProcessMemoryLimit = (nuint)MaxMemory,
        };
        if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()))
        {
            var failed = Failed("set up a job");
            job.Dispose();
            throw failed;
        }

        return job;
    }

    static SafeProcessHandle Create(string path, IReadOnlyList<string> arguments, SafeFileHandle job, SafePipeHandle output, SafePipeHandle messages)
    {
        // TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE | TOKEN_QUERY
        if (!OpenProcessToken(-1, 0x1 | 0x2 | 0x8, out var own))
        {
            throw Failed("read this process's rights");
        }

        using var ownScope = own;
        using var restrictedScope = Restrict(own);
        nint size = 0;
        InitializeProcThreadAttributeList(0, 2, 0, ref size);
        var attributes = Marshal.AllocHGlobal(size);
        var inherited = Marshal.AllocHGlobal(2 * nint.Size);
        var jobs = Marshal.AllocHGlobal(nint.Size);
        var initialized = false;
        try
        {
            if (!InitializeProcThreadAttributeList(attributes, 2, 0, ref size))
            {
                throw Failed("prepare its start");
            }

            initialized = true;
            // Only these two handles are inherited, whatever else in this process can be.
            Marshal.WriteIntPtr(inherited, 0, output.DangerousGetHandle());
            Marshal.WriteIntPtr(inherited, nint.Size, messages.DangerousGetHandle());
            Marshal.WriteIntPtr(jobs, job.DangerousGetHandle());
            // PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROC_THREAD_ATTRIBUTE_JOB_LIST
            if (!UpdateProcThreadAttribute(attributes, 0, 0x20002, inherited, 2 * nint.Size, 0, 0)
                || !UpdateProcThreadAttribute(attributes, 0, 0x2000D, jobs, nint.Size, 0, 0))
            {
                throw Failed("prepare its start");
            }

            var startup = new STARTUPINFOEXW
            {
                cb = Marshal.SizeOf<STARTUPINFOEXW>(),
                dwFlags = 0x100,      // STARTF_USESTDHANDLES
                hStdOutput = output.DangerousGetHandle(),
                hStdError = messages.DangerousGetHandle(),
                lpAttributeList = attributes,
            };
            // DETACHED_PROCESS (no console window, and no program of its own for one, which the job would refuse),
            // CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT
            var command = new StringBuilder(CommandLine(path, arguments));
            if (!CreateProcessAsUserW(restrictedScope, path, command, 0, 0, true, 0x8 | 0x400 | 0x80000, 0, Path.GetDirectoryName(path), ref startup, out var created))
            {
                throw Failed("start it");
            }

            CloseHandle(created.hThread);
            return new SafeProcessHandle(created.hProcess, true);
        }
        finally
        {
            if (initialized)
            {
                DeleteProcThreadAttributeList(attributes);
            }

            Marshal.FreeHGlobal(jobs);
            Marshal.FreeHGlobal(inherited);
            Marshal.FreeHGlobal(attributes);
            GC.KeepAlive(output);
            GC.KeepAlive(messages);
            GC.KeepAlive(job);
        }
    }

    /// <summary>The same rights without the privileges PresentMon has no use for.</summary>
    static SafeAccessTokenHandle Restrict(SafeAccessTokenHandle own)
    {
        const long debug = 20, changeNotify = 23;      // SeDebugPrivilege; SeChangeNotifyPrivilege, which every program has
        const int entry = 12;                          // LUID_AND_ATTRIBUTES: the privilege's 8 bytes, then its state
        GetTokenInformation(own, 3, 0, 0, out var size);      // TokenPrivileges: their number, then an entry for each
        var privileges = Marshal.AllocHGlobal(Math.Max(size, sizeof(int)));
        try
        {
            if (!GetTokenInformation(own, 3, privileges, size, out _))
            {
                throw Failed("read this process's privileges");
            }

            // The entries to take away are moved to the front of the same list.
            var count = Marshal.ReadInt32(privileges);
            var first = privileges + sizeof(int);
            var unused = 0;
            for (var i = 0; i < count; i++)
            {
                var id = Marshal.ReadInt64(first + (i * entry));
                if (id is not (debug or changeNotify))
                {
                    Marshal.WriteInt64(first + (unused++ * entry), id);
                }
            }

            return CreateRestrictedToken(own, 0, 0, 0, (uint)unused, first, 0, 0, out var restricted) ? restricted : throw Failed("limit its rights");
        }
        finally
        {
            Marshal.FreeHGlobal(privileges);
        }
    }

    /// <summary>The command line. The arguments are this class's own: quoted for the spaces in some, none ends in a backslash or has a quote.</summary>
    internal static string CommandLine(string path, IReadOnlyList<string> arguments) =>
        string.Join(' ', arguments.Prepend(path).Select(a => a.Contains('"') || a.EndsWith('\\')
            ? throw new ArgumentException($"'{a}' cannot be an argument.", nameof(arguments))
            : a.Contains(' ') || a.Length == 0 ? $"\"{a}\"" : a));

    static Win32Exception Failed(string what)
    {
        var code = Marshal.GetLastPInvokeError();
        return new Win32Exception(code, $"Windows could not {what}: {Marshal.GetPInvokeErrorMessage(code)}");
    }

    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public nuint MinimumWorkingSetSize;
        public nuint MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public nuint Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
        public nuint ProcessMemoryLimit;
        public nuint JobMemoryLimit;
        public nuint PeakProcessMemoryUsed;
        public nuint PeakJobMemoryUsed;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFOEXW
    {
        public int cb;
        public nint lpReserved;
        public nint lpDesktop;
        public nint lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public nint lpReserved2;
        public nint hStdInput;
        public nint hStdOutput;
        public nint hStdError;
        public nint lpAttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION
    {
        public nint hProcess;
        public nint hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern SafeFileHandle CreateJobObjectW(nint security, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits, uint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);

    [DllImport("advapi32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool OpenProcessToken(nint process, uint access, out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool GetTokenInformation(SafeAccessTokenHandle token, int kind, nint information, int length, out int needed);

    [DllImport("advapi32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CreateRestrictedToken(SafeAccessTokenHandle token, uint flags, uint disableCount, nint disable, uint deleteCount, nint delete, uint restrictCount, nint restrict, out SafeAccessTokenHandle restricted);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool InitializeProcThreadAttributeList(nint list, int count, int flags, ref nint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool UpdateProcThreadAttribute(nint list, uint flags, nint attribute, nint value, nint size, nint previous, nint returnSize);

    [DllImport("kernel32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern void DeleteProcThreadAttributeList(nint list);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CreateProcessAsUserW(SafeAccessTokenHandle token, string application, StringBuilder command, nint processSecurity, nint threadSecurity,
        [MarshalAs(UnmanagedType.Bool)] bool inherit, uint flags, nint environment, string? folder, ref STARTUPINFOEXW startup, out PROCESS_INFORMATION created);

    [DllImport("kernel32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CloseHandle(nint handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern uint WaitForSingleObject(SafeProcessHandle process, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool GetExitCodeProcess(SafeProcessHandle process, out int code);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern int ControlTraceW(ulong session, string name, nint properties, uint control);
}
