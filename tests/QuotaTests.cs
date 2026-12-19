// Quota core tests. Plain assertions, no test framework dependency.
// Compile together with src/QuotaCore.cs and run; exit code 0 = all pass.
//   Windows: build.ps1 -Test   (or csc tests\QuotaTests.cs src\QuotaCore.cs)
//   Linux:   dotnet run with both files linked into a console project
// The cases mirror the script version's tests/Run-Tests.ps1 intent.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using Quota;

internal static class QuotaTests
{
    private static int passed;
    private static int failed;
    private static readonly List<string> tempDirs = new List<string>();

    private static void Eq(object expected, object actual, string name)
    {
        string e = expected == null ? "" : expected.ToString();
        string a = actual == null ? "" : actual.ToString();
        if (e == a) passed++;
        else
        {
            failed++;
            Console.WriteLine("FAIL: " + name + " (expected [" + e + "], got [" + a + "])");
        }
    }

    private static void True(bool condition, string name) { Eq("True", condition.ToString(), name); }

    private static DateTimeOffset Local(int y, int mo, int d, int h, int mi, int s)
    {
        return new DateTimeOffset(new DateTime(y, mo, d, h, mi, s));
    }
    private static DateTimeOffset Local(int y, int mo, int d, int h)
    {
        return Local(y, mo, d, h, 0, 0);
    }

    private static QuotaLimitWindow Limit(double used, long minutes, long resets)
    {
        return new QuotaLimitWindow
        {
            UsedPercent = used,
            WindowMinutes = minutes,
            ResetsAt = resets
        };
    }

    private static string TokenLine(DateTimeOffset time, long input, long output,
        long total, string limitsJson)
    {
        string payload = "{\"type\":\"token_count\",\"info\":{" +
            "\"last_token_usage\":{\"input_tokens\":" + input +
            ",\"output_tokens\":" + output +
            ",\"total_tokens\":" + (input + output) + "}," +
            "\"total_token_usage\":{\"input_tokens\":" + total +
            ",\"output_tokens\":0,\"total_tokens\":" + total + "}}";
        if (limitsJson != null) payload += ",\"rate_limits\":" + limitsJson;
        payload += "}";
        return "{\"timestamp\":\"" + time.ToString("o", CultureInfo.InvariantCulture) +
            "\",\"type\":\"event_msg\",\"payload\":" + payload + "}";
    }

    private static string LimitsJson(double used, string limitId)
    {
        string usedText = used.ToString(CultureInfo.InvariantCulture);
        string json = "{\"primary\":{\"used_percent\":" + usedText +
            ",\"window_minutes\":300,\"resets_at\":1893456000}," +
            "\"secondary\":{\"used_percent\":" + usedText +
            ",\"window_minutes\":10080,\"resets_at\":1893456000}";
        if (limitId != null) json += ",\"limit_id\":\"" + limitId + "\"";
        return json + "}";
    }

    private sealed class Fixture
    {
        public string Dir;
        public string Sessions;
        public string Cache;
    }

    private static Fixture NewFixture()
    {
        string dir = Path.Combine(Path.GetTempPath(),
            "gpt-quota-tests-" + Guid.NewGuid().ToString("N"));
        string sessions = Path.Combine(dir, "sessions");
        Directory.CreateDirectory(sessions);
        tempDirs.Add(dir);
        return new Fixture
        {
            Dir = dir,
            Sessions = sessions,
            Cache = Path.Combine(dir, "usage-cache.json")
        };
    }

    private static string WriteSession(Fixture fixture, string name,
        string[] lines, DateTime mtime)
    {
        string path = Path.Combine(fixture.Sessions, name);
        File.WriteAllText(path, string.Join("\n", lines) + "\n", new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime);
        return path;
    }

    private static UsageResult ReadFixture(Fixture fixture, DateTimeOffset now)
    {
        return CodexUsage.Read(fixture.Sessions, fixture.Cache, now, true);
    }

    private static int Main()
    {
        try { Run(); }
        finally
        {
            foreach (string dir in tempDirs)
            {
                try { Directory.Delete(dir, true); }
                catch { }
            }
        }
        Console.WriteLine("Passed: " + passed + "  Failed: " + failed);
        return failed > 0 ? 1 : 0;
    }

