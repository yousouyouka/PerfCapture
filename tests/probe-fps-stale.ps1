# 实时 FPS 停摆旧值探针（2.2.32）：防止停摆时界面帧率/1%L 冻结在旧值。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-fps-stale.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$c, [string]$ok, [string]$bad) { if ($c) { Ok $ok } else { Bad $bad } }

Write-Host '== 实时 FPS 停摆旧值探针 ==' -ForegroundColor Cyan

$src = Get-Content (Join-Path $root 'src\app\35-Metrics.ps1') -Raw -Encoding UTF8

# ---------- 1. 源码契约 ----------
Assert ($src -match 'function Test-FpsStale') '有停摆判定函数'
Assert ($src -match 'if \(Test-FpsStale \$fps\)') '采样路径调用停摆判定'
# 关键守卫：停摆块里必须同步清 $out 的四个字段
$staleBlock = [regex]::Match($src, 'if \(Test-FpsStale \$fps\) \{[\s\S]{0,900}?\n    \}')
Assert $staleBlock.Success '能定位停摆保护块'
if ($staleBlock.Success) {
    $b = $staleBlock.Value
    foreach ($field in @('$out.fps = $null', '$out.fpsLow1 = $null', '$out.rlat = $null', '$out.pcl = $null')) {
        Assert ($b -match [regex]::Escape($field)) "停摆块清空 $field"
    }
}

# ---------- 2. 行为验证：复刻生产顺序，停摆后 $out 必须为 null ----------
function Test-FpsStale2($State, [int]$LimitSec = 8) {
    if (-not $State -or -not $State.lastOkAt) { return $false }
    return (((Get-Date) - $State.lastOkAt).TotalSeconds -gt $LimitSec)
}
$fps = @{
    value = 120.0; low1 = 100.0; dl = 5.0
    lastOkAt = (Get-Date).AddSeconds(-10)
    secWin = [System.Collections.Generic.List[double]]::new()
    ftWin = [System.Collections.Generic.List[double]]::new()
    dlWin = [System.Collections.Generic.List[double]]::new()
    target = 'Terraria'
}
$out = [ordered]@{ fps = $null; fpsLow1 = $null; rlat = $null; pcl = $null; fpsTarget = '' }
# 生产顺序：先把旧值填进 out
if ($null -ne $fps.value) { $out.fps = $fps.value }
if ($null -ne $fps.low1) { $out.fpsLow1 = [math]::Round([double]$fps.low1, 2) }
if ($null -ne $fps.dl) { $out.rlat = [math]::Round([double]$fps.dl, 2) }
# 生产修复：停摆同步清 out
if (Test-FpsStale2 $fps) {
    if ($null -ne $fps.value) {
        $fps.value = $null; $fps.low1 = $null; $fps.dl = $null
    }
    $out.fps = $null; $out.fpsLow1 = $null; $out.rlat = $null; $out.pcl = $null
    $out.fpsTarget = $fps.target
}
Assert ($null -eq $out.fps -and $null -eq $out.fpsLow1 -and $null -eq $out.rlat -and $null -eq $out.pcl) '停摆后推送的 fps/low1/rlat/pcl 全为 null（界面显示「—」而非冻结旧值）' "仍有旧值：fps=$($out.fps) low1=$($out.fpsLow1) rlat=$($out.rlat)"

Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
