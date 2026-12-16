using System.IO.MemoryMappedFiles;
using Wtf.Core;

/// <summary>Copies HWiNFO's shared-memory block in one piece, holding HWiNFO's mutex while copying when
/// it exists (as HWiNFO's SDK asks readers to), so the copy is one consistent table. A mapping over the
/// copy limit is refused before any allocation, and a mutex still busy after the wait fails the copy
/// rather than read a table mid-write.</summary>
static class HwinfoBlock
{
    public static byte[] Read()
    {
        Mutex? mutex = null;
        var held = false;
        try
        {
            try
            {
                if (Mutex.TryOpenExisting(HwinfoSharedMemory.MutexName, out mutex))
                {
                    try
                    {
                        held = mutex.WaitOne(TimeSpan.FromMilliseconds(500));
                    }
                    catch (AbandonedMutexException)
                    {
                        held = true;
                    }

                    if (!held)
                    {
                        // HWiNFO is still writing: a copy now could be a torn table, so this read fails and
                        // HwinfoReadingSource reports it as a skipped poll instead of publishing garbage.
                        throw new TimeoutException("HWiNFO held its shared-memory mutex for the whole 500 ms wait.");
                    }
                }
            }
            catch (UnauthorizedAccessException)
            {
                // A mutex whose ACL denies us: copy without it, as when HWiNFO publishes none.
                mutex = null;
            }

            using var map = MemoryMappedFile.OpenExisting(HwinfoSharedMemory.MapName, MemoryMappedFileRights.Read);
            using var view = map.CreateViewStream(0, 0, MemoryMappedFileAccess.Read);
            if (view.Length > HwinfoSharedMemory.MaxBlockBytes)
            {
                throw new InvalidDataException($"HWiNFO shared memory mapping is {view.Length} bytes, over the {HwinfoSharedMemory.MaxBlockBytes}-byte copy limit; refusing to copy a corrupt or unexpected mapping.");
            }

            var block = new byte[view.Length];
            var got = 0;
            while (got < block.Length)
            {
                var n = view.Read(block, got, block.Length - got);
                if (n <= 0)
                {
                    break;
                }

                got += n;
            }

            return got < block.Length ? block[..got] : block;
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
}
