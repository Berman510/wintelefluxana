using System.Text;

namespace Wtf.Core;

/// <summary>One copy of HWiNFO's shared-memory sensor table: its header and every reading.</summary>
public sealed record HwinfoSnapshot(uint Version, uint Revision, DateTimeOffset PollTime, IReadOnlyList<HwinfoReading> Readings);

/// <summary>HWiNFO's shared-memory sensor table (<c>Global\HWiNFO_SENS_SM2</c>, enabled in HWiNFO under
/// Settings &gt; "Shared Memory Support"), the same layout the 1.x reader (src/scripts/HWiNFO.psm1) and the
/// 1.x Telegraf plugin read. Header: signature 'HWiS', version, revision, poll time (Unix seconds), then
/// the offset, element size and count of the sensor table and of the reading table. Every offset and
/// count is checked against the block before use, the two tables may not overlap each other or the
/// header, and the poll time must be a plausible Unix timestamp, so an unexpected, truncated or corrupt
/// layout fails with a clear error instead of reading garbage. Names are the ones the user sees (renamed
/// labels), which is
/// what 1.x stored.</summary>
public static class HwinfoSharedMemory
{
    public const string MapName = "Global\\HWiNFO_SENS_SM2";
    public const string MutexName = "Global\\HWiNFO_SM2_MUTEX";

    /// <summary>Largest block the collector copies; the block reader (HwinfoBlock) enforces it before
    /// allocating. Far above the largest table the parser accepts (the count caps below at generous
    /// element sizes) and far below a corrupt or hostile mapping's size, so a damaged block cannot make
    /// the collector allocate unbounded memory.</summary>
    public const long MaxBlockBytes = 128L * 1024 * 1024;

    /// <summary>The layout versions read: 2 is what current HWiNFO publishes (2.1 checked 2026-12-16 on
    /// the reference machine, with elements larger than the minimum), 1 the same fields in older
    /// releases. Fields are read at fixed offsets within each element, so a newer revision that appends
    /// fields is read correctly; a new major version is refused until checked.</summary>
    static readonly uint[] SupportedVersions = [1, 2];

    const uint Signature = 0x53695748;      // "HWiS"
    const uint DeadSignature = 0x44414544;  // "DEAD": HWiNFO closed, or the free version's 12-hour limit
    const int HeaderSize = 44, SensorMin = 264, ReadingMin = 316, MaxSensors = 4096, MaxReadings = 65536;
    static readonly string[] Types = ["none", "temp", "volt", "fan", "current", "power", "clock", "usage", "other"];
    static readonly Encoding Utf8Strict = new UTF8Encoding(false, throwOnInvalidBytes: true);
    static readonly Encoding Ansi = Encoding.Latin1;
    static readonly long MinUnixSeconds = DateTimeOffset.MinValue.ToUnixTimeSeconds();
    static readonly long MaxUnixSeconds = DateTimeOffset.MaxValue.ToUnixTimeSeconds();

