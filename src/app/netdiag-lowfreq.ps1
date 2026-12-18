# 网络诊断低频采样（2.2.33 · P1）
#
# 为什么单独成文件 + 独立 runspace：DPC/中断用 Get-Counter，实测 1.4–1.7 秒/次（496 实例），
# 塞进 1 Hz 采样 runspace 会让网卡采样每秒停摆 1 秒以上（规划 §1.2 性能红线）。
# 这里 45 秒一次、独立 [PowerShell]::Create() runspace、只在网络页打开时运行（页面门控）。
#
# 产出：dpcPerCpu / interruptsPerCpu（按核聚合，只算活跃物理网卡）、qosDropped（本机多半无实例 → 长期 null，如实标注）、
#       mtu（按 ifIndex，Get-NetIPInterface 0.85s 也放在这里，绝不进 1 Hz）。
# 跨 runspace 纪律（2.2.1）：结果序列化成 JSON 字符串入队，宿主 ConvertFrom-Json 还原。

$script:NetDiagLFQueue = $null
$script:NetDiagLFWorker = $null
$script:NetDiagLFCtl = $null
$script:NetDiagLF = $null        # 宿主侧最新快照（JSON 还原后的 PSCustomObject）

$script:NetDiagLFScript = @'
param($Queue, $Ctl)

function Get-LFActiveNicDescs {
    $set = @{}
    try {
        foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
            try {
                if ([string]$a.Status -eq 'Up' -and -not [bool]$a.Virtual) {
                    $set[([string]$a.InterfaceDescription).ToLowerInvariant().Trim()] = $true
                }
            } catch { }
        }
    } catch { }
    return $set
}

while ($true) {
    if ($Ctl.stop) { break }
    # 45 秒一拍；250ms 粒度查停标志，关闭最多白等 0.25 秒
    for ($i = 0; $i -lt 180; $i++) {
        if ($Ctl.stop) { break }
        Start-Sleep -Milliseconds 250
    }
    if ($Ctl.stop) { break }
    $out = @{ at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); dpcPerCpu = @(); interruptsPerCpu = @(); qosDropped = $null; lowResRecv = $null; mtu = @{ } }
    try {
        $descs = Get-LFActiveNicDescs
        # DPC / 中断按核：实例名形如 "0, realtek 8922ae-vp wifi 7 pci-e nic"（cpu, 网卡描述），
        # 只聚合活跃物理网卡，蓝牙/虚拟网卡不计；同一核多块网卡求和。
        try {
            # Low Resource 不是所有驱动都暴露；缺它时整条 Get-Counter 会失败，
            # 所以先带它查，失败就退回原来的两条，保证 DPC/中断不被拖没。
            $c = $null
            try {
                $c = Get-Counter -Counter '\Per Processor Network Interface Card Activity(*)\DPCs Queued/sec','\Per Processor Network Interface Card Activity(*)\Interrupts/sec','\Per Processor Network Interface Card Activity(*)\Low Resource Received Packets/sec' -ErrorAction Stop
            } catch {
                $c = Get-Counter -Counter '\Per Processor Network Interface Card Activity(*)\DPCs Queued/sec','\Per Processor Network Interface Card Activity(*)\Interrupts/sec' -ErrorAction Stop
            }
            $dpc = @{}; $int = @{}; $low = 0.0
            foreach ($s in $c.CounterSamples) {
                $inst = [string]$s.InstanceName
                $ci = $inst.IndexOf(',')
                if ($ci -le 0) { continue }
                $cpu = 0
                if (-not [int]::TryParse($inst.Substring(0, $ci).Trim(), [ref]$cpu)) { continue }
                $ad = $inst.Substring($ci + 1).ToLowerInvariant().Trim()
                if (-not $descs.ContainsKey($ad)) { continue }
                $v = 0.0
                try { $v = [double]$s.CookedValue } catch { continue }
                if ($s.Path -like '*DPCs Queued*') {
                    if ($dpc.ContainsKey($cpu)) { $dpc[$cpu] += $v } else { $dpc[$cpu] = $v }
                } elseif ($s.Path -like '*Low Resource*') {
                    # 低资源丢包指示（2.2.35 · P2）：驱动因资源不足丢弃的收包速率。
                    # 语义不是 ring buffer 容量，UI 必须如实标注，不能写成"缓冲区占用"。
                    $low += $v
                } elseif ($s.Path -like '*Interrupts*') {
                    if ($int.ContainsKey($cpu)) { $int[$cpu] += $v } else { $int[$cpu] = $v }
                }
            }
            $dpcArr = @(); foreach ($k in $dpc.Keys) { $dpcArr += @{ cpu = $k; value = [math]::Round([double]$dpc[$k], 1) } }
            $intArr = @(); foreach ($k in $int.Keys) { $intArr += @{ cpu = $k; value = [math]::Round([double]$int[$k], 1) } }
            $out.dpcPerCpu = $dpcArr
            $out.interruptsPerCpu = $intArr
            $out.lowResRecv = [math]::Round($low, 1)
        } catch { }
        # QoS 丢包：本机普遍无实例（实测「指定的实例不存在」），长期 null 属预期，宿主如实标注
        try {
            $q = Get-Counter -Counter '\Network QoS Policy(*)\Packets dropped' -ErrorAction Stop
            $sum = 0.0
            foreach ($s in $q.CounterSamples) { try { $sum += [double]$s.CookedValue } catch { } }
            $out.qosDropped = [math]::Round($sum, 0)
        } catch { $out.qosDropped = $null }
        # MTU：按 ifIndex（名字在不同机器可能 "WLAN" vs "WLAN 4"，按名字会配错）
        try {
            foreach ($ip in @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
                try { $out.mtu[[string][int]$ip.InterfaceIndex] = [int]$ip.NlMtu } catch { }
            }
        } catch { }
    } catch { }
    [void]$Queue.Enqueue(($out | ConvertTo-Json -Depth 5 -Compress))
}
'@

