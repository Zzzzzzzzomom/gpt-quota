# Codex Quota tests. Pure PowerShell assertions, no Pester dependency.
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
    Assert-Equal 'Orange' (Get-QuotaColorName 10.1) 'color just above 10'
    Assert-Equal 'Orange' (Get-QuotaColorName 25) 'color at 25 percent'
    Assert-Equal 'Green' (Get-QuotaColorName 25.1) 'color just above 25'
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

    # ---- Widget -Check stays compatible end to end ----
    $f7 = New-Fixture
    $null = Write-Session $f7 'a.jsonl' @(
        (New-TokenLine (LocalDto 2026 12 19 9) 100 10 110 (New-Limits 20))
    ) $mtime
    $oldRoot = $env:GPT_QUOTA_SESSION_ROOT
    $oldCache = $env:GPT_QUOTA_CACHE_PATH
    $oldSkip = $env:GPT_QUOTA_SKIP_ACCOUNT
    try {
        $env:GPT_QUOTA_SESSION_ROOT = $f7.Sessions
        $env:GPT_QUOTA_CACHE_PATH = $f7.Cache
        $env:GPT_QUOTA_SKIP_ACCOUNT = '1'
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
    } finally {
        $env:GPT_QUOTA_SESSION_ROOT = $oldRoot
        $env:GPT_QUOTA_CACHE_PATH = $oldCache
        $env:GPT_QUOTA_SKIP_ACCOUNT = $oldSkip
    }
} finally {
    foreach ($dir in $script:TempDirs) {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Passed: $script:Passed  Failed: $script:Failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
