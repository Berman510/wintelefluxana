# The port InfluxDB uses for backup and restore, closed on this PC: a filter of our own in the Windows Filtering Platform
# (WFP), made through its documented API. A Windows Firewall rule cannot do it: Windows' own filters permit connections from
# this PC to itself, and the rules are not asked. The design and its sources: docs/security.md#the-port-filter.
#
# Four objects, each with a fixed GUID, so they are found again without a record: a provider, a sublayer and two filters. An
# object with one of these GUIDs is ours; no other one is ever changed. All are added, or removed, in one transaction.
# The C# is here and not in src/app: the installer has to work without the app, and this way it is part of a signed script.
Set-StrictMode -Version 2

function Initialize-PortFilter {
    if ('Wtf.PortFilter' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]      // never a fwpuclnt.dll from another folder
namespace Wtf {
    // The structures are those of fwpmtypes.h and fwptypes.h; x64 and ARM64 have the same layout.
    public static class PortFilter {
        // The same in every version: an upgrade and an uninstall find what an older version made. Also in docs/troubleshooting.md.
        static Guid provider = new Guid("e9e7f53f-d716-4a8a-917b-e202aff464ff"), subLayer = new Guid("703a38e3-21c7-4d30-9c9e-56e025f93065"),
            connect = new Guid("84a734fd-1ec9-4d2e-8d80-20f564cbcdab"), accept = new Guid("c8590378-8314-4beb-820b-95a879122d70");
        // fwpmu.h: FWPM_LAYER_ALE_AUTH_CONNECT_V4, FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4; FWPM_CONDITION_IP_PROTOCOL, _REMOTE_ADDRESS, _REMOTE_PORT, _LOCAL_ADDRESS, _LOCAL_PORT
        static readonly Guid connectLayer = new Guid("c38d57d1-05a7-4c33-904f-7fbceee60e82"), acceptLayer = new Guid("e1cd9fe7-f4b5-4273-96c0-592e487b8650");
        static readonly Guid protocol = new Guid("3971ef2b-623e-4f9a-8cb1-6e79b806b9a7"),
            remoteAddress = new Guid("b235ae9a-1d64-49b8-a44c-5ff3d9095045"), remotePort = new Guid("c35a604d-d22b-4e1a-91b4-68f674ee674b"),
            localAddress = new Guid("d9ee00de-c1ef-4617-bfe3-ffd8f5a08957"), localPort = new Guid("0c1ba1af-5765-453f-af22-a8f791ac775b");
        const uint Persistent = 1, ClearActionRight = 8, Disabled = 0x20;      // FWPM_FILTER_FLAG_*; persistent is 1 for the provider and the sublayer too
        const uint Block = 0x1001;                                             // FWP_ACTION_BLOCK
        const uint UInt8 = 1, UInt16 = 2, UInt32 = 3;                          // FWP_DATA_TYPE; 0 is FWP_EMPTY

        [StructLayout(LayoutKind.Sequential)] struct Display { [MarshalAs(UnmanagedType.LPWStr)] public string Name, Description; }
        [StructLayout(LayoutKind.Sequential)] struct Blob { public uint Size; public IntPtr Data; }
        [StructLayout(LayoutKind.Sequential)] struct Value { public uint Type; public IntPtr Data; }      // a union of a pointer and numbers up to 32 bits
        [StructLayout(LayoutKind.Sequential)] struct Provider { public Guid Key; public Display Display; public uint Flags; public Blob Data; public IntPtr ServiceName; }
        [StructLayout(LayoutKind.Sequential)] struct SubLayer { public Guid Key; public Display Display; public uint Flags; public IntPtr Provider; public Blob Data; public ushort Weight; }
        [StructLayout(LayoutKind.Sequential)] struct Condition { public Guid Field; public uint Match; public Value Value; }       // Match 0: FWP_MATCH_EQUAL
        [StructLayout(LayoutKind.Sequential)] struct Filter {
            public Guid Key; public Display Display; public uint Flags; public IntPtr Provider; public Blob Data; public Guid Layer, SubLayer; public Value Weight;
            public uint ConditionCount; public IntPtr Conditions; public uint Action; public Guid ActionKey;
            public ulong Context, ContextRest; public IntPtr Reserved; public ulong Id; public Value EffectiveWeight;
        }

        [DllImport("fwpuclnt.dll")] static extern uint FwpmEngineOpen0(IntPtr server, uint authentication, IntPtr identity, IntPtr session, out IntPtr engine);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmEngineClose0(IntPtr engine);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmTransactionBegin0(IntPtr engine, uint flags);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmTransactionCommit0(IntPtr engine);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmProviderAdd0(IntPtr engine, [In] ref Provider provider, IntPtr security);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmSubLayerAdd0(IntPtr engine, [In] ref SubLayer subLayer, IntPtr security);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmFilterAdd0(IntPtr engine, [In] ref Filter filter, IntPtr security, IntPtr id);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmFilterGetByKey0(IntPtr engine, [In] ref Guid key, out IntPtr filter);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmFilterDeleteByKey0(IntPtr engine, [In] ref Guid key);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmSubLayerDeleteByKey0(IntPtr engine, [In] ref Guid key);
        [DllImport("fwpuclnt.dll")] static extern uint FwpmProviderDeleteByKey0(IntPtr engine, [In] ref Guid key);
        [DllImport("fwpuclnt.dll")] static extern void FwpmFreeMemory0(ref IntPtr memory);

        static void Check(uint code, string call) {
            if (code != 0) throw new Win32Exception((int)code, call + ": " + new Win32Exception((int)code).Message.TrimEnd('.', ' ') + " (0x" + code.ToString("X8") + ")");
        }
        // False when there is no such object: FWP_E_FILTER_NOT_FOUND, FWP_E_PROVIDER_NOT_FOUND, FWP_E_SUBLAYER_NOT_FOUND.
        static bool Found(uint code, string call) {
            if (code == 0x80320003 || code == 0x80320005 || code == 0x80320007) return false;
            Check(code, call); return true;
        }
        static IntPtr Open() { IntPtr e; Check(FwpmEngineOpen0(IntPtr.Zero, 10, IntPtr.Zero, IntPtr.Zero, out e), "FwpmEngineOpen0"); return e; }      // RPC_C_AUTHN_WINNT

        // The port one of the two filters blocks, 0 when it is not there, -1 when it does not do what Add makes it do.
        static int PortOf(IntPtr engine, Guid key, Guid portField) {
            IntPtr found;
            if (!Found(FwpmFilterGetByKey0(engine, ref key, out found), "FwpmFilterGetByKey0")) return 0;
            try {
                var f = (Filter)Marshal.PtrToStructure(found, typeof(Filter));
                if (f.Action != Block || f.SubLayer != subLayer || (f.Flags & Persistent) == 0 || (f.Flags & Disabled) != 0 || f.ConditionCount != 3) return -1;
                for (int i = 0; i < 3; i++) {
                    var c = (Condition)Marshal.PtrToStructure(new IntPtr(f.Conditions.ToInt64() + i * Marshal.SizeOf(typeof(Condition))), typeof(Condition));
                    if (c.Field == portField && c.Value.Type == UInt16) return (int)(c.Value.Data.ToInt64() & 0xFFFF);
                }
                return -1;
            } finally { FwpmFreeMemory0(ref found); }
        }
        static int Find(IntPtr engine) {
            int a = PortOf(engine, connect, remotePort), b = PortOf(engine, accept, localPort);
            return a == b ? a : -1;
        }
        static bool Delete(IntPtr engine) {
            // The filters first: what others refer to cannot be deleted.
            bool any = Found(FwpmFilterDeleteByKey0(engine, ref connect), "FwpmFilterDeleteByKey0");
            any |= Found(FwpmFilterDeleteByKey0(engine, ref accept), "FwpmFilterDeleteByKey0");
            any |= Found(FwpmSubLayerDeleteByKey0(engine, ref subLayer), "FwpmSubLayerDeleteByKey0");
            return any | Found(FwpmProviderDeleteByKey0(engine, ref provider), "FwpmProviderDeleteByKey0");
        }
        static void AddFilter(IntPtr engine, Guid key, Guid layer, Guid addressField, Guid portField, int port, Display display, IntPtr providerKey) {
            // All three must match: TCP (6), 127.0.0.1, the port; numbers in the PC's own byte order.
            var conditions = new[] {
                new Condition { Field = protocol, Value = new Value { Type = UInt8, Data = new IntPtr(6) } },
                new Condition { Field = addressField, Value = new Value { Type = UInt32, Data = new IntPtr(0x7F000001) } },
                new Condition { Field = portField, Value = new Value { Type = UInt16, Data = new IntPtr(port) } } };
            int size = Marshal.SizeOf(typeof(Condition));
            IntPtr list = Marshal.AllocHGlobal(size * conditions.Length);
            try {
                for (int i = 0; i < conditions.Length; i++) Marshal.StructureToPtr(conditions[i], new IntPtr(list.ToInt64() + i * size), false);
                var f = new Filter { Key = key, Display = display, Flags = Persistent | ClearActionRight, Provider = providerKey, Layer = layer, SubLayer = subLayer,
                    ConditionCount = (uint)conditions.Length, Conditions = list, Action = Block };
                Check(FwpmFilterAdd0(engine, ref f, IntPtr.Zero, IntPtr.Zero), "FwpmFilterAdd0");
            } finally { Marshal.FreeHGlobal(list); }
        }

        /// <summary>The port that is blocked, 0 when nothing of ours is there, -1 when only a part or something else is.</summary>
        public static int Find() { IntPtr e = Open(); try { return Find(e); } finally { FwpmEngineClose0(e); } }

        /// <summary>Blocks a port in place of the one blocked before. False when that was so already, and nothing is changed.</summary>
        public static bool Add(int port, string name, string description) {
            IntPtr e = Open(), key = Marshal.AllocHGlobal(16);
            try {
                Marshal.StructureToPtr(provider, key, false);
                Check(FwpmTransactionBegin0(e, 0), "FwpmTransactionBegin0");
                if (Find(e) == port) return false;
                Delete(e);
                var display = new Display { Name = name, Description = description };
                // No service name: Windows would leave the filters out when that service does not start by itself.
                var p = new Provider { Key = provider, Display = display, Flags = Persistent };
                Check(FwpmProviderAdd0(e, ref p, IntPtr.Zero), "FwpmProviderAdd0");
                // Looked at before every other sublayer, so no permit there is final before this block.
                var s = new SubLayer { Key = subLayer, Display = display, Flags = Persistent, Provider = key, Weight = 0xFFFF };
                Check(FwpmSubLayerAdd0(e, ref s, IntPtr.Zero), "FwpmSubLayerAdd0");
                AddFilter(e, connect, connectLayer, remoteAddress, remotePort, port, display, key);
                AddFilter(e, accept, acceptLayer, localAddress, localPort, port, display, key);
                Check(FwpmTransactionCommit0(e), "FwpmTransactionCommit0");
                return true;
            } finally { FwpmEngineClose0(e); Marshal.FreeHGlobal(key); }      // closing ends a transaction that was not committed, without any change
        }

        /// <summary>Deletes the four objects. False when none was there.</summary>
        public static bool Remove() {
            IntPtr e = Open();
            try {
                Check(FwpmTransactionBegin0(e, 0), "FwpmTransactionBegin0");
                bool any = Delete(e);
                if (any) Check(FwpmTransactionCommit0(e), "FwpmTransactionCommit0");
                return any;
            } finally { FwpmEngineClose0(e); }
        }
    }
}
'@
}

