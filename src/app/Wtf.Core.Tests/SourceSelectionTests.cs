using Xunit;

namespace Wtf.Core.Tests;

/// <summary>One source per PC, and the guard behind it: should LHM and HWiNFO both report on the
/// reference machine, no quantity is written twice.</summary>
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
    public void A_reading_listed_twice_by_one_source_is_kept_once()
    {
        var hw = ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r with { Value = 1 })).ToList();
        Assert.Equal(422, hw.Count);
        Assert.Equal(421, SourceSelection.Pick(hw, SensorSource.Hwinfo).Count);
    }

    [Fact]
    public void Lhm_vid_is_left_out_on_cpus_it_misreads()
    {
        var trusted = new LhmReadingSource(() => (ReferenceData.Lhm, [])).Poll().Readings;
        var untrusted = new LhmReadingSource(() => (ReferenceData.Lhm, []), untrustedCoreVid: true).Poll().Readings;

        Assert.Equal(8, trusted.Count(r => r.Reading == "cpu_core_vid"));
        Assert.DoesNotContain(untrusted, r => r.Reading == "cpu_core_vid");
        Assert.Equal(trusted.Count - 8, untrusted.Count);
    }

    [Theory]
    [InlineData("AuthenticAMD", 0x1A, 0x44, true)]    // Zen 5 (Granite Ridge)
    [InlineData("AuthenticAMD", 0x19, 0x61, true)]    // Zen 4 (Raphael)
    [InlineData("AuthenticAMD", 0x19, 0x75, true)]    // Zen 4 (Phoenix / Hawk Point)
    [InlineData("AuthenticAMD", 0x19, 0x11, true)]    // Zen 4 (Genoa)
    [InlineData("AuthenticAMD", 0x19, 0x21, false)]   // Zen 3 (Vermeer)
    [InlineData("AuthenticAMD", 0x19, 0x50, false)]   // Zen 3 (Cezanne)
    [InlineData("AuthenticAMD", 0x17, 0x71, false)]   // Zen 2
    [InlineData("GenuineIntel", 0x06, 0xB7, false)]
    public void The_cpus_whose_lhm_vid_is_untrusted(string vendor, int family, int model, bool untrusted)
    {
        Assert.Equal(untrusted, LhmReadingSource.IsUntrustedVidCpu(vendor, family, model));
    }

    [Fact]
    public void A_primary_source_that_did_not_report_falls_back()
    {
        var lhmOnly = Both().Where(r => r.Source == SensorSource.Lhm).ToList();
        var kept = SourceSelection.Pick(lhmOnly, SensorSource.Hwinfo);
        Assert.Equal(lhmOnly.Count, kept.Count);
    }
}
