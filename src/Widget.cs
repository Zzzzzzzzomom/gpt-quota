// Quota widget UI: transparent borderless window, tray menu, foreground
// provider detection, first-run guide, and the online updater with a
// progress window. All data logic lives in QuotaCore.cs.
// C# 5 compatible: build.ps1 compiles with the .NET Framework csc.exe.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Text;
using System.Globalization;
using System.IO;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;
using Quota;

[assembly: AssemblyTitle("Quota")]
[assembly: AssemblyProduct("Quota")]
[assembly: AssemblyVersion("1.2.0.0")]
[assembly: AssemblyFileVersion("1.2.0.0")]

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length >= 1 && args[0] == "--version")
        {
            Console.WriteLine(QuotaVersion.Current);
            return 0;
        }
        if (args.Length >= 1 && args[0] == "--check")
        {
            string provider = args.Length >= 2 ? args[1] : "Codex";
            return Check(provider);
        }
        if (args.Length >= 1 && args[0] == "--uninstall")
            return Uninstaller.Run();
        if (args.Length >= 2 && args[0] == "--uninstall-cleanup")
            return Uninstaller.Cleanup(args[1]);

        bool createdNew;
        using (Mutex mutex = new Mutex(true, @"Local\GPTQuota", out createdNew))
        {
            if (!createdNew) return 0; // already running
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            // Never surface an unhandled-exception dialog: the widget
            // keeps running and the next refresh retries.
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += delegate { };
            AppDomain.CurrentDomain.UnhandledException += delegate { };
            try
            {
                using (WidgetForm form = new WidgetForm())
                    Application.Run(form);
            }
            catch { return 1; }
            return 0;
        }
    }

    // Headless data dump, compatible with the script version's -Check.
    private static int Check(string provider)
    {
        try
        {
            UsageResult data = provider == "Muse"
                ? MuseQuota.Read(null, DateTimeOffset.Now)
                : CodexUsage.Read(null, null, DateTimeOffset.Now, false);
            JsonValue obj = JsonValue.NewObject();
            obj.Set("Provider", JsonValue.FromString(data.Provider));
            obj.Set("Source", JsonValue.FromString(data.Source));
            obj.Set("Input", JsonValue.FromNumber(data.Input));
            obj.Set("Output", JsonValue.FromNumber(data.Output));
            obj.Set("Events", JsonValue.FromNumber(data.Events));
            obj.Set("MonthInput", JsonValue.FromNumber(data.MonthInput));
            obj.Set("MonthOutput", JsonValue.FromNumber(data.MonthOutput));
            obj.Set("Limits", data.Limits != null
                ? data.Limits.ToJson() : JsonValue.Null());
            obj.Set("Observed", JsonValue.FromString(
                data.Observed.ToString("o", CultureInfo.InvariantCulture)));
            obj.Set("HasData", JsonValue.FromBool(data.HasData));
            if (data.Provider == "Muse")
            {
                obj.Set("IsStale", JsonValue.FromBool(data.IsStale));
                obj.Set("UpdatedAt", data.UpdatedAt.HasValue
                    ? JsonValue.FromNumber(data.UpdatedAt.Value) : JsonValue.Null());
                obj.Set("WeeklyUsedPercent", data.WeeklyUsedPercent.HasValue
                    ? JsonValue.FromNumber(data.WeeklyUsedPercent.Value)
                    : JsonValue.Null());
                obj.Set("WeeklyResetsAt", data.WeeklyResetsAt.HasValue
                    ? JsonValue.FromNumber(data.WeeklyResetsAt.Value)
                    : JsonValue.Null());
                obj.Set("AdditionalTokensRemaining",
                    data.AdditionalTokensRemaining.HasValue
                        ? JsonValue.FromNumber(data.AdditionalTokensRemaining.Value)
                        : JsonValue.Null());
                obj.Set("AdditionalUsedPercent", data.AdditionalUsedPercent.HasValue
                    ? JsonValue.FromNumber(data.AdditionalUsedPercent.Value)
                    : JsonValue.Null());
            }
            Console.WriteLine(obj.ToJson());
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error.Message);
            return 1;
        }
    }
}

internal static class Uninstaller
{
    // Same behaviour as the script version: confirm, remove shortcuts
    // and the uninstall entry, delete the whole install directory
    // (including settings/cache/sync files). The running exe cannot
    // delete itself, so a temp copy finishes the job.
    public static int Run()
    {
        Application.EnableVisualStyles();
        if (MessageBox.Show("请先右键关闭 Quota 小窗。是否卸载？", "Quota",
                MessageBoxButtons.YesNo) != DialogResult.Yes)
            return 0;
        string target = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            QuotaPaths.InstallDirectoryName);
        string programs = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
        foreach (string name in new[] { "Quota.lnk", "Codex Quota.lnk", "GPT quota.lnk" })
        {
            try { File.Delete(Path.Combine(programs, name)); }
            catch { }
        }
        try
        {
            Registry.CurrentUser.DeleteSubKeyTree(
                @"Software\Microsoft\Windows\CurrentVersion\Uninstall\GPTQuota", false);
        }
        catch { }
        try
        {
            string self = Assembly.GetExecutingAssembly().Location;
            string copy = Path.Combine(Path.GetTempPath(),
                "quota-uninstall-" + Guid.NewGuid().ToString("N") + ".exe");
            File.Copy(self, copy, true);
            Process.Start(new ProcessStartInfo(copy,
                "--uninstall-cleanup \"" + target + "\"")
            {
                UseShellExecute = false,
                CreateNoWindow = true
            });
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Quota 卸载失败",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
        return 0;
    }