function Get-PortFilter {
    <# The port our filter blocks; 0 when there is none, -1 when only a part of it is there. Needs administrator rights; changes nothing. #>
    Initialize-PortFilter
    [Wtf.PortFilter]::Find()
}

function Set-PortFilter {
    <# Blocks TCP connections to 127.0.0.1 on this port, for every program, in place of the port blocked before. $false when it was so already. #>
    param([Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Port)
    Initialize-PortFilter
    [Wtf.PortFilter]::Add($Port, "wintelefluxana: InfluxDB's port $Port",
        "Closes the port the local InfluxDB of wintelefluxana (WTFA) uses for backup and restore: TCP to 127.0.0.1, port $Port, for every program on this PC. Nothing else is blocked. WTFA's uninstaller removes it; so does the command in docs/troubleshooting.md.")
}

function Remove-PortFilter {
    <# Removes our filter and what belongs to it. $false when there was none. #>
    Initialize-PortFilter
    [Wtf.PortFilter]::Remove()
}

function Test-LocalPort {
    <# Whether a program answers on this port of 127.0.0.1. #>
    param([Parameter(Mandatory)][int]$Port, [int]$TimeoutMs = 3000)
    $c = New-Object Net.Sockets.TcpClient
    try { $c.ConnectAsync('127.0.0.1', $Port).Wait($TimeoutMs) -and $c.Connected } catch { $false } finally { $c.Dispose() }
}

Export-ModuleMember -Function Get-PortFilter, Set-PortFilter, Remove-PortFilter, Test-LocalPort
