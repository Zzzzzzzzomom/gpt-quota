// Quota core logic: usage parsing with an on-disk incremental cache,
// account quota lookup, Muse synced quota, display formatting, and the
// pure parts of the updater. No WinForms reference here so the whole file
// can be unit tested without a UI (see tests/QuotaTests.cs).
// Data files (settings.json, usage-cache.json, muse-quota.json) keep the
// exact formats of the script versions so upgrades are seamless.
// C# 5 compatible: build.ps1 compiles with the .NET Framework csc.exe.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Quota
{
    public static class QuotaVersion
    {
        public const string Current = "1.2.1";
    }

    // Minimal JSON reader/writer (objects, arrays, strings, numbers,
    // booleans, null). .NET Framework has no built-in JSON DOM suitable
    // for this, and the app must stay a single dependency-free exe.
    public sealed class JsonValue
    {
        public enum Kind { Null, Bool, Number, String, Array, Object }

        public Kind Type;
        public bool Bool;
        public double Number;
        public string String;
        public List<JsonValue> Items;
        public List<KeyValuePair<string, JsonValue>> Members;

        private JsonValue(Kind type) { Type = type; }

        public static JsonValue Null() { return new JsonValue(Kind.Null); }
        public static JsonValue FromBool(bool value)
        {
            JsonValue v = new JsonValue(Kind.Bool); v.Bool = value; return v;
        }
        public static JsonValue FromNumber(double value)
        {
            JsonValue v = new JsonValue(Kind.Number); v.Number = value; return v;
        }
        public static JsonValue FromString(string value)
        {
            if (value == null) return Null();
            JsonValue v = new JsonValue(Kind.String); v.String = value; return v;
        }
        public static JsonValue NewArray()
        {
            JsonValue v = new JsonValue(Kind.Array); v.Items = new List<JsonValue>(); return v;
        }
        public static JsonValue NewObject()
        {
            JsonValue v = new JsonValue(Kind.Object);
            v.Members = new List<KeyValuePair<string, JsonValue>>();
            return v;
        }

        public bool IsNull { get { return Type == Kind.Null; } }
        public bool IsNumber { get { return Type == Kind.Number; } }
        public bool IsString { get { return Type == Kind.String; } }
        public bool IsBool { get { return Type == Kind.Bool; } }
        public bool IsArray { get { return Type == Kind.Array; } }
        public bool IsObject { get { return Type == Kind.Object; } }

        public JsonValue Get(string key)
        {
            if (Type != Kind.Object) return null;
            foreach (KeyValuePair<string, JsonValue> member in Members)
                if (member.Key == key) return member.Value;
            return null;
        }

        public void Set(string key, JsonValue value)
        {
            if (Type != Kind.Object) throw new InvalidOperationException("not an object");
            for (int i = 0; i < Members.Count; i++)
            {
                if (Members[i].Key == key)
                {
                    Members[i] = new KeyValuePair<string, JsonValue>(key, value ?? Null());
                    return;
                }
            }
            Members.Add(new KeyValuePair<string, JsonValue>(key, value ?? Null()));
        }

        public static JsonValue Parse(string text)
        {
            if (text == null) throw new FormatException("null json");
            Parser parser = new Parser(text);
            JsonValue value = parser.ParseValue();
            parser.SkipWhitespace();
            if (!parser.AtEnd) throw new FormatException("trailing data");
            return value;
        }

        public static bool TryParse(string text, out JsonValue value)
        {
            try { value = Parse(text); return true; }
            catch { value = null; return false; }
        }

        private sealed class Parser
        {
            private readonly string text;
            private int pos;
            public Parser(string text) { this.text = text; }
            public bool AtEnd { get { return pos >= text.Length; } }
            public void SkipWhitespace()
            {
                while (pos < text.Length &&
                    (text[pos] == ' ' || text[pos] == '\t' || text[pos] == '\n' || text[pos] == '\r'))
                    pos++;
            }
            private char Peek()
            {
                if (pos >= text.Length) throw new FormatException("unexpected end");
                return text[pos];
            }
            public JsonValue ParseValue()
            {
                SkipWhitespace();
                char c = Peek();
                if (c == '{') return ParseObject();
                if (c == '[') return ParseArray();
                if (c == '"') return FromString(ParseString());
                if (c == 't') { Expect("true"); return FromBool(true); }
                if (c == 'f') { Expect("false"); return FromBool(false); }
                if (c == 'n') { Expect("null"); return Null(); }
                return ParseNumber();
            }
            private void Expect(string literal)
            {
                if (pos + literal.Length > text.Length ||
                    string.CompareOrdinal(text, pos, literal, 0, literal.Length) != 0)
                    throw new FormatException("bad literal");
                pos += literal.Length;
            }
            private JsonValue ParseObject()
            {
                JsonValue obj = NewObject();
                pos++; // {
                SkipWhitespace();
                if (Peek() == '}') { pos++; return obj; }
                while (true)
                {
                    SkipWhitespace();
                    if (Peek() != '"') throw new FormatException("object key");
                    string key = ParseString();
                    SkipWhitespace();
                    if (Peek() != ':') throw new FormatException("object colon");
                    pos++;
                    JsonValue value = ParseValue();
                    obj.Set(key, value);
                    SkipWhitespace();
                    char c = Peek();
                    if (c == ',') { pos++; continue; }
                    if (c == '}') { pos++; return obj; }
                    throw new FormatException("object separator");
                }
            }
            private JsonValue ParseArray()
            {
                JsonValue arr = NewArray();
                pos++; // [
                SkipWhitespace();
                if (Peek() == ']') { pos++; return arr; }
                while (true)
                {
                    arr.Items.Add(ParseValue());
                    SkipWhitespace();
                    char c = Peek();
                    if (c == ',') { pos++; continue; }
                    if (c == ']') { pos++; return arr; }
                    throw new FormatException("array separator");
                }
            }
            private string ParseString()
            {
                pos++; // opening quote
                StringBuilder sb = new StringBuilder();
                while (true)
                {
                    if (pos >= text.Length) throw new FormatException("unterminated string");
                    char c = text[pos++];
                    if (c == '"') return sb.ToString();
                    if (c == '\\')
                    {
                        if (pos >= text.Length) throw new FormatException("bad escape");
                        char e = text[pos++];
                        switch (e)
                        {
                            case '"': sb.Append('"'); break;
                            case '\\': sb.Append('\\'); break;
                            case '/': sb.Append('/'); break;
                            case 'b': sb.Append('\b'); break;
                            case 'f': sb.Append('\f'); break;
                            case 'n': sb.Append('\n'); break;
                            case 'r': sb.Append('\r'); break;
                            case 't': sb.Append('\t'); break;
                            case 'u':
                                if (pos + 4 > text.Length) throw new FormatException("bad unicode escape");
                                int code = int.Parse(text.Substring(pos, 4),
                                    NumberStyles.HexNumber, CultureInfo.InvariantCulture);
                                pos += 4;
                                sb.Append((char)code);
                                break;
                            default: throw new FormatException("bad escape");
                        }
                    }
                    else sb.Append(c);
                }
            }
            private JsonValue ParseNumber()
            {
                int start = pos;
                if (pos < text.Length && text[pos] == '-') pos++;
                while (pos < text.Length && char.IsDigit(text[pos])) pos++;
                if (pos < text.Length && text[pos] == '.')
                {
                    pos++;
                    while (pos < text.Length && char.IsDigit(text[pos])) pos++;
                }
                if (pos < text.Length && (text[pos] == 'e' || text[pos] == 'E'))
                {
                    pos++;
                    if (pos < text.Length && (text[pos] == '+' || text[pos] == '-')) pos++;
                    while (pos < text.Length && char.IsDigit(text[pos])) pos++;
                }
                if (pos == start) throw new FormatException("bad value");
                double number;
                if (!double.TryParse(text.Substring(start, pos - start),
                        NumberStyles.Float, CultureInfo.InvariantCulture, out number))
                    throw new FormatException("bad number");
                return FromNumber(number);
            }
        }

        public string ToJson()
        {
            StringBuilder sb = new StringBuilder();
            WriteTo(sb);
            return sb.ToString();
        }

        private void WriteTo(StringBuilder sb)
        {
            switch (Type)
            {
                case Kind.Null: sb.Append("null"); break;
                case Kind.Bool: sb.Append(Bool ? "true" : "false"); break;
                case Kind.Number:
                    if (Number == Math.Floor(Number) && Math.Abs(Number) < 9007199254740992.0)
                        sb.Append(((long)Number).ToString(CultureInfo.InvariantCulture));
                    else
                        sb.Append(Number.ToString("R", CultureInfo.InvariantCulture));
                    break;
                case Kind.String: WriteString(sb, String); break;
                case Kind.Array:
                    sb.Append('[');
                    for (int i = 0; i < Items.Count; i++)
                    {
                        if (i > 0) sb.Append(',');
                        Items[i].WriteTo(sb);
                    }
                    sb.Append(']');
                    break;
                case Kind.Object:
                    sb.Append('{');
                    for (int i = 0; i < Members.Count; i++)
                    {
                        if (i > 0) sb.Append(',');
                        WriteString(sb, Members[i].Key);
                        sb.Append(':');
                        Members[i].Value.WriteTo(sb);
                    }
                    sb.Append('}');
                    break;
            }
        }

        private static void WriteString(StringBuilder sb, string value)
        {
            sb.Append('"');
            foreach (char c in value)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20)
                            sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append('"');
        }
    }

    public sealed class QuotaSettings
    {
        public bool TopMost;
        public bool FirstRunDone;
    }

    public sealed class QuotaLimitWindow
    {
        public double? UsedPercent;
        public double? WindowMinutes;
        public long? ResetsAt;
    }

    public sealed class QuotaLimits
    {
        public QuotaLimitWindow Primary;
        public QuotaLimitWindow Secondary;
        // Raw JSON as stored in the cache / log, preserved verbatim when
        // the cache is rewritten so old and new versions interoperate.
        public JsonValue Raw;

        public static QuotaLimits FromJson(JsonValue json)
        {
            if (json == null || !json.IsObject) return null;
            QuotaLimits limits = new QuotaLimits();
            limits.Raw = json;
            limits.Primary = WindowFromJson(json.Get("primary"));
            limits.Secondary = WindowFromJson(json.Get("secondary"));
            if (limits.Primary == null && limits.Secondary == null) return null;
            return limits;
        }

        private static QuotaLimitWindow WindowFromJson(JsonValue json)
        {
            if (json == null || !json.IsObject) return null;
            QuotaLimitWindow window = new QuotaLimitWindow();
            JsonValue used = json.Get("used_percent");
            if (used != null && used.IsNumber) window.UsedPercent = used.Number;
            JsonValue minutes = json.Get("window_minutes");
            if (minutes != null && minutes.IsNumber) window.WindowMinutes = minutes.Number;
            JsonValue resets = json.Get("resets_at");
            if (resets != null && resets.IsNumber)
                window.ResetsAt = (long)Math.Round(resets.Number, MidpointRounding.AwayFromZero);
            return window;
        }

        public JsonValue ToJson()
        {
            if (Raw != null) return Raw;
            JsonValue obj = JsonValue.NewObject();
            if (Primary != null) obj.Set("primary", WindowToJson(Primary));
            if (Secondary != null) obj.Set("secondary", WindowToJson(Secondary));
            return obj;
        }

        private static JsonValue WindowToJson(QuotaLimitWindow window)
        {
            JsonValue obj = JsonValue.NewObject();
            obj.Set("used_percent", window.UsedPercent.HasValue
                ? JsonValue.FromNumber(window.UsedPercent.Value) : JsonValue.Null());
            obj.Set("window_minutes", window.WindowMinutes.HasValue
                ? JsonValue.FromNumber(window.WindowMinutes.Value) : JsonValue.Null());
            obj.Set("resets_at", window.ResetsAt.HasValue
                ? JsonValue.FromNumber(window.ResetsAt.Value) : JsonValue.Null());
            return obj;
        }
    }

    public sealed class UsageResult
    {
        public string Provider = "Codex";
        public string Source = "Log";
        public long Input;
        public long Output;
        public int Events;
        public long MonthInput;
        public long MonthOutput;
        public QuotaLimits Limits;
        public DateTimeOffset Observed = DateTimeOffset.MinValue;
        public bool HasData;
        // Muse page fields.
        public bool IsStale;
        public long? UpdatedAt;
        public double? WeeklyUsedPercent;
        public long? WeeklyResetsAt;
        public long? AdditionalTokensRemaining;
        public double? AdditionalUsedPercent;
        // Diagnostics for tests.
        public int FilesTotal;
        public int FilesRead;
        public int FilesFromCache;
        public int FilesSkipped;
        public long BytesRead;
    }

    public sealed class QuotaRowDisplay
    {
        public string Caption;
        public string ResetText;
        public double Remaining;
        public string ColorName;
        public bool IsExpired;
    }

    public sealed class MuseDisplay
    {
        public string Heading;
        public string QuotaHeading;
        public string TotalText;
        public string DetailsText;
        public string MonthLabel;
        public string MonthDetails;
        public string WeeklyCaption;
        public string WeeklyResetText;
        public double? WeeklyRemaining;
        public string WeeklyColorName;
        public bool WeeklyExpired;
        public string AdditionalCaption;
        public string AdditionalResetText;
        public double? AdditionalRemaining;
        public string AdditionalColorName;
        public string RecordText;
        public string LinkText;
        public string LinkAction;
    }

    public sealed class WidgetTheme
    {
        public string Mode;
        public string Background; // null = transparent
        public string Text;
        public string Muted;
        public string Link;
        public string Track;
    }

    public struct RectEdges
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
        public RectEdges(int left, int top, int right, int bottom)
        {
            Left = left; Top = top; Right = right; Bottom = bottom;
        }
    }
public static class QuotaPaths
{
public static string InstallDirectoryName { get { return "GPT quota";}}

public static string DataDirectory()
{
string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
if (!string.IsNullOrEmpty(local)) return Path.Combine(local, InstallDirectoryName);
return Path.GetTempPath();
}

public static string CodexSessionRoot()
{
string home = Environment.GetEnvironmentVariable("CODEX_HOME");
if (!string.IsNullOrEmpty(home)) return Path.Combine(home, "sessions");
string profile = Environment.GetEnvironmentVariable("USERPROFILE");
if (!string.IsNullOrEmpty(profile))
return Path.Combine(Path.Combine(profile, ".codex"), "sessions");
string userHome = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
return Path.Combine(Path.Combine(userHome, ".codex"), "sessions");
}

public static string CachePath(string overridePath)
{
if (!string.IsNullOrEmpty(overridePath)) return overridePath;
string env = Environment.GetEnvironmentVariable("GPT_QUOTA_CACHE_PATH");
if (!string.IsNullOrEmpty(env)) return env;
if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("LOCALAPPDATA")))
return Path.Combine(DataDirectory(), "usage-cache.json");
return Path.Combine(Path.GetTempPath(), "GPT-quota-usage-cache.json");
}

public static string MuseQuotaPath(string overridePath)
{
if (!string.IsNullOrEmpty(overridePath)) return overridePath;
string env = Environment.GetEnvironmentVariable("GPT_QUOTA_MUSE_PATH");
if (!string.IsNullOrEmpty(env)) return env;
if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("LOCALAPPDATA")))
return Path.Combine(DataDirectory(), "muse-quota.json");
return Path.Combine(Path.GetTempPath(), "GPT-quota-muse-quota.json");
}

public static string SettingsPath(string overridePath)
{
if (!string.IsNullOrEmpty(overridePath)) return overridePath;
string env = Environment.GetEnvironmentVariable("GPT_QUOTA_SETTINGS_PATH");
if (!string.IsNullOrEmpty(env)) return env;
if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("LOCALAPPDATA")))
return Path.Combine(DataDirectory(), "settings.json");
return Path.Combine(Path.GetTempPath(), "GPT-quota-settings.json");
}
}

public static class QuotaSettingsStore
{
// Missing or corrupt settings fall back to defaults, same as the
// script version; the file format is unchanged.
public static QuotaSettings Load(string path)
{
QuotaSettings settings = new QuotaSettings();
try
{
string file = QuotaPaths.SettingsPath(path);
if (!File.Exists(file)) return settings;
JsonValue data;
if (!JsonValue.TryParse(File.ReadAllText(file, Encoding.UTF8), out data) ||
data == null ||!data.IsObject)
return settings;
JsonValue topmost = data.Get("topmost");
if (topmost!= null && topmost.IsBool) settings.TopMost = topmost.Bool;
JsonValue firstRun = data.Get("first_run_done");
if (firstRun!= null && firstRun.IsBool) settings.FirstRunDone = firstRun.Bool;
return settings;
}
catch { return settings;}
}

// Best effort: a failed write keeps the in-memory choice for this
// run and the guide simply shows again next start.
public static bool Save(QuotaSettings settings, string path)
{
try
{
string file = QuotaPaths.SettingsPath(path);
string dir = Path.GetDirectoryName(file);
if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
JsonValue data = JsonValue.NewObject();
data.Set("topmost", JsonValue.FromBool(settings.TopMost));
data.Set("first_run_done", JsonValue.FromBool(settings.FirstRunDone));
File.WriteAllText(file, data.ToJson(), new UTF8Encoding(false));
return true;
}
catch { return false;}
}

public static bool IsFirstRun(string path)
{
return!Load(path).FirstRunDone;
}

public static bool MarkFirstRunDone(string path)
{
QuotaSettings settings = Load(path);
settings.FirstRunDone = true;
return Save(settings, path);
}
}

public static class QuotaText
{
public static string GuideText
{
get
{
return
"欢迎使用 Quota\n" +
"\n" +
"\n" +
"小窗按前台软件自动切换：切到 Codex 显示今日/本月 token 与剩余额度；切到 Muse 显示本周剩余额度、重置倒计时和额外 token 余额；切到其他软件保持上次显示。\n" +
"\n" +
"\n" +
"拖动顶部标题移动小窗。右键托盘图标可以显示/隐藏小窗、手动锁定 Codex 或 Muse（或恢复自动识别）、复制 Muse 同步指令、打开本说明、勾选「置顶显示」、检查更新或退出。勾选置顶后小窗常显浅灰色背景、文字变深色，避免与下方窗口文字重叠看不清；取消置顶恢复透明。\n" +
"\n" +
"\n" +
"Muse 额度由你的 Muse 同步到本机后小窗才能显示。点下面「复制 Muse 同步指令」，粘贴给你的 Muse 并允许写入，之后每 30 分钟自动同步。Codex 页开箱即用，不需要这一步。\n" +
"\n" +
"\n" +
"启动时只打开小窗，不会自动打开 ChatGPT，也不会开机自启。";
}
}

// Instruction text the user pastes to their own Muse so it syncs
// their quota to the local file. The widget cannot read Muse
// quota itself and cannot ask Muse for permission; this one
// paste is the whole setup.
public static string MuseSyncPrompt
{
get
{
return
"请帮我把我的 Muse 额度定时同步到这台 Windows 电脑，供 Quota 小窗显示：\n" +
"每 30 分钟读取一次我的 Muse 用量（本周额度已用百分比、重置时间、额外 token 已用百分比与剩余量），\n" +
"写入文件 %LOCALAPPDATA%\\GPT quota\\muse-quota.json（单行 JSON，覆盖写入）：\n" +
"{\"provider\":\"Muse\",\"updated_at\":<当前Unix秒>,\"weekly_used_percent\":<0-100数字>,\"weekly_resets_at\":<重置时间Unix秒>,\"additional_tokens_remaining\":<整数或null>,\"additional_used_percent\":<0-100数字或null>}\n" +
"电脑离线时跳过、不要打扰我；只写这一个文件，不读不改我电脑上其他文件。先立即同步一次让我确认小窗能显示。";
}
}
}