    public static int Cleanup(string target)
    {
        for (int attempt = 0; attempt < 40; attempt++)
        {
            try
            {
                if (Directory.Exists(target)) Directory.Delete(target, true);
                break;
            }
            catch { Thread.Sleep(500); }
        }
        // Best-effort self-delete of the temp copy.
        try
        {
            string self = Assembly.GetExecutingAssembly().Location;
            Process.Start(new ProcessStartInfo("cmd.exe",
                "/c ping -n 2 127.0.0.1 >nul & del /f /q \"" + self + "\"")
            {
                UseShellExecute = false,
                CreateNoWindow = true
            });
        }
        catch { }
        return 0;
    }
}

internal static class NativeWindow
{
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr handle,
        out uint processId);

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr handle, out NativeRect rect);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr handle,
        StringBuilder className, int maxCount);

    public static IntPtr ForegroundHandle()
    {
        return GetForegroundWindow();
    }

    public static int ProcessId(IntPtr handle)
    {
        uint processId;
        GetWindowThreadProcessId(handle, out processId);
        return (int)processId;
    }

    public static Rectangle Rect(IntPtr handle)
    {
        NativeRect rect;
        if (!GetWindowRect(handle, out rect)) return Rectangle.Empty;
        return Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
    }

    public static string ClassName(IntPtr handle)
    {
        StringBuilder className = new StringBuilder(256);
        if (GetClassName(handle, className, className.Capacity) == 0) return "";
        return className.ToString();
    }
}

// Labels painted with SingleBitPerPixelGridFit: intermediate colors
// would blend with the transparency key and remain visible.
internal sealed class WidgetLabel : Label
{
    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.TextRenderingHint = TextRenderingHint.SingleBitPerPixelGridFit;
        using (SolidBrush brush = new SolidBrush(ForeColor))
            e.Graphics.DrawString(Text, Font, brush, 0f, 1f);
    }
}

internal sealed class WidgetLink : Button
{
    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.Clear(BackColor);
        e.Graphics.TextRenderingHint = TextRenderingHint.SingleBitPerPixelGridFit;
        using (SolidBrush brush = new SolidBrush(ForeColor))
            e.Graphics.DrawString(Text, Font, brush, 0f, 1f);
        if (Focused && ShowFocusCues)
            ControlPaint.DrawFocusRectangle(e.Graphics, ClientRectangle,
                ForeColor, BackColor);
    }
}

internal sealed class QuotaRowControls
{
    public WidgetLabel Caption;
    public Panel Track;
    public Panel Fill;
    public WidgetLabel Reset;
}

internal sealed class WidgetForm : Form
{
    private static readonly Color Accent = Color.FromArgb(19, 153, 87);
    private static readonly Color Red = Color.FromArgb(220, 38, 38);
    private static readonly Color Orange = Color.FromArgb(217, 119, 6);

    private readonly QuotaSettings settings;
    private readonly WidgetLabel heading;
    private readonly WidgetLabel totalLabel;
    private readonly WidgetLabel details;
    private readonly WidgetLabel monthLabel;
    private readonly WidgetLabel monthDetails;
    private readonly WidgetLabel quotaHeading;
    private readonly QuotaRowControls[] quotaRows;
    private readonly WidgetLabel recordLabel;
    private readonly WidgetLink usageLink;
    private readonly NotifyIcon tray;
    private readonly Icon trayIcon;
    private readonly ContextMenuStrip menu;
    private readonly ToolStripMenuItem toggleItem;
    private readonly ToolStripMenuItem autoItem;
    private readonly ToolStripMenuItem codexItem;
    private readonly ToolStripMenuItem museItem;
    private readonly ToolStripMenuItem topMostItem;
    private readonly System.Windows.Forms.Timer timer;

    private string provider = "Codex";
    private string mode = "Auto";
    private string linkAction = "None";
    private IntPtr lastForeground = IntPtr.Zero;
    private bool foregroundFullscreen;
    private string backgroundMode;
    private int refreshGeneration;
    private bool refreshRunning;
    private DateTime nextRefresh = DateTime.MinValue;
    private GuideForm guideForm;
    private UpdateProgressForm updateForm;
    private bool updateRunning;

