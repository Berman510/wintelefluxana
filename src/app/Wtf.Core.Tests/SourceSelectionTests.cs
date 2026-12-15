using Xunit;

namespace Wtf.Core.Tests;

/// <summary>One source per reading per PC: with LHM and HWiNFO both running on the reference
/// machine, no quantity is written twice.</summary>
public class SourceSelectionTests
{
    static List<CanonicalReading> Both()
    {
        var context = ReferenceData.LhmContext;
        return ReferenceData.Hwinfo.Select(HwinfoMapper.ToCanonical)
            .Concat(ReferenceData.Lhm.Select(r => LhmMapper.ToCanonical(r, context)))
            .ToList();
    }

    [Fact]
    public void Each_quantity_is_kept_from_one_source()
    {
        var kept = SourceSelection.Pick(Both(), SensorSource.Lhm);

        Assert.All(kept.GroupBy(r => r.MetricKey), g => Assert.Single(g.Select(r => r.Source).Distinct()));
        // The 92 quantities both report come from LHM, the primary; the rest from whichever has them.
        var shared = kept.Where(r => r.Source == SensorSource.Lhm).Select(r => r.MetricKey)
            .Intersect(ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r).MetricKey)).Count();
        Assert.Equal(92, shared);
        Assert.Equal(421 + 310 - 92, kept.Select(r => r.MetricKey).Distinct().Count());
    }

    [Fact]
    public void A_per_reading_preference_wins_over_the_primary()
    {
        var kept = SourceSelection.Pick(Both(), SensorSource.Lhm, r => SourceSelection.PreferHwinfoForAmdVid(r, amdZen4OrLater: true));

        var vid = kept.Where(r => r.Reading == "cpu_core_vid").ToList();
        Assert.Equal(8, vid.Count);
        Assert.All(vid, r => Assert.Equal(SensorSource.Hwinfo, r.Source));
        Assert.All(kept.Where(r => r.Reading == "cpu_core_clock"), r => Assert.Equal(SensorSource.Lhm, r.Source));
    }

    [Fact]
    public void Without_the_cpu_flag_lhm_vid_is_kept()
    {
        var kept = SourceSelection.Pick(Both(), SensorSource.Lhm, r => SourceSelection.PreferHwinfoForAmdVid(r, amdZen4OrLater: false));
        Assert.All(kept.Where(r => r.Reading == "cpu_core_vid"), r => Assert.Equal(SensorSource.Lhm, r.Source));
    }

    [Fact]
    public void A_preferred_source_that_did_not_report_falls_back()
    {
        var lhmOnly = Both().Where(r => r.Source == SensorSource.Lhm).ToList();
        var kept = SourceSelection.Pick(lhmOnly, SensorSource.Hwinfo, _ => SensorSource.Hwinfo);
        Assert.Equal(lhmOnly.Count, kept.Count);
    }
}
