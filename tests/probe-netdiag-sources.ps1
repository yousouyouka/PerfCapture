# 网络诊断数据源与纯函数探针（2.2.33 · P1，无需管理员）
#
# 覆盖规划 §1.5 五类断言中的三类：
#   1. 利用率算法：link=100Mbps、recv=sent=70Mbps → 70%（不是 140%，也不是 8.75%）
#   2. 计数器回退不产生负值/负利用率；窗口 300 点封顶；链路变化重置
#   3. 累计值 delta：同值两次 → 0；+4 → 4；回退 → null；首次 → null
# 加：CIM 类与字段存在性（缺了标 partial 不算失败——按规划 G2 纪律）、网卡统计 4 字段存在。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-netdiag-sources.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

. (Join-Path $root 'src\app\netdiag-core.ps1')
Ok 'netdiag-core.ps1 dot-source 成功'

# ---- 1. 单位换算 ----
$b1 = ConvertTo-NetDiagLinkBps '573.5 Mbps'
if ($b1 -eq 573500000) { Ok 'LinkSpeed 解析 bits/s（573.5 Mbps → 5.735e8）' } else { Bad ('LinkSpeed 解析错: ' + $b1) }
if ((ConvertTo-NetDiagLinkBps '1.0 Gbps') -eq 1e9) { Ok 'Gbps 解析正确' } else { Bad 'Gbps 解析错' }
if ((ConvertTo-NetDiagLinkBps '') -eq 0 -and (ConvertTo-NetDiagLinkBps 'bogus') -eq 0) { Ok '空/非法文本 → 0（调用方按无链路处理）' } else { Bad '非法文本未返回 0' }

# ---- 2. 利用率算法：全双工 max 口径 ----
# 量纲：recv/sent 是 bytes/s，link 是 bits/s → util = bytes×8/link×100。
# 70% × 1e8 bits/s = 7e7 bits/s = 8.75e6 bytes/s（规划 §1.5 旧示例 7e7 漏了 ×8，已勘误）。
$win = @{}
$r1 = Update-NetDiagWindow $win 5 8750000.0 8750000.0 100000000.0
if ($r1.utilPct -eq 70) { Ok 'link=100Mbps、recv=sent=8.75MB/s → 70%' } else { Bad ('利用率错: ' + $r1.utilPct) }
$r2 = Update-NetDiagWindow $win 5 8750000.0 1250000.0 100000000.0
if ($r2.utilPct -eq 70) { Ok '全双工按 max（max 70%；sum 会是 80%）' } else { Bad ('max 口径错: ' + $r2.utilPct) }

# ---- 3. over70/over85 为窗口内样本数 ----
$win3 = @{}
$r = Update-NetDiagWindow $win3 9 9000000.0 0.0 100000000.0      # 72%
$r = Update-NetDiagWindow $win3 9 9000000.0 0.0 100000000.0      # 72%
$r = Update-NetDiagWindow $win3 9 9000000.0 0.0 100000000.0      # 72%
$r = Update-NetDiagWindow $win3 9 15000000.0 0.0 100000000.0     # 原始 120% → 超物理上限截到 100
if ($r.over70 -eq 3 -and $r.over85 -eq 1) { Ok 'over70=3 / over85=1（样本数计数正确）' } else { Bad ("over 计数错: over70=$($r.over70) over85=$($r.over85)") }
if ($r.utilPct -eq 100) { Ok '超链路速率的差分跳变被截到 100%（不显示荒谬值）' } else { Bad ('截顶失败: ' + $r.utilPct) }

# ---- 4. 窗口 300 点封顶 + 峰值/均值 ----
$win4 = @{}
$r = $null
for ($i = 0; $i -lt 305; $i++) { $r = Update-NetDiagWindow $win4 11 5000000.0 0.0 100000000.0 }
if ($win4[11].pts.Count -eq 300) { Ok '窗口封顶 300 点' } else { Bad ('窗口点数: ' + $win4[11].pts.Count) }
if ($r.utilAvg -eq 40) { Ok '均值正确（40%）' } else { Bad ('均值错: ' + $r.utilAvg) }

