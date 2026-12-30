using System.Diagnostics;
using System.Globalization;
using System.Text;

namespace Wtf.Core;

/// <summary>A running frame capture: PresentMon on a PC, something else in tests.</summary>
public interface ICaptureProcess : IDisposable
{
    /// <summary>Its CSV. Ends when the process ends.</summary>
    Stream Output { get; }

    /// <summary>What it says is wrong.</summary>
    Stream Messages { get; }

    /// <summary>Ends it. From any thread, and more than once.</summary>
    void Stop();

    /// <summary>Its exit code; null when it has not ended within this time.</summary>
    int? WaitForExit(TimeSpan wait);
}

/// <summary>The PC's games: their readings from the frames of a capture that this class keeps running. It has a thread of
/// its own, so whatever the capture does (missing, failing, ending, hanging, writing without end), a gather of the sensors
/// neither waits for it nor fails with it: it is told in one message, and tried again after <see cref="FirstRetry"/>,
/// doubling to <see cref="MaxRetry"/>. What it writes is read in fixed amounts of memory.</summary>
/// <param name="start">Starts a capture; throws when it cannot.</param>
/// <param name="now">Instead of the performance counter, which is never set back, goes on while the PC sleeps, and is the clock of the
/// frames' own times (tests).</param>
/// <param name="firstRetry">Instead of <see cref="FirstRetry"/> (tests).</param>
/// <param name="pause">Instead of waiting before the next try; true ends the captures (tests).</param>
public sealed class GameCapture(Func<ICaptureProcess> start, Func<TimeSpan>? now = null, TimeSpan? firstRetry = null, Func<TimeSpan, bool>? pause = null) : IDisposable
{
    public static readonly TimeSpan FirstRetry = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan MaxRetry = TimeSpan.FromMinutes(10);

    /// <summary>A capture that ran this long worked: when it ends, the next one is tried after <see cref="FirstRetry"/> again.</summary>
    public static readonly TimeSpan Stable = TimeSpan.FromMinutes(5);

    /// <summary>A longer line is not a frame (they have about 300 characters).</summary>
    public const int MaxLineLength = 16 * 1024;

    /// <summary>This many lines in a row that are no frames: this is not PresentMon's output.</summary>
    public const int MaxBadLines = 1000;

    /// <summary>Reading waits when there are more: then the capture has to wait or drop frames, not this process.</summary>
    public const int MaxLinesPerSecond = 20_000;

    const int MaxMessageLength = 500;

    readonly Func<TimeSpan> now = now ?? (() => Stopwatch.GetElapsedTime(0));
    readonly TimeSpan firstRetry = firstRetry ?? FirstRetry;
    readonly ManualResetEventSlim stopping = new();
    readonly Lock gate = new();
    GameFrameWindow? window;
    Thread? thread;
    ICaptureProcess? current;
    string? problem;
    string? ended;      // a problem no poll has said yet
    TimeSpan retryAt;
    bool flooded;

    /// <summary>The games' readings since the last poll, and what is wrong with the capture, if anything. The first poll starts it.
    /// A capture that ended leaves the frames it gave until then, each in the poll for its own time, and no reading after them. Frames
    /// that are in no reading are said.</summary>
    public (IReadOnlyList<CanonicalReading> Readings, string? Problem) Poll()
    {
        var time = now();
        lock (gate)
        {
            if (stopping.IsSet)
            {
                return ([], null);
            }

            window ??= new GameFrameWindow(time);
            if (thread is null)
            {
                thread = new Thread(Run) { IsBackground = true, Name = "game frames" };
                thread.Start();
            }
        }

        var readings = window.Take(time).SelectMany(g => GameStatistics.Readings(g.Program, g.Frames)).ToList();
        var (late, lost) = window.TakeUncounted();
        var said = new List<string>();
        lock (gate)
        {
            if (problem is not null)
            {
                said.Add(string.Create(CultureInfo.InvariantCulture, $"{problem} (trying again in {Math.Max(0, (retryAt - time).TotalSeconds):0} s)"));
            }
            else if (ended is not null)
            {
                said.Add($"{ended} (it runs again; the time between has no frames)");
            }

            if (flooded)
            {
                said.Add($"more than {MaxLinesPerSecond} frames a second; not all of them are counted");
            }

            ended = null;
            flooded = false;
        }

        if (late > 0)
        {
            said.Add(string.Create(CultureInfo.InvariantCulture, $"frames not counted: {late} (they came more than {GameFrameWindow.Delivery.TotalSeconds:0} s late, or with a time that cannot be)"));
        }

        if (lost > 0)
        {
            said.Add($"frames not counted: {lost} (more than {GameFrameWindow.MaxFrames} between two gathers)");
        }

        return (readings, said.Count == 0 ? null : "game readings: " + string.Join("; ", said));
    }

    public void Dispose()
    {
        ICaptureProcess? running;
        Thread? worker;
        lock (gate)
        {
            if (stopping.IsSet)
            {
                return;
            }

            stopping.Set();
            running = current;
            worker = thread;
        }

        StopQuietly(running);
        // It ends when the capture's output does. Should it not, it is a background thread, and the capture ends with this process.
        worker?.Join(TimeSpan.FromSeconds(5));
    }

    void Run()
    {
        var delay = firstRetry;
        while (!stopping.IsSet)
        {
            var started = now();
            string why;
            try
            {
                using var process = start();
                try
                {
                    lock (gate)
                    {
                        current = process;
                        problem = null;
                        if (stopping.IsSet)
                        {
                            return;      // Dispose came between: the process ends with the using
                        }
                    }

                    why = Follow(process);
                }
                finally
                {
                    lock (gate)
                    {
                        current = null;
                    }
                }
            }
            catch (Exception ex)      // of any kind: on a thread of its own it would end the collector
            {
                why = "PresentMon could not be used: " + Text(ex.Message);
            }

            delay = now() - started >= Stable ? firstRetry : delay;
            lock (gate)
            {
                problem = ended = why;
                retryAt = now() + delay;
            }

            if (pause?.Invoke(delay) ?? stopping.Wait(delay))
            {
                return;
            }

            delay = TimeSpan.FromTicks(Math.Min(delay.Ticks * 2, MaxRetry.Ticks));
        }
    }

