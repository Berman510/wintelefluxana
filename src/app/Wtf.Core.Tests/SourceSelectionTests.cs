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
        var selection = SourceSelection.Pick(Both(), SensorSource.Lhm);
        var kept = selection.Kept;

        Assert.All(kept.GroupBy(r => r.MetricKey), g => Assert.Single(g.Select(r => r.Source).Distinct()));
        // The 92 quantities both report come from LHM, the primary; the rest from whichever has them.
        var shared = kept.Where(r => r.Source == SensorSource.Lhm).Select(r => r.MetricKey)
            .Intersect(ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r).MetricKey)).Count();
        Assert.Equal(92, shared);
        Assert.Equal(421 + 310 - 92, kept.Select(r => r.MetricKey).Distinct().Count());

        // The reference HWiNFO data lists one reading twice under one name: the collision is
        // reported, not dropped silently. Both readings are valueless (the profile records names
        // only), so they agree on the value.
        var collision = Assert.Single(selection.Collisions);
        Assert.Equal(SensorSource.Hwinfo, collision.Source);
        Assert.Equal(2, collision.Readings);
        Assert.False(collision.ValuesDiffer);
    }

    [Fact]
    public void A_reading_listed_twice_by_one_source_is_kept_once()
    {
        var hw = ReferenceData.Hwinfo.Select(r => HwinfoMapper.ToCanonical(r with { Value = 1 })).ToList();
        Assert.Equal(422, hw.Count);
        var selection = SourceSelection.Pick(hw, SensorSource.Hwinfo);
        Assert.Equal(421, selection.Kept.Count);
        var collision = Assert.Single(selection.Collisions);
        Assert.Equal(SensorSource.Hwinfo, collision.Source);
        Assert.Equal(2, collision.Readings);
        Assert.False(collision.ValuesDiffer);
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
        var kept = SourceSelection.Pick(lhmOnly, SensorSource.Hwinfo).Kept;
        Assert.Equal(lhmOnly.Count, kept.Count);
    }

    [Fact]
    public void An_unavailable_primary_reading_does_not_mask_a_valid_secondary()
    {
        static CanonicalReading Reading(SensorSource source, double? value) =>
            new(ComponentKind.Gpu, "dGPU [#0]: NVIDIA GeForce RTX 5090", "gpu_power", CanonicalUnit.Watt,
                source, value, "", "", new Dictionary<string, string?>(StringComparer.Ordinal) { ["gpuIndex"] = "0" });

        // LHM is the primary but its reading is unavailable: the valid HWiNFO value is written,
        // not a gap.
        var selection = SourceSelection.Pick([Reading(SensorSource.Lhm, null), Reading(SensorSource.Hwinfo, 300)], SensorSource.Lhm);
        var kept = Assert.Single(selection.Kept);
        Assert.Equal(SensorSource.Hwinfo, kept.Source);
        Assert.Equal(300d, kept.Value);
        Assert.Empty(selection.Collisions);

        // A primary that reports a valid value still wins over the other source.
        var primaryValid = SourceSelection.Pick([Reading(SensorSource.Lhm, 290), Reading(SensorSource.Hwinfo, 300)], SensorSource.Lhm);
        Assert.Equal(SensorSource.Lhm, Assert.Single(primaryValid.Kept).Source);
    }

    [Fact]
    public void A_source_listing_one_identity_twice_reports_a_collision_and_keeps_the_first()
    {
        static CanonicalReading Reading(double? value) =>
            new(ComponentKind.Gpu, "dGPU [#0]: NVIDIA GeForce RTX 5090", "gpu_power", CanonicalUnit.Watt,
                SensorSource.Lhm, value, "", "", new Dictionary<string, string?>(StringComparer.Ordinal));

        var selection = SourceSelection.Pick([Reading(10), Reading(20)], SensorSource.Lhm);
        Assert.Equal(10d, Assert.Single(selection.Kept).Value);
        var collision = Assert.Single(selection.Collisions);
        Assert.Equal(SensorSource.Lhm, collision.Source);
        Assert.Equal(2, collision.Readings);
        Assert.True(collision.ValuesDiffer);

        // Two unavailable readings under one identity are still a collision, and the first is kept.
        var unavailable = SourceSelection.Pick([Reading(null), Reading(null)], SensorSource.Lhm);
        Assert.Null(Assert.Single(unavailable.Kept).Value);
        Assert.Single(unavailable.Collisions);
    }

    [Fact]
    public void The_selection_does_not_depend_on_the_order_readings_come_in()
    {
        static CanonicalReading Reading(string sourceName, SensorSource source, double? value) =>
            new(ComponentKind.Gpu, "GPU", "gpu_power", CanonicalUnit.Watt, source, value, sourceName, sourceName,
                new Dictionary<string, string?>(StringComparer.Ordinal));

        var all = ReferenceData.Hwinfo.Take(60).Select(HwinfoMapper.ToCanonical)
            .Concat([Reading("b", SensorSource.Lhm, 20), Reading("a", SensorSource.Lhm, 10), Reading("c", SensorSource.Hwinfo, 30), Reading("d", SensorSource.Hwinfo, double.NaN)])
            .ToList();
        var expected = SourceSelection.Pick(all, SensorSource.Hwinfo);
        var random = new Random(7);
        for (var i = 0; i < 20; i++)
        {
            var shuffled = all.OrderBy(_ => random.Next()).ToList();
            var got = SourceSelection.Pick(shuffled, SensorSource.Hwinfo);
            Assert.Equal(expected.Kept, got.Kept);
            Assert.Equal(expected.Collisions, got.Collisions);
        }

        Assert.Equal(30d, expected.Kept.Single(r => r.Sensor == "GPU").Value);          // the primary's valid reading
        Assert.Equal(10d, SourceSelection.Pick(all, SensorSource.Lhm).Kept.Single(r => r.Sensor == "GPU").Value);   // "a" before "b"
    }
}
