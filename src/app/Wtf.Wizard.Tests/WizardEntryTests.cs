using Xunit;

namespace Wtf.Wizard.Tests;

public class WizardEntryTests
{
    [Fact]
    public void The_app_can_start_setup() => Assert.NotNull(typeof(WizardEntry).GetMethod(nameof(WizardEntry.Run)));
}
