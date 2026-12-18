# 网络诊断系统工具（2.2.35 · P2）
#
# 为什么全部异步：pathping 可能要数分钟、tracert 也可能数十秒。绝不能在 WebView 消息回调里同步等待
# （2.2.17 已踩过「开关里 Wait 5 秒冻界面」的坑）。统一走独立 [PowerShell]::Create() runspace + 结果队列，
# 宿主 1 Hz 取结果再推 UI；停止时置协作标志并杀子进程。
#
# 纪律：
#   1. 目标只接受 IPv4/IPv6 或主机名（正则白名单），参数以数组交给 ProcessStartInfo，不拼 shell 命令；
#   2. 子进程输出按 OEM 代码页解码（中文系统 936），解析按**行结构**，不依赖英文关键字
#      （中文系统 tracert 的 "请求超时"、"需要拆分数据包但设置 DF" 都要能认）；
#   3. 失败如实回报 errorCode，不伪造行数据；任何一步异常都不让消息泵崩掉。

$script:NetDiagToolsPath = $MyInvocation.MyCommand.Path
$script:NetDiagToolState = @{
    Running   = $false
    Kind      = ''
    Target    = ''
    StartedAt = $null
    PS        = $null
    Handle    = $null
    Ctl       = $null
    Queue     = $null
}

# ---------- 目标白名单 ----------
# 返回规范化目标；非法返回 ''。拒绝空白、引号、命令分隔符与路径分隔符；
# 主机名只允许字母/数字/点和中划线，且必须以字母或数字开头（挡住 "-d" 这类参数注入）。
function Test-NetDiagTarget {
    param([string]$Target)
    if ([string]::IsNullOrWhiteSpace($Target)) { return '' }
    $t = $Target.Trim()
    if ($t.Length -lt 1 -or $t.Length -gt 253) { return '' }
    if ($t -match '[\s"''`;&|$()<>\\/]') { return '' }
    $ip = $null
    if ([Net.IPAddress]::TryParse($t, [ref]$ip)) { return $ip.ToString() }
    if ($t.Contains('..')) { return '' }
    if ($t -match '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.?$') {
        return $t.TrimEnd('.')
    }
    return ''
}

# 输出解码：不同系统/组件的编码不统一（实测 netsh 在本机输出 UTF-8，tracert 输出 OEM/GBK）。
# 先按严格 UTF-8 解，非法字节再退回 OEM 代码页——两边都能正确显示中文，不靠猜。
function ConvertFrom-NetDiagBytes([byte[]]$Bytes) {
    if (-not $Bytes -or $Bytes.Length -eq 0) { return '' }
    try {
        $utf8 = New-Object Text.UTF8Encoding($false, $true)
        return $utf8.GetString($Bytes)
    } catch {
        try {
            $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
            return $oem.GetString($Bytes)
        } catch { return '' }
    }
}

