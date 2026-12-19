param([string]$StatePath)
Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class ScrollReceiver : Form {
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr context);
    readonly Surface surface = new Surface();
    readonly Timer timer = new Timer();
    readonly string statePath;
    public ScrollReceiver(string path) {
        statePath = path; Text = "Autonion isolated native scroll receiver";
        AutoScaleMode = AutoScaleMode.None; StartPosition = FormStartPosition.Manual;
        Bounds = new Rectangle(80, 80, 840, 660); FormBorderStyle = FormBorderStyle.FixedSingle;
        surface.Dock = DockStyle.Fill; Controls.Add(surface);
        Shown += delegate { Activate(); surface.Focus(); };
        timer.Interval = 40; timer.Tick += delegate { Save(); }; timer.Start();
    }
    void Save() {
        if (!IsHandleCreated) return;
        Point p = surface.PointToScreen(Point.Empty);
        string json = String.Format(System.Globalization.CultureInfo.InvariantCulture,
            "{{\"hwnd\":{0},\"panelHwnd\":{1},\"x\":{2},\"y\":{3},\"width\":{4},\"height\":{5},\"offsetX\":{6},\"offsetY\":{7},\"events\":{8}}}",
            Handle.ToInt64(), surface.Handle.ToInt64(), p.X, p.Y, surface.Width, surface.Height,
            surface.OffsetX, surface.OffsetY, surface.WheelEvents);
        try { File.WriteAllText(statePath, json); } catch (IOException) { }
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x8001) {
            surface.OffsetX = m.WParam.ToInt32(); surface.OffsetY = m.LParam.ToInt32();
            surface.WheelEvents = 0; surface.Invalidate(); Save(); return;
        }
        if (m.Msg == 0x8002) { Close(); return; }
        if (m.Msg == 0x20A || m.Msg == 0x20E) { surface.Wheel(m.Msg, m.WParam); return; }
        base.WndProc(ref m);
    }
    public static void Run(string path) {
        SetProcessDpiAwarenessContext(new IntPtr(-4));
        Application.EnableVisualStyles(); Application.Run(new ScrollReceiver(path));
    }
    class Surface : Control {
        public int OffsetX = 1000, OffsetY = 1000, WheelEvents;
        public Surface() { DoubleBuffered = true; TabStop = true; BackColor = Color.White; }
        public void Wheel(int message, IntPtr data) {
            int delta = (short)((data.ToInt64() >> 16) & 0xffff);
            if (message == 0x20E) OffsetX = Math.Max(0, Math.Min(5000, OffsetX + delta));
            else OffsetY = Math.Max(0, Math.Min(5000, OffsetY - delta));
            WheelEvents++; Invalidate();
        }
        protected override void WndProc(ref Message m) {
            if (m.Msg == 0x20A || m.Msg == 0x20E) { Wheel(m.Msg, m.WParam); return; }
            base.WndProc(ref m);
        }
        protected override void OnPaint(PaintEventArgs e) {
            base.OnPaint(e);
            for (int row = OffsetY / 67; row <= (OffsetY + Height) / 67; row++) {
                for (int col = OffsetX / 173; col <= (OffsetX + Width) / 173; col++) {
                    int x = col * 173 - OffsetX, y = row * 67 - OffsetY;
                    int seed = row * 397 + col * 131;
                    using (Brush b = new SolidBrush(Color.FromArgb(70 + seed % 130, 50 + seed * 7 % 160, 40 + seed * 11 % 170)))
                        e.Graphics.FillRectangle(b, x + 4, y + 4, 32 + seed % 60, 20 + seed % 19);
                    e.Graphics.DrawString("Row " + row + " / cell " + col + " / " + seed,
                        SystemFonts.MessageBoxFont, Brushes.Black, x + 3, y + 44);
                }
            }
        }
    }
}
'@
[ScrollReceiver]::Run($StatePath)
