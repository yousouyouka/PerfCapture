# 后台代理“零控制台窗口”探针（2.2.19）
# 验证 PerfCaptureAgent.exe 拉起的 PowerShell 进程 GetConsoleWindow() == 0，
# 即从进程创建起就没有控制台，而不是先弹窗再 Hide。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-agent-window.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

$helper = Join-Path $root 'PerfCaptureAgent.exe'
if (-not (Test-Path -LiteralPath $helper)) {
    Bad 'PerfCaptureAgent.exe 不存在，请先运行 build\build-agent-launcher.ps1'
} else {
    $work = Join-Path $env:TEMP ('PerfCap-agent-window-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $dataDir = Join-Path $work 'data'
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    $consoleFile = Join-Path $work 'console.txt'
    $wrapper = Join-Path $work 'wrapper.ps1'

    $wrapperText = @'
$ErrorActionPreference = 'Continue'
if (-not ('Probe.Console' -as [type])) {
    Add-Type -Namespace Probe -Name Console -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();'
}
$hwnd = [Probe.Console]::GetConsoleWindow()
[IO.File]::WriteAllText($env:PROBE_CONSOLE_FILE, ([string]([int64]$hwnd)), (New-Object Text.UTF8Encoding($false)))
$env:LOCALAPPDATA = $env:PROBE_DATA_DIR
& "{ROOT}\src\agent\net-agent.ps1" -Ticks 2 -IntervalMs 100 -FlushSec 1 -ClaimWaitSec 0
'@
    $wrapperText = $wrapperText.Replace('{ROOT}', $root)
    [IO.File]::WriteAllText($wrapper, $wrapperText, (New-Object Text.UTF8Encoding($false)))

    $env:PROBE_CONSOLE_FILE = $consoleFile
    $env:PROBE_DATA_DIR = $dataDir
    $p = Start-Process -FilePath $helper -ArgumentList @('-Script', ('"' + $wrapper + '"')) -PassThru -WindowStyle Hidden

    $hwnd = $null
    for ($i = 0; $i -lt 100; $i++) {
        if (Test-Path -LiteralPath $consoleFile) {
            try { $hwnd = (Get-Content -LiteralPath $consoleFile -Raw).Trim() } catch { }
            if ($null -ne $hwnd) { break }
        }
        Start-Sleep -Milliseconds 100
    }
    if ($hwnd -eq '0') { Ok 'PowerShell 子进程从启动起就没有控制台窗口（GetConsoleWindow=0）' }
    else { Bad ('PowerShell 子进程仍有控制台窗口: hwnd=' + $hwnd) }

    $exited = $p.WaitForExit(30000)
    if (-not $exited) { try { Stop-Process -Id $p.Id -Force } catch { } }
    if ($exited -and $p.ExitCode -eq 0) { Ok 'helper 正常等待子进程并转发退出码' }
    else { Bad ('helper 退出异常: exited=' + $exited + ' code=' + $p.ExitCode) }

    Remove-Item Env:PROBE_CONSOLE_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:PROBE_DATA_DIR -ErrorAction SilentlyContinue
    try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-agent-window.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-agent-window.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