# ---------- 子进程（编码探测 + 协作停止 + 超时） ----------
function Invoke-NetDiagProcess {
    param([string]$Exe, [string[]]$Argv, [int]$TimeoutSec, $Ctl)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    # 参数只来自白名单（IP/主机名/纯数字/固定开关），此处 join 不引入注入面
    $psi.Arguments = ($Argv -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $psi
    try { [void]$p.Start() } catch {
        return @{ code = -1; out = ''; err = $_.Exception.Message; timedOut = $false }
    }
    if ($Ctl) { try { $Ctl.pid = $p.Id } catch { } }
    # 读原始字节再自行解码（不预设编码）；异步读干管道，避免 4KB 缓冲与 WaitForExit 互锁
    $msOut = New-Object IO.MemoryStream
    $msErr = New-Object IO.MemoryStream
    $outTask = $p.StandardOutput.BaseStream.CopyToAsync($msOut)
    $errTask = $p.StandardError.BaseStream.CopyToAsync($msErr)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $timedOut = $false
    while (-not $p.HasExited) {
        if ($Ctl -and $Ctl.stop) { $timedOut = $true; break }
        if ((Get-Date) -gt $deadline) { $timedOut = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $p.HasExited) { try { $p.Kill() } catch { } }
    try { [void]$p.WaitForExit(2000) } catch { }
    try { [void]$outTask.GetAwaiter().GetResult() } catch { }
    try { [void]$errTask.GetAwaiter().GetResult() } catch { }
    $out = ConvertFrom-NetDiagBytes $msOut.ToArray()
    $err = ConvertFrom-NetDiagBytes $msErr.ToArray()
    try { $msOut.Dispose() } catch { }
    try { $msErr.Dispose() } catch { }
    $code = -1
    try { $code = $p.ExitCode } catch { }
    try { $p.Dispose() } catch { }
    if ($Ctl) { try { $Ctl.pid = 0 } catch { } }
    return @{ code = $code; out = $out; err = $err; timedOut = $timedOut }
}

# ---------- 解析：tracert ----------
# 行结构：跳数开头 + 三段 RTT（"<1 ms" / "12 ms" / "*"）+ 地址；中文的 "请求超时。" 也走"无地址"分支。
function ConvertFrom-NetDiagTracertText {
    param([string]$Text)
    $rows = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Text)) { return @{ rows = @(); state = 'fail' } }
    $prevAvg = $null
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -notmatch '^\s*(\d+)\s+(.+)$') { continue }
        $hop = [int]$matches[1]
        $rest = $matches[2].Trim()
        # 地址只认「[..] / 末尾 IPv4 / 末尾 IPv6」：tracert 用 -d、pathping 用 -n，地址必为数字，
        # 这样 "请求超时。" / "Request timed out." 不会被当成主机名。
        $addr = ''
        if ($rest -match '\[([^\]]+)\]\s*$') { $addr = $matches[1] }
        elseif ($rest -match '(\d{1,3}(?:\.\d{1,3}){3})\s*$') { $addr = $matches[1] }
        elseif ($rest -match '([0-9a-fA-F:]{3,})\s*$') { $addr = $matches[1] }
        $head = $rest
        if ($addr) {
            $cut = $rest.LastIndexOf($addr)
            if ($cut -gt 0) { $head = $rest.Substring(0, $cut) }
        }
        # 逐段消费时间列：支持 "<1 ms" / "<1 毫秒" / "12ms" / "*"；
        # 不能按 2+ 空格切分——末段地址与第三段时间之间可能只有一个空格（实测 127.0.0.1 就这样）。
        $rtts = @()
        $h = $head
        for ($i = 0; $i -lt 3; $i++) {
            if ($h -match '^\s*\*') {
                $rtts += $null
                $h = $h.Substring($matches[0].Length)
                continue
            }
            $m = [regex]::Match($h, '^\s*(?:<\s*)?(\d+)\s*(?:ms|毫秒)')
            if ($m.Success) {
                $rtts += [double]$m.Groups[1].Value
                $h = $h.Substring($m.Length)
            } else {
                $rtts += $null
            }
        }
        while ($rtts.Count -lt 3) { $rtts += $null }
        $timeout = ($null -eq $rtts[0] -and $null -eq $rtts[1] -and $null -eq $rtts[2])
        if ($timeout) { $addr = '' }
        $vals = @($rtts | Where-Object { $null -ne $_ })
        $avg = $null
        if ($vals.Count -gt 0) { $avg = ($vals | Measure-Object -Average).Average }
        $jump = $false
        if ($null -ne $avg -and $null -ne $prevAvg -and ($avg - $prevAvg) -gt 50) { $jump = $true }
        if ($null -ne $avg) { $prevAvg = $avg }
        $rows.Add(@{ hop = $hop; rtt = $rtts; addr = $addr; timeout = $timeout; jump = $jump })
    }
    if ($rows.Count -eq 0) { return @{ rows = @(); state = 'fail' } }
    $anyTimeout = @($rows | Where-Object { $_.timeout }).Count -gt 0
    # 返回数组而不是 List[object]：跨 runspace / @() 枚举 List 里的哈希表会抛「Argument types do not match」（项目老坑）
    return @{ rows = $rows.ToArray(); state = $(if ($anyTimeout) { 'partial' } else { 'ok' }) }
}

