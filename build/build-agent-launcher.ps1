# Build the no-console agent launcher for source-tree runs.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File build\build-agent-launcher.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $csc)) { throw 'csc.exe not found (.NET Framework 4.x required)' }
$src = Join-Path $root 'build\agent-launcher.cs'
$out = Join-Path $root 'PerfCaptureAgent.exe'
& $csc /nologo /target:winexe /platform:anycpu "/out:$out" $src
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $out)) { throw 'PerfCaptureAgent.exe build failed' }
Write-Output ('built: ' + $out)
