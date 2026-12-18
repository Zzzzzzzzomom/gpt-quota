# Quota core logic: usage parsing with an on-disk incremental cache, account
# quota lookup, and quota display formatting.
# Formatting and cache functions are provider-agnostic. Provider-specific
# pieces (session log format, account lookup, default paths) are named after
# their provider (Codex session logs, Muse synced quota file) so providers
# plug in without changing the generic layer or the cache format:
# cache entries carry a provider tag and one provider's refresh never
# prunes another provider's entries.
# This file must not reference WinForms so it can be tested without a UI.
# Compatible with Windows PowerShell 5.1.

function Get-CodexSessionRoot {
    if ($env:CODEX_HOME) { return Join-Path $env:CODEX_HOME 'sessions' }
    if ($env:USERPROFILE) { return Join-Path (Join-Path $env:USERPROFILE '.codex') 'sessions' }
    return Join-Path (Join-Path $HOME '.codex') 'sessions'
}

function Get-QuotaCachePath {
    param([string]$CachePath)
    if ($CachePath) { return $CachePath }
    if ($env:GPT_QUOTA_CACHE_PATH) { return $env:GPT_QUOTA_CACHE_PATH }
    if ($env:LOCALAPPDATA) {
        return Join-Path (Join-Path $env:LOCALAPPDATA 'GPT quota') 'usage-cache.json'
    }
    return Join-Path ([IO.Path]::GetTempPath()) 'GPT-quota-usage-cache.json'
}

function Get-MuseQuotaPath {
    param([string]$MusePath)
    if ($MusePath) { return $MusePath }
    if ($env:GPT_QUOTA_MUSE_PATH) { return $env:GPT_QUOTA_MUSE_PATH }
    if ($env:LOCALAPPDATA) {
        return Join-Path (Join-Path $env:LOCALAPPDATA 'GPT quota') 'muse-quota.json'
    }
    return Join-Path ([IO.Path]::GetTempPath()) 'GPT-quota-muse-quota.json'
}

# User settings (topmost choice, first-run guide seen) in one JSON file
# next to the cache and sync file, so portable and installed builds share
# the same state. Missing or corrupt settings fall back to defaults.
function Get-QuotaSettingsPath {
    param([string]$SettingsPath)
    if ($SettingsPath) { return $SettingsPath }
    if ($env:GPT_QUOTA_SETTINGS_PATH) { return $env:GPT_QUOTA_SETTINGS_PATH }
    if ($env:LOCALAPPDATA) {
        return Join-Path (Join-Path $env:LOCALAPPDATA 'GPT quota') 'settings.json'
    }
    return Join-Path ([IO.Path]::GetTempPath()) 'GPT-quota-settings.json'
}

function Get-QuotaSettings {
    param([string]$SettingsPath)
    $settings = [pscustomobject][ordered]@{ TopMost = $false; FirstRunDone = $false }
    try {
        $path = Get-QuotaSettingsPath $SettingsPath
        if (!(Test-Path -LiteralPath $path)) { return $settings }
        $data = ConvertFrom-Json ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)) -ErrorAction Stop
        if (!$data -or $data -is [string] -or $data -is [array]) { return $settings }
        if ($data.topmost -is [bool]) { $settings.TopMost = $data.topmost }
        if ($data.first_run_done -is [bool]) { $settings.FirstRunDone = $data.first_run_done }
        return $settings
    } catch {
        return $settings
    }
}

