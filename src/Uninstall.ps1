$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
if ([Windows.Forms.MessageBox]::Show('请先右键关闭 Codex Quota 小窗。是否卸载？','Codex Quota','YesNo') -ne 'Yes') { return }
$target = Join-Path $env:LOCALAPPDATA 'GPT quota'
Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('Programs')) 'Codex Quota.lnk') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\GPTQuota' -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $target -Recurse -Force
