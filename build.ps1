param([switch]$Test)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$out = Join-Path $root 'dist'
$payload = Join-Path $out 'payload'
New-Item -ItemType Directory -Force $payload | Out-Null
# .NET Framework csc.exe (C# 5) ships with Windows 10/11; the sources
# are kept C# 5 compatible so this build needs no SDK or downloads.
$csc = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
$framework = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319'

if ($Test) {
    & $csc /nologo /target:exe "/out:$(Join-Path $out 'QuotaTests.exe')" `
        (Join-Path $root 'src\QuotaCore.cs') (Join-Path $root 'tests\QuotaTests.cs')
    if ($LASTEXITCODE) { throw 'Test compilation failed' }
    & (Join-Path $out 'QuotaTests.exe')
    exit $LASTEXITCODE
}

& $csc /nologo /target:winexe "/win32icon:$(Join-Path $root 'src\GPT-quota.ico')" `
    /reference:System.dll /reference:System.Core.dll `
    /reference:System.Drawing.dll /reference:System.Windows.Forms.dll `
    "/out:$(Join-Path $payload 'GPT quota.exe')" `
    (Join-Path $root 'src\QuotaCore.cs') (Join-Path $root 'src\Widget.cs')
if ($LASTEXITCODE) { throw 'Widget compilation failed' }
Copy-Item (Join-Path $root 'src\version.txt') $payload -Force
Compress-Archive "$payload/*" "$out/payload.zip" -Force
& $csc /nologo /target:winexe "/win32icon:$(Join-Path $root 'src\GPT-quota.ico')" `
    /reference:System.dll /reference:System.Core.dll `
    /reference:System.Windows.Forms.dll `
    "/reference:$(Join-Path $framework 'System.IO.Compression.dll')" `
    "/reference:$(Join-Path $framework 'System.IO.Compression.FileSystem.dll')" `
    "/reference:$(Join-Path $framework 'Microsoft.CSharp.dll')" `
    "/resource:$(Join-Path $out 'payload.zip'),payload.zip" `
    "/out:$(Join-Path $out 'GPT-quota-Setup.exe')" (Join-Path $root 'src\Setup.cs')
if ($LASTEXITCODE) { throw 'Setup compilation failed' }
Compress-Archive "$payload/*" "$out/GPT-quota-portable.zip" -Force
$hashes = foreach ($file in 'GPT-quota-Setup.exe','GPT-quota-portable.zip') { '{0}  {1}' -f (Get-FileHash "$out/$file" -Algorithm SHA256).Hash.ToLower(), $file }
$hashes | Set-Content "$out/SHA256SUMS.txt" -Encoding ascii