    /// <summary>Parses one copy of the block.</summary>
    /// <exception cref="InvalidDataException">The block is not a usable sensor table; the message says why.</exception>
    public static HwinfoSnapshot Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < HeaderSize)
        {
            throw new InvalidDataException($"HWiNFO shared memory is truncated ({b.Length} bytes).");
        }

        var sig = U32(b, 0);
        if (sig == DeadSignature)
        {
            throw new InvalidDataException("HWiNFO shared memory is marked DEAD (HWiNFO closed, or the free version's 12-hour shared-memory limit was reached).");
        }

        if (sig != Signature)
        {
            throw new InvalidDataException($"Unexpected HWiNFO shared memory signature 0x{sig:X8}.");
        }

        uint version = U32(b, 4), revision = U32(b, 8);
        if (!SupportedVersions.Contains(version) || revision > 0xFFFF)
        {
            throw new InvalidDataException($"Unsupported HWiNFO shared memory layout version {version}.{revision} (supported: {string.Join(", ", SupportedVersions)}); update wintelefluxana, or report this HWiNFO version.");
        }

        var pollSeconds = BitConverter.ToInt64(b[12..20]);
        if (pollSeconds < MinUnixSeconds || pollSeconds > MaxUnixSeconds)
        {
            throw new InvalidDataException($"HWiNFO shared memory poll time {pollSeconds} s is not a plausible Unix timestamp (corrupt block or header).");
        }

        var pollTime = DateTimeOffset.FromUnixTimeSeconds(pollSeconds);
        uint sOff = U32(b, 20), sSize = U32(b, 24), sNum = U32(b, 28);
        uint rOff = U32(b, 32), rSize = U32(b, 36), rNum = U32(b, 40);
        if (sSize < SensorMin || rSize < ReadingMin)
        {
            throw new InvalidDataException($"Unsupported HWiNFO shared memory layout (sensor size {sSize}, reading size {rSize}, version {version}.{revision}).");
        }

        if (sNum > MaxSensors || rNum > MaxReadings)
        {
            throw new InvalidDataException($"Implausible HWiNFO sensor/reading counts ({sNum}/{rNum}).");
        }

        var sensorEnd = (long)sOff + ((long)sSize * sNum);
        var readingEnd = (long)rOff + ((long)rSize * rNum);
        if (sensorEnd > b.Length || readingEnd > b.Length)
        {
            throw new InvalidDataException("HWiNFO shared memory offsets point past the end of the block (truncated or unexpected layout).");
        }

        if (sOff < HeaderSize || rOff < HeaderSize)
        {
            throw new InvalidDataException("HWiNFO shared memory tables start inside the 44-byte header (truncated or unexpected layout).");
        }

        if (sNum > 0 && rNum > 0 && sensorEnd > rOff && readingEnd > sOff)
        {
            throw new InvalidDataException("HWiNFO shared memory sensor and reading tables overlap (truncated or unexpected layout).");
        }

        var sensors = new string[sNum];
        for (var i = 0; i < sNum; i++)
        {
            sensors[i] = Str(b, (int)(sOff + (i * sSize) + 136), 128);
        }

        var readings = new List<HwinfoReading>((int)rNum);
        for (var i = 0; i < rNum; i++)
        {
            var o = (int)(rOff + (i * rSize));
            var type = BitConverter.ToInt32(b[o..(o + 4)]);
            var sensorIndex = U32(b, o + 4);
            if (sensorIndex >= sNum)
            {
                continue;
            }

            var value = BitConverter.ToDouble(b[(o + 284)..(o + 292)]);
            readings.Add(new HwinfoReading(
                sensors[sensorIndex],
                Str(b, o + 140, 128),
                type >= 0 && type < Types.Length ? Types[type] : "none",
                Str(b, o + 268, 16),
                double.IsFinite(value) ? value : null)
            {
                ReadingId = U32(b, o + 8),
            });
        }

        return new HwinfoSnapshot(version, revision, pollTime, readings);
    }

    static uint U32(ReadOnlySpan<byte> b, int offset) => BitConverter.ToUInt32(b[offset..(offset + 4)]);

    // A NUL-terminated string in a fixed field. UTF-8 when it is valid UTF-8, else the ANSI text older
    // HWiNFO versions write (a lone 0xB0 is the degree sign there).
    static string Str(ReadOnlySpan<byte> b, int offset, int length)
    {
        var field = b.Slice(offset, length);
        var end = field.IndexOf((byte)0);
        var text = end < 0 ? field : field[..end];
        try
        {
            return Utf8Strict.GetString(text);
        }
        catch (DecoderFallbackException)
        {
            return Ansi.GetString(text);
        }
    }
}

