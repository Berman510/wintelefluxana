using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Wtf.Wizard;

/// <summary>
/// A Windows job around the script's process and all it starts. <see cref="Stop"/> ends them together, and so does
/// Windows when this program goes away, until <see cref="Release"/>.
/// </summary>
internal sealed class EngineJob : IDisposable
{
    private const int ExtendedLimitInformation = 9;
    private const uint KillOnJobClose = 0x2000;

    private readonly Process _process;
    private readonly SafeFileHandle? _job;

    public EngineJob(Process process)
    {
        _process = process;
        var job = CreateJobObject(IntPtr.Zero, null);
        if (!job.IsInvalid && Limit(job, KillOnJobClose) && AssignProcessToJobObject(job, process.SafeHandle)) _job = job;
        else job.Dispose();      // Stop still ends the process and its children one by one
    }

    public void Stop()
    {
        try
        {
            if (_job is { IsClosed: false } && TerminateJobObject(_job, 1)) return;
            _process.Kill(entireProcessTree: true);
        }
        catch (Exception e) when (e is InvalidOperationException or Win32Exception or AggregateException) { /* it ended by itself */ }
    }

    /// <summary>The work is done: what it left running keeps running.</summary>
    public void Release()
    {
        if (_job is { IsClosed: false }) Limit(_job, 0);
    }

    public void Dispose() => _job?.Dispose();

    private static bool Limit(SafeFileHandle job, uint flags)
    {
        var info = new ExtendedLimits { Basic = { LimitFlags = flags } };
        return SetInformationJobObject(job, ExtendedLimitInformation, ref info, (uint)Marshal.SizeOf<ExtendedLimits>());
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimits
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public nuint MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public nuint Affinity;
        public uint PriorityClass, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }

    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public BasicLimits Basic;
        public IoCounters Io;
        public nuint ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetInformationJobObject(SafeFileHandle job, int infoClass, ref ExtendedLimits info, uint length);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeProcessHandle process);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);
}
