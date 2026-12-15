namespace Wtf.Core;

/// <summary>One source per reading per PC (docs/data-model.md). LHM and HWiNFO may both run (HWiNFO
/// stays an option, and AMD Zen 4/5 core VID is trusted only from HWiNFO), but each quantity is
/// written from one of them: dashboards group by the instance tags and ignore <c>source</c>, so two
/// sources of one quantity would be blended into one line. The collector applies this before writing.</summary>
public static class SourceSelection
{
    /// <summary>Keeps, for each <see cref="CanonicalReading.MetricKey"/>, the readings of one source:
    /// the one <paramref name="prefer"/> names for that reading (null: no preference), else
    /// <paramref name="primary"/>, else whichever source reported it. A quantity only one source
    /// reports is kept from that source.</summary>
    public static IReadOnlyList<CanonicalReading> Pick(
        IEnumerable<CanonicalReading> readings,
        SensorSource primary,
        Func<CanonicalReading, SensorSource?>? prefer = null)
    {
        ArgumentNullException.ThrowIfNull(readings);
        var result = new List<CanonicalReading>();
        foreach (var group in readings.GroupBy(r => r.MetricKey, StringComparer.Ordinal))
        {
            var sources = group.Select(r => r.Source).Distinct().ToList();
            if (sources.Count == 1)
            {
                result.AddRange(group);
                continue;
            }

            var wanted = group.Select(r => prefer?.Invoke(r)).FirstOrDefault(s => s is not null && sources.Contains(s.Value))
                ?? (sources.Contains(primary) ? primary : sources[0]);
            result.AddRange(group.Where(r => r.Source == wanted));
        }

        return result;
    }

    /// <summary>The roadmap's VID rule: LHM 0.9.6 decodes AMD Family 1Ah (Zen 5) and Zen 4 core VID with
    /// the older layout and reports about 0.3 V, so when HWiNFO also reports it, HWiNFO's is kept.</summary>
    public static SensorSource? PreferHwinfoForAmdVid(CanonicalReading reading, bool amdZen4OrLater)
    {
        ArgumentNullException.ThrowIfNull(reading);
        return amdZen4OrLater && reading.Reading == "cpu_core_vid" ? SensorSource.Hwinfo : null;
    }
}