function Start-NetDiagLowFreq {
    if ($script:NetDiagLFWorker) { return }
    try {
        if (-not $script:NetDiagLFQueue) {
            $script:NetDiagLFQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        }
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript($script:NetDiagLFScript)
        if (-not $script:NetDiagLFCtl) { $script:NetDiagLFCtl = @{ stop = $false } }
        $script:NetDiagLFCtl.stop = $false
        [void]$ps.AddParameter('Queue', $script:NetDiagLFQueue)
        [void]$ps.AddParameter('Ctl', $script:NetDiagLFCtl)
        $handle = $ps.BeginInvoke()
        $script:NetDiagLFWorker = @{ PS = $ps; Handle = $handle }
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog '网络诊断低频采样已启动（45 秒/次 · 独立 runspace）'
        }
    } catch {
        $script:NetDiagLFWorker = $null
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('网络诊断低频采样启动失败: ' + $_.Exception.Message) 'WARN'
        }
    }
}

function Stop-NetDiagLowFreq {
    if (-not $script:NetDiagLFWorker) { return }
    try {
        if ($script:NetDiagLFCtl) { $script:NetDiagLFCtl.stop = $true }
        $w = $script:NetDiagLFWorker
        $deadline = (Get-Date).AddSeconds(2)
        while (-not $w.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
        if (-not $w.Handle.IsCompleted) { try { $w.PS.Stop() } catch { } }
        try { [void]$w.PS.EndInvoke($w.Handle) } catch { }
        try { $w.PS.Dispose() } catch { }
    } catch { }
    $script:NetDiagLFWorker = $null
    try {
        $dummy = $null
        while ($script:NetDiagLFQueue.TryDequeue([ref]$dummy)) { }
    } catch { }
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
        Write-AppLog '网络诊断低频采样已停止'
    }
}

# 每 tick 由 Invoke-NetTick 调用：取走队列里所有快照，只留最新一份
function Update-NetDiagLF {
    if (-not $script:NetDiagLFQueue) { return }
    $latest = $null
    $raw = $null
    while ($script:NetDiagLFQueue.TryDequeue([ref]$raw)) {
        try { $latest = $raw | ConvertFrom-Json } catch { }
    }
    if ($latest) { $script:NetDiagLF = $latest }
}
