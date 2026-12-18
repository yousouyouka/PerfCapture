# 网络诊断纯函数（2.2.33 · P1）
#
# 为什么单独成文件：这些函数被两处共用——
#   1. 36-NetMetrics 的采样 runspace（经 DiagCorePath 参数 dot-source）；
#   2. tests\probe-netdiag-sources.ps1（直接 dot-source 做算法断言）。
# 两处必须跑同一份实现，否则探针验证的是复制品而不是产品代码。
#
# 约定：不依赖宿主任何全局变量；单位——速率 bytes/s、链路 bits/s、利用率百分比。
# 纪律：拿不到/不可信一律 $null 或 0（按各函数语义），绝不填 0 冒充实测（AGENTS 数据口径铁律）。

# "573.5 Mbps" / "1.0 Gbps" → bits/s（注意：是 bits，不是 bytes——
# 36-NetMetrics 的 Get-NetLinkCapBps 返回 bytes/s（bits/8），两者用途不同，绝不可混用）。
function ConvertTo-NetDiagLinkBps([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0.0 }
    if ($Text -match '(?i)([\d.]+)\s*(Gbps|Mbps|Kbps|bps)') {
        $num = 0.0
        if (-not [double]::TryParse($matches[1], [ref]$num)) { return 0.0 }
        $unit = $matches[2].ToLowerInvariant()
        if ($unit -eq 'gbps') { return ($num * 1e9) }
        if ($unit -eq 'mbps') { return ($num * 1e6) }
        if ($unit -eq 'kbps') { return ($num * 1e3) }
        return $num
    }
    return 0.0
}

function New-NetDiagWindow {
    # pts：利用率滑动窗口（最多 300 点 ≈ 5 分钟 @1Hz）；link：建窗时的链路速率（bits/s）
    return @{ pts = New-Object 'System.Collections.Generic.List[double]'; link = 0.0 }
}

# 更新某网卡的利用率滑动窗口并返回汇总。
# 返回 @{ utilPct; utilPeak; utilAvg; over70; over85 }；本秒无可记点（首秒/回退/无链路）返回 $null。
# 全双工口径：util = max(recv, sent) × 8 / link × 100 —— 用 max 不用 sum，
# sum 在千兆全双工下会冲到 200%（规划 §0.2 定规）。
# over70 = 窗口内 70%≤util<85% 的样本数；over85 = util≥85% 的样本数（整数计数，非比例）。
function Update-NetDiagWindow($Win, $Idx, $RecvBps, $SentBps, $LinkBps) {
    $w = $null
    if (-not $Win.ContainsKey($Idx)) { $w = New-NetDiagWindow; $Win[$Idx] = $w }
    else { $w = $Win[$Idx] }
    # 链路速率变化（换 AP / 重协商 / 网卡重连）→ 窗口作废重来，否则峰值跨口径无意义
    if ([double]$LinkBps -ne [double]$w.link) {
        $w.pts.Clear()
        $w.link = [double]$LinkBps
    }
    if ([double]$LinkBps -le 0) { return $null }
    if ($null -eq $RecvBps -and $null -eq $SentBps) { return $null }
    $use = 0.0
    if ($null -ne $RecvBps) { $r = [double]$RecvBps; if ($r -gt $use) { $use = $r } }
    if ($null -ne $SentBps) { $s = [double]$SentBps; if ($s -gt $use) { $use = $s } }
    if ($use -lt 0) { return $null }
    $util = $use * 8.0 / [double]$LinkBps * 100.0
    if ($util -gt 100.0) { $util = 100.0 }   # 2.2.31 纪律：差分跳变残留不许显示 >100% 的荒谬值
    $w.pts.Add($util)
    while ($w.pts.Count -gt 300) { $w.pts.RemoveAt(0) }
    $peak = 0.0; $sum = 0.0; $o70 = 0; $o85 = 0
    foreach ($p in $w.pts) {
        if ($p -gt $peak) { $peak = $p }
        $sum += $p
        if ($p -ge 85.0) { $o85++ } elseif ($p -ge 70.0) { $o70++ }
    }
    return @{
        utilPct  = [math]::Round($util, 1)
        utilPeak = [math]::Round($peak, 1)
        utilAvg  = [math]::Round($sum / $w.pts.Count, 1)
        over70   = $o70
        over85   = $o85
    }
}

# 累计型计数器取增量：无基线 → 记基线返回 $null（首次采样没有增量）；
# 回退（当前值变小 = 计数器重置）→ 重置基线返回 $null；否则返回增量并把基线前移。
# $Base 是调用方持有的哈希表（引用传递），键建议带前缀防撞。
function Get-NetDiagDelta($Base, [string]$Key, $Cur) {
    if ($null -eq $Cur) { return $null }
    $c = [double]$Cur
    if (-not $Base.ContainsKey($Key)) { $Base[$Key] = $c; return $null }
    $prev = [double]$Base[$Key]
    if ($c -lt $prev) { $Base[$Key] = $c; return $null }
    $Base[$Key] = $c
    return ($c - $prev)
}