public static class ProviderDetection
{
// Maps a foreground process to a provider, or null when it is
// neither AI app (the caller then keeps showing the previous
// provider). Matching is deliberately tolerant because the Muse
// app's main process name is not confirmed: name token or a Muse
// directory segment in the path both count. Browsers and the
// widget itself never match, so reading Muse in a browser tab
// does not flip the widget.
public static string ForProcess(string name, string path)
{
string processName = "";
if (!string.IsNullOrEmpty(name))
{
processName = name.Trim();
if (processName.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
processName = processName.Substring(0, processName.Length - 4);
}
string lower = processName.ToLowerInvariant();
if (lower == "chrome" || lower == "msedge" || lower == "firefox" ||
lower == "powershell" || lower == "pwsh" || lower == "gpt quota")
return null;
if (processName == "ChatGPT" || processName == "codex") return "Codex";
if (Regex.IsMatch(processName, @"(^|[\s\.\-_])Muse($|[\s\.\-_])",
RegexOptions.IgnoreCase))
return "Muse";
if (!string.IsNullOrEmpty(path))
{
if (Regex.IsMatch(path, @"OpenAI\.Codex", RegexOptions.IgnoreCase))
return "Codex";
if (Regex.IsMatch(path, @"(^|[\\/])Muse([\\/]|$)",
RegexOptions.IgnoreCase))
return "Muse";
}
return null;
}

// True when a window rectangle covers the whole monitor
// (including the taskbar area), i.e. a fullscreen app. A merely
// maximized window stops above the taskbar, so its bottom edge
// falls short and this returns false.
public static bool IsFullscreenRect(RectEdges? window, RectEdges? monitor)
{
return IsFullscreenRect(window, monitor, 2);
}

public static bool IsFullscreenRect(RectEdges? window, RectEdges? monitor, int tolerance)
{
if (!window.HasValue ||!monitor.HasValue) return false;
RectEdges w = window.Value;
RectEdges m = monitor.Value;
return w.Left <= m.Left + tolerance &&
w.Top <= m.Top + tolerance &&
w.Right >= m.Right - tolerance &&
w.Bottom >= m.Bottom - tolerance;
}

// Transparent normally; while pinned on top the widget always
// shows a light gray panel with dark text, so it stays readable
// over any window underneath (maximized apps included, not only
// true fullscreen). The fullscreen argument no longer affects
// the theme and is kept only for call-site compatibility.
public static WidgetTheme Theme(bool topMost, bool fullscreen)
{
if (topMost)
{
return new WidgetTheme
{
Mode = "Gray",
Background = "#E9ECEF",
Text = "#1F2937",
Muted = "#5B6B7C",
Link = "#0B6B3A",
Track = "#C3CCD6"
};
}
return new WidgetTheme
{
Mode = "Transparent",
Background = null,
Text = "#F9FAFC",
Muted = "#DAE2ED",
Link = "#C9F8DF",
Track = "#DBE6DF"
};
}
}

public static class QuotaFormat
{
public static string TokenCount(long? tokens)
{
if (!tokens.HasValue) return "—";
return TokenCountValue(tokens.Value);
}

private static string TokenCountValue(double value)
{
if (double.IsNaN(value) || value < 0) return "—";
double[] scales = { 1000000000.0, 1000000.0, 1000.0};
string[] units = { "B", "M", "K"};
for (int i = 0; i < scales.Length; i++)
{
if (value >= scales[i])
{
double scaled = value / scales[i];
double rounded = scaled >= 100
? Math.Round(scaled, 0, MidpointRounding.AwayFromZero)
: Math.Round(scaled, 1, MidpointRounding.AwayFromZero);
if (rounded >= 1000 && i > 0)
{
// 999999 tokens is 1M, not 1000K.
double promoted = Math.Round(value / scales[i - 1], 1,
MidpointRounding.AwayFromZero);
return TrimDecimal(promoted) + units[i - 1];
}
if (scaled >= 100)
return rounded.ToString("0", CultureInfo.InvariantCulture) + units[i];
return TrimDecimal(rounded) + units[i];
}
}
long whole = (long)Math.Round(value, 0, MidpointRounding.AwayFromZero);
return whole.ToString("N0", CultureInfo.InvariantCulture);
}

private static string TrimDecimal(double value)
{
string text = value.ToString("0.0", CultureInfo.InvariantCulture);
return text.TrimEnd('0').TrimEnd('.');
}

public static string WindowLabel(double windowMinutes)
{
if (double.IsNaN(windowMinutes) || windowMinutes <= 0) return "额度";
if (windowMinutes >= 1440 && windowMinutes % 1440 == 0)
return General(windowMinutes / 1440) + " 天额度";
if (windowMinutes < 60)
return General(windowMinutes) + " 分钟额度";
if (windowMinutes % 60 == 0)
return General(windowMinutes / 60) + " 小时额度";
double hours = Math.Floor(windowMinutes / 60);
double minutes = windowMinutes - hours * 60;
return General(hours) + " 小时 " + General(minutes) + " 分钟额度";
}

private static string General(double value)
{
return value.ToString("G", CultureInfo.InvariantCulture);
}

public static string Countdown(DateTimeOffset reset, DateTimeOffset now)
{
TimeSpan span = reset - now;
if (span.TotalSeconds < 60) return "还有不到1分钟";
if (span.TotalDays >= 1)
{
int days = (int)Math.Floor(span.TotalDays);
if (span.Hours > 0)
return string.Format(CultureInfo.InvariantCulture,
"还有 {0}天{1}小时", days, span.Hours);
return string.Format(CultureInfo.InvariantCulture, "还有 {0}天", days);
}
if (span.TotalHours >= 1)
{
int hours = (int)Math.Floor(span.TotalHours);
if (span.Minutes > 0)
return string.Format(CultureInfo.InvariantCulture,
"还有 {0}小时{1}分", hours, span.Minutes);
return string.Format(CultureInfo.InvariantCulture, "还有 {0}小时", hours);
}
return string.Format(CultureInfo.InvariantCulture,
"还有 {0}分", (int)Math.Floor(span.TotalMinutes));
}

public static string RemainingPercent(double remaining)
{
double value = Math.Min(100.0, Math.Max(0.0, remaining));
if (value > 0 && value < 1) return "<1%";
long rounded = (long)Math.Round(value, 0, MidpointRounding.AwayFromZero);
return rounded.ToString(CultureInfo.InvariantCulture) + "%";
}

// Remaining <= 20% orange, <= 10% red, otherwise green. No yellow.
public static string ColorName(double remaining)
{
double value = Math.Min(100.0, Math.Max(0.0, remaining));
if (value <= 10) return "Red";
if (value <= 20) return "Orange";
return "Green";
}

// Quota rows sorted by window length, not by primary/secondary
// slot; unknown lengths sort last, ties keep slot order.
public static List<QuotaLimitWindow> SortLimits(QuotaLimits limits)
{
List<QuotaLimitWindow> result = new List<QuotaLimitWindow>();
if (limits == null) return result;
List<KeyValuePair<double, QuotaLimitWindow>> candidates =
new List<KeyValuePair<double, QuotaLimitWindow>>();
if (limits.Primary!= null)
candidates.Add(new KeyValuePair<double, QuotaLimitWindow>(
limits.Primary.WindowMinutes.HasValue
? limits.Primary.WindowMinutes.Value
: double.PositiveInfinity, limits.Primary));
if (limits.Secondary!= null)
candidates.Add(new KeyValuePair<double, QuotaLimitWindow>(
limits.Secondary.WindowMinutes.HasValue
? limits.Secondary.WindowMinutes.Value
: double.PositiveInfinity, limits.Secondary));
// Insertion order is slot order; List.Sort is not stable, so
// sort indices with the slot as tiebreaker.
List<int> order = new List<int>();
for (int i = 0; i < candidates.Count; i++) order.Add(i);
order.Sort(delegate(int a, int b)
{
int byMinutes = candidates[a].Key.CompareTo(candidates[b].Key);
return byMinutes!= 0? byMinutes: a.CompareTo(b);
});
foreach (int i in order) result.Add(candidates[i].Value);
return result;
}

public static QuotaRowDisplay QuotaRow(QuotaLimitWindow limit, DateTimeOffset now)
{
if (limit == null ||!limit.ResetsAt.HasValue || limit.ResetsAt.Value == 0 ||
!limit.UsedPercent.HasValue)
return null;
double remaining = Math.Min(100.0, Math.Max(0.0, 100.0 - limit.UsedPercent.Value));
string label = WindowLabel(limit.WindowMinutes.HasValue
? limit.WindowMinutes.Value: 0);
DateTimeOffset reset = DateTimeOffset.FromUnixTimeSeconds(limit.ResetsAt.Value)
.ToLocalTime();
if (reset <= now)
{
return new QuotaRowDisplay
{
Caption = label + "  ·  待更新",
ResetText = "",
Remaining = remaining,
ColorName = ColorName(remaining),
IsExpired = true
};
}
return new QuotaRowDisplay
{
Caption = label + "  ·  剩 " + RemainingPercent(remaining),
ResetText = reset.ToString("MM-dd HH:mm", CultureInfo.InvariantCulture) +
" 重置 · " + Countdown(reset, now),
Remaining = remaining,
ColorName = ColorName(remaining),
IsExpired = false
};
}
}
    public static class MuseQuota
    {
        // Muse quota lives server-side with no local log or API, so Muse
        // syncs a small JSON file to this PC and the widget only reads it:
        //   { "provider": "Muse", "updated_at": <unix seconds>,
        //     "weekly_used_percent": <0-100>,
        //     "weekly_resets_at": <unix seconds>,
        //     "additional_tokens_remaining": <integer or null>,
        //     "additional_used_percent": <0-100 or null> }
        // A missing, corrupt, or invalid file is a no-data state, never
        // an error. Stale data is still returned; the UI labels it.
        public static UsageResult Read(string musePath, DateTimeOffset now)
        {
            UsageResult result = new UsageResult
            {
                Provider = "Muse",
                Source = "None",
                HasData = false
            };
            try
            {
                string path = QuotaPaths.MuseQuotaPath(musePath);
                if (!File.Exists(path)) return result;
                JsonValue data;
                if (!JsonValue.TryParse(File.ReadAllText(path, Encoding.UTF8), out data) ||
                    data == null || !data.IsObject)
                    return result;
                JsonValue provider = data.Get("provider");
                if (provider != null && !provider.IsNull &&
                    (!provider.IsString || provider.String != "Muse"))
                    return result;
                double updatedAt, weeklyUsed, resetsAt;
                if (!NumberField(data, "updated_at", out updatedAt) || updatedAt <= 0)
                    return result;
                if (!NumberField(data, "weekly_used_percent", out weeklyUsed) ||
                    weeklyUsed < 0 || weeklyUsed > 100)
                    return result;
                if (!NumberField(data, "weekly_resets_at", out resetsAt) || resetsAt <= 0)
                    return result;
                long? additionalRemaining = null;
                JsonValue remainingJson = data.Get("additional_tokens_remaining");
                if (remainingJson != null && !remainingJson.IsNull)
                {
                    if (!remainingJson.IsNumber || remainingJson.Number < 0) return result;
                    additionalRemaining = (long)Math.Round(remainingJson.Number,
                        MidpointRounding.AwayFromZero);
                }
                double? additionalUsed = null;
                JsonValue usedJson = data.Get("additional_used_percent");
                if (usedJson != null && !usedJson.IsNull)
                {
                    if (!usedJson.IsNumber || usedJson.Number < 0 || usedJson.Number > 100)
                        return result;
                    additionalUsed = usedJson.Number;
                }
                long updated = (long)Math.Round(updatedAt, MidpointRounding.AwayFromZero);
                long resets = (long)Math.Round(resetsAt, MidpointRounding.AwayFromZero);
                result.Source = "Sync";
                result.HasData = true;
                result.UpdatedAt = updated;
                result.WeeklyUsedPercent = weeklyUsed;
                result.WeeklyResetsAt = resets;
                result.AdditionalTokensRemaining = additionalRemaining;
                result.AdditionalUsedPercent = additionalUsed;
                result.Limits = new QuotaLimits
                {
                    Primary = new QuotaLimitWindow
                    {
                        UsedPercent = weeklyUsed,
                        WindowMinutes = 10080,
                        ResetsAt = resets
                    }
                };
                result.Observed = DateTimeOffset.FromUnixTimeSeconds(updated);
                result.IsStale = (now - result.Observed).TotalMinutes > 30;
                return result;
            }
            catch { return result; }
        }

