# Builds Optimiser.exe (the launcher) from launcher\*.cs with the C# compiler that ships with Windows
# (.NET Framework 4.x) - no SDK or Visual Studio needed.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File launcher\build.ps1 [-Out <path to exe>]
param([string]$Out = '')
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Out) { $Out = Join-Path (Split-Path -Parent $here) 'Optimiser.exe' }
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $csc)) { throw 'csc.exe (.NET Framework 4.x) was not found.' }
$src = @('OnyxLauncher.cs', 'SplashForm.cs', 'AssemblyInfo.cs') | ForEach-Object { Join-Path $here $_ }
& $csc /nologo /target:winexe /optimize+ /platform:anycpu "/out:$Out" `
    "/win32manifest:$(Join-Path $here 'app.manifest')" "/win32icon:$(Join-Path (Split-Path -Parent $here) 'logo.ico')" `
    /reference:System.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll $src
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }
"Built $Out ($((Get-Item -LiteralPath $Out).Length) bytes)"
