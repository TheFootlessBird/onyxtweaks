// ONYX Optimiser launcher (Optimiser.exe).
// Shows a small splash, starts the engine (Optimiser.ps1) in a hidden Windows PowerShell 5.1 window and
// closes the splash once the ONYX window is up. One copy at a time: a second start just focuses the open one.
// The manifest (app.manifest) asks for administrator rights, so Windows shows a single UAC prompt here.
// Build: powershell -NoProfile -ExecutionPolicy Bypass -File launcher\build.ps1
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

internal static class OnyxLauncher
{
    private static Mutex mutex;   // held for the launcher's lifetime: the single-instance guard

    [DllImport("user32.dll")]
    private static extern IntPtr FindWindow(string cls, string title);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr h);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr h, int cmd);

    private const int SW_RESTORE = 9;

    [STAThread]
    private static void Main()
    {
        bool createdNew;
        mutex = new Mutex(true, "ONYX_OPTIMISER_SINGLE_INSTANCE", out createdNew);
        if (!createdNew)
        {
            // already running: bring the existing window to the front instead of starting a second engine
            IntPtr existing = FindWindow(null, "ONYX Optimiser");
            if (existing == IntPtr.Zero) existing = FindWindow(null, "ONYX");
            if (existing != IntPtr.Zero)
            {
                ShowWindow(existing, SW_RESTORE);
                SetForegroundWindow(existing);
            }
            return;
        }

        string baseDirectory = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(baseDirectory, "Optimiser.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("Optimiser.ps1 was not found next to this executable.", "ONYX Optimiser", MessageBoxButtons.OK, MessageBoxIcon.Hand);
            return;
        }

        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        SplashForm splash = new SplashForm();

        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = "powershell.exe";
        psi.Arguments = "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + script + "\"";
        psi.UseShellExecute = false;
        psi.WorkingDirectory = baseDirectory;
        Process proc = null;
        try { proc = Process.Start(psi); }
        catch { }
        if (proc == null)
        {
            MessageBox.Show("Could not start the ONYX engine.", "ONYX Optimiser", MessageBoxButtons.OK, MessageBoxIcon.Hand);
            return;
        }

        // poll every 220 ms: close the splash when the engine shows its window, exits, or after ~88 s
        int ticks = 0;
        System.Windows.Forms.Timer t = new System.Windows.Forms.Timer();
        t.Interval = 220;
        t.Tick += delegate(object sender, EventArgs e)
        {
            ticks++;
            try
            {
                proc.Refresh();
                if (proc.HasExited)
                {
                    t.Stop();
                    splash.BeginClose();
                    splash.WatchExit(proc, t);
                    return;
                }
                string title = proc.MainWindowTitle;
                if (!string.IsNullOrEmpty(title) && title.IndexOf("ONYX", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    t.Stop();
                    splash.BeginClose();
                    splash.WatchExit(proc, t);
                }
            }
            catch { }
            if (ticks > 400)
            {
                t.Stop();
                splash.BeginClose();
                splash.WatchExit(proc, t);
            }
        };
        t.Start();
        splash.Show();
        Application.Run();   // ends when the engine process exits (SplashForm.WatchExit)
    }
}
