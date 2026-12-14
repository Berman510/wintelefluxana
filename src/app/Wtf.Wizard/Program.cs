namespace Wtf.Wizard;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        ApplicationConfiguration.Initialize();
        Application.Run(new WizardForm());
    }
}

/// <summary>
/// Phase 1 skeleton: the wizard window's shape (title, message, OK/Cancel) without any of the
/// installer's steps yet. The PowerShell scripts remain the engine until this replaces them
/// (2.0 plan phase 5).
/// </summary>
internal sealed class WizardForm : Form
{
    public WizardForm()
    {
        Text = "wintelefluxana 2.0 setup (skeleton)";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(440, 150);

        var message = new Label
        {
            Text = "This is the 2.0 installer wizard skeleton.\nIt makes no changes to this PC.",
            AutoSize = false,
            Bounds = new Rectangle(20, 20, 400, 60),
            TextAlign = ContentAlignment.MiddleLeft,
        };
        var okButton = new Button { Text = "OK", DialogResult = DialogResult.OK, Bounds = new Rectangle(250, 100, 85, 30) };
        var cancelButton = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Bounds = new Rectangle(345, 100, 85, 30) };

        Controls.AddRange([message, okButton, cancelButton]);
        AcceptButton = okButton;
        CancelButton = cancelButton;
    }
}