# 网络实时采样器与持久化（2.2.0 · 流量监控阶段 1+2）
#
# 设计要点（流量监控功能规划 v2 §1）：
#   - L1 接口总量口径：每 1 秒对每块非隐藏网卡做 Get-NetAdapterStatistics 差分。
#   - 常驻监控与游戏采集完全解耦：绝不启动 PresentMon / logman / 任何 ETW 会话，不编译 C#，
#     不需要管理员权限。独立于 35-Metrics 的采样器（那台开机会拉起 PresentMon 突发窗口）。
#   - 常驻 runspace 循环采样 → ConcurrentQueue 回传 → 宿主计时器取走（复用 35-Metrics 样板）。
#   - 采不到的一律 $null（不是 0）：界面显示「—」，绝不假装有数据。
#   - 计数器回退（网卡重连 / 驱动重置）→ 该秒速率置 null 并重置基线，绝不报负数。
#   - 首秒只记基线不出速率：没有时间基准就不造数。
#
# 持久化（阶段 2）：
#   - 存储为「按日 × 按接口」累计：traffic\days.json，体量恒小（一年约 365 行），秒级明细
#     不落盘——日/月报表与今日/本月累计只需要按日聚合，逐秒 JSONL 每月数十 MB 且解析昂贵，
#     纯属浪费（对规划 v2 §1.4 的调整，理由见 CHANGELOG）。
#   - 内存累加，每 60 秒原子落盘（临时文件 + 替换）；退出时强制落盘；跨日自动翻转。
#   - 日明细保留 400 天；更早的日子先折进 __months 月汇总再清除，近 12 月图表不丢历史。
#   - 适配器种类（物理/虚拟）随样本更新进 meta，历史聚合据此只算物理接口。

$script:NetIntervalMs = 1000
$script:NetRingSize = 120        # 1 Hz × 120 点 ≈ 2 分钟窗口
$script:NetFlushSec = 60
$script:NetSamples = New-Object System.Collections.ArrayList
$script:NetWorker = $null
$script:NetQueue = $null
$script:NetTimer = $null
$script:NetRunning = $false
$script:NetConsumers = @{}       # 谁在要数据：page（网络页）/ persist（持久化）/ 以后 overlay
$script:NetCaps = $null
$script:NetLoaded = $false

# ---------- 一轮采样（runspace 里执行；单引号 here-string，禁止变量展开） ----------
$script:NetSampleScript = @'
param($Queue, $Ctl, $StorePath, $DiagCorePath)

# 网卡分类：物理（Wi-Fi / 以太网）与虚拟（VPN / 虚拟交换机）分开标，供界面与口径使用。
# 依据：Get-NetAdapter 的 Virtual 布尔 + MediaType（'Native 802.11' / '802.3'）+ 描述关键词兜底。
# 分类实体在 net-store.ps1（2.2.17 · P2 合并）：采样 runspace dot-source 同一份，
# 防止这里与代理/宿主各写一份导致 __meta 种类漂移。
if ($StorePath -and (Test-Path -LiteralPath $StorePath)) { . $StorePath }
function Get-NetKind($m) { return (Get-NetAdapterKindShared $m) }
# 2.2.31：把 LinkSpeed 字符串（"573.5 Mbps" / "1.0 Gbps" / "100 Mbps"）换成字节/秒上限。
# 解析不了返回 0（跳过校验，绝不因格式差异误杀真实速率）。1.5 倍余量由调用方乘。
function Get-NetLinkCapBps([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0.0 }
    if ($Text -match '(?i)([\d.]+)\s*(Gbps|Mbps|Kbps|bps)') {
        $num = 0.0
        if (-not [double]::TryParse($matches[1], [ref]$num)) { return 0.0 }
        $unit = $matches[2].ToLowerInvariant()
        $bits = if ($unit -eq 'gbps') { $num * 1e9 }
                elseif ($unit -eq 'mbps') { $num * 1e6 }
                elseif ($unit -eq 'kbps') { $num * 1e3 }
                else { $num }
        return [double]($bits / 8.0)
    }
    return 0.0
}

$meta = @{}
$metaByName = @{}   # 网卡名 -> ifIndex（裸 runspace 里统计对象没有 ifIndex 别名属性，按 Name 配对）
$prev = @{}
$wall = $null
$tick = 0
$pnames = @{}    # pid -> 进程名（连接视图用）
$dnsCache = @{}  # ip -> 主机名（'' = 已查无/未解析）；反向 DNS 默认关，开了也限预算
$dnsBudget = 0

# ---- 网络诊断（2.2.33 · P1）：全部在本 runspace 内，宿主只转发 ----
# 纯函数（单位换算/利用率窗口/累计 delta）在 netdiag-core.ps1，与探针共用同一实现。
# 页面门控：宿主每秒把 $Ctl.diag 置成「网络页是否打开」；关页时这里零开销。
# CIM 轮转：三类各有 265–385ms 成本，每 3 秒查一类错峰（单 tick ≤400ms 预算），绝不一次全查。
$diagWin = @{}      # ifIndex -> 利用率滑动窗口（netdiag-core 的 New-NetDiagWindow 实体）
$diagErrBase = @{}  # ifIndex -> @{ rd; sd; re; se } 错包/丢包基线（delta 用）
$diagCim = @{}      # 累计型 CIM 计数器基线（Get-NetDiagDelta 维护）
$diagHost = @{}     # 主机级诊断最新结果（retransRate / 超时 delta / 丢包分类 delta）
$diagTick = 0
$diagClasses = @('tcpv4', 'diag', 'drop')
$diagCoreLoaded = $false
if ($DiagCorePath -and (Test-Path -LiteralPath $DiagCorePath)) { . $DiagCorePath; $diagCoreLoaded = $true }

# 端口 → 服务推断（按端口映射，如实标注；QUIC 与 HTTPS 同为 UDP 443 不可分）
function Get-NetSvc([int]$Port, [string]$Proto) {
    if ($Port -le 0) { return '' }
    switch ($Port) {
        22 { return 'SSH' }
        53 { return 'DNS' }
        80 { return 'HTTP' }
        123 { return 'NTP' }
        443 { if ($Proto -eq 'UDP') { return 'HTTPS/QUIC?' } else { return 'HTTPS' } }
        1900 { return 'SSDP' }
        3306 { return 'MySQL' }
        5353 { return 'mDNS' }
        5432 { return 'PostgreSQL' }
        8080 { return 'HTTP-alt' }
        3478 { return 'STUN' }
        default { return '' }
    }
}

