# 应用用量聚合与存储探针（2.2.25 · 批次 2/3，无需管理员）
# 覆盖：区间汇总 / Top 排序 / 其他 / 落盘往返 / 坏文件留档 / 90 天裁剪 / 未提权降级。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-app-usage.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

$work = Join-Path $env:TEMP ('PerfCap-net-app-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null

$script:DataDir = $work
$script:Cfg = @{ netAppUsage = $false }
$script:NetConsumers = @{}
$script:UiPushed = 0
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { }
function Send-ToUi($payload) { $script:UiPushed++ }

. (Join-Path $root 'src\app\38-NetAppUsage.ps1')
Ok '38-NetAppUsage.ps1 dot-source 成功'

Initialize-NetAppUsage
if ($script:NetAppPath -and ($script:NetAppPath -like ($work + '*'))) { Ok ('app-usage 路径在 DataDir 下: ' + $script:NetAppPath) } else { Bad ('路径异常: ' + $script:NetAppPath) }

# ---- 1. 造三天数据 ----
$today = (Get-Date).ToString('yyyy-MM-dd')
$y1 = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
$d10 = (Get-Date).AddDays(-10).ToString('yyyy-MM-dd')
$d100 = (Get-Date).AddDays(-100).ToString('yyyy-MM-dd')
Add-NetAppUsageDelta 'C:\Apps\a.exe' 'a.exe' 100 10
Add-NetAppUsageDelta 'C:\Apps\b.exe' 'b.exe' 50 5
Add-NetAppUsageDelta 'C:\Apps\a.exe' 'a.exe' 200 20
$script:NetAppDay[$y1] = @{ 'C:\Apps\a.exe' = @{ n = 'a.exe'; r = 200.0; s = 20.0 } }
$script:NetAppDay[$d10] = @{ 'C:\Apps\b.exe' = @{ n = 'b.exe'; r = 1000.0; s = 0.0 } }
$script:NetAppDay[$d100] = @{ 'C:\Apps\old.exe' = @{ n = 'old.exe'; r = 9999.0; s = 0.0 } }

$r = Get-NetAppUsageRanges
# 今天：a 100/10 + b 50/5 + a 200/20 = 385；昨天 a 200/20；10 天前 b 1000/0
if ($r.today.total -eq 385) { Ok ('今日合计正确（385，实际 ' + $r.today.total + '）') } else { Bad ('今日合计不对: ' + $r.today.total) }
if ($r.today.top.Count -eq 2 -and $r.today.top[0].name -eq 'a.exe' -and [double]$r.today.top[0].total -eq 330) { Ok '今日 Top 按合计降序（a.exe 330 第一）' } else { Bad ('Top 排序不对: ' + (($r.today.top | ForEach-Object { $_.name }) -join ',')) }
if ($r.d7.total -eq 605) { Ok ('近 7 天合计正确（385+220=605，实际 ' + $r.d7.total + '）') } else { Bad ('近 7 天合计不对: ' + $r.d7.total) }
if ($r.d30.total -eq 1605) { Ok ('近 30 天含 10 天前数据（605+1000=1605，实际 ' + $r.d30.total + '）') } else { Bad ('近 30 天合计不对: ' + $r.d30.total) }
if ($r.d30.other -eq 0) { Ok 'Top 10 覆盖全部时「其他」为 0' } else { Bad ('其他应为 0，实际 ' + $r.d30.other) }

# Top 超过 10 个时，other 必须等于剩余部分
for ($i = 0; $i -lt 12; $i++) { Add-NetAppUsageDelta ('C:\Apps\x' + $i + '.exe') ('x' + $i + '.exe') (20 - $i) 0 }
$r2 = Get-NetAppUsageRanges
if ($r2.today.top.Count -eq 10) { Ok 'Top 最多 10 条' } else { Bad ('Top 条数不对: ' + $r2.today.top.Count) }
if ($r2.today.other -gt 0) { Ok ('超过 10 条时计入「其他」（' + $r2.today.other + '）') } else { Bad '「其他」没有累计剩余部分' }

# ---- 2. 落盘 / 读回 ----
if (Save-NetAppUsageFile) { Ok '落盘成功' } else { Bad '落盘失败' }
$doc = Get-Content -LiteralPath $script:NetAppPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($doc.PSObject.Properties['__meta'] -and $doc.__meta.src -eq 'knet') { Ok '文件带 __meta.src=knet' } else { Bad '__meta 缺失' }
if (-not $doc.PSObject.Properties[$d100]) { Ok '100 天前的数据已在落盘时裁剪（90 天保留）' } else { Bad '过期数据没有被裁剪' }
$script:NetAppDay = @{}
if (Import-NetAppUsageFile) { Ok '读回成功' } else { Bad '读回失败' }
if ($script:NetAppDay[$today]['C:\Apps\a.exe'].r -eq 300 -and $script:NetAppDay[$today]['C:\Apps\a.exe'].s -eq 30) { Ok '读回数值一致（a.exe 300/30）' } else { Bad ('读回数值不对: ' + ($script:NetAppDay[$today]['C:\Apps\a.exe'] | ConvertTo-Json -Compress)) }

# ---- 3. 坏文件留档，不清空历史 ----
[IO.File]::WriteAllText($script:NetAppPath, '{ not json', (New-Object Text.UTF8Encoding($false)))
$script:NetAppDay = @{ $today = @{ 'C:\Apps\keep.exe' = @{ n = 'keep.exe'; r = 1.0; s = 1.0 } } }
$okBad = Import-NetAppUsageFile
$badFiles = @(Get-ChildItem -LiteralPath (Join-Path $work 'traffic') -Filter 'app-usage.json.bad-*.json' -ErrorAction SilentlyContinue)
if ($okBad -eq $false -and $script:NetAppDay.Count -eq 0 -and $badFiles.Count -eq 1) { Ok '坏文件按空历史处理且原文留档' } else { Bad ('坏文件处理不对: ok=' + $okBad + ' days=' + $script:NetAppDay.Count + ' bad=' + $badFiles.Count) }
if (-not (Test-Path -LiteralPath $script:NetAppPath)) { Ok '坏文件已从原位置移走（下次落盘重建）' } else { Bad '坏文件仍占着原位置' }

# ---- 4. 未提权降级（非管理员跑本探针时会命中）----
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$script:NetConsumers['page'] = $true
Set-NetAppUsageEnabled $true
$script:NetAppLastTick = $null
Update-NetAppUsageTick
if (-not $isAdmin) {
    if ($script:NetAppState -eq 'notElevated') { Ok '未提权时状态为 notElevated（不假装运行）' } else { Bad ('未提权状态不对: ' + $script:NetAppState) }
} else {
    if ($script:NetAppState -in @('running', 'starting')) { Ok ('已提权：状态 ' + $script:NetAppState) } else { Bad ('已提权状态不对: ' + $script:NetAppState + ' / ' + $script:NetAppError) }
}
Suspend-NetAppUsageForCapture
if ($script:NetAppState -eq 'paused' -and $script:NetAppConsumer -eq $null) { Ok '采集开始时暂停并停掉会话' } else { Bad ('采集暂停不对: ' + $script:NetAppState) }
Resume-NetAppUsageAfterCapture
if ($script:NetAppState -eq 'idle') { Ok '采集结束回到 idle（等待下一 tick 恢复）' } else { Bad ('采集恢复不对: ' + $script:NetAppState) }
[void]$script:NetConsumers.Remove('page')
Set-NetAppUsageEnabled $false
if ($script:NetAppState -eq 'off' -and $script:NetAppConsumer -eq $null) { Ok '关闭开关后状态回到 off 且无会话' } else { Bad ('关闭后状态不对: ' + $script:NetAppState) }

try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-app-usage.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-app-usage.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