        private static bool NumberField(JsonValue data, string key, out double value)
        {
            value = 0;
            JsonValue field = data.Get(key);
            if (field == null || !field.IsNumber) return false;
            value = field.Number;
            return true;
        }

        // Pure display model for the Muse page so the layout text is
        // testable without WinForms.
        public static MuseDisplay Display(UsageResult data, DateTimeOffset now)
        {
            MuseDisplay display = new MuseDisplay
            {
                Heading = "Quota  /  Muse 本周额度",
                QuotaHeading = "Muse 剩余额度",
                TotalText = "—",
                DetailsText = "暂无 Muse 额度数据，等待同步",
                MonthLabel = "额外 Token  —",
                MonthDetails = "等待同步",
                WeeklyCaption = "暂无额度记录",
                WeeklyResetText = "",
                WeeklyRemaining = null,
                WeeklyColorName = "Green",
                WeeklyExpired = false,
                AdditionalCaption = "额外 Token  ·  暂无记录",
                AdditionalResetText = "",
                AdditionalRemaining = null,
                AdditionalColorName = "Green",
                RecordText = "暂无 Muse 额度数据，等待同步",
                LinkText = "点此复制同步指令，粘贴给你的 Muse",
                LinkAction = "CopySyncPrompt"
            };
            if (data == null || !data.HasData) return display;

            double remaining = Math.Min(100.0,
                Math.Max(0.0, 100.0 - data.WeeklyUsedPercent.Value));
            display.TotalText = "剩 " + QuotaFormat.RemainingPercent(remaining);
            display.DetailsText = "本周已用 " +
                QuotaFormat.RemainingPercent(data.WeeklyUsedPercent.Value);
            display.MonthLabel = "额外 Token  " +
                QuotaFormat.TokenCount(data.AdditionalTokensRemaining);
            if (data.AdditionalUsedPercent.HasValue)
                display.MonthDetails = "额外额度已用 " +
                    QuotaFormat.RemainingPercent(data.AdditionalUsedPercent.Value);
            else if (data.AdditionalTokensRemaining.HasValue)
                display.MonthDetails = "额外额度余额";
            else
                display.MonthDetails = "暂无记录";

            QuotaRowDisplay weeklyRow = QuotaFormat.QuotaRow(new QuotaLimitWindow
            {
                UsedPercent = data.WeeklyUsedPercent.Value,
                WindowMinutes = 10080,
                ResetsAt = data.WeeklyResetsAt.Value
            }, now);
            if (weeklyRow != null)
            {
                display.WeeklyCaption = weeklyRow.Caption;
                display.WeeklyResetText = weeklyRow.ResetText;
                display.WeeklyRemaining = weeklyRow.Remaining;
                display.WeeklyColorName = weeklyRow.ColorName;
                display.WeeklyExpired = weeklyRow.IsExpired;
            }

            if (data.AdditionalUsedPercent.HasValue)
            {
                double additionalRemaining = Math.Min(100.0,
                    Math.Max(0.0, 100.0 - data.AdditionalUsedPercent.Value));
                display.AdditionalCaption = "额外 Token  ·  剩 " +
                    QuotaFormat.RemainingPercent(additionalRemaining);
                display.AdditionalRemaining = additionalRemaining;
                display.AdditionalColorName = QuotaFormat.ColorName(additionalRemaining);
                if (data.AdditionalTokensRemaining.HasValue)
                    display.AdditionalResetText = "余额 " +
                        QuotaFormat.TokenCount(data.AdditionalTokensRemaining);
            }
            else if (data.AdditionalTokensRemaining.HasValue)
            {
                display.AdditionalCaption = "额外 Token  ·  余额 " +
                    QuotaFormat.TokenCount(data.AdditionalTokensRemaining);
            }

            DateTimeOffset synced = DateTimeOffset
                .FromUnixTimeSeconds(data.UpdatedAt.Value).ToLocalTime();
            string syncedText = synced.ToString("MM-dd HH:mm", CultureInfo.InvariantCulture);
            display.LinkText = "额度由 Muse 同步 · " + syncedText;
            display.LinkAction = "None";
            display.RecordText = data.IsStale
                ? "数据较旧 · 同步于 " + syncedText : "";
            return display;
        }
    }

    internal sealed class UsageEvent
    {
        public long Time;
        public long Input;
        public long Output;
    }

    internal sealed class CacheEntry
    {
        public string Provider = "codex";
        public string Path;
        public long Offset;
        public long Length;
        public string MtimeUtc;
        public long? PreviousTotal;
        public List<UsageEvent> Events = new List<UsageEvent>();
        public QuotaLimits Limits;
        public string LimitsTime;
    }

    internal static class UsageCache
    {
        // Cache format is unchanged from the script versions:
        // { "version": 1, "files": [ { provider, path, offset, length,
        //   mtime_utc, previous_total, events: [{t,i,o}], limits,
        //   limits_time } ] }
        // Entries carry a provider tag and one provider's refresh never
        // prunes another provider's entries.
        public static Dictionary<string, CacheEntry> Read(string cachePath)
        {
            Dictionary<string, CacheEntry> entries =
                new Dictionary<string, CacheEntry>(StringComparer.OrdinalIgnoreCase);
            try
            {
                if (!File.Exists(cachePath)) return entries;
                JsonValue cache;
                if (!JsonValue.TryParse(File.ReadAllText(cachePath, Encoding.UTF8), out cache) ||
                    cache == null || !cache.IsObject)
                    return entries;
                JsonValue version = cache.Get("version");
                JsonValue files = cache.Get("files");
                if (version == null || !version.IsNumber || version.Number != 1 ||
                    files == null || !files.IsArray)
                    return new Dictionary<string, CacheEntry>(StringComparer.OrdinalIgnoreCase);
                foreach (JsonValue item in files.Items)
                {
                    try
                    {
                        CacheEntry entry = EntryFromJson(item);
                        if (entry != null) entries[entry.Path] = entry;
                    }
                    catch { /* skip one bad entry, keep the rest */ }
                }
            }
            catch
            {
                return new Dictionary<string, CacheEntry>(StringComparer.OrdinalIgnoreCase);
            }
            return entries;
        }

        private static CacheEntry EntryFromJson(JsonValue item)
        {
            if (item == null || !item.IsObject) return null;
            JsonValue path = item.Get("path");
            if (path == null || !path.IsString || path.String.Length == 0) return null;
            long offset = RequiredLong(item, "offset");
            long length = RequiredLong(item, "length");
            if (offset < 0 || length < 0 || offset > length) return null;
            string mtime = RequiredTimeString(item, "mtime_utc");
            CacheEntry entry = new CacheEntry();
            entry.Path = path.String;
            entry.Offset = offset;
            entry.Length = length;
            entry.MtimeUtc = mtime;
            JsonValue provider = item.Get("provider");
            if (provider != null && provider.IsString && provider.String.Length > 0)
                entry.Provider = provider.String;
            JsonValue previous = item.Get("previous_total");
            if (previous != null && !previous.IsNull)
            {
                if (!previous.IsNumber) return null;
                entry.PreviousTotal = (long)previous.Number;
            }
            JsonValue events = item.Get("events");
            if (events != null && !events.IsNull)
            {
                if (!events.IsArray) return null;
                foreach (JsonValue e in events.Items)
                {
                    if (e == null || !e.IsObject) return null;
                    entry.Events.Add(new UsageEvent
                    {
                        Time = RequiredLong(e, "t"),
                        Input = RequiredLong(e, "i"),
                        Output = RequiredLong(e, "o")
                    });
                }
            }
            JsonValue limits = item.Get("limits");
            if (limits != null && !limits.IsNull)
            {
                entry.LimitsTime = RequiredTimeString(item, "limits_time");
                entry.Limits = QuotaLimits.FromJson(limits);
                if (entry.Limits == null) entry.LimitsTime = null;
            }
            return entry;
        }

