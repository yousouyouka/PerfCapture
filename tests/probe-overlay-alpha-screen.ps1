# 浮窗逐像素 Alpha · 真实屏幕合成探针（2.2.28 修正版）
# 之前的位图探针只验了"位图内容"，漏掉了"实际屏幕合成"——这正是验收失败的原因。
# 本探针走生产路径 Show-Overlay，从屏幕截图读回文字亮度，断言文字不随背景透明度变化。
# 用法：powershell -NoProfile -STA -ExecutionPolicy Bypass -File tests\probe-overlay-alpha-screen.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 浮窗逐像素 Alpha 真实屏幕合成探针 ==' -ForegroundColor Cyan

$script:Root = $root
$script:UiMessages = New-Object System.Collections.ArrayList
function Write-AppLog([string]$text, [string]$lvl = 'INFO') { }
function Send-ToUi([hashtable]$p) { [void]$script:UiMessages.Add($p) }
function Save-Config { }
function Get-NetUiRates { return @{ recv = 0; sent = 0 } }
function Set-MetricsConsumer { param($Name, $On) }
$script:Cfg = @{ overlay = @{ opacity = 0; fontColor = 'white'; fontSize = 'normal'; items = @('fps'); layout = 'stacked'; anchor = 'custom'; x = 60; y = 60 } }
$script:MetricsSamples = $null

. (Join-Path $root 'src\app\55-Overlay.ps1')
Initialize-OverlayNative
if (-not ('PerfOverlayNative' -as [type])) { Bad 'C# helper 编译失败'; Write-Host "失败 1 项"; exit 1 }

# 喂一个假样本，让数值行有文字（不是 N/A 也行，N/A 也是白字）
$script:MetricsSamples = @([pscustomobject]@{ fps = 60.0; fpsLow1State = '' })

Show-Overlay
$f = $script:OverlayForm
Start-Sleep -Milliseconds 400
[System.Windows.Forms.Application]::DoEvents()

Assert $script:OverlayLayered '生产路径已走分层窗口（不是旧整窗 Opacity 回退）' "分层未启用：Layered=$($script:OverlayLayered)"
Assert ($f.Opacity -eq 1.0) '整窗 Opacity=1.0（不会二次拖淡文字）' "整窗 Opacity=$($f.Opacity)，文字会被拖淡"

# 从屏幕读回：找文字区域最亮像素（字色 235,238,245 附近）
function Read-ScreenTextBrightest {
  # 屏幕非活动/锁屏时 CopyFromScreen 会拿到暗帧（实测 66~88 vs 正常 752~761），
  # 且亮帧可能延迟数秒才恢复。这是捕获环境波动，不是产品回归——等到亮帧或超时。
  for ($try = 0; $try -lt 15; $try++) {
    $b = New-Object System.Drawing.Bitmap($f.Width, $f.Height)
    $g = [System.Drawing.Graphics]::FromImage($b)
    $g.CopyFromScreen($f.Location, [System.Drawing.Point]::Empty, $f.Size)
    $max = 0
    for ($y = 0; $y -lt $f.Height; $y++) {
      for ($x = 0; $x -lt $f.Width; $x++) {
        $p = $b.GetPixel($x, $y)
        $sum = [int]$p.R + [int]$p.G + [int]$p.B
        if ($sum -gt $max) { $max = $sum }
      }
    }
    $g.Dispose(); $b.Dispose()
    if ($max -ge 400) { return $max }
    Start-Sleep -Milliseconds 500
    [System.Windows.Forms.Application]::DoEvents()
  }
  Write-Host ('  ⚠ 屏幕捕获持续为暗帧（最亮 ' + $max + '）：会话处于锁屏/非活动状态，请在有活动桌面的环境重跑此探针')
  return $max
}

$bright = @()
foreach ($op in @(0, 30, 60, 100)) {
  # 走生产配置路径改透明度（opacity-only → 只重绘不重建）
  Apply-OverlayConfig ([pscustomobject]@{ opacity = $op })
  [System.Windows.Forms.Application]::DoEvents()
  Start-Sleep -Milliseconds 350
  $v = Read-ScreenTextBrightest
  $bright += $v
  Write-Host ("  opacity={0,3} → 屏幕文字最亮度和={1}" -f $op, $v)
}

# 关键断言：四档透明度的文字亮度应基本一致（容差 30）
$min = ($bright | Measure-Object -Minimum).Minimum
$max = ($bright | Measure-Object -Maximum).Maximum
Assert (($max - $min) -le 30) "文字亮度不随背景透明度变化（极差 $($max-$min) ≤ 30）" "文字亮度随透明度变化：极差 $($max-$min)（$bright）"
Assert ($min -ge 600) "文字保持明亮（最暗档 $min ≥ 600，接近字色 235*3=705）" "文字偏暗：最暗档 $min"

Hide-Overlay
Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
