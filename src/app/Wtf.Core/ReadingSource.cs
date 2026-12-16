namespace Wtf.Core;

/// <summary>What one poll of a hardware source gave: its readings in the 2.0 schema, the errors it met
/// (one hardware item failing does not stop the others), and when the data was observed. ObservedAt is
/// null when the source reads live hardware (observed at gather time) or the poll failed.</summary>
public sealed record SourcePoll(IReadOnlyList<CanonicalReading> Readings, IReadOnlyList<string> Errors, DateTimeOffset? ObservedAt = null);

/// <summary>A hardware source the collector polls (LHM, HWiNFO). Each poll returns every reading the
/// source has now, already mapped to the 2.0 schema.</summary>
public interface IReadingSource
{
    SensorSource Source { get; }

    SourcePoll Poll();
}

/// <summary>LHM as a reading source: raw <see cref="SensorReading"/>s from a reader (the LHM library on
/// a PC; a fixture in tests), mapped by <see cref="LhmMapper"/> with GPU numbering across vendors.
/// <paramref name="untrustedCoreVid"/>: the CPU is AMD Zen 4 or later, whose core VID LHM 0.9.6 decodes
/// with the older layout (about 0.3 V instead of 1.3 V; docs/sensor-mapping.md, Core VID), so
/// <c>cpu_core_vid</c> is left out rather than written wrong.</summary>
public sealed class LhmReadingSource(
    Func<(IReadOnlyList<SensorReading> Readings, IReadOnlyList<string> Errors)> read,
    bool untrustedCoreVid = false) : IReadingSource
{
    /// <summary>The GPU indices assigned so far: kept for the whole run (<see cref="LhmContext"/>).</summary>
    LhmContext? context;

    public SensorSource Source => SensorSource.Lhm;

    public SourcePoll Poll()
    {
        var (raw, errors) = read();
        context = LhmContext.FromReadings(raw, context);
        var mapped = raw.Select(r => LhmMapper.ToCanonical(r, context));
        if (untrustedCoreVid)
        {
            mapped = mapped.Where(r => r.Reading != "cpu_core_vid");
        }

        return new SourcePoll(mapped.ToList(), errors);
    }

    /// <summary>True for the CPUs whose core VID LHM 0.9.6 misreads: AMD family 19h model 60h and later
    /// (Zen 4) and family 1Ah (Zen 5).</summary>
    public static bool IsUntrustedVidCpu(string vendor, int family, int model) =>
        string.Equals(vendor, "AuthenticAMD", StringComparison.Ordinal)
        && (family > 0x19 || (family == 0x19 && model >= 0x60) || (family == 0x19 && model is >= 0x10 and < 0x20));
}