# 反向 DNS：异步解析 + 700ms 预算 + 每次 tick 最多 2 个新查询，绝不阻塞采样循环
function Resolve-NetHost([string]$Ip) {
    if (-not $Ip -or $dnsCache.ContainsKey($Ip)) { return $dnsCache[$Ip] }
    if ($dnsBudget -le 0) { return '' }
    $dnsBudget--
    try {
        $t = [System.Net.Dns]::GetHostEntryAsync($Ip)
        if ($t.Wait(700)) {
            $hn = ''
            try { $hn = [string]$t.Result.HostName } catch { }
            $dnsCache[$Ip] = $hn
            return $hn
        }
        $dnsCache[$Ip] = ''
    } catch { $dnsCache[$Ip] = '' }
    return ''
}
while ($true) {
    if ($Ctl -and $Ctl.stop) { break }
    try {
        $tick++
        # 元数据（Virtual / MediaType / Status / 链路速度）变化极慢，每 5 秒刷一次就够
        if (($tick % 5) -eq 1 -or $meta.Count -eq 0) {
            $meta = @{}
            $metaByName = @{}
            foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
                try {
                    $meta[[int]$a.InterfaceIndex] = $a
                    $metaByName[[string]$a.Name] = [int]$a.InterfaceIndex
                } catch { }
            }
        }
        $now = Get-Date
        $seen = @{}
        # 注意：这里必须用「普通数组 + 普通哈希表」——PS 5.1 对装有 [ordered] 字典的
        # List[object] 做 @() 枚举会抛「Argument types do not match」（2.2.1 自检抓出的根因）
        $ifs = @()
        $diagIfs = @()   # 本秒的诊断行（与 $ifs 一一对应；页面未开时保持空）
        $dnsBudget = 2
        $wantDns = ($Ctl -and $Ctl.reverseDns)
        # 连接/会话快照（L3 口径：只列「现在谁连着谁」，不计字节）
        $conns = @()
        try {
            if (($tick % 5) -eq 1 -or $pnames.Count -eq 0) {
                $pnames = @{}
                foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
                    try { $pnames[[int]$p.Id] = [string]$p.ProcessName } catch { }
                }
            }
            foreach ($tc in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
                if ($conns.Count -ge 100) { break }
                $op = 0
                try { $op = [int]$tc.OwningProcess } catch { }
                if ($op -le 0) { continue }
                $ra = [string]$tc.RemoteAddress
                $hn = ''
                if ($wantDns -and $ra -ne '0.0.0.0' -and $ra -ne '::') { $hn = Resolve-NetHost $ra }
                $rp = 0
                try { $rp = [int]$tc.RemotePort } catch { }
                $conns += @{
                    p  = $op
                    n  = if ($pnames.ContainsKey($op)) { $pnames[$op] } else { '' }
                    pr = 'TCP'
                    la = [string]$tc.LocalAddress; lp = [int]$tc.LocalPort
                    ra = $ra; rp = $rp
                    st = 'ESTABLISHED'
                    sv = Get-NetSvc $rp 'TCP'
                    hn = $hn
                }
            }
            foreach ($ud in @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)) {
                if ($conns.Count -ge 100) { break }
                $op = 0
                try { $op = [int]$ud.OwningProcess } catch { }
                if ($op -le 0) { continue }
                $lp2 = 0
                try { $lp2 = [int]$ud.LocalPort } catch { }
                $conns += @{
                    p  = $op
                    n  = if ($pnames.ContainsKey($op)) { $pnames[$op] } else { '' }
                    pr = 'UDP'
                    la = [string]$ud.LocalAddress; lp = $lp2
                    ra = '*'; rp = 0
                    st = ''
                    sv = Get-NetSvc $lp2 'UDP'
                    hn = ''
                }
            }
        } catch { }
        $adStats = @(); $adErr = ''
        try { $adStats = @(Get-NetAdapterStatistics -ErrorAction SilentlyContinue) } catch { $adErr = $_.Exception.Message }
        foreach ($s in $adStats) {
            # 裸 runspace 里 Get-NetAdapterStatistics 的 ifIndex/InterfaceIndex 是类型数据
            # 提供的别名属性，不存在（2.2.1 自检抓出：ifs 永远为空的根因）——按 Name 配对元数据取索引
            $nm3 = [string]$s.Name
            $idx = if ($metaByName.ContainsKey($nm3)) { [int]$metaByName[$nm3] } else { 0 }
            if ($idx -le 1) { continue }          # 0 = 配不上/非法；1 = Loopback，不计
            $seen[$idx] = $true
            $m = if ($meta.ContainsKey($idx)) { $meta[$idx] } else { $null }
            $recvTotal = $null; $sentTotal = $null
            try { if ($null -ne $s.ReceivedBytes) { $recvTotal = [double]$s.ReceivedBytes } } catch { }
            try { if ($null -ne $s.SentBytes) { $sentTotal = [double]$s.SentBytes } } catch { }
            if ($null -eq $recvTotal -and $null -eq $sentTotal) { continue }
            $recvBps = $null; $sentBps = $null
            $status = 'unknown'
            $linkSpeed = ''
            if ($m) {
                try { $status = [string]$m.Status } catch { }
                try { $linkSpeed = ([string]$m.LinkSpeed).Trim() } catch { }
            }
            if ($recvTotal -ge 0 -and $sentTotal -ge 0) {
                $old = if ($prev.ContainsKey($idx)) { $prev[$idx] } else { $null }
                if ($old) {
                    $dt = if ($wall) { ($now - $wall).TotalSeconds } else { 0.0 }
                    if ($dt -gt 0.2) {
                        $dr = $recvTotal - [double]$old.recv
                        $ds = $sentTotal - [double]$old.sent
                        if ($dr -ge 0 -and $ds -ge 0) {
                            $recvBps = [math]::Round($dr / $dt, 0)
                            $sentBps = [math]::Round($ds / $dt, 0)
                            # 2.2.31：物理上限校验。高速流量时计数器会跳变（驱动批量更新/重置恢复），
                            # 差分把跳变当增量 → 出现 793 MB/s 这种超过链路速度 11 倍的荒谬值。
                            # 任何速率超过链路速度 1.5 倍即为不可能，丢弃该秒并重置基线。
                            $cap = (Get-NetLinkCapBps $linkSpeed) * 1.5
                            if ($cap -gt 0 -and ($recvBps -gt $cap -or $sentBps -gt $cap)) {
                                if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
                                    Write-AppLog ("网卡速率超链路上限已丢弃: $nm3 recv=$recvBps sent=$sentBps cap=$([math]::Round($cap,0))") 'WARN'
                                }
                                $recvBps = $null
                                $sentBps = $null
                                $prev.Remove($idx)
                            }
                        } else {
                            # 计数器回退 = 网卡重连或驱动重置：这一秒不报速率，重置基线
                            $prev.Remove($idx)
                        }
                    }
                }
                if (-not $old -or -not $prev.ContainsKey($idx)) {
                    $prev[$idx] = @{ recv = $recvTotal; sent = $sentTotal }
                }
            }
            $ifs += @{
                ifIndex  = $idx
                name     = if ($m) { [string]$m.Name } else { [string]$s.Name }
                desc     = if ($m) { [string]$m.InterfaceDescription } else { [string]$s.InterfaceDescription }
                kind     = Get-NetKind $m
                status   = $status
                linkSpeed= $linkSpeed
                recvBps  = $recvBps
                sentBps  = $sentBps
                recvTotal= $recvTotal
                sentTotal= $sentTotal
            }
            # ---- 诊断行（2.2.33 · P1）：利用率窗口 + 错包/丢包 delta，全部零 WMI 成本 ----
            if ($diagCoreLoaded -and $Ctl.diag) {
                $linkBps = 0.0
                try { $linkBps = ConvertTo-NetDiagLinkBps $linkSpeed } catch { }
                $util = $null
                try { $util = Update-NetDiagWindow $diagWin $idx $recvBps $sentBps $linkBps } catch { }
                # 错包/丢包：$s 上就有 4 个累计字段，delta 与 CIM 同一套纪律（回退→null）
                $cur4 = @{ rd = $null; sd = $null; re = $null; se = $null }
                try { if ($null -ne $s.ReceivedDiscardedPackets) { $cur4.rd = [double]$s.ReceivedDiscardedPackets } } catch { }
                try { if ($null -ne $s.OutboundDiscardedPackets) { $cur4.sd = [double]$s.OutboundDiscardedPackets } } catch { }
                try { if ($null -ne $s.ReceivedPacketErrors) { $cur4.re = [double]$s.ReceivedPacketErrors } } catch { }
                try { if ($null -ne $s.OutboundPacketErrors) { $cur4.se = [double]$s.OutboundPacketErrors } } catch { }
                $d4 = @{ recvDiscard = $null; sentDiscard = $null; recvErr = $null; sentErr = $null }
                if ($diagErrBase.ContainsKey($idx)) {
                    $pb = $diagErrBase[$idx]
                    $pairMap = @{ rd = 'recvDiscard'; sd = 'sentDiscard'; re = 'recvErr'; se = 'sentErr' }
                    foreach ($k in 'rd', 'sd', 're', 'se') {
                        if ($null -ne $cur4[$k] -and $null -ne $pb[$k] -and $cur4[$k] -ge $pb[$k]) {
                            $d4[$pairMap[$k]] = ($cur4[$k] - $pb[$k])
                        }
                    }
                }
                $diagErrBase[$idx] = $cur4
                $diagIfs += @{
                    ifIndex     = $idx
                    name        = if ($m) { [string]$m.Name } else { [string]$s.Name }
                    kind        = Get-NetKind $m
                    status      = $status
                    mtu         = $null
                    linkSpeedBps= $linkBps
                    utilPct     = if ($util) { $util.utilPct } else { $null }
                    utilPeak    = if ($util) { $util.utilPeak } else { $null }
                    utilAvg     = if ($util) { $util.utilAvg } else { $null }
                    over70      = if ($util) { $util.over70 } else { $null }
                    over85      = if ($util) { $util.over85 } else { $null }
                    recvBps     = $recvBps
                    sentBps     = $sentBps
                    recvDiscard = $d4.recvDiscard
                    sentDiscard = $d4.sentDiscard
                    recvErr     = $d4.recvErr
                    sentErr     = $d4.sentErr
                }
            }
        }
        foreach ($gone in @($prev.Keys | Where-Object { -not $seen.ContainsKey($_) })) { [void]$prev.Remove($gone) }
        # 消失的网卡：窗口与错包基线一并清掉（重连后从零开始，峰值不跨口径）
        foreach ($gone in @($diagWin.Keys | Where-Object { -not $seen.ContainsKey($_) })) {
            [void]$diagWin.Remove($gone)
            [void]$diagErrBase.Remove($gone)
        }
        $wall = $now
        # ---- CIM 轮转（2.2.33 · P1）：每 3 秒查一类，错峰控制单 tick ≤400ms ----
        # TCPv4 = 速率型（Persec，直接比值）；Diagnostics / Drop = 累计型（delta）。
        # 首轮无基线 → delta 为 null（前端如实显示待采样，不填 0）。
        if ($diagCoreLoaded -and $Ctl.diag) {
            $diagTick++
            if (($diagTick % 3) -eq 0) {
                $cls = $diagClasses[[int](($diagTick / 3) % 3)]
                try {
                    if ($cls -eq 'tcpv4') {
                        $o = Get-CimInstance Win32_PerfFormattedData_Tcpip_TCPv4 -ErrorAction Stop | Select-Object -First 1
                        $rt = Get-NetDiagDelta $diagCim 'retrans' ([double]$o.SegmentsRetransmittedPersec)
                        $st = Get-NetDiagDelta $diagCim 'sent' ([double]$o.SegmentsSentPersec)
                        if ($null -ne $rt -and $null -ne $st -and $st -gt 0) {
                            $rate = [math]::Round($rt / $st * 100.0, 2)
                            # 超物理上限（>100%）= 采样窗口错位的伪值，拦截不显示（2.2.31 纪律）
                            $diagHost.retransRate = if ($rate -ge 0 -and $rate -le 100) { $rate } else { $null }
                        } else {
                            $diagHost.retransRate = $null
                        }
                    } elseif ($cls -eq 'diag') {
                        $o = Get-CimInstance Win32_PerfFormattedData_TCPIPCounters_TCPIPPerformanceDiagnostics -ErrorAction Stop | Select-Object -First 1
                        $diagHost.tcpTimeoutsDelta = Get-NetDiagDelta $diagCim 'timeouts' ([double]$o.TCPtimeouts)
                        $diagHost.tcpTimeoutsTotal = [double]$o.TCPtimeouts
                        $diagHost.lossRecoveryDelta = Get-NetDiagDelta $diagCim 'loss' ([double]$o.TCPlossrecoveryepisodes)
                    } elseif ($cls -eq 'drop') {
                        $o = Get-CimInstance Win32_PerfFormattedData_TCPIPCounters_TCPIPTransportLayerPacketDropCounters -ErrorAction Stop | Select-Object -First 1
                        $diagHost.dupSegDelta = Get-NetDiagDelta $diagCim 'dup' ([double]$o.InetDiscardDuplicateSegment)
                        $diagHost.closedWinDelta = Get-NetDiagDelta $diagCim 'closedwin' ([double]$o.InetDiscardClosedWindow)
                        $diagHost.outsideWinDelta = Get-NetDiagDelta $diagCim 'outsidewin' ([double]$o.InetDiscardOutsideWindow)
                    }
                } catch { }
            }
        }
        # 跨 runspace 纪律（2.2.1）：样本一律序列化成 JSON 字符串入队，宿主 ConvertFrom-Json 还原。
        # 嵌套集合/字典对象跨 runspace 枚举会抛「Argument types do not match」，且装有 [ordered]
        # 字典的 List[object] 连宿主侧 @() 枚举都会炸（metrics 采样器只传标量所以没踩到）。
        $diagPayload = $null
        if ($diagCoreLoaded -and $Ctl.diag -and $diagIfs.Count -gt 0) {
            $diagPayload = @{ ifs = $diagIfs; host = $diagHost }
        }
        $payload = @{
            at   = $now.ToString('yyyy-MM-dd HH:mm:ss')
            ifs  = $ifs
            conns= $conns
            connTruncated = ($conns.Count -ge 100)
            diag = $diagPayload
        }
        [void]$Queue.Enqueue(($payload | ConvertTo-Json -Depth 6 -Compress))
    } catch {
        # 任何一次异常都不许弄死采样线程：丢这一秒，下秒重来
    }
    # 2.2.3：停止检测按 100ms 粒度——直接 Sleep 1000 会让关闭最多白等 1 秒
    for ($si = 0; $si -lt 10; $si++) {
        if ($Ctl -and $Ctl.stop) { break }
        Start-Sleep -Milliseconds 100
    }
}
'@

