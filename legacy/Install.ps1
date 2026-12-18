param([switch]$Silent)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
try {
    Start-Sleep -Seconds 3
    $target = Join-Path $env:LOCALAPPDATA 'GPT quota'
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Expand-Archive -LiteralPath (Join-Path $PSScriptRoot 'payload.zip') -DestinationPath $target -Force
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Programs')) 'Quota.lnk'))
    $shortcut.TargetPath = Join-Path $target 'GPT quota.exe'
    $shortcut.WorkingDirectory = $target
    $shortcut.Save()
    # Clean up pre-rename shortcuts that point at this same install.
    foreach ($oldName in 'Codex Quota.lnk', 'GPT quota.lnk') {
        $oldShortcut = Join-Path ([Environment]::GetFolderPath('Programs')) $oldName
        if (Test-Path -LiteralPath $oldShortcut) {
            $legacy = $shell.CreateShortcut($oldShortcut)
            if ($legacy.TargetPath -eq $shortcut.TargetPath) {
                Remove-Item -LiteralPath $oldShortcut -Force
            }
        }
    }
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\GPTQuota'
    New-Item $key -Force | Out-Null
    $values = @{
        DisplayName = 'Quota'
        DisplayVersion = (Get-Content (Join-Path $target 'version.txt') -Raw).Trim()
        Publisher = 'Zzzzzzzzomom'
        InstallLocation = $target
        UninstallString = 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $target 'Uninstall.ps1') + '"'
        URLInfoAbout = 'https://github.com/Zzzzzzzzomom/gpt-quota'
    }
    foreach ($name in $values.Keys) { New-ItemProperty $key -Name $name -Value $values[$name] -Force | Out-Null }
    if (!$Silent) { [void][Windows.Forms.MessageBox]::Show('安装完成，可从开始菜单打开 Quota。','Quota') }
    Start-Process -FilePath (Join-Path $target 'GPT quota.exe')
} catch {
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Quota 安装失败')
    exit 1
}
