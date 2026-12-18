# 网络吞吐压测（2.2.37 · P4）：iperf3 工具型扩展的本地调用与结果解析
#
# 边界（务必遵守）：
#   - 工具本体由扩展中心下载（固定版本 + SHA-256）；本文件不下载、不安装、不探测本机其它 iperf3，
#     只调用扩展中心自己那份副本；扩展未启用时如实拒绝，绝不做「关了还在跑」的假开关；
#   - 对端必须由用户自行运行 iperf3 -s；本程序只发起一次客户端测试并读取结果，不代跑服务端；
#   - 目标地址只在本机界面内存出现：日志只记时长/流数/结果状态，不写目标，不落盘、不上传；
#   - 异步：独立 runspace + ConcurrentQueue，宿主 1 Hz 取结果；停止时置协作标志并杀子进程。
#     子进程输出按字节读进内存再解码（复用 netdiag-tools 的 Invoke-NetDiagProcess），不写临时文件，
#     所以对端地址也不会经由 temp 落盘。
#   - 口径：只报实测吞吐与流数，不做因果推断；失败如实给 errorCode，不编数值。

$script:NetDiagIperfPath = $MyInvocation.MyCommand.Path
$script:NetDiagIperfState = @{
    Running   = $false
    Target    = ''
    Seconds   = 0
    Streams   = 0
    StartedAt = $null
    PS        = $null
    Handle    = $null
    Ctl       = $null
    Queue     = $null
}

# ---------- 定位工具（数据驱动：注册表里 mode=measurement-tool 的那一项） ----------
# 返回 id / exe / state / reason。exe 为空即不可用；state 来自扩展状态机，不做二次推断。
function Get-NetDiagIperfTool {
    $out = @{ id = ''; exe = ''; state = 'notInstalled'; reason = '' }
    if (-not (Get-Command Get-ExtensionRegistry -ErrorAction SilentlyContinue)) {
        $out.reason = 'extensionLayerMissing'
        return $out
    }
    foreach ($e in (Get-ExtensionRegistry)) {
        if (-not $e -or -not $e.package -or [string]$e.mode -ne 'measurement-tool') { continue }
        $out.id = [string]$e.id
        try { $out.state = [string](Get-ExtensionStateFor $e) } catch { $out.state = 'unknown' }
        $root = ''
        if (Get-Command Get-ExtensionInstallRoot -ErrorAction SilentlyContinue) { $root = Get-ExtensionInstallRoot $e.id }
        if ($root) {
            $exe = [string]$e.package.processCommand
            if ($exe) {
                $exe = $exe.Replace('{DIR}', $root).Replace('{ID}', [string]$e.id).Replace('{VERSION}', [string]$e.package.version)
                if (Test-Path -LiteralPath $exe) { $out.exe = $exe }
            }
        }
        return $out
    }
    $out.reason = 'noTool'
    return $out
}

# ---------- 解析 iperf3 -J 输出 ----------
# 只取「实测结果」：吞吐（Mbps）、字节、时长、流数、协议，UDP 另给丢包率。
# 刻意不读 start.connected / start.system_info：那里含本机名与对端地址，不进入消息与日志。
# iperf3 在失败时可能先打一行人类可读的错误再打 JSON，所以从第一个 { 开始截取。
function ConvertFrom-NetDiagIperfJson {
    param([string]$Text)
    $res = @{ state = 'fail'; errorCode = ''; note = ''
              goodputMbps = $null; streams = $null; bytes = $null; seconds = $null
              protocol = ''; lossPct = $null }
    if ([string]::IsNullOrWhiteSpace($Text)) { $res.errorCode = 'noData'; return $res }
    $i = $Text.IndexOf('{')
    if ($i -lt 0) { $res.errorCode = 'noData'; return $res }
    $doc = $null
    try { $doc = $Text.Substring($i) | ConvertFrom-Json } catch { $res.errorCode = 'badOutput'; return $res }
    if ($null -eq $doc.end) {
        if ($doc.error) { $res.errorCode = 'serverError'; $res.note = [string]$doc.error }
        else { $res.errorCode = 'noData' }
        return $res
    }
    $sum = $null
    if ($doc.end.sum_received -and $doc.end.sum_received.bits_per_second) { $sum = $doc.end.sum_received }
    elseif ($doc.end.sum_sent) { $sum = $doc.end.sum_sent }
    elseif ($doc.end.sum) { $sum = $doc.end.sum }
    if (-not $sum) { $res.errorCode = 'noData'; return $res }
    try {
        $bps = [double]$sum.bits_per_second
        if ($bps -gt 0) { $res.goodputMbps = [math]::Round($bps / 1000000.0, 1) }
        if ($null -ne $sum.bytes) { $res.bytes = [long]$sum.bytes }
        if ($null -ne $sum.seconds) { $res.seconds = [math]::Round([double]$sum.seconds, 2) }
    } catch { }
    # 流数：优先 test_start.num_streams（客户端声明的并发流），退回 end.streams 条数
    try { if ($doc.start -and $doc.start.test_start -and $doc.start.test_start.num_streams) { $res.streams = [int]$doc.start.test_start.num_streams } } catch { }
    if ($null -eq $res.streams) {
        try { $res.streams = @($doc.end.streams).Count } catch { }
    }
    try { if ($doc.start -and $doc.start.test_start -and $doc.start.test_start.protocol) { $res.protocol = [string]$doc.start.test_start.protocol } } catch { }
    # UDP：丢包率只在 UDP 结果里存在；TCP 没有这个字段就保持 $null（不填 0 冒充）
    try {
        if ($doc.end.sum -and $null -ne $doc.end.sum.lost_percent) { $res.lossPct = [math]::Round([double]$doc.end.sum.lost_percent, 2) }
    } catch { }
    if ($null -ne $res.goodputMbps -and $res.goodputMbps -gt 0) { $res.state = 'ok' }
    else { $res.errorCode = 'noThroughput' }
    return $res
}

