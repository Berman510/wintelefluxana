using System.IO.MemoryMappedFiles;
using System.Runtime.Versioning;

namespace Wtf.Core;

/// <summary>Copies HWiNFO's shared-memory table out of its named mapping (Windows), so that the copy is
/// one consistent table:
/// <list type="bullet">
/// <item>HWiNFO's mutex held for the copy when it exists (as HWiNFO's SDK asks readers to). Busy for
/// the whole wait: the poll is skipped (<see cref="TimeoutException"/>), never read mid-write.</item>
/// <item>An abandoned mutex (HWiNFO ended while it held it, possibly mid-write): the poll is skipped
/// (<see cref="InvalidDataException"/>), the mutex released.</item>
/// <item>No mutex, or one this process may not open: copied without it, but only accepted when two
/// consecutive copies are byte-identical (a few attempts), so a table being rewritten is not taken.</item>
/// </list>
/// Only the bytes the header says the tables use are copied (about 220 kB on the reference machine,
/// against a 25 MB mapping), bounded by <see cref="HwinfoSharedMemory.MaxBlockBytes"/> before any
/// allocation; <see cref="HwinfoSharedMemory.Parse"/> then validates the copy.</summary>
[SupportedOSPlatform("windows")]
public static class HwinfoSharedMemoryReader
{
    const int HeaderSize = 44, MaxSensors = 4096, MaxReadings = 65536, UnlockedAttempts = 3;
    const uint Signature = 0x53695748;

    /// <summary>Copies the table of the mapping <paramref name="mapName"/>, synchronized by
    /// <paramref name="mutexName"/> (HWiNFO's names by default; others in tests).</summary>
    /// <exception cref="FileNotFoundException">No such mapping (HWiNFO not running, or shared memory off).</exception>
    /// <exception cref="TimeoutException">The table could not be copied consistently in time.</exception>
    /// <exception cref="InvalidDataException">The mutex was abandoned, or the header describes a table the copy limit or the mapping cannot hold.</exception>
    public static byte[] Read(string mapName = HwinfoSharedMemory.MapName, string mutexName = HwinfoSharedMemory.MutexName, TimeSpan? wait = null)
    {
        Mutex? mutex = null;
        var held = false;
        try
        {
            try
            {
                if (!Mutex.TryOpenExisting(mutexName, out mutex))
                {
                    mutex = null;
                }
            }
            catch (UnauthorizedAccessException)
            {
                mutex = null;   // read without it, checked for consistency below
            }

            if (mutex is not null)
            {
                try
                {
                    held = mutex.WaitOne(wait ?? TimeSpan.FromMilliseconds(500));
                }
                catch (AbandonedMutexException)
                {
                    held = true;   // owned now: released in finally
                    throw new InvalidDataException("HWiNFO ended while it was updating its shared-memory table (its mutex was abandoned); this poll is skipped.");
                }

                if (!held)
                {
                    throw new TimeoutException("HWiNFO held its shared-memory mutex for the whole wait.");
                }
            }

            using var map = MemoryMappedFile.OpenExisting(mapName, MemoryMappedFileRights.Read);
            using var view = map.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
            if (held)
            {
                return Copy(view);
            }

            return Consistent(() => Copy(view));
        }
        finally
        {
            if (held)
            {
                mutex!.ReleaseMutex();
            }

            mutex?.Dispose();
        }
    }

    /// <summary>A copy taken without the mutex, accepted only when the next copy is byte-identical, so a
    /// table HWiNFO is rewriting is not taken; a few attempts, then the poll is skipped.</summary>
    internal static byte[] Consistent(Func<byte[]> copy)
    {
        for (var attempt = 0; attempt < UnlockedAttempts; attempt++)
        {
            var a = copy();
            var b = copy();
            if (a.AsSpan().SequenceEqual(b))
            {
                return a;
            }
        }

        throw new TimeoutException($"HWiNFO's shared-memory table kept changing while it was copied without its mutex ({UnlockedAttempts} attempts).");
    }

    /// <summary>The header, then the bytes up to the end of the furthest table. A header that is not a
    /// live table (no signature, DEAD) is returned alone for the parser to name.</summary>
    static byte[] Copy(MemoryMappedViewAccessor view)
    {
        var capacity = view.Capacity;
        if (capacity < HeaderSize)
        {
            throw new InvalidDataException($"HWiNFO shared memory mapping is only {capacity} bytes.");
        }

        var header = new byte[HeaderSize];
        view.ReadArray(0, header, 0, HeaderSize);
        if (BitConverter.ToUInt32(header, 0) != Signature)
        {
            return header;
        }

        long sOff = BitConverter.ToUInt32(header, 20), sSize = BitConverter.ToUInt32(header, 24), sNum = BitConverter.ToUInt32(header, 28);
        long rOff = BitConverter.ToUInt32(header, 32), rSize = BitConverter.ToUInt32(header, 36), rNum = BitConverter.ToUInt32(header, 40);
        if (sNum > MaxSensors || rNum > MaxReadings)
        {
            throw new InvalidDataException($"Implausible HWiNFO sensor/reading counts ({sNum}/{rNum}).");
        }

        var end = Math.Max(HeaderSize, Math.Max(sOff + (sSize * sNum), rOff + (rSize * rNum)));
        if (end > HwinfoSharedMemory.MaxBlockBytes)
        {
            throw new InvalidDataException($"HWiNFO shared memory header describes {end} bytes of tables, over the {HwinfoSharedMemory.MaxBlockBytes}-byte copy limit.");
        }

        if (end > capacity)
        {
            throw new InvalidDataException($"HWiNFO shared memory header describes {end} bytes of tables in a {capacity}-byte mapping.");
        }

        var block = new byte[end];
        view.ReadArray(0, block, 0, (int)end);
        return block;
    }
}