    private static void Run()
    {
        // ---- Formatting: window labels ----
        Eq("30 分钟额度", QuotaFormat.WindowLabel(30), "label 30 minutes");
        Eq("45 分钟额度", QuotaFormat.WindowLabel(45), "label 45 minutes");
        Eq("5 小时额度", QuotaFormat.WindowLabel(300), "label 5 hours");
        Eq("7 天额度", QuotaFormat.WindowLabel(10080), "label 7 days not 168 hours");
        Eq("1 天额度", QuotaFormat.WindowLabel(1440), "label 1 day");
        Eq("1 小时 30 分钟额度", QuotaFormat.WindowLabel(90), "label 90 minutes");
        Eq("额度", QuotaFormat.WindowLabel(0), "label unknown window");

        // ---- Formatting: countdown ----
        DateTimeOffset now = Local(2026, 12, 19, 12);
        Eq("还有 2小时13分", QuotaFormat.Countdown(now.AddHours(2).AddMinutes(13), now), "countdown hours+minutes");
        Eq("还有 3天4小时", QuotaFormat.Countdown(now.AddDays(3).AddHours(4).AddMinutes(30), now), "countdown days+hours");
        Eq("还有不到1分钟", QuotaFormat.Countdown(now.AddSeconds(30), now), "countdown under a minute");
        Eq("还有 45分", QuotaFormat.Countdown(now.AddMinutes(45), now), "countdown minutes only");
        Eq("还有 2小时", QuotaFormat.Countdown(now.AddHours(2), now), "countdown whole hours");
        Eq("还有 3天", QuotaFormat.Countdown(now.AddDays(3), now), "countdown whole days");

        // ---- Remaining percent and color bands (20 orange / 10 red) ----
        Eq("73%", QuotaFormat.RemainingPercent(73.4), "remaining rounds down");
        Eq("74%", QuotaFormat.RemainingPercent(73.5), "remaining rounds half up");
        Eq("<1%", QuotaFormat.RemainingPercent(0.4), "remaining under 1 percent");
        Eq("0%", QuotaFormat.RemainingPercent(0), "remaining zero");
        Eq("100%", QuotaFormat.RemainingPercent(100), "remaining full");
        Eq("Red", QuotaFormat.ColorName(10), "color at 10 percent");
        Eq("Red", QuotaFormat.ColorName(0), "color at 0 percent");
        Eq("Orange", QuotaFormat.ColorName(11), "color at 11 percent");
        Eq("Orange", QuotaFormat.ColorName(20), "color at 20 percent");
        Eq("Green", QuotaFormat.ColorName(21), "color at 21 percent");
        Eq("Orange", QuotaFormat.ColorName(10.1), "color just above 10");
        Eq("Green", QuotaFormat.ColorName(20.1), "color just above 20");
        Eq("Green", QuotaFormat.ColorName(80), "color healthy");

        // ---- Sorting quota rows by window length ----
        QuotaLimits reversed = new QuotaLimits
        {
            Primary = Limit(20, 10080, 1893456000),
            Secondary = Limit(30, 300, 1893456000)
        };
        List<QuotaLimitWindow> sorted = QuotaFormat.SortLimits(reversed);
        Eq(2, sorted.Count, "sort keeps both windows");
        Eq(300, (long)sorted[0].WindowMinutes.Value, "sort puts 5 hour window first");
        Eq(10080, (long)sorted[1].WindowMinutes.Value, "sort puts weekly window second");
        Eq(1, QuotaFormat.SortLimits(new QuotaLimits
        {
            Secondary = Limit(20, 10080, 1893456000)
        }).Count, "sort single window");
        Eq(0, QuotaFormat.SortLimits(null).Count, "sort no limits");

        // ---- Whole quota row ----
        long resetAt = now.AddDays(3).AddHours(4).ToUnixTimeSeconds();
        QuotaRowDisplay row = QuotaFormat.QuotaRow(Limit(99.6, 10080, resetAt), now);
        True(row.Caption.StartsWith("7 天额度") && row.Caption.Contains("剩 <1%"),
            "row caption weekly under 1 percent");
        True(row.ResetText.Contains("重置 · 还有 3天4小时"), "row reset countdown");
        Eq("Red", row.ColorName, "row low quota is red");
        QuotaRowDisplay expired = QuotaFormat.QuotaRow(
            Limit(50, 300, now.AddHours(-1).ToUnixTimeSeconds()), now);
        Eq("5 小时额度  ·  待更新", expired.Caption, "row expired caption");
        Eq("", expired.ResetText, "row expired has no reset line");
        True(expired.IsExpired, "row expired flag");
        True(QuotaFormat.QuotaRow(null, now) == null, "row null limit");

        // ---- JSON reader/writer ----
        JsonValue parsed = JsonValue.Parse(
            "{\"a\":[1,2.5,\"x\\n\\u4e2d\",true,null],\"b\":{\"c\":-3e2}}");
        Eq(5, parsed.Get("a").Items.Count, "json array length");
        Eq("x\n中", parsed.Get("a").Items[2].String, "json string escapes");
        Eq(-300, (long)parsed.Get("b").Get("c").Number, "json exponent number");
        JsonValue roundTrip = JsonValue.Parse(parsed.ToJson());
        Eq(parsed.ToJson(), roundTrip.ToJson(), "json round trip stable");
        JsonValue ignored;
        True(!JsonValue.TryParse("not json{{{", out ignored), "json corrupt rejected");
        True(!JsonValue.TryParse("{\"a\":1} extra", out ignored), "json trailing rejected");
        Eq("31000000000", JsonValue.FromNumber(31000000000.0).ToJson(),
            "json large integer not scientific");

        // ---- Aggregation, dedup, limit_id filter, latest quota ----
        Fixture f1 = NewFixture();
        string[] lines =
        {
            TokenLine(Local(2026, 11, 30, 23), 1000, 100, 1100, LimitsJson(5, "codex")),
            "{\"timestamp\":\"2026-12-01T09:00:00+08:00\",\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"SECRET_MARKER\"}}",
            TokenLine(Local(2026, 12, 1, 10), 100, 10, 1210, null),
            TokenLine(Local(2026, 12, 19, 9), 50, 5, 1265, LimitsJson(20, "codex")),
            TokenLine(Local(2026, 12, 19, 9, 1, 0), 999, 999, 1265, null),
            TokenLine(Local(2026, 12, 19, 10), 10, 1, 1276, LimitsJson(88, "other"))
        };
        WriteSession(f1, "a.jsonl", lines, new DateTime(2026, 12, 19, 12, 0, 0));
        UsageResult usage = ReadFixture(f1, now);
        Eq("Log", usage.Source, "aggregation source is log");
        Eq(160, usage.MonthInput, "month input excludes last month and duplicates");
        Eq(16, usage.MonthOutput, "month output");
        Eq(60, usage.Input, "today input");
        Eq(6, usage.Output, "today output");
        Eq(2, usage.Events, "today event count after dedup");
        Eq(20, (long)usage.Limits.Primary.UsedPercent.Value,
            "latest codex quota wins, other limit_id ignored");
        True(!File.ReadAllText(f1.Cache).Contains("SECRET_MARKER"),
            "cache stores no conversation content");

        // ---- Cross-month boundary ----
        Fixture f2 = NewFixture();
        WriteSession(f2, "a.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 31, 23, 59, 0), 500, 50, 550, null),
            TokenLine(Local(2027, 1, 1, 0), 100, 10, 660, null),
            TokenLine(Local(2027, 1, 15, 8), 30, 3, 693, null)
        }, new DateTime(2027, 1, 15, 12, 0, 0));
        usage = ReadFixture(f2, Local(2027, 1, 15, 12));
        Eq(130, usage.MonthInput, "cross-month month input");
        Eq(30, usage.Input, "cross-month today input");
        Eq(1, usage.Events, "cross-month today events");