# ---------- 子 runspace 脚本 ----------
# 复用 netdiag-tools 的 Invoke-NetDiagProcess（字节级读输出 + 协作停止 + 超时），不重复实现一遍。
$script:NetDiagIperfScript = @'
param($Queue, $Ctl, $Exe, $Target, $Port, $Seconds, $Streams, $ToolsPath, $IperfPath)
. $ToolsPath
. $IperfPath
$res = @{ type = 'netDiagIperf'; state = 'fail'; errorCode = ''; note = ''
          goodputMbps = $null; streams = $null; bytes = $null; seconds = $null
          protocol = ''; lossPct = $null }
try {
    $argv = @('-c', $Target, '-p', [string]$Port, '-t', [string]$Seconds, '-P', [string]$Streams, '-J')
    $r = Invoke-NetDiagProcess $Exe $argv ([int]$Seconds + 25) $Ctl
    if ($r.timedOut) {
        $res.errorCode = 'timeout'
    } else {
        $p = ConvertFrom-NetDiagIperfJson ([string]$r.out)
        $res.state = $p.state
        $res.goodputMbps = $p.goodputMbps
        $res.streams = $p.streams
        $res.bytes = $p.bytes
        $res.seconds = $p.seconds
        $res.protocol = $p.protocol
        $res.lossPct = $p.lossPct
        if ($p.state -ne 'ok') {
            $res.errorCode = $p.errorCode
            $note = [string]$p.note
            if (-not $note -and $r.err) { $note = ([string]$r.err).Trim() }
            # 目标地址不进任何下游：错误文本里出现就抹掉，避免被界面/日志带出去
            if ($note -and $Target) { $note = $note.Replace($Target, '<target>') }
            if ($note.Length -gt 200) { $note = $note.Substring(0, 200) }
            $res.note = $note
        }
    }
} catch {
    $res.errorCode = 'exception'
    $res.note = $_.Exception.Message
}
if ($Ctl.stop) { $res.state = 'fail'; $res.errorCode = 'cancelled' }
$Queue.Enqueue(($res | ConvertTo-Json -Depth 5 -Compress))
'@

# ---------- 宿主侧：消息 / 起停 / 取结果 ----------
function Send-NetDiagIperfMsg($Obj) {
    if (-not $Obj) { return }
    try {
        if (-not $Obj.type) { $Obj.type = 'netDiagIperf' }
        if (Get-Command Send-ToUi -ErrorAction SilentlyContinue) { Send-ToUi $Obj }
    } catch { }
}