    public WidgetForm()
    {
        // Title stays 'Quota' in both modes (the installer locates the
        // window by this title, or the pre-rename 'Codex Quota', to
        // close it during an update).
        Text = "Quota";
        ClientSize = new Size(360, 410);
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        settings = QuotaSettingsStore.Load(null);
        TopMost = settings.TopMost;
        StartPosition = FormStartPosition.Manual;
        Rectangle area = Screen.PrimaryScreen.WorkingArea;
        Location = new Point(area.Right - Width - 24, area.Top + 24);
        BackColor = Color.Fuchsia;
        TransparencyKey = BackColor;
        ForeColor = Color.FromArgb(249, 250, 252);
        Font = new Font("Microsoft YaHei UI", 10f);

        heading = NewLabel("Quota  /  Codex 今日 Token", 20, 16, 320, 25, 10f,
            Color.FromArgb(218, 226, 237), FontStyle.Bold);
        heading.Cursor = Cursors.SizeAll;
        Point dragOffset = Point.Empty;
        bool dragging = false;
        heading.MouseDown += delegate(object sender, MouseEventArgs e)
        {
            if (e.Button != MouseButtons.Left) return;
            dragging = true;
            dragOffset = new Point(Cursor.Position.X - Left, Cursor.Position.Y - Top);
            heading.Capture = true;
        };
        heading.MouseMove += delegate(object sender, MouseEventArgs e)
        {
            if (!dragging || e.Button != MouseButtons.Left) return;
            Location = new Point(Cursor.Position.X - dragOffset.X,
                Cursor.Position.Y - dragOffset.Y);
        };
        heading.MouseUp += delegate
        {
            dragging = false;
            heading.Capture = false;
        };

        menu = new ContextMenuStrip();
        toggleItem = new ToolStripMenuItem("隐藏小窗");
        toggleItem.Click += delegate
        {
            if (Visible) Hide();
            else { Show(); Activate(); }
        };
        menu.Items.Add(toggleItem);
        autoItem = new ToolStripMenuItem("自动识别软件");
        autoItem.Checked = true;
        autoItem.Click += delegate { SetProviderMode("Auto"); };
        menu.Items.Add(autoItem);
        codexItem = new ToolStripMenuItem("手动显示 Codex");
        codexItem.Click += delegate { SetProviderMode("Codex"); };
        menu.Items.Add(codexItem);
        museItem = new ToolStripMenuItem("手动显示 Muse");
        museItem.Click += delegate { SetProviderMode("Muse"); };
        menu.Items.Add(museItem);
        ToolStripMenuItem copySyncItem = new ToolStripMenuItem("复制 Muse 同步指令");
        copySyncItem.Click += delegate { CopyMuseSyncPrompt(); };
        menu.Items.Add(copySyncItem);
        ToolStripMenuItem guideItem = new ToolStripMenuItem("使用说明");
        guideItem.Click += delegate { ShowGuide(); };
        menu.Items.Add(guideItem);
        topMostItem = new ToolStripMenuItem("置顶显示");
        topMostItem.Checked = settings.TopMost;
        topMostItem.Click += delegate
        {
            settings.TopMost = !settings.TopMost;
            TopMost = settings.TopMost;
            topMostItem.Checked = settings.TopMost;
            QuotaSettingsStore.Save(settings, null);
            ApplyTheme();
        };
        menu.Items.Add(topMostItem);
        menu.Items.Add(new ToolStripSeparator());
        ToolStripMenuItem updateItem = new ToolStripMenuItem("检查更新");
        updateItem.Click += delegate { CheckForUpdate(true); };
        menu.Items.Add(updateItem);
        ToolStripMenuItem closeItem = new ToolStripMenuItem("退出 Quota");
        closeItem.Click += delegate { Close(); };
        menu.Items.Add(closeItem);
        heading.ContextMenuStrip = menu;

        trayIcon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        tray = new NotifyIcon();
        tray.Icon = trayIcon;
        tray.Text = "Quota";
        tray.ContextMenuStrip = menu;
        tray.MouseDoubleClick += delegate(object sender, MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) toggleItem.PerformClick();
        };

        totalLabel = NewLabel("—", 18, 41, 324, 51, 29f, ForeColor, FontStyle.Bold);
        details = NewLabel("正在读取本机记录…", 20, 97, 320, 26, 10f,
            Color.FromArgb(218, 226, 237), FontStyle.Regular);
        monthLabel = NewLabel("本月累计  —", 20, 133, 320, 30, 13f,
            ForeColor, FontStyle.Bold);
        monthDetails = NewLabel("正在读取本机记录…", 20, 163, 320, 26, 10f,
            Color.FromArgb(218, 226, 237), FontStyle.Regular);
        quotaHeading = NewLabel("Codex 剩余额度", 20, 193, 320, 26, 11f,
            ForeColor, FontStyle.Bold);
        quotaRows = new QuotaRowControls[2];
        int[] tops = { 229, 290 };
        for (int i = 0; i < 2; i++)
        {
            QuotaRowControls row = new QuotaRowControls();
            row.Caption = NewLabel("等待额度记录", 20, tops[i], 320, 23, 10f,
                ForeColor, FontStyle.Regular);
            row.Track = new Panel();
            row.Track.SetBounds(20, tops[i] + 26, 320, 8);
            row.Track.BackColor = Color.FromArgb(219, 230, 223);
            row.Fill = new Panel();
            row.Fill.BackColor = Accent;
            row.Fill.SetBounds(0, 0, 0, 8);
            row.Track.Controls.Add(row.Fill);
            Controls.Add(row.Track);
            row.Reset = NewLabel("", 20, tops[i] + 37, 320, 20, 8f,
                Color.FromArgb(218, 226, 237), FontStyle.Regular);
            quotaRows[i] = row;
        }
        recordLabel = NewLabel("", 20, 355, 320, 19, 8f,
            Color.FromArgb(218, 226, 237), FontStyle.Regular);

