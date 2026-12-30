using System.Diagnostics;
using System.Globalization;

namespace Wtf.Core;

/// <summary>One frame of a program, as Intel PresentMon reports it. Times are in milliseconds; NaN: PresentMon had none
/// ("NA"), or it is not one a frame can have (<see cref="PresentMonCsv.MaxMilliseconds"/>).</summary>
/// <param name="Program">The program's file name ("game.exe"); empty when PresentMon does not know it ("&lt;unknown&gt;").</param>
/// <param name="ProcessId">Its process.</param>
/// <param name="SwapChain">What it draws into: a program can draw into several, each with frames of its own.</param>
/// <param name="BetweenPresents">Since its previous frame was handed to Windows.</param>
/// <param name="BetweenDisplayChanges">Since the screen last changed to a frame of it; NaN for a frame never shown.</param>
/// <param name="FrameTime">Since the program began its previous frame.</param>
/// <param name="CpuBusy">The program working on the frame.</param>
/// <param name="CpuWait">The program waiting to hand it over.</param>
/// <param name="GpuBusy">The GPU working on it.</param>
/// <param name="GpuWait">The GPU idle meanwhile.</param>
/// <param name="AnimationError">How much the time between two frames shown differs from the time between their making; can be negative.</param>
/// <param name="At">When it was handed to Windows, on the PC's performance counter: <see cref="Stopwatch.GetTimestamp"/> as a time.
/// Not when its line was read, which is up to seconds later (<see cref="GameFrameWindow.Delivery"/>).</param>
public readonly record struct PresentedFrame(
    string Program,
    int ProcessId,
    string SwapChain,
    double BetweenPresents,
    double BetweenDisplayChanges,
    double FrameTime,
    double CpuBusy,
    double CpuWait,
    double GpuBusy,
    double GpuWait,
    double AnimationError,
    TimeSpan At);

/// <summary>Reads the CSV Intel's PresentMon 2.x console app writes. Columns are found by name, so their order and any new
/// ones do not matter; both of its sets of names are known (<c>MsBetweenAppStart</c>, and <c>FrameTime</c> of
/// <c>--v2_metrics</c>). Not thread-safe: one reader, one output.</summary>
public sealed class PresentMonCsv
{
    /// <summary>A longer time is a pause (a loading screen, a minimized window), not a frame: left out, as benchmarks do.</summary>
    public const double MaxMilliseconds = 10_000;

    // The column of each value: PresentMon's name for it, then its name in the other set.
    static readonly string[][] Names =
    [
        ["Application"], ["ProcessID"], ["SwapChainAddress"],
        ["MsBetweenPresents", "FrameTime"], ["TimeInQPC", "CPUStartQPC"], ["MsBetweenDisplayChange", "DisplayedTime"], ["MsBetweenAppStart", "FrameTime"],
        ["MsCPUBusy", "CPUBusy"], ["MsCPUWait", "CPUWait"], ["MsGPUBusy", "GPUBusy"], ["MsGPUWait", "GPUWait"], ["MsAnimationError", "AnimationError"],
    ];

    /// <summary>Without these there is nothing to report, or nothing to say when it was.</summary>
    const int Required = 5;

    readonly int columns;
    readonly int[] at;
    readonly Range[] fields;
    readonly Dictionary<string, string>.AlternateLookup<ReadOnlySpan<char>> texts =
        new Dictionary<string, string>(StringComparer.Ordinal).GetAlternateLookup<ReadOnlySpan<char>>();

    PresentMonCsv(int columns, int[] at)
    {
        this.columns = columns;
        this.at = at;
        // One more than a line may have, to notice that it has more.
        fields = new Range[columns + MaxCommasInName + 1];
    }

    /// <summary>A program's name is not quoted, and may have commas.</summary>
    const int MaxCommasInName = 32;

    /// <summary>The reader for an output that starts with this line.</summary>
    /// <exception cref="InvalidDataException">It is not the header of a PresentMon 2.x CSV.</exception>
    public static PresentMonCsv FromHeader(string header)
    {
        ArgumentNullException.ThrowIfNull(header);
        var names = header.TrimStart('\uFEFF').TrimEnd('\r').Split(',').Select(n => n.Trim()).ToList();
        var at = Names.Select(known => known.Select(n => names.FindIndex(c => c.Equals(n, StringComparison.OrdinalIgnoreCase))).FirstOrDefault(i => i >= 0, -1)).ToArray();
        // The program's name is taken from the start of the line (it may have commas), so it must be there.
        if (at[0] != 0 || at.Take(Required).Contains(-1))
        {
            throw new InvalidDataException("its output is not a PresentMon 2.x table: " + (header.Length > 200 ? header[..200] + "..." : header));
        }

        return new PresentMonCsv(names.Count, at);
    }

    /// <summary>The frame of a line; false when the line is not one.</summary>
    public bool TryRead(ReadOnlySpan<char> line, out PresentedFrame frame)
    {
        frame = default;
        line = line.TrimEnd('\r');
        var count = line.Split(fields, ',');
        var extra = count - columns;      // the commas in the program's name
        if (extra < 0 || extra > MaxCommasInName)
        {
            return false;
        }

        var program = line[..fields[extra].End.Value].Trim().Trim('"');
        if (program.IsEmpty || program.Length > 260
            || !int.TryParse(Field(line, 1, extra), NumberStyles.None, CultureInfo.InvariantCulture, out var id)
            || !long.TryParse(Field(line, 4, extra), NumberStyles.None, CultureInfo.InvariantCulture, out var ticks))
        {
            return false;
        }

        if (program[0] == '<')
        {
            program = default;      // no file is named so: "<unknown>"
        }

        frame = new PresentedFrame(Text(program), id, Text(Field(line, 2, extra)),
            Time(line, 3, extra), Time(line, 5, extra), Time(line, 6, extra),
            Part(line, 7, extra), Part(line, 8, extra), Part(line, 9, extra), Part(line, 10, extra), Number(line, 11, extra),
            Stopwatch.GetElapsedTime(0, ticks));
        return true;
    }

    ReadOnlySpan<char> Field(ReadOnlySpan<char> line, int value, int extra) => at[value] < 0 ? default : line[fields[at[value] + extra]].Trim();

    double Number(ReadOnlySpan<char> line, int value, int extra) =>
        double.TryParse(Field(line, value, extra), NumberStyles.Float, CultureInfo.InvariantCulture, out var number) && Math.Abs(number) <= MaxMilliseconds
            ? number : double.NaN;

    /// <summary>A time between two frames: never nothing (0 occurs in PresentMon's output, and would be an endless framerate).</summary>
    double Time(ReadOnlySpan<char> line, int value, int extra) => Number(line, value, extra) is > 0 and var number ? number : double.NaN;

    double Part(ReadOnlySpan<char> line, int value, int extra) => Number(line, value, extra) is >= 0 and var number ? number : double.NaN;

    /// <summary>The same text for every line, instead of a new one for each: a game writes hundreds a second.</summary>
    string Text(ReadOnlySpan<char> text)
    {
        if (texts.TryGetValue(text, out var known))
        {
            return known;
        }

        var made = text.ToString();
        if (texts.Dictionary.Count >= 1024)
        {
            texts.Dictionary.Clear();
        }

        texts.Dictionary[made] = made;
        return made;
    }
}