# ---------- 持久化存储（2.2.15 · F1：读/折/写已抽到 net-store.ps1，宿主与代理共用） ----------
# NetTrafficDir / NetDaysPath / NetDays / NetMonths / NetMeta / NetKeepDays 的声明只在 net-store.ps1，
# 这里不能再写 `= @{}`，否则会把刚载入的数据清空。
$script:NetDayAcc = @{}          # 今天未落盘的增量：ifIndex -> @{ r; s }
$script:NetDayKey = ''           # 正在累加的日期
$script:NetLastTotals = @{}      # ifIndex -> @{ r; s } 上一次计数器快照（求增量用）
$script:NetLastFlush = $null
$script:NetUiRates = $null       # @{ recv; sent; at } 物理接口合计速率快照（浮窗 / 托盘用）
$script:NetTray = $null          # 托盘图标（tooltip 显示网速，balloon 弹告警）
$script:NetAlertedDay = ''       # 本日已告警标记（每日最多提醒一次）
$script:NetAlertedMonth = ''     # 本月已告警标记
$script:NetAlertedIf = @{}       # 'yyyy-MM-dd|接口名' -> $true（按接口每日阈值，每天一次）
$script:NetAlertStatePath = $null  # 告警状态文件：重启后不重复轰炸（2.2.9）
$script:NetIpOwner = @{}         # 本地 IP -> @{ idx; name }（连接级接口归因，2.2.10）
$script:NetIpOwnerAt = $null     # 上面这张表的刷新时间（10 秒节流）
$script:NetDiagLatest = $null    # 诊断最新快照（2.2.33 · P1，来自采样 payload 的 diag 节点）

# Convert-NetDayNode / Compress-NetExpiredDays 实体在 net-store.ps1（2.2.15 · F1），这里直接调用。


# 保留天数（2.2.9 · 批次 C）：配置 netKeepDays 是唯一来源；缺键 / 越界一律回落 400。
function Get-NetKeepDays {
    $n = 0
    try { $n = [int]$script:Cfg.netKeepDays } catch { }
    if ($n -lt 30 -or $n -gt 3650) { $n = 400 }
    return $n
}

