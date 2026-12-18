param([switch]$Check, [string]$Provider = 'Codex')
. (Join-Path $PSScriptRoot 'QuotaCore.ps1')

if ($Check) { Read-Usage -Provider $Provider | ConvertTo-Json -Depth 6; return }

$mutex = [Threading.Mutex]::new($false, 'Local\GPTQuota')
if (!$mutex.WaitOne(0)) { $mutex.Dispose(); return }
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -ReferencedAssemblies System.Windows.Forms.dll,System.Drawing.dll -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class ForegroundWindow
{
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint processId);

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
    private static extern int GetClassName(IntPtr handle, System.Text.StringBuilder className, int maxCount);

    public static IntPtr GetHandle()
    {
        return GetForegroundWindow();
    }

    public static int GetProcessId(IntPtr handle)
    {
        uint processId;
        GetWindowThreadProcessId(handle, out processId);
        return (int)processId;
    }

    public static Rectangle GetRect(IntPtr handle)
    {
        NativeRect rect;
        if (!GetWindowRect(handle, out rect)) return Rectangle.Empty;
        return Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
    }

    public static string GetClassName(IntPtr handle)
    {
        var className = new System.Text.StringBuilder(256);
        if (GetClassName(handle, className, className.Capacity) == 0) return "";
        return className.ToString();
    }
}

public static class WidgetText
{
    public static void Draw(PaintEventArgs e, Control control, Color color)
    {
        // Intermediate colors would blend with the transparency key and remain visible.
        e.Graphics.TextRenderingHint = TextRenderingHint.SingleBitPerPixelGridFit;
        using (var brush = new SolidBrush(color))
            e.Graphics.DrawString(control.Text, control.Font, brush, 0f, 1f);
    }
}

public sealed class WidgetLabel : Label
{
    protected override void OnPaint(PaintEventArgs e)
    {
        WidgetText.Draw(e, this, ForeColor);
    }
}

