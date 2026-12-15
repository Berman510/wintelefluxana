namespace Wtf.Core;

/// <summary>One source per PC (docs/data-model.md): the collector runs the source the PC is set up
/// for, LHM or HWiNFO, not both. This is the guard behind that rule: should two sources ever report
/// one quantity (a misconfiguration), only one is written, because dashboards group by the instance
/// tags and ignore <c>source</c>, so two would be blended into one line without saying so.</summary>
public static class SourceSelection
{
    /// <summary>Keeps, for each <see cref="CanonicalReading.MetricKey"/>, one reading from one source:
    /// <paramref name="primary"/> when it reports the quantity, else whichever source does; the first
    /// reading when the source lists it more than once (HWiNFO can).</summary>
    public static IReadOnlyList<CanonicalReading> Pick(IEnumerable<CanonicalReading> readings, SensorSource primary)
    {
        ArgumentNullException.ThrowIfNull(readings);
        var result = new List<CanonicalReading>();
        foreach (var group in readings.GroupBy(r => r.MetricKey, StringComparer.Ordinal))
        {
            var wanted = group.Any(r => r.Source == primary) ? primary : group.First().Source;
            result.Add(group.First(r => r.Source == wanted));
        }

        return result;
    }
}
