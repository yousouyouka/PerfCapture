# 网卡速率物理上限探针（2.2.31）：防止计数器跳变产生 793 MB/s 级荒谬速率。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-rate-cap.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$c, [string]$ok, [string]$bad) { if ($c) { Ok $ok } else { Bad $bad } }

Write-Host '== 网卡速率物理上限探针 ==' -ForegroundColor Cyan

$src = Get-Content (Join-Path $root 'src\app\36-NetMetrics.ps1') -Raw -Encoding UTF8

# ---------- 1. 静态契约 ----------
Assert ($src -match 'function Get-NetLinkCapBps') '有链路速度解析函数'
Assert ($src -match 'Get-NetLinkCapBps \$linkSpeed\) \* 1\.5') '上限按链路速度 1.5 倍'
Assert ($src -match '\$recvBps -gt \$cap -or \$sentBps -gt \$cap') '收发双向都做上限校验'
Assert ($src -match '网卡速率超链路上限已丢弃') '超限时写日志留证'

# ---------- 2. 解析函数行为（从源码抽出函数体执行） ----------
$m = [regex]::Match($src, '(function Get-NetLinkCapBps[\s\S]*?\n\})')
Assert $m.Success '能抽出解析函数'
if ($m.Success) {
    Invoke-Expression $m.Groups[1].Value
    $c1 = Get-NetLinkCapBps '573.5 Mbps'
    Assert ([math]::Abs($c1 - 573.5e6/8) -lt 1) "573.5 Mbps → $([math]::Round($c1,0)) B/s（约 71.7 MB/s）"
    $c2 = Get-NetLinkCapBps '1.0 Gbps'
    Assert ([math]::Abs($c2 - 125e6) -lt 1) "1.0 Gbps → $([math]::Round($c2,0)) B/s"
    $c3 = Get-NetLinkCapBps '100 Mbps'
    Assert ([math]::Abs($c3 - 12.5e6) -lt 1) "100 Mbps → $([math]::Round($c3,0)) B/s"
    $c4 = Get-NetLinkCapBps ''
    Assert ($c4 -eq 0) '空字符串 → 0（跳过校验，不误杀）'
    $c5 = Get-NetLinkCapBps '未知'
    Assert ($c5 -eq 0) '无法解析 → 0（跳过校验）'

    # 3. 关键场景：793.7 MB/s 在 573.5 Mbps 链路上必须被拦截
    $bad = 793.7 * 1MB
    $cap = $c1 * 1.5
    Assert ($bad -gt $cap) "793.7 MB/s ($([math]::Round($bad,0))) 超过 573.5Mbps 链路 1.5 倍上限 ($([math]::Round($cap,0)))，会被拦截"
    $ok = 16.9 * 1MB
    Assert ($ok -lt $cap) "真实 16.9 MB/s (135 Mbps) 低于上限，不会被误杀"
}

Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