# ---------- 解析：pathping ----------
# 跳行同样是数字开头；RTT 取第一段 "12ms"（含中文 "12 毫秒"），丢包取前两个百分比，地址优先取 [..]。
function ConvertFrom-NetDiagPathpingText {
    param([string]$Text)
    $rows = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Text)) { return @{ rows = @(); state = 'fail' } }
    $prevAvg = $null
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -notmatch '^\s*(\d+)\s+(.+)$') { continue }
        $hop = [int]$matches[1]
        $rest = $matches[2].Trim()
        if ($rest.Trim() -eq '') { continue }
        $rtt = $null
        $mR = [regex]::Match($rest, '^(\d+)\s*(?:ms|毫秒)')
        if ($mR.Success) { $rtt = [double]$mR.Groups[1].Value }
        $pcts = @([regex]::Matches($rest, '(\d+)\s*%') | ForEach-Object { [int]$_.Groups[1].Value })
        $loss = $null
        if ($pcts.Count -ge 1) { $loss = $pcts[0] }
        $addr = ''
        $mB = [regex]::Match($rest, '\[([^\]]+)\]')
        if ($mB.Success) { $addr = $mB.Groups[1].Value } else {
            $toks = @($rest -split '\s+' | Where-Object { $_ -ne '' })
            if ($toks.Count -ge 1) { $addr = [string]$toks[$toks.Count - 1] }
        }
        $addrOk = ($addr -match '^\d{1,3}(\.\d{1,3}){3}$') -or ($addr -match '^[0-9a-fA-F:]+$') -or ($addr -match '^[A-Za-z0-9.-]+$')
        if (-not $addrOk) { $addr = '' }
        $jump = $false
        if ($null -ne $rtt -and $null -ne $prevAvg -and ($rtt - $prevAvg) -gt 50) { $jump = $true }
        if ($null -ne $rtt) { $prevAvg = $rtt }
        $rows.Add(@{ hop = $hop; rtt = $rtt; loss = $loss; addr = $addr; jump = $jump })
    }
    if ($rows.Count -eq 0) { return @{ rows = @(); state = 'fail' } }
    $anyTimeout = @($rows | Where-Object { $null -eq $_.rtt }).Count -gt 0
    return @{ rows = $rows.ToArray(); state = $(if ($anyTimeout) { 'partial' } else { 'ok' }) }
}

