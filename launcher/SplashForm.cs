// Borderless start-up splash: ONYX gem + wordmark, "Starting up..." and a sliding progress segment.
// Fades in on show, fades out on BeginClose; WatchExit ends the launcher once the engine process exits.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

internal class SplashForm : Form
{
    private Timer anim;
    private int segX;       // x offset of the sliding progress segment
    private double op;      // current opacity
    private int phase;      // 0 = fading in, 1 = shown, 2 = fading out
    private Process watch;
    private Timer watchTimer;

    private const int CS_DROPSHADOW = 0x20000;

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams cp = base.CreateParams;
            cp.ClassStyle |= CS_DROPSHADOW;
            return cp;
        }
    }

    public SplashForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(420, 216);
        BackColor = Color.FromArgb(12, 12, 16);
        TopMost = true;
        ShowInTaskbar = false;
        DoubleBuffered = true;
        Text = "ONYX";
        Opacity = 0.03;
        anim = new Timer();
        anim.Interval = 33;
        anim.Tick += delegate(object sender, EventArgs e)
        {
            segX += 7;
            if (segX > 260) segX = 0;
            if (phase == 0)
            {
                op += 0.09;
                if (op >= 1.0)
                {
                    op = 1.0;
                    phase = 1;
                }
                Opacity = op;
            }
            Invalidate();
        };
        anim.Start();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.FromArgb(12, 12, 16));
        using (Pen pen = new Pen(Color.FromArgb(38, 38, 43)))
        {
            g.DrawRectangle(pen, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
        using (Font font = new Font("Segoe UI", 15f, FontStyle.Bold))
        {
            string s = "ONYX";
            SizeF textSize = g.MeasureString(s, font);
            int gem = 22;
            int gap = 10;
            float total = (float)(gem + gap) + textSize.Width;
            float x = ((float)ClientSize.Width - total) / 2f;
            float y = 52f;
            Point[] outer = new Point[4]
            {
                new Point((int)(x + (float)(gem / 2)), (int)(y - 11f)),
                new Point((int)(x + (float)gem), (int)y),
                new Point((int)(x + (float)(gem / 2)), (int)(y + 11f)),
                new Point((int)x, (int)y)
            };
            using (SolidBrush b = new SolidBrush(Color.FromArgb(219, 227, 251)))
            {
                g.FillPolygon(b, outer);
            }
            Point[] inner = new Point[4]
            {
                new Point((int)(x + (float)(gem / 2)), (int)(y - 5f)),
                new Point((int)(x + (float)(gem / 2) + 5f), (int)y),
                new Point((int)(x + (float)(gem / 2)), (int)(y + 5f)),
                new Point((int)(x + (float)(gem / 2) - 5f), (int)y)
            };
            using (SolidBrush b = new SolidBrush(Color.FromArgb(12, 12, 16)))
            {
                g.FillPolygon(b, inner);
            }
            using (SolidBrush b = new SolidBrush(Color.FromArgb(238, 241, 252)))
            {
                g.DrawString(s, font, b, x + (float)gem + (float)gap, y - textSize.Height / 2f);
            }
        }
        using (Font small = new Font("Segoe UI", 8.5f))
        {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(135, 141, 171)))
            {
                SizeF sz = g.MeasureString("Starting up...", small);
                g.DrawString("Starting up...", small, b, ((float)ClientSize.Width - sz.Width) / 2f, 116f);
            }
        }
        int barX = 60;
        int barY = 152;
        int barW = 300;
        int barH = 7;
        using (SolidBrush b = new SolidBrush(Color.FromArgb(27, 27, 32)))
        {
            g.FillRectangle(b, barX, barY, barW, barH);
        }
        using (SolidBrush b = new SolidBrush(Color.FromArgb(219, 227, 251)))
        {
            g.FillRectangle(b, barX + segX, barY, 64, barH);
        }
    }

    public void BeginClose()
    {
        if (phase == 2) return;
        phase = 2;
        Timer ft = new Timer();
        ft.Interval = 28;
        ft.Tick += delegate(object sender, EventArgs e)
        {
            op -= 0.12;
            if (op <= 0.02)
            {
                op = 0.0;
                ft.Stop();
                Close();
            }
            Opacity = op;
        };
        ft.Start();
    }

    public void WatchExit(Process proc, Timer stopTick)
    {
        watch = proc;
        if (watchTimer != null)
        {
            watchTimer.Stop();
            watchTimer.Dispose();
        }
        watchTimer = new Timer();
        watchTimer.Interval = 800;
        watchTimer.Tick += delegate(object sender, EventArgs e)
        {
            try
            {
                watch.Refresh();
                if (watch.HasExited)
                {
                    watchTimer.Stop();
                    Application.ExitThread();
                }
            }
            catch
            {
                watchTimer.Stop();
                Application.ExitThread();
            }
        };
        watchTimer.Start();
    }
}