# 总量口径（2.2.14 批次 B）：physical（默认）只算 Wi-Fi / 以太网；all 含 VPN / 虚拟网卡。
# 这是「展示口径」开关，不做任何自动去重：VPN 双计仍然存在，只是用户选择要不要看进合计。
function Get-NetTotalScope {
    $s = 'physical'
    try { $s = ([string]$script:Cfg.netTotalScope).ToLowerInvariant() } catch { }
    if ($s -ne 'all') { $s = 'physical' }
    return $s
}
function Test-NetScopeInterface([string]$Kind) {
    if ((Get-NetTotalScope) -eq 'all') { return $true }
    return ($Kind -eq 'wifi' -or $Kind -eq 'ethernet')
}
function Set-NetTotalScope([string]$Scope) {
    if ($Scope -notin @('physical', 'all')) { return }
    if ($script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
}

# 改小保留天数时立即裁剪并回写，不等下次启动（否则旧数据会继续留在盘上）。
# 折叠实体在 net-store.ps1（2.2.15 · F1），这里只负责读配置与触发落盘。
function Set-NetRetention([int]$Days) {
    if ($Days -lt 30 -or $Days -gt 3650) { return }
    $script:NetKeepDays = $Days
    # 只读边界（2.2.17 · P1）：后台代理在写 days.json，宿主只更新阈值缓存，不抢写盘；
    # 折叠与裁剪由代理按同一配置在它自己的落盘周期里执行。
    if ($script:NetReadOnly) { return }
    if (-not $script:NetLoaded -or -not $script:NetDaysPath) { return }
    try {
        $folded = Compress-NetExpiredDays -Days $Days
        if ($folded -gt 0) { Save-NetDays }
    } catch {
        Write-AppLog ('网络历史裁剪失败: ' + $_.Exception.Message) 'WARN'
    }
}

# 告警状态落盘（2.2.9）：重启后同一天 / 同一月不重复提醒；只保留今天的按接口记录。
function Save-NetAlertState {
    if (-not $script:NetAlertStatePath) { return }
    try {
        $todayKey = (Get-Date).ToString('yyyy-MM-dd')
        $ifs = [ordered]@{}
        foreach ($k in @($script:NetAlertedIf.Keys)) {
            if ($k.StartsWith($todayKey + '|')) { $ifs[[string]$k] = $true }
        }
        $doc = [ordered]@{ day = $script:NetAlertedDay; month = $script:NetAlertedMonth; ifs = $ifs }
        $json = $doc | ConvertTo-Json -Depth 3 -Compress
        $tmp = $script:NetAlertStatePath + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $script:NetAlertStatePath -Force
    } catch {
        Write-AppLog ('告警状态落盘失败: ' + $_.Exception.Message) 'WARN'
    }
}

# 手动清除提醒记录：达到阈值会重新提醒（不会改阈值本身）。
function Reset-NetAlertState {
    $script:NetAlertedDay = ''
    $script:NetAlertedMonth = ''
    $script:NetAlertedIf = @{}
    Save-NetAlertState
}

# 某接口某天的累计（已落盘 + 今天未落盘的增量）；接口名对不上返回 $null。
function Get-NetIfDaySum([string]$IfName, [string]$DayKey) {
    $idx = -1
    foreach ($k in $script:NetMeta.Keys) {
        if ([string]$script:NetMeta[$k].name -eq $IfName) { $idx = [int]$k; break }
    }
    if ($idx -lt 0) { return $null }
    $r = 0.0; $s = 0.0
    if ($script:NetDays.ContainsKey($DayKey) -and $script:NetDays[$DayKey].ContainsKey($idx)) {
        $r += [double]$script:NetDays[$DayKey][$idx].r
        $s += [double]$script:NetDays[$DayKey][$idx].s
    }
    if ($DayKey -eq $script:NetDayKey -and $script:NetDayAcc.ContainsKey($idx)) {
        $r += [double]$script:NetDayAcc[$idx].r
        $s += [double]$script:NetDayAcc[$idx].s
    }
    return @{ recv = [math]::Round($r, 0); sent = [math]::Round($s, 0) }
}

# ---------- 连接级接口归因（2.2.10 · 批次 D） ----------
# 只做「本地地址 → 网卡」映射：每条连接标注走的是哪块接口（物理 / 虚拟），不折算字节。
# UDP 绑定 0.0.0.0 / :: 等通配地址时无法归因，如实留空（界面显示「—」），不猜。
function Update-NetIpOwner {
    # 地址变更很慢：10 秒刷新一次，避免 1 Hz 定时器里反复走 CIM
    if ($script:NetIpOwnerAt -and ((Get-Date) - $script:NetIpOwnerAt).TotalSeconds -lt 10) { return }
    $script:NetIpOwnerAt = Get-Date
    $h = @{}
    try {
        foreach ($a in @(Get-NetIPAddress -ErrorAction SilentlyContinue)) {
            try {
                $idx = [int]$a.InterfaceIndex
                if ($idx -le 1) { continue }
                $ip = ([string]$a.IPAddress) -replace '%.*$', ''
                if (-not $ip) { continue }
                $h[$ip] = @{ idx = $idx; name = [string]$a.InterfaceAlias }
            } catch { }
        }
    } catch { }
    # 整轮失败时保留旧表：宁可短暂显示旧归属，也不要把整列打成「—」
    if ($h.Count -gt 0 -or $script:NetIpOwner.Count -eq 0) { $script:NetIpOwner = $h }
}

function Get-NetConnIfOwner([string]$Addr) {
    $a = ([string]$Addr) -replace '%.*$', ''
    if (-not $a -or $a -eq '0.0.0.0' -or $a -eq '::' -or $a -eq '*') { return $null }
    if ($script:NetIpOwner.ContainsKey($a)) { return $script:NetIpOwner[$a] }
    return $null
}

function Add-NetConnAttribution($sample) {
    if (-not $sample -or -not $sample.conns) { return }
    if (@($sample.conns).Count -eq 0) { return }
    Update-NetIpOwner
    foreach ($c in @($sample.conns)) {
        $own = Get-NetConnIfOwner ([string]$c.la)
        if (-not $own) { continue }
        $nm = [string]$own.name
        $kind = 'other'
        if ($script:NetMeta.ContainsKey($own.idx)) {
            $nm = [string]$script:NetMeta[$own.idx].name
            $kind = [string]$script:NetMeta[$own.idx].kind
        }
        try {
            $c | Add-Member -NotePropertyName li -NotePropertyValue ([int]$own.idx) -Force
            $c | Add-Member -NotePropertyName ln -NotePropertyValue $nm -Force
            $c | Add-Member -NotePropertyName lk -NotePropertyValue $kind -Force
        } catch { }
    }
}

function Initialize-NetPersistence {
    if ($script:NetLoaded) { return }
    $script:NetLoaded = $true
    $script:NetTrafficDir = Join-Path $script:DataDir 'traffic'
    $script:NetDaysPath = Join-Path $script:NetTrafficDir 'days.json'
    $script:NetAlertStatePath = Join-Path $script:NetTrafficDir 'alert-state.json'
    try {
        if (-not (Test-Path -LiteralPath $script:NetTrafficDir)) {
            New-Item -ItemType Directory -Path $script:NetTrafficDir -Force | Out-Null
        }
    } catch { }
    # 读盘统一走 net-store.ps1（2.2.15 · F1）：宿主与后台代理共用同一套解析，
    # 坏文件留档为 days.bad-<时间戳>.json 并按空历史继续，绝不阻塞启动（2.2.17 · P1 抗损）。
    try { [void](Import-NetDaysFile) } catch { Write-AppLog ('网络历史读取失败，按空历史处理: ' + $_.Exception.Message) 'WARN' }
    $script:NetDayKey = (Get-Date).ToString('yyyy-MM-dd')
    # 告警状态（2.2.9）：坏文件当没提醒过——宁可多提醒一次，也不要永远不提醒
    try {
        if ($script:NetAlertStatePath -and (Test-Path -LiteralPath $script:NetAlertStatePath)) {
            $st = Get-Content -LiteralPath $script:NetAlertStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st.day) { $script:NetAlertedDay = [string]$st.day }
            if ($st.month) { $script:NetAlertedMonth = [string]$st.month }
            if ($st.ifs) {
                foreach ($p in $st.ifs.PSObject.Properties) {
                    if ([bool]$p.Value) { $script:NetAlertedIf[[string]$p.Name] = $true }
                }
            }
        }
    } catch {
        Write-AppLog ('告警状态读取失败，按未提醒处理: ' + $_.Exception.Message) 'WARN'
    }
    # 过期清理：日明细按保留期裁剪，但先折成月汇总再删（2.2.14 批次 D）
    # 只读边界（2.2.17 · P1）：此时只读标志可能还没置位（Sync-NetBackground 在其后），
    # 所以再看一眼租约——代理持有新鲜租约时宿主不折不改盘，折叠交给代理落盘时执行。
    try {
        # 保留期缓存值无条件刷新（2.2.18 · P2）：代理持租约时只是「不折叠、不落盘」，
        # 但内存里的 NetKeepDays 仍须跟上配置；否则代理一死宿主接管，保留期会静默退回 400 天。
        $script:NetKeepDays = Get-NetKeepDays
        $canFold = -not $script:NetReadOnly
        if ($canFold -and (Get-Command Test-NetClaimAvailable -ErrorAction SilentlyContinue)) {
            $canFold = Test-NetClaimAvailable 'app'
        }
        if ($canFold) {
            $folded = Compress-NetExpiredDays
            if ($folded -gt 0) { Save-NetDays }
        }
    } catch { }
}

function Add-NetSampleToAccum($sample) {
    # 只读模式（2.2.15 · F2）：后台代理在写 days.json，宿主只渲染不累加
    if ($script:NetReadOnly) { return }
    if (-not $sample -or -not $sample.ifs) { return }
    $dayKey = (Get-Date).ToString('yyyy-MM-dd')
    if ($script:NetDayKey -ne $dayKey) {
        # 跨日：先把旧的一天落稳，再开新账本
        try { Flush-NetStats } catch { }
        $script:NetDayKey = $dayKey
    }
    foreach ($ifi in $sample.ifs) {
        $idx = 0
        try { $idx = [int]$ifi.ifIndex } catch { continue }
        if ($idx -le 1) { continue }
        try { $script:NetMeta[$idx] = @{ name = [string]$ifi.name; kind = [string]$ifi.kind } } catch { }
        if ($null -eq $ifi.recvTotal -and $null -eq $ifi.sentTotal) { continue }
        $r = 0.0; $s = 0.0
        try { if ($null -ne $ifi.recvTotal) { $r = [double]$ifi.recvTotal } } catch { }
        try { if ($null -ne $ifi.sentTotal) { $s = [double]$ifi.sentTotal } } catch { }
        $last = if ($script:NetLastTotals.ContainsKey($idx)) { $script:NetLastTotals[$idx] } else { $null }
        if ($last) {
            $dr = $r - [double]$last.r
            $ds = $s - [double]$last.s
            if ($dr -ge 0 -and $ds -ge 0 -and ($dr -gt 0 -or $ds -gt 0)) {
                if (-not $script:NetDayAcc.ContainsKey($idx)) {
                    $script:NetDayAcc[$idx] = @{ r = 0.0; s = 0.0 }
                }
                $script:NetDayAcc[$idx].r += $dr
                $script:NetDayAcc[$idx].s += $ds
            }
            # 计数器回退：不累计，基线随新值走
        }
        $script:NetLastTotals[$idx] = @{ r = $r; s = $s }
    }
}

function Merge-NetAccIntoDays {
    if ($script:NetDayAcc.Count -eq 0) { return }
    if (-not $script:NetDays.ContainsKey($script:NetDayKey)) {
        $script:NetDays[$script:NetDayKey] = @{}
    }
    $day = $script:NetDays[$script:NetDayKey]
    foreach ($idx in $script:NetDayAcc.Keys) {
        $a = $script:NetDayAcc[$idx]
        if (-not $day.ContainsKey($idx)) { $day[$idx] = @{ r = 0.0; s = 0.0 } }
        $day[$idx].r += [double]$a.r
        $day[$idx].s += [double]$a.s
    }
    $script:NetDayAcc = @{}
}

# 兼容壳：实体在 net-store.ps1（2.2.15 · F1）。旧调用点保持不动，避免一次性改爆。
function Save-NetDays {
    return (Save-NetDaysFile)
}

function Flush-NetStats {
    Merge-NetAccIntoDays
    Save-NetDays
    $script:NetLastFlush = Get-Date
}

