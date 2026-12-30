using System.Buffers.Binary;
using System.Net.NetworkInformation;
using Xunit;

namespace Wtf.Core.Tests;

public class NetworkAdaptersTests
{
    static readonly Guid Ethernet = new("11111111-2222-3333-4444-555555555555");
    static readonly Guid Filter = new("22222222-2222-3333-4444-555555555555");
    static readonly Guid Unplugged = new("33333333-2222-3333-4444-555555555555");
    static readonly Guid Disconnected = new("44444444-2222-3333-4444-555555555555");

    static byte[] Table(params (Guid Id, byte Flags, int Status)[] rows)
    {
        var t = new byte[NetworkAdapters.FirstRow + (rows.Length * NetworkAdapters.RowSize)];
        BinaryPrimitives.WriteInt32LittleEndian(t, rows.Length);
        for (var i = 0; i < rows.Length; i++)
        {
            var row = t.AsSpan(NetworkAdapters.FirstRow + (i * NetworkAdapters.RowSize), NetworkAdapters.RowSize);
            rows[i].Id.TryWriteBytes(row[NetworkAdapters.GuidOffset..]);
            row[NetworkAdapters.FlagsOffset] = rows[i].Flags;
            BinaryPrimitives.WriteInt32LittleEndian(row[NetworkAdapters.OperStatusOffset..], rows[i].Status);
        }

        return t;
    }

    [Fact]
    public void Keeps_hardware_that_is_present_connected_or_not()
    {
        var a = NetworkAdapters.Parse(Table((Ethernet, 0b101, 1), (Filter, 0b010, 1), (Unplugged, 0b101, 6), (Disconnected, 0b101, 2)));
        Assert.Equal(4, a.Count);
        Assert.True(NetworkAdapters.IsWanted($"/nic/{{{Ethernet}}}", a));
        Assert.False(NetworkAdapters.IsWanted($"/nic/{{{Filter}}}", a));
        Assert.False(NetworkAdapters.IsWanted($"/nic/{{{Unplugged}}}", a));
        Assert.True(NetworkAdapters.IsWanted($"/nic/{{{Disconnected}}}", a));
        Assert.False(NetworkAdapters.IsWanted("/nic/%7B" + Filter.ToString().ToUpperInvariant() + "%7D", a));
    }

    [Fact]
    public void Keeps_what_Windows_does_not_list_and_everything_when_it_says_nothing()
    {
        var a = NetworkAdapters.Parse(Table((Filter, 0, 1)));
        Assert.True(NetworkAdapters.IsWanted($"/nic/{{{Ethernet}}}", a));
        Assert.True(NetworkAdapters.IsWanted("/nic/not-a-guid", a));
        Assert.True(NetworkAdapters.IsWanted($"/nic/{{{Filter}}}", new Dictionary<Guid, bool>()));
    }

    [Fact]
    public void The_layout_matches_this_Windows()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        // Every interface .NET lists is found under its own GUID; the loopback is no hardware.
        var a = NetworkAdapters.Read();
        var all = NetworkInterface.GetAllNetworkInterfaces();
        Assert.NotEmpty(all);
        Assert.All(all, n => Assert.True(a.ContainsKey(Guid.Parse(n.Id)), n.Name));
        Assert.All(all.Where(n => n.NetworkInterfaceType == NetworkInterfaceType.Loopback), n => Assert.False(a[Guid.Parse(n.Id)]));
    }
}
