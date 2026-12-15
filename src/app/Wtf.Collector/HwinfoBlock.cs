using System.IO.MemoryMappedFiles;
using Wtf.Core;

/// <summary>Copies HWiNFO's shared-memory block in one piece, holding HWiNFO's mutex while copying when
/// it exists (as HWiNFO's SDK asks readers to), so the copy is one consistent table.</summary>
static class HwinfoBlock
{
    public static byte[] Read()
    {
        Mutex? mutex = null;
        var held = false;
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
            }

            using var map = MemoryMappedFile.OpenExisting(HwinfoSharedMemory.MapName, MemoryMappedFileRights.Read);
            using var view = map.CreateViewStream(0, 0, MemoryMappedFileAccess.Read);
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
