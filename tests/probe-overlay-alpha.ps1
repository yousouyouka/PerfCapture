# 浮窗逐像素 Alpha 探针（2.2.28）：背景/文字透明度解耦的契约守卫。
# 静态层（本探针）：检查 C# helper、渲染函数、回退路径、交互保持的源码契约——任何环境可跑。
# 像素层（probe-overlay-alpha-pixels.ps1）：真机建窗体读回位图，需桌面环境。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-overlay-alpha.ps1

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 浮窗逐像素 Alpha 探针 ==' -ForegroundColor Cyan

$src = Get-Content (Join-Path $root 'src\app\55-Overlay.ps1') -Raw -Encoding UTF8

# ---------- 1. C# helper：分层窗口 API 齐全 ----------
foreach ($need in @('UpdateLayeredWindow', 'GetDC', 'ReleaseDC', 'CreateCompatibleDC',
                    'DeleteDC', 'SelectObject', 'DeleteObject', 'GetWindowLong', 'SetWindowLong',
                    'WS_EX_LAYERED', 'AC_SRC_ALPHA', 'ULW_ALPHA', 'EnableLayered', 'DisableLayered', 'CommitBitmap')) {
    Assert ($src.Contains($need)) "C# helper 含 $need" "C# helper 缺 $need"
}

# ---------- 2. 逐像素渲染：背景 alpha 来自配置、文字 alpha 恒 255 ----------
Assert ($src -match 'Format32bppArgb') '位图用 32bpp ARGB（支持逐像素 alpha）' '位图格式不是 ARGB，无法逐像素 alpha'
Assert ($src -match 'FromArgb\(\$a, 26, 28, 34\)') '背景色按 opacity 计算 alpha' '背景未使用动态 alpha'
Assert ($src -match 'FromArgb\(0, 0, 0, 0\)') '文字画笔 alpha=0 占位（实际用 style.color 不透明）' '未见透明画笔处理'
Assert ($src -match 'SolidBrush\(\$style\.color\)') '文字用 style.color（约 235,238,245，alpha 255）' '文字颜色来源不对'
Assert ($src -match 'bgAlpha = if \(\$op -le 0\) \{ 0 \} else') 'opacity=0 → 背景 alpha=0，>0 → 成比例' 'opacity 映射缺失'

# ---------- 3. 命中底：低 alpha 保留可拖动 ----------
Assert ($src -match 'if \(\$a -lt 1\) \{ \$a = 1 \}') '背景 alpha 下限 1，保证分层窗口鼠标可命中' '缺命中底，低透明度时可能拖不动'

# ---------- 4. 旧路径回退完整 ----------
Assert ($src -match 'function Disable-OverlayLayered') '有分层窗口关闭/回退函数' '缺回退函数'
Assert ($src -match 'TransparencyKey = \$style.key') '回退路径保留 TransparencyKey 抠色' '回退路径丢失抠色'
Assert ($src -match '\$f\.Opacity = \[double\]\$op / 100\.0') '回退路径保留整窗 Opacity' '回退路径丢失整窗透明度'
Assert ($src -match 'if \(Enable-OverlayLayered\)') 'Set-OverlayVisuals 优先分层、失败回落' '未见优先分层逻辑'
# 2.2.28 验收失败根因守卫：LWA 标志残留 → UpdateLayeredWindow 返回 87 → 静默回退整窗 Opacity
Assert ($src -match 'SetLayeredWindowAttributes') '启用分层前清除 LWA_ALPHA/LWA_COLORKEY 标志' '缺 LWA 清理，UpdateLayeredWindow 会返回 ERROR_INVALID_PARAMETER(87)'
Assert ($src -match 'ex & ~WS_EX_LAYERED') '先撤再加重置分层状态（否则 LWA 标志清不掉）' '未重置 WS_EX_LAYERED，LWA 标志会残留'
Assert ($src -match 'if \(\$f\.Opacity -ne 1\.0\) \{ \$f\.Opacity = 1\.0 \}') '启用分层前整窗 Opacity 归 1' '未重置整窗 Opacity'
Assert ($src -match 'if \(-not \$f\.IsHandleCreated\) \{ \$f\.CreateHandle\(\) \}') 'handle 未创建时主动创建（Build 阶段就能进分层）' '未主动建 handle，首次会静默回退'
Assert ($src -match 'Set-OverlayVisuals\s*\n\s*\$script:OverlayVisible = \$true') 'Show 后强制刷新视觉（保证分层真正启用）' 'Show 后未强制刷新'

# ---------- 5. 交互不变：拖动/双击/锁定仍在（混合方案：保留 Label 与事件） ----------
foreach ($need in @('add_MouseDown', 'add_MouseMove', 'add_MouseUp', 'add_DoubleClick',
                    '$script:OverlayDragging', '$script:OverlayLocked', 'Toggle-OverlayCollapsed')) {
    Assert ($src.Contains($need)) "交互保持：$need" "交互被破坏：$need"
}
Assert ($src -match 'Set-OverlayLabelInk \$true') '分层模式下 Label 文字设为透明，避免重影' 'Label 未设透明，会画两套文字'
Assert ($src -match 'Set-OverlayLabelInk \$false') '回退时恢复 Label 字色' '回退时未恢复字色'

# ---------- 6. 刷新链路：布局/读数后重绘提交 ----------
$layoutCount = ([regex]::Matches($src, 'if \(\$script:OverlayLayered\) \{ \[void\]\(Update-OverlayLayered\) \}')).Count
Assert ($layoutCount -ge 2) "Apply-OverlayLayout 两条分支都触发重绘（找到 $layoutCount 处）" "重绘提交只有 $layoutCount 处，布局变化后可能不刷新"
Assert ($src -match '\$script:OverlayLayered = \$false\s*\n\s*Build-OverlayForm') '重建时重置分层标志' '重建时未重置分层标志'

# ---------- 7. C# 5 语法约束（项目硬规则） ----------
Assert ($src -notmatch 'string\.Format\(\$|\$"') 'C# helper 未用 C# 6+ 插值语法' '出现非 C#5 语法'

Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