function Start-NetDiagIperfJob {
    param([string]$Target, [int]$Port = 5201, [int]$Seconds = 10, [int]$Streams = 1)
    $st = $script:NetDiagIperfState
    if ($st.Running) {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'busy'; note = '' }
        return
    }
    $t = Test-NetDiagTarget $Target
    if (-not $t) {
        $echo = ([string]$Target)
        if ($echo.Length -gt 64) { $echo = $echo.Substring(0, 64) }
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'badTarget'; note = $echo }
        return
    }
    if ($Port -lt 1 -or $Port -gt 65535) {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'badArgs'; note = 'port' }
        return
    }
    if ($Seconds -lt 3) { $Seconds = 3 }
    if ($Seconds -gt 30) { $Seconds = 30 }
    if ($Streams -lt 1) { $Streams = 1 }
    if ($Streams -gt 8) { $Streams = 8 }

    $tool = Get-NetDiagIperfTool
    if (-not $tool.exe) {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'notInstalled'; note = [string]$tool.reason }
        return
    }
    # 关闭 = 真关闭：扩展未启用时不允许借工具偷偷跑起来
    if ([string]$tool.state -ne 'enabled') {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'notEnabled'; note = [string]$tool.state }
        return
    }

    $toolsPath = if ($script:NetDiagToolsPath) { [string]$script:NetDiagToolsPath } elseif ($script:Root) { Join-Path $script:Root 'src\app\netdiag-tools.ps1' } else { '' }
    $iperfPath = if ($script:NetDiagIperfPath) { [string]$script:NetDiagIperfPath } elseif ($script:Root) { Join-Path $script:Root 'src\app\netdiag-iperf.ps1' } else { '' }
    if (-not $toolsPath -or -not (Test-Path -LiteralPath $toolsPath) -or -not $iperfPath -or -not (Test-Path -LiteralPath $iperfPath)) {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'exception'; note = 'helperMissing' }
        return
    }

    $st.Ctl = [hashtable]::Synchronized(@{ stop = $false; pid = 0 })
    $st.Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:NetDiagIperfScript)
    [void]$ps.AddParameter('Queue', $st.Queue)
    [void]$ps.AddParameter('Ctl', $st.Ctl)
    [void]$ps.AddParameter('Exe', [string]$tool.exe)
    [void]$ps.AddParameter('Target', $t)
    [void]$ps.AddParameter('Port', $Port)
    [void]$ps.AddParameter('Seconds', $Seconds)
    [void]$ps.AddParameter('Streams', $Streams)
    [void]$ps.AddParameter('ToolsPath', $toolsPath)
    [void]$ps.AddParameter('IperfPath', $iperfPath)
    $st.PS = $ps
    $st.Handle = $ps.BeginInvoke()
    $st.Running = $true
    $st.Target = $t
    $st.Seconds = $Seconds
    $st.Streams = $Streams
    $st.StartedAt = Get-Date
    Send-NetDiagIperfMsg @{ state = 'running'; target = $t; seconds = $Seconds; streams = $Streams; errorCode = ''; note = '' }
    # 日志只记时长/流数：目标地址不进日志（隐私口径）
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
        Write-AppLog ('iperf3 压测开始：' + $Seconds + ' 秒 × ' + $Streams + ' 流')
    }
}

function Stop-NetDiagIperfJob {
    param([switch]$Silent)
    $st = $script:NetDiagIperfState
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
    $st.Running = $false; $st.PS = $null; $st.Handle = $null; $st.Target = ''
    try {
        $dummy = $null
        while ($st.Queue -and $st.Queue.TryDequeue([ref]$dummy)) { }
    } catch { }
    if (-not $Silent) {
        Send-NetDiagIperfMsg @{ state = 'fail'; errorCode = 'cancelled'; note = '' }
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) { Write-AppLog 'iperf3 压测已停止（子进程已结束）' }
    }
}

# 1 Hz 由 Invoke-NetTick 调用：取结果、收尾；超时兜底（子进程自带超时，这里防 runspace 卡死）
function Update-NetDiagIperfJob {
    $st = $script:NetDiagIperfState
    if (-not $st.Running) { return }
    $budget = [int]$st.Seconds + 40
    if ($st.StartedAt -and ((Get-Date) - $st.StartedAt).TotalSeconds -gt $budget) {
        Stop-NetDiagIperfJob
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
    $st.Running = $false; $st.PS = $null; $st.Handle = $null; $st.Target = ''
    $obj = $null
    try { $obj = $latest | ConvertFrom-Json } catch { }
    if ($obj) { Send-NetDiagIperfMsg $obj }
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
        Write-AppLog ('iperf3 压测完成：state=' + $(if ($obj) { $obj.state } else { 'bad' }) + ' 吞吐=' + $(if ($obj) { [string]$obj.goodputMbps } else { '' }) + ' Mbps')
    }
}

# 消息入口（60-Capture 的 netDiagIperf 分支调用）
function Invoke-NetDiagIperfCommand($Msg) {
    if ([string]$Msg.action -eq 'stop') { Stop-NetDiagIperfJob; return }
    $port = 5201; $sec = 10; $streams = 1
    try { if ($null -ne $Msg.port -and [string]$Msg.port -ne '') { $port = [int]$Msg.port } } catch { }
    try { if ($null -ne $Msg.seconds -and [string]$Msg.seconds -ne '') { $sec = [int]$Msg.seconds } } catch { }
    try { if ($null -ne $Msg.streams -and [string]$Msg.streams -ne '') { $streams = [int]$Msg.streams } } catch { }
    Start-NetDiagIperfJob ([string]$Msg.target) $port $sec $streams
}
