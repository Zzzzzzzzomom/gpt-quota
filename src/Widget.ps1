param([switch]$Check)
$sessionRoot = Join-Path $env:USERPROFILE '.codex/sessions'
if ($env:CODEX_HOME) { $sessionRoot = Join-Path $env:CODEX_HOME 'sessions' }

function Read-AccountQuota {
    $command = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $exe = $command.Source
    if (!$exe) {
        $package = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$package.InstallLocation) { return }
        $exe = Join-Path $package.InstallLocation 'app/resources/codex.exe'
    }
    $start = [Diagnostics.ProcessStartInfo]::new($exe, 'app-server --listen stdio://')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($start)
        $null = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"codex_quota","version":"1.1.3"}}}')
        $process.StandardInput.WriteLine('{"method":"initialized"}')
        $process.StandardInput.WriteLine('{"id":2,"method":"account/rateLimits/read"}')
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        while ($elapsed.ElapsedMilliseconds -lt 8000) {
            $line = $process.StandardOutput.ReadLineAsync()
            if (!$line.Wait([Math]::Max(1, 8000 - [int]$elapsed.ElapsedMilliseconds)) -or $null -eq $line.Result) { return }
            try { $reply = ConvertFrom-Json $line.Result -ErrorAction Stop } catch { continue }
            if ($reply.id -ne 2) { continue }

            $limits = $reply.result.rateLimitsByLimitId.codex
            if (!$limits -and $reply.result.rateLimits.limitId -in $null, 'codex') {
                $limits = $reply.result.rateLimits
            }
            if (!$limits.primary -and !$limits.secondary) { return }
            $quota = @{}
            foreach ($key in 'primary', 'secondary') {
                $window = $limits.$key
                if ($window) {
                    $quota[$key] = @{
                        used_percent = $window.usedPercent
                        window_minutes = $window.windowDurationMins
                        resets_at = $window.resetsAt
                    }
                }
            }
            return $quota
        }
    } catch {
        return
    } finally {
        if ($process) {
            try { if (!$process.HasExited) { $process.Kill() } } catch { }
            $process.Dispose()
        }
    }
}