        usageLink = new WidgetLink();
        usageLink.Text = "查看 ChatGPT 订阅额度 ↗";
        usageLink.ForeColor = Color.FromArgb(201, 248, 223);
        usageLink.BackColor = TransparencyKey;
        usageLink.FlatStyle = FlatStyle.Flat;
        usageLink.FlatAppearance.BorderSize = 0;
        usageLink.Cursor = Cursors.Hand;
        usageLink.TextAlign = ContentAlignment.MiddleLeft;
        usageLink.SetBounds(20, 378, 320, 24);
        usageLink.Click += delegate
        {
            try
            {
                if (provider == "Codex")
                    Process.Start("https://chatgpt.com/#settings/Usage");
                else if (linkAction == "CopySyncPrompt")
                    CopyMuseSyncPrompt();
            }
            catch { }
        };
        Controls.Add(usageLink);

        VisibleChanged += delegate
        {
            toggleItem.Text = Visible ? "隐藏小窗" : "显示小窗";
        };
        FormClosed += delegate
        {
            tray.Visible = false;
            tray.Dispose();
            if (trayIcon != null) trayIcon.Dispose();
            timer.Dispose();
            menu.Dispose();
        };

        timer = new System.Windows.Forms.Timer();
        timer.Interval = 750;
        timer.Tick += OnTick;

