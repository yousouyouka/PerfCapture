# 网络宿主链路无头自检（2.2.1）：不启动 GUI，用桩驱动 采样→累计→落盘→汇总→推送 全链路。
# 样本以 JSON 字符串入队（与真实采样 runspace 的入队方式一致——跨 runspace 嵌套集合
# 直接入队会在宿主枚举时抛 Argument types do not match，2.2.1 修复过的根因）。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-host.ps1
$ErrorActionPreference = 'Continue'
# 36-NetMetrics.ps1 会建 WinForms.Timer；独立跑探针时宿主没有替我们加载程序集
try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue } catch { }
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }

$script:np = 0; $script:nf = 0
$work = Join-Path $env:TEMP ('PerfCap-net-host-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null

# ---- 桩：宿主环境（不加载 00-90 全链，只给 36 需要的全局） ----
$script:DataDir = $work
$script:Root = $root
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { $out.Add('  [log:' + $lvl + '] ' + $m) }
$script:UiPushed = New-Object System.Collections.ArrayList
function Send-ToUi($payload) { [void]$script:UiPushed.Add($payload) }
$script:Cfg = @{ netAlertDayMB = 0; netAlertMonthMB = 0; netAlertIfMB = @{}; netKeepDays = 400 }

# ---- dot-source 被测模块（2.2.15：存储层先行；37 提供租约/状态，36 只留兼容壳） ----
. (Join-Path $root 'src\app\net-store.ps1')
. (Join-Path $root 'src\app\36-NetMetrics.ps1')
. (Join-Path $root 'src\app\37-NetAgent.ps1')
Ok 'net-store.ps1 + 36-NetMetrics.ps1 + 37-NetAgent.ps1 dot-source 成功'

# ---- 1. 持久化初始化（空历史） ----
Initialize-NetPersistence
if ($script:NetDaysPath -and ($script:NetDaysPath -like ($work + '*'))) { Ok ('days.json 路径在 DataDir 下: ' + $script:NetDaysPath) } else { Bad ('days.json 路径异常: ' + $script:NetDaysPath) }

# ---- 2. persist 消费者 ----
Set-NetConsumer 'persist' $true
if ($script:NetConsumers.ContainsKey('persist')) { Ok 'persist 消费者已登记' } else { Bad 'persist 消费者未登记' }
if ($script:NetQueue) { Ok '采样队列已创建' } else { Bad '采样队列未创建' }

# ---- 3. 以真实方式入队（JSON 字符串）两帧样本 → Invoke-NetTick ----
function Enqueue-JsonSample([string]$At, [object[]]$Ifs, [object[]]$Conns) {
    $payload = [ordered]@{ at = $At; ifs = @($Ifs); conns = @($Conns); connTruncated = $false }
    [void]$script:NetQueue.Enqueue(($payload | ConvertTo-Json -Depth 6 -Compress))
}
$if1 = [ordered]@{ ifIndex = 5; name = 'WLAN'; desc = 'Intel'; kind = 'wifi'; status = 'Up'; linkSpeed = ''; recvBps = 1000; sentBps = 100; recvTotal = 1000000; sentTotal = 100000 }
$if2 = [ordered]@{ ifIndex = 12; name = 'VPN'; desc = 'Radmin'; kind = 'virtual'; status = 'Up'; linkSpeed = ''; recvBps = 500; sentBps = 50; recvTotal = 2000; sentTotal = 200 }
Enqueue-JsonSample 't1' @($if1, $if2) @()
Invoke-NetTick
if ($script:NetUiRates) { Ok ('UiRates 快照: recv=' + $script:NetUiRates.recv) } else { Bad 'UiRates 快照为空（浮窗/托盘会永远 N/A）' }
if ($script:NetLastTotals.ContainsKey(5)) { Ok '首帧建立基线（LastTotals）' } else { Bad '首帧没建立基线' }

# ---- 4. 第二帧：增量差分 ----
$if1b = [ordered]@{ ifIndex = 5; name = 'WLAN'; desc = 'Intel'; kind = 'wifi'; status = 'Up'; linkSpeed = ''; recvBps = 2000; sentBps = 200; recvTotal = 2000000; sentTotal = 200000 }
$if2b = [ordered]@{ ifIndex = 12; name = 'VPN'; desc = 'Radmin'; kind = 'virtual'; status = 'Up'; linkSpeed = ''; recvBps = 600; sentBps = 60; recvTotal = 3000; sentTotal = 300 }
Enqueue-JsonSample 't2' @($if1b, $if2b) @()
Invoke-NetTick
# 注：累计增量会在同一 tick 内触发首次落盘并被清空（持久化设计如此），
# 数值是否正确以下面 days.json 与汇总快照为准，这里只断言「落盘已发生」。
if (Test-Path -LiteralPath $script:NetDaysPath) { Ok 'tick 后落盘已发生' } else { Bad 'tick 后没有落盘' }

# ---- 5. 落盘 → days.json 内容（首帧累计会立刻触发首次落盘，数据应已落盘） ----
Flush-NetStats
if (Test-Path -LiteralPath $script:NetDaysPath) { Ok 'days.json 已落盘' } else { Bad 'days.json 没有落盘' }
$doc = $null
try { $doc = Get-Content -LiteralPath $script:NetDaysPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($doc -and $doc.PSObject.Properties['__meta']) { Ok 'days.json 带 __meta（适配器种类）' } else { Bad 'days.json 缺 __meta（历史聚合无法区分物理/虚拟）' }
$dayKey = (Get-Date).ToString('yyyy-MM-dd')
$dayNode = if ($doc) { $doc.PSObject.Properties[$dayKey] } else { $null }
$dayRecv = if ($dayNode -and $dayNode.Value.'5') { [double]$dayNode.Value.'5'.r } else { 0 }
if ($dayRecv -ge 1000000) { Ok "按日累计落盘数值正确（WLAN recv=$dayRecv ≥ 1,000,000）" } else { Bad "按日累计数值不对: WLAN recv=$dayRecv" }

# ---- 6. 汇总快照：今日/本月/天数/月数 ----
$totals = Get-NetTotalsSnapshot
$sumT = [double]$totals.today.recv + [double]$totals.today.sent
$sumM = [double]$totals.month.recv + [double]$totals.month.sent
if ($sumT -gt 0) { Ok ('今日汇总有值: ' + $sumT) } else { Bad '今日汇总为 0（Get-NetDaySum 没算进增量）' }
if ($sumM -ge $sumT) { Ok ('本月汇总 ≥ 今日: ' + $sumM) } else { Bad '本月汇总比今日还小' }
if ($totals.days.Count -eq 30) { Ok '近 30 天序列完整' } else { Bad ('近 30 天序列异常: ' + $totals.days.Count) }
if ($totals.months.Count -eq 12) { Ok '近 12 个月序列完整' } else { Bad ('近 12 个月序列异常: ' + $totals.months.Count) }
# 2.2.8 批次 B：按接口日明细（历史导出数据源）
if ($totals.ifDays -and $totals.ifDays.Keys.Count -ge 1) { Ok ('ifDays 按接口日明细含 ' + $totals.ifDays.Keys.Count + ' 天') } else { Bad 'ifDays 为空（历史导出会没有数据）' }
$ifNode = if ($totals.ifDays -and $totals.ifDays.Contains($dayKey)) { $totals.ifDays[$dayKey] } else { $null }
$ifRecv = if ($ifNode -and $ifNode.Contains('5')) { [double]$ifNode['5'].r } else { 0 }
if ($ifRecv -ge 1000000) { Ok "ifDays 今日 WLAN 明细与落盘一致（recv=$ifRecv）" } else { Bad "ifDays 今日明细缺失或不对: recv=$ifRecv" }
# 序列化自证：Send-ToUi 走 ConvertTo-Json，嵌套 List[object] 必须能原样出 JSON。
# 注意 @($totals.days) 对 List[object] 会抛 Argument types do not match（断言会被静默跳过），
# 取数量用 .Count，不要用 @() 包一层。
$totalsJson = @{ type = 'netTotals'; totals = $totals } | ConvertTo-Json -Depth 6 -Compress
$dayJsonCount = ([regex]::Matches($totalsJson, '"d":')).Count
if ($totalsJson -match '"today"' -and $totalsJson -match '"ifDays"' -and $dayJsonCount -eq 30) { Ok "netTotals 可序列化为 JSON（30 天齐全，长度 $($totalsJson.Length)）" } else { Bad "netTotals JSON 序列化异常（Send-ToUi 会静默丢包）：days=$dayJsonCount" }

# ---- 7. netTotals / netCaps 推送时机：打开页面应立即收到一次 ----
Set-NetConsumer 'page' $true
$gotTotals = @($script:UiPushed | Where-Object { $_.type -eq 'netTotals' }).Count
if ($gotTotals -ge 1) { Ok '打开网络页立即收到 netTotals' } else { Bad '打开网络页没有收到 netTotals（今日/本月初次显示会一直是空）' }
$gotCaps = @($script:UiPushed | Where-Object { $_.type -eq 'netCaps' }).Count
if ($gotCaps -ge 1) { Ok '打开网络页收到 netCaps（状态徽标）' } else { Bad '打开网络页没收到 netCaps' }

# ---- 8. 页面打开后 netSample 应推给 UI（真实 JSON 路径） ----
$script:UiPushed.Clear() | Out-Null
$if1c = [ordered]@{ ifIndex = 5; name = 'WLAN'; desc = 'Intel'; kind = 'wifi'; status = 'Up'; linkSpeed = ''; recvBps = 3000; sentBps = 300; recvTotal = 2500000; sentTotal = 250000 }
Enqueue-JsonSample 't3' @($if1c) @()
Invoke-NetTick
$uiNetSample = @($script:UiPushed | Where-Object { $_.type -eq 'netSample' })
if ($uiNetSample.Count -ge 1) { Ok 'netSample 已推给 UI（页面打开状态）' } else { Bad 'netSample 未推给 UI（页面打开也看不到数字）' }
$p0 = if ($uiNetSample.Count) { $uiNetSample[0] } else { $null }
if ($p0 -and $p0.sample -and @($p0.sample.ifs).Count -ge 1 -and $p0.sample.ifs[0].recvBps -eq 3000) { Ok '推送样本的 ifs 字段完整（速率可渲染）' } else { Bad '推送样本 ifs 字段缺失或速率丢失' }
# ifDays 必须把「今天还没落盘的增量」也算进去（导出不能少今天这一段）
$totals2 = Get-NetTotalsSnapshot
$ifNode2 = if ($totals2.ifDays -and $totals2.ifDays.Contains($dayKey)) { $totals2.ifDays[$dayKey] } else { $null }
$ifRecv2 = if ($ifNode2 -and $ifNode2.Contains('5')) { [double]$ifNode2['5'].r } else { 0 }
if ($ifRecv2 -gt $ifRecv) { Ok "ifDays 含今日未落盘增量（$ifRecv → $ifRecv2）" } else { Bad "ifDays 没算进今日增量: $ifRecv → $ifRecv2" }

# ---- 9. 真实采样器（runspace）端到端：JSON 入队 → 宿主解析 ----
# 说明：无头环境没有 WinForms 程序集，计时器起不来（真实应用里存在）——
# 这里直接驱动 Invoke-NetTick 验证 runspace → JSON → 宿主解析全链。
$script:UiPushed.Clear() | Out-Null
$script:NetDayAcc = @{}
$script:NetLastTotals = @{}
Stop-NetSampler
Set-NetConsumer 'persist' $true   # 重建 worker（真实应用里计时器也一并启动）
# 固定 sleep 4 在无头环境下不稳定：worker 首帧需等 CIM 预热，偶发超过 4 秒导致
# 队列为空、步骤 9 假失败。改为轮询等待首帧（最长 12 秒），拿到即继续。
$deadline9 = (Get-Date).AddSeconds(12)
while ((Get-Date) -lt $deadline9 -and $script:NetQueue.Count -lt 1) { Start-Sleep -Milliseconds 250 }
$raw1 = $null
if ($script:NetQueue.TryDequeue([ref]$raw1)) {
    $out.Add('  [raw] type=' + $raw1.GetType().Name + ' len=' + ([string]$raw1).Length + ' head=' + (([string]$raw1).Substring(0, [Math]::Min(300, ([string]$raw1).Length))))
    # 窥探日志后必须放回队列：否则下面 Invoke-NetTick 拿到空队列，步骤 9 假失败（2.2.13 修复）。
    [void]$script:NetQueue.Enqueue($raw1)
}
Invoke-NetTick
$gotReal = @($script:UiPushed | Where-Object { $_.type -eq 'netSample' }).Count
if ($gotReal -ge 1) { Ok ("真实 runspace 产出 $gotReal 个 netSample（JSON 入队 → 宿主解析 → 推送全链通）") } else { Bad '真实 runspace 12 秒等待窗口内没有产出任何 netSample（采样器线程或队列有问题！）' }
$allReal = @($script:UiPushed | Where-Object { $_.type -eq 'netSample' })
$anyIfs = $allReal | Where-Object { $_.sample -and @($_.sample.ifs).Count -ge 1 }
if ($anyIfs) { Ok '真实样本带网卡列表（首帧 CIM 预热可能为空，后续帧有数）' } else {
    Bad '真实样本 ifs 全部为空（Get-NetAdapterStatistics 在采样 runspace 里失败？）'
    $dump = @($allReal | Select-Object -First 1)
    if ($dump.Count) { $out.Add('  [dump] ' + ($dump[0].sample | ConvertTo-Json -Depth 4 -Compress)) }
    $out.Add('  [dump] pushed=' + $allReal.Count)
}

# ---- 10. 2.2.9 批次 C：保留天数 / 按接口告警 / 告警状态落盘 ----
$script:Cfg.netKeepDays = 90
if ((Get-NetKeepDays) -eq 90) { Ok '保留天数读取配置（90）' } else { Bad ('保留天数未读配置: ' + (Get-NetKeepDays)) }
$script:Cfg.netKeepDays = 5
if ((Get-NetKeepDays) -eq 400) { Ok '越界保留天数回落 400' } else { Bad ('越界未回落: ' + (Get-NetKeepDays)) }
$script:Cfg.Remove('netKeepDays')
if ((Get-NetKeepDays) -eq 400) { Ok '缺 netKeepDays 时回落 400（老配置）' } else { Bad '缺键没有回落 400' }
$script:Cfg.netKeepDays = 400

# 造一条 200 天前的旧数据：改小保留天数应立即裁掉并回写 days.json
$oldKey = (Get-Date).AddDays(-200).ToString('yyyy-MM-dd')
$script:NetDays[$oldKey] = @{ 5 = @{ r = 123; s = 45 } }
Save-NetDays
Set-NetRetention 90
$doc2 = Get-Content -LiteralPath $script:NetDaysPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $script:NetDays.ContainsKey($oldKey) -and -not $doc2.PSObject.Properties[$oldKey]) { Ok '改小保留天数立即裁剪并回写 days.json' } else { Bad '旧数据没有被裁剪 / 回写' }
$oldMonth = $oldKey.Substring(0, 7)
$monthNode = if ($doc2.PSObject.Properties['__months']) { $doc2.__months.PSObject.Properties[$oldMonth] } else { $null }
if ($monthNode -and [double]$monthNode.Value.'5'.r -eq 123 -and [double]$monthNode.Value.'5'.s -eq 45) {
    Ok '过期日明细折入 __months 月汇总（123/45）而不是直接丢弃'
} else { Bad '过期日明细没有被折成月汇总' }
if ($script:NetDays.ContainsKey($dayKey)) { Ok '保留期内的今天数据不受裁剪影响' } else { Bad '裁剪误删了今天的数据' }

# 按接口阈值：WLAN 今日已 ≥ 1 MB → 应提醒一次并写入状态文件
$script:Cfg.netAlertIfMB = @{ 'WLAN' = 1; '不存在的网卡' = 1 }
$script:NetAlertedIf = @{}
Invoke-NetAlertCheck
$ack = $dayKey + '|WLAN'
if ($script:NetAlertedIf.ContainsKey($ack)) { Ok '按接口每日阈值触发提醒（WLAN 1 MB）' } else { Bad '按接口阈值没有触发提醒' }
if (Test-Path -LiteralPath $script:NetAlertStatePath) { Ok '告警状态已落盘（alert-state.json）' } else { Bad '告警状态没有落盘' }
$st = $null
try { $st = Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($st -and $st.ifs.PSObject.Properties[$ack]) { Ok '落盘内容含今日接口记录' } else { Bad ('告警状态落盘内容不完整: ' + (Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8)) }
# 全局每日阈值同样落盘 day 字段
$script:Cfg.netAlertDayMB = 1
Invoke-NetAlertCheck
$stDay = $null
try { $stDay = Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($stDay -and $stDay.day -eq $dayKey) { Ok '每日提醒记录一并落盘（day）' } else { Bad ('每日提醒记录没有落盘: ' + (Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8)) }
$script:Cfg.netAlertDayMB = 0
$before = $script:NetAlertedIf.Count
Invoke-NetAlertCheck
if ($script:NetAlertedIf.Count -eq $before) { Ok '同一天不重复提醒' } else { Bad '同一天重复提醒了' }
# 模拟重启：清空内存后重新初始化，应从文件读回
$script:NetAlertedIf = @{}
$script:NetAlertedDay = ''
$script:NetLoaded = $false
Initialize-NetPersistence
if ($script:NetAlertedIf.ContainsKey($ack) -and $script:NetAlertedDay -eq $dayKey) { Ok '重新初始化读回告警状态（重启不重复提醒）' } else { Bad '告警状态没有读回（重启会重复提醒）' }
# 手动清除
Reset-NetAlertState
$st2 = $null
try { $st2 = Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($script:NetAlertedIf.Count -eq 0 -and $st2 -and -not $st2.ifs.PSObject.Properties[$ack]) { Ok '清除提醒记录后内存与文件都复位' } else { Bad '清除提醒记录没有生效' }

# ---- 11. 2.2.10 批次 D：连接级接口归因（本地地址 → 网卡） ----
function Get-NetIPAddress {
    param([string]$AddressFamily)
    @(
        [pscustomobject]@{ InterfaceIndex = 5; IPAddress = '192.168.1.5'; InterfaceAlias = 'WLAN' },
        [pscustomobject]@{ InterfaceIndex = 9; IPAddress = '10.8.0.2'; InterfaceAlias = 'Radmin VPN' },
        [pscustomobject]@{ InterfaceIndex = 1; IPAddress = '127.0.0.1'; InterfaceAlias = 'Loopback' }
    )
}
$script:NetIpOwner = @{}
$script:NetIpOwnerAt = $null
$script:NetMeta[9] = @{ name = 'Radmin VPN'; kind = 'virtual' }
# 步骤 9 末尾 Set-NetConsumer 'persist' 会移除 page 消费者；批次 D 依赖
# Invoke-NetTick 推送 netSample（$wantUi 需 page 存在）。这里恢复 page，
# 否则归因断言拿到空集合——是探针自身的环境缺陷，非产品代码问题。
Set-NetConsumer 'page' $true
$script:UiPushed.Clear() | Out-Null
$connA = [ordered]@{ p = 100; n = 'alpha'; pr = 'TCP'; la = '192.168.1.5'; lp = 5000; ra = '203.0.113.9'; rp = 443; st = 'ESTABLISHED'; sv = 'HTTPS'; hn = '' }
$connB = [ordered]@{ p = 200; n = 'beta'; pr = 'UDP'; la = '0.0.0.0'; lp = 5353; ra = '*'; rp = 0; st = ''; sv = 'mDNS'; hn = '' }
$connC = [ordered]@{ p = 300; n = 'gamma'; pr = 'TCP'; la = '10.8.0.2'; lp = 5100; ra = '198.51.100.7'; rp = 443; st = 'ESTABLISHED'; sv = 'HTTPS'; hn = '' }
Enqueue-JsonSample 't4' @() @($connA, $connB, $connC)
Invoke-NetTick
$hostConns = $null
foreach ($p in @($script:UiPushed)) {
    if ($p.type -eq 'netSample' -and $p.sample -and @($p.sample.conns).Count -ge 3) { $hostConns = $p.sample.conns; break }
}
if ($hostConns) { Ok '连接样本已推给 UI（含归因字段）' } else { Bad '连接样本没有推给 UI' }
$mapConn = @{}
foreach ($c in @($hostConns)) { $mapConn[[string]$c.n] = $c }
if ($mapConn['alpha'] -and [string]$mapConn['alpha'].ln -eq 'WLAN' -and [string]$mapConn['alpha'].lk -eq 'wifi') { Ok '物理连接归因到 WLAN' } else { Bad ('物理连接归因失败: ' + ($mapConn['alpha'] | ConvertTo-Json -Compress)) }
if ($mapConn['gamma'] -and [string]$mapConn['gamma'].ln -eq 'Radmin VPN' -and [string]$mapConn['gamma'].lk -eq 'virtual') { Ok '虚拟网卡连接归因到 VPN 接口（virtual）' } else { Bad ('虚拟网卡连接归因失败: ' + ($mapConn['gamma'] | ConvertTo-Json -Compress)) }
if ($mapConn['beta'] -and -not $mapConn['beta'].PSObject.Properties['ln']) { Ok 'UDP 通配地址如实留空（无 ln 字段）' } else { Bad 'UDP 通配地址被错误归因' }
$connJson = @{ sample = @{ conns = $hostConns } } | ConvertTo-Json -Depth 6 -Compress
if ($connJson -match '"ln":"WLAN"' -and $connJson -match '"lk":"virtual"') { Ok '归因字段可序列化下发给界面' } else { Bad '归因字段序列化丢失' }

# ---- 12. 2.2.14 批次 B：总量口径切换（物理 / 含虚拟） ----
$script:Cfg.netTotalScope = 'all'
if ((Get-NetTotalScope) -eq 'all' -and (Test-NetScopeInterface 'virtual')) { Ok '口径 all：虚拟网卡计入合计' } else { Bad '口径 all 未把虚拟网卡计入' }
$script:Cfg.netTotalScope = 'bogus'
if ((Get-NetTotalScope) -eq 'physical' -and -not (Test-NetScopeInterface 'virtual')) { Ok '非法口径回落 physical（老配置/误配不炸）' } else { Bad '非法口径未回落 physical' }
$script:Cfg.netTotalScope = 'physical'
$scopeDay = '2020-01-02'
$script:NetDays[$scopeDay] = @{ 5 = @{ r = 100; s = 10 }; 12 = @{ r = 50; s = 5 } }
$script:NetMeta[12] = @{ name = 'VPN'; kind = 'virtual' }
$physSum = Get-NetDaySum $scopeDay
if ([double]$physSum.recv -eq 100 -and [double]$physSum.sent -eq 10) { Ok 'physical 口径日汇总只含 WLAN（100/10）' } else { Bad ('physical 日汇总错误: ' + ($physSum | ConvertTo-Json -Compress)) }
$script:Cfg.netTotalScope = 'all'
$allSum = Get-NetDaySum $scopeDay
if ([double]$allSum.recv -eq 150 -and [double]$allSum.sent -eq 15) { Ok 'all 口径日汇总含 VPN（150/15）' } else { Bad ('all 日汇总错误: ' + ($allSum | ConvertTo-Json -Compress)) }
$snapshotScope = Get-NetTotalsSnapshot
if ($snapshotScope.scope -eq 'all') { Ok 'netTotals.scope 下发当前口径（前端可自证）' } else { Bad 'netTotals 缺 scope 字段' }
$script:Cfg.netTotalScope = 'physical'

# ---- 13. 2.2.14 批次 D：月汇总保留历史 + 重启读回 ----
$script:Cfg.netKeepDays = 30
$script:Cfg.netTotalScope = 'all'
$folded = Compress-NetExpiredDays
Save-NetDays
if ($folded -gt 0 -and -not $script:NetDays.ContainsKey('2020-01-02')) { Ok "过期日明细折叠并移除（$folded 天）" } else { Bad '月汇总折叠没有移除过期日行' }
$rollupMonth = Get-NetMonthSum '2020-01'
if ([double]$rollupMonth.recv -eq 150 -and [double]$rollupMonth.sent -eq 15) {
    Ok '月汇总读回数值正确（WLAN 100+10 + VPN 50+5）'
} else { Bad ('月汇总数值不对: ' + ($rollupMonth | ConvertTo-Json -Compress)) }
$script:NetLoaded = $false
$script:NetMonths = @{}
$script:NetDays = @{}
Initialize-NetPersistence
$afterRestart = Get-NetMonthSum '2020-01'
if ([double]$afterRestart.recv -eq 150 -and [double]$afterRestart.sent -eq 15) {
    Ok '重启后 __months 读回，近 12 月图表不丢历史'
} else { Bad ('重启后月汇总丢失: ' + ($afterRestart | ConvertTo-Json -Compress)) }
$doc3 = Get-Content -LiteralPath $script:NetDaysPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($doc3.PSObject.Properties['__months'] -and $doc3.__months.PSObject.Properties['2020-01']) { Ok 'days.json 持久保存 __months 节点' } else { Bad 'days.json 未保存月汇总节点' }
$script:Cfg.netKeepDays = 400
$script:Cfg.netTotalScope = 'physical'

# ---- 12. 2.2.15 · G：区间聚合（精确求和 / 整月补齐 / partial / 只读不累加） ----
$script:Cfg.netRange = @{ mode = 'last30'; from = ''; to = '' }
$b30 = Get-NetRangeBounds
$spanDays = ([datetime]::ParseExact($b30.to, 'yyyy-MM-dd', $null) - [datetime]::ParseExact($b30.from, 'yyyy-MM-dd', $null)).Days
if ($b30.mode -eq 'last30' -and $spanDays -eq 29) { Ok ('近 30 天区间 = 今天往前 29 天（跨度 ' + $spanDays + '）') } else { Bad ('近 30 天区间异常: ' + $b30.from + '→' + $b30.to) }
$snapDef = Get-NetTotalsSnapshot
if ($snapDef.range -and $snapDef.range.mode -eq 'last30' -and [double]$snapDef.range.recv -gt 0) { Ok '默认区间聚合有值' } else { Bad '默认区间聚合为空' }
if ($snapDef.agent -and $snapDef.agent.enabled -eq $false) { Ok 'netTotals 带 agent 状态（默认未启用）' } else { Bad 'netTotals 缺 agent 状态' }

$script:Cfg.netRange = @{ mode = 'custom'; from = $dayKey; to = $dayKey }
$snapDay = Get-NetTotalsSnapshot
if ($snapDay.range -and $snapDay.range.from -eq $dayKey -and [double]$snapDay.range.recv -eq [double]$snapDay.today.recv) { Ok '单日自定义区间与今日一致' } else { Bad '单日自定义区间不一致' }
$script:Cfg.netRange = @{ mode = 'custom'; from = '2026-13-01'; to = $dayKey }
$snapBad = Get-NetTotalsSnapshot
if ($snapBad.range -and $snapBad.range.mode -eq 'last30') { Ok '非法自定义区间回退近 30 天' } else { Bad '非法自定义区间没有回退' }

# 整月补齐 vs partial
$script:NetMonths['2026-06'] = @{ 5 = @{ r = 5000.0; s = 500.0 } }
$aggFull = Get-NetAggregate '2026-06-01' '2026-06-30'
if ($aggFull.recv -eq 5000 -and $aggFull.partial -eq $false -and $aggFull.daysCovered -eq 0) { Ok '整月都在区间内时用月汇总精确补齐' } else { Bad ('整月补齐失败: recv=' + $aggFull.recv + ' partial=' + $aggFull.partial) }
$aggPart = Get-NetAggregate '2026-06-15' '2026-06-20'
if ($aggPart.recv -eq 0 -and $aggPart.partial -eq $true) { Ok '部分月份如实标记 partial 且不估算' } else { Bad ('partial 标记失败: recv=' + $aggPart.recv + ' partial=' + $aggPart.partial) }

# 2.2.17 · P1：全新数据查近 30 天 → 纯无记录日不算 partial（新装 3 天数据不应显示「部分数据」）
$aggFresh = Get-NetAggregate $b30.from $b30.to
if ($aggFresh.partial -eq $false) { Ok '全新数据查近 30 天不标 partial（无记录 ≠ 数据不全）' } else { Bad ('近 30 天被误标 partial: daysCovered=' + $aggFresh.daysCovered) }

# 只读模式不累加
$script:NetReadOnly = $true
$script:NetDayAcc = @{}
$ifRO = [ordered]@{ ifIndex = 5; name = 'WLAN'; desc = 'Intel'; kind = 'wifi'; status = 'Up'; linkSpeed = ''; recvBps = 1; sentBps = 1; recvTotal = 9000000; sentTotal = 900000 }
Enqueue-JsonSample 't5' @($ifRO) @()
Invoke-NetTick
if ($script:NetDayAcc.Count -eq 0) { Ok '只读模式（后台代理接管）宿主不累加' } else { Bad '只读模式仍在累加' }
$script:NetReadOnly = $false
$script:NetLastTotals = @{}

# ---- 13. 2.2.15 · H：接口筛选（只影响今日/区间/两张图） ----
$script:Cfg.netRange = @{ mode = 'custom'; from = $dayKey; to = $dayKey }
$script:Cfg.netIfFilter = ''
$snapAll = Get-NetTotalsSnapshot
$script:Cfg.netIfFilter = 'WLAN'
$snapW = Get-NetTotalsSnapshot
$script:Cfg.netIfFilter = '不存在的网卡'
$snapU = Get-NetTotalsSnapshot
if ($snapW.ifFilter -eq 'WLAN') { Ok '接口筛选生效值回传（WLAN）' } else { Bad ('ifFilter 回传异常: ' + $snapW.ifFilter) }
if ([double]$snapW.today.recv -gt 0 -and [double]$snapW.today.recv -le [double]$snapAll.today.recv) { Ok '今日按接口过滤（单接口 ≤ 全部）' } else { Bad ('按接口过滤异常: W=' + $snapW.today.recv + ' all=' + $snapAll.today.recv) }
if ($snapW.days.Count -eq 30 -and [double]$snapW.days[$snapW.days.Count - 1].recv -eq [double]$snapW.today.recv) { Ok '近 30 天图的今天柱与筛选后的今日一致' } else { Bad '趋势图没有跟随接口筛选' }
if ($snapU.ifFilter -eq '' -and $snapU.ifFilterSaved -eq '不存在的网卡') { Ok '失效接口回落全部但保留配置值' } else { Bad ('失效接口处理异常: eff=' + $snapU.ifFilter + ' saved=' + $snapU.ifFilterSaved) }
$script:Cfg.netIfFilter = ''

# ---- 清理 ----
Stop-NetSampler
try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-host.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-host.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
