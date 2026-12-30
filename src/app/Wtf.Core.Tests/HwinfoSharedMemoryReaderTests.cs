using System.IO.MemoryMappedFiles;
using System.Runtime.Versioning;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The shared-memory reader against real named mappings and mutexes (session-local names, so
/// these tests never touch HWiNFO's own objects).</summary>
[SupportedOSPlatform("windows")]
public sealed class HwinfoSharedMemoryReaderTests : IDisposable
{
    static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);
    readonly string map = @"Local\wtf-test-map-" + Guid.NewGuid().ToString("N");
    readonly string mutex = @"Local\wtf-test-mutex-" + Guid.NewGuid().ToString("N");
    readonly List<IDisposable> owned = [];

    public void Dispose()
    {
        foreach (var d in owned)
        {
            d.Dispose();
        }
    }

    byte[] Publish(long capacity = 4 * 1024 * 1024)
    {
        var block = HwinfoSharedMemoryTests.Block(ReferenceData.Hwinfo, Now);
        var mmf = MemoryMappedFile.CreateNew(map, capacity);
        owned.Add(mmf);
        using var view = mmf.CreateViewAccessor();
        view.WriteArray(0, block, 0, (int)Math.Min(block.Length, view.Capacity));   // a small mapping holds the header only
        return block;
    }

    [Fact]
    public void Only_the_described_tables_are_copied_under_the_mutex()
    {
        var block = Publish();
        using var m = new Mutex(false, mutex);
        var read = HwinfoSharedMemoryReader.Read(map, mutex);
        Assert.Equal(block, read);                                   // not the 4 MB mapping
        Assert.Equal(422, HwinfoSharedMemory.Parse(read).Readings.Count);
        Assert.True(m.WaitOne(0));                                   // released after the copy
        m.ReleaseMutex();
    }

    [Fact]
    public void A_mutex_held_for_the_whole_wait_skips_the_poll()
    {
        Publish();
        using var m = new Mutex(false, mutex);
        using var holding = new ManualResetEventSlim();
        using var done = new ManualResetEventSlim();
        var t = new Thread(() =>
        {
            m.WaitOne();
            holding.Set();
            done.Wait();
            m.ReleaseMutex();
        });
        t.Start();
        holding.Wait();
        Assert.Throws<TimeoutException>(() => HwinfoSharedMemoryReader.Read(map, mutex, TimeSpan.FromMilliseconds(50)));
        done.Set();
        t.Join();
    }

    [Fact]
    public void An_abandoned_mutex_skips_the_poll_and_is_released()
    {
        Publish();
        using var m = new Mutex(false, mutex);
        var t = new Thread(() => m.WaitOne());                       // ends while holding it: abandoned
        t.Start();
        t.Join();

        var ex = Assert.Throws<InvalidDataException>(() => HwinfoSharedMemoryReader.Read(map, mutex));
        Assert.Contains("abandoned", ex.Message, StringComparison.Ordinal);
        Assert.Equal(422, HwinfoSharedMemory.Parse(HwinfoSharedMemoryReader.Read(map, mutex)).Readings.Count);   // the next poll reads normally
    }

    [Fact]
    public void Without_a_mutex_a_stable_table_is_read()
    {
        var block = Publish();
        Assert.Equal(block, HwinfoSharedMemoryReader.Read(map, mutex));
    }

    [Fact]
    public void Without_a_mutex_a_table_that_keeps_changing_is_not_taken()
    {
        var n = 0;
        Assert.Throws<TimeoutException>(() => HwinfoSharedMemoryReader.Consistent(() => [(byte)n++]));   // every copy differs
        Assert.Equal(6, n);                                                                             // a bounded number of attempts
    }

    [Fact]
    public void Without_a_mutex_a_table_that_settles_is_taken_once_two_copies_agree()
    {
        var copies = new Queue<byte[]>([[1], [2], [3], [3]]);                                           // mid-write, then stable
        Assert.Equal([3], HwinfoSharedMemoryReader.Consistent(copies.Dequeue));
    }

    [Fact]
    public void A_header_describing_more_than_the_mapping_holds_is_refused()
    {
        Publish(capacity: 4096);
        Assert.Throws<InvalidDataException>(() => HwinfoSharedMemoryReader.Read(map, mutex));
    }

    [Fact]
    public void A_missing_mapping_is_reported_as_missing()
    {
        Assert.Throws<FileNotFoundException>(() => HwinfoSharedMemoryReader.Read(map, mutex));
    }
}