# ---------- 汇总快照（下发界面） ----------
# 统计区间（2.2.15 · G）：配置 netRange 是唯一来源；custom 越界/顺序颠倒/超 365 天 → 回退近 30 天。
function Get-NetRangeBounds {
    $mode = 'last30'; $from = ''; $to = ''
    try {
        $mode = [string]$script:Cfg.netRange.mode
        $from = [string]$script:Cfg.netRange.from
        $to = [string]$script:Cfg.netRange.to
    } catch { }
    if ($mode -notin @('last7', 'last30', 'thisMonth', 'last90', 'custom')) { $mode = 'last30' }
    $today = (Get-Date).Date
    $todayKey = $today.ToString('yyyy-MM-dd')
    switch ($mode) {
        'last7'     { $from = $today.AddDays(-6).ToString('yyyy-MM-dd'); $to = $todayKey }
        'last90'    { $from = $today.AddDays(-89).ToString('yyyy-MM-dd'); $to = $todayKey }
        'thisMonth' { $from = (Get-Date -Day 1).Date.ToString('yyyy-MM-dd'); $to = $todayKey }
        'custom' {
            $ok = $false
            try {
                $d1 = [datetime]::ParseExact($from, 'yyyy-MM-dd', $null)
                $d2 = [datetime]::ParseExact($to, 'yyyy-MM-dd', $null)
                $ok = ($d1 -le $d2) -and ($d2 -le $today) -and (($d2 - $d1).Days -le 365)
            } catch { }
            if (-not $ok) {
                Write-AppLog ('统计区间非法（' + $from + ' → ' + $to + '），已回退近 30 天') 'WARN'
                $mode = 'last30'
                $from = $today.AddDays(-29).ToString('yyyy-MM-dd'); $to = $todayKey
            }
        }
        default {
            $mode = 'last30'
            $from = $today.AddDays(-29).ToString('yyyy-MM-dd'); $to = $todayKey
        }
    }
    return @{ mode = $mode; from = $from; to = $to }
}

# 区间聚合（2.2.15 · G）：唯一的求和口径，Get-NetDaySum / Get-NetMonthSum 都走这里。
# 规则：只累加有日明细的天；某月整月都在区间内且有月汇总 → 用月汇总精确补齐。
# partial 语义（2.2.17 · P1 修正）：只标「该月存在月汇总（当月有流量、明细已折叠）但无法整月使用」；
# 既无日明细也无月汇总的天是本来就没有记录（新装 / 无流量），不算 partial，不按天数折算。
function Get-NetAggregate {
    param([string]$From, [string]$To, [string]$IfName = '')
    $filterIdx = 0
    $effName = ''
    if ($IfName) {
        foreach ($k in $script:NetMeta.Keys) {
            if ([string]$script:NetMeta[$k].name -eq $IfName) { $filterIdx = [int]$k; $effName = $IfName; break }
        }
    }
    $zero = @{ recv = 0; sent = 0; partial = $true; daysCovered = 0; firstDetail = ''; ifIndex = $filterIdx; ifName = $effName }
    try {
        $startDate = [datetime]::ParseExact($From, 'yyyy-MM-dd', $null)
        $endDate = [datetime]::ParseExact($To, 'yyyy-MM-dd', $null)
    } catch { return $zero }
    if ($endDate -lt $startDate) { return $zero }
    $r = 0.0; $s = 0.0
    $daysCovered = 0
    $firstDetail = ''
    $missingMonths = @{}
    $cur = $startDate
    $guard = 0
    while ($cur -le $endDate -and $guard -lt 400) {
        $guard++
        $key = $cur.ToString('yyyy-MM-dd')
        $has = $false
        $node = $script:NetDays[$key]
        if ($node) {
            foreach ($idx in $node.Keys) {
                if ($filterIdx -gt 0 -and $idx -ne $filterIdx) { continue }
                if ($filterIdx -le 0) {
                    $kind = if ($script:NetMeta.ContainsKey($idx)) { $script:NetMeta[$idx].kind } else { 'other' }
                    if (-not (Test-NetScopeInterface $kind)) { continue }
                }
                $r += [double]$node[$idx].r
                $s += [double]$node[$idx].s
                $has = $true
            }
        }
        if ($key -eq $script:NetDayKey -and $script:NetDayAcc.Count -gt 0) {
            foreach ($idx in $script:NetDayAcc.Keys) {
                if ($filterIdx -gt 0 -and $idx -ne $filterIdx) { continue }
                if ($filterIdx -le 0) {
                    $kind = if ($script:NetMeta.ContainsKey($idx)) { $script:NetMeta[$idx].kind } else { 'other' }
                    if (-not (Test-NetScopeInterface $kind)) { continue }
                }
                $r += [double]$script:NetDayAcc[$idx].r
                $s += [double]$script:NetDayAcc[$idx].s
                $has = $true
            }
        }
        if ($has) {
            $daysCovered++
            if (-not $firstDetail) { $firstDetail = $key }
        } else {
            $missingMonths[$key.Substring(0, 7)] = $true
        }
        $cur = $cur.AddDays(1)
    }
    # 月汇总补齐：只有「整月都落在区间内」且确实有该月汇总时才用（2.2.17 · P1 partial 语义）。
    # 该月没有月汇总 = 本来就没有记录，如实跳过；有汇总但整月不在区间内 → 无法取用，标 partial。
    $partial = $false
    foreach ($mk in @($missingMonths.Keys)) {
        if (-not $script:NetMonths.ContainsKey($mk)) { continue }
        $mStart = $null
        try { $mStart = [datetime]::ParseExact($mk + '-01', 'yyyy-MM-dd', $null) } catch { }
        if (-not $mStart) { $partial = $true; continue }
        $mEnd = $mStart.AddMonths(1).AddDays(-1)
        if ($mStart -ge $startDate -and $mEnd -le $endDate) {
            foreach ($idx in $script:NetMonths[$mk].Keys) {
                if ($filterIdx -gt 0 -and $idx -ne $filterIdx) { continue }
                if ($filterIdx -le 0) {
                    $kind = if ($script:NetMeta.ContainsKey($idx)) { $script:NetMeta[$idx].kind } else { 'other' }
                    if (-not (Test-NetScopeInterface $kind)) { continue }
                }
                $r += [double]$script:NetMonths[$mk][$idx].r
                $s += [double]$script:NetMonths[$mk][$idx].s
            }
        } else {
            $partial = $true
        }
    }
    return @{
        recv        = [math]::Round($r, 0)
        sent        = [math]::Round($s, 0)
        partial     = $partial
        daysCovered = $daysCovered
        firstDetail = $firstDetail
        ifIndex     = $filterIdx
        ifName      = $effName
    }
}

# 兼容签名：单日 = 区间聚合的一天（内部统一走 Get-NetAggregate）
function Get-NetDaySum([string]$DayKey, [int]$IfIndex = 0) {
    # 注意：PowerShell 变量名大小写不敏感——参数与局部变量不能用 $Day/$day 这种只差大小写的组合，
    # 否则赋值会覆盖参数本身（2.2.1 自检抓出的真实 bug：今日/本月永远算出 0）。
    $ifName = ''
    if ($IfIndex -gt 0 -and $script:NetMeta.ContainsKey($IfIndex)) { $ifName = [string]$script:NetMeta[$IfIndex].name }
    $agg = Get-NetAggregate $DayKey $DayKey $ifName
    return @{ recv = $agg.recv; sent = $agg.sent }
}

# 某月合计：1 日到月底（当月截到今天），同样走 Get-NetAggregate
function Get-NetMonthSum([string]$MonthKey, [int]$IfIndex = 0) {
    $first = $MonthKey + '-01'
    try { $d1 = [datetime]::ParseExact($first, 'yyyy-MM-dd', $null) } catch { return @{ recv = 0; sent = 0 } }
    $lastDate = $d1.AddMonths(1).AddDays(-1)
    $today = (Get-Date).Date
    if ($lastDate -gt $today) { $lastDate = $today }
    if ($lastDate -lt $d1) { return @{ recv = 0; sent = 0 } }
    $ifName = ''
    if ($IfIndex -gt 0 -and $script:NetMeta.ContainsKey($IfIndex)) { $ifName = [string]$script:NetMeta[$IfIndex].name }
    $agg = Get-NetAggregate $d1.ToString('yyyy-MM-dd') $lastDate.ToString('yyyy-MM-dd') $ifName
    return @{ recv = $agg.recv; sent = $agg.sent }
}