# ---------- 解析：netsh wlan show interfaces ----------
# 键名是本地化的（"信号"/"接收速率(Mbps)"/"信道"），所以按模式匹配键而不是写死英文；
# 多网卡输出按空行分块，优先取有 SSID 的块。
function ConvertFrom-NetDiagWlanText {
    param([string]$Text)
    $rows = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Text)) { return @{ rows = @(); state = 'fail' } }
    $blocks = @(($Text -split "`r?`n\s*`r?`n") | Where-Object { $_.Trim() -ne '' })
    if ($blocks.Count -eq 0) { return @{ rows = @(); state = 'fail' } }
    $chosen = $blocks[0]
    foreach ($b in $blocks) {
        if ($b -match '(?m)^\s*SSID\s*:') { $chosen = $b; break }
    }
    $map = [ordered]@{}
    foreach ($line in ($chosen -split "`r?`n")) {
        if ($line -match '^\s*([^:]+?)\s*:\s*(.*)$') {
            $k = $matches[1].Trim(); $v = $matches[2].Trim()
            if ($k -and -not $map.Contains($k)) { $map[$k] = $v }
        }
    }
    function PickWlan([string[]]$Patterns) {
        foreach ($p in $Patterns) {
            foreach ($k in $map.Keys) { if ($k -match $p) { return [string]$map[$k] } }
        }
        return ''
    }
    $ssid = PickWlan @('^SSID$')
    $stateText = PickWlan @('状态', 'State')
    $signal = PickWlan @('信号', 'Signal')
    $recv = PickWlan @('接收速率', 'Receive rate')
    $sent = PickWlan @('发送速率', '传输速率', 'Transmit rate')
    $channel = PickWlan @('信道', '通道', 'Channel')
    $radio = PickWlan @('无线电类型', 'Radio type')
    if ($ssid) { $rows.Add(@{ key = 'ssid'; value = $ssid }) }
    if ($stateText) { $rows.Add(@{ key = 'state'; value = $stateText }) }
    if ($signal) { $rows.Add(@{ key = 'signal'; value = $signal }) }
    if ($recv) { $rows.Add(@{ key = 'recv'; value = $recv }) }
    if ($sent) { $rows.Add(@{ key = 'sent'; value = $sent }) }
    if ($channel) { $rows.Add(@{ key = 'channel'; value = $channel }) }
    if ($radio) { $rows.Add(@{ key = 'radio'; value = $radio }) }
    if ($rows.Count -eq 0) { return @{ rows = @(); state = 'fail' } }
    $note = ''
    if (-not $ssid) { $note = 'disconnected' }
    return @{ rows = $rows.ToArray(); state = 'ok'; note = $note }
}