        private static long RequiredLong(JsonValue obj, string key)
        {
            JsonValue value = obj.Get(key);
            if (value == null || !value.IsNumber)
                throw new FormatException("missing " + key);
            return (long)value.Number;
        }

        private static string RequiredTimeString(JsonValue obj, string key)
        {
            JsonValue value = obj.Get(key);
            if (value == null || !value.IsString)
                throw new FormatException("missing " + key);
            DateTimeOffset parsed;
            if (!DateTimeOffset.TryParse(value.String, CultureInfo.InvariantCulture,
                    DateTimeStyles.None, out parsed))
                throw new FormatException("bad time " + key);
            return value.String;
        }

        public static void Write(string cachePath, List<CacheEntry> entries)
        {
            string directory = Path.GetDirectoryName(cachePath);
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
            JsonValue files = JsonValue.NewArray();
            foreach (CacheEntry entry in entries) files.Items.Add(EntryToJson(entry));
            JsonValue cache = JsonValue.NewObject();
            cache.Set("version", JsonValue.FromNumber(1));
            cache.Set("files", files);
            string temp = cachePath + ".tmp-" + Guid.NewGuid().ToString("N");
            try
            {
                File.WriteAllText(temp, cache.ToJson(), new UTF8Encoding(false));
                if (File.Exists(cachePath))
                {
                    string backup = cachePath + ".bak-" + Guid.NewGuid().ToString("N");
                    try { File.Replace(temp, cachePath, backup); }
                    finally
                    {
                        try { if (File.Exists(backup)) File.Delete(backup); }
                        catch { }
                    }
                }
                else File.Move(temp, cachePath);
            }
            finally
            {
                try { if (File.Exists(temp)) File.Delete(temp); }
                catch { }
            }
        }

        private static JsonValue EntryToJson(CacheEntry entry)
        {
            JsonValue events = JsonValue.NewArray();
            foreach (UsageEvent e in entry.Events)
            {
                JsonValue item = JsonValue.NewObject();
                item.Set("t", JsonValue.FromNumber(e.Time));
                item.Set("i", JsonValue.FromNumber(e.Input));
                item.Set("o", JsonValue.FromNumber(e.Output));
                events.Items.Add(item);
            }
            JsonValue obj = JsonValue.NewObject();
            obj.Set("provider", JsonValue.FromString(entry.Provider));
            obj.Set("path", JsonValue.FromString(entry.Path));
            obj.Set("offset", JsonValue.FromNumber(entry.Offset));
            obj.Set("length", JsonValue.FromNumber(entry.Length));
            obj.Set("mtime_utc", JsonValue.FromString(entry.MtimeUtc));
            obj.Set("previous_total", entry.PreviousTotal.HasValue
                ? JsonValue.FromNumber(entry.PreviousTotal.Value) : JsonValue.Null());
            obj.Set("events", events);
            obj.Set("limits", entry.Limits != null
                ? entry.Limits.ToJson() : JsonValue.Null());
            obj.Set("limits_time", entry.LimitsTime != null
                ? JsonValue.FromString(entry.LimitsTime) : JsonValue.Null());
            return obj;
        }
    }

    internal sealed class SessionSegment
    {
        public List<UsageEvent> Events = new List<UsageEvent>();
        public QuotaLimits Limits;
        public DateTimeOffset LimitsTime = DateTimeOffset.MinValue;
        public long? PreviousTotal;
        public long NewOffset;
        public long BytesRead;
    }

