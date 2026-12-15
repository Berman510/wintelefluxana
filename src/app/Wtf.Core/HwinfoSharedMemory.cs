using System.Text;

namespace Wtf.Core;

/// <summary>One copy of HWiNFO's shared-memory sensor table: its header and every reading.</summary>
public sealed record HwinfoSnapshot(uint Version, uint Revision, DateTimeOffset PollTime, IReadOnlyList<HwinfoReading> Readings);

/// <summary>HWiNFO's shared-memory sensor table (<c>Global\HWiNFO_SENS_SM2</c>, enabled in HWiNFO under
/// Settings &gt; "Shared Memory Support"), the same layout the 1.x reader (src/scripts/HWiNFO.psm1) and the
/// 1.x Telegraf plugin read. Header: signature 'HWiS', version, revision, poll time (Unix seconds), then
/// the offset, element size and count of the sensor table and of the reading table. Every offset and
/// count is checked against the block before use, so an unexpected or truncated layout fails with a
/// clear error instead of reading garbage. Names are the ones the user sees (renamed labels), which is
/// what 1.x stored.</summary>
public static class HwinfoSharedMemory
{
    public const string MapName = "Global\\HWiNFO_SENS_SM2";
    public const string MutexName = "Global\\HWiNFO_SM2_MUTEX";

    const uint Signature = 0x53695748;      // "HWiS"
    const uint DeadSignature = 0x44414544;  // "DEAD": HWiNFO closed, or the free version's 12-hour limit
    const int HeaderSize = 44, SensorMin = 264, ReadingMin = 316, MaxSensors = 4096, MaxReadings = 65536;
    static readonly string[] Types = ["none", "temp", "volt", "fan", "current", "power", "clock", "usage", "other"];
    static readonly Encoding Utf8Strict = new UTF8Encoding(false, throwOnInvalidBytes: true);
    static readonly Encoding Ansi = Encoding.Latin1;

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
        var pollTime = DateTimeOffset.FromUnixTimeSeconds(BitConverter.ToInt64(b[12..20]));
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

        if ((long)sOff + ((long)sSize * sNum) > b.Length || (long)rOff + ((long)rSize * rNum) > b.Length)
        {
            throw new InvalidDataException("HWiNFO shared memory offsets point past the end of the block (truncated or unexpected layout).");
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
/// reported and not written: a stale value written as current would look like a flat line, not a gap.</summary>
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
        catch (InvalidDataException ex)
        {
            return new SourcePoll([], [ex.Message]);
        }

        var age = clock() - snapshot.PollTime;
        if (age > maxAge)
        {
            return new SourcePoll([], [$"HWiNFO shared memory has not been updated for more than {maxAge.TotalSeconds:0} s (HWiNFO hung or paused)."]);
        }

        return new SourcePoll(Distinguish(snapshot.Readings), []);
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
