$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$out = Join-Path $root 'dist'
$payload = Join-Path $out 'payload'
New-Item -ItemType Directory -Force $payload | Out-Null
$csc = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
& $csc /nologo /target:winexe "/win32icon:$(Join-Path $root 'src\GPT-quota.ico')" /reference:System.Windows.Forms.dll "/out:$(Join-Path $payload 'GPT quota.exe')" (Join-Path $root 'src\Launcher.cs')
if ($LASTEXITCODE) { throw 'Launcher compilation failed' }
foreach ($file in 'Widget.ps1','QuotaCore.ps1','Update.ps1','Uninstall.ps1','version.txt') { Copy-Item "$root/src/$file" $payload -Force }
foreach ($script in Get-ChildItem "$root/src" -Filter '*.ps1') {
    # Windows PowerShell requires a BOM for Chinese source text.
    $text = [IO.File]::ReadAllText($script.FullName)
    [IO.File]::WriteAllText($script.FullName, $text, [Text.UTF8Encoding]::new($true))
}
foreach ($file in 'Widget.ps1','QuotaCore.ps1','Update.ps1','Uninstall.ps1') { Copy-Item "$root/src/$file" $payload -Force }
Compress-Archive "$payload/*" "$out/payload.zip" -Force
& $csc /nologo /target:winexe "/win32icon:$(Join-Path $root 'src\GPT-quota.ico')" /reference:System.Windows.Forms.dll "/resource:$(Join-Path $out 'payload.zip'),payload.zip" "/resource:$(Join-Path $root 'src\Install.ps1'),Install.ps1" "/out:$(Join-Path $out 'GPT-quota-Setup.exe')" (Join-Path $root 'src\Setup.cs')
if ($LASTEXITCODE) { throw 'Setup compilation failed' }
Compress-Archive "$payload/*" "$out/GPT-quota-portable.zip" -Force
$hashes = foreach ($file in 'GPT-quota-Setup.exe','GPT-quota-portable.zip') { '{0}  {1}' -f (Get-FileHash "$out/$file" -Algorithm SHA256).Hash.ToLower(), $file }
$hashes | Set-Content "$out/SHA256SUMS.txt" -Encoding ascii