/// <summary>HWiNFO as a reading source: copies of its shared memory from a reader (the mapped block on a
/// PC; a built block in tests), mapped by <see cref="HwinfoMapper"/>. Data HWiNFO stopped updating is
/// reported and not written: a stale value written as current would look like a flat line, not a gap.
/// A copy that cannot be taken safely (HWiNFO mid-write, a corrupt or unreadable mapping) is reported
/// and skipped the same way. A poll time the system clock cannot explain (a clock jump, a corrupt
/// header) fails the same way. A poll that gives data carries the table's own poll time as its
/// observation time; a table that has not advanced since the previous poll (HWiNFO stamps whole
/// seconds, so this is normal when polled faster) comes back with the same observation time, and the
/// collector writes nothing new for it (<see cref="CollectorLoop"/>).</summary>
public sealed class HwinfoReadingSource(Func<byte[]> read, TimeSpan maxAge, Func<DateTimeOffset>? clock = null) : IReadingSource
{
    readonly Func<DateTimeOffset> clock = clock ?? (() => DateTimeOffset.UtcNow);

    public SensorSource Source => SensorSource.Hwinfo;

    public SourcePoll Poll()
    {
        HwinfoSnapshot snapshot;
        try
        {
            snapshot = HwinfoSharedMemory.Parse(read());
        }
        catch (FileNotFoundException)
        {
            return new SourcePoll([], ["HWiNFO shared memory not found: start HWiNFO (sensors) with Settings > Shared Memory Support on."]);
        }
        catch (TimeoutException ex)
        {
            // The reader says which: the mutex held for the whole wait, or (no usable mutex) a table that
            // kept changing while it was copied.
            return new SourcePoll([], [$"HWiNFO is updating its shared-memory table: {ex.Message} This poll is skipped."]);
        }
        catch (InvalidDataException ex)
        {
            return new SourcePoll([], [ex.Message]);
        }
        catch (IOException ex)
        {
            return new SourcePoll([], [$"HWiNFO shared memory cannot be read: {ex.Message}"]);
        }
        catch (UnauthorizedAccessException ex)
        {
            return new SourcePoll([], [$"HWiNFO shared memory is not accessible: {ex.Message}"]);
        }

        var age = clock() - snapshot.PollTime;
        if (age < -maxAge)
        {
            return new SourcePoll([], [$"HWiNFO shared memory was last updated {(-age).TotalSeconds:0} s in the future (the system clock moved backwards, or the header is corrupt)."]);
        }

        if (age > maxAge)
        {
            return new SourcePoll([], [$"HWiNFO shared memory has not been updated for more than {maxAge.TotalSeconds:0} s (HWiNFO hung or paused)."]);
        }

        return new SourcePoll(Distinguish(snapshot.Readings), [], snapshot.PollTime);
    }

    /// <summary>Maps the readings. A sensor can list two different readings under one name (an NVIDIA
    /// GPU's "GPU Core (NVVDD) Output Power" twice with different values; the WireView's fault flags):
    /// they would share a key, and InfluxDB would keep one of them, as 1.x did. The one with the lowest
    /// HWiNFO id keeps the key, continuing its 1.x series; each other gets the tag
    /// <c>hwinfoReading</c> = its id.</summary>
    public static IReadOnlyList<CanonicalReading> Distinguish(IReadOnlyList<HwinfoReading> readings)
    {
        ArgumentNullException.ThrowIfNull(readings);
        var mapped = readings.Select(r => (Row: r, Reading: HwinfoMapper.ToCanonical(r))).ToList();
        var result = new List<CanonicalReading>(mapped.Count);
        foreach (var group in mapped.GroupBy(x => x.Reading.MetricKey, StringComparer.Ordinal))
        {
            var first = true;
            foreach (var (row, reading) in group.OrderBy(x => x.Row.ReadingId ?? uint.MaxValue))
            {
                if (first || row.ReadingId is not { } id)
                {
                    result.Add(reading);
                }
                else
                {
                    var tags = new Dictionary<string, string?>(reading.Tags, StringComparer.Ordinal)
                    {
                        ["hwinfoReading"] = id.ToString("x8", System.Globalization.CultureInfo.InvariantCulture),
                    };
                    result.Add(reading with { Tags = tags });
                }

                first = false;
            }
        }

        return result;
    }
}