# Best effort: a failed write keeps the in-memory choice for this run and
# the guide simply shows again next start.
function Save-QuotaSettings {
    param($Settings, [string]$SettingsPath)
    try {
        $path = Get-QuotaSettingsPath $SettingsPath
        $dir = Split-Path -Parent $path
        if ($dir -and !(Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $data = [ordered]@{
            topmost = [bool]$Settings.TopMost
            first_run_done = [bool]$Settings.FirstRunDone
        }
        [IO.File]::WriteAllText($path, ($data | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        return $true
    } catch {
        return $false
    }
}

function Test-FirstRun {
    param([string]$SettingsPath)
    return !(Get-QuotaSettings $SettingsPath).FirstRunDone
}

function Set-FirstRunDone {
    param([string]$SettingsPath)
    $settings = Get-QuotaSettings $SettingsPath
    $settings.FirstRunDone = $true
    return Save-QuotaSettings $settings $SettingsPath
}

function Get-QuotaGuideText {
    return @'
欢迎使用 Quota

【自动识别】
小窗按前台软件自动切换：切到 Codex 显示今日/本月 token 与剩余额度；切到 Muse 显示本周剩余额度、重置倒计时和额外 token 余额；切到其他软件保持上次显示。

【操作】
拖动顶部标题移动小窗。右键托盘图标可以显示/隐藏小窗、手动锁定 Codex 或 Muse（或恢复自动识别）、复制 Muse 同步指令、打开本说明、勾选「置顶显示」、检查更新或退出。勾选置顶后，其他软件全屏时小窗自动切深蓝色背景避免文字重叠，退出全屏恢复透明。

【Muse 页需要同步】
Muse 额度由你的 Muse 同步到本机后小窗才能显示。点下面「复制 Muse 同步指令」，粘贴给你的 Muse 并允许写入，之后每 30 分钟自动同步。Codex 页开箱即用，不需要这一步。

【其他】
启动时只打开小窗，不会自动打开 ChatGPT，也不会开机自启。
'@
}

# Maps a foreground process to a provider, or $null when it is neither AI
# app (the caller then keeps showing the previous provider). Matching is
# deliberately tolerant because the Muse app's main process name is not
# confirmed: name prefix or a Muse directory segment in the path both count.
# Browsers and the widget's own PowerShell host never match, so reading
# Muse in a browser tab does not flip the widget.
function Get-ProviderForProcess {
    param(
        [string]$Name,
        [string]$Path
    )
    $processName = ''
    if ($Name) {
        $processName = $Name.Trim()
        if ($processName -match '\.exe$') { $processName = $processName.Substring(0, $processName.Length - 4) }
    }
    if ($processName -in 'chrome', 'msedge', 'firefox', 'powershell', 'pwsh', 'GPT quota') { return $null }
    if ($processName -eq 'ChatGPT' -or $processName -eq 'codex') { return 'Codex' }
    if ($processName -match '(^|[\s\.\-_])Muse($|[\s\.\-_])') { return 'Muse' }
    if ($Path) {
        if ($Path -match 'OpenAI\.Codex') { return 'Codex' }
        if ($Path -match '(^|[\\/])Muse([\\/]|$)') { return 'Muse' }
    }
    return $null
}

# True when a window rectangle covers the whole monitor (including the
# taskbar area), i.e. a fullscreen app. A merely maximized window stops
# above the taskbar, so its bottom edge falls short and this returns
# false. Rectangles are objects/hashtables with Left/Top/Right/Bottom;
# a few pixels of tolerance cover borderless-window rounding.
function Test-FullscreenRect {
    param($WindowRect, $MonitorRect, [int]$Tolerance = 2)
    if (!$WindowRect -or !$MonitorRect) { return $false }
    try {
        return ([int]$WindowRect.Left -le [int]$MonitorRect.Left + $Tolerance -and
            [int]$WindowRect.Top -le [int]$MonitorRect.Top + $Tolerance -and
            [int]$WindowRect.Right -ge [int]$MonitorRect.Right - $Tolerance -and
            [int]$WindowRect.Bottom -ge [int]$MonitorRect.Bottom - $Tolerance)
    } catch { return $false }
}

# Colour scheme for the widget. Normally transparent with near-white
# text; when pinned on top over a fullscreen app the text would clash
# with the fullscreen picture, so it switches to a deep blue panel
# in the icon's navy family, keeping the near-white text. Unpinned
# never switches, even over fullscreen.
# Colours are hex strings so this stays testable without WinForms.
function Get-WidgetTheme {
    param([bool]$TopMost, [bool]$Fullscreen)
    if ($TopMost -and $Fullscreen) {
        return [pscustomobject]@{
            Mode = 'Blue'
            Background = '#0F3568'
            Text = '#F9FAFC'
            Muted = '#C7D8F2'
            Link = '#C9F8DF'
            Track = '#527AA8'
        }
    }
    return [pscustomobject]@{
        Mode = 'Transparent'
        Background = $null
        Text = '#F9FAFC'
        Muted = '#DAE2ED'
        Link = '#C9F8DF'
        Track = '#DBE6DF'
    }
}

function Format-TokenCount {
    param($Tokens)
    if ($null -eq $Tokens) { return '—' }
    try { $value = [double]$Tokens } catch { return '—' }
    if ([double]::IsNaN($value) -or $value -lt 0) { return '—' }
    $units = @(@(1000000000.0, 'B'), @(1000000.0, 'M'), @(1000.0, 'K'))
    for ($index = 0; $index -lt $units.Count; $index++) {
        $unit = $units[$index]
        if ($value -ge $unit[0]) {
            $scaled = $value / $unit[0]
            if ($scaled -ge 100) { $rounded = [Math]::Round($scaled, 0, [MidpointRounding]::AwayFromZero) }
            else { $rounded = [Math]::Round($scaled, 1, [MidpointRounding]::AwayFromZero) }
            if ($rounded -ge 1000 -and $index -gt 0) {
                # 999999 tokens is 1M, not 1000K.
                $promoted = [Math]::Round($value / $units[$index - 1][0], 1, [MidpointRounding]::AwayFromZero)
                $text = ('{0:0.0}' -f $promoted).TrimEnd('0').TrimEnd('.')
                return $text + $units[$index - 1][1]
            }
            if ($scaled -ge 100) { $text = '{0:0}' -f $rounded }
            else { $text = ('{0:0.0}' -f $rounded).TrimEnd('0').TrimEnd('.') }
            return $text + $unit[1]
        }
    }
    return '{0:N0}' -f [long][Math]::Round($value, 0, [MidpointRounding]::AwayFromZero)
}

function Get-QuotaVersion {
    try {
        if ($PSScriptRoot) {
            $versionFile = Join-Path $PSScriptRoot 'version.txt'
            if (Test-Path -LiteralPath $versionFile) {
                $version = ([IO.File]::ReadAllText($versionFile)).Trim()
                if ($version) { return $version }
            }
        }
    } catch { }
    return '0.0.0'
}

function Format-QuotaWindowLabel {
    param([double]$WindowMinutes)
    if ([double]::IsNaN($WindowMinutes) -or $WindowMinutes -le 0) { return '额度' }
    if ($WindowMinutes -ge 1440 -and ($WindowMinutes % 1440) -eq 0) {
        return '{0:g} 天额度' -f ($WindowMinutes / 1440)
    }
    if ($WindowMinutes -lt 60) {
        return '{0:g} 分钟额度' -f $WindowMinutes
    }
    if (($WindowMinutes % 60) -eq 0) {
        return '{0:g} 小时额度' -f ($WindowMinutes / 60)
    }
    $hours = [Math]::Floor($WindowMinutes / 60)
    $minutes = $WindowMinutes - ($hours * 60)
    return '{0:g} 小时 {1:g} 分钟额度' -f $hours, $minutes
}

function Format-QuotaCountdown {
    param(
        [datetimeoffset]$Reset,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )
    $span = $Reset - $Now
    if ($span.TotalSeconds -lt 60) { return '还有不到1分钟' }
    if ($span.TotalDays -ge 1) {
        $days = [Math]::Floor($span.TotalDays)
        if ($span.Hours -gt 0) { return '还有 {0}天{1}小时' -f [int]$days, $span.Hours }
        return '还有 {0}天' -f [int]$days
    }
    if ($span.TotalHours -ge 1) {
        $hours = [Math]::Floor($span.TotalHours)
        if ($span.Minutes -gt 0) { return '还有 {0}小时{1}分' -f [int]$hours, $span.Minutes }
        return '还有 {0}小时' -f [int]$hours
    }
    return '还有 {0}分' -f [int][Math]::Floor($span.TotalMinutes)
}

function Format-RemainingPercent {
    param([double]$Remaining)
    $value = [Math]::Min(100.0, [Math]::Max(0.0, $Remaining))
    if ($value -gt 0 -and $value -lt 1) { return '<1%' }
    $rounded = [Math]::Round($value, 0, [MidpointRounding]::AwayFromZero)
    return '{0}%' -f [int]$rounded
}

function Get-QuotaColorName {
    param([double]$Remaining)
    $value = [Math]::Min(100.0, [Math]::Max(0.0, $Remaining))
    if ($value -le 10) { return 'Red' }
    if ($value -le 20) { return 'Yellow' }
    return 'Green'
}

function Sort-QuotaLimits {
    param($Limits)
    $candidates = @()
    if ($Limits) {
        $order = 0
        foreach ($key in 'primary', 'secondary') {
            $window = $Limits.$key
            if ($window) {
                $minutes = [double]::PositiveInfinity
                if ($null -ne $window.window_minutes) {
                    try { $minutes = [double]$window.window_minutes } catch { }
                }
                $candidates += [pscustomobject]@{ Minutes = $minutes; Order = $order; Limit = $window }
            }
            $order++
        }
    }
    $sorted = @($candidates | Sort-Object Minutes, Order | ForEach-Object { $_.Limit })
    return , $sorted
}

function Format-QuotaRow {
    param(
        $Limit,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )
    if (!$Limit -or !$Limit.resets_at -or $null -eq $Limit.used_percent) { return $null }
    $remaining = [Math]::Min(100.0, [Math]::Max(0.0, 100.0 - [double]$Limit.used_percent))
    $label = Format-QuotaWindowLabel ([double]$Limit.window_minutes)
    $reset = [datetimeoffset]::FromUnixTimeSeconds([long]$Limit.resets_at).ToLocalTime()
    if ($reset -le $Now) {
        return [pscustomobject]@{
            Caption = '{0}  ·  待更新' -f $label
            ResetText = ''
            Remaining = $remaining
            ColorName = Get-QuotaColorName $remaining
            IsExpired = $true
        }
    }
    [pscustomobject]@{
        Caption = '{0}  ·  剩 {1}' -f $label, (Format-RemainingPercent $remaining)
        ResetText = '{0:MM-dd HH:mm} 重置 · {1}' -f $reset, (Format-QuotaCountdown $reset $Now)
        Remaining = $remaining
        ColorName = Get-QuotaColorName $remaining
        IsExpired = $false
    }
}

function Read-CodexAccountQuota {
    $exe = $null
    try {
        $command = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $exe = $command.Source }
        if (!$exe -and (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) {
            $package = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($package -and $package.InstallLocation) {
                $exe = Join-Path (Join-Path (Join-Path $package.InstallLocation 'app') 'resources') 'codex.exe'
            }
        }
    } catch {
        return
    }
    if (!$exe) { return }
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
        $initialize = @{
            id = 1
            method = 'initialize'
            params = @{ clientInfo = @{ name = 'codex_quota'; version = (Get-QuotaVersion) } }
        } | ConvertTo-Json -Compress -Depth 5
        $process.StandardInput.WriteLine($initialize)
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

# ConvertFrom-Json in PowerShell 7 turns ISO timestamps into DateTime
# values while Windows PowerShell 5.1 keeps them as strings. Normalize both
# back to round-trip strings so cache comparisons behave the same.
function ConvertTo-QuotaTimeString {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.ToString('o') }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            return [datetimeoffset]::new([datetime]::SpecifyKind($Value, [DateTimeKind]::Local)).ToString('o')
        }
        return [datetimeoffset]::new($Value).ToString('o')
    }
    return [string]$Value
}

function Read-QuotaCache {
    param([string]$CachePath)
    $entries = @{}
    try {
        if (!(Test-Path -LiteralPath $CachePath)) { return $entries }
        $cache = ConvertFrom-Json ([IO.File]::ReadAllText($CachePath, [Text.Encoding]::UTF8)) -ErrorAction Stop
        if (!$cache -or $cache.version -ne 1 -or $null -eq $cache.files) { return $entries }
        foreach ($entry in @($cache.files)) {
            try {
                if (!$entry -or !$entry.path) { continue }
                $offset = [long]$entry.offset
                $length = [long]$entry.length
                if ($offset -lt 0 -or $length -lt 0 -or $offset -gt $length) { continue }
                $null = [datetimeoffset]$entry.mtime_utc
                if ($null -ne $entry.previous_total) { $null = [long]$entry.previous_total }
                $events = @()
                if ($null -ne $entry.events) {
                    foreach ($event in @($entry.events)) {
                        $null = [long]$event.t
                        $null = [long]$event.i
                        $null = [long]$event.o
                    }
                    $events = @($entry.events)
                }
                $provider = 'codex'
                if ($entry.provider) { $provider = [string]$entry.provider }
                $limits = $null
                $limitsTime = $null
                if ($entry.limits) {
                    $null = [datetimeoffset]$entry.limits_time
                    $limits = $entry.limits
                    $limitsTime = ConvertTo-QuotaTimeString $entry.limits_time
                }
                $entries[[string]$entry.path] = [pscustomobject][ordered]@{
                    provider = $provider
                    path = [string]$entry.path
                    offset = $offset
                    length = $length
                    mtime_utc = ConvertTo-QuotaTimeString $entry.mtime_utc
                    previous_total = $entry.previous_total
                    events = $events
                    limits = $limits
                    limits_time = $limitsTime
                }
            } catch {
                continue
            }
        }
    } catch {
        return @{}
    }
    return $entries
}

function Write-QuotaCache {
    param(
        [string]$CachePath,
        $Entries
    )
    $directory = Split-Path -Parent $CachePath
    if ($directory -and !(Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $cache = [pscustomobject][ordered]@{ version = 1; files = @($Entries) }
    $json = $cache | ConvertTo-Json -Depth 8
    $temp = $CachePath + '.tmp-' + [guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $CachePath) {
            $backup = $CachePath + '.bak-' + [guid]::NewGuid().ToString('N')
            try {
                [IO.File]::Replace($temp, $CachePath, $backup)
            } finally {
                if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
            }
        } else {
            [IO.File]::Move($temp, $CachePath)
        }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

# Parses session log bytes starting at Offset. A trailing line without a
# newline is only consumed when it already parses as complete JSON, so a
# half-written line is retried on the next refresh instead of being lost.
function Read-CodexSessionSegment {
    param(
        [string]$Path,
        [long]$Offset,
        $PreviousTotal
    )
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        if ($Offset -gt 0) { $null = $stream.Seek($Offset, [IO.SeekOrigin]::Begin) }
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            $bytes = $memory.ToArray()
        } finally {
            $memory.Dispose()
        }
    } finally {
        $stream.Dispose()
    }

    $consume = $bytes.Length
    if ($bytes.Length -gt 0 -and $bytes[$bytes.Length - 1] -ne 10) {
        $lastNewline = -1
        for ($index = $bytes.Length - 1; $index -ge 0; $index--) {
            if ($bytes[$index] -eq 10) { $lastNewline = $index; break }
        }
        $tailStart = $lastNewline + 1
        $tail = [Text.Encoding]::UTF8.GetString($bytes, $tailStart, $bytes.Length - $tailStart).Trim()
        $tailComplete = $false
        if ($tail) {
            try {
                $null = ConvertFrom-Json -InputObject $tail -ErrorAction Stop
                $tailComplete = $true
            } catch { }
        } else {
            $tailComplete = $true
        }
        if (!$tailComplete) { $consume = $tailStart }
    }

    $events = @()
    $limits = $null
    $limitsTime = [datetimeoffset]::MinValue
    $previousTotal = $PreviousTotal
    if ($consume -gt 0) {
        $text = [Text.Encoding]::UTF8.GetString($bytes, 0, $consume)
        if ($Offset -eq 0 -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) {
            $text = $text.Substring(1)
        }
        foreach ($line in ($text -split "`n")) {
            $line = $line.TrimEnd("`r")
            if (!$line.Contains('"token_count"')) { continue }
            try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            if ($event.type -ne 'event_msg' -or $event.payload.type -ne 'token_count') { continue }
            try { $time = [datetimeoffset]$event.timestamp } catch { continue }
            $eventLimits = $event.payload.rate_limits
            if (($eventLimits.primary -or $eventLimits.secondary) -and $eventLimits.limit_id -in $null, 'codex' -and $time -gt $limitsTime) {
                $limits = $eventLimits
                $limitsTime = $time
            }
            $usage = $event.payload.info.last_token_usage
            $total = $event.payload.info.total_token_usage
            if (!$usage -or !$total) { continue }
            $currentTotal = [long]$total.total_tokens
            if ($null -ne $previousTotal -and $currentTotal -eq [long]$previousTotal) { continue }
            $previousTotal = $currentTotal
            $events += [pscustomobject][ordered]@{
                t = $time.ToUnixTimeSeconds()
                i = [long]$usage.input_tokens
                o = [long]$usage.output_tokens
            }
        }
    }

    [pscustomobject]@{
        Events = $events
        Limits = $limits
        LimitsTime = $limitsTime
        PreviousTotal = $previousTotal
        NewOffset = $Offset + $consume
        BytesRead = [long]$bytes.Length
    }
}

function Test-QuotaNumber {
    param($Value)
    return ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal])
}

# Instruction text the user pastes to their own Muse so it syncs their
# quota to the file above. The widget cannot read Muse quota itself and
# cannot ask Muse for permission; this one paste is the whole setup.
function Get-MuseSyncPrompt {
    return @'
请帮我把我的 Muse 额度定时同步到这台 Windows 电脑，供 Quota 小窗显示：
每 30 分钟读取一次我的 Muse 用量（本周额度已用百分比、重置时间、额外 token 已用百分比与剩余量），
写入文件 %LOCALAPPDATA%\GPT quota\muse-quota.json（单行 JSON，覆盖写入）：
{"provider":"Muse","updated_at":<当前Unix秒>,"weekly_used_percent":<0-100数字>,"weekly_resets_at":<重置时间Unix秒>,"additional_tokens_remaining":<整数或null>,"additional_used_percent":<0-100数字或null>}
电脑离线时跳过、不要打扰我；只写这一个文件，不读不改我电脑上其他文件。先立即同步一次让我确认小窗能显示。
'@
}

# Muse quota lives server-side with no local log or API, so Muse syncs a
# small JSON file to this PC and the widget only reads it:
#   { "provider": "Muse", "updated_at": <unix seconds>,
#     "weekly_used_percent": <0-100>, "weekly_resets_at": <unix seconds>,
#     "additional_tokens_remaining": <integer or null>,
#     "additional_used_percent": <0-100 or null> }
# A missing, corrupt, or invalid file is a no-data state, never an error.
# Stale data is still returned; the UI labels it with its sync time.
function Read-MuseUsage {
    param(
        [string]$MusePath,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )
    $result = [pscustomobject][ordered]@{
        Provider = 'Muse'
        Source = 'None'
        Input = 0L
        Output = 0L
        Events = 0
        MonthInput = 0L
        MonthOutput = 0L
        Limits = $null
        Observed = [datetimeoffset]::MinValue.ToString('o')
        HasData = $false
        IsStale = $false
        UpdatedAt = $null
        WeeklyUsedPercent = $null
        WeeklyResetsAt = $null
        AdditionalTokensRemaining = $null
        AdditionalUsedPercent = $null
    }
    try {
        $path = Get-MuseQuotaPath $MusePath
        if (!(Test-Path -LiteralPath $path)) { return $result }
        $data = ConvertFrom-Json ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)) -ErrorAction Stop
        if (!$data -or $data -is [string] -or $data -is [array]) { return $result }
        if ($null -ne $data.provider -and [string]$data.provider -ne 'Muse') { return $result }
        if (!(Test-QuotaNumber $data.updated_at) -or [double]$data.updated_at -le 0) { return $result }
        if (!(Test-QuotaNumber $data.weekly_used_percent)) { return $result }
        $weeklyUsed = [double]$data.weekly_used_percent
        if ($weeklyUsed -lt 0 -or $weeklyUsed -gt 100) { return $result }
        if (!(Test-QuotaNumber $data.weekly_resets_at) -or [double]$data.weekly_resets_at -le 0) { return $result }
        $additionalRemaining = $null
        if ($null -ne $data.additional_tokens_remaining) {
            if (!(Test-QuotaNumber $data.additional_tokens_remaining) -or [double]$data.additional_tokens_remaining -lt 0) { return $result }
            $additionalRemaining = [long][Math]::Round([double]$data.additional_tokens_remaining, 0, [MidpointRounding]::AwayFromZero)
        }
        $additionalUsed = $null
        if ($null -ne $data.additional_used_percent) {
            if (!(Test-QuotaNumber $data.additional_used_percent)) { return $result }
            $additionalUsed = [double]$data.additional_used_percent
            if ($additionalUsed -lt 0 -or $additionalUsed -gt 100) { return $result }
        }
        $updatedAt = [long][Math]::Round([double]$data.updated_at, 0, [MidpointRounding]::AwayFromZero)
        $resetsAt = [long][Math]::Round([double]$data.weekly_resets_at, 0, [MidpointRounding]::AwayFromZero)
        $result.Source = 'Sync'
        $result.HasData = $true
        $result.UpdatedAt = $updatedAt
        $result.WeeklyUsedPercent = $weeklyUsed
        $result.WeeklyResetsAt = $resetsAt
        $result.AdditionalTokensRemaining = $additionalRemaining
        $result.AdditionalUsedPercent = $additionalUsed
        $result.Limits = [pscustomobject]@{
            primary = [pscustomobject]@{
                used_percent = $weeklyUsed
                window_minutes = 10080
                resets_at = $resetsAt
            }
        }
        $result.Observed = [datetimeoffset]::FromUnixTimeSeconds($updatedAt).ToString('o')
        $result.IsStale = ($Now - [datetimeoffset]::FromUnixTimeSeconds($updatedAt)).TotalMinutes -gt 30
        return $result
    } catch {
        return $result
    }
}

