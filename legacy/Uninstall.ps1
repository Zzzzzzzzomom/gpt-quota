$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
if ([Windows.Forms.MessageBox]::Show('请先右键关闭 Quota 小窗。是否卸载？','Quota','YesNo') -ne 'Yes') { return }
$target = Join-Path $env:LOCALAPPDATA 'GPT quota'
foreach ($shortcutName in 'Quota.lnk', 'Codex Quota.lnk', 'GPT quota.lnk') {
    Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('Programs')) $shortcutName) -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\GPTQuota' -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $target -Recurse -Force