function Get-NetTotalsSnapshot {
    # 区间 / 接口筛选 / 后台状态（2.2.15）：三者都以宿主配置为准，前端只渲染
    $ifSaved = ''
    try { $ifSaved = [string]$script:Cfg.netIfFilter } catch { }
    $bounds = Get-NetRangeBounds
    $agg = Get-NetAggregate $bounds.from $bounds.to $ifSaved
    $today = Get-NetDaySum $script:NetDayKey $agg.ifIndex
    $monthKey = (Get-Date).ToString('yyyy-MM')
    $month = Get-NetMonthSum $monthKey $agg.ifIndex
    # 近 30 天（含今天未完的这一天）与近 12 个月；今天/本月已含未落盘增量
    $daysArr = New-Object System.Collections.Generic.List[object]
    for ($i = 29; $i -ge 0; $i--) {
        $d = (Get-Date).Date.AddDays(-$i).ToString('yyyy-MM-dd')
        $sum = Get-NetDaySum $d $agg.ifIndex
        [void]$daysArr.Add(@{ d = $d; recv = $sum.recv; sent = $sum.sent })
    }
    $monthsArr = New-Object System.Collections.Generic.List[object]
    $base = Get-Date -Day 1
    for ($i = 11; $i -ge 0; $i--) {
        $m = $base.AddMonths(-$i).ToString('yyyy-MM')
        $msum = Get-NetMonthSum $m $agg.ifIndex
        [void]$monthsArr.Add(@{ m = $m; recv = $msum.recv; sent = $msum.sent })
    }
    # 按接口日明细（近 30 天，含今天未落盘增量）：历史导出用（2.2.8 批次 B）。
    # 结构 date -> ifIndex -> {r,s}，与 days.json 的日节点同构；只输出有数据的日期，体积恒小。
    $ifDays = [ordered]@{}
    for ($i = 29; $i -ge 0; $i--) {
        $dk = (Get-Date).Date.AddDays(-$i).ToString('yyyy-MM-dd')
        $node = [ordered]@{}
        if ($script:NetDays.ContainsKey($dk)) {
            foreach ($idx in $script:NetDays[$dk].Keys) {
                $node[[string]$idx] = @{
                    r = [math]::Round([double]$script:NetDays[$dk][$idx].r, 0)
                    s = [math]::Round([double]$script:NetDays[$dk][$idx].s, 0)
                }
            }
        }
        if ($dk -eq $script:NetDayKey -and $script:NetDayAcc.Count -gt 0) {
            foreach ($idx in $script:NetDayAcc.Keys) {
                $k2 = [string]$idx
                $accR = [math]::Round([double]$script:NetDayAcc[$idx].r, 0)
                $accS = [math]::Round([double]$script:NetDayAcc[$idx].s, 0)
                if ($node.Contains($k2)) {
                    $node[$k2] = @{ r = [double]$node[$k2].r + $accR; s = [double]$node[$k2].s + $accS }
                } else {
                    $node[$k2] = @{ r = $accR; s = $accS }
                }
            }
        }
        if ($node.Count -gt 0) { $ifDays[$dk] = $node }
    }
    $metaOut = [ordered]@{}
    foreach ($idx in $script:NetMeta.Keys) {
        $metaOut[[string]$idx] = @{ name = $script:NetMeta[$idx].name; kind = $script:NetMeta[$idx].kind }
    }
    return @{
        today = $today
        month = $month
        days  = $daysArr
        months= $monthsArr
        ifDays= $ifDays
        meta  = $metaOut
        scope = Get-NetTotalScope
        range = @{
            mode        = $bounds.mode
            from        = $bounds.from
            to          = $bounds.to
            recv        = $agg.recv
            sent        = $agg.sent
            partial     = $agg.partial
            daysCovered = $agg.daysCovered
        }
        ifFilter      = $agg.ifName
        ifFilterSaved = $ifSaved
        agent         = $(if (Get-Command Get-NetAgentStatus -ErrorAction SilentlyContinue) { Get-NetAgentStatus } else { $null })
    }
}

function Send-NetTotals {
    Send-ToUi @{ type = 'netTotals'; totals = (Get-NetTotalsSnapshot) }
}

# ---------- 浮窗 / 托盘用的速率快照 ----------
# 物理接口合计；超过 5 秒没更新就视为失效（返回 $null → 界面显示 N/A，不拿旧数冒充实时）
function Get-NetUiRates {
    $u = $script:NetUiRates
    if (-not $u -or -not $u.at) { return $null }
    try { if (((Get-Date) - $u.at).TotalSeconds -gt 5) { return $null } } catch { }
    return @{ recv = [double]$u.recv; sent = [double]$u.sent }
}

function Update-NetUiRatesFromSample($sample) {
    if (-not $sample -or -not $sample.ifs) { return }
    $rr = 0.0; $ss = 0.0; $any = $false
    foreach ($ifi in $sample.ifs) {
        $idx = 0
        try { $idx = [int]$ifi.ifIndex } catch { }
        $kind = if ($script:NetMeta.ContainsKey($idx)) { [string]$script:NetMeta[$idx].kind } else { [string]$ifi.kind }
        if (-not (Test-NetScopeInterface $kind)) { continue }
        if ($null -ne $ifi.recvBps) { $rr += [double]$ifi.recvBps; $any = $true }
        if ($null -ne $ifi.sentBps) { $ss += [double]$ifi.sentBps }
    }
    if (-not $any) { return }
    $script:NetUiRates = @{ recv = $rr; sent = $ss; at = Get-Date }
    Update-NetTray $rr $ss
}

# ---------- 诊断消息（2.2.33 · P1）----------
# 合并 runspace 的 diag 节点与低频线程快照，补 missing 原因码与 state，1 Hz 推给网络页。
# 口径：拿不到的字段保持 null（UI 显示「—」），绝不填 0。
function Send-NetDiag {
    if (-not $script:NetDiagLatest) { return }
    $lf = $script:NetDiagLF
    $ifsOut = @()
    foreach ($ifi in @($script:NetDiagLatest.ifs)) {
        $mtu = $null
        try {
            if ($lf -and $lf.mtu) {
                $p = $lf.mtu.PSObject.Properties[[string]$ifi.ifIndex]
                if ($p) { $mtu = [int]$p.Value }
            }
        } catch { }
        $ifsOut += @{
            ifIndex     = $ifi.ifIndex
            name        = $ifi.name
            kind        = $ifi.kind
            status      = $ifi.status
            mtu         = $mtu
            linkSpeedBps= $ifi.linkSpeedBps
            utilPct     = $ifi.utilPct
            utilPeak    = $ifi.utilPeak
            utilAvg     = $ifi.utilAvg
            over70      = $ifi.over70
            over85      = $ifi.over85
            recvBps     = $ifi.recvBps
            sentBps     = $ifi.sentBps
            recvDiscard = $ifi.recvDiscard
            sentDiscard = $ifi.sentDiscard
            recvErr     = $ifi.recvErr
            sentErr     = $ifi.sentErr
        }
    }
    $h = $script:NetDiagLatest.host
    $hostOut = @{
        retransRate        = $h.retransRate
        tcpTimeoutsDelta   = $h.tcpTimeoutsDelta
        tcpTimeoutsTotal   = $h.tcpTimeoutsTotal
        lossRecoveryDelta  = $h.lossRecoveryDelta
        dupSegDelta        = $h.dupSegDelta
        closedWinDelta     = $h.closedWinDelta
        outsideWinDelta    = $h.outsideWinDelta
        dpcPerCpu          = @()
        interruptsPerCpu   = @()
        qosDropped         = $null
        lowResRecv         = $null
    }
    try {
        if ($lf) {
            $hostOut.dpcPerCpu = @($lf.dpcPerCpu)
            $hostOut.interruptsPerCpu = @($lf.interruptsPerCpu)
            $hostOut.qosDropped = $lf.qosDropped
            $hostOut.lowResRecv = $lf.lowResRecv
        }
    } catch { }
    # missing 原因码（UI 走 i18n 映射，不用自由文本）
    $codeMap = @{
        retransRate       = 'retrans'
        tcpTimeoutsDelta  = 'tcpTimeouts'
        lossRecoveryDelta = 'lossRecovery'
        dupSegDelta       = 'dupSeg'
        closedWinDelta    = 'closedWin'
        outsideWinDelta   = 'outsideWin'
    }
    $missing = @()
    foreach ($k in $codeMap.Keys) {
        if ($null -eq $hostOut[$k]) { $missing += $codeMap[$k] }
    }
    if ($null -eq $hostOut.qosDropped) { $missing += 'qosDropped' }
    if ($null -eq $hostOut.lowResRecv) { $missing += 'lowRes' }
    if (@($hostOut.dpcPerCpu).Count -eq 0) { $missing += 'dpc' }
    $lfHasMtu = $false
    try { if ($lf -and $lf.mtu -and @($lf.mtu.PSObject.Properties).Count -gt 0) { $lfHasMtu = $true } } catch { }
    if (-not $lfHasMtu) { $missing += 'mtu' }
    $st = if ($missing.Count -gt 0) { 'partial' } else { 'ok' }
    Send-ToUi @{
        type    = 'netDiag'
        at      = $script:NetDiagLatest.at
        ifs     = $ifsOut
        host    = $hostOut
        state   = $st
        missing = $missing
        window  = @{ points = 300; seconds = 300 }
    }
}

# ---------- 托盘图标 ----------
function Format-NetRateText([double]$Bps) {
    if ($Bps -ge 1MB) { return ('{0:0.0} MB/s' -f ($Bps / 1MB)) }
    if ($Bps -ge 1KB) { return ('{0:0.0} KB/s' -f ($Bps / 1KB)) }
    return ('{0:0} B/s' -f $Bps)
}

# ---------- 收起 / 还原（2.2.3）----------
# 隐藏用 PcTrayWindow（定义在 90-Main：网络采样器禁止出现 Add-Type）。
# 不能用 Form.ShowInTaskbar：改它就会重建窗口句柄，还原时「窗口闪一下又消失」。
$script:TrayHidden = $false
$script:TrayHomeLocation = $null
$script:TrayHomeState = 'Normal'
$script:TrayRestoreAt = [datetime]::MinValue

