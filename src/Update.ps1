param([switch]$Interactive)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$mutex = [Threading.Mutex]::new($false, 'Local\GPTQuotaUpdater')
if (!$mutex.WaitOne(0)) { $mutex.Dispose(); return }
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'GPT-quota'; Accept = 'application/vnd.github+json' }
    $release = Invoke-RestMethod 'https://api.github.com/repos/Zzzzzzzzomom/gpt-quota/releases/latest' -Headers $headers -TimeoutSec 30
    $current = [version](Get-Content (Join-Path $PSScriptRoot 'version.txt') -Raw).Trim()
    $next = [version]$release.tag_name.TrimStart('v')
    if ($next -le $current) {
        if ($Interactive) { [void][Windows.Forms.MessageBox]::Show('已经是最新版本。', 'Quota') }
        return
    }
    $asset = @($release.assets | Where-Object name -eq 'GPT-quota-Setup.exe')[0]
    $checksum = @($release.assets | Where-Object name -eq 'SHA256SUMS.txt')[0]
    if (!$asset -or !$checksum) { throw '此版本缺少完整的安装文件。' }
    if ([Windows.Forms.MessageBox]::Show("发现新版本 $next，是否下载安装？", 'Quota', 'YesNo', 'Information') -ne 'Yes') { return }
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('GPT-quota-update-' + [guid]::NewGuid())
    New-Item -ItemType Directory $temp | Out-Null
    try {
        $installer = Join-Path $temp 'GPT-quota-Setup.exe'
        Invoke-WebRequest $asset.browser_download_url -Headers $headers -UseBasicParsing -OutFile $installer -TimeoutSec 120
        $checksumFile = Join-Path $temp 'SHA256SUMS.txt'
        Invoke-WebRequest $checksum.browser_download_url -Headers $headers -UseBasicParsing -OutFile $checksumFile -TimeoutSec 30
        $manifest = [IO.File]::ReadAllText($checksumFile, [Text.Encoding]::UTF8)
        $match = [regex]::Match($manifest, '(?im)^([a-f0-9]{64})\s+\*?GPT-quota-Setup\.exe\s*$')
        if (!$match.Success -or (Get-FileHash $installer -Algorithm SHA256).Hash -ne $match.Groups[1].Value) { throw '下载校验失败，请重新检查更新。' }
        $setup = Start-Process $installer -ArgumentList '--silent' -PassThru
        Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class QuotaClose {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
}
"@
        $handle = [QuotaClose]::FindWindow($null, 'Quota')
        if ($handle -eq [IntPtr]::Zero) { $handle = [QuotaClose]::FindWindow($null, 'Codex Quota') }
        if ($handle -ne [IntPtr]::Zero) { [void][QuotaClose]::PostMessage($handle, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) }
        $setup.WaitForExit()
        if ($setup.ExitCode -ne 0) { throw '安装失败，请从 GitHub Releases 重新下载安装包。' }
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
} catch {
    if ($Interactive) { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Quota 更新') }
} finally { $mutex.ReleaseMutex(); $mutex.Dispose() }

