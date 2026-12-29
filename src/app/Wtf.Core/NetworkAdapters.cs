using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

namespace Wtf.Core;

/// <summary>
/// Which network interfaces are adapters in this PC. LHM lists every interface Windows has: each filter driver's
/// layer on each adapter, WAN miniports, the kernel debugger's and adapters no longer there (33 for 4 on the
/// reference machine). Windows says which are hardware (GetIfTable2), so no name is guessed from, whatever the
/// language. What Windows does not list, or a failed call, is kept: better a reading too many than one missing.
/// </summary>
public static class NetworkAdapters
{
    // MIB_IF_TABLE2 / MIB_IF_ROW2 (netioapi.h): the same layout in 32 and 64 bit.
    internal const int FirstRow = 8, RowSize = 1352, GuidOffset = 12, FlagsOffset = 1152, OperStatusOffset = 1156;
    internal const byte HardwareInterface = 1;
    internal const int NotPresent = 6;

    static readonly Regex IdentifierGuid = new(@"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", RegexOptions.IgnoreCase);

    /// <summary>Every interface Windows lists, and whether it is hardware that is present now. Empty when Windows does not say.</summary>
    public static IReadOnlyDictionary<Guid, bool> Read()
    {
        if (!OperatingSystem.IsWindows() || GetIfTable2(out var table) != 0)
        {
            return new Dictionary<Guid, bool>();
        }

        try
        {
            var bytes = new byte[FirstRow + (Marshal.ReadInt32(table) * RowSize)];
            Marshal.Copy(table, bytes, 0, bytes.Length);
            return Parse(bytes);
        }
        finally
        {
            FreeMibTable(table);
        }
    }

    internal static Dictionary<Guid, bool> Parse(ReadOnlySpan<byte> table)
    {
        var found = new Dictionary<Guid, bool>();
        var count = BinaryPrimitives.ReadInt32LittleEndian(table);
        for (var i = 0; i < count; i++)
        {
            var row = table.Slice(FirstRow + (i * RowSize), RowSize);
            found[new Guid(row.Slice(GuidOffset, 16))] = (row[FlagsOffset] & HardwareInterface) != 0
                && BinaryPrimitives.ReadInt32LittleEndian(row[OperStatusOffset..]) != NotPresent;
        }

        return found;
    }

    /// <summary>Whether to read an LHM network item ("/nic/{interface GUID}").</summary>
    public static bool IsWanted(string identifier, IReadOnlyDictionary<Guid, bool> adapters)
    {
        var match = IdentifierGuid.Match(identifier);
        return !match.Success || !adapters.TryGetValue(Guid.Parse(match.Value), out var present) || present;
    }

    [DllImport("iphlpapi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern int GetIfTable2(out IntPtr table);

    [DllImport("iphlpapi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern void FreeMibTable(IntPtr table);
}
