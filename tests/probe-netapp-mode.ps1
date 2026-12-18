# 应用用量代理模式标志探针（2.2.29）：防止 dot-source 顶层覆盖模式标志。
# 历史 bug：代理先设 true → dot-source 38-NetAppUsage.ps1 → 被顶层 $false 覆盖 → tick 提前返回 → 永不采集。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-netapp-mode.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 应用用量代理模式标志探针 ==' -ForegroundColor Cyan

$mod = Join-Path $root 'src\app\38-NetAppUsage.ps1'
$src = Get-Content $mod -Raw -Encoding UTF8

# ---------- 1. 顶层只填空不覆盖（源码契约） ----------
Assert ($src -match 'if \(\$null -eq \$script:NetAppAgentMode\) \{ \$script:NetAppAgentMode = \$false \}') '模块顶层只在未初始化时填空' '模块顶层仍在无条件覆盖 NetAppAgentMode'
Assert ($src -notmatch '\$script:NetAppAgentMode = \$false\r?\n(?!\}|\s*\})') '模块顶层无裸赋值（会覆盖代理设置）' '模块顶层存在裸赋值'

# ---------- 2. 运行时组合场景：代理先设 true，dot-source 后仍 true ----------
$script:DataDir = Join-Path $env:LOCALAPPDATA 'PerfCapture'
$script:NetAppAgentMode = $true
. $mod
Assert ($script:NetAppAgentMode -eq $true) '代理场景：先 true → dot-source 后仍 true（历史 bug 点）' "代理标志被覆盖为 $($script:NetAppAgentMode)"

# 模拟代理 tick 门槛（无 page 消费者）：true 时不应提前返回
$script:NetConsumers = @{}
$agentMode = [bool]$script:NetAppAgentMode
$pageOpen = $script:NetConsumers.ContainsKey('page')
Assert (-not (-not $pageOpen -and -not $agentMode)) '代理 tick 不会命中「无 page 消费者」提前返回' '代理 tick 仍会提前返回，ETW 永不启动'

# ---------- 3. 宿主场景：入口显式 false，dot-source 后仍 false ----------
$entry = Get-Content (Join-Path $root 'src\PerfCapture.ps1') -Raw -Encoding UTF8
Assert ($entry -match '\$script:NetAppAgentMode = \$false') '宿主入口显式声明非代理模式' '宿主入口缺显式 false'

$script:NetAppAgentMode = $false
. $mod
Assert ($script:NetAppAgentMode -eq $false) '宿主场景：先 false → dot-source 后仍 false' "宿主标志被改为 $($script:NetAppAgentMode)"

# ---------- 4. 全新 runspace：未初始化时填空为 false ----------
Remove-Variable -Name NetAppAgentMode -Scope Script -ErrorAction SilentlyContinue
. $mod
Assert ($script:NetAppAgentMode -eq $false) '未初始化时默认 false（保持宿主默认态）' "默认值为 $($script:NetAppAgentMode)"

# ---------- 5. 数据新鲜度字段 ----------
Assert ($src -match 'lastSave') '消息带 lastSave 新鲜度字段' '缺 lastSave，界面无法识别停更'
$netJs = Get-Content (Join-Path $root 'ui\js\network.js') -Raw -Encoding UTF8
Assert ($netJs -match "net\.appStale") '界面有数据陈旧提示' '界面未提示陈旧'
$i18n = Get-Content (Join-Path $root 'ui\js\i18n.js') -Raw -Encoding UTF8
$staleCount = ([regex]::Matches($i18n, "'net\.appStale':")).Count
Assert ($staleCount -eq 3) "三语文案齐全（$staleCount 条）" "文案只有 $staleCount 条"

Write-Host ''
if ($fail -eq 0) { Write-Host '结果：全部通过' -ForegroundColor Green }
else { Write-Host "失败 $fail 项" -ForegroundColor Red }
exit $fail