    public static class CodexUsage
    {
        // Parses session log bytes starting at offset. A trailing line
        // without a newline is only consumed when it already parses as
        // complete JSON, so a half-written line is retried on the next
        // refresh instead of being lost.
        internal static SessionSegment ReadSegment(string path, long offset,
            long? previousTotal)
        {
            byte[] bytes;
            using (FileStream stream = new FileStream(path, FileMode.Open,
                FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (offset > 0) stream.Seek(offset, SeekOrigin.Begin);
                using (MemoryStream memory = new MemoryStream())
                {
                    stream.CopyTo(memory);
                    bytes = memory.ToArray();
                }
            }

            int consume = bytes.Length;
            if (bytes.Length > 0 && bytes[bytes.Length - 1] != 10)
            {
                int lastNewline = -1;
                for (int i = bytes.Length - 1; i >= 0; i--)
                {
                    if (bytes[i] == 10) { lastNewline = i; break; }
                }
                int tailStart = lastNewline + 1;
                string tail = Encoding.UTF8
                    .GetString(bytes, tailStart, bytes.Length - tailStart).Trim();
                bool tailComplete = tail.Length == 0;
                if (!tailComplete)
                {
                    JsonValue ignored;
                    tailComplete = JsonValue.TryParse(tail, out ignored);
                }
                if (!tailComplete) consume = tailStart;
            }

            SessionSegment segment = new SessionSegment();
            segment.PreviousTotal = previousTotal;
            segment.NewOffset = offset + consume;
            segment.BytesRead = bytes.Length;
            if (consume > 0)
            {
                string text = Encoding.UTF8.GetString(bytes, 0, consume);
                if (offset == 0 && text.Length > 0 && text[0] == '\uFEFF')
                    text = text.Substring(1);
                foreach (string rawLine in text.Split('\n'))
                {
                    string line = rawLine.TrimEnd('\r');
                    if (line.IndexOf("\"token_count\"", StringComparison.Ordinal) < 0)
                        continue;
                    JsonValue evt;
                    if (!JsonValue.TryParse(line, out evt) || evt == null || !evt.IsObject)
                        continue;
                    JsonValue type = evt.Get("type");
                    JsonValue payload = evt.Get("payload");
                    if (type == null || !type.IsString || type.String != "event_msg" ||
                        payload == null || !payload.IsObject)
                        continue;
                    JsonValue payloadType = payload.Get("type");
                    if (payloadType == null || !payloadType.IsString ||
                        payloadType.String != "token_count")
                        continue;
                    JsonValue timestamp = evt.Get("timestamp");
                    DateTimeOffset time;
                    if (timestamp == null || !timestamp.IsString ||
                        !DateTimeOffset.TryParse(timestamp.String,
                            CultureInfo.InvariantCulture, DateTimeStyles.None, out time))
                        continue;
                    JsonValue rateLimits = payload.Get("rate_limits");
                    if (rateLimits != null && rateLimits.IsObject)
                    {
                        JsonValue limitId = rateLimits.Get("limit_id");
                        bool idOk = limitId == null || limitId.IsNull ||
                            (limitId.IsString && limitId.String == "codex");
                        QuotaLimits limits = QuotaLimits.FromJson(rateLimits);
                        if (idOk && limits != null && time > segment.LimitsTime)
                        {
                            segment.Limits = limits;
                            segment.LimitsTime = time;
                        }
                    }
                    JsonValue info = payload.Get("info");
                    if (info == null || !info.IsObject) continue;
                    JsonValue usage = info.Get("last_token_usage");
                    JsonValue total = info.Get("total_token_usage");
                    if (usage == null || !usage.IsObject ||
                        total == null || !total.IsObject)
                        continue;
                    long currentTotal, input, output;
                    if (!LongField(total, "total_tokens", out currentTotal) ||
                        !LongField(usage, "input_tokens", out input) ||
                        !LongField(usage, "output_tokens", out output))
                        continue;
                    if (segment.PreviousTotal.HasValue &&
                        currentTotal == segment.PreviousTotal.Value)
                        continue;
                    segment.PreviousTotal = currentTotal;
                    segment.Events.Add(new UsageEvent
                    {
                        Time = time.ToUnixTimeSeconds(),
                        Input = input,
                        Output = output
                    });
                }
            }
            return segment;
        }

        private static bool LongField(JsonValue obj, string key, out long value)
        {
            value = 0;
            JsonValue field = obj.Get(key);
            if (field == null || !field.IsNumber) return false;
            value = (long)field.Number;
            return true;
        }

        public static UsageResult Read(string sessionRoot, string cachePath,
            DateTimeOffset now, bool skipAccountQuota)
        {
            string root = sessionRoot;
            if (string.IsNullOrEmpty(root))
            {
                string env = Environment.GetEnvironmentVariable("GPT_QUOTA_SESSION_ROOT");
                root = !string.IsNullOrEmpty(env) ? env : QuotaPaths.CodexSessionRoot();
            }
            string cacheFile = QuotaPaths.CachePath(cachePath);
            DateTime midnight = now.LocalDateTime.Date;
            DateTime monthStart = new DateTime(midnight.Year, midnight.Month, 1);
            DateTime monthEnd = monthStart.AddMonths(1);

            List<FileInfo> files = new List<FileInfo>();
            try
            {
                if (Directory.Exists(root))
                {
                    foreach (string file in Directory.GetFiles(root, "*.jsonl",
                        SearchOption.AllDirectories))
                        files.Add(new FileInfo(file));
                }
            }
            catch { /* unreadable root is an empty result, not an error */ }
            files.Sort(delegate(FileInfo a, FileInfo b)
            {
                return b.LastWriteTime.CompareTo(a.LastWriteTime);
            });

            Dictionary<string, CacheEntry> cache = UsageCache.Read(cacheFile);
            HashSet<string> existingPaths =
                new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            List<CacheEntry> entriesOut = new List<CacheEntry>();
            foreach (CacheEntry cached in cache.Values)
                if (cached.Provider != "codex") entriesOut.Add(cached);

            UsageResult result = new UsageResult();
            result.Provider = "Codex";
            result.FilesTotal = files.Count;
            QuotaLimits latest = null;
            DateTimeOffset latestTime = DateTimeOffset.MinValue;
            bool dirty = false;

            foreach (FileInfo file in files)
            {
                existingPaths.Add(file.FullName);
                CacheEntry entry;
                if (!cache.TryGetValue(file.FullName, out entry) ||
                    entry.Provider != "codex")
                    entry = null;
                string mtimeUtc = file.LastWriteTimeUtc.ToString("o",
                    CultureInfo.InvariantCulture);
                bool isMonthFile = file.LastWriteTime >= monthStart;

                bool unchanged = false;
                if (entry != null && entry.Length == file.Length)
                {
                    DateTimeOffset cachedMtime;
                    if (DateTimeOffset.TryParse(entry.MtimeUtc,
                            CultureInfo.InvariantCulture, DateTimeStyles.None,
                            out cachedMtime) &&
                        cachedMtime.UtcDateTime == file.LastWriteTimeUtc)
                        unchanged = true;
                }

                if (unchanged)
                {
                    // Unchanged file: reuse cached events without opening it.
                    result.FilesFromCache++;
                }
                else if (!isMonthFile && entry == null && latest != null)
                {
                    // Older than this month and a quota record is already
                    // known from a newer file: parsing it could not change
                    // this month's totals. Month files are never skipped.
                    result.FilesSkipped++;
                    continue;
                }
                else
                {
                    bool append = false;
                    if (entry != null && file.Length > entry.Length)
                    {
                        DateTimeOffset cachedMtime;
                        if (DateTimeOffset.TryParse(entry.MtimeUtc,
                                CultureInfo.InvariantCulture, DateTimeStyles.None,
                                out cachedMtime) &&
                            file.LastWriteTimeUtc >= cachedMtime.UtcDateTime)
                            append = true; // grew: only appended bytes are new
                    }
                    SessionSegment segment = null;
                    try
                    {
                        if (append)
                        {
                            segment = ReadSegment(file.FullName, entry.Offset,
                                entry.PreviousTotal);
                            List<UsageEvent> merged =
                                new List<UsageEvent>(entry.Events);
                            merged.AddRange(segment.Events);
                            segment.Events = merged;
                            if (entry.Limits != null &&
                                (segment.Limits == null ||
                                 segment.LimitsTime <= ParseTimeOrMin(entry.LimitsTime)))
                            {
                                segment.Limits = entry.Limits;
                                segment.LimitsTime = ParseTimeOrMin(entry.LimitsTime);
                            }
                        }
                        else
                        {
                            segment = ReadSegment(file.FullName, 0, null);
                        }
                    }
                    catch
                    {
                        if (entry == null) continue;
                        // Keep serving the stale cache entry if the file is
                        // briefly unreadable.
                        result.FilesFromCache++;
                    }
                    if (segment != null)
                    {
                        result.FilesRead++;
                        result.BytesRead += segment.BytesRead;
                        entry = new CacheEntry
                        {
                            Provider = "codex",
                            Path = file.FullName,
                            Offset = segment.NewOffset,
                            Length = Math.Max(file.Length, segment.NewOffset),
                            MtimeUtc = mtimeUtc,
                            PreviousTotal = segment.PreviousTotal,
                            Events = segment.Events,
                            Limits = segment.Limits,
                            LimitsTime = segment.Limits != null
                                ? segment.LimitsTime.ToString("o",
                                    CultureInfo.InvariantCulture)
                                : null
                        };
                        dirty = true;
                    }
                }

                entriesOut.Add(entry);
                List<UsageEvent> kept = new List<UsageEvent>();
                foreach (UsageEvent e in entry.Events)
                {
                    DateTime local = DateTimeOffset.FromUnixTimeSeconds(e.Time)
                        .LocalDateTime;
                    if (local < monthStart)
                    {
                        // Last month's events are dropped so the cache
                        // stays bounded to the current month.
                        dirty = true;
                        continue;
                    }
                    kept.Add(e);
                    if (local < monthEnd)
                    {
                        result.MonthInput += e.Input;
                        result.MonthOutput += e.Output;
                    }
                    if (local >= midnight)
                    {
                        result.Input += e.Input;
                        result.Output += e.Output;
                        result.Events++;
                    }
                }
                if (kept.Count != entry.Events.Count) entry.Events = kept;
                if (entry.Limits != null && entry.LimitsTime != null)
                {
                    DateTimeOffset limitsTime = ParseTimeOrMin(entry.LimitsTime);
                    if (limitsTime > latestTime)
                    {
                        latest = entry.Limits;
                        latestTime = limitsTime;
                    }
                }
            }

            foreach (string cachedPath in cache.Keys)
            {
                if (cache[cachedPath].Provider == "codex" &&
                    !existingPaths.Contains(cachedPath))
                    dirty = true;
            }
            if (dirty)
            {
                try { UsageCache.Write(cacheFile, entriesOut); }
                catch { /* cache write failure only costs a rescan */ }
            }

            result.Source = "Log";
            if (!skipAccountQuota &&
                Environment.GetEnvironmentVariable("GPT_QUOTA_SKIP_ACCOUNT") != "1")
            {
                QuotaLimits accountQuota = CodexAccountQuota.Read();
                if (accountQuota != null)
                {
                    result.Source = "Account";
                    latest = accountQuota;
                    latestTime = now;
                }
            }
            result.Limits = latest;
            result.Observed = latestTime;
            result.HasData = latest != null;
            return result;
        }

        private static DateTimeOffset ParseTimeOrMin(string text)
        {
            DateTimeOffset parsed;
            if (text != null && DateTimeOffset.TryParse(text,
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out parsed))
                return parsed;
            return DateTimeOffset.MinValue;
        }
    }