# Pure display model for the Muse page so the layout text is testable
# without WinForms. Widget.ps1 only copies these strings into controls.
function Format-MuseQuotaDisplay {
    param(
        $Data,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )
    $display = [pscustomobject][ordered]@{
        Heading = 'Quota  /  Muse 本周额度'
        QuotaHeading = 'Muse 剩余额度'
        TotalText = '—'
        DetailsText = '暂无 Muse 额度数据，等待同步'
        MonthLabel = '额外 Token  —'
        MonthDetails = '等待同步'
        WeeklyCaption = '暂无额度记录'
        WeeklyResetText = ''
        WeeklyRemaining = $null
        WeeklyColorName = 'Green'
        WeeklyExpired = $false
        AdditionalCaption = '额外 Token  ·  暂无记录'
        AdditionalResetText = ''
        AdditionalRemaining = $null
        AdditionalColorName = 'Green'
        RecordText = '暂无 Muse 额度数据，等待同步'
        LinkText = '点此复制同步指令，粘贴给你的 Muse'
        LinkAction = 'CopySyncPrompt'
    }
    if (!$Data -or !$Data.HasData) { return $display }

    $remaining = [Math]::Min(100.0, [Math]::Max(0.0, 100.0 - [double]$Data.WeeklyUsedPercent))
    $display.TotalText = '剩 {0}' -f (Format-RemainingPercent $remaining)
    $display.DetailsText = '本周已用 {0}' -f (Format-RemainingPercent ([double]$Data.WeeklyUsedPercent))
    $display.MonthLabel = '额外 Token  {0}' -f (Format-TokenCount $Data.AdditionalTokensRemaining)
    if ($null -ne $Data.AdditionalUsedPercent) {
        $display.MonthDetails = '额外额度已用 {0}' -f (Format-RemainingPercent ([double]$Data.AdditionalUsedPercent))
    } elseif ($null -ne $Data.AdditionalTokensRemaining) {
        $display.MonthDetails = '额外额度余额'
    } else {
        $display.MonthDetails = '暂无记录'
    }

    $weeklyRow = Format-QuotaRow ([pscustomobject]@{
        used_percent = [double]$Data.WeeklyUsedPercent
        window_minutes = 10080
        resets_at = [long]$Data.WeeklyResetsAt
    }) $Now
    if ($weeklyRow) {
        $display.WeeklyCaption = $weeklyRow.Caption
        $display.WeeklyResetText = $weeklyRow.ResetText
        $display.WeeklyRemaining = $weeklyRow.Remaining
        $display.WeeklyColorName = $weeklyRow.ColorName
        $display.WeeklyExpired = $weeklyRow.IsExpired
    }

    if ($null -ne $Data.AdditionalUsedPercent) {
        $additionalRemaining = [Math]::Min(100.0, [Math]::Max(0.0, 100.0 - [double]$Data.AdditionalUsedPercent))
        $display.AdditionalCaption = '额外 Token  ·  剩 {0}' -f (Format-RemainingPercent $additionalRemaining)
        $display.AdditionalRemaining = $additionalRemaining
        $display.AdditionalColorName = Get-QuotaColorName $additionalRemaining
        if ($null -ne $Data.AdditionalTokensRemaining) {
            $display.AdditionalResetText = '余额 {0}' -f (Format-TokenCount $Data.AdditionalTokensRemaining)
        }
    } elseif ($null -ne $Data.AdditionalTokensRemaining) {
        $display.AdditionalCaption = '额外 Token  ·  余额 {0}' -f (Format-TokenCount $Data.AdditionalTokensRemaining)
    }

    $synced = [datetimeoffset]::FromUnixTimeSeconds([long]$Data.UpdatedAt).ToLocalTime()
    $display.LinkText = '额度由 Muse 同步 · {0:MM-dd HH:mm}' -f $synced
    $display.LinkAction = 'None'
    $display.RecordText = ''
    if ($Data.IsStale) {
        $display.RecordText = '数据较旧 · 同步于 {0:MM-dd HH:mm}' -f $synced
    }
    return $display
}