        ApplyTheme();
        Shown += delegate
        {
            tray.Visible = true;
            timer.Start();
            if (QuotaSettingsStore.IsFirstRun(null)) ShowGuide();
            CheckForUpdate(false);
        };
    }

    private WidgetLabel NewLabel(string caption, int x, int y, int width,
        int height, float size, Color color, FontStyle style)
    {
        WidgetLabel label = new WidgetLabel();
        label.Text = caption;
        label.SetBounds(x, y, width, height);
        label.Font = new Font("Microsoft YaHei UI", size, style);
        label.ForeColor = color;
        Controls.Add(label);
        return label;
    }

    // Transparent normally; deep blue panel only while pinned over a
    // fullscreen app. Switching the TransparencyKey off before painting
    // the blue background (and back on after restoring Fuchsia) avoids
    // magenta fringes.
    private void ApplyTheme()
    {
        WidgetTheme theme = ProviderDetection.Theme(settings.TopMost,
            foregroundFullscreen);
        if (backgroundMode == theme.Mode) return;
        backgroundMode = theme.Mode;
        Color textColor = ColorTranslator.FromHtml(theme.Text);
        Color mutedColor = ColorTranslator.FromHtml(theme.Muted);
        if (theme.Mode == "Blue")
        {
            TransparencyKey = Color.Empty;
            BackColor = ColorTranslator.FromHtml(theme.Background);
            usageLink.BackColor = BackColor;
        }
        else
        {
            BackColor = Color.Fuchsia;
            TransparencyKey = BackColor;
            usageLink.BackColor = BackColor;
        }
        ForeColor = textColor;
        heading.ForeColor = mutedColor;
        details.ForeColor = mutedColor;
        monthDetails.ForeColor = mutedColor;
        recordLabel.ForeColor = mutedColor;
        totalLabel.ForeColor = textColor;
        monthLabel.ForeColor = textColor;
        quotaHeading.ForeColor = textColor;
        foreach (QuotaRowControls row in quotaRows)
        {
            row.Caption.ForeColor = textColor;
            row.Reset.ForeColor = mutedColor;
            row.Track.BackColor = ColorTranslator.FromHtml(theme.Track);
        }
        usageLink.ForeColor = ColorTranslator.FromHtml(theme.Link);
        Invalidate(true);
        Update();
    }

    // Runs on the existing 750 ms tick: a fullscreen enter/exit keeps
    // the same window handle, so the rectangle is checked every tick
    // while process detection stays handle-gated.
    private void UpdateForegroundFullscreen(IntPtr handle)
    {
        bool fullscreen = false;
        try
        {
            if (handle != IntPtr.Zero && handle != Handle)
            {
                string className = NativeWindow.ClassName(handle);
                if (className != "Progman" && className != "WorkerW" &&
                    className != "Shell_TrayWnd" &&
                    className != "Shell_SecondaryTrayWnd")
                {
                    Rectangle rect = NativeWindow.Rect(handle);
                    Rectangle bounds = Screen.FromHandle(handle).Bounds;
                    fullscreen = ProviderDetection.IsFullscreenRect(
                        new RectEdges(rect.Left, rect.Top, rect.Right, rect.Bottom),
                        new RectEdges(bounds.Left, bounds.Top, bounds.Right,
                            bounds.Bottom));
                }
            }
        }
        catch { fullscreen = false; }
        if (fullscreen != foregroundFullscreen)
        {
            foregroundFullscreen = fullscreen;
            ApplyTheme();
        }
    }

    private void OnTick(object sender, EventArgs e)
    {
        try
        {
            IntPtr handle = NativeWindow.ForegroundHandle();
            UpdateForegroundFullscreen(handle);
            if (mode == "Auto" && handle != IntPtr.Zero &&
                handle != lastForeground)
            {
                lastForeground = handle;
                int pid = NativeWindow.ProcessId(handle);
                if (pid > 0 && pid != Process.GetCurrentProcess().Id)
                {
                    try
                    {
                        using (Process process = Process.GetProcessById(pid))
                        {
                            string path = null;
                            try { path = process.MainModule.FileName; }
                            catch { }
                            string detected = ProviderDetection.ForProcess(
                                process.ProcessName, path);
                            if (detected != null) SwitchProvider(detected);
                        }
                    }
                    catch { }
                }
            }
        }
        catch { }

        if (!refreshRunning && DateTime.Now >= nextRefresh)
            StartRefresh();
    }

    private void StartRefresh()
    {
        refreshRunning = true;
        int generation = ++refreshGeneration;
        string refreshProvider = provider;
        Thread worker = new Thread(delegate()
        {
            UsageResult data = null;
            Exception error = null;
            try
            {
                data = refreshProvider == "Muse"
                    ? MuseQuota.Read(null, DateTimeOffset.Now)
                    : CodexUsage.Read(null, null, DateTimeOffset.Now, false);
            }
            catch (Exception ex) { error = ex; }
            try
            {
                BeginInvoke(new MethodInvoker(delegate
                {
                    refreshRunning = false;
                    // A result from before a provider switch must never
                    // overwrite the new provider's display.
                    if (generation != refreshGeneration ||
                        refreshProvider != provider)
                    {
                        nextRefresh = DateTime.MinValue;
                        return;
                    }
                    if (error != null || data == null)
                    {
                        details.Text = "读取用量失败，稍后自动重试。";
                    }
                    else if (data.Provider == "Muse")
                    {
                        ApplyMuseDisplay(data);
                    }
                    else
                    {
                        ApplyCodexDisplay(data);
                    }
                    nextRefresh = DateTime.Now.AddSeconds(60);
                }));
            }
            catch { refreshRunning = false; }
        });
        worker.IsBackground = true;
        worker.Start();
    }

    private void ApplyCodexDisplay(UsageResult data)
    {
        heading.Text = "Quota  /  Codex 今日 Token";
        quotaHeading.Text = "Codex 剩余额度";
        totalLabel.Text = "—";
        details.Text = "今天暂无本机 token 记录";
        if (data.Events > 0)
        {
            totalLabel.Text = (data.Input + data.Output)
                .ToString("N0", CultureInfo.InvariantCulture);
            details.Text = string.Format(CultureInfo.InvariantCulture,
                "输入 {0:N0}   ·   输出 {1:N0}", data.Input, data.Output);
        }
        monthLabel.Text = "本月累计  " + (data.MonthInput + data.MonthOutput)
            .ToString("N0", CultureInfo.InvariantCulture);
        monthDetails.Text = string.Format(CultureInfo.InvariantCulture,
            "输入 {0:N0}   ·   输出 {1:N0}", data.MonthInput, data.MonthOutput);
        System.Collections.Generic.List<QuotaLimitWindow> limits =
            QuotaFormat.SortLimits(data.Limits);
        for (int i = 0; i < quotaRows.Length; i++)
        {
            QuotaRowDisplay row = i < limits.Count
                ? QuotaFormat.QuotaRow(limits[i], DateTimeOffset.Now) : null;
            if (row == null)
                SetRowDisplay(quotaRows[i], "暂无额度记录", "", null, "Green", false);
            else
                SetRowDisplay(quotaRows[i], row.Caption, row.ResetText,
                    row.Remaining, row.ColorName, row.IsExpired);
        }
        recordLabel.Text = "额度暂不可用，请先在本机登录 Codex";
        if (data.Limits != null)
        {
            string origin = data.Source == "Account" ? "账号刷新" : "本机日志";
            recordLabel.Text = origin + " · " + data.Observed.ToLocalTime()
                .ToString("MM-dd HH:mm", CultureInfo.InvariantCulture);
        }
        usageLink.Text = "查看 ChatGPT 订阅额度 ↗";
        usageLink.Cursor = Cursors.Hand;
        linkAction = "None";
    }

    private void ApplyMuseDisplay(UsageResult data)
    {
        MuseDisplay display = MuseQuota.Display(data, DateTimeOffset.Now);
        heading.Text = display.Heading;
        quotaHeading.Text = display.QuotaHeading;
        totalLabel.Text = display.TotalText;
        details.Text = display.DetailsText;
        monthLabel.Text = display.MonthLabel;
        monthDetails.Text = display.MonthDetails;
        SetRowDisplay(quotaRows[0], display.WeeklyCaption,
            display.WeeklyResetText, display.WeeklyRemaining,
            display.WeeklyColorName, display.WeeklyExpired);
        SetRowDisplay(quotaRows[1], display.AdditionalCaption,
            display.AdditionalResetText, display.AdditionalRemaining,
            display.AdditionalColorName, false);
        recordLabel.Text = display.RecordText;
        usageLink.Text = display.LinkText;
        linkAction = display.LinkAction;
        usageLink.Cursor = display.LinkAction == "CopySyncPrompt"
            ? Cursors.Hand : Cursors.Default;
    }

    private void SetRowDisplay(QuotaRowControls row, string caption,
        string resetText, double? remaining, string colorName, bool expired)
    {
        row.Caption.Text = caption;
        row.Reset.Text = resetText;
        row.Fill.BackColor = colorName == "Red" ? Red
            : colorName == "Orange" ? Orange : Accent;
        row.Fill.Width = 0;
        if (!expired && remaining.HasValue)
            row.Fill.Width = (int)Math.Round(
                row.Track.ClientSize.Width * remaining.Value / 100.0);
    }

    private void ClearProviderDisplay(string newProvider)
    {
        tray.Text = "Quota";
        totalLabel.Text = "—";
        recordLabel.Text = "";
        if (newProvider == "Muse")
        {
            heading.Text = "Quota  /  Muse 本周额度";
            quotaHeading.Text = "Muse 剩余额度";
            details.Text = "正在读取 Muse 额度…";
            monthLabel.Text = "额外 Token  —";
            monthDetails.Text = "正在读取…";
            SetRowDisplay(quotaRows[0], "等待额度记录", "", null, "Green", false);
            SetRowDisplay(quotaRows[1], "额外 Token  ·  等待记录", "",
                null, "Green", false);
            usageLink.Text = "点此复制同步指令，粘贴给你的 Muse";
            usageLink.Cursor = Cursors.Hand;
            linkAction = "CopySyncPrompt";
        }
        else
        {
            heading.Text = "Quota  /  Codex 今日 Token";
            quotaHeading.Text = "Codex 剩余额度";
            details.Text = "正在读取本机记录…";
            monthLabel.Text = "本月累计  —";
            monthDetails.Text = "正在读取本机记录…";
            SetRowDisplay(quotaRows[0], "等待额度记录", "", null, "Green", false);
            SetRowDisplay(quotaRows[1], "等待额度记录", "", null, "Green", false);
            usageLink.Text = "查看 ChatGPT 订阅额度 ↗";
            usageLink.Cursor = Cursors.Hand;
            linkAction = "None";
        }
    }

    private void SwitchProvider(string newProvider)
    {
        if (provider == newProvider) return;
        provider = newProvider;
        ClearProviderDisplay(newProvider);
        refreshGeneration++; // discard any in-flight result
        nextRefresh = DateTime.MinValue;
    }

    private void SetProviderMode(string newMode)
    {
        mode = newMode;
        autoItem.Checked = mode == "Auto";
        codexItem.Checked = mode == "Codex";
        museItem.Checked = mode == "Muse";
        if (mode == "Auto")
        {
            // Re-detect on the next tick even if the foreground window
            // has not changed since manual mode was chosen.
            lastForeground = IntPtr.Zero;
        }
        else SwitchProvider(mode);
    }

    internal bool CopyMuseSyncPrompt()
    {
        // Clipboard needs the STA UI thread, which click handlers run
        // on; another app may hold the clipboard briefly, so retry once.
        try
        {
            try { Clipboard.SetText(QuotaText.MuseSyncPrompt); }
            catch
            {
                Thread.Sleep(150);
                Clipboard.SetText(QuotaText.MuseSyncPrompt);
            }
            if (provider == "Muse")
                usageLink.Text = "已复制，去 Muse 粘贴发送并允许写入";
            tray.ShowBalloonTip(3000, "Quota",
                "同步指令已复制，去 Muse 粘贴发送并允许写入",
                ToolTipIcon.Info);
            return true;
        }
        catch
        {
            if (provider == "Muse")
                usageLink.Text = "复制失败，请再点一次重试";
            tray.ShowBalloonTip(3000, "Quota", "复制失败，请再试一次",
                ToolTipIcon.Warning);
            return false;
        }
    }

    private void ShowGuide()
    {
        // Non-modal singleton: the widget keeps showing and refreshing
        // behind it.
        if (guideForm != null && !guideForm.IsDisposed)
        {
            guideForm.Activate();
            return;
        }
        guideForm = new GuideForm(this, delegate
        {
            settings.FirstRunDone = true;
            QuotaSettingsStore.Save(settings, null);
            guideForm = null;
        });
        guideForm.Show();
        guideForm.Activate();
    }

    // ---- Online update with progress ----

    private void CheckForUpdate(bool interactive)
    {
        if (updateRunning) return;
        updateRunning = true;
        Thread worker = new Thread(delegate()
        {
            string stage = "check";
            try
            {
                ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
                string releaseJson = DownloadString(UpdateLogic.ReleaseApiUrl);
                JsonValue release;
                if (!JsonValue.TryParse(releaseJson, out release) ||
                    release == null || !release.IsObject)
                    throw new InvalidDataException("更新信息读取失败。");
                JsonValue tag = release.Get("tag_name");
                string tagName = tag != null && tag.IsString ? tag.String : "";
                if (!UpdateLogic.IsNewer(QuotaVersion.Current, tagName))
                {
                    FinishUpdateCheck(interactive, "已经是最新版本。", false);
                    return;
                }
                string setupUrl = null;
                string checksumUrl = null;
                JsonValue assets = release.Get("assets");
                if (assets != null && assets.IsArray)
                {
                    foreach (JsonValue asset in assets.Items)
                    {
                        JsonValue name = asset.Get("name");
                        JsonValue url = asset.Get("browser_download_url");
                        if (name == null || !name.IsString ||
                            url == null || !url.IsString)
                            continue;
                        if (name.String == UpdateLogic.SetupAssetName)
                            setupUrl = url.String;
                        if (name.String == UpdateLogic.ChecksumAssetName)
                            checksumUrl = url.String;
                    }
                }
                if (setupUrl == null || checksumUrl == null)
                    throw new InvalidDataException("此版本缺少完整的安装文件。");

                Version nextVersion;
                UpdateLogic.TryParseVersion(tagName, out nextVersion);
                bool confirmed = false;
                InvokeOnUi(delegate
                {
                    confirmed = MessageBox.Show(
                        "发现新版本 " + nextVersion + "，是否下载安装？",
                        "Quota", MessageBoxButtons.YesNo,
                        MessageBoxIcon.Information) == DialogResult.Yes;
                    if (confirmed)
                    {
                        updateForm = new UpdateProgressForm();
                        updateForm.Show();
                        updateForm.Activate();
                    }
                });
                if (!confirmed)
                {
                    updateRunning = false;
                    return;
                }

                string tempDir = Path.Combine(Path.GetTempPath(),
                    "GPT-quota-update-" + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(tempDir);
                try
                {
                    stage = "download";
                    string installer = Path.Combine(tempDir,
                        UpdateLogic.SetupAssetName);
                    DownloadFileWithProgress(setupUrl, installer);
                    string manifest = DownloadString(checksumUrl);
                    stage = "verify";
                    ReportUpdateStage(UpdateLogic.VerifyStageText, -1);
                    string expected = UpdateLogic.ExpectedChecksum(manifest,
                        UpdateLogic.SetupAssetName);
                    string actual = Sha256Hex(installer);
                    if (expected == null || actual != expected)
                        throw new InvalidDataException("checksum mismatch");
                    stage = "install";
                    ReportUpdateStage(UpdateLogic.InstallStageText, -1);
                    // The installer waits for this process to exit (mutex),
                    // overwrites the install directory, and relaunches.
                    // Portable copies update into the installed location,
                    // same as the script version.
                    Process.Start(new ProcessStartInfo(installer, "--silent")
                    {
                        UseShellExecute = false,
                        CreateNoWindow = true
                    });
                    ReportUpdateStage(UpdateLogic.RestartStageText, 100);
                    Thread.Sleep(600);
                    InvokeOnUi(delegate { Close(); });
                }
                finally
                {
                    // The installer may still be reading itself from the
                    // temp directory; leave cleanup to the OS temp sweep
                    // when deletion fails.
                    try { Directory.Delete(tempDir, true); }
                    catch { }
                }
            }
            catch (Exception error)
            {
                string failure = UpdateLogic.FailureText(stage, error);
                InvokeOnUi(delegate
                {
                    if (updateForm != null && !updateForm.IsDisposed)
                        updateForm.ShowFailure(failure);
                    else if (interactive)
                        MessageBox.Show(failure, "Quota 更新",
                            MessageBoxButtons.OK, MessageBoxIcon.Warning);
                });
                updateRunning = false;
            }
        });
        worker.IsBackground = true;
        worker.Start();
    }

    private void FinishUpdateCheck(bool interactive, string message, bool isError)
    {
        updateRunning = false;
        if (!interactive) return;
        InvokeOnUi(delegate
        {
            MessageBox.Show(message, "Quota", MessageBoxButtons.OK,
                isError ? MessageBoxIcon.Warning : MessageBoxIcon.Information);
        });
    }

    private void InvokeOnUi(MethodInvoker action)
    {
        try
        {
            if (InvokeRequired) Invoke(action);
            else action();
        }
        catch { }
    }

    private void ReportUpdateStage(string text, int percent)
    {
        try
        {
            BeginInvoke(new MethodInvoker(delegate
            {
                if (updateForm != null && !updateForm.IsDisposed)
                    updateForm.SetStage(text, percent);
            }));
        }
        catch { }
    }

    private static HttpWebRequest NewRequest(string url)
    {
        HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
        request.UserAgent = "GPT-quota";
        request.Accept = "application/vnd.github+json";
        request.Timeout = 30000;
        return request;
    }

    private static string DownloadString(string url)
    {
        using (HttpWebResponse response =
            (HttpWebResponse)NewRequest(url).GetResponse())
        using (Stream stream = response.GetResponseStream())
        using (StreamReader reader = new StreamReader(stream, Encoding.UTF8))
            return reader.ReadToEnd();
    }

    private void DownloadFileWithProgress(string url, string destination)
    {
        HttpWebRequest request = NewRequest(url);
        request.Timeout = 120000;
        using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
        using (Stream input = response.GetResponseStream())
        using (FileStream output = File.Create(destination))
        {
            long total = response.ContentLength;
            long downloaded = 0;
            byte[] buffer = new byte[65536];
            int read;
            DateTime lastReport = DateTime.MinValue;
            while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
            {
                output.Write(buffer, 0, read);
                downloaded += read;
                if ((DateTime.Now - lastReport).TotalMilliseconds >= 100)
                {
                    lastReport = DateTime.Now;
                    ReportUpdateStage(
                        UpdateLogic.DownloadStageText(downloaded, total),
                        UpdateLogic.DownloadPercent(downloaded, total));
                }
            }
            ReportUpdateStage(
                UpdateLogic.DownloadStageText(downloaded, total),
                UpdateLogic.DownloadPercent(downloaded, total));
        }
    }

    private static string Sha256Hex(string path)
    {
        using (SHA256 sha = SHA256.Create())
        using (FileStream stream = File.OpenRead(path))
        {
            byte[] hash = sha.ComputeHash(stream);
            StringBuilder sb = new StringBuilder(hash.Length * 2);
            foreach (byte b in hash)
                sb.Append(b.ToString("x2", CultureInfo.InvariantCulture));
            return sb.ToString();
        }
    }
}