# ---------- 子 runspace 脚本 ----------
$script:NetDiagToolScript = @'
param($Queue, $Ctl, $Tool, $Target, $ToolsPath)
. $ToolsPath
$res = @{ type = 'netDiagTool'; kind = $Tool; target = $Target; rows = @(); state = 'fail'; errorCode = ''; note = '' }
try {
    if ($Tool -eq 'tracert') {
        $r = Invoke-NetDiagProcess 'tracert.exe' @('-d', '-h', '20', '-w', '1000', $Target) 90 $Ctl
        if ($r.timedOut) { $res.errorCode = 'timeout' }
        else {
            $p = ConvertFrom-NetDiagTracertText $r.out
            $res.rows = @($p.rows); $res.state = $p.state
            if (@($p.rows).Count -eq 0) { $res.errorCode = 'noData'; $res.note = ([string]$r.err).Trim() }
        }
    } elseif ($Tool -eq 'pathping') {
        $r = Invoke-NetDiagProcess 'pathping.exe' @('-n', '-q', '20', '-p', '100', '-w', '1000', $Target) 300 $Ctl
        if ($r.timedOut) { $res.errorCode = 'timeout' }
        else {
            $p = ConvertFrom-NetDiagPathpingText $r.out
            $res.rows = @($p.rows); $res.state = $p.state
            if (@($p.rows).Count -eq 0) { $res.errorCode = 'noData'; $res.note = ([string]$r.err).Trim() }
        }
    } elseif ($Tool -eq 'rtt') {
        $ping = New-Object Net.NetworkInformation.Ping
        $rows = New-Object System.Collections.Generic.List[object]
        $prev = $null; $diffs = @(); $okCount = 0
        for ($i = 1; $i -le 10; $i++) {
            if ($Ctl.stop) { break }
            $ok = $false; $rtt = $null
            try {
                $rep = $ping.Send($Target, 1000)
                if ($rep -and $rep.Status -eq [Net.NetworkInformation.IPStatus]::Success) { $ok = $true; $rtt = [double]$rep.RoundtripTime; $okCount++ }
            } catch { }
            if ($null -ne $rtt -and $null -ne $prev) { $diffs += [math]::Abs($rtt - $prev) }
            if ($null -ne $rtt) { $prev = $rtt }
            $rows.Add(@{ seq = $i; rtt = $rtt; ok = $ok })
        }
        try { $ping.Dispose() } catch { }
        $res.rows = $rows.ToArray()
        $vals = @($rows | Where-Object { $null -ne $_.rtt } | ForEach-Object { [double]$_.rtt })
        $avg = $null; $jit = $null
        if ($vals.Count -gt 0) { $avg = [math]::Round(($vals | Measure-Object -Average).Average, 1) }
        if ($diffs.Count -gt 0) { $jit = [math]::Round(($diffs | Measure-Object -Average).Average, 1) }
        $loss = [math]::Round((10 - $okCount) / 10.0 * 100.0, 0)
        $res.summary = @{ avg = $avg; jitter = $jit; lossPct = $loss }
        if ($okCount -eq 0) { $res.state = 'fail'; $res.errorCode = 'noReply' }
        elseif ($loss -gt 0) { $res.state = 'partial' }
        else { $res.state = 'ok' }
    } elseif ($Tool -eq 'pmtu') {
        # ICMP DF 二分：ping -f -l <size>；成功判据是输出里有 TTL=（语言无关）
        $lo = 1200; $hi = 1500; $best = 0
        while ($lo -le $hi) {
            if ($Ctl.stop) { break }
            $mid = [int](($lo + $hi) / 2)
            $r = Invoke-NetDiagProcess 'ping.exe' @('-n', '1', '-f', '-l', [string]$mid, '-w', '1200', $Target) 8 $Ctl
            if (([string]$r.out) -match 'TTL=') { $best = $mid; $lo = $mid + 1 } else { $hi = $mid - 1 }
        }
        if ($best -le 0) { $res.state = 'fail'; $res.errorCode = 'pmtuBlackhole' }
        else {
            $res.rows = @(@{ size = $best; ok = $true })
            $res.summary = @{ mtu = $best }
            $res.state = 'ok'
            if ($best -ge 1500) { $res.note = 'capped' }
        }
    } elseif ($Tool -eq 'wlan') {
        $r = Invoke-NetDiagProcess 'netsh.exe' @('wlan', 'show', 'interfaces') 20 $Ctl
        if ($r.timedOut) { $res.errorCode = 'timeout' }
        else {
            $p = ConvertFrom-NetDiagWlanText $r.out
            $res.rows = @($p.rows); $res.state = $p.state; $res.note = [string]$p.note
            if (@($p.rows).Count -eq 0) { $res.errorCode = 'noData' }
        }
    } else {
        $res.errorCode = 'badTool'
    }
} catch {
    $res.state = 'fail'; $res.errorCode = 'exception'; $res.note = $_.Exception.Message
}
if ($Ctl.stop) { $res.state = 'fail'; $res.errorCode = 'cancelled'; $res.rows = @() }
$Queue.Enqueue(($res | ConvertTo-Json -Depth 6 -Compress))
'@

# ---------- 宿主侧：起停 / 取结果 ----------
function Send-NetDiagToolMsg($Obj) {
    try {
        if (Get-Command Send-ToUi -ErrorAction SilentlyContinue) { Send-ToUi $Obj }
    } catch { }
}