public sealed class WidgetLink : Button
{
    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.Clear(BackColor);
        WidgetText.Draw(e, this, ForeColor);
        if (Focused && ShowFocusCues)
            ControlPaint.DrawFocusRectangle(e.Graphics, ClientRectangle, ForeColor, BackColor);
    }
}
"@
    $window = New-Object Windows.Forms.Form
    # Title stays 'Quota' in both modes: Update.ps1 locates the window by
    # this title (or the pre-rename 'Codex Quota') to close it during an
    # update. Only the heading label switches between Codex and Muse.
    $window.Text = 'Quota'
    $window.ClientSize = [Drawing.Size]::new(360, 410)
    $window.FormBorderStyle = 'None'
    $window.ShowInTaskbar = $false
    $settings = Get-QuotaSettings
    $window.TopMost = [bool]$settings.TopMost
    $window.StartPosition = 'Manual'
    $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $window.Location = [Drawing.Point]::new(($area.Right - $window.Width - 24), ($area.Top + 24))
    $window.BackColor = [Drawing.Color]::Fuchsia
    $window.TransparencyKey = $window.BackColor
    $window.ForeColor = [Drawing.Color]::FromArgb(249, 250, 252)
    $window.Font = [Drawing.Font]::new('Microsoft YaHei UI', 10)

    $accent = [Drawing.Color]::FromArgb(19, 153, 87)
    $muted = [Drawing.Color]::FromArgb(218, 226, 237)
    $state = @{
        Worker = $null
        WorkerProvider = $null
        NextRefresh = [datetime]::MinValue
        Provider = 'Codex'
        Mode = 'Auto'
        LastForeground = [IntPtr]::Zero
        LinkAction = 'None'
        ForegroundFullscreen = $false
        BackgroundMode = $null
    }
    function New-WidgetLabel($caption, $x, $y, $width, $height, $size, $color, $style = 'Regular') {
        $label = [WidgetLabel]::new()
        $label.Text = $caption
        $label.SetBounds($x, $y, $width, $height)
        $label.Font = [Drawing.Font]::new('Microsoft YaHei UI', [single]$size, [Drawing.FontStyle]$style)
        $label.ForeColor = $color
        $window.Controls.Add($label)
        $label
    }

    $heading = New-WidgetLabel 'Quota  /  Codex 今日 Token' 20 16 320 25 10 $muted Bold
    $heading.Cursor = [Windows.Forms.Cursors]::SizeAll
    $drag = @{ Offset = [Drawing.Size]::Empty }
    $heading.Add_MouseDown({
        param($sender, $event)
        if ($event.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
        $cursor = [Windows.Forms.Cursor]::Position
        $drag.Offset = [Drawing.Size]::new(($cursor.X - $window.Left), ($cursor.Y - $window.Top))
        $sender.Capture = $true
    })
    $heading.Add_MouseMove({
        param($sender, $event)
        if (!$sender.Capture -or $event.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
        $window.Location = [Drawing.Point]::Subtract([Windows.Forms.Cursor]::Position, $drag.Offset)
    })
    $heading.Add_MouseUp({ param($sender, $event) $sender.Capture = $false })

    $widgetMenu = [Windows.Forms.ContextMenuStrip]::new()
    $toggleItem = $widgetMenu.Items.Add('隐藏小窗')
    $toggleItem.Add_Click({
        if ($window.Visible) {
            $window.Hide()
        } else {
            $window.Show()
            $window.Activate()
        }
    })
    $window.Add_VisibleChanged({
        $toggleItem.Text = if ($window.Visible) { '隐藏小窗' } else { '显示小窗' }
    })
    $autoItem = $widgetMenu.Items.Add('自动识别软件')
    $autoItem.Checked = $true
    $autoItem.Add_Click({ Set-ProviderMode 'Auto' })
    $codexItem = $widgetMenu.Items.Add('手动显示 Codex')
    $codexItem.Add_Click({ Set-ProviderMode 'Codex' })
    $museItem = $widgetMenu.Items.Add('手动显示 Muse')
    $museItem.Add_Click({ Set-ProviderMode 'Muse' })
    $copySyncItem = $widgetMenu.Items.Add('复制 Muse 同步指令')
    $copySyncItem.Add_Click({ Copy-MuseSyncPrompt })
    $guideItem = $widgetMenu.Items.Add('使用说明')
    $guideItem.Add_Click({ Show-QuotaGuide })
    $topMostItem = $widgetMenu.Items.Add('置顶显示')
    $topMostItem.Checked = [bool]$settings.TopMost
    $topMostItem.Add_Click({
        $settings.TopMost = !$settings.TopMost
        $window.TopMost = [bool]$settings.TopMost
        $topMostItem.Checked = [bool]$settings.TopMost
        $null = Save-QuotaSettings $settings
        Apply-WidgetTheme
    })
    $null = $widgetMenu.Items.Add('-')
    $updateItem = $widgetMenu.Items.Add('检查更新')
    $updateItem.Add_Click({
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'Update.ps1') + '" -Interactive')
    })
    $closeItem = $widgetMenu.Items.Add('退出 Quota')
    $closeItem.Add_Click({ $window.Close() })
    $heading.ContextMenuStrip = $widgetMenu

    $trayIcon = [Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSScriptRoot 'GPT quota.exe'))
    $tray = [Windows.Forms.NotifyIcon]::new()
    $tray.Icon = $trayIcon
    $tray.Text = 'Quota'
    $tray.ContextMenuStrip = $widgetMenu
    $tray.Add_MouseDoubleClick({
        param($sender, $event)
        if ($event.Button -eq [Windows.Forms.MouseButtons]::Left) { $toggleItem.PerformClick() }
    })
    $totalLabel = New-WidgetLabel '—' 18 41 324 51 29 $window.ForeColor Bold
    $details = New-WidgetLabel '正在读取本机记录…' 20 97 320 26 10 $muted
    $monthLabel = New-WidgetLabel '本月累计  —' 20 133 320 30 13 $window.ForeColor Bold
    $monthDetails = New-WidgetLabel '正在读取本机记录…' 20 163 320 26 10 $muted
    $quotaHeading = New-WidgetLabel 'Codex 剩余额度' 20 193 320 26 11 $window.ForeColor Bold
    $quotaRows = foreach ($top in 229, 290) {
        $caption = New-WidgetLabel '等待额度记录' 20 $top 320 23 10 $window.ForeColor
        $track = [Windows.Forms.Panel]::new()
        $track.SetBounds(20, ($top + 26), 320, 8)
        $track.BackColor = [Drawing.Color]::FromArgb(219, 230, 223)
        $fill = [Windows.Forms.Panel]::new()
        $fill.BackColor = $accent
        $fill.SetBounds(0, 0, 0, 8)
        $track.Controls.Add($fill)
        $window.Controls.Add($track)
        $resetLabel = New-WidgetLabel '' 20 ($top + 37) 320 20 8 $muted
        [pscustomobject]@{ Caption = $caption; Track = $track; Fill = $fill; Reset = $resetLabel }
    }
    $recordLabel = New-WidgetLabel '' 20 355 320 19 8 $muted
    $scriptPath = $PSCommandPath

    $usageLink = [WidgetLink]::new()
    $usageLink.Text = '查看 ChatGPT 订阅额度 ↗'
    $usageLink.ForeColor = [Drawing.Color]::FromArgb(201, 248, 223)
    $usageLink.BackColor = $window.TransparencyKey
    $usageLink.FlatStyle = 'Flat'
    $usageLink.Cursor = [Windows.Forms.Cursors]::Hand
    $usageLink.SetBounds(20, 378, 320, 24)
    $usageLink.Add_Click({
        if ($state.Provider -eq 'Codex') {
            Start-Process 'https://chatgpt.com/#settings/Usage'
        } elseif ($state.LinkAction -eq 'CopySyncPrompt') {
            Copy-MuseSyncPrompt
        }
    })
    $window.Controls.Add($usageLink)

    function ConvertTo-WidgetColor {
        param([string]$Hex)
        [Drawing.ColorTranslator]::FromHtml($Hex)
    }

    # Transparent normally; deep blue panel only while pinned over a
    # fullscreen app (see Get-WidgetTheme). Switching the
    # TransparencyKey off before painting the blue background (and back
    # on after restoring Fuchsia) avoids magenta fringes.
    function Apply-WidgetTheme {
        $theme = Get-WidgetTheme ([bool]$settings.TopMost) ([bool]$state.ForegroundFullscreen)
        if ($state.BackgroundMode -eq $theme.Mode) { return }
        $state.BackgroundMode = $theme.Mode
        $textColor = ConvertTo-WidgetColor $theme.Text
        $mutedColor = ConvertTo-WidgetColor $theme.Muted
        if ($theme.Mode -eq 'Blue') {
            $window.TransparencyKey = [Drawing.Color]::Empty
            $window.BackColor = ConvertTo-WidgetColor $theme.Background
            $usageLink.BackColor = $window.BackColor
        } else {
            $window.BackColor = [Drawing.Color]::Fuchsia
            $window.TransparencyKey = $window.BackColor
            $usageLink.BackColor = $window.BackColor
        }
        $window.ForeColor = $textColor
        foreach ($label in $heading, $details, $monthDetails, $recordLabel) {
            $label.ForeColor = $mutedColor
        }
        foreach ($label in $totalLabel, $monthLabel, $quotaHeading) {
            $label.ForeColor = $textColor
        }
        foreach ($row in $quotaRows) {
            $row.Caption.ForeColor = $textColor
            $row.Reset.ForeColor = $mutedColor
            $row.Track.BackColor = ConvertTo-WidgetColor $theme.Track
        }
        $usageLink.ForeColor = ConvertTo-WidgetColor $theme.Link
        $window.Invalidate($true)
        $window.Update()
    }

    # Runs on the existing 750 ms tick (no extra polling): a fullscreen
    # enter/exit keeps the same window handle, so the rectangle is
    # checked every tick while process detection stays handle-gated.
    function Update-ForegroundFullscreen {
        param([IntPtr]$Handle)
        $fullscreen = $false
        try {
            if ($Handle -ne [IntPtr]::Zero -and $Handle -ne $window.Handle) {
                $className = [ForegroundWindow]::GetClassName($Handle)
                if ($className -notin 'Progman', 'WorkerW', 'Shell_TrayWnd', 'Shell_SecondaryTrayWnd') {
                    $rect = [ForegroundWindow]::GetRect($Handle)
                    $bounds = [Windows.Forms.Screen]::FromHandle($Handle).Bounds
                    $fullscreen = Test-FullscreenRect `
                        @{ Left = $rect.Left; Top = $rect.Top; Right = $rect.Right; Bottom = $rect.Bottom } `
                        @{ Left = $bounds.Left; Top = $bounds.Top; Right = $bounds.Right; Bottom = $bounds.Bottom }
                }
            }
        } catch { $fullscreen = $false }
        if ($fullscreen -ne $state.ForegroundFullscreen) {
            $state.ForegroundFullscreen = $fullscreen
            Apply-WidgetTheme
        }
    }

    function Update-ProviderMenuChecks {
        $autoItem.Checked = ($state.Mode -eq 'Auto')
        $codexItem.Checked = ($state.Mode -eq 'Codex')
        $museItem.Checked = ($state.Mode -eq 'Muse')
    }

    function Copy-MuseSyncPrompt {
        # Clipboard needs the STA UI thread, which the click handlers run
        # on; another app may hold the clipboard briefly, so retry once.
        try {
            try {
                [Windows.Forms.Clipboard]::SetText((Get-MuseSyncPrompt))
            } catch {
                Start-Sleep -Milliseconds 150
                [Windows.Forms.Clipboard]::SetText((Get-MuseSyncPrompt))
            }
            if ($state.Provider -eq 'Muse') {
                $usageLink.Text = '已复制，去 Muse 粘贴发送并允许写入'
            }
            $tray.ShowBalloonTip(3000, 'Quota', '同步指令已复制，去 Muse 粘贴发送并允许写入', [Windows.Forms.ToolTipIcon]::Info)
            return $true
        } catch {
            if ($state.Provider -eq 'Muse') {
                $usageLink.Text = '复制失败，请再点一次重试'
            }
            $tray.ShowBalloonTip(3000, 'Quota', '复制失败，请再试一次', [Windows.Forms.ToolTipIcon]::Warning)
            return $false
        }
    }

    $script:GuideForm = $null
    function Show-QuotaGuide {
        # Non-modal: the widget keeps showing and refreshing behind it.
        if ($script:GuideForm -and !$script:GuideForm.IsDisposed) {
            $script:GuideForm.Activate()
            return
        }
        $form = [Windows.Forms.Form]::new()
        $form.Text = 'Quota 使用说明'
        $form.ClientSize = [Drawing.Size]::new(520, 560)
        $form.StartPosition = 'CenterScreen'
        $form.MinimizeBox = $false
        $form.MaximizeBox = $false
        $form.Font = [Drawing.Font]::new('Microsoft YaHei UI', 10)
        $label = [Windows.Forms.Label]::new()
        $label.Text = Get-QuotaGuideText
        $label.SetBounds(24, 20, 472, 460)
        $label.AutoSize = $false
        $form.Controls.Add($label)
        $copyButton = [Windows.Forms.Button]::new()
        $copyButton.Text = '复制 Muse 同步指令'
        $copyButton.SetBounds(24, 492, 220, 40)
        $copyButton.Add_Click({
            if (Copy-MuseSyncPrompt) { $copyButton.Text = '已复制，去 Muse 粘贴' }
        })
        $form.Controls.Add($copyButton)
        $okButton = [Windows.Forms.Button]::new()
        $okButton.Text = '知道了'
        $okButton.SetBounds(372, 492, 124, 40)
        $okButton.Add_Click({ $form.Close() })
        $form.Controls.Add($okButton)
        $form.AcceptButton = $okButton
        $form.Add_FormClosed({
            $settings.FirstRunDone = $true
            $null = Save-QuotaSettings $settings
            $script:GuideForm = $null
        })
        $script:GuideForm = $form
        $form.Show()
        $form.Activate()
    }

    function Set-QuotaRowDisplay {
        param($Row, [string]$Caption, [string]$ResetText, $Remaining, [string]$ColorName, [bool]$Expired)
        $Row.Caption.Text = $Caption
        $Row.Reset.Text = $ResetText
        $Row.Fill.BackColor = $accent
        if ($ColorName -eq 'Red') {
            $Row.Fill.BackColor = [Drawing.Color]::FromArgb(220, 38, 38)
        } elseif ($ColorName -eq 'Yellow') {
            $Row.Fill.BackColor = [Drawing.Color]::FromArgb(234, 179, 8)
        }
        $Row.Fill.Width = 0
        if (!$Expired -and $null -ne $Remaining) {
            $Row.Fill.Width = [int][Math]::Round($Row.Track.ClientSize.Width * [double]$Remaining / 100)
        }
    }

    function Clear-ProviderDisplay {
        param([string]$Provider)
        $tray.Text = 'Quota'
        $totalLabel.Text = '—'
        $recordLabel.Text = ''
        if ($Provider -eq 'Muse') {
            $heading.Text = 'Quota  /  Muse 本周额度'
            $quotaHeading.Text = 'Muse 剩余额度'
            $details.Text = '正在读取 Muse 额度…'
            $monthLabel.Text = '额外 Token  —'
            $monthDetails.Text = '正在读取…'
            Set-QuotaRowDisplay $quotaRows[0] '等待额度记录' '' $null 'Green' $false
            Set-QuotaRowDisplay $quotaRows[1] '额外 Token  ·  等待记录' '' $null 'Green' $false
            $usageLink.Text = '点此复制同步指令，粘贴给你的 Muse'
            $usageLink.Cursor = [Windows.Forms.Cursors]::Hand
            $state.LinkAction = 'CopySyncPrompt'
        } else {
            $heading.Text = 'Quota  /  Codex 今日 Token'
            $quotaHeading.Text = 'Codex 剩余额度'
            $details.Text = '正在读取本机记录…'
            $monthLabel.Text = '本月累计  —'
            $monthDetails.Text = '正在读取本机记录…'
            Set-QuotaRowDisplay $quotaRows[0] '等待额度记录' '' $null 'Green' $false
            Set-QuotaRowDisplay $quotaRows[1] '等待额度记录' '' $null 'Green' $false
            $usageLink.Text = '查看 ChatGPT 订阅额度 ↗'
            $usageLink.Cursor = [Windows.Forms.Cursors]::Hand
            $state.LinkAction = 'None'
        }
    }

    function Switch-Provider {
        param([string]$Provider)
        if ($state.Provider -eq $Provider) { return }
        $state.Provider = $Provider
        Clear-ProviderDisplay $Provider
        # Refresh right away instead of waiting out the 60 second cycle.
        # A worker still running for the old provider is discarded when it
        # finishes (see the tick handler), then this refresh runs.
        $state.NextRefresh = [datetime]::MinValue
    }

    function Set-ProviderMode {
        param([string]$Mode)
        $state.Mode = $Mode
        Update-ProviderMenuChecks
        if ($Mode -eq 'Auto') {
            # Re-detect on the next tick even if the foreground window
            # has not changed since manual mode was chosen.
            $state.LastForeground = [IntPtr]::Zero
        } else {
            Switch-Provider $Mode
        }
    }

    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 750
    $timer.Add_Tick({
        try { Update-ForegroundFullscreen ([ForegroundWindow]::GetHandle()) } catch { }
        if ($state.Mode -eq 'Auto') {
            try {
                $handle = [ForegroundWindow]::GetHandle()
                if ($handle -ne [IntPtr]::Zero -and $handle -ne $state.LastForeground) {
                    $state.LastForeground = $handle
                    $foregroundPid = [ForegroundWindow]::GetProcessId($handle)
                    if ($foregroundPid -gt 0 -and $foregroundPid -ne $PID) {
                        $process = Get-Process -Id $foregroundPid -ErrorAction SilentlyContinue
                        if ($process) {
                            $processPath = $null
                            try { $processPath = $process.Path } catch { }
                            $detected = Get-ProviderForProcess $process.ProcessName $processPath
                            if ($detected) { Switch-Provider $detected }
                        }
                    }
                }
            } catch { }
        }
        if ($state.Worker -and $state.Worker.HasExited) {
            if ($state.WorkerProvider -ne $state.Provider) {
                # Stale result from before a provider switch: never let it
                # overwrite the new provider's display.
                $state.NextRefresh = [datetime]::MinValue
            } else {
                try {
                    $data = ConvertFrom-Json $state.Worker.StandardOutput.ReadToEnd() -ErrorAction Stop
                    if ($data.Provider -ne $state.Provider) {
                        $state.NextRefresh = [datetime]::MinValue
                    } elseif ($data.Provider -eq 'Muse') {
                        $display = Format-MuseQuotaDisplay $data
                        $heading.Text = $display.Heading
                        $quotaHeading.Text = $display.QuotaHeading
                        $totalLabel.Text = $display.TotalText
                        $details.Text = $display.DetailsText
                        $monthLabel.Text = $display.MonthLabel
                        $monthDetails.Text = $display.MonthDetails
                        Set-QuotaRowDisplay $quotaRows[0] $display.WeeklyCaption $display.WeeklyResetText $display.WeeklyRemaining $display.WeeklyColorName $display.WeeklyExpired
                        Set-QuotaRowDisplay $quotaRows[1] $display.AdditionalCaption $display.AdditionalResetText $display.AdditionalRemaining $display.AdditionalColorName $false
                        $recordLabel.Text = $display.RecordText
                        $usageLink.Text = $display.LinkText
                        $state.LinkAction = $display.LinkAction
                        $usageLink.Cursor = if ($display.LinkAction -eq 'CopySyncPrompt') {
                            [Windows.Forms.Cursors]::Hand
                        } else {
                            [Windows.Forms.Cursors]::Default
                        }
                        $state.NextRefresh = [datetime]::Now.AddSeconds(60)
                    } else {
                        $heading.Text = 'Quota  /  Codex 今日 Token'
                        $quotaHeading.Text = 'Codex 剩余额度'
                        $totalLabel.Text = '—'
                        $details.Text = '今天暂无本机 token 记录'
                        if ($data.Events) {
                            $totalLabel.Text = '{0:N0}' -f ($data.Input + $data.Output)
                            $details.Text = '输入 {0:N0}   ·   输出 {1:N0}' -f $data.Input, $data.Output
                        }
                        $monthLabel.Text = '本月累计  {0:N0}' -f ($data.MonthInput + $data.MonthOutput)
                        $monthDetails.Text = '输入 {0:N0}   ·   输出 {1:N0}' -f $data.MonthInput, $data.MonthOutput
                        $limits = Sort-QuotaLimits $data.Limits
                        for ($index = 0; $index -lt $quotaRows.Count; $index++) {
                            if ($index -ge $limits.Count) {
                                Set-QuotaRowDisplay $quotaRows[$index] '暂无额度记录' '' $null 'Green' $false
                                continue
                            }
                            $quotaRow = Format-QuotaRow $limits[$index]
                            if (!$quotaRow) {
                                Set-QuotaRowDisplay $quotaRows[$index] '暂无额度记录' '' $null 'Green' $false
                                continue
                            }
                            Set-QuotaRowDisplay $quotaRows[$index] $quotaRow.Caption $quotaRow.ResetText $quotaRow.Remaining $quotaRow.ColorName $quotaRow.IsExpired
                        }
                        $recordLabel.Text = '额度暂不可用，请先在本机登录 Codex'
                        if ($data.Limits) {
                            $origin = if ($data.Source -eq 'Account') { '账号刷新' } else { '本机日志' }
                            $recordLabel.Text = '{0} · {1:MM-dd HH:mm}' -f $origin, ([datetimeoffset]$data.Observed).ToLocalTime()
                        }
                        $usageLink.Text = '查看 ChatGPT 订阅额度 ↗'
                        $usageLink.Cursor = [Windows.Forms.Cursors]::Hand
                        $state.LinkAction = 'None'
                        $state.NextRefresh = [datetime]::Now.AddSeconds(60)
                    }
                } catch {
                    $details.Text = '读取用量失败，稍后自动重试。'
                    $state.NextRefresh = [datetime]::Now.AddSeconds(60)
                }
            }
            $state.Worker.Dispose()
            $state.Worker = $null
            $state.WorkerProvider = $null
        }
        if (!$state.Worker -and [datetime]::Now -ge $state.NextRefresh) {
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = Join-Path $PSHOME 'powershell.exe'
            $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '" -Check -Provider ' + $state.Provider
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardOutput = $true
            $state.Worker = [Diagnostics.Process]::Start($start)
            $state.WorkerProvider = $state.Provider
        }
    })
    Apply-WidgetTheme
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'Update.ps1') + '"')
    $timer.Start()
    try {
        $tray.Visible = $true
        if (Test-FirstRun) { Show-QuotaGuide }
        [Windows.Forms.Application]::Run($window)
    } finally {
        $tray.Visible = $false
        $tray.Dispose()
        $trayIcon.Dispose()
    }
    $timer.Dispose()
    if ($state.Worker) { $state.Worker.Dispose() }
    $widgetMenu.Dispose()
    $window.Dispose()
} finally { $mutex.ReleaseMutex(); $mutex.Dispose() }