function Read-Usage {
    param(
        [string]$Provider = 'Codex',
        [string]$SessionRoot,
        [string]$CachePath,
        [string]$MusePath,
        [datetimeoffset]$Now = [datetimeoffset]::Now,
        [switch]$SkipAccountQuota,
        [switch]$IncludeStats
    )
    if ($Provider -eq 'Muse') { return Read-MuseUsage -MusePath $MusePath -Now $Now }
    if ($Provider -ne 'Codex') { throw "Unsupported provider: $Provider" }
    $Provider = 'Codex'
    $providerKey = $Provider.ToLowerInvariant()
    if ($SessionRoot) {
        $root = $SessionRoot
    } elseif ($env:GPT_QUOTA_SESSION_ROOT) {
        $root = $env:GPT_QUOTA_SESSION_ROOT
    } else {
        $root = Get-CodexSessionRoot
    }
    $cacheFile = Get-QuotaCachePath $CachePath
    $midnight = $Now.LocalDateTime.Date
    $monthStart = [datetime]::new($midnight.Year, $midnight.Month, 1)
    $monthEnd = $monthStart.AddMonths(1)

    $files = @(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    $cache = Read-QuotaCache $cacheFile
    $existingPaths = @{}
    $entriesOut = @($cache.Values | Where-Object { $_.provider -ne $providerKey })
    $latest = $null
    $latestTime = [datetimeoffset]::MinValue
    $inputTokens = 0L
    $outputTokens = 0L
    $monthInput = 0L
    $monthOutput = 0L
    $todayEvents = 0
    $dirty = $false
    $stats = [pscustomobject]@{
        FilesTotal = $files.Count
        FilesRead = 0
        FilesFromCache = 0
        FilesSkipped = 0
        BytesRead = 0L
    }

    foreach ($file in $files) {
        $existingPaths[$file.FullName] = $true
        $entry = $cache[$file.FullName]
        if ($entry -and $entry.provider -ne $providerKey) { $entry = $null }
        $mtimeUtc = $file.LastWriteTimeUtc.ToString('o')
        $isMonthFile = $file.LastWriteTime -ge $monthStart

        if ($entry -and [long]$entry.length -eq $file.Length -and ([datetimeoffset]$entry.mtime_utc).UtcDateTime -eq $file.LastWriteTimeUtc) {
            # Unchanged file: reuse cached events without opening it.
            $stats.FilesFromCache++
        } elseif (!$isMonthFile -and !$entry -and $latest) {
            # Older than this month and a quota record is already known from a
            # newer file: parsing it could not change this month's totals.
            # Files from this month are never skipped, so month data cannot
            # be lost to this shortcut.
            $stats.FilesSkipped++
            continue
        } else {
            $append = $false
            $segment = $null
            if ($entry -and $file.Length -gt [long]$entry.length -and
                $file.LastWriteTimeUtc -ge ([datetimeoffset]$entry.mtime_utc).UtcDateTime) {
                # Grew since last parse: only the appended bytes are new.
                # Shrunk, same-size-but-touched, or mtime moved backwards
                # all fall through to a full reparse below.
                $append = $true
            }
            try {
                if ($append) {
                    $segment = Read-CodexSessionSegment $file.FullName ([long]$entry.offset) $entry.previous_total
                    $mergedEvents = @($entry.events) + @($segment.Events)
                    $mergedLimits = $entry.limits
                    $mergedLimitsTime = $entry.limits_time
                    if ($segment.Limits -and (!$mergedLimitsTime -or $segment.LimitsTime -gt [datetimeoffset]$mergedLimitsTime)) {
                        $mergedLimits = $segment.Limits
                        $mergedLimitsTime = $segment.LimitsTime.ToString('o')
                    }
                } else {
                    $segment = Read-CodexSessionSegment $file.FullName 0 $null
                    $mergedEvents = @($segment.Events)
                    $mergedLimits = $segment.Limits
                    $mergedLimitsTime = $null
                    if ($segment.Limits) { $mergedLimitsTime = $segment.LimitsTime.ToString('o') }
                }
            } catch {
                if (!$entry) { continue }
                # Keep serving the stale cache entry if the file is briefly
                # unreadable instead of dropping its usage from the totals.
                $stats.FilesFromCache++
            }
            if ($segment) {
                $stats.FilesRead++
                $stats.BytesRead += $segment.BytesRead
                $entry = [pscustomobject][ordered]@{
                    provider = $providerKey
                    path = $file.FullName
                    offset = [long]$segment.NewOffset
                    length = [long][Math]::Max($file.Length, $segment.NewOffset)
                    mtime_utc = $mtimeUtc
                    previous_total = $segment.PreviousTotal
                    events = @($mergedEvents)
                    limits = $mergedLimits
                    limits_time = $mergedLimitsTime
                }
                $dirty = $true
                $segment = $null
            }
        }

        $entriesOut += $entry
        $keptEvents = @()
        foreach ($event in @($entry.events)) {
            $local = [datetimeoffset]::FromUnixTimeSeconds([long]$event.t).LocalDateTime
            if ($local -lt $monthStart) {
                # Last month's events are no longer needed; drop them from
                # the cache so it stays bounded to the current month.
                $dirty = $true
                continue
            }
            $keptEvents += $event
            if ($local -lt $monthEnd) {
                $monthInput += [long]$event.i
                $monthOutput += [long]$event.o
            }
            if ($local -ge $midnight) {
                $inputTokens += [long]$event.i
                $outputTokens += [long]$event.o
                $todayEvents++
            }
        }
        if ($keptEvents.Count -ne @($entry.events).Count) { $entry.events = $keptEvents }
        if ($entry.limits -and $entry.limits_time -and ([datetimeoffset]$entry.limits_time) -gt $latestTime) {
            $latest = $entry.limits
            $latestTime = [datetimeoffset]$entry.limits_time
        }
    }

    foreach ($cachedPath in @($cache.Keys)) {
        if ($cache[$cachedPath].provider -eq $providerKey -and !$existingPaths.ContainsKey($cachedPath)) { $dirty = $true }
    }
    if ($dirty) {
        try { Write-QuotaCache $cacheFile $entriesOut } catch { }
    }

    $source = 'Log'
    if (!$SkipAccountQuota -and $env:GPT_QUOTA_SKIP_ACCOUNT -ne '1') {
        $accountQuota = Read-CodexAccountQuota
        if ($accountQuota) {
            $source = 'Account'
            $latest = $accountQuota
            $latestTime = $Now
        }
    }

    $result = [pscustomobject][ordered]@{
        Provider = $Provider
        Source = $source
        Input = $inputTokens
        Output = $outputTokens
        Events = $todayEvents
        MonthInput = $monthInput
        MonthOutput = $monthOutput
        Limits = $latest
        Observed = $latestTime.ToString('o')
        HasData = ($null -ne $latest)
    }
    if ($IncludeStats) {
        $result | Add-Member -NotePropertyName CacheStats -NotePropertyValue $stats
    }
    return $result
}
