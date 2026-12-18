# Quota tests. Pure PowerShell assertions, no Pester dependency.
# Run with Windows PowerShell 5.1 or PowerShell 7:
#   powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path (Join-Path $repoRoot 'src') 'QuotaCore.ps1')

$script:Passed = 0
$script:Failed = 0
function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    if ("$Expected" -eq "$Actual") {
        $script:Passed++
    } else {
        $script:Failed++
        Write-Host "FAIL: $Name (expected [$Expected], got [$Actual])"
    }
}
function Assert-True {
    param([bool]$Condition, [string]$Name)
    Assert-Equal 'True' "$Condition" $Name
}

function LocalDto {
    param([int]$Year, [int]$Month, [int]$Day, [int]$Hour = 0, [int]$Minute = 0, [int]$Second = 0)
    [datetimeoffset]::new([datetime]::new($Year, $Month, $Day, $Hour, $Minute, $Second))
}
function New-Limit {
    param([double]$Used, [long]$WindowMinutes, [long]$ResetsAt)
    [pscustomobject]@{ used_percent = $Used; window_minutes = $WindowMinutes; resets_at = $ResetsAt }
}
function New-TokenLine {
    param(
        [datetimeoffset]$Time,
        [long]$InputTokens,
        [long]$OutputTokens,
        [long]$TotalTokens,
        $Limits = $null
    )
    $payload = [ordered]@{
        type = 'token_count'
        info = [ordered]@{
            last_token_usage = [ordered]@{ input_tokens = $InputTokens; output_tokens = $OutputTokens; total_tokens = $InputTokens + $OutputTokens }
            total_token_usage = [ordered]@{ input_tokens = $TotalTokens; output_tokens = 0; total_tokens = $TotalTokens }
        }
    }
    if ($Limits) { $payload['rate_limits'] = $Limits }
    [ordered]@{ timestamp = $Time.ToString('o'); type = 'event_msg'; payload = $payload } |
        ConvertTo-Json -Compress -Depth 8
}
function New-Limits {
    param([double]$Used, $LimitId = 'codex')
    $limits = [ordered]@{
        primary = [ordered]@{ used_percent = $Used; window_minutes = 300; resets_at = 1893456000 }
        secondary = [ordered]@{ used_percent = $Used; window_minutes = 10080; resets_at = 1893456000 }
    }
    if ($null -ne $LimitId) { $limits['limit_id'] = $LimitId }
    return $limits
}
$script:TempDirs = @()
function New-Fixture {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('gpt-quota-tests-' + [guid]::NewGuid().ToString('N'))
    $sessions = Join-Path $dir 'sessions'
    New-Item -ItemType Directory -Path $sessions -Force | Out-Null
    $script:TempDirs += $dir
    [pscustomobject]@{ Dir = $dir; Sessions = $sessions; Cache = Join-Path $dir 'usage-cache.json' }
}
function Write-Session {
    param($Fixture, [string]$Name, [string[]]$Lines, [datetime]$Mtime)
    $path = Join-Path $Fixture.Sessions $Name
    [IO.File]::WriteAllText($path, (($Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
    if ($Mtime) { [IO.File]::SetLastWriteTime($path, $Mtime) }
    return $path
}
function Read-FixtureUsage {
    param($Fixture, [datetimeoffset]$Now)
    Read-Usage -SessionRoot $Fixture.Sessions -CachePath $Fixture.Cache -Now $Now -SkipAccountQuota -IncludeStats
}

try {
    # ---- Formatting: window labels ----
    Assert-Equal '30 分钟额度' (Format-QuotaWindowLabel 30) 'label 30 minutes'
    Assert-Equal '45 分钟额度' (Format-QuotaWindowLabel 45) 'label 45 minutes'
    Assert-Equal '5 小时额度' (Format-QuotaWindowLabel 300) 'label 5 hours'
    Assert-Equal '7 天额度' (Format-QuotaWindowLabel 10080) 'label 7 days not 168 hours'
    Assert-Equal '1 天额度' (Format-QuotaWindowLabel 1440) 'label 1 day'
    Assert-Equal '1 小时 30 分钟额度' (Format-QuotaWindowLabel 90) 'label 90 minutes'
    Assert-Equal '额度' (Format-QuotaWindowLabel 0) 'label unknown window'

    # ---- Formatting: countdown ----
    $now = LocalDto 2026 12 19 12 0 0
    Assert-Equal '还有 2小时13分' (Format-QuotaCountdown $now.AddHours(2).AddMinutes(13) $now) 'countdown hours+minutes'
    Assert-Equal '还有 3天4小时' (Format-QuotaCountdown $now.AddDays(3).AddHours(4).AddMinutes(30) $now) 'countdown days+hours'
    Assert-Equal '还有不到1分钟' (Format-QuotaCountdown $now.AddSeconds(30) $now) 'countdown under a minute'
    Assert-Equal '还有 45分' (Format-QuotaCountdown $now.AddMinutes(45) $now) 'countdown minutes only'
    Assert-Equal '还有 2小时' (Format-QuotaCountdown $now.AddHours(2) $now) 'countdown whole hours'
    Assert-Equal '还有 3天' (Format-QuotaCountdown $now.AddDays(3) $now) 'countdown whole days'

    # ---- Formatting: remaining percent and color bands ----
    Assert-Equal '73%' (Format-RemainingPercent 73.4) 'remaining rounds down'
    Assert-Equal '74%' (Format-RemainingPercent 73.5) 'remaining rounds half up'
    Assert-Equal '<1%' (Format-RemainingPercent 0.4) 'remaining under 1 percent'
    Assert-Equal '0%' (Format-RemainingPercent 0) 'remaining zero'
    Assert-Equal '100%' (Format-RemainingPercent 100) 'remaining full'
    Assert-Equal 'Red' (Get-QuotaColorName 10) 'color at 10 percent'
    Assert-Equal 'Red' (Get-QuotaColorName 0) 'color at 0 percent'
    Assert-Equal 'Yellow' (Get-QuotaColorName 11) 'color at 11 percent'
    Assert-Equal 'Yellow' (Get-QuotaColorName 20) 'color at 20 percent'
    Assert-Equal 'Green' (Get-QuotaColorName 21) 'color at 21 percent'
    Assert-Equal 'Yellow' (Get-QuotaColorName 10.1) 'color just above 10'
    Assert-Equal 'Green' (Get-QuotaColorName 20.1) 'color just above 20'
    Assert-Equal 'Green' (Get-QuotaColorName 80) 'color healthy'

    # ---- Sorting quota rows by window length, not slot ----
    $reversed = [pscustomobject]@{
        primary = New-Limit 20 10080 1893456000
        secondary = New-Limit 30 300 1893456000
    }
    $sorted = Sort-QuotaLimits $reversed
    Assert-Equal 2 $sorted.Count 'sort keeps both windows'
    Assert-Equal 300 $sorted[0].window_minutes 'sort puts 5 hour window first'
    Assert-Equal 10080 $sorted[1].window_minutes 'sort puts weekly window second'
    $single = Sort-QuotaLimits ([pscustomobject]@{ secondary = New-Limit 20 10080 1893456000 })
    Assert-Equal 1 $single.Count 'sort single window'
    Assert-Equal 0 (Sort-QuotaLimits $null).Count 'sort no limits'

    # ---- Whole quota row formatting ----
    $resetAt = [datetimeoffset]::new($now.AddDays(3).AddHours(4).UtcDateTime).ToUnixTimeSeconds()
    $row = Format-QuotaRow (New-Limit 99.6 10080 $resetAt) $now
    Assert-True ($row.Caption -like '7 天额度*剩 <1%') 'row caption weekly under 1 percent'
    Assert-True ($row.ResetText -like '*重置 · 还有 3天4小时') 'row reset countdown'
    Assert-Equal 'Red' $row.ColorName 'row low quota is red'
    $expired = Format-QuotaRow (New-Limit 50 300 ($now.AddHours(-1).ToUnixTimeSeconds())) $now
    Assert-Equal '5 小时额度  ·  待更新' $expired.Caption 'row expired caption'
    Assert-Equal '' $expired.ResetText 'row expired has no reset line'
    Assert-True $expired.IsExpired 'row expired flag'
    Assert-Equal '' "$(Format-QuotaRow $null $now)" 'row null limit'

    # ---- Aggregation, dedup, limit_id filter, latest quota ----
    $f1 = New-Fixture
    $lines = @(
        (New-TokenLine (LocalDto 2026 11 30 23) 1000 100 1100 (New-Limits 5)),
        '{"timestamp":"2026-12-01T09:00:00+08:00","type":"event_msg","payload":{"type":"agent_message","message":"SECRET_MARKER"}}',
        (New-TokenLine (LocalDto 2026 12 1 10) 100 10 1210),
        (New-TokenLine (LocalDto 2026 12 19 9) 50 5 1265 (New-Limits 20)),
        (New-TokenLine (LocalDto 2026 12 19 9 1) 999 999 1265),
        (New-TokenLine (LocalDto 2026 12 19 10) 10 1 1276 (New-Limits 88 'other'))
    )
    $null = Write-Session $f1 'a.jsonl' $lines ([datetime]::new(2026, 12, 19, 12, 0, 0))
    $usage = Read-FixtureUsage $f1 $now
    Assert-Equal 'Log' $usage.Source 'aggregation source is log'
    Assert-Equal 160 $usage.MonthInput 'month input excludes last month and duplicates'
    Assert-Equal 16 $usage.MonthOutput 'month output'
    Assert-Equal 60 $usage.Input 'today input'
    Assert-Equal 6 $usage.Output 'today output'
    Assert-Equal 2 $usage.Events 'today event count after dedup'
    Assert-Equal 20 $usage.Limits.primary.used_percent 'latest codex quota wins, other limit_id ignored'
    $cacheText = [IO.File]::ReadAllText($f1.Cache)
    Assert-True (!$cacheText.Contains('SECRET_MARKER')) 'cache stores no conversation content'

    # ---- Cross-month boundary ----
    $f2 = New-Fixture
    $lines = @(
        (New-TokenLine (LocalDto 2026 12 31 23 59) 500 50 550),
        (New-TokenLine (LocalDto 2027 1 1 0 0) 100 10 660),
        (New-TokenLine (LocalDto 2027 1 15 8) 30 3 693)
    )
    $null = Write-Session $f2 'a.jsonl' $lines ([datetime]::new(2027, 1, 15, 12, 0, 0))
    $usage = Read-FixtureUsage $f2 (LocalDto 2027 1 15 12)
    Assert-Equal 130 $usage.MonthInput 'cross-month month input'
    Assert-Equal 30 $usage.Input 'cross-month today input'
    Assert-Equal 1 $usage.Events 'cross-month today events'

    # ---- Incremental cache: unchanged, append, partial line ----
    $f3 = New-Fixture
    $mtime = [datetime]::new(2026, 12, 19, 11, 0, 0)
    $path = Write-Session $f3 'a.jsonl' @(
        (New-TokenLine (LocalDto 2026 12 19 9) 100 10 110),
        (New-TokenLine (LocalDto 2026 12 19 10) 200 20 330)
    ) $mtime
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 300 $usage.Input 'cache first run input'
    Assert-Equal 1 $usage.CacheStats.FilesRead 'cache first run reads file'
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 300 $usage.Input 'cache second run input'
    Assert-Equal 0 $usage.CacheStats.FilesRead 'cache second run reads nothing'
    Assert-Equal 1 $usage.CacheStats.FilesFromCache 'cache second run hits cache'
    Assert-Equal 0 $usage.CacheStats.BytesRead 'cache second run reads zero bytes'

    # Same length and mtime but different content must not be re-read.
    $text = [IO.File]::ReadAllText($path).Replace('"input_tokens":100', '"input_tokens":900')
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($path, $mtime)
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 300 $usage.Input 'unchanged length+mtime served from cache'

    # Append: only the new event counts, old events are not double-counted.
    $appendLine = New-TokenLine (LocalDto 2026 12 19 11) 40 4 374
    [IO.File]::AppendAllText($path, $appendLine + "`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($path, $mtime.AddMinutes(5))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 340 $usage.Input 'append counts only new event'
    Assert-Equal 3 $usage.Events 'append event count'
    Assert-Equal 1 $usage.CacheStats.FilesRead 'append re-reads the file'
    Assert-True ($usage.CacheStats.BytesRead -lt ([IO.FileInfo]::new($path)).Length) 'append reads fewer bytes than whole file'

    # Appended duplicate total_tokens is still deduplicated across the seam.
    $dupLine = New-TokenLine (LocalDto 2026 12 19 11 1) 999 999 374
    [IO.File]::AppendAllText($path, $dupLine + "`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($path, $mtime.AddMinutes(6))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 340 $usage.Input 'appended duplicate total ignored'

    # Half-written trailing line is held back, then counted once completed.
    $partialLine = New-TokenLine (LocalDto 2026 12 19 11 2) 7 1 382
    $half = [Math]::Floor($partialLine.Length / 2)
    [IO.File]::AppendAllText($path, $partialLine.Substring(0, $half), [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($path, $mtime.AddMinutes(7))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 340 $usage.Input 'partial line not counted yet'
    [IO.File]::AppendAllText($path, $partialLine.Substring($half) + "`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($path, $mtime.AddMinutes(8))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 347 $usage.Input 'completed line counted once'
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 347 $usage.Input 'completed line not double-counted from cache'

    # ---- Truncation forces a full reparse with dedup state reset ----
    $null = Write-Session $f3 'a.jsonl' @(
        (New-TokenLine (LocalDto 2026 12 19 11 30) 7 1 382)
    ) $mtime.AddMinutes(10)
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 7 $usage.Input 'truncated file reparsed from scratch'
    Assert-Equal 1 $usage.Events 'truncated file event count'

    # ---- Corrupt or outdated cache rebuilds silently ----
    [IO.File]::WriteAllText($f3.Cache, 'this is not json{{{', [Text.UTF8Encoding]::new($false))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 7 $usage.Input 'corrupt cache rebuilt'
    $rebuilt = ConvertFrom-Json ([IO.File]::ReadAllText($f3.Cache))
    Assert-Equal 1 $rebuilt.version 'rebuilt cache has current version'
    [IO.File]::WriteAllText($f3.Cache, '{"version":999,"files":[]}', [Text.UTF8Encoding]::new($false))
    $usage = Read-FixtureUsage $f3 $now
    Assert-Equal 7 $usage.Input 'outdated cache version rebuilt'

    # ---- Deleted file drops out of totals and cache ----
    $f4 = New-Fixture
    $keep = Write-Session $f4 'keep.jsonl' @((New-TokenLine (LocalDto 2026 12 19 9) 10 1 11)) $mtime
    $drop = Write-Session $f4 'drop.jsonl' @((New-TokenLine (LocalDto 2026 12 19 10) 20 2 22)) $mtime.AddMinutes(1)
    $usage = Read-FixtureUsage $f4 $now
    Assert-Equal 30 $usage.Input 'two files summed'
    Remove-Item -LiteralPath $drop -Force
    $usage = Read-FixtureUsage $f4 $now
    Assert-Equal 10 $usage.Input 'deleted file removed from totals'
    $cacheData = ConvertFrom-Json ([IO.File]::ReadAllText($f4.Cache))
    Assert-Equal 1 @($cacheData.files).Count 'deleted file removed from cache'

    # ---- Quota fallback from an older file; month data never skipped ----
    $f5 = New-Fixture
    $null = Write-Session $f5 'month.jsonl' @(
        (New-TokenLine (LocalDto 2026 12 19 9) 60 6 66)
    ) ([datetime]::new(2026, 12, 19, 12, 0, 0))
    $null = Write-Session $f5 'old-quota.jsonl' @(
        (New-TokenLine (LocalDto 2026 11 20 9) 500 50 550 (New-Limits 33))
    ) ([datetime]::new(2026, 11, 20, 12, 0, 0))
    $null = Write-Session $f5 'older.jsonl' @(
        (New-TokenLine (LocalDto 2026 11 10 9) 500 50 550 (New-Limits 44))
    ) ([datetime]::new(2026, 11, 10, 12, 0, 0))
    $usage = Read-FixtureUsage $f5 $now
    Assert-Equal 60 $usage.MonthInput 'month totals kept while seeking quota'
    Assert-Equal 33 $usage.Limits.primary.used_percent 'quota falls back to newest older file'
    Assert-Equal 1 $usage.CacheStats.FilesSkipped 'oldest file skipped once quota known'
    $usage = Read-FixtureUsage $f5 $now
    Assert-Equal 0 $usage.CacheStats.FilesRead 'quota fallback served from cache next run'
    Assert-Equal 33 $usage.Limits.primary.used_percent 'cached quota fallback stable'

    # ---- Missing session root is empty, not an error ----
    $f6 = New-Fixture
    $usage = Read-Usage -SessionRoot (Join-Path $f6.Dir 'does-not-exist') -CachePath $f6.Cache -Now $now -SkipAccountQuota
    Assert-Equal 0 $usage.Input 'missing root input zero'
    Assert-Equal '' "$($usage.Limits)" 'missing root no limits'

    # ---- Version comes from version.txt, not a hardcoded string ----
    $versionFile = Join-Path (Join-Path $repoRoot 'src') 'version.txt'
    Assert-Equal ([IO.File]::ReadAllText($versionFile)).Trim() (Get-QuotaVersion) 'version read from version.txt'
    $coreText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'QuotaCore.ps1'))
    Assert-True (!$coreText.Contains('"version":"1.')) 'no hardcoded client version in core'
    Assert-True (!$coreText.Contains('Windows.Forms')) 'core has no WinForms reference'
    $launcherText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Launcher.cs'))
    Assert-True (!$launcherText.Contains('OpenAI.Codex')) 'launcher does not auto-open ChatGPT/Codex app'

    # ---- Provider interface stays generic for a future second provider ----
    $usage = Read-FixtureUsage $f4 $now
    Assert-Equal 'Codex' $usage.Provider 'result carries provider name'
    $threw = $false
    try {
        $null = Read-Usage -Provider 'Nope' -SessionRoot $f4.Sessions -CachePath $f4.Cache -Now $now -SkipAccountQuota
    } catch { $threw = $true }
    Assert-True $threw 'unknown provider rejected'
    # A cache entry belonging to another provider must survive a Codex refresh.
    $cacheData = ConvertFrom-Json ([IO.File]::ReadAllText($f4.Cache))
    $otherEntry = [pscustomobject][ordered]@{
        provider = 'other-ai'; path = 'C:\\other\\session.jsonl'; offset = 10; length = 10
        mtime_utc = '2026-12-19T00:00:00.0000000+00:00'; previous_total = $null
        events = @(); limits = $null; limits_time = $null
    }
    $seeded = [pscustomobject][ordered]@{ version = 1; files = @($cacheData.files) + @($otherEntry) }
    [IO.File]::WriteAllText($f4.Cache, ($seeded | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    # Force a cache rewrite by appending to the Codex session file.
    [IO.File]::AppendAllText($keep, (New-TokenLine (LocalDto 2026 12 19 12) 1 1 12) + "`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTime($keep, $mtime.AddMinutes(30))
    $usage = Read-FixtureUsage $f4 $now
    Assert-Equal 11 $usage.Input 'codex totals unaffected by other provider entry'
    $cacheData = ConvertFrom-Json ([IO.File]::ReadAllText($f4.Cache))
    $providers = @($cacheData.files | ForEach-Object { $_.provider })
    Assert-True ($providers -contains 'other-ai') 'other provider cache entry retained'
    Assert-True ($providers -contains 'codex') 'codex cache entry tagged'

    # ---- Foreground process to provider mapping ----
    Assert-Equal 'Codex' (Get-ProviderForProcess 'ChatGPT' '') 'detect ChatGPT app as Codex'
    Assert-Equal 'Codex' (Get-ProviderForProcess 'codex' '') 'detect codex backend as Codex'
    Assert-Equal 'Codex' (Get-ProviderForProcess 'ChatGPT.exe' '') 'detect ChatGPT.exe as Codex'
    Assert-Equal 'Codex' (Get-ProviderForProcess 'something' 'C:\Program Files\WindowsApps\OpenAI.Codex_1.0\app\ChatGPT.exe') 'detect OpenAI.Codex path as Codex'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'Muse' '') 'detect Muse app'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'Muse.ChromeHost' '') 'detect Muse.ChromeHost'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'muse-app' '') 'detect muse-app'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'Meta Muse' '') 'detect Meta Muse'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'something' 'C:\Users\me\AppData\Local\Muse\Muse.exe') 'detect Muse directory segment'
    Assert-Equal 'Muse' (Get-ProviderForProcess 'something' '/opt/Muse/app') 'detect Muse path segment with slashes'
    Assert-Equal '' "$(Get-ProviderForProcess 'chrome' 'C:\Users\me\Muse\chrome.exe')" 'browser never detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'msedge' '')" 'edge never detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'powershell' '')" 'widget host never detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'pwsh' '')" 'pwsh never detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'GPT quota' '')" 'widget itself never detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'Weixin' '')" 'unrelated app not detected'
    Assert-Equal '' "$(Get-ProviderForProcess 'Museum' '')" 'similar name not detected'
    Assert-Equal '' "$(Get-ProviderForProcess '' '')" 'empty process not detected'

    # ---- Token balance formatting ----
    Assert-Equal '31B' (Format-TokenCount 31000000000) 'tokens 31B'
    Assert-Equal '1.2M' (Format-TokenCount 1200000) 'tokens 1.2M'
    Assert-Equal '345K' (Format-TokenCount 345000) 'tokens 345K'
    Assert-Equal '999' (Format-TokenCount 999) 'tokens under 1K'
    Assert-Equal '0' (Format-TokenCount 0) 'tokens zero'
    Assert-Equal '1K' (Format-TokenCount 1000) 'tokens exactly 1K'
    Assert-Equal '1M' (Format-TokenCount 999999) 'tokens promote instead of 1000K'
    Assert-Equal '12.3B' (Format-TokenCount 12345678901) 'tokens 12.3B'
    Assert-Equal '—' (Format-TokenCount $null) 'tokens null'
    Assert-Equal '—' (Format-TokenCount -5) 'tokens negative'

    # ---- Muse synced quota file ----
    $f8 = New-Fixture
    $museFile = Join-Path $f8.Dir 'muse-quota.json'
    function Write-MuseFile {
        param($Data)
        [IO.File]::WriteAllText($museFile, ($Data | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
    }
    $museValid = [ordered]@{
        provider = 'Muse'
        updated_at = $now.AddMinutes(-5).ToUnixTimeSeconds()
        weekly_used_percent = 52
        weekly_resets_at = $now.AddDays(2).AddHours(3).ToUnixTimeSeconds()
        additional_tokens_remaining = 31000000000
        additional_used_percent = 0
    }
    Write-MuseFile $museValid
    $usage = Read-Usage -Provider Muse -MusePath $museFile -Now $now
    Assert-Equal 'Muse' $usage.Provider 'muse provider name'
    Assert-Equal 'Sync' $usage.Source 'muse source is sync file'
    Assert-True $usage.HasData 'muse valid file has data'
    Assert-Equal 52 $usage.WeeklyUsedPercent 'muse weekly used percent'
    Assert-Equal 31000000000 $usage.AdditionalTokensRemaining 'muse additional balance'
    Assert-Equal 10080 $usage.Limits.primary.window_minutes 'muse weekly window is 7 days'
    Assert-True (!$usage.IsStale) 'muse fresh data not stale'
    $display = Format-MuseQuotaDisplay $usage $now
    Assert-Equal 'Quota  /  Muse 本周额度' $display.Heading 'muse heading'
    Assert-Equal '剩 48%' $display.TotalText 'muse big remaining'
    Assert-Equal '本周已用 52%' $display.DetailsText 'muse used line'
    Assert-Equal '额外 Token  31B' $display.MonthLabel 'muse additional balance label'
    Assert-True ($display.WeeklyCaption -like '7 天额度*剩 48%') 'muse weekly row caption'
    Assert-True ($display.WeeklyResetText -like '*重置 · 还有 2天3小时') 'muse weekly reset countdown'
    Assert-Equal 'Green' $display.WeeklyColorName 'muse weekly color healthy'
    Assert-Equal '额外 Token  ·  剩 100%' $display.AdditionalCaption 'muse additional row caption'
    Assert-Equal '余额 31B' $display.AdditionalResetText 'muse additional balance line'
    Assert-True ($display.LinkText -like '额度由 Muse 同步 · *') 'muse sync link text'
    Assert-Equal 'None' $display.LinkAction 'muse synced link is not clickable'
    Assert-Equal '' $display.RecordText 'muse fresh data has no stale note'

    # Missing, corrupt, and invalid files are a no-data state, not an error.
    $usage = Read-Usage -Provider Muse -MusePath (Join-Path $f8.Dir 'missing.json') -Now $now
    Assert-True (!$usage.HasData) 'muse missing file no data'
    Assert-Equal 'None' $usage.Source 'muse missing file source'
    $display = Format-MuseQuotaDisplay $usage $now
    Assert-Equal '暂无 Muse 额度数据，等待同步' $display.DetailsText 'muse no-data details'
    Assert-Equal '点此复制同步指令，粘贴给你的 Muse' $display.LinkText 'muse no-data link text'
    Assert-Equal 'CopySyncPrompt' $display.LinkAction 'muse no-data link copies sync prompt'
    Assert-Equal '—' $display.TotalText 'muse no-data total'
    [IO.File]::WriteAllText($museFile, 'not json{{{', [Text.UTF8Encoding]::new($false))
    $usage = Read-Usage -Provider Muse -MusePath $museFile -Now $now
    Assert-True (!$usage.HasData) 'muse corrupt file no data'
    $invalid = [ordered]@{}; foreach ($key in $museValid.Keys) { $invalid[$key] = $museValid[$key] }
    $invalid.weekly_used_percent = 150
    Write-MuseFile $invalid
    Assert-True (!(Read-Usage -Provider Muse -MusePath $museFile -Now $now).HasData) 'muse percent over 100 rejected'
    $invalid.weekly_used_percent = 52; $invalid.provider = 'Codex'
    Write-MuseFile $invalid
    Assert-True (!(Read-Usage -Provider Muse -MusePath $museFile -Now $now).HasData) 'muse wrong provider rejected'
    $invalid.provider = 'Muse'; $invalid.additional_tokens_remaining = -5
    Write-MuseFile $invalid
    Assert-True (!(Read-Usage -Provider Muse -MusePath $museFile -Now $now).HasData) 'muse negative balance rejected'
    $invalid.Remove('additional_tokens_remaining'); $invalid.Remove('weekly_used_percent')
    Write-MuseFile $invalid
    Assert-True (!(Read-Usage -Provider Muse -MusePath $museFile -Now $now).HasData) 'muse missing weekly percent rejected'

    # Stale data still shows, labelled with its sync time.
    $stale = [ordered]@{}; foreach ($key in $museValid.Keys) { $stale[$key] = $museValid[$key] }
    $stale.updated_at = $now.AddHours(-2).ToUnixTimeSeconds()
    Write-MuseFile $stale
    $usage = Read-Usage -Provider Muse -MusePath $museFile -Now $now
    Assert-True $usage.HasData 'muse stale data still returned'
    Assert-True $usage.IsStale 'muse stale flag after 30 minutes'
    $display = Format-MuseQuotaDisplay $usage $now
    Assert-Equal '剩 48%' $display.TotalText 'muse stale data still displayed'
    Assert-True ($display.RecordText -like '数据较旧 · 同步于 *') 'muse stale note with sync time'

    # Optional additional fields may both be null.
    $noAdditional = [ordered]@{}; foreach ($key in $museValid.Keys) { $noAdditional[$key] = $museValid[$key] }
    $noAdditional.additional_tokens_remaining = $null
    $noAdditional.additional_used_percent = $null
    Write-MuseFile $noAdditional
    $usage = Read-Usage -Provider Muse -MusePath $museFile -Now $now
    Assert-True $usage.HasData 'muse null additional fields accepted'
    $display = Format-MuseQuotaDisplay $usage $now
    Assert-Equal '额外 Token  —' $display.MonthLabel 'muse unknown balance label'
    Assert-Equal '额外 Token  ·  暂无记录' $display.AdditionalCaption 'muse unknown additional row'

    # Balance without a used percent shows the balance, no progress value.
    $balanceOnly = [ordered]@{}; foreach ($key in $museValid.Keys) { $balanceOnly[$key] = $museValid[$key] }
    $balanceOnly.additional_used_percent = $null
    Write-MuseFile $balanceOnly
    $display = Format-MuseQuotaDisplay (Read-Usage -Provider Muse -MusePath $museFile -Now $now) $now
    Assert-Equal '额外 Token  ·  余额 31B' $display.AdditionalCaption 'muse balance-only row'
    Assert-Equal '' "$($display.AdditionalRemaining)" 'muse balance-only has no progress'

    # Low weekly quota turns red like the Codex page.
    $low = [ordered]@{}; foreach ($key in $museValid.Keys) { $low[$key] = $museValid[$key] }
    $low.weekly_used_percent = 92
    Write-MuseFile $low
    $display = Format-MuseQuotaDisplay (Read-Usage -Provider Muse -MusePath $museFile -Now $now) $now
    Assert-Equal '剩 8%' $display.TotalText 'muse low quota big number'
    Assert-Equal 'Red' $display.WeeklyColorName 'muse low quota is red'

    # Environment override for the sync file path.
    Write-MuseFile $museValid
    $oldMusePath = $env:GPT_QUOTA_MUSE_PATH
    try {
        $env:GPT_QUOTA_MUSE_PATH = $museFile
        Assert-True (Read-Usage -Provider Muse -Now $now).HasData 'muse env path override'
    } finally {
        $env:GPT_QUOTA_MUSE_PATH = $oldMusePath
    }

    # Widget wiring: foreground detection, manual lock menu, constant title
    # (Update.ps1 finds the window by title to close it during an update).
    $widgetText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Widget.ps1'))
    Assert-True ($widgetText.Contains('GetForegroundWindow')) 'widget polls foreground window'
    Assert-True ($widgetText.Contains('自动识别软件')) 'widget has auto-detect menu item'
    Assert-True ($widgetText.Contains('手动显示 Muse')) 'widget has manual Muse menu item'
    Assert-True ($widgetText.Contains('复制 Muse 同步指令')) 'widget has copy sync prompt menu item'
    Assert-True ($widgetText.Contains('Clipboard]::SetText')) 'widget copies sync prompt to clipboard'
    Assert-True ($widgetText.Contains('已复制，去 Muse 粘贴发送并允许写入')) 'widget confirms copy in place'
    Assert-True ($widgetText.Contains("'使用说明'")) 'widget has guide menu item'
    Assert-True ($widgetText.Contains('Test-FirstRun')) 'widget checks first run on startup'
    Assert-True ($widgetText.Contains('置顶显示')) 'widget has topmost menu item'
    Assert-True ($widgetText.Contains('$window.TopMost = [bool]$settings.TopMost')) 'widget applies saved topmost'

    # First-run guide: text sections and one-time marker.
    $guideText = Get-QuotaGuideText
    foreach ($section in '自动识别', 'Codex', 'Muse', '复制 Muse 同步指令', '每 30 分钟', '不会开机自启', '不会自动打开 ChatGPT') {
        Assert-True ($guideText.Contains($section)) "guide mentions $section"
    }
    $settingsFile = Join-Path $f8.Dir 'settings.json'
    Assert-True (Test-FirstRun $settingsFile) 'first run when settings missing'
    Assert-True (!(Get-QuotaSettings $settingsFile).TopMost) 'topmost defaults off'
    Assert-True (Set-FirstRunDone $settingsFile) 'settings write succeeds'
    Assert-True (!(Test-FirstRun $settingsFile)) 'no guide after first run done'
    Assert-True ((Get-QuotaSettingsPath) -like '*settings.json') 'settings path name'
    $saved = Get-QuotaSettings $settingsFile
    $saved.TopMost = $true
    Assert-True (Save-QuotaSettings $saved $settingsFile) 'topmost save succeeds'
    $reloaded = Get-QuotaSettings $settingsFile
    Assert-True $reloaded.TopMost 'topmost persists across restart'
    Assert-True $reloaded.FirstRunDone 'first-run flag kept when saving topmost'
    [IO.File]::WriteAllText($settingsFile, 'corrupt{{{', [Text.UTF8Encoding]::new($false))
    $defaults = Get-QuotaSettings $settingsFile
    Assert-True (!$defaults.TopMost -and !$defaults.FirstRunDone) 'corrupt settings fall back to defaults'

    # Sync prompt the user pastes to their own Muse.
    $syncPrompt = Get-MuseSyncPrompt
    Assert-True ($syncPrompt.Contains('每 30 分钟')) 'sync prompt cadence'
    Assert-True ($syncPrompt.Contains('%LOCALAPPDATA%\GPT quota\muse-quota.json')) 'sync prompt target path'
    Assert-True (!$syncPrompt.Contains('C:\Users\')) 'sync prompt has no hardcoded user directory'
    foreach ($field in 'provider', 'updated_at', 'weekly_used_percent', 'weekly_resets_at', 'additional_tokens_remaining', 'additional_used_percent') {
        Assert-True ($syncPrompt.Contains($field)) "sync prompt schema field $field"
    }
    Assert-True ($syncPrompt.Contains('只写这一个文件')) 'sync prompt single-file scope'
    Assert-True ($syncPrompt.Contains('先立即同步一次')) 'sync prompt syncs immediately'
    Assert-True ($widgetText.Contains("`$window.Text = 'Quota'")) 'widget window title is Quota in both modes'
    Assert-True ($widgetText.Contains('Quota  /  Codex 今日 Token')) 'codex heading brand first'
    Assert-True ($widgetText.Contains('退出 Quota')) 'menu exit item renamed'
    Assert-True ($widgetText.Contains("`$tray.Text = 'Quota'")) 'tray text renamed'

    # ---- Rename to Quota: visible names change, internal ids stay ----
    $installText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Install.ps1'))
    Assert-True ($installText.Contains("DisplayName = 'Quota'")) 'uninstall list name is Quota'
    Assert-True ($installText.Contains("'Quota.lnk'")) 'start menu shortcut is Quota.lnk'
    Assert-True ($installText.Contains("'Codex Quota.lnk'")) 'install cleans old Codex Quota shortcut'
    Assert-True ($installText.Contains("'GPT quota.lnk'")) 'install cleans old GPT quota shortcut'
    Assert-True ($installText.Contains("'GPT quota.exe'")) 'exe name kept for upgrade compatibility'
    Assert-True ($installText.Contains("Join-Path `$env:LOCALAPPDATA 'GPT quota'")) 'install directory kept'
    Assert-True ($installText.Contains('Uninstall\GPTQuota')) 'registry key kept'
    $updateText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Update.ps1'))
    Assert-True ($updateText.Contains("FindWindow(`$null, 'Quota')")) 'update finds window by new title'
    Assert-True ($updateText.Contains("FindWindow(`$null, 'Codex Quota')")) 'update still finds pre-rename window'
    Assert-True ($updateText.Contains('GPT-quota-Setup.exe')) 'release asset name kept'
    Assert-True ($widgetText.Contains('Local\GPTQuota')) 'mutex name kept'
    $launcherCs = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Launcher.cs'))
    Assert-True ($launcherCs.Contains('"Quota"')) 'launcher dialog title renamed'
    Assert-True (!$launcherCs.Contains('Codex Quota')) 'launcher has no old visible name'
    $setupCs = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Setup.cs'))
    Assert-True (!$setupCs.Contains('Codex Quota')) 'setup has no old visible name'
    $readmeText = [IO.File]::ReadAllText((Join-Path $repoRoot 'README.md'))
    Assert-True ($readmeText.StartsWith('# Quota')) 'readme title renamed'

    # ---- Fullscreen detection and background theme ----
    $monitor = @{ Left = 0; Top = 0; Right = 1920; Bottom = 1080 }
    Assert-True (Test-FullscreenRect @{ Left = 0; Top = 0; Right = 1920; Bottom = 1080 } $monitor) 'exact cover is fullscreen'
    Assert-True (Test-FullscreenRect @{ Left = -2; Top = -2; Right = 1922; Bottom = 1082 } $monitor) 'overshoot is fullscreen'
    Assert-True (Test-FullscreenRect @{ Left = 1; Top = 1; Right = 1919; Bottom = 1079 } $monitor) 'within tolerance is fullscreen'
    Assert-True (!(Test-FullscreenRect @{ Left = 0; Top = 0; Right = 1920; Bottom = 1040 } $monitor)) 'maximized above taskbar is not fullscreen'
    Assert-True (!(Test-FullscreenRect @{ Left = 100; Top = 100; Right = 1200; Bottom = 800 } $monitor)) 'windowed app is not fullscreen'
    $secondMonitor = @{ Left = 1920; Top = -200; Right = 3840; Bottom = 880 }
    Assert-True (Test-FullscreenRect @{ Left = 1920; Top = -200; Right = 3840; Bottom = 880 } $secondMonitor) 'second monitor offset fullscreen'
    Assert-True (!(Test-FullscreenRect @{ Left = 1920; Top = -200; Right = 3840; Bottom = 840 } $secondMonitor)) 'second monitor maximized is not fullscreen'
    Assert-True (!(Test-FullscreenRect $null $monitor)) 'null window rect is not fullscreen'
    Assert-True (!(Test-FullscreenRect $monitor $null)) 'null monitor rect is not fullscreen'
    $blueTheme = Get-WidgetTheme $true $true
    Assert-Equal 'Blue' $blueTheme.Mode 'pinned over fullscreen uses blue background'
    Assert-Equal '#0F3568' $blueTheme.Background 'blue background is deep navy'
    Assert-Equal '#F9FAFC' $blueTheme.Text 'blue mode keeps white text'
    Assert-Equal 'Transparent' (Get-WidgetTheme $true $false).Mode 'pinned without fullscreen stays transparent'
    Assert-Equal 'Transparent' (Get-WidgetTheme $false $true).Mode 'unpinned over fullscreen stays transparent'
    Assert-Equal 'Transparent' (Get-WidgetTheme $false $false).Mode 'unpinned windowed stays transparent'
    Assert-True ($blueTheme.Track -ne $blueTheme.Background) 'blue mode track discernible from background'
    Assert-True ((Get-QuotaGuideText).Contains('深蓝色背景')) 'guide mentions fullscreen blue background'
    $widgetThemeText = [IO.File]::ReadAllText((Join-Path (Join-Path $repoRoot 'src') 'Widget.ps1'))
    Assert-True ($widgetThemeText.Contains('Test-FullscreenRect')) 'widget checks fullscreen rect'
    Assert-True ($widgetThemeText.Contains('Get-WidgetTheme')) 'widget applies theme by mode'
    Assert-True ($widgetThemeText.Contains('Shell_TrayWnd')) 'widget excludes taskbar from fullscreen'

    # ---- Widget -Check stays compatible end to end ----
    $f7 = New-Fixture
    $null = Write-Session $f7 'a.jsonl' @(
        (New-TokenLine (LocalDto 2026 12 19 9) 100 10 110 (New-Limits 20))
    ) $mtime
    $oldRoot = $env:GPT_QUOTA_SESSION_ROOT
    $oldCache = $env:GPT_QUOTA_CACHE_PATH
    $oldSkip = $env:GPT_QUOTA_SKIP_ACCOUNT
    $oldMuseEnv = $env:GPT_QUOTA_MUSE_PATH
    try {
        $env:GPT_QUOTA_SESSION_ROOT = $f7.Sessions
        $env:GPT_QUOTA_CACHE_PATH = $f7.Cache
        $env:GPT_QUOTA_SKIP_ACCOUNT = '1'
        $env:GPT_QUOTA_MUSE_PATH = $museFile
        $shell = (Get-Process -Id $PID).Path
        $widget = Join-Path (Join-Path $repoRoot 'src') 'Widget.ps1'
        $output = & $shell -NoProfile -ExecutionPolicy Bypass -File $widget -Check
        Assert-Equal 0 $LASTEXITCODE 'widget -check exit code'
        $data = ConvertFrom-Json ($output -join "`n")
        foreach ($field in 'Provider', 'Source', 'Input', 'Output', 'Events', 'MonthInput', 'MonthOutput', 'Limits', 'Observed') {
            Assert-True ($null -ne $data.PSObject.Properties[$field]) "widget -check has field $field"
        }
        Assert-Equal 'Codex' $data.Provider 'widget -check provider'
        Assert-Equal 100 $data.Input 'widget -check input'
        Assert-Equal 20 $data.Limits.primary.used_percent 'widget -check quota'
        $output = & $shell -NoProfile -ExecutionPolicy Bypass -File $widget -Check -Provider Muse
        Assert-Equal 0 $LASTEXITCODE 'widget -check muse exit code'
        $data = ConvertFrom-Json ($output -join "`n")
        Assert-Equal 'Muse' $data.Provider 'widget -check muse provider'
        Assert-True $data.HasData 'widget -check muse has data'
        Assert-Equal 52 $data.WeeklyUsedPercent 'widget -check muse weekly percent'
        Assert-Equal 31000000000 $data.AdditionalTokensRemaining 'widget -check muse balance'
    } finally {
        $env:GPT_QUOTA_SESSION_ROOT = $oldRoot
        $env:GPT_QUOTA_CACHE_PATH = $oldCache
        $env:GPT_QUOTA_SKIP_ACCOUNT = $oldSkip
        $env:GPT_QUOTA_MUSE_PATH = $oldMuseEnv
    }
} finally {
    foreach ($dir in $script:TempDirs) {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Passed: $script:Passed  Failed: $script:Failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