# ---- 5. 链路变化重置窗口 ----
$r = Update-NetDiagWindow $win4 11 90000000.0 0.0 1000000000.0    # 换到 1Gbps
if ($r.utilPct -eq 72 -and $win4[11].pts.Count -eq 1) { Ok '链路变化重置窗口（峰值不跨口径）' } else { Bad ('重置失败: pts=' + $win4[11].pts.Count + ' util=' + $r.utilPct) }

# ---- 6. 边界：无链路 / 首秒无速率 / 回退 ----
$win5 = @{}
if ($null -eq (Update-NetDiagWindow $win5 3 70000000.0 0.0 0.0)) { Ok '无链路（0）→ null' } else { Bad '无链路未返回 null' }
if ($null -eq (Update-NetDiagWindow $win5 3 $null $null 100000000.0)) { Ok '首秒无速率 → null（不记点）' } else { Bad '首秒不应记点' }
$r = Update-NetDiagWindow $win5 3 5000000.0 0.0 100000000.0
if ($r.utilPct -eq 40) { Ok '恢复后正常记点（40%）' } else { Bad ('恢复记点错: ' + $r.utilPct) }

# ---- 7. 累计型 delta ----
$base = @{}
if ($null -eq (Get-NetDiagDelta $base 't' 100)) { Ok '首次读取 → null（记基线）' } else { Bad '首次读取应无增量' }
$d = Get-NetDiagDelta $base 't' 100
if ($d -eq 0) { Ok '同值两次 → delta=0' } else { Bad ('同值 delta: ' + $d) }
$d = Get-NetDiagDelta $base 't' 104
if ($d -eq 4) { Ok '累计+4 → delta=4' } else { Bad ('增量错: ' + $d) }
if ($null -eq (Get-NetDiagDelta $base 't' 50)) { Ok '计数器回退 → null' } else { Bad '回退应返回 null' }
$d = Get-NetDiagDelta $base 't' 51
if ($d -eq 1) { Ok '回退后基线已重置（51-50=1）' } else { Bad ('回退重置后 delta 错: ' + $d) }

# ---- 8. CIM 类与字段存在性（缺了标 partial，不算失败——G2 纪律） ----
$cimChecks = @(
    @{ cls = 'Win32_PerfFormattedData_Tcpip_TCPv4'; props = 'SegmentsRetransmittedPersec', 'SegmentsSentPersec' },
    @{ cls = 'Win32_PerfFormattedData_TCPIPCounters_TCPIPPerformanceDiagnostics'; props = 'TCPtimeouts', 'TCPchecksumerrors', 'TCPlossrecoveryepisodes' },
    @{ cls = 'Win32_PerfFormattedData_TCPIPCounters_TCPIPTransportLayerPacketDropCounters'; props = 'InetDiscardDuplicateSegment', 'InetDiscardClosedWindow', 'InetDiscardOutsideWindow' }
)
foreach ($c in $cimChecks) {
    try {
        $cc = Get-CimClass -ClassName $c.cls -ErrorAction Stop
        $missing = @($c.props | Where-Object { -not $cc.CimClassProperties.Name.Contains($_) })
        if ($missing.Count -eq 0) { Ok ('CIM 类字段齐全: ' + $c.cls) } else { Bad ('CIM 类缺字段 ' + $c.cls + ': ' + ($missing -join ',')) }
    } catch {
        $out.Add('  WARN  CIM 类不可读（记 partial，不算失败）: ' + $c.cls)
    }
}
$adOk = $false
try {
    $ad = Get-NetAdapterStatistics -ErrorAction Stop | Select-Object -First 1
    if ($ad) {
        $need = 'ReceivedDiscardedPackets', 'OutboundDiscardedPackets', 'ReceivedPacketErrors', 'OutboundPacketErrors'
        $have = @($need | Where-Object { $null -ne $ad.PSObject.Properties[$_].Value })
        if ($have.Count -eq 4) { $adOk = $true; Ok '网卡统计 4 个错包/丢包字段齐全（累计型）' } else { Bad ('网卡统计缺字段: ' + ($need | Where-Object { $null -eq $ad.PSObject.Properties[$_].Value }) -join ',') }
    }
} catch { }
if (-not $adOk) { $out.Add('  WARN  本机没有可读网卡（跳过该断言）') }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-netdiag-sources.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-netdiag-sources.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
