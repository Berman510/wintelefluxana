namespace Wtf.Core;

/// <summary>Keeps a hardware session open across failures without restarting the collector: the
/// session is opened at the first poll, not at start (a failure there would end the process, and
/// Telegraf would restart it in a loop with no health line), a failed open is retried with a growing
/// delay (<see cref="FirstRetry"/> doubling to <see cref="MaxRetry"/>), and a session that failed
/// as a whole is closed and opened again.</summary>
public sealed class Reopener<T>(Func<T> open, Action<T> close, Func<DateTimeOffset>? clock = null) : IDisposable
    where T : class
{
    public static readonly TimeSpan FirstRetry = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan MaxRetry = TimeSpan.FromMinutes(10);

    readonly Func<DateTimeOffset> clock = clock ?? (() => DateTimeOffset.UtcNow);
    T? current;
    DateTimeOffset nextAttempt = DateTimeOffset.MinValue;
    TimeSpan delay = FirstRetry;
    string? lastError;

    /// <summary>The open session, or null with the reason (the open failed, or is waiting to be retried).</summary>
    public (T? Session, string? Error) Get()
    {
        if (current is not null)
        {
            return (current, null);
        }

        var now = clock();
        // A wait longer than MaxRetry can only mean the clock was set back: retry now rather than
        // leave the source unread until the clock catches up.
        if (now < nextAttempt && nextAttempt - now <= MaxRetry)
        {
            return (null, $"{lastError} (trying again at {nextAttempt:HH:mm:ss} UTC)");
        }

        try
        {
            current = open();
            delay = FirstRetry;
            lastError = null;
            return (current, null);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            lastError = $"could not start: {ex.GetType().Name}: {ex.Message}";
            nextAttempt = now + delay;
            delay = TimeSpan.FromTicks(Math.Min(delay.Ticks * 2, MaxRetry.Ticks));
            return (null, $"{lastError} (trying again in {(nextAttempt - now).TotalSeconds:0} s)");
        }
    }

    /// <summary>The session failed as a whole: it is closed, and opened again at the next poll.</summary>
    public void Fail()
    {
        CloseCurrent();
        nextAttempt = DateTimeOffset.MinValue;
    }

    public void Dispose() => CloseCurrent();

    void CloseCurrent()
    {
        if (current is null)
        {
            return;
        }

        var c = current;
        current = null;
        try
        {
            close(c);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            // a session that failed may fail to close too; it is dropped either way
        }
    }
}