# 从托盘还原主窗口（左键单击 / 双击 / 右键菜单共用）。
# 400ms 去抖：双击会触发两次单击 + 一次双击，不能让同一次还原跑三遍。
function Restore-PerfWindowFromTray {
    try {
        $f = $script:MainForm
        if (-not $f) { return }
        $now = Get-Date
        if (($now - $script:TrayRestoreAt).TotalMilliseconds -lt 400) { return }
        $script:TrayRestoreAt = $now
        if ($script:TrayHidden -and (Ensure-PcTrayWindow)) {
            $loc = $script:TrayHomeLocation
            if (-not $loc) { $loc = New-Object System.Drawing.Point(120, 80) }
            [PcTrayWindow]::Show($f.Handle, $loc.X, $loc.Y)
            $f.Opacity = 1
            $script:TrayHidden = $false
            Write-AppLog '窗口已从托盘还原'
        }
        $f.Show()
        $f.WindowState = if ($script:TrayHomeState -eq 'Maximized') { 'Maximized' } else { 'Normal' }
        $f.Activate()
        try { $f.TopMost = $true; $f.TopMost = $false } catch { }
        if (Get-Command Register-PerfHotkeys -ErrorAction SilentlyContinue) {
            try { [void](Register-PerfHotkeys) } catch { }
        }
    } catch { }
}

function Initialize-NetTray {
    if ($script:NetTray) { return }
    try {
        $tray = New-Object System.Windows.Forms.NotifyIcon
        $tray.Visible = $true
        try {
            $ico = Join-Path $script:Root 'assets\app-icon.ico'
            if (Test-Path $ico) { $tray.Icon = New-Object System.Drawing.Icon($ico) }
        } catch { }
        $tray.Text = 'PerfCapture'
        # 右键菜单：收起后这是唯一可见入口，必须能还原与真正退出
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $miShow = New-Object System.Windows.Forms.ToolStripMenuItem('显示主界面')
        $miShow.Add_Click({ Restore-PerfWindowFromTray })
        [void]$menu.Items.Add($miShow)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('退出')
        $miExit.Add_Click({
            $script:ForceExit = $true
            try { if ($script:MainForm) { $script:MainForm.Close() } } catch { }
        })
        [void]$menu.Items.Add($miExit)
        $tray.ContextMenuStrip = $menu
        $tray.Add_MouseClick({
            param($s, $e)
            if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                Restore-PerfWindowFromTray
            }
        })
        # 双击是用户最常用的还原手势，单独挂一次；400ms 去抖会吞掉重复触发
        $tray.Add_MouseDoubleClick({
            param($s, $e)
            if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                Restore-PerfWindowFromTray
            }
        })
        $script:NetTray = $tray
    } catch {
        Write-AppLog ('托盘图标创建失败: ' + $_.Exception.Message) 'WARN'
        $script:NetTray = $null
    }
}

function Update-NetTray([double]$Recv, [double]$Sent) {
    if (-not $script:NetTray) { return }
    try {
        $txt = 'PerfCapture · ↓' + (Format-NetRateText $Recv) + ' ↑' + (Format-NetRateText $Sent)
        if ($script:NetTray.Text -ne $txt) { $script:NetTray.Text = $txt }
    } catch { }
}

function Remove-NetTray {
    if (-not $script:NetTray) { return }
    try { $script:NetTray.Visible = $false; $script:NetTray.Dispose() } catch { }
    $script:NetTray = $null
}

# ---------- 阈值告警 ----------
# 今日/本月（物理接口，收+发）达到配置阈值时提醒；每日/每月各最多一次，重开程序不重复轰炸
function Show-NetAlert([string]$Text) {
    Write-AppLog ('网络流量告警: ' + $Text) 'WARN'
    try {
        if ($script:NetTray) {
            $script:NetTray.BalloonTipTitle = 'PerfCapture · 流量提醒'
            $script:NetTray.BalloonTipText = $Text
            $script:NetTray.ShowBalloonTip(10000)
        }
    } catch { }
    try { if (Get-Command Flash-PerfTaskbar -ErrorAction SilentlyContinue) { Flash-PerfTaskbar } } catch { }
    # webhook（2.2.11）：只在开启且勾选「流量告警」时真正发请求
    if (Get-Command Send-PerfWebhook -ErrorAction SilentlyContinue) {
        try { Send-PerfWebhook 'netAlert' $Text } catch { }
    }
}

function Invoke-NetAlertCheck {
    $dayMB = 0; $monMB = 0
    try { $dayMB = [int]$script:Cfg.netAlertDayMB } catch { }
    try { $monMB = [int]$script:Cfg.netAlertMonthMB } catch { }
    $ifCfg = $null
    try { $ifCfg = $script:Cfg.netAlertIfMB } catch { }
    $hasIf = ($ifCfg -and $ifCfg.Keys -and @($ifCfg.Keys).Count -gt 0)
    if ($dayMB -le 0 -and $monMB -le 0 -and -not $hasIf) { return }
    $dayKey = (Get-Date).ToString('yyyy-MM-dd')
    $monKey = (Get-Date).ToString('yyyy-MM')
    $dirty = $false
    if ($dayMB -gt 0 -and $script:NetAlertedDay -ne $dayKey) {
        $today = Get-NetDaySum $script:NetDayKey
        if ([double]$today.recv + [double]$today.sent -ge ($dayMB * 1MB)) {
            $script:NetAlertedDay = $dayKey
            $dirty = $true
            Show-NetAlert ('今日流量已达 ' + $dayMB + ' MB，注意用量')
        }
    }
    if ($monMB -gt 0 -and $script:NetAlertedMonth -ne $monKey) {
        $msum = Get-NetMonthSum $monKey
        if ([math]::Round([double]$msum.recv + [double]$msum.sent, 0) -ge ($monMB * 1MB)) {
            $script:NetAlertedMonth = $monKey
            $dirty = $true
            Show-NetAlert ('本月流量已达 ' + $monMB + ' MB，注意用量')
        }
    }
    # 按接口每日阈值（2.2.9）：接口名 → MB；0 / 未配置 = 不单独提醒；每接口每天最多一次
    if ($hasIf) {
        foreach ($ifName in @($ifCfg.Keys)) {
            $mb = 0
            try { $mb = [int]$ifCfg[$ifName] } catch { }
            if ($mb -le 0) { continue }
            $ack = $dayKey + '|' + [string]$ifName
            if ($script:NetAlertedIf.ContainsKey($ack)) { continue }
            $sum = Get-NetIfDaySum ([string]$ifName) $dayKey
            if (-not $sum) { continue }
            if (([double]$sum.recv + [double]$sum.sent) -ge ($mb * 1MB)) {
                $script:NetAlertedIf[$ack] = $true
                $dirty = $true
                Show-NetAlert ('接口「' + $ifName + '」今日流量已达 ' + $mb + ' MB，注意用量')
            }
        }
    }
    # 提醒记录落盘：重启后不重复轰炸（手动清除 / 跨日跨月才复位）
    if ($dirty) { Save-NetAlertState }
}

# ---------- 能力表与采样调度 ----------
function Build-NetCaps {
    $script:NetCaps = @{
        net       = $false      # 首个真实样本到达后置 true（Update-NetCapsFromSample）
        running   = $script:NetRunning
        intervalMs= $script:NetIntervalMs
        ringSize  = $script:NetRingSize
        persist   = $script:NetConsumers.ContainsKey('persist')
    }
    return $script:NetCaps
}

function Update-NetCapsFromSample($s) {
    if (-not $script:NetCaps) { Build-NetCaps }
    if ($s -and $s.ifs -and @($s.ifs).Count -gt 0) { $script:NetCaps.net = $true }
}

function Start-NetWorker {
    # 常驻 runspace：网络采样无 C# 编译，同样只创建一次，重启不清基线
    if ($script:NetWorker) { return }
    try {
        if (-not $script:NetQueue) {
            $script:NetQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        }
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript($script:NetSampleScript)
        [void]$ps.AddParameter('Queue', $script:NetQueue)
        [void]$ps.AddParameter('StorePath', (Join-Path $script:Root 'src\app\net-store.ps1'))
        # 诊断纯函数（2.2.33 · P1）：runspace 内 dot-source，与探针共用同一实现
        [void]$ps.AddParameter('DiagCorePath', (Join-Path $script:Root 'src\app\netdiag-core.ps1'))
        if (-not $script:NetCtl) { $script:NetCtl = @{ stop = $false } }
        $script:NetCtl.stop = $false
        $script:NetCtl.reverseDns = [bool]$script:NetReverseDnsWant
        [void]$ps.AddParameter('Ctl', $script:NetCtl)
        $handle = $ps.BeginInvoke()
        $script:NetWorker = @{ PS = $ps; Handle = $handle }
        Write-AppLog '网络采样 runspace 已启动'
    } catch {
        Write-AppLog ('网络采样启动失败: ' + $_.Exception.Message) 'ERROR'
        $script:NetWorker = $null
    }
}

