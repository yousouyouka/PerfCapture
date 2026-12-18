# 网络诊断系统工具探针（2.2.35 · P2，无需管理员、不联网）
#
# 覆盖规划 §2.5：
#   1. 注入校验：";calc"、"a b"、"$(...)"、引号、"-d" 等一律拒绝；IP / 域名 / IPv6 通过；
#   2. 行结构解析：中文 tracert（"请求超时"）、英文 tracert、pathping、中文 netsh wlan，
#      不依赖英文关键字；locale 回退；
#   3. 跳升判定：某跳比上一跳高 50ms 以上才标 jump；
#   4. 反例：没有跳行 → fail，不伪造行。
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

. (Join-Path $root 'src\app\netdiag-tools.ps1')
Ok 'netdiag-tools.ps1 dot-source 成功'

# ---- 0. 输出解码：UTF-8 与 OEM 都要能出中文（实测 netsh 是 UTF-8、tracert 是 GBK） ----
$utfTxt = ConvertFrom-NetDiagBytes ([Text.Encoding]::UTF8.GetBytes('状态 : 已连接'))
if ($utfTxt -match '已连接') { Ok 'UTF-8 输出正确解码' } else { Bad ('UTF-8 解码错: ' + $utfTxt) }
$oemCp = [Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage
if ($oemCp -eq 936) {
    $oemBytes = [Text.Encoding]::GetEncoding(936).GetBytes('信号 : 82%')
    $oemTxt = ConvertFrom-NetDiagBytes $oemBytes
    if ($oemTxt -match '信号') { Ok 'OEM/GBK 输出正确回退解码' } else { Bad ('GBK 回退解码错: ' + $oemTxt) }
}

# ---- 1. 目标白名单 ----
$good = @('8.8.8.8', 'example.com', 'a-b.example.co', '2606:4700::1111')
foreach ($g in $good) {
    if ((Test-NetDiagTarget $g) -ne '') { Ok ('接受合法目标: ' + $g) } else { Bad ('误拒合法目标: ' + $g) }
}
$bad = @('8.8.8.8;calc', 'a b', '$(calc)', '"x"', "'x'", '-d', '', 'a..b', ('a' * 254 -join ''), 'a&b', 'a|b', 'a`b')
foreach ($b in $bad) {
    if ((Test-NetDiagTarget $b) -eq '') { Ok ('拒绝非法目标: ' + ($b.Substring(0, [Math]::Min(12, $b.Length)))) } else { Bad ('未拒绝非法目标: ' + $b) }
}
$null = Invoke-NetDiagToolCommand @{ action = 'run'; tool = 'tracert'; target = '8.8.8.8;calc' }
if (-not $script:NetDiagToolState.Running) { Ok '非法目标不会启动任务（命令注入挡住）' } else { Bad '非法目标启动了任务' }

# ---- 2. tracert 中文样例 ----
$zhTrace = @'
通过最多 30 个跃点跟踪到 8.8.8.8 的路由

  1    <1 毫秒   <1 毫秒   <1 毫秒  192.168.1.1
  2     5 毫秒     4 毫秒     5 毫秒  10.0.0.1
  3     *        *        *     请求超时。
  4    60 毫秒    58 毫秒    59 毫秒  203.0.113.9

跟踪完成。
'@
$t = ConvertFrom-NetDiagTracertText $zhTrace
if (@($t.rows).Count -eq 4) { Ok '中文 tracert 解析 4 跳' } else { Bad ('中文 tracert 行数: ' + @($t.rows).Count) }
if ($t.rows[2].timeout -and $t.rows[2].addr -eq '') { Ok '「请求超时。」识别为超时且不冒充地址' } else { Bad '超时行解析错' }
if ($t.rows[0].rtt[0] -eq 1) { Ok '<1 毫秒 记为 1ms（不丢样本）' } else { Bad ('<1 解析错: ' + $t.rows[0].rtt[0]) }
if ($t.rows[3].jump) { Ok '第 4 跳比上一跳高 >50ms → jump' } else { Bad '跳升未识别' }
if ($t.state -eq 'partial') { Ok '含超时跳 → state=partial' } else { Bad ('state 错: ' + $t.state) }

# ---- 3. tracert 英文样例（locale 回退） ----
$enTrace = @'
Tracing route to example.com over a maximum of 30 hops

  1    <1 ms    <1 ms    <1 ms  192.168.1.1
  2     8 ms     7 ms     8 ms  10.0.0.1
  3     *        *        *     Request timed out.

Trace complete.
'@
$t2 = ConvertFrom-NetDiagTracertText $enTrace
if (@($t2.rows).Count -eq 3 -and $t2.rows[2].timeout) { Ok '英文 tracert 同样解析（不依赖中文关键字）' } else { Bad '英文 tracert 解析错' }

# ---- 3b. 末段地址与第三段时间只隔一个空格（127.0.0.1 实测输出） ----
$tight = "  1    <1 ms    <1 ms    <1 ms 127.0.0.1`r`n"
$t3 = ConvertFrom-NetDiagTracertText $tight
if (@($t3.rows).Count -eq 1 -and $t3.rows[0].addr -eq '127.0.0.1' -and $t3.rows[0].rtt[2] -eq 1) {
    Ok '单空格分隔也能取全三段 RTT 与地址'
} else {
    Bad ('单空格解析错: addr=' + $t3.rows[0].addr + ' rtt=' + ($t3.rows[0].rtt -join ','))
}

# ---- 4. pathping ----
$pp = @'
Tracing route to example.com [93.184.216.34]
over a maximum of 30 hops:
  0                                           host [192.168.1.5]
  1     1ms     0/ 100 =  0%     0/ 100 =  0%  192.168.1.1
  2    80ms    10/ 100 = 10%    10/ 100 = 10%  203.0.113.9

Computing statistics for 50 seconds...
'@
$p = ConvertFrom-NetDiagPathpingText $pp
if (@($p.rows).Count -eq 3) { Ok 'pathping 解析 3 跳' } else { Bad ('pathping 行数: ' + @($p.rows).Count) }
if ($p.rows[0].addr -eq '192.168.1.5') { Ok 'pathping 第 0 跳从 [..] 取地址' } else { Bad ('pathping 地址: ' + $p.rows[0].addr) }
if ($p.rows[2].loss -eq 10 -and $p.rows[2].rtt -eq 80) { Ok 'pathping 丢包 10% / RTT 80ms' } else { Bad ('pathping 字段: loss=' + $p.rows[2].loss + ' rtt=' + $p.rows[2].rtt) }
if ($p.rows[2].jump) { Ok 'pathping 跳升识别' } else { Bad 'pathping 跳升未识别' }

# ---- 5. WLAN 中文 ----
$wlan = @'
接口名称                   : WLAN
    状态                  : 已连接
    SSID                   : MyWiFi
    BSSID                  : aa:bb:cc:dd:ee:ff
    网络类型               : 基础结构
    无线电类型             : 802.11ac
    信号                   : 82%
    接收速率(Mbps)         : 866.7
    传输速率 (Mbps)        : 866.7
    通道                   : 44
'@
$w = ConvertFrom-NetDiagWlanText $wlan
$wmap = @{}
foreach ($r in $w.rows) { $wmap[$r.key] = $r.value }
if ($wmap['ssid'] -eq 'MyWiFi' -and $wmap['signal'] -eq '82%') { Ok 'WLAN SSID / 信号按本地化键名解析' } else { Bad ('WLAN 字段: ssid=' + $wmap['ssid'] + ' signal=' + $wmap['signal']) }
if ($wmap['recv'] -match '866' -and $wmap['sent'] -match '866' -and $wmap['channel'] -eq '44') { Ok 'WLAN 接收/传输速率 / 通道解析（中文系统用「传输速率」「通道」）' } else { Bad ('WLAN 速率/通道: recv=' + $wmap['recv'] + ' sent=' + $wmap['sent'] + ' ch=' + $wmap['channel']) }
if ($w.state -eq 'ok' -and $w.note -eq '') { Ok '已连接 → ok' } else { Bad ('WLAN state: ' + $w.state + ' note=' + $w.note) }

$wlanDown = @'
接口名称                   : WLAN
    状态                  : 已断开
    无线电类型             : 802.11ac
'@
$wd = ConvertFrom-NetDiagWlanText $wlanDown
if ($wd.note -eq 'disconnected') { Ok '无 SSID → note=disconnected（不是伪造空值）' } else { Bad ('disconnected note: ' + $wd.note) }

# ---- 6. 反例：没有跳行 → fail，不造行 ----
$garbage = ConvertFrom-NetDiagTracertText 'Ping 请求找不到主机。请检查该名称，然后重试。'
if (@($garbage.rows).Count -eq 0 -and $garbage.state -eq 'fail') { Ok '无跳行 → rows=0 / fail（绝不伪造）' } else { Bad '无跳行仍产出数据' }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-netdiag-tools.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-netdiag-tools.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
