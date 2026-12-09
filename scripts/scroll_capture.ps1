<#
.SYNOPSIS
  Scrolling screenshot of an open Windows program window.
  Finds a window by title / process / handle, scrolls it from the top to the
  bottom with the mouse wheel, captures each screen and stitches them into one
  tall PNG (split into parts if it gets very tall).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File scroll_capture.ps1 -List
  powershell -NoProfile -ExecutionPolicy Bypass -File scroll_capture.ps1 -Title "Notepad"
  powershell -NoProfile -ExecutionPolicy Bypass -File scroll_capture.ps1 -Process chrome -OutPath C:\Temp\page.png
#>
param(
    [string]$Title,
    [string]$Process,
    [long]$Handle = 0,
    [switch]$List,
    [switch]$PickFirst,
    [ValidateSet('png', 'pdf', 'both')]
    [string]$Format = 'png',
    [string]$OutDir = 'Z:\ScrollCaptures',
    [string]$OutPath,
    [int]$MaxScrolls = 150,
    [int]$DelayMs = 400,
    [double]$ScrollX = 0.5,
    [double]$ScrollY = 0.6,
    [switch]$NoScrollToTop,
    [int]$MaxPartHeight = 20000,
    [int]$Notches = 0
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$code = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class ScWindow {
    public long Handle; public int Pid; public string ProcessName; public string Title;
    public int Left; public int Top; public int Width; public int Height; public bool Minimized;
}

public class ScResult {
    public List<string> Files = new List<string>();
    public List<string> Warnings = new List<string>();
    public int Frames; public int Width; public int Height; public int PdfPages; public bool ReachedBottom;
}

public static class ScrollCapture {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, int data, UIntPtr extra);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int v, int size);

    class Frame { public string Path; public ulong[] Hash; public bool[] Uni; public int W, H; }

    static bool inited;
    public static void Init() {
        if (inited) return;
        inited = true;
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch {}
        try { SetProcessDPIAware(); } catch {}
    }

    static RECT Bounds(IntPtr h) {
        RECT r;
        if (DwmGetWindowAttribute(h, 9, out r, Marshal.SizeOf(typeof(RECT))) != 0 || r.Right <= r.Left)
            GetWindowRect(h, out r);
        return r;
    }

    public static ScWindow[] ListWindows() {
        Init();
        List<ScWindow> list = new List<ScWindow>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            if (!IsWindowVisible(h)) return true;
            int len = GetWindowTextLength(h);
            if (len == 0) return true;
            int cloaked = 0;
            DwmGetWindowAttribute(h, 14, out cloaked, 4);
            if (cloaked != 0) return true;
            bool min = IsIconic(h);
            RECT r = Bounds(h);
            int w = r.Right - r.Left, ht = r.Bottom - r.Top;
            if (!min && (w < 80 || ht < 80)) return true;
            StringBuilder sb = new StringBuilder(len + 2);
            GetWindowText(h, sb, sb.Capacity);
            uint pid; GetWindowThreadProcessId(h, out pid);
            string pn = "";
            try { pn = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName; } catch {}
            ScWindow x = new ScWindow();
            x.Handle = h.ToInt64(); x.Pid = (int)pid; x.ProcessName = pn; x.Title = sb.ToString();
            x.Left = r.Left; x.Top = r.Top; x.Width = w; x.Height = ht; x.Minimized = min;
            list.Add(x);
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    static bool Activate(IntPtr h) {
        if (IsIconic(h)) { ShowWindow(h, 9); Thread.Sleep(400); }
        IntPtr fg = GetForegroundWindow();
        if (fg == h) return true;
        uint dummy;
        uint fgThread = GetWindowThreadProcessId(fg, out dummy);
        uint me = GetCurrentThreadId();
        bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
        BringWindowToTop(h);
        SetForegroundWindow(h);
        if (attached) AttachThreadInput(me, fgThread, false);
        Thread.Sleep(300);
        if (GetForegroundWindow() == h) return true;
        // Fallback: minimize and restore (restores to the previous state, maximized or not).
        ShowWindow(h, 6); Thread.Sleep(300);
        ShowWindow(h, 9); Thread.Sleep(500);
        SetForegroundWindow(h); Thread.Sleep(200);
        return GetForegroundWindow() == h;
    }

    static void Wheel(int notches, bool down) {
        for (int i = 0; i < notches; i++) {
            mouse_event(0x0800, 0, 0, down ? -120 : 120, UIntPtr.Zero);
            Thread.Sleep(12);
        }
    }

    static Bitmap Grab(IntPtr h) {
        RECT r = Bounds(h);
        int w = Math.Max(1, r.Right - r.Left), ht = Math.Max(1, r.Bottom - r.Top);
        Bitmap bmp = new Bitmap(w, ht, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bmp))
            g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(w, ht), CopyPixelOperation.SourceCopy);
        return bmp;
    }

    // One hash per pixel row. The left margin and the right strip (scrollbar) are ignored,
    // because the scrollbar thumb moves on every scroll.
    static void Hash(Bitmap b, out ulong[] hash, out bool[] uni) {
        int w = b.Width, h = b.Height;
        BitmapData data = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int stride = data.Stride;
        int[] row = new int[w];
        hash = new ulong[h]; uni = new bool[h];
        int x0 = Math.Min(8, w / 10), x1 = w - Math.Min(40, w / 8);
        if (x1 <= x0) { x0 = 0; x1 = w; }
        for (int y = 0; y < h; y++) {
            Marshal.Copy(new IntPtr(data.Scan0.ToInt64() + (long)y * stride), row, 0, w);
            ulong hs = 14695981039346656037UL;
            int first = row[x0] & 0xFFFFFF;
            bool u = true;
            for (int x = x0; x < x1; x++) {
                int p = row[x] & 0xFFFFFF;
                if (p != first) u = false;
                hs ^= (uint)p;
                hs *= 1099511628211UL;
            }
            hash[y] = hs; uni[y] = u;
        }
        b.UnlockBits(data);
    }

    // Rows allowed to differ while still counting as "nothing moved". A real scroll shifts almost
    // every row of content, while a blinking text caret or a hover highlight touches only a few dozen.
    static int Tol(int h) { return Math.Max(3, h / 20); }

    static int Diff(ulong[] a, ulong[] b) {
        if (a.Length != b.Length) return int.MaxValue;
        int d = 0;
        for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) d++;
        return d;
    }

    // Capture repeatedly until two captures in a row match, so smooth-scroll animation has finished.
    static Bitmap Settled(IntPtr h, out ulong[] hash, out bool[] uni) {
        Bitmap b = Grab(h);
        Hash(b, out hash, out uni);
        for (int i = 0; i < 8; i++) {
            Thread.Sleep(120);
            Bitmap b2 = Grab(h);
            ulong[] h2; bool[] u2;
            Hash(b2, out h2, out u2);
            bool same = Diff(hash, h2) <= Tol(h2.Length);
            b.Dispose();
            b = b2; hash = h2; uni = u2;
            if (same) break;
        }
        return b;
    }

    // Finds the fixed header (top) and footer (bottom) rows and how far the content between them moved (dy).
    static bool FindShift(ulong[] P, ulong[] C, bool[] U, int expected, out int top, out int bottom, out int dy) {
        int H = P.Length;
        int cap = (int)(H * 0.45);
        top = 0;
        while (top < cap && P[top] == C[top]) top++;
        bottom = 0;
        while (bottom < cap && P[H - 1 - bottom] == C[H - 1 - bottom]) bottom++;
        int R = H - top - bottom;
        dy = 0;
        if (R < 12) return false;
        int minOv = Math.Max(6, R / 12);
        double bestScore = double.MinValue;
        int best = -1;
        for (int d = 1; d <= R - minOv; d++) {
            int ov = R - d;
            int maxMis = ov / 20 + 1;
            int mis = 0, info = 0;
            for (int i = 0; i < ov; i++) {
                if (P[top + d + i] != C[top + i]) { if (++mis > maxMis) break; }
                else if (!U[top + i]) info++;
            }
            if (mis > maxMis || info == 0) continue;
            double score = info - 10.0 * mis;
            if (expected > 0) score -= Math.Abs(d - expected) * 0.05;
            if (score > bestScore) { bestScore = score; best = d; }
        }
        if (best < 0) return false;
        dy = best;
        return true;
    }

    static Frame SaveFrame(Bitmap b, ulong[] hash, bool[] uni, string dir, int index) {
        Frame f = new Frame();
        f.Path = Path.Combine(dir, "f" + index.ToString("D4") + ".bmp");
        b.Save(f.Path, ImageFormat.Bmp);
        f.Hash = hash; f.Uni = uni; f.W = b.Width; f.H = b.Height;
        return f;
    }

    // basePath: output path without extension. format: "png", "pdf" or "both".
    public static ScResult Run(long handle, string basePath, string format, int maxScrolls, int delayMs, double sx, double sy,
                               bool scrollToTop, int maxPart, int fixedNotches) {
        Init();
        format = (format ?? "png").ToLowerInvariant();
        ScResult res = new ScResult();
        IntPtr h = new IntPtr(handle);
        if (!IsWindow(h)) throw new ArgumentException("Window handle is not valid: " + handle);
        if (!Activate(h)) res.Warnings.Add("Could not bring the window to the front; windows covering it may appear in the capture.");
        RECT r = Bounds(h);
        int px = r.Left + (int)((r.Right - r.Left) * sx);
        int py = r.Top + (int)((r.Bottom - r.Top) * sy);
        POINT old; GetCursorPos(out old);
        string tmp = Path.Combine(Path.GetTempPath(), "scrollcap_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tmp);
        List<Frame> frames = new List<Frame>();
        List<int> offs = new List<int>(), tops = new List<int>(), bots = new List<int>(), dys = new List<int>();
        try {
            SetCursorPos(px, py);
            Thread.Sleep(150);
            ulong[] hs; bool[] us;
            Bitmap cur = Settled(h, out hs, out us);
            if (scrollToTop) {
                for (int i = 0; i < 400; i++) {
                    SetCursorPos(px, py);
                    Wheel(15, false);
                    Thread.Sleep(Math.Max(150, delayMs / 2));
                    ulong[] h2; bool[] u2;
                    Bitmap b2 = Settled(h, out h2, out u2);
                    bool same = Diff(hs, h2) <= Tol(h2.Length);
                    cur.Dispose();
                    cur = b2; hs = h2; us = u2;
                    if (same) break;
                }
            }
            frames.Add(SaveFrame(cur, hs, us, tmp, 0));
            offs.Add(0);
            cur.Dispose();

            int notches = fixedNotches > 0 ? fixedNotches : 3;
            double pxPerNotch = 0;
            int step;
            for (step = 0; step < maxScrolls; step++) {
                if (!IsWindow(h)) { res.Warnings.Add("The window was closed during capture."); break; }
                SetCursorPos(px, py);
                Wheel(notches, true);
                Thread.Sleep(delayMs);
                Frame prev = frames[frames.Count - 1];
                ulong[] h2; bool[] u2;
                Bitmap b2 = Settled(h, out h2, out u2);
                if (b2.Width != prev.W || b2.Height != prev.H) {
                    b2.Dispose();
                    res.Warnings.Add("The window size changed during capture; stopped there.");
                    break;
                }
                if (Diff(prev.Hash, h2) <= Tol(h2.Length)) {
                    // Nothing moved: wait a little longer in case the app is slow, then decide it is the bottom.
                    b2.Dispose();
                    Thread.Sleep(delayMs + 600);
                    b2 = Settled(h, out h2, out u2);
                    if (Diff(prev.Hash, h2) <= Tol(h2.Length)) { b2.Dispose(); res.ReachedBottom = true; break; }
                }
                int expected = pxPerNotch > 0 ? (int)(pxPerNotch * notches) : 0;
                int t, bt, dy;
                bool ok = FindShift(prev.Hash, h2, u2, expected, out t, out bt, out dy);
                if (!ok) {
                    int R = Math.Max(1, prev.H - t - bt);
                    dy = expected > 0 ? Math.Min(expected, R) : R;
                    res.Warnings.Add("Scroll step " + (step + 1) + ": could not match the overlap (content may be animating or still loading); the seam there may be off.");
                }
                frames.Add(SaveFrame(b2, h2, u2, tmp, frames.Count));
                b2.Dispose();
                offs.Add(offs[offs.Count - 1] + dy);
                tops.Add(t); bots.Add(bt); dys.Add(dy);
                if (ok && fixedNotches == 0) {
                    double ppn = dy / (double)notches;
                    if (ppn > pxPerNotch) pxPerNotch = ppn;
                    int R = prev.H - t - bt;
                    notches = Math.Max(1, Math.Min(25, (int)(0.6 * R / pxPerNotch)));
                }
            }
            if (!res.ReachedBottom && step >= maxScrolls)
                res.Warnings.Add("Stopped after MaxScrolls (" + maxScrolls + ") before reaching the bottom.");
            res.Frames = frames.Count;
            Layout L = MakeLayout(frames, offs, tops, bots, dys);
            res.Width = L.W; res.Height = L.Total;
            string fullBase = Path.GetFullPath(basePath);
            Directory.CreateDirectory(Path.GetDirectoryName(fullBase));
            if (format == "png" || format == "both") SavePng(L, fullBase, maxPart, res);
            if (format == "pdf" || format == "both") SavePdf(L, fullBase + ".pdf", res);
        } finally {
            SetCursorPos(old.X, old.Y);
            try { Directory.Delete(tmp, true); } catch {}
        }
        return res;
    }

    class Layout { public List<Frame> Fr; public List<int> Offs; public int T, B, W, H, Total; }

    static Layout MakeLayout(List<Frame> fr, List<int> offs, List<int> tops, List<int> bots, List<int> dys) {
        int W = fr[0].W, H = fr[0].H, last = fr.Count - 1;
        int T = 0, B = 0;
        if (fr.Count > 1) {
            int tMax = 0, tMin = int.MaxValue, bMax = 0, bMin = int.MaxValue, dMax = 0;
            for (int i = 0; i < tops.Count; i++) {
                tMax = Math.Max(tMax, tops[i]); tMin = Math.Min(tMin, tops[i]);
                bMax = Math.Max(bMax, bots[i]); bMin = Math.Min(bMin, bots[i]);
                dMax = Math.Max(dMax, dys[i]);
            }
            T = tMax; B = bMax;
            if (H - T - B < dMax + 4) T = tMin;
            if (H - T - B < dMax + 4) B = bMin;
        }
        Layout L = new Layout();
        L.Fr = fr; L.Offs = offs; L.T = T; L.B = B; L.W = W; L.H = H; L.Total = H + offs[last];
        return L;
    }

    // Draws rows [y0, y0+ph) of the stitched result. Each frame is painted at its scroll offset;
    // the first frame supplies the fixed header and the last frame the fixed footer.
    static Bitmap Render(Layout L, int y0, int ph) {
        int last = L.Fr.Count - 1;
        Bitmap bmp = new Bitmap(L.W, ph, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bmp)) {
            g.Clear(Color.White);
            g.CompositingMode = CompositingMode.SourceCopy;
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            for (int k = 0; k <= last; k++) {
                int srcY = k == 0 ? 0 : L.T;
                int srcEnd = k == last ? L.H : L.H - L.B;
                int hgt = srcEnd - srcY;
                int dstY = L.Offs[k] + srcY - y0;
                if (hgt <= 0 || dstY + hgt <= 0 || dstY >= ph) continue;
                using (Bitmap img = new Bitmap(L.Fr[k].Path)) {
                    g.DrawImage(img, new Rectangle(0, dstY, L.W, hgt), new Rectangle(0, srcY, L.W, hgt), GraphicsUnit.Pixel);
                }
            }
        }
        return bmp;
    }

    static void SavePng(Layout L, string fullBase, int maxPart, ScResult res) {
        if (maxPart < 1000) maxPart = 1000;
        int parts = (L.Total + maxPart - 1) / maxPart;
        for (int p = 0; p < parts; p++) {
            int y0 = p * maxPart;
            int ph = Math.Min(maxPart, L.Total - y0);
            using (Bitmap bmp = Render(L, y0, ph)) {
                string path = parts > 1 ? fullBase + "_part" + (p + 1) + ".png" : fullBase + ".png";
                bmp.Save(path, ImageFormat.Png);
                res.Files.Add(path);
            }
        }
    }

    // ---- PDF: A4 portrait pages, lossless (Flate) images, cut at blank rows where possible ----

    static int[] ReadRow(BitmapData d, int y, int w) {
        int[] row = new int[w];
        Marshal.Copy(new IntPtr(d.Scan0.ToInt64() + (long)y * d.Stride), row, 0, w);
        return row;
    }

    // Prefer to end a page on a blank (single-colour) row in the last 15% of the page, so text lines are not cut in half.
    static int FindCut(Bitmap b, int h) {
        int w = b.Width;
        int x0 = Math.Min(8, w / 10), x1 = w - Math.Min(40, w / 8);
        if (x1 <= x0) { x0 = 0; x1 = w; }
        BitmapData d = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try {
            int stop = (int)(h * 0.85);
            for (int y = h - 1; y >= stop; y--) {
                int[] row = ReadRow(d, y, w);
                int first = row[x0] & 0xFFFFFF;
                bool uni = true;
                for (int x = x0 + 1; x < x1; x++) if ((row[x] & 0xFFFFFF) != first) { uni = false; break; }
                if (uni) return y + 1;
            }
        } finally { b.UnlockBits(d); }
        return h;
    }

    static byte[] RawRgb(Bitmap b, int rows) {
        int w = b.Width;
        byte[] raw = new byte[(long)w * rows * 3];
        BitmapData d = b.LockBits(new Rectangle(0, 0, w, rows), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try {
            int i = 0;
            for (int y = 0; y < rows; y++) {
                int[] row = ReadRow(d, y, w);
                for (int x = 0; x < w; x++) {
                    int p = row[x];
                    raw[i++] = (byte)(p >> 16); raw[i++] = (byte)(p >> 8); raw[i++] = (byte)p;
                }
            }
        } finally { b.UnlockBits(d); }
        return raw;
    }

    static byte[] Zlib(byte[] raw) {
        using (MemoryStream ms = new MemoryStream()) {
            ms.WriteByte(0x78); ms.WriteByte(0x9C);
            using (System.IO.Compression.DeflateStream ds =
                   new System.IO.Compression.DeflateStream(ms, System.IO.Compression.CompressionMode.Compress, true))
                ds.Write(raw, 0, raw.Length);
            uint a = 1, b2 = 0;
            for (int i = 0; i < raw.Length; i++) { a = (a + raw[i]) % 65521; b2 = (b2 + a) % 65521; }
            uint adler = (b2 << 16) | a;
            ms.WriteByte((byte)(adler >> 24)); ms.WriteByte((byte)(adler >> 16));
            ms.WriteByte((byte)(adler >> 8)); ms.WriteByte((byte)adler);
            return ms.ToArray();
        }
    }

    static void Put(Stream s, string text) {
        byte[] b = Encoding.ASCII.GetBytes(text);
        s.Write(b, 0, b.Length);
    }

    static void SavePdf(Layout L, string path, ScResult res) {
        System.Globalization.CultureInfo ci = System.Globalization.CultureInfo.InvariantCulture;
        const double PW = 595.28, PH = 841.89;          // A4 in points
        int pageRows = (int)Math.Round(L.W * PH / PW);  // pixel rows that fill one A4 page at full width
        Dictionary<int, long> offsets = new Dictionary<int, long>();
        List<int> kids = new List<int>();
        int obj = 3;
        using (FileStream fs = new FileStream(path, FileMode.Create, FileAccess.Write)) {
            Put(fs, "%PDF-1.4\n");
            fs.Write(new byte[] { 0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A }, 0, 6);
            int y = 0;
            while (y < L.Total) {
                int h = Math.Min(pageRows, L.Total - y);
                int cut = h;
                byte[] z;
                using (Bitmap bmp = Render(L, y, h)) {
                    if (y + h < L.Total) cut = FindCut(bmp, h);
                    z = Zlib(RawRgb(bmp, cut));
                }
                double imgH = PW * cut / L.W;
                string content = string.Format(ci, "q {0:0.###} 0 0 {1:0.###} 0 {2:0.###} cm /Im0 Do Q", PW, imgH, PH - imgH);
                int pObj = obj, cObj = obj + 1, iObj = obj + 2;
                obj += 3;
                offsets[pObj] = fs.Position;
                Put(fs, pObj + " 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595.28 841.89] /Resources << /XObject << /Im0 "
                        + iObj + " 0 R >> >> /Contents " + cObj + " 0 R >>\nendobj\n");
                offsets[cObj] = fs.Position;
                Put(fs, cObj + " 0 obj\n<< /Length " + content.Length + " >>\nstream\n" + content + "\nendstream\nendobj\n");
                offsets[iObj] = fs.Position;
                Put(fs, iObj + " 0 obj\n<< /Type /XObject /Subtype /Image /Width " + L.W + " /Height " + cut
                        + " /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length " + z.Length + " >>\nstream\n");
                fs.Write(z, 0, z.Length);
                Put(fs, "\nendstream\nendobj\n");
                kids.Add(pObj);
                y += cut;
            }
            StringBuilder k = new StringBuilder();
            foreach (int id in kids) k.Append(id).Append(" 0 R ");
            offsets[2] = fs.Position;
            Put(fs, "2 0 obj\n<< /Type /Pages /Kids [" + k.ToString().Trim() + "] /Count " + kids.Count + " >>\nendobj\n");
            offsets[1] = fs.Position;
            Put(fs, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
            long xref = fs.Position;
            Put(fs, "xref\n0 " + obj + "\n0000000000 65535 f \n");
            for (int i = 1; i < obj; i++) Put(fs, offsets[i].ToString("D10") + " 00000 n \n");
            Put(fs, "trailer\n<< /Size " + obj + " /Root 1 0 R >>\nstartxref\n" + xref + "\n%%EOF\n");
        }
        res.Files.Add(path);
        res.PdfPages = kids.Count;
    }
}
'@

Add-Type -TypeDefinition $code -ReferencedAssemblies System.Drawing
[ScrollCapture]::Init()

function Format-WindowTable($wins) {
    $wins | Sort-Object ProcessName, Title |
        Select-Object Handle, ProcessName, @{n='Size';e={ if ($_.Minimized) { 'minimized' } else { "$($_.Width)x$($_.Height)" } }}, Title |
        Format-Table -AutoSize | Out-String -Width 400
}

$wins = [ScrollCapture]::ListWindows()

if ($List) {
    Format-WindowTable $wins
    return
}

if ($Handle -ne 0) {
    $cands = @($wins | Where-Object { $_.Handle -eq $Handle })
} elseif ($Title -or $Process) {
    $cands = @($wins)
    if ($Title) {
        $cands = @($cands | Where-Object { $_.Title.IndexOf($Title, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    if ($Process) {
        $p = $Process -replace '\.exe$', ''
        $cands = @($cands | Where-Object { $_.ProcessName.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
} else {
    Write-Output "ERROR: give -Title, -Process or -Handle. Open windows:"
    Format-WindowTable $wins
    exit 1
}

if ($cands.Count -eq 0) {
    Write-Output "ERROR: no open window matched. Open windows:"
    Format-WindowTable $wins
    exit 1
}
if ($cands.Count -gt 1 -and -not $PickFirst) {
    Write-Output "AMBIGUOUS: $($cands.Count) windows matched. Re-run with -Handle <number> (or -PickFirst):"
    Format-WindowTable $cands
    exit 2
}
$target = $cands[0]

function Test-Writable([string]$dir) {
    try {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        $t = Join-Path $dir ('.__write_test_{0}.tmp' -f [Guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($t, 'x')
        Remove-Item $t -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

# Output path without extension; the extension follows -Format (.png / .pdf).
$notes = @()
if ($OutPath) {
    $dir = Split-Path ([IO.Path]::GetFullPath($OutPath)) -Parent
    $base = Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($OutPath))
    if (-not (Test-Writable $dir)) { Write-Output "ERROR: cannot write to $dir"; exit 3 }
} else {
    $fallback = Join-Path ([Environment]::GetFolderPath('MyPictures')) 'ScrollCaptures'
    $dir = $null
    foreach ($d in @($OutDir, $fallback)) {
        if ($d -and (Test-Writable $d)) { $dir = $d; break }
    }
    if (-not $dir) { Write-Output "ERROR: cannot write to $OutDir or $fallback. Give a writable folder with -OutDir."; exit 3 }
    if ($dir -ne $OutDir) {
        $notes += "SAVED_ELSEWHERE: '$OutDir' is not writable from this program (blocked by security policy or missing), so the file was saved to '$dir'. Move it to '$OutDir' with File Explorer if needed."
    }
    $safe = ($target.Title -replace '[\\/:*?"<>|]', '_').Trim()
    if ($safe.Length -gt 40) { $safe = $safe.Substring(0, 40).Trim() }
    if (-not $safe) { $safe = $target.ProcessName }
    $base = Join-Path $dir ("{0}_{1}" -f $safe, (Get-Date -Format 'yyyyMMdd_HHmmss'))
}

Write-Output ("Capturing: [{0}] {1} (handle {2}) -> {3}" -f $target.ProcessName, $target.Title, $target.Handle, $Format.ToUpper())
$sw = [Diagnostics.Stopwatch]::StartNew()
$res = [ScrollCapture]::Run($target.Handle, $base, $Format, $MaxScrolls, $DelayMs, $ScrollX, $ScrollY,
                            (-not $NoScrollToTop), $MaxPartHeight, $Notches)
$sw.Stop()

Write-Output "RESULT: done"
Write-Output ("Frames captured : {0}" -f $res.Frames)
Write-Output ("Image size      : {0} x {1} px" -f $res.Width, $res.Height)
if ($res.PdfPages -gt 0) { Write-Output ("PDF pages       : {0} (A4)" -f $res.PdfPages) }
Write-Output ("Reached bottom  : {0}" -f $res.ReachedBottom)
Write-Output ("Elapsed         : {0:N1} s" -f $sw.Elapsed.TotalSeconds)
foreach ($f in $res.Files) { Write-Output "FILE: $f" }
foreach ($w in $res.Warnings) { Write-Output "WARNING: $w" }
foreach ($n in $notes) { Write-Output $n }
