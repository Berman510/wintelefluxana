using Xunit;

namespace Wtf.Core.Tests;

/// <summary>Physical identity of GPUs and drives on machines unlike the reference one: dual and
/// identical GPUs, Intel Arc, integrated next to discrete, identical drives (synthesized from LHM's
/// naming; no real machine's serials or names beyond public model names).</summary>
public class HardwareIdentityTests
{
    static SensorReading Gpu(string name, string type, string id, double value = 50) =>
        new(name, type, id + "/temperature/0", "Temperature", "GPU Core", value);

    static SensorReading Drive(string name, string instance, double value = 40) =>
        new(name, "Storage", "/nvme/" + instance + "/temperature/0", "Temperature", "Composite Temperature", value);

    static List<CanonicalReading> Map(IReadOnlyList<SensorReading> readings, LhmContext? previous = null)
    {
        var context = LhmContext.FromReadings(readings, previous);
        return readings.Select(r => LhmMapper.ToCanonical(r, context)).ToList();
    }

    [Theory]
    [InlineData("Intel(R) Arc(TM) A770 Graphics", "discrete")]
    [InlineData("Intel(R) Arc(TM) A380 Graphics", "discrete")]
    [InlineData("Intel(R) Arc(TM) B580 Graphics", "discrete")]
    [InlineData("Intel(R) Arc(TM) Pro B60 Graphics", "discrete")]
    [InlineData("Intel(R) Arc(TM) Graphics", "integrated")]          // Meteor Lake
    [InlineData("Intel(R) Arc(TM) 140V GPU (16GB)", "integrated")]   // Lunar Lake
    [InlineData("Intel(R) Arc(TM) 130T GPU", "integrated")]          // Arrow Lake H
    [InlineData("Intel(R) UHD Graphics 770", "integrated")]
    [InlineData("Intel(R) Iris(R) Xe Graphics", "integrated")]
    public void Intel_discrete_and_integrated_gpus_are_told_apart(string name, string kind)
    {
        var r = Assert.Single(Map([Gpu(name, "GpuIntel", "/gpu-intel/0")]));
        Assert.Equal(kind, r.Tags["gpuKind"]);
    }

    [Fact]
    public void Discrete_gpus_come_before_integrated_ones_whatever_the_vendor()
    {
        var mapped = Map([
            Gpu("AMD Radeon(TM) Graphics", "GpuAmd", "/gpu-amd/0"),
            Gpu("NVIDIA GeForce RTX 5090", "GpuNvidia", "/gpu-nvidia/0"),
            Gpu("Intel(R) Arc(TM) B580 Graphics", "GpuIntel", "/gpu-intel/0"),
        ]);
        string Index(string name) => mapped.Single(r => r.SourceSensorName == name).Tags["gpuIndex"]!;
        Assert.Equal("0", Index("Intel(R) Arc(TM) B580 Graphics"));       // discrete
        Assert.Equal("1", Index("NVIDIA GeForce RTX 5090"));              // discrete
        Assert.Equal("2", Index("AMD Radeon(TM) Graphics"));              // integrated
        Assert.Equal(3, mapped.Select(r => r.MetricKey).Distinct().Count());
    }

    [Fact]
    public void A_gpu_that_stops_reporting_does_not_move_the_others()
    {
        var both = new[] { Gpu("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/0"), Gpu("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/1") };
        var first = LhmContext.FromReadings(both, null);

        // Card 0's driver resets: only card 1 reports. It keeps index 1; a fresh assignment would give it 0
        // and write its values into card 0's series.
        var second = LhmContext.FromReadings([both[1]], first);
        Assert.Equal(1, second.GpuIndex("NVIDIA GeForce RTX 4090", both[1].SensorId));
        Assert.Equal(0, LhmContext.FromReadings([both[1]]).GpuIndex("NVIDIA GeForce RTX 4090", both[1].SensorId));   // what it was

        // Card 0 returns and gets its own index back; a new card gets the next free one.
        var third = LhmContext.FromReadings([.. both, Gpu("AMD Radeon RX 9070 XT", "GpuAmd", "/gpu-amd/0")], second);
        Assert.Equal(0, third.GpuIndex("NVIDIA GeForce RTX 4090", both[0].SensorId));
        Assert.Equal(1, third.GpuIndex("NVIDIA GeForce RTX 4090", both[1].SensorId));
        Assert.Equal(2, third.GpuIndex("AMD Radeon RX 9070 XT", "/gpu-amd/0/temperature/0"));
    }

    [Fact]
    public void The_source_keeps_gpu_indices_across_polls()
    {
        var current = new List<SensorReading> { Gpu("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/0", 40), Gpu("NVIDIA GeForce RTX 4090", "GpuNvidia", "/gpu-nvidia/1", 60) };
        var source = new LhmReadingSource(() => (current, []));
        source.Poll();
        current.RemoveAt(0);
        var r = Assert.Single(source.Poll().Readings);
        Assert.Equal("1", r.Tags["gpuIndex"]);
        Assert.Equal(60, r.Value);
    }

    [Fact]
    public void Two_drives_of_the_same_model_keep_both_series()
    {
        var mapped = Map([Drive("Samsung SSD 990 PRO 4TB", "0", 40), Drive("Samsung SSD 990 PRO 4TB", "1", 45), Drive("WD_BLACK SN850X 2000GB", "2", 50)]);
        var ids = mapped.Select(r => r.Tags["driveId"]).ToList();
        Assert.Equal(3, ids.Distinct().Count());
        Assert.EndsWith("#0", ids[0], StringComparison.Ordinal);
        Assert.EndsWith("#1", ids[1], StringComparison.Ordinal);
        Assert.DoesNotContain("#", ids[2], StringComparison.Ordinal);          // a model only one drive has keeps its plain id
        var selection = SourceSelection.Pick(mapped, SensorSource.Lhm);
        Assert.Empty(selection.Collisions);
        Assert.Equal(3, selection.Kept.Count);
    }

    [Fact]
    public void The_reference_machine_keeps_its_ids()
    {
        // One drive, one discrete and one integrated GPU: nothing on the reference machine changes.
        var context = ReferenceData.LhmContext;
        var drive = ReferenceData.Lhm.Where(r => r.HardwareType == "Storage").Select(r => LhmMapper.ToCanonical(r, context)).Select(r => r.Tags["driveId"]).Distinct();
        Assert.Equal([HwinfoMapperName("Samsung SSD 980 PRO 2TB")], drive);
    }

    static string HwinfoMapperName(string name) => LhmContext.FromReadings([]).DriveId(name, "/nvme/0");
}
