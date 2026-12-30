namespace Wtf.Core;

/// <summary>The frames since the last gather, for every program, in a fixed amount of memory: when there are too many, the
/// oldest go. Thread-safe: PresentMon's output is read on one thread and gathered on another.</summary>
public sealed class GameFrameWindow
{
    /// <summary>All programs together: 60 seconds at about 1000 frames a second. About 6 MB when full.</summary>
    public const int MaxFrames = 65536;

    /// <summary>A gather this soon after another still looks at this much time.</summary>
    public static readonly TimeSpan Shortest = TimeSpan.FromSeconds(1);

    /// <summary>A gather this long after another looks at no more than this.</summary>
    public static readonly TimeSpan Longest = TimeSpan.FromSeconds(60);

    /// <summary>A program that draws less often is not a game being played (benchmarks use the same limit).</summary>
    public const double MinFramesPerSecond = 3;

    /// <summary>The programs of one gather: those that draw most.</summary>
    public const int MaxPrograms = 4;

    readonly Lock gate = new();
    readonly Queue<(TimeSpan At, PresentedFrame Frame)> frames = new();
    TimeSpan last;

    /// <param name="start">When frames can first come in.</param>
    public GameFrameWindow(TimeSpan start) => last = start;

    public void Add(in PresentedFrame frame, TimeSpan at)
    {
        lock (gate)
        {
            if (frames.Count >= MaxFrames)
            {
                frames.Dequeue();
            }

            frames.Enqueue((at, frame));
        }
    }

    /// <summary>Forgets every frame: those of a capture that ended are not a part of the next one's time.</summary>
    public void Restart(TimeSpan at)
    {
        lock (gate)
        {
            frames.Clear();
            last = at;
        }
    }

    /// <summary>Each game's frames since the last call, the one that draws most first. Of a program that draws into several
    /// swap chains, or runs more than once, the busiest is meant: a mix of two would be nobody's framerate.</summary>
    public IReadOnlyList<(string Program, IReadOnlyList<PresentedFrame> Frames)> Take(TimeSpan now)
    {
        List<PresentedFrame> window;
        double seconds;
        lock (gate)
        {
            var from = now - last < Shortest ? now - Shortest : now - last > Longest ? now - Longest : last;
            while (frames.TryPeek(out var oldest) && oldest.At < from)
            {
                frames.Dequeue();
            }

            window = frames.Select(f => f.Frame).ToList();
            // When the queue was full, what is left covers less time than the window.
            seconds = frames.Count >= MaxFrames ? Math.Max((now - frames.Peek().At).TotalSeconds, 0.001) : (now - from).TotalSeconds;
            // What the next gather may still need: it can come sooner than the shortest window.
            last = now;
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
