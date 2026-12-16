namespace Wtf.Wizard;

internal static class Program
{
    /// <summary>
    /// Runs the wizard. With <c>--snapshot &lt;dir&gt;</c> it renders each step to a PNG without
    /// showing a window (used to check the design); otherwise it opens the wizard normally.
    /// WinForms needs a single-threaded apartment (clipboard, common dialogs, drag and drop are COM).
    /// </summary>
    [STAThread]
    private static void Main(string[] args)
    {
        ApplicationConfiguration.Initialize();

        if (args.Length >= 2 && args[0] == "--snapshot")
        {
            Directory.CreateDirectory(args[1]);
            using var form = new WizardForm();
            // Drop the title bar so the capture is exactly the client area we design, and show
            // off-screen so every child control is created and painted before capturing.
            form.FormBorderStyle = FormBorderStyle.None;
            form.ClientSize = new Size(700, 560);
            form.StartPosition = FormStartPosition.Manual;
            form.Location = new Point(-3200, -3200);
            form.ShowInTaskbar = false;
            form.Show();
            Application.DoEvents();
            for (var step = 0; step < WizardForm.StepCount; step++)
            {
                form.GoToStep(step);
                Application.DoEvents();
                using var bmp = new Bitmap(form.ClientSize.Width, form.ClientSize.Height);
                form.DrawToBitmap(bmp, new Rectangle(0, 0, bmp.Width, bmp.Height));
                bmp.Save(Path.Combine(args[1], $"step{step}.png"));
            }

            form.Close();
            return;
        }

        using var wizard = new WizardForm();
        Application.Run(wizard);
    }
}