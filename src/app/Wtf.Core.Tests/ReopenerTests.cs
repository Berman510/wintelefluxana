using Xunit;

namespace Wtf.Core.Tests;

public class ReopenerTests
{
    sealed class Session
    {
        public bool Closed { get; set; }
    }

    [Fact]
    public void A_failed_open_is_retried_with_a_growing_delay_and_then_works()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);
        var failures = 3;
        var opens = 0;
        using var r = new Reopener<Session>(() =>
        {
            opens++;
            return failures-- > 0 ? throw new InvalidOperationException("driver not ready") : new Session();
        }, s => s.Closed = true, () => now);

        Assert.Contains("driver not ready", r.Get().Error, StringComparison.Ordinal);       // first poll: tried, failed
        Assert.Null(r.Get().Session);                                                          // waiting: not tried again
        Assert.Equal(1, opens);
        now += Reopener<Session>.FirstRetry;
        Assert.Null(r.Get().Session);                                                          // second failure
        now += Reopener<Session>.FirstRetry;                                                   // the delay doubled
        Assert.Null(r.Get().Session);
        Assert.Equal(2, opens);
        now += Reopener<Session>.FirstRetry;
        Assert.Null(r.Get().Session);                                                          // third failure
        now += Reopener<Session>.MaxRetry;
        Assert.NotNull(r.Get().Session);
        Assert.Equal(4, opens);
    }

    [Fact]
    public void A_session_that_failed_is_closed_and_opened_again()
    {
        var sessions = new List<Session>();
        using var r = new Reopener<Session>(() => { var s = new Session(); sessions.Add(s); return s; }, s => s.Closed = true);
        var first = r.Get().Session;
        Assert.Same(first, r.Get().Session);
        r.Fail();
        Assert.True(first!.Closed);
        var second = r.Get().Session;
        Assert.NotSame(first, second);
        Assert.Equal(2, sessions.Count);
    }

    [Fact]
    public void The_delay_stops_growing_at_the_maximum()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(1_765_000_000);
        var opens = 0;
        using var r = new Reopener<Session>(() => { opens++; throw new InvalidOperationException("no"); }, _ => { }, () => now);
        for (var i = 0; i < 20; i++)
        {
            r.Get();
            now += Reopener<Session>.MaxRetry;
        }

        Assert.Equal(20, opens);   // never waits longer than the maximum
    }
}