function Read-Usage {
    $midnight = [datetime]::Today
    $monthStart = [datetime]::new($midnight.Year, $midnight.Month, 1)
    $monthInput = 0L
    $monthOutput = 0L
    $files = Get-ChildItem -LiteralPath $sessionRoot -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending
    $inputTokens = 0L
    $outputTokens = 0L
    $latest = $null
    $latestTime = [datetimeoffset]::MinValue
    $events = 0
    foreach ($file in $files) {
        if ($file.LastWriteTime -lt $monthStart -and $latest) { break }
        try {
            $stream = [IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite, Delete')
            $reader = [IO.StreamReader]::new($stream)
            try {
                $previousTotal = $null
                while ($null -ne ($line = $reader.ReadLine())) {
                    if (!$line.Contains('"token_count"')) { continue }
                    try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
                    if ($event.type -ne 'event_msg' -or $event.payload.type -ne 'token_count') { continue }
                    try { $time = [datetimeoffset]$event.timestamp } catch { continue }
                    $limits = $event.payload.rate_limits
                    if (($limits.primary -or $limits.secondary) -and $limits.limit_id -in $null, 'codex' -and $time -gt $latestTime) {
                        $latest = $limits
                        $latestTime = $time
                    }
                    $usage = $event.payload.info.last_token_usage
                    $total = $event.payload.info.total_token_usage
                    if (!$usage -or !$total) { continue }
                    $currentTotal = [long]$total.total_tokens
                    if ($currentTotal -eq $previousTotal) { continue }
                    $previousTotal = $currentTotal
                    if ($time.LocalDateTime -ge $monthStart -and $time.LocalDateTime -lt $monthStart.AddMonths(1)) {
                        $monthInput += [long]$usage.input_tokens
                        $monthOutput += [long]$usage.output_tokens
                    }
                    if ($time.LocalDateTime -ge $midnight) {
                        $inputTokens += [long]$usage.input_tokens
                        $outputTokens += [long]$usage.output_tokens
                        $events++
                    }
                }
            } finally { $reader.Dispose() }
        } catch { continue }
    }
    $source = 'Log'
    $accountQuota = Read-AccountQuota
    if ($accountQuota) {
        $source = 'Account'
        $latest = $accountQuota
        $latestTime = [datetimeoffset]::Now
    }
    [pscustomobject]@{ Source = $source; Input = $inputTokens; Output = $outputTokens; Events = $events; MonthInput = $monthInput; MonthOutput = $monthOutput; Limits = $latest; Observed = $latestTime.ToString("o") }
}

if ($Check) { Read-Usage | ConvertTo-Json -Depth 6; return }

$mutex = [Threading.Mutex]::new($false, 'Local\GPTQuota')
if (!$mutex.WaitOne(0)) { $mutex.Dispose(); return }
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -ReferencedAssemblies System.Windows.Forms.dll,System.Drawing.dll -TypeDefinition @"
using System.Drawing;
using System.Drawing.Text;
using System.Windows.Forms;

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
    $window.Text = 'Codex Quota'
    $window.ClientSize = [Drawing.Size]::new(360, 410)
    $window.FormBorderStyle = 'None'
    $window.ShowInTaskbar = $false
    $window.TopMost = $false
    $window.StartPosition = 'Manual'
    $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $window.Location = [Drawing.Point]::new(($area.Right - $window.Width - 24), ($area.Top + 24))
    $window.BackColor = [Drawing.Color]::Fuchsia
    $window.TransparencyKey = $window.BackColor
    $window.ForeColor = [Drawing.Color]::FromArgb(249, 250, 252)
    $window.Font = [Drawing.Font]::new('Microsoft YaHei UI', 10)

    $accent = [Drawing.Color]::FromArgb(19, 153, 87)
    $muted = [Drawing.Color]::FromArgb(218, 226, 237)
    function New-WidgetLabel($caption, $x, $y, $width, $height, $size, $color, $style = 'Regular') {
        $label = [WidgetLabel]::new()
        $label.Text = $caption
        $label.SetBounds($x, $y, $width, $height)
        $label.Font = [Drawing.Font]::new('Microsoft YaHei UI', [single]$size, [Drawing.FontStyle]$style)
        $label.ForeColor = $color
        $window.Controls.Add($label)
        $label
    }

    $heading = New-WidgetLabel 'Codex Quota  /  今日 Token' 20 16 320 25 10 $muted Bold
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
    $updateItem = $widgetMenu.Items.Add('检查更新')
    $updateItem.Add_Click({
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'Update.ps1') + '" -Interactive')
    })
    $closeItem = $widgetMenu.Items.Add('退出 Codex Quota')
    $closeItem.Add_Click({ $window.Close() })
    $heading.ContextMenuStrip = $widgetMenu

    $trayIcon = [Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSScriptRoot 'GPT quota.exe'))
    $tray = [Windows.Forms.NotifyIcon]::new()
    $tray.Icon = $trayIcon
    $tray.Text = 'Codex Quota'
    $tray.ContextMenuStrip = $widgetMenu
    $tray.Add_MouseDoubleClick({
        param($sender, $event)
        if ($event.Button -eq [Windows.Forms.MouseButtons]::Left) { $toggleItem.PerformClick() }
    })
    $totalLabel = New-WidgetLabel '—' 18 41 324 51 29 $window.ForeColor Bold
    $details = New-WidgetLabel '正在读取本机记录…' 20 97 320 26 10 $muted
    $monthLabel = New-WidgetLabel '本月累计  —' 20 133 320 30 13 $window.ForeColor Bold
    $monthDetails = New-WidgetLabel '正在读取本机记录…' 20 163 320 26 10 $muted
    $null = New-WidgetLabel 'Codex 剩余额度' 20 193 320 26 11 $window.ForeColor Bold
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
    $usageLink.Add_Click({ Start-Process 'https://chatgpt.com/#settings/Usage' })
    $window.Controls.Add($usageLink)

    $worker = $null
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 750
    $state = @{ Worker = $null; NextRefresh = [datetime]::MinValue }
    $timer.Add_Tick({
        if ($state.Worker -and $state.Worker.HasExited) {
            try {
                $data = ConvertFrom-Json $state.Worker.StandardOutput.ReadToEnd() -ErrorAction Stop
                $totalLabel.Text = '—'
                $details.Text = '今天暂无本机 token 记录'
                if ($data.Events) {
                    $totalLabel.Text = '{0:N0}' -f ($data.Input + $data.Output)
                    $details.Text = '输入 {0:N0}   ·   输出 {1:N0}' -f $data.Input, $data.Output
                }

                $monthLabel.Text = '本月累计  {0:N0}' -f ($data.MonthInput + $data.MonthOutput)
                $monthDetails.Text = '输入 {0:N0}   ·   输出 {1:N0}' -f $data.MonthInput, $data.MonthOutput
                $limits = @($data.Limits.primary, $data.Limits.secondary)
                for ($index = 0; $index -lt $quotaRows.Count; $index++) {
                    $row = $quotaRows[$index]
                    $limit = $limits[$index]
                    $row.Fill.Width = 0
                    $row.Reset.Text = ''
                    $row.Caption.Text = '暂无额度记录'
                    if (!$limit -or !$limit.resets_at -or $null -eq $limit.used_percent) { continue }

                    $hours = $limit.window_minutes / 60
                    $reset = [datetimeoffset]::FromUnixTimeSeconds($limit.resets_at).ToLocalTime()
                    if ($reset -le [datetimeoffset]::Now) {
                        $row.Caption.Text = '{0:g} 小时额度  ·  待更新' -f $hours
                        continue
                    }
                    $remaining = [Math]::Min(100, [Math]::Max(0, 100 - $limit.used_percent))
                    $row.Caption.Text = '{0:g} 小时额度  ·  剩 {1:g}%' -f $hours, $remaining
                    $row.Reset.Text = '{0:MM-dd HH:mm} 重置' -f $reset
                    $row.Fill.Width = [int][Math]::Round($row.Track.ClientSize.Width * $remaining / 100)
                }
                $recordLabel.Text = '额度暂不可用，请先在本机登录 Codex'
                if ($data.Limits) {
                    $origin = if ($data.Source -eq 'Account') { '账号刷新' } else { '本机日志' }
                    $recordLabel.Text = '{0} · {1:MM-dd HH:mm}' -f $origin, ([datetimeoffset]$data.Observed).ToLocalTime()
                }
            } catch { $details.Text = '读取用量失败，稍后自动重试。' }
            $state.Worker.Dispose()
            $state.Worker = $null
            $state.NextRefresh = [datetime]::Now.AddSeconds(60)
        }
        if (!$state.Worker -and [datetime]::Now -ge $state.NextRefresh) {
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = Join-Path $PSHOME 'powershell.exe'
            $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '" -Check'
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardOutput = $true
            $state.Worker = [Diagnostics.Process]::Start($start)
        }
    })
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'Update.ps1') + '"')
    $timer.Start()
    try {
        $tray.Visible = $true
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