function Stop-NetWorker {
    if (-not $script:NetWorker) { return }
    try {
        if ($script:NetCtl) { $script:NetCtl.stop = $true }
        $w = $script:NetWorker
        # 常规情况下循环在 100ms 内看到 stop 标志；1.2 秒是保护上限（采样偶尔卡在 WMI 调用里）
        $deadline = (Get-Date).AddSeconds(1.2)
        while (-not $w.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
        if (-not $w.Handle.IsCompleted) { try { $w.PS.Stop() } catch { } }
        try { [void]$w.PS.EndInvoke($w.Handle) } catch { }
        try { $w.PS.Dispose() } catch { }
        Write-AppLog '网络采样 runspace 已停止'
    } catch { }
    $script:NetWorker = $null
    # 排空队列，避免下次启动时冒出旧数据
    try {
        $dummy = $null
        while ($script:NetQueue.TryDequeue([ref]$dummy)) { }
    } catch { }
}

# ---------- 宿主计时器：取队列 → 累计/环形缓冲 → 按需推给界面 ----------
function Invoke-NetTick {
    if (-not $script:NetQueue) { return }
    # 写者判定（2.2.15 · F2）：每 5 秒一次；只读时 Update-NetWriterMode 负责每 10 秒重载历史
    try {
        if (-not $script:NetAgentLastCheck -or ((Get-Date) - $script:NetAgentLastCheck).TotalSeconds -ge 5) {
            $script:NetAgentLastCheck = Get-Date
            if (Get-Command Update-NetWriterMode -ErrorAction SilentlyContinue) { Update-NetWriterMode }
        }
    } catch { }
    $wantUi = $script:NetConsumers.ContainsKey('page')
    # 诊断页面门控（2.2.33 · P1）：诊断采样只跟网络页走，绝不随 persist 常驻跑
    try { if ($script:NetCtl) { $script:NetCtl.diag = $wantUi } } catch { }
    $got = $false
    try {
        $raw = $null
        while ($script:NetQueue.TryDequeue([ref]$raw)) {
            $got = $true
            $sample = $null
            try { $sample = $raw | ConvertFrom-Json } catch { continue }
            try {
                if ($sample.PSObject.Properties['diag'] -and $sample.diag) { $script:NetDiagLatest = $sample.diag }
            } catch { }
            Add-NetSampleToAccum $sample
            Add-NetConnAttribution $sample
            Update-NetUiRatesFromSample $sample
            if (-not $script:NetTray) { Initialize-NetTray }
            [void]$script:NetSamples.Add($sample)
            if ($script:NetSamples.Count -gt $script:NetRingSize) {
                [void]$script:NetSamples.RemoveAt(0)
            }
            Update-NetCapsFromSample $sample
            if ($wantUi) { Send-ToUi @{ type = 'netSample'; sample = $sample; caps = $script:NetCaps } }
        }
    } catch {
        Write-AppLog ('网络采样分发失败: ' + $_.Exception.Message) 'WARN'
    }
    if ($got -and -not $script:NetRunning) {
        $script:NetRunning = $true
        if ($wantUi) { Send-NetCaps }
    }
    # 持久化：内存累加，每 FlushSec 秒落盘一次（有增量才写）；落盘后顺手做一次阈值告警检查
    try {
        if ($script:NetDayAcc.Count -gt 0 -and
            ($null -eq $script:NetLastFlush -or ((Get-Date) - $script:NetLastFlush).TotalSeconds -ge $script:NetFlushSec)) {
            Flush-NetStats
            Invoke-NetAlertCheck
            if ($wantUi) { Send-NetTotals }
        }
    } catch { }
    # 应用用量（2.2.25）：1 秒节流由 38-NetAppUsage 自己控制，这里只负责驱动
    try {
        if (Get-Command Update-NetAppUsageTick -ErrorAction SilentlyContinue) { Update-NetAppUsageTick }
    } catch { }
    # 诊断（2.2.33 · P1）：取低频快照 + 1 Hz 推送（页面关闭时 $wantUi 为 false，自动停）
    try {
        if (Get-Command Update-NetDiagLF -ErrorAction SilentlyContinue) { Update-NetDiagLF }
    } catch { }
    # 诊断系统工具（2.2.35 · P2）：异步 runspace 的结果在这里收尾并推 UI
    try {
        if (Get-Command Update-NetDiagToolJob -ErrorAction SilentlyContinue) { Update-NetDiagToolJob }
    } catch { }
    # 连接级深度诊断（2.2.36 · P3）：1 Hz 读 EStats，页面关闭时由 Set-NetConsumer 停掉
    try {
        if (Get-Command Update-NetDiagEStats -ErrorAction SilentlyContinue) { Update-NetDiagEStats }
    } catch { }
    # 吞吐压测（2.2.37 · P4）：1 Hz 取 iperf3 结果并收尾
    try {
        if (Get-Command Update-NetDiagIperfJob -ErrorAction SilentlyContinue) { Update-NetDiagIperfJob }
    } catch { }
    if ($wantUi) {
        try {
            if (Get-Command Send-NetDiag -ErrorAction SilentlyContinue) { Send-NetDiag }
        } catch { }
    }
}

function Send-NetCaps {
    if (-not $script:NetCaps) { Build-NetCaps }
    $script:NetCaps.running = $script:NetRunning
    Send-ToUi @{ type = 'netCaps'; caps = $script:NetCaps }
}

function Start-NetSampler {
    if ($script:NetTimer) { return }
    Initialize-NetPersistence
    Start-NetWorker
    $script:NetTimer = New-Object System.Windows.Forms.Timer
    $script:NetTimer.Interval = 250
    $script:NetTimer.Add_Tick({ Invoke-NetTick })
    $script:NetTimer.Start()
}

function Stop-NetSampler {
    if ($script:NetTimer) {
        try { $script:NetTimer.Stop(); $script:NetTimer.Dispose() } catch { }
        $script:NetTimer = $null
    }
    Stop-NetWorker
    if ($script:NetRunning) {
        $script:NetRunning = $false
        if ($script:NetConsumers.ContainsKey('page')) { Send-NetCaps }
    }
}

# 消费者门控：persist 常驻（程序在跑就累计），page 只决定要不要往界面推
function Set-NetConsumer([string]$Key, [bool]$On) {
    if (-not $Key) { return }
    if ($On) {
        $script:NetConsumers[$Key] = $true
        if (-not $script:NetTimer) { Start-NetSampler }
        if ($Key -eq 'page') {
            Send-NetCaps
            Send-NetTotals
            # 应用用量（2.2.25）：打开页面先推一次状态，随后由 tick 决定是否起会话
            if (Get-Command Send-NetAppUsage -ErrorAction SilentlyContinue) { Send-NetAppUsage }
            # 深度诊断（2.2.36 · P3）：页面重开时把当前状态/连接表补推一次
            if (Get-Command Send-NetDiagEStatsMsg -ErrorAction SilentlyContinue) { Send-NetDiagEStatsMsg }
            # 诊断低频采样（2.2.33 · P1）：随网络页开/关，不随 persist 常驻
            if ($On) {
                if (Get-Command Start-NetDiagLowFreq -ErrorAction SilentlyContinue) { Start-NetDiagLowFreq }
            } else {
                if (Get-Command Stop-NetDiagLowFreq -ErrorAction SilentlyContinue) { Stop-NetDiagLowFreq }
            }
        }
    } else {
        [void]$script:NetConsumers.Remove($Key)
        # 页面离开：深度诊断必须逐连接禁用，避免后台残留采集（2.2.36 · P3）
        if ($Key -eq 'page' -and (Get-Command Stop-NetDiagEStats -ErrorAction SilentlyContinue)) {
            try { Stop-NetDiagEStats -Silent } catch { }
        }
        # 页面离开：正在跑的压测一并结束（不留孤儿 iperf3 进程，2.2.37 · P4）
        if ($Key -eq 'page' -and (Get-Command Stop-NetDiagIperfJob -ErrorAction SilentlyContinue)) {
            try { Stop-NetDiagIperfJob -Silent } catch { }
        }
        if ($script:NetConsumers.Count -eq 0) { Stop-NetSampler }
    }
}

# ---------- 退出落盘（90-Main FormClosing 调用） ----------
# 反向 DNS 开关（默认关）：设置保存时由 Set-ConfigValue 调用，运行中即时生效
function Set-NetReverseDns([bool]$On) {
    $script:NetReverseDnsWant = $On
    if ($script:NetCtl) { $script:NetCtl.reverseDns = $On }
}

function Flush-NetStatsOnExit {
    # 只读模式（后台代理在写）：不落盘，只释放自己持有的租约
    if ($script:NetReadOnly) {
        try {
            $c = Read-NetClaim
            if ($c -and $c.writer -eq 'app') { [void](Set-NetClaim 'none' 0 (Get-Date).ToString('o')) }
        } catch { }
        Remove-NetTray
        Stop-NetSampler
        return
    }
    try { Flush-NetStats } catch { }
    Remove-NetTray
    Stop-NetSampler
    # 正常退出也把租约置空：下次启动 / 代理看到的是「无写者」，不必等过期
    try {
        if (Get-Command Set-NetClaim -ErrorAction SilentlyContinue) { [void](Set-NetClaim 'none' 0 (Get-Date).ToString('o')) }
    } catch { }
}

# ---------- 桥接命令（ui→host） ----------
function Invoke-NetCommand($msg) {
    switch ($msg.cmd) {
        'netStart' { Set-NetConsumer 'page' $true }
        'netStop'  { Set-NetConsumer 'page' $false }
        default { Write-AppLog ('未知网络命令: ' + $msg.cmd) 'WARN' }
    }
}
