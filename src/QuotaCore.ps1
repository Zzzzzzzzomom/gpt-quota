# Quota core logic: usage parsing with an on-disk incremental cache, account
# quota lookup, and quota display formatting.
# Formatting and cache functions are provider-agnostic. Provider-specific
# pieces (session log format, account lookup, default paths) are named after
# their provider (currently only Codex) so another AI tool can plug in as a
# second provider without changing the generic layer or the cache format:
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
    if ($value -le 25) { return 'Orange' }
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

function Read-Usage {
    param(
        [string]$Provider = 'Codex',
        [string]$SessionRoot,
        [string]$CachePath,
        [datetimeoffset]$Now = [datetimeoffset]::Now,
        [switch]$SkipAccountQuota,
        [switch]$IncludeStats
    )
    if ($Provider -ne 'Codex') { throw "Unsupported provider: $Provider" }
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
    }
    if ($IncludeStats) {
        $result | Add-Member -NotePropertyName CacheStats -NotePropertyValue $stats
    }
    return $result
}