    /// <summary>Reads the capture until it ends, and says how it did.</summary>
    string Follow(ICaptureProcess process)
    {
        var said = "";
        var messages = new Thread(() => said = Last(process.Messages)) { IsBackground = true, Name = "game frames, messages" };
        messages.Start();
        string? unusable = null;
        try
        {
            Read(process.Output);
        }
        catch (Exception ex) when (ex is InvalidDataException or IOException or ObjectDisposedException)
        {
            unusable = ex.Message;
        }

        if (unusable is not null)
        {
            StopQuietly(process);
        }

        var code = process.WaitForExit(TimeSpan.FromSeconds(5));
        StopQuietly(process);
        messages.Join(TimeSpan.FromSeconds(2));
        var end = unusable is not null ? "PresentMon could not be used: " + unusable
            : code is null ? "PresentMon closed its output"
            : $"PresentMon ended (exit code {code})";
        return said.Length == 0 ? end : $"{end}: {said}";
    }

    void Read(Stream output)
    {
        using var reader = new StreamReader(output, Encoding.UTF8, true, 4096, leaveOpen: true);
        var buffer = new char[MaxLineLength];
        var used = 0;
        var skipping = false;       // the rest of a line that is too long
        PresentMonCsv? csv = null;
        var games = new Dictionary<string, bool>(StringComparer.Ordinal);
        var bad = 0;
        var second = now();
        var lines = 0;
        int read;
        while ((read = reader.Read(buffer, used, buffer.Length - used)) > 0)
        {
            used += read;
            var from = 0;
            var time = now();
            while (buffer.AsSpan(from, used - from).IndexOf('\n') is >= 0 and var length)
            {
                var line = buffer.AsSpan(from, length);
                from += length + 1;
                lines++;
                if (skipping)
                {
                    skipping = false;
                }
                else if (csv is null)
                {
                    if (!line.IsWhiteSpace())
                    {
                        csv = PresentMonCsv.FromHeader(line.ToString());
                    }
                }
                else if (!csv.TryRead(line, out var frame))
                {
                    if (++bad >= MaxBadLines)
                    {
                        throw new InvalidDataException("its output has lines that are no frames: " + Text(line.ToString()));
                    }
                }
                else
                {
                    bad = 0;
                    if (!games.TryGetValue(frame.Program, out var game))
                    {
                        if (games.Count >= 1024)
                        {
                            games.Clear();
                        }

                        games[frame.Program] = game = GamePrograms.MayBeGame(GamePrograms.WithoutExe(frame.Program));
                    }

                    if (game)
                    {
                        window!.Add(frame, time);
                    }
                }
            }

            if (from == 0 && used == buffer.Length)
            {
                if (csv is null)
                {
                    throw new InvalidDataException("its output is not a PresentMon 2.x table");
                }

                skipping = true;
                used = 0;
            }
            else
            {
                buffer.AsSpan(from, used - from).CopyTo(buffer);
                used -= from;
            }

            if (time - second >= TimeSpan.FromSeconds(1))
            {
                second = time;
                lines = 0;
            }
            else if (lines >= MaxLinesPerSecond)
            {
                lock (gate)
                {
                    flooded = true;
                }

                if (stopping.Wait(TimeSpan.FromSeconds(1) - (time - second)))
                {
                    return;
                }
            }
        }
    }

    /// <summary>The end of what it said, as one line. Read to the end, so that it never waits for a reader.</summary>
    static string Last(Stream stream)
    {
        var kept = new StringBuilder();
        try
        {
            using var reader = new StreamReader(stream, Encoding.UTF8, true, 1024, leaveOpen: true);
            var buffer = new char[1024];
            int read;
            while ((read = reader.Read(buffer, 0, buffer.Length)) > 0)
            {
                kept.Append(buffer, 0, read);
                if (kept.Length > 2 * MaxMessageLength)
                {
                    kept.Remove(0, kept.Length - MaxMessageLength);
                }
            }
        }
        catch (Exception)      // on a thread of its own it would end the collector
        {
            // what it said until then is enough
        }

        return Text(kept.ToString());
    }

    static string Text(string message)
    {
        var line = string.Join(' ', message.Split(['\r', '\n', '\0'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));
        return line.Length > MaxMessageLength ? line[^MaxMessageLength..] : line;
    }

    static void StopQuietly(ICaptureProcess? process)
    {
        try
        {
            process?.Stop();
        }
        catch (Exception)
        {
            // it is ended by its job when it is disposed of, or when this process ends
        }
    }
}

/// <summary>A sensor source that has no game readings of its own (LibreHardwareMonitor), with those of a
/// <see cref="GameCapture"/>. A problem with the capture is an error of the poll and leaves the sensors alone; a poll without
/// any sensor stays a failed one.</summary>
public sealed class SourceWithGames(IReadingSource sensors, GameCapture games) : IReadingSource
{
    public SensorSource Source => sensors.Source;

    public SourcePoll Poll()
    {
        var (readings, problem) = games.Poll();
        var poll = sensors.Poll();
        return poll with
        {
            Readings = poll.Readings.Count == 0 ? poll.Readings : [.. poll.Readings, .. readings],
            Errors = problem is null ? poll.Errors : [.. poll.Errors, problem],
        };
    }
}