// First-run guide. Layout uses docking, wrapping, and auto-scroll so
// text is never clipped at 100%/125%/150% DPI (the script version had
// a fixed-size label that cut off the right edge).
internal sealed class GuideForm : Form
{
    public GuideForm(WidgetForm owner, Action onClosed)
    {
        Text = "Quota 使用说明";
        ClientSize = new Size(560, 600);
        StartPosition = FormStartPosition.CenterScreen;
        MinimizeBox = false;
        MaximizeBox = false;
        AutoScaleMode = AutoScaleMode.Dpi;
        Font = new Font("Microsoft YaHei UI", 10f);

        Panel scrollPanel = new Panel();
        scrollPanel.Dock = DockStyle.Fill;
        scrollPanel.AutoScroll = true;
        scrollPanel.Padding = new Padding(24, 20, 24, 12);

        Label label = new Label();
        label.Text = QuotaText.GuideText;
        label.AutoSize = true;
        label.MaximumSize = new Size(500, 0);
        label.Location = new Point(24, 20);
        scrollPanel.Controls.Add(label);

        Panel buttonPanel = new Panel();
        buttonPanel.Dock = DockStyle.Bottom;
        buttonPanel.Height = 72;

        Button copyButton = new Button();
        copyButton.Text = "复制 Muse 同步指令";
        copyButton.SetBounds(24, 14, 230, 44);
        copyButton.Anchor = AnchorStyles.Left | AnchorStyles.Top;
        copyButton.Click += delegate
        {
            if (owner.CopyMuseSyncPrompt())
                copyButton.Text = "已复制，去 Muse 粘贴";
        };
        buttonPanel.Controls.Add(copyButton);

        Button okButton = new Button();
        okButton.Text = "知道了";
        okButton.SetBounds(560 - 24 - 130, 14, 130, 44);
        okButton.Anchor = AnchorStyles.Right | AnchorStyles.Top;
        okButton.Click += delegate { Close(); };
        buttonPanel.Controls.Add(okButton);

        Controls.Add(scrollPanel);
        Controls.Add(buttonPanel);
        AcceptButton = okButton;
        FormClosed += delegate { if (onClosed != null) onClosed(); };
    }
}