    public static class CodexAccountQuota
    {
        // Live quota from the locally signed-in Codex account via its
        // app-server JSON-RPC over stdio; null on any failure so the
        // caller falls back to the log snapshot.
        public static QuotaLimits Read()
        {
            string exe = FindCodexExe();
            if (exe == null) return null;
            Process process = null;
            try
            {
                ProcessStartInfo start = new ProcessStartInfo(exe,
                    "app-server --listen stdio://");
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.RedirectStandardInput = true;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                process = Process.Start(start);
                process.StandardError.ReadToEndAsync();
                process.StandardInput.WriteLine(
                    "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":" +
                    "{\"name\":\"codex_quota\",\"version\":\"" + QuotaVersion.Current + "\"}}}");
                process.StandardInput.WriteLine("{\"method\":\"initialized\"}");
                process.StandardInput.WriteLine(
                    "{\"id\":2,\"method\":\"account/rateLimits/read\"}");
                process.StandardInput.Flush();
                Stopwatch elapsed = Stopwatch.StartNew();
                while (elapsed.ElapsedMilliseconds < 8000)
                {
                    int remaining = (int)Math.Max(1, 8000 - elapsed.ElapsedMilliseconds);
                    System.Threading.Tasks.Task<string> readTask =
                        process.StandardOutput.ReadLineAsync();
                    if (!readTask.Wait(remaining) || readTask.Result == null)
                        return null;
                    JsonValue reply;
                    if (!JsonValue.TryParse(readTask.Result, out reply) ||
                        reply == null || !reply.IsObject)
                        continue;
                    JsonValue id = reply.Get("id");
                    if (id == null || !id.IsNumber || id.Number != 2) continue;
                    JsonValue resultJson = reply.Get("result");
                    if (resultJson == null || !resultJson.IsObject) return null;
                    JsonValue limitsJson = null;
                    JsonValue byId = resultJson.Get("rateLimitsByLimitId");
                    if (byId != null && byId.IsObject) limitsJson = byId.Get("codex");
                    if (limitsJson == null || !limitsJson.IsObject)
                    {
                        JsonValue rateLimits = resultJson.Get("rateLimits");
                        if (rateLimits != null && rateLimits.IsObject)
                        {
                            JsonValue limitId = rateLimits.Get("limitId");
                            if (limitId == null || limitId.IsNull ||
                                (limitId.IsString && limitId.String == "codex"))
                                limitsJson = rateLimits;
                        }
                    }
                    if (limitsJson == null || !limitsJson.IsObject) return null;
                    QuotaLimits limits = new QuotaLimits();
                    limits.Primary = AccountWindow(limitsJson.Get("primary"));
                    limits.Secondary = AccountWindow(limitsJson.Get("secondary"));
                    if (limits.Primary == null && limits.Secondary == null)
                        return null;
                    return limits;
                }
                return null;
            }
            catch { return null; }
            finally
            {
                if (process != null)
                {
                    try { if (!process.HasExited) process.Kill(); }
                    catch { }
                    process.Dispose();
                }
            }
        }

        private static QuotaLimitWindow AccountWindow(JsonValue json)
        {
            if (json == null || !json.IsObject) return null;
            QuotaLimitWindow window = new QuotaLimitWindow();
            JsonValue used = json.Get("usedPercent");
            if (used != null && used.IsNumber) window.UsedPercent = used.Number;
            JsonValue minutes = json.Get("windowDurationMins");
            if (minutes != null && minutes.IsNumber) window.WindowMinutes = minutes.Number;
            JsonValue resets = json.Get("resetsAt");
            if (resets != null && resets.IsNumber)
                window.ResetsAt = (long)Math.Round(resets.Number,
                    MidpointRounding.AwayFromZero);
            return window;
        }

        internal static string FindCodexExe()
        {
            try
            {
                string pathEnv = Environment.GetEnvironmentVariable("PATH");
                if (!string.IsNullOrEmpty(pathEnv))
                {
                    foreach (string dir in pathEnv.Split(';'))
                    {
                        if (dir.Length == 0) continue;
                        string candidate = Path.Combine(dir.Trim(), "codex.exe");
                        if (File.Exists(candidate)) return candidate;
                    }
                }
                string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
                if (!string.IsNullOrEmpty(local))
                {
                    string alias = Path.Combine(local,
                        @"Microsoft\WindowsApps\codex.exe");
                    if (File.Exists(alias)) return alias;
                }
                string programFiles = Environment.GetFolderPath(
                    Environment.SpecialFolder.ProgramFiles);
                string windowsApps = Path.Combine(programFiles, "WindowsApps");
                if (Directory.Exists(windowsApps))
                {
                    foreach (string package in Directory.GetDirectories(
                        windowsApps, "OpenAI.Codex_*"))
                    {
                        string candidate = Path.Combine(package,
                            @"app\resources\codex.exe");
                        if (File.Exists(candidate)) return candidate;
                    }
                }
            }
            catch { }
            return null;
        }
    }

    // Pure updater pieces: version comparison, checksum manifest parsing,
    // download size formatting, and stage wording for the progress window.
    public static class UpdateLogic
    {
        public const string ReleaseApiUrl =
            "https://api.github.com/repos/Zzzzzzzzomom/gpt-quota/releases/latest";
        public const string SetupAssetName = "GPT-quota-Setup.exe";
        public const string ChecksumAssetName = "SHA256SUMS.txt";

        public static bool TryParseVersion(string text, out Version version)
        {
            version = null;
            if (string.IsNullOrEmpty(text)) return false;
            string trimmed = text.Trim().TrimStart('v', 'V');
            return Version.TryParse(trimmed, out version);
        }

        public static bool IsNewer(string current, string candidateTag)
        {
            Version currentVersion, candidateVersion;
            if (!TryParseVersion(current, out currentVersion)) return false;
            if (!TryParseVersion(candidateTag, out candidateVersion)) return false;
            return candidateVersion > currentVersion;
        }

        public static string ExpectedChecksum(string manifest, string assetName)
        {
            if (string.IsNullOrEmpty(manifest)) return null;
            Match match = Regex.Match(manifest,
                @"(?im)^([a-f0-9]{64})\s+\*?" + Regex.Escape(assetName) + @"\s*$");
            return match.Success ? match.Groups[1].Value.ToLowerInvariant() : null;
        }

        public static string FormatSize(long bytes)
        {
            if (bytes < 0) bytes = 0;
            if (bytes < 1024) return bytes.ToString(CultureInfo.InvariantCulture) + " B";
            if (bytes < 100 * 1024)
                return (bytes / 1024.0).ToString("0.0", CultureInfo.InvariantCulture) + " KB";
            return (bytes / 1048576.0).ToString("0.00", CultureInfo.InvariantCulture) + " MB";
        }

        public static string DownloadStageText(long downloaded, long total)
        {
            if (total > 0)
            {
                int percent = (int)Math.Min(100,
                    Math.Round(downloaded * 100.0 / total,
                        MidpointRounding.AwayFromZero));
                return string.Format(CultureInfo.InvariantCulture,
                    "正在下载更新… {0}%（{1} / {2}）",
                    percent, FormatSize(downloaded), FormatSize(total));
            }
            return "正在下载更新…（已下载 " + FormatSize(downloaded) + "）";
        }

        public static int DownloadPercent(long downloaded, long total)
        {
            if (total <= 0) return -1;
            return (int)Math.Min(100, Math.Max(0,
                Math.Round(downloaded * 100.0 / total, MidpointRounding.AwayFromZero)));
        }

        public const string VerifyStageText = "正在校验文件…";
        public const string InstallStageText = "正在安装…";
        public const string RestartStageText = "更新完成，正在重启…";

        // Human-readable failure wording; raw exception text is only a
        // fallback so the progress window never shows a stack trace.
        public static string FailureText(string stage, Exception error)
        {
            string detail = error != null ? error.Message : "";
            if (stage == "download")
                return "下载失败，可能是网络中断。\n" + detail;
            if (stage == "verify")
                return "下载校验失败，文件可能损坏，请重新检查更新。";
            if (stage == "install")
                return "安装失败，请从 GitHub Releases 重新下载安装包。\n" + detail;
            if (stage == "check")
                return "检查更新失败，可能是网络问题。\n" + detail;
            return "更新失败。\n" + detail;
        }
    }
}
