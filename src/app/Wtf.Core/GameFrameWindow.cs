namespace Wtf.Core;

/// <summary>The frames since the last gather, for every program, in a fixed amount of memory: when there are too many, the
/// oldest go, and are counted (<see cref="TakeUncounted"/>). A frame belongs to the time it was drawn at, not to the one its line
/// was read at. Thread-safe: PresentMon's output is read on one thread and gathered on another.</summary>
public sealed class GameFrameWindow
{
    /// <summary>All programs together: 60 seconds at about 1000 frames a second. About 6 MB when full.</summary>
    public const int MaxFrames = 65536;

    /// <summary>A gather has the frames up to this long before it: the ones after may not all have come. Windows hands PresentMon its
    /// events once a second, PresentMon looks at them every 0.1 s, and holds a frame until the next one is shown.</summary>
    public static readonly TimeSpan Delivery = TimeSpan.FromSeconds(2);

    /// <summary>A gather this soon after another still looks at this much time.</summary>
    public static readonly TimeSpan Shortest = TimeSpan.FromSeconds(1);

    /// <summary>A gather this long after another looks at no more than this.</summary>
    public static readonly TimeSpan Longest = TimeSpan.FromSeconds(60);

    /// <summary>A program that draws less often is not a game being played (benchmarks use the same limit).</summary>
    public const double MinFramesPerSecond = 3;

    /// <summary>The programs of one gather: those that draw most.</summary>
    public const int MaxPrograms = 4;

    readonly Lock gate = new();
    readonly Queue<PresentedFrame> frames = new();
    readonly Dictionary<(string Program, int ProcessId, string SwapChain), int> lateNow = [];      // since the last gather
    TimeSpan last;                            // the end of the time the last gather had
    TimeSpan lostUntil = TimeSpan.MinValue;   // the newest frame there was no room for
    int late, lost;

    /// <param name="start">When frames can first come in.</param>
    public GameFrameWindow(TimeSpan start) => last = start;

    /// <param name="frame">A frame that was read.</param>
    /// <param name="now">When it was read. One that comes later than <see cref="Delivery"/>, when its time was gathered already, is not
    /// counted in a later time instead; nor is one from after it was read, whose clock is not this one. Late can be as it should:
    /// PresentMon holds a frame until the next one is shown, so the last one before a pause, those of a covered window and all of a
    /// program that hardly draws come late. What is reported (<see cref="TakeUncounted"/>) are frames that were shown, as many as a game has.</param>
    public void Add(in PresentedFrame frame, TimeSpan now)
    {
        lock (gate)
        {
            if (frame.At <= last || frame.At > now)
            {
                if (frame.At > now || !double.IsNaN(frame.BetweenDisplayChanges))
                {
                    var stream = (frame.Program, frame.ProcessId, frame.SwapChain);
                    lateNow[stream] = lateNow.GetValueOrDefault(stream) + 1;
                }

                return;
            }

            // Too old for any gather to come: not a loss.
            while (frames.TryPeek(out var old) && old.At < frame.At - Longest - Delivery)
            {
                frames.Dequeue();
            }

            if (frames.Count >= MaxFrames && frames.Dequeue() is var oldest && oldest.At > last)
            {
                lost++;
                lostUntil = oldest.At > lostUntil ? oldest.At : lostUntil;
            }

            frames.Enqueue(frame);
        }
    }

    /// <summary>The games' frames, up to the last <see cref="Take"/> and since the last call, that no gather has, and why: they came
    /// too late, or there was no room for them.</summary>
    public (int Late, int Lost) TakeUncounted()
    {
        lock (gate)
        {
            var uncounted = (late, lost);
            late = lost = 0;
            return uncounted;
        }
    }

    /// <summary>Each game's frames since the last call, up to <see cref="Delivery"/> ago, the one that draws most first. Of a program
    /// that draws into several swap chains, or runs more than once, the busiest is meant: a mix of two would be nobody's framerate.</summary>
    public IReadOnlyList<(string Program, IReadOnlyList<PresentedFrame> Frames)> Take(TimeSpan now)
    {
        List<PresentedFrame> window;
        double seconds;
        lock (gate)
        {
            var end = now - Delivery;
            var from = end - last < Shortest ? end - Shortest : end - last > Longest ? end - Longest : last;
            // What is left the next gather may still need: it can come sooner than the shortest window.
            while (frames.TryPeek(out var oldest) && oldest.At <= from)
            {
                frames.Dequeue();
            }

            // They are not quite in order: a frame that was never shown comes after the next one that was.
            window = frames.Where(f => f.At > from && f.At <= end).ToList();
            // When there was no room, what is left covers less time than the window.
            seconds = Math.Max((end - (lostUntil > from ? lostUntil : from)).TotalSeconds, 0.001);
            late += lateNow.Values.Where(n => n / (end - from).TotalSeconds >= MinFramesPerSecond).Sum();
            lateNow.Clear();
            last = end > last ? end : last;
        }

        return window
            .GroupBy(f => (f.Program, f.ProcessId, f.SwapChain))
            .Where(g => g.Count() / seconds >= MinFramesPerSecond)
            .OrderByDescending(g => g.Count())
            .DistinctBy(g => g.Key.Program, StringComparer.OrdinalIgnoreCase)
            .Take(MaxPrograms)
            .Select(g => (g.Key.Program, (IReadOnlyList<PresentedFrame>)g.ToList()))
            .ToList();
    }
}