        // ---- Incremental cache: unchanged, append, partial line ----
        Fixture f3 = NewFixture();
        DateTime mtime = new DateTime(2026, 12, 19, 11, 0, 0);
        string path = WriteSession(f3, "a.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 9), 100, 10, 110, null),
            TokenLine(Local(2026, 12, 19, 10), 200, 20, 330, null)
        }, mtime);
        usage = ReadFixture(f3, now);
        Eq(300, usage.Input, "cache first run input");
        Eq(1, usage.FilesRead, "cache first run reads file");
        usage = ReadFixture(f3, now);
        Eq(300, usage.Input, "cache second run input");
        Eq(0, usage.FilesRead, "cache second run reads nothing");
        Eq(1, usage.FilesFromCache, "cache second run hits cache");
        Eq(0, usage.BytesRead, "cache second run reads zero bytes");

        string text = File.ReadAllText(path).Replace(
            "\"input_tokens\":100", "\"input_tokens\":900");
        File.WriteAllText(path, text, new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime);
        usage = ReadFixture(f3, now);
        Eq(300, usage.Input, "unchanged length+mtime served from cache");

        File.AppendAllText(path,
            TokenLine(Local(2026, 12, 19, 11), 40, 4, 374, null) + "\n",
            new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime.AddMinutes(5));
        usage = ReadFixture(f3, now);
        Eq(340, usage.Input, "append counts only new event");
        Eq(3, usage.Events, "append event count");
        Eq(1, usage.FilesRead, "append re-reads the file");
        True(usage.BytesRead < new FileInfo(path).Length,
            "append reads fewer bytes than whole file");

        File.AppendAllText(path,
            TokenLine(Local(2026, 12, 19, 11, 1, 0), 999, 999, 374, null) + "\n",
            new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime.AddMinutes(6));
        usage = ReadFixture(f3, now);
        Eq(340, usage.Input, "appended duplicate total ignored");

        string partialLine = TokenLine(Local(2026, 12, 19, 11, 2, 0), 7, 1, 382, null);
        int half = partialLine.Length / 2;
        File.AppendAllText(path, partialLine.Substring(0, half), new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime.AddMinutes(7));
        usage = ReadFixture(f3, now);
        Eq(340, usage.Input, "partial line not counted yet");
        File.AppendAllText(path, partialLine.Substring(half) + "\n",
            new UTF8Encoding(false));
        File.SetLastWriteTime(path, mtime.AddMinutes(8));
        usage = ReadFixture(f3, now);
        Eq(347, usage.Input, "completed line counted once");
        usage = ReadFixture(f3, now);
        Eq(347, usage.Input, "completed line not double-counted from cache");

        // ---- Truncation forces full reparse ----
        WriteSession(f3, "a.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 11, 30, 0), 7, 1, 382, null)
        }, mtime.AddMinutes(10));
        usage = ReadFixture(f3, now);
        Eq(7, usage.Input, "truncated file reparsed from scratch");
        Eq(1, usage.Events, "truncated file event count");

        // ---- Corrupt or outdated cache rebuilds silently ----
        File.WriteAllText(f3.Cache, "this is not json{{{", new UTF8Encoding(false));
        usage = ReadFixture(f3, now);
        Eq(7, usage.Input, "corrupt cache rebuilt");
        JsonValue rebuilt = JsonValue.Parse(File.ReadAllText(f3.Cache));
        Eq(1, (long)rebuilt.Get("version").Number, "rebuilt cache has current version");
        File.WriteAllText(f3.Cache, "{\"version\":999,\"files\":[]}",
            new UTF8Encoding(false));
        usage = ReadFixture(f3, now);
        Eq(7, usage.Input, "outdated cache version rebuilt");

        // ---- Old script-version cache is read compatibly ----
        Fixture fOld = NewFixture();
        string oldPath = WriteSession(fOld, "a.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 9), 100, 10, 110, LimitsJson(20, "codex"))
        }, mtime);
        usage = ReadFixture(fOld, now);
        Eq(100, usage.Input, "seed cache for compat check");
        // Rewrite the cache the way PowerShell ConvertTo-Json would:
        // pretty-printed, limits kept as the raw log object.
        JsonValue cacheJson = JsonValue.Parse(File.ReadAllText(fOld.Cache));
        File.WriteAllText(fOld.Cache, cacheJson.ToJson(), new UTF8Encoding(false));
        usage = ReadFixture(fOld, now);
        Eq(0, usage.FilesRead, "compat cache served without re-read");
        Eq(20, (long)usage.Limits.Primary.UsedPercent.Value,
            "compat cache limits preserved");
        True(oldPath.Length > 0, "compat fixture path");

        // ---- Deleted file drops out ----
        Fixture f4 = NewFixture();
        string keep = WriteSession(f4, "keep.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 9), 10, 1, 11, null)
        }, mtime);
        string drop = WriteSession(f4, "drop.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 10), 20, 2, 22, null)
        }, mtime.AddMinutes(1));
        usage = ReadFixture(f4, now);
        Eq(30, usage.Input, "two files summed");
        File.Delete(drop);
        usage = ReadFixture(f4, now);
        Eq(10, usage.Input, "deleted file removed from totals");
        JsonValue cacheData = JsonValue.Parse(File.ReadAllText(f4.Cache));
        Eq(1, cacheData.Get("files").Items.Count, "deleted file removed from cache");

        // ---- Quota fallback from older file; month never skipped ----
        Fixture f5 = NewFixture();
        WriteSession(f5, "month.jsonl", new[]
        {
            TokenLine(Local(2026, 12, 19, 9), 60, 6, 66, null)
        }, new DateTime(2026, 12, 19, 12, 0, 0));
        WriteSession(f5, "old-quota.jsonl", new[]
        {
            TokenLine(Local(2026, 11, 20, 9), 500, 50, 550, LimitsJson(33, "codex"))
        }, new DateTime(2026, 11, 20, 12, 0, 0));
        WriteSession(f5, "older.jsonl", new[]
        {
            TokenLine(Local(2026, 11, 10, 9), 500, 50, 550, LimitsJson(44, "codex"))
        }, new DateTime(2026, 11, 10, 12, 0, 0));
        usage = ReadFixture(f5, now);
        Eq(60, usage.MonthInput, "month totals kept while seeking quota");
        Eq(33, (long)usage.Limits.Primary.UsedPercent.Value,
            "quota falls back to newest older file");
        Eq(1, usage.FilesSkipped, "oldest file skipped once quota known");
        usage = ReadFixture(f5, now);
        Eq(0, usage.FilesRead, "quota fallback served from cache next run");
        Eq(33, (long)usage.Limits.Primary.UsedPercent.Value,
            "cached quota fallback stable");

        // ---- Missing session root is empty, not an error ----
        Fixture f6 = NewFixture();
        usage = CodexUsage.Read(Path.Combine(f6.Dir, "does-not-exist"),
            f6.Cache, now, true);
        Eq(0, usage.Input, "missing root input zero");
        True(usage.Limits == null, "missing root no limits");

        // ---- Other provider cache entry survives a Codex refresh ----
        usage = ReadFixture(f4, now);
        Eq("Codex", usage.Provider, "result carries provider name");
        cacheData = JsonValue.Parse(File.ReadAllText(f4.Cache));
        JsonValue otherEntry = JsonValue.Parse(
            "{\"provider\":\"other-ai\",\"path\":\"C:\\\\other\\\\session.jsonl\"," +
            "\"offset\":10,\"length\":10," +
            "\"mtime_utc\":\"2026-12-19T00:00:00.0000000+00:00\"," +
            "\"previous_total\":null,\"events\":[],\"limits\":null,\"limits_time\":null}");
        cacheData.Get("files").Items.Add(otherEntry);
        File.WriteAllText(f4.Cache, cacheData.ToJson(), new UTF8Encoding(false));
        File.AppendAllText(keep,
            TokenLine(Local(2026, 12, 19, 12), 1, 1, 12, null) + "\n",
            new UTF8Encoding(false));
        File.SetLastWriteTime(keep, mtime.AddMinutes(30));
        usage = ReadFixture(f4, now);
        Eq(11, usage.Input, "codex totals unaffected by other provider entry");
        cacheData = JsonValue.Parse(File.ReadAllText(f4.Cache));
        bool hasOther = false, hasCodex = false;
        foreach (JsonValue entry in cacheData.Get("files").Items)
        {
            string provider = entry.Get("provider").String;
            if (provider == "other-ai") hasOther = true;
            if (provider == "codex") hasCodex = true;
        }
        True(hasOther, "other provider cache entry retained");
        True(hasCodex, "codex cache entry tagged");

        // ---- Foreground process to provider mapping ----
        Eq("Codex", ProviderDetection.ForProcess("ChatGPT", ""), "detect ChatGPT app as Codex");
        Eq("Codex", ProviderDetection.ForProcess("codex", ""), "detect codex backend as Codex");
        Eq("Codex", ProviderDetection.ForProcess("ChatGPT.exe", ""), "detect ChatGPT.exe as Codex");
        Eq("Codex", ProviderDetection.ForProcess("something",
            @"C:\Program Files\WindowsApps\OpenAI.Codex_1.0\app\ChatGPT.exe"),
            "detect OpenAI.Codex path as Codex");
        Eq("Muse", ProviderDetection.ForProcess("Muse", ""), "detect Muse app");
        Eq("Muse", ProviderDetection.ForProcess("Muse.ChromeHost", ""), "detect Muse.ChromeHost");
        Eq("Muse", ProviderDetection.ForProcess("muse-app", ""), "detect muse-app");
        Eq("Muse", ProviderDetection.ForProcess("Meta Muse", ""), "detect Meta Muse");
        Eq("Muse", ProviderDetection.ForProcess("something",
            @"C:\Users\me\AppData\Local\Muse\Muse.exe"), "detect Muse directory segment");
        Eq("Muse", ProviderDetection.ForProcess("something", "/opt/Muse/app"),
            "detect Muse path segment with slashes");
        Eq("", ProviderDetection.ForProcess("chrome", @"C:\Users\me\Muse\chrome.exe"),
            "browser never detected");
        Eq("", ProviderDetection.ForProcess("msedge", ""), "edge never detected");
        Eq("", ProviderDetection.ForProcess("powershell", ""), "script host never detected");
        Eq("", ProviderDetection.ForProcess("pwsh", ""), "pwsh never detected");
        Eq("", ProviderDetection.ForProcess("GPT quota", ""), "widget itself never detected");
        Eq("", ProviderDetection.ForProcess("Weixin", ""), "unrelated app not detected");
        Eq("", ProviderDetection.ForProcess("Museum", ""), "similar name not detected");
        Eq("", ProviderDetection.ForProcess("", ""), "empty process not detected");

        // ---- Token balance formatting ----
        Eq("31B", QuotaFormat.TokenCount(31000000000L), "tokens 31B");
        Eq("1.2M", QuotaFormat.TokenCount(1200000L), "tokens 1.2M");
        Eq("345K", QuotaFormat.TokenCount(345000L), "tokens 345K");
        Eq("999", QuotaFormat.TokenCount(999L), "tokens under 1K");
        Eq("0", QuotaFormat.TokenCount(0L), "tokens zero");
        Eq("1K", QuotaFormat.TokenCount(1000L), "tokens exactly 1K");
        Eq("1M", QuotaFormat.TokenCount(999999L), "tokens promote instead of 1000K");
        Eq("12.3B", QuotaFormat.TokenCount(12345678901L), "tokens 12.3B");
        Eq("—", QuotaFormat.TokenCount((long?)null), "tokens null");
        Eq("—", QuotaFormat.TokenCount(-5L), "tokens negative");

        // ---- Muse synced quota file ----
        Fixture f8 = NewFixture();
        string museFile = Path.Combine(f8.Dir, "muse-quota.json");
        string museValid = "{\"provider\":\"Muse\",\"updated_at\":" +
            now.AddMinutes(-5).ToUnixTimeSeconds() +
            ",\"weekly_used_percent\":52,\"weekly_resets_at\":" +
            now.AddDays(2).AddHours(3).ToUnixTimeSeconds() +
            ",\"additional_tokens_remaining\":31000000000," +
            "\"additional_used_percent\":0}";
        File.WriteAllText(museFile, museValid, new UTF8Encoding(false));
        usage = MuseQuota.Read(museFile, now);
        Eq("Muse", usage.Provider, "muse provider name");
        Eq("Sync", usage.Source, "muse source is sync file");
        True(usage.HasData, "muse valid file has data");
        Eq(52, (long)usage.WeeklyUsedPercent.Value, "muse weekly used percent");
        Eq(31000000000L, usage.AdditionalTokensRemaining.Value, "muse additional balance");
        Eq(10080, (long)usage.Limits.Primary.WindowMinutes.Value,
            "muse weekly window is 7 days");
        True(!usage.IsStale, "muse fresh data not stale");
        MuseDisplay display = MuseQuota.Display(usage, now);
        Eq("Quota  /  Muse 本周额度", display.Heading, "muse heading");
        Eq("剩 48%", display.TotalText, "muse big remaining");
        Eq("本周已用 52%", display.DetailsText, "muse used line");
        Eq("额外 Token  31B", display.MonthLabel, "muse additional balance label");
        True(display.WeeklyCaption.StartsWith("7 天额度") &&
             display.WeeklyCaption.Contains("剩 48%"), "muse weekly row caption");
        True(display.WeeklyResetText.Contains("重置 · 还有 2天3小时"),
            "muse weekly reset countdown");
        Eq("Green", display.WeeklyColorName, "muse weekly color healthy");
        Eq("额外 Token  ·  剩 100%", display.AdditionalCaption,
            "muse additional row caption");
        Eq("余额 31B", display.AdditionalResetText, "muse additional balance line");
        True(display.LinkText.StartsWith("额度由 Muse 同步 · "), "muse sync link text");
        Eq("None", display.LinkAction, "muse synced link is not clickable");
        Eq("", display.RecordText, "muse fresh data has no stale note");

        usage = MuseQuota.Read(Path.Combine(f8.Dir, "missing.json"), now);
        True(!usage.HasData, "muse missing file no data");
        Eq("None", usage.Source, "muse missing file source");
        display = MuseQuota.Display(usage, now);
        Eq("暂无 Muse 额度数据，等待同步", display.DetailsText, "muse no-data details");
        Eq("点此复制同步指令，粘贴给你的 Muse", display.LinkText, "muse no-data link text");
        Eq("CopySyncPrompt", display.LinkAction, "muse no-data link copies sync prompt");
        Eq("—", display.TotalText, "muse no-data total");
        File.WriteAllText(museFile, "not json{{{", new UTF8Encoding(false));
        True(!MuseQuota.Read(museFile, now).HasData, "muse corrupt file no data");
        File.WriteAllText(museFile,
            museValid.Replace("\"weekly_used_percent\":52",
                "\"weekly_used_percent\":150"), new UTF8Encoding(false));
        True(!MuseQuota.Read(museFile, now).HasData, "muse percent over 100 rejected");
        File.WriteAllText(museFile,
            museValid.Replace("\"provider\":\"Muse\"", "\"provider\":\"Codex\""),
            new UTF8Encoding(false));
        True(!MuseQuota.Read(museFile, now).HasData, "muse wrong provider rejected");
        File.WriteAllText(museFile,
            museValid.Replace("\"additional_tokens_remaining\":31000000000",
                "\"additional_tokens_remaining\":-5"), new UTF8Encoding(false));
        True(!MuseQuota.Read(museFile, now).HasData, "muse negative balance rejected");
        File.WriteAllText(museFile,
            museValid.Replace("\"weekly_used_percent\":52,", ""),
            new UTF8Encoding(false));
        True(!MuseQuota.Read(museFile, now).HasData,
            "muse missing weekly percent rejected");

        string staleJson = museValid.Replace(
            "\"updated_at\":" + now.AddMinutes(-5).ToUnixTimeSeconds(),
            "\"updated_at\":" + now.AddHours(-2).ToUnixTimeSeconds());
        File.WriteAllText(museFile, staleJson, new UTF8Encoding(false));
        usage = MuseQuota.Read(museFile, now);
        True(usage.HasData, "muse stale data still returned");
        True(usage.IsStale, "muse stale flag after 30 minutes");
        display = MuseQuota.Display(usage, now);
        Eq("剩 48%", display.TotalText, "muse stale data still displayed");
        True(display.RecordText.StartsWith("数据较旧 · 同步于 "),
            "muse stale note with sync time");

        string noAdditional = museValid
            .Replace("\"additional_tokens_remaining\":31000000000",
                "\"additional_tokens_remaining\":null")
            .Replace("\"additional_used_percent\":0",
                "\"additional_used_percent\":null");
        File.WriteAllText(museFile, noAdditional, new UTF8Encoding(false));
        usage = MuseQuota.Read(museFile, now);
        True(usage.HasData, "muse null additional fields accepted");
        display = MuseQuota.Display(usage, now);
        Eq("额外 Token  —", display.MonthLabel, "muse unknown balance label");
        Eq("额外 Token  ·  暂无记录", display.AdditionalCaption,
            "muse unknown additional row");

        string balanceOnly = museValid.Replace(
            "\"additional_used_percent\":0", "\"additional_used_percent\":null");
        File.WriteAllText(museFile, balanceOnly, new UTF8Encoding(false));
        display = MuseQuota.Display(MuseQuota.Read(museFile, now), now);
        Eq("额外 Token  ·  余额 31B", display.AdditionalCaption, "muse balance-only row");
        True(!display.AdditionalRemaining.HasValue,
            "muse balance-only has no progress");

        string low = museValid.Replace("\"weekly_used_percent\":52",
            "\"weekly_used_percent\":92");
        File.WriteAllText(museFile, low, new UTF8Encoding(false));
        display = MuseQuota.Display(MuseQuota.Read(museFile, now), now);
        Eq("剩 8%", display.TotalText, "muse low quota big number");
        Eq("Red", display.WeeklyColorName, "muse low quota is red");

        File.WriteAllText(museFile, museValid, new UTF8Encoding(false));
        string oldMuseEnv = Environment.GetEnvironmentVariable("GPT_QUOTA_MUSE_PATH");
        try
        {
            Environment.SetEnvironmentVariable("GPT_QUOTA_MUSE_PATH", museFile);
            True(MuseQuota.Read(null, now).HasData, "muse env path override");
        }
        finally
        {
            Environment.SetEnvironmentVariable("GPT_QUOTA_MUSE_PATH", oldMuseEnv);
        }

        // ---- Guide text, settings, sync prompt ----
        string guide = QuotaText.GuideText;
        foreach (string section in new[]
        {
            "自动识别", "Codex", "Muse", "复制 Muse 同步指令",
            "每 30 分钟", "不会开机自启", "不会自动打开 ChatGPT", "浅灰色背景"
        })
            True(guide.Contains(section), "guide mentions " + section);

        string settingsFile = Path.Combine(f8.Dir, "settings.json");
        True(QuotaSettingsStore.IsFirstRun(settingsFile),
            "first run when settings missing");
        True(!QuotaSettingsStore.Load(settingsFile).TopMost, "topmost defaults off");
        True(QuotaSettingsStore.MarkFirstRunDone(settingsFile),
            "settings write succeeds");
        True(!QuotaSettingsStore.IsFirstRun(settingsFile),
            "no guide after first run done");
        True(QuotaPaths.SettingsPath(null).EndsWith("settings.json"),
            "settings path name");
        QuotaSettings saved = QuotaSettingsStore.Load(settingsFile);
        saved.TopMost = true;
        True(QuotaSettingsStore.Save(saved, settingsFile), "topmost save succeeds");
        QuotaSettings reloaded = QuotaSettingsStore.Load(settingsFile);
        True(reloaded.TopMost, "topmost persists across restart");
        True(reloaded.FirstRunDone, "first-run flag kept when saving topmost");
        // Script-version settings file loads identically.
        File.WriteAllText(settingsFile,
            "{\"topmost\":true,\"first_run_done\":true}", new UTF8Encoding(false));
        reloaded = QuotaSettingsStore.Load(settingsFile);
        True(reloaded.TopMost && reloaded.FirstRunDone,
            "script-version settings compatible");
        File.WriteAllText(settingsFile, "corrupt{{{", new UTF8Encoding(false));
        QuotaSettings defaults = QuotaSettingsStore.Load(settingsFile);
        True(!defaults.TopMost && !defaults.FirstRunDone,
            "corrupt settings fall back to defaults");

        string syncPrompt = QuotaText.MuseSyncPrompt;
        True(syncPrompt.Contains("每 30 分钟"), "sync prompt cadence");
        True(syncPrompt.Contains(@"%LOCALAPPDATA%\GPT quota\muse-quota.json"),
            "sync prompt target path");
        True(!syncPrompt.Contains(@"C:\Users\"), "sync prompt has no hardcoded user directory");
        foreach (string field in new[]
        {
            "provider", "updated_at", "weekly_used_percent", "weekly_resets_at",
            "additional_tokens_remaining", "additional_used_percent"
        })
            True(syncPrompt.Contains(field), "sync prompt schema field " + field);
        True(syncPrompt.Contains("只写这一个文件"), "sync prompt single-file scope");
        True(syncPrompt.Contains("先立即同步一次"), "sync prompt syncs immediately");

        // ---- Fullscreen detection and theme ----
        RectEdges monitor = new RectEdges(0, 0, 1920, 1080);
        True(ProviderDetection.IsFullscreenRect(monitor, monitor),
            "exact cover is fullscreen");
        True(ProviderDetection.IsFullscreenRect(
            new RectEdges(-2, -2, 1922, 1082), monitor), "overshoot is fullscreen");
        True(ProviderDetection.IsFullscreenRect(
            new RectEdges(1, 1, 1919, 1079), monitor),
            "within tolerance is fullscreen");
        True(!ProviderDetection.IsFullscreenRect(
            new RectEdges(0, 0, 1920, 1040), monitor),
            "maximized above taskbar is not fullscreen");
        True(!ProviderDetection.IsFullscreenRect(
            new RectEdges(100, 100, 1200, 800), monitor),
            "windowed app is not fullscreen");
        RectEdges second = new RectEdges(1920, -200, 3840, 880);
        True(ProviderDetection.IsFullscreenRect(second, second),
            "second monitor offset fullscreen");
        True(!ProviderDetection.IsFullscreenRect(
            new RectEdges(1920, -200, 3840, 840), second),
            "second monitor maximized is not fullscreen");
        True(!ProviderDetection.IsFullscreenRect(null, monitor),
            "null window rect is not fullscreen");
        True(!ProviderDetection.IsFullscreenRect(monitor, null),
            "null monitor rect is not fullscreen");
        WidgetTheme gray = ProviderDetection.Theme(true, true);
        Eq("Gray", gray.Mode, "pinned over fullscreen uses gray background");
        Eq("#E9ECEF", gray.Background, "pinned background is light gray");
        Eq("#1F2937", gray.Text, "gray mode uses dark text");
        Eq("Gray", ProviderDetection.Theme(true, false).Mode,
            "pinned without fullscreen still uses gray background");
        Eq("Transparent", ProviderDetection.Theme(false, true).Mode,
            "unpinned over fullscreen stays transparent");
        Eq("Transparent", ProviderDetection.Theme(false, false).Mode,
            "unpinned windowed stays transparent");
        True(gray.Track != gray.Background, "gray mode track discernible");
        True(gray.Muted != gray.Background && gray.Link != gray.Background,
            "gray mode muted and link discernible");

        // ---- Updater pure logic ----
        True(UpdateLogic.IsNewer("1.1.6", "v1.2.0"), "update 1.2.0 newer than 1.1.6");
        True(!UpdateLogic.IsNewer("1.2.0", "v1.2.0"), "same version not newer");
        True(!UpdateLogic.IsNewer("1.2.0", "v1.1.6"), "older version not newer");
        True(UpdateLogic.IsNewer("1.2.0", "1.2.1"), "tag without v parsed");
        True(!UpdateLogic.IsNewer("1.2.0", "garbage"), "garbage tag not newer");
        string manifest =
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  GPT-quota-portable.zip\n" +
            "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB  GPT-quota-Setup.exe\n";
        Eq("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            UpdateLogic.ExpectedChecksum(manifest, "GPT-quota-Setup.exe"),
            "checksum manifest parsed case-insensitively");
        True(UpdateLogic.ExpectedChecksum(manifest, "missing.exe") == null,
            "checksum missing asset null");
        Eq("512 B", UpdateLogic.FormatSize(512), "size bytes");
        Eq("1.5 KB", UpdateLogic.FormatSize(1536), "size KB");
        Eq("0.20 MB", UpdateLogic.FormatSize(206848), "size MB");
        Eq(50, UpdateLogic.DownloadPercent(500, 1000), "download percent half");
        Eq(100, UpdateLogic.DownloadPercent(1500, 1000), "download percent capped");
        Eq(-1, UpdateLogic.DownloadPercent(500, 0), "download percent unknown total");
        True(UpdateLogic.DownloadStageText(512, 1024).Contains("50%"),
            "download stage shows percent");
        True(UpdateLogic.DownloadStageText(512, 1024).Contains("KB"),
            "download stage shows sizes");
        True(UpdateLogic.DownloadStageText(512, 0).Contains("已下载"),
            "download stage unknown total shows downloaded");
        True(UpdateLogic.FailureText("download",
            new IOException("boom")).Contains("下载失败"), "failure text download");
        True(UpdateLogic.FailureText("verify", null).Contains("校验失败"),
            "failure text verify");
        True(UpdateLogic.FailureText("install",
            new IOException("boom")).Contains("安装失败"), "failure text install");
        Eq("1.2.1", QuotaVersion.Current, "version is 1.2.1");
    }
}
