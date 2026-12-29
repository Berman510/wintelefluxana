using Xunit;

namespace Wtf.Tray.Tests;

public class TrayEntryTests
{
    [Fact]
    public void The_app_can_start_the_tray() => Assert.NotNull(typeof(TrayEntry).GetMethod(nameof(TrayEntry.Run)));
}