function Start-NetDiagToolJob {
    param([string]$Tool, [string]$Target)
    $st = $script:NetDiagToolState
    if ($st.Running) {
        Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = [string]$Tool; target = ''; rows = @(); state = 'fail'; errorCode = 'busy'; note = '' }
        return
    }
    $tool = ([string]$Tool).ToLowerInvariant()
    if ($tool -notin @('tracert', 'pathping', 'rtt', 'pmtu', 'wlan')) {
        Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = $tool; target = ''; rows = @(); state = 'fail'; errorCode = 'badTool'; note = '' }
        return
    }
    $t = ''
    if ($tool -ne 'wlan') {
        $t = Test-NetDiagTarget $Target
        if (-not $t) {
            $echo = ([string]$Target)
            if ($echo.Length -gt 64) { $echo = $echo.Substring(0, 64) }
            Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = $tool; target = $echo; rows = @(); state = 'fail'; errorCode = 'badTarget'; note = '' }
            return
        }
        if ($tool -eq 'pmtu' -and $t.Contains(':')) {
            Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = $tool; target = $t; rows = @(); state = 'fail'; errorCode = 'ipv6Unsupported'; note = '' }
            return
        }
    }
    $st.Ctl = [hashtable]::Synchronized(@{ stop = $false; pid = 0 })
    $st.Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:NetDiagToolScript)
    [void]$ps.AddParameter('Queue', $st.Queue)
    [void]$ps.AddParameter('Ctl', $st.Ctl)
    [void]$ps.AddParameter('Tool', $tool)
    [void]$ps.AddParameter('Target', $t)
    $toolsPath = $script:NetDiagToolsPath
    if (-not $toolsPath -and $script:Root) { $toolsPath = Join-Path $script:Root 'src\app\netdiag-tools.ps1' }
    [void]$ps.AddParameter('ToolsPath', $toolsPath)
    $st.PS = $ps
    $st.Handle = $ps.BeginInvoke()
    $st.Running = $true; $st.Kind = $tool; $st.Target = $t; $st.StartedAt = Get-Date
    Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = $tool; target = $t; rows = @(); state = 'running'; errorCode = ''; note = '' }
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) { Write-AppLog ('网络诊断工具启动: ' + $tool + ' ' + $t) }
}

function Stop-NetDiagToolJob {
    $st = $script:NetDiagToolState
    if (-not $st.Running) { return }
    try { if ($st.Ctl) { $st.Ctl.stop = $true } } catch { }
    try { if ($st.Ctl -and [int]$st.Ctl.pid -gt 0) { Stop-Process -Id ([int]$st.Ctl.pid) -Force -ErrorAction SilentlyContinue } } catch { }
    $deadline = (Get-Date).AddSeconds(2)
    try {
        while ($st.Handle -and -not $st.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
        if ($st.Handle -and -not $st.Handle.IsCompleted) { try { $st.PS.Stop() } catch { } }
        if ($st.PS -and $st.Handle) { try { [void]$st.PS.EndInvoke($st.Handle) } catch { } }
        if ($st.PS) { try { $st.PS.Dispose() } catch { } }
    } catch { }
    $st.Running = $false; $st.PS = $null; $st.Handle = $null
    try {
        $dummy = $null
        while ($st.Queue -and $st.Queue.TryDequeue([ref]$dummy)) { }
    } catch { }
    Send-NetDiagToolMsg @{ type = 'netDiagTool'; kind = $st.Kind; target = $st.Target; rows = @(); state = 'fail'; errorCode = 'cancelled'; note = '' }
}

# 1 Hz 由 Invoke-NetTick 调用：取结果、收尾；超时兜底（子进程自己也有超时，这里防子 runspace 卡死）
function Update-NetDiagToolJob {
    $st = $script:NetDiagToolState
    if (-not $st.Running) { return }
    if ($st.StartedAt -and ((Get-Date) - $st.StartedAt).TotalSeconds -gt 340) {
        Stop-NetDiagToolJob
        return
    }
    $raw = $null
    $latest = $null
    try {
        while ($st.Queue -and $st.Queue.TryDequeue([ref]$raw)) { $latest = $raw }
    } catch { }
    if (-not $latest) { return }
    try { [void]$st.PS.EndInvoke($st.Handle) } catch { }
    try { $st.PS.Dispose() } catch { }
    $st.Running = $false; $st.PS = $null; $st.Handle = $null
    $obj = $null
    try { $obj = $latest | ConvertFrom-Json } catch { }
    if ($obj) { Send-NetDiagToolMsg $obj }
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
        Write-AppLog ('网络诊断工具完成: ' + $st.Kind + ' state=' + $(if ($obj) { $obj.state } else { 'bad' }))
    }
}

# 消息入口（60-Capture 的 netDiagTool 分支调用）
function Invoke-NetDiagToolCommand($Msg) {
    if ([string]$Msg.action -eq 'stop') { Stop-NetDiagToolJob; return }
    Start-NetDiagToolJob ([string]$Msg.tool) ([string]$Msg.target)
}