// Update progress: download percent + size, verify, install, restart.
// The close button stays disabled while work is in flight so the user
// cannot strand a half-finished update; on failure it shows the reason
// in plain words and enables closing, and the widget keeps running.
internal sealed class UpdateProgressForm : Form
{
    private readonly Label stageLabel;
    private readonly ProgressBar progressBar;
    private readonly Button closeButton;
    private bool busy = true;

    public UpdateProgressForm()
    {
        Text = "Quota 正在更新";
        ClientSize = new Size(420, 170);
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MinimizeBox = false;
        MaximizeBox = false;
        AutoScaleMode = AutoScaleMode.Dpi;
        BackColor = ColorTranslator.FromHtml("#0F3568");
        ForeColor = Color.FromArgb(249, 250, 252);
        Font = new Font("Microsoft YaHei UI", 10f);
        TopMost = true;

        stageLabel = new Label();
        stageLabel.Text = "正在下载更新…";
        stageLabel.SetBounds(24, 22, 372, 52);
        stageLabel.AutoSize = false;
        Controls.Add(stageLabel);

        progressBar = new ProgressBar();
        progressBar.SetBounds(24, 82, 372, 18);
        progressBar.Minimum = 0;
        progressBar.Maximum = 100;
        progressBar.Style = ProgressBarStyle.Marquee;
        Controls.Add(progressBar);

        closeButton = new Button();
        closeButton.Text = "关闭";
        closeButton.SetBounds(420 - 24 - 110, 116, 110, 38);
        closeButton.Enabled = false;
        closeButton.Click += delegate { Close(); };
        Controls.Add(closeButton);

        FormClosing += delegate(object sender, FormClosingEventArgs e)
        {
            if (busy) e.Cancel = true;
        };
    }

    public void SetStage(string text, int percent)
    {
        stageLabel.Text = text;
        if (percent >= 0)
        {
            progressBar.Style = ProgressBarStyle.Continuous;
            progressBar.Value = Math.Min(100, Math.Max(0, percent));
        }
        else
        {
            progressBar.Style = ProgressBarStyle.Marquee;
        }
    }

    public void ShowFailure(string message)
    {
        busy = false;
        Text = "Quota 更新失败";
        stageLabel.Text = message;
        progressBar.Style = ProgressBarStyle.Continuous;
        progressBar.Value = 0;
        closeButton.Enabled = true;
        Activate();
    }
}
