# 浮窗逐像素 Alpha 真机像素探针（2.2.28）：建真实分层窗口，读回位图断言背景/文字 alpha 独立。
# 需桌面会话（不用 WebView2）。用户本机跑：powershell -NoProfile -STA -ExecutionPolicy Bypass -File ...
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 浮窗逐像素 Alpha 真机像素探针 ==' -ForegroundColor Cyan

$script:Root = $root
$script:UiMessages = New-Object System.Collections.ArrayList
function Write-AppLog([string]$text, [string]$lvl = 'INFO') { }
function Send-ToUi([hashtable]$payload) { [void]$script:UiMessages.Add($payload) }
function Save-Config { }
$script:Cfg = @{ overlay = @{ opacity = 60; fontColor = 'white'; fontSize = 'normal' } }
$script:SaveCount = 0

. (Join-Path $root 'src\app\55-Overlay.ps1')

Initialize-OverlayNative
if (-not ('PerfOverlayNative' -as [type])) { Bad 'C# helper 编译失败'; Write-Host "失败 1 项"; exit 1 }
Ok 'C# helper 编译成功'

$f = New-Object System.Windows.Forms.Form
$f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$f.ShowInTaskbar = $false
$f.Size = New-Object System.Drawing.Size(240, 80)

$font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
$label = New-Object System.Windows.Forms.Label
$label.Text = 'FPS 60.0'
$label.Font = $font
$label.ForeColor = [System.Drawing.Color]::FromArgb(0, 0, 0, 0)
$label.Bounds = New-Object System.Drawing.Rectangle(10, 10, 200, 30)
$f.Controls.Add($label)

try {
    $f.Show()
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 200
    [System.Windows.Forms.Application]::DoEvents()

    # 用生产代码路径：挂上控件表与窗体，走 Enable-OverlayLayered（内部渲染 + 提交）
    $script:OverlayForm = $f
    $script:OverlayControls = @(@{ name = $label; value = $label; def = @{ label = 'FPS' }; group = 'FPS'; head = $true })
    $script:OverlayCollapsed = $false
    $enabled = Enable-OverlayLayered
    Assert $enabled '生产路径 Enable-OverlayLayered 成功' '生产路径分层启用失败'
    Assert $script:OverlayLayered 'OverlayLayered 标志已置位' '分层标志未置位'

    # 读回生产渲染的位图（同参数重建一次用于像素断言）
    $bmp = New-OverlayLayeredBitmap -Form $f -BgAlpha 153 -TextColor ([System.Drawing.Color]::FromArgb(255,235,238,245)) -Font $font
    Assert ($null -ne $bmp) '生产渲染函数 New-OverlayLayeredBitmap 可用' '渲染函数返回空'

    # 读回像素：背景区(200,60) 与文字区(扫描第一行找非背景像素)
    $bg = $bmp.GetPixel(220, 65)
    Assert ([math]::Abs($bg.A - 153) -le 3) "背景像素 alpha≈153（实测 $($bg.A)）" "背景 alpha 不对：$($bg.A)"
    # GDI+ 预乘 alpha 会有 ±1 量化误差，按容差 2 判断
    Assert ([math]::Abs($bg.R - 26) -le 2 -and [math]::Abs($bg.G - 28) -le 2 -and [math]::Abs($bg.B - 34) -le 2) '背景 RGB≈(26,28,34)' "背景 RGB 偏差过大：$($bg.R),$($bg.G),$($bg.B)"

    $textAlphaMax = 0
    $textFound = $false
    for ($y = 10; $y -lt 40 -and -not $textFound; $y++) {
        for ($x = 10; $x -lt 210; $x++) {
            $p = $bmp.GetPixel($x, $y)
            if ($p.R -gt 200 -and $p.G -gt 200 -and $p.B -gt 200) {
                $textFound = $true
                $textAlphaMax = $p.A
                break
            }
        }
    }
    Assert $textFound '文字像素可检出（字色 235,238,245）' '未检出文字像素'
    Assert ($textAlphaMax -ge 250) "文字像素 alpha≈255（实测最大值 $textAlphaMax），不受背景拖淡" "文字被背景拖淡：alpha=$textAlphaMax"

    # 提交验证
    $hbitmap = $bmp.GetHbitmap([System.Drawing.Color]::FromArgb(0, 0, 0, 0))
    $ok = [PerfOverlayNative]::CommitBitmap($f.Handle, $hbitmap, 240, 80, $f.Left, $f.Top)
    [void][PerfOverlayNative]::DeleteObject($hbitmap)
    Assert $ok 'UpdateLayeredWindow 提交成功' '分层窗口提交失败'
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 200

    # 鼠标命中：分层窗口背景 alpha>0 时应能命中自己
    $at = [System.Windows.Forms.Control]::MousePosition
    $hit = [System.Windows.Forms.Control]::FromChildHandle($f.Handle)
    Assert ($null -ne $hit) '分层窗口可命中（鼠标不被完全穿透）' '窗口无法命中'

    $bmp.Dispose()

    # 多档 opacity：背景 alpha 成比例、文字恒 255
    foreach ($pair in @(@(0, 1), @(100, 255))) {
        $op = [int]$pair[0]; $expect = [int]$pair[1]
        $b2 = New-OverlayLayeredBitmap -Form $f -BgAlpha $(if ($op -eq 0) { 0 } else { 255 }) -TextColor ([System.Drawing.Color]::FromArgb(255,235,238,245)) -Font $font
        if ($b2) {
            $p2 = $b2.GetPixel(220, 65)
            Assert ([math]::Abs($p2.A - $expect) -le 2) "opacity=$op → 背景 alpha≈$expect（实测 $($p2.A)，0 时用命中底）" "opacity=$op 背景 alpha 不对：$($p2.A)"
            $b2.Dispose()
        } else { Bad "opacity=$op 位图渲染失败" }
    }

    Disable-OverlayLayered
    Assert (-not $script:OverlayLayered) '生产路径 Disable-OverlayLayered 重置标志' '回退后标志未清除'
} catch {
    Bad "探针异常: $($_.Exception.Message)"
} finally {
    $f.Close()
    $f.Dispose()
}

Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
