namespace Wtf.Core;

/// <summary>The per-game readings of the collector's own frame capture (source LibreHardwareMonitor): the same 23 as HWiNFO's
/// <c>PresentMon [game.exe]</c> sensor, under the same names, with the definitions measured from it (docs/data-model.md,
/// Game readings).</summary>
public static class GameStatistics
{
    enum Column { Presents, Displays, Frame, DisplayedFrame, CpuBusy, CpuWait, GpuBusy, GpuWait, AnimationError }

    // A reading's name in HWiNFO (HwinfoMapper makes the 2.0 name of it, so both sources' names are the same), its unit, and how it is worked out.
    static readonly (string Name, string Unit, Column Of, Func<double[], double> Calculate)[] Definitions =
    [
        .. Framerates("Framerate Presented", Column.Presents),
        .. Framerates("Framerate Displayed", Column.Displays),
        ("Frame Time Presented (avg)", "ms", Column.Frame, Mean),
        ("Frame Time Presented (99%)", "ms", Column.Frame, t => Percentile(t, 0.99)),
        ("Frame Time Presented (1%)", "ms", Column.Frame, t => Percentile(t, 0.01)),
        ("Frame Time Presented (0.1%)", "ms", Column.Frame, t => Percentile(t, 0.001)),
        ("Frame Time Displayed (1% high)", "ms", Column.DisplayedFrame, t => MeanOfLongest(t, 0.01)),
        ("Frame Time Displayed (0.1% high)", "ms", Column.DisplayedFrame, t => MeanOfLongest(t, 0.001)),
        ("CPU Busy (avg)", "ms", Column.CpuBusy, Mean),
        ("CPU Wait (avg)", "ms", Column.CpuWait, Mean),
        ("GPU Busy (avg)", "ms", Column.GpuBusy, Mean),
        ("GPU Wait (avg)", "ms", Column.GpuWait, Mean),
        ("Animation Error (avg)", "ms", Column.AnimationError, Mean),
    ];

    static (string, string, Column, Func<double[], double>)[] Framerates(string name, Column of) =>
    [
        ($"{name} (avg)", "FPS", of, t => 1000 / Mean(t)),
        ($"{name} (99%)", "FPS", of, t => 1000 / Percentile(t, 0.01)),
        ($"{name} (1%)", "FPS", of, t => 1000 / Percentile(t, 0.99)),
        ($"{name} (0.1%)", "FPS", of, t => 1000 / Percentile(t, 0.999)),
        ($"{name} (1% low)", "FPS", of, t => 1000 / MeanOfLongest(t, 0.01)),
        ($"{name} (0.1% low)", "FPS", of, t => 1000 / MeanOfLongest(t, 0.001)),
    ];

    /// <summary>Every reading a game gets, without a value, for a game of this name.</summary>
    public static IReadOnlyList<CanonicalReading> Kinds(string program = "game.exe") => Readings(program, []);

    /// <summary>One game's readings from its frames. A reading without any frame to go by has no value.</summary>
    public static IReadOnlyList<CanonicalReading> Readings(string program, IReadOnlyList<PresentedFrame> frames)
    {
        ArgumentNullException.ThrowIfNull(program);
        ArgumentNullException.ThrowIfNull(frames);
        var columns = Enum.GetValues<Column>().ToDictionary(c => c, c => Values(frames, c));
        return Definitions.Select(d =>
        {
            var values = columns[d.Of];
            double? value = values.Length == 0 ? null : d.Calculate(values);
            return HwinfoMapper.ToCanonical(new HwinfoReading($"PresentMon [{program}]", d.Name, "other", d.Unit, value)) with { Source = SensorSource.Lhm };
        }).ToList();
    }

    /// <summary>The column's values, shortest first.</summary>
    static double[] Values(IReadOnlyList<PresentedFrame> frames, Column column)
    {
        var values = frames.Select(f => column switch
        {
            Column.Presents => f.BetweenPresents,
            Column.Displays => f.BetweenDisplayChanges,
            Column.Frame => f.FrameTime,
            Column.DisplayedFrame => double.IsNaN(f.BetweenDisplayChanges) ? double.NaN : f.FrameTime,
            Column.CpuBusy => f.CpuBusy,
            Column.CpuWait => f.CpuWait,
            Column.GpuBusy => f.GpuBusy,
            Column.GpuWait => f.GpuWait,
            _ => Math.Abs(f.AnimationError),
        }).Where(double.IsFinite).ToArray();
        Array.Sort(values);
        return values;
    }

    static double Mean(double[] sorted) => sorted.Sum() / sorted.Length;

    /// <summary>The value below which this share of the frames is; between two frames, in proportion.</summary>
    internal static double Percentile(double[] sorted, double share)
    {
        var rank = share * (sorted.Length - 1);
        var below = (int)rank;
        return below + 1 < sorted.Length ? sorted[below] + ((rank - below) * (sorted[below + 1] - sorted[below])) : sorted[below];
    }

    /// <summary>The mean of the longest 1% (or 0.1%) of the times, at least one.</summary>
    internal static double MeanOfLongest(double[] sorted, double share)
    {
        // Less a hair: 0.01 * 300 is a little more than 3, and would count a fourth frame.
        var count = Math.Clamp((int)Math.Ceiling((share * sorted.Length) - 1e-9), 1, sorted.Length);
        return sorted[^count..].Sum() / count;
    }
}
