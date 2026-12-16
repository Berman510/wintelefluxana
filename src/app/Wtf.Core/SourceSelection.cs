namespace Wtf.Core;

/// <summary>One source per PC (docs/data-model.md): the collector runs the source the PC is set up
/// for, LHM or HWiNFO, not both. This is the guard behind that rule: should two sources ever report
/// one quantity (a misconfiguration), only one is written, because dashboards group by the instance
/// tags and ignore <c>source</c>, so two would be blended into one line without saying so.</summary>
public static class SourceSelection
{
    /// <summary>What <see cref="Pick"/> kept, and the identities one source listed more than once.</summary>
    /// <param name="Kept">One reading per identity, the one to write.</param>
    /// <param name="Collisions">The identities a single source listed more than once: the source
    /// cannot tell those sensors apart, only one of them is written, and the caller reports the rest
    /// rather than dropping them in silence.</param>
    public sealed record Selection(IReadOnlyList<CanonicalReading> Kept, IReadOnlyList<Collision> Collisions);

    /// <summary>One identity a single source listed more than once.</summary>
    /// <param name="MetricKey">The shared identity.</param>
    /// <param name="Source">The source that listed it more than once.</param>
    /// <param name="Readings">How many readings it listed under it.</param>
    /// <param name="ValuesDiffer">Whether those readings disagree on the value. When they do not, the
    /// duplicate is one value on two sensors; when they do, a measurement is lost and the sensors
    /// need distinct identities.</param>
    public sealed record Collision(string MetricKey, SensorSource Source, int Readings, bool ValuesDiffer);

    /// <summary>Keeps, for each <see cref="CanonicalReading.MetricKey"/>, one reading: the primary
    /// source's when it reports the quantity with a value that can be written, else whichever source
    /// does, else the first. A reading whose value is not a finite number (unavailable, or a value
    /// the line protocol cannot store) does not mask a valid one from another source. When one source
    /// lists an identity more than once, the others are reported as collisions, never dropped
    /// silently. The result does not depend on the order the readings come in: the kept readings are
    /// ordered by key, and among one source's duplicates the one kept is the first by its source
    /// names, then its value.</summary>
    public static Selection Pick(IEnumerable<CanonicalReading> readings, SensorSource primary)
    {
        ArgumentNullException.ThrowIfNull(readings);
        var kept = new List<CanonicalReading>();
        var collisions = new List<Collision>();
        foreach (var group in readings.GroupBy(r => r.MetricKey, StringComparer.Ordinal).OrderBy(g => g.Key, StringComparer.Ordinal))
        {
            // A reading that cannot be written (no value, or not a finite number) must not mask a
            // valid one: prefer the writable readings, the primary source among them.
            var ordered = group.OrderBy(r => r.SourceSensorName, StringComparer.Ordinal)
                .ThenBy(r => r.SourceReadingName, StringComparer.Ordinal)
                .ThenBy(r => r.Value ?? double.NaN)
                .ToList();
            var pool = ordered.Where(Writeable).ToList();
            if (pool.Count == 0)
            {
                pool = ordered;
            }

            var wanted = pool.Any(r => r.Source == primary) ? primary : pool.Min(r => r.Source);
            kept.Add(pool.First(r => r.Source == wanted));

            // One source listing one identity more than once: the identity cannot tell its sensors
            // apart. Report it; only the first reading of each source is written.
            foreach (var listed in ordered.GroupBy(r => r.Source).Where(g => g.Count() > 1).OrderBy(g => g.Key))
            {
                collisions.Add(new Collision(group.Key, listed.Key, listed.Count(),
                    listed.Select(r => r.Value).Distinct().Count() > 1));
            }
        }

        return new Selection(kept, collisions);
    }

    static bool Writeable(CanonicalReading reading) => reading.Value is double value && double.IsFinite(value);
}