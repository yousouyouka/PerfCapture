# 连接级 EStats 探针（2.2.36 · P3）
#
# 覆盖规划 §3.7：
#   1. 契约：P/Invoke 名称、结构体尺寸（按 tcpestats.h v0）、枚举值（Data=1/SndCong=2/Path=3/Rec=5）；
#   2. 真实启停配对：本机回环建一条 TCP，enable 四类 → 读数据 → disable；
#   3. 掩码口径：Get 对未启用类型也返回 0 且 ROD 是垃圾内存 → 只按 Enable 成功的掩码读，
#      Update 对未启用类一律给 null（探针实测抓出的坑，见 netdiag-estats.ps1 文件头）；
#   4. 禁用即不再读：Stop 清空 Enabled，之后 Update 一个连接都不读、不发 flows；
#   5. Top N：PID 不超过 10；隐私：模块不写文件、消息只含内存 flows；
#   6. 生命周期：Start → Stop 后 Active=false、Enabled=0。
# 需管理员；非管理员跳过 live 段（结构/契约仍测）。
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

. (Join-Path $root 'src\app\netdiag-estats.ps1')
Ok 'netdiag-estats.ps1 dot-source / Add-Type 成功'

# ---- 1. 契约：结构体与枚举 ----
$szData = [Runtime.InteropServices.Marshal]::SizeOf([type][PcNetDiagEStats+DATA_ROD])
$szRw = [Runtime.InteropServices.Marshal]::SizeOf([type][PcNetDiagEStats+RW_V0])
if ($szData -eq 96) { Ok 'DATA_ROD 尺寸 96（tcpestats.h v0）' } else { Bad ('DATA_ROD 尺寸: ' + $szData) }
if ($szRw -eq 1) { Ok 'RW_V0 尺寸 1' } else { Bad ('RW_V0 尺寸: ' + $szRw) }
if ([IntPtr]::Size -eq 8) {
    $szSnd = [Runtime.InteropServices.Marshal]::SizeOf([type][PcNetDiagEStats+SND_ROD])
    $szRec = [Runtime.InteropServices.Marshal]::SizeOf([type][PcNetDiagEStats+REC_ROD])
    $szPath = [Runtime.InteropServices.Marshal]::SizeOf([type][PcNetDiagEStats+PATH_ROD])
    if ($szSnd -eq 88) { Ok 'SND_ROD 尺寸 88（三段 SIZE_T + 9×ULONG，8 字节对齐）' } else { Bad ('SND_ROD 尺寸: ' + $szSnd) }
    if ($szRec -eq 72) { Ok 'REC_ROD 尺寸 72（含 4 字节对齐）' } else { Bad ('REC_ROD 尺寸: ' + $szRec) }
    if ($szPath -eq 160) { Ok 'PATH_ROD 尺寸 160（40×ULONG）' } else { Bad ('PATH_ROD 尺寸: ' + $szPath) }
}
if ([PcNetDiagEStats]::TcpConnectionEstatsData -eq 1 -and [PcNetDiagEStats]::TcpConnectionEstatsSndCong -eq 2 -and
    [PcNetDiagEStats]::TcpConnectionEstatsPath -eq 3 -and [PcNetDiagEStats]::TcpConnectionEstatsRec -eq 5) {
    Ok '枚举值 Data=1 / SndCong=2 / Path=3 / Rec=5'
} else { Bad '枚举值与 tcpestats.h 不一致' }

# ---- 2. 隐私：不落盘 ----
$src = Get-Content (Join-Path $root 'src\app\netdiag-estats.ps1') -Raw -Encoding UTF8
if ($src -notmatch 'Set-Content|Out-File|Add-Content|Save-Net') { Ok '模块不写任何文件（隐私：不落盘）' } else { Bad '模块出现文件写入调用' }
$badLog = @()
foreach ($line in ($src -split "`r?`n")) {
    if ($line -match 'Write-AppLog' -and $line -match 'remote|local') { $badLog += $line.Trim() }
}
if ($badLog.Count -eq 0) { Ok '日志不含地址/端口明细（隐私：不记录）' } else { Bad ('日志含地址明细: ' + ($badLog -join ' | ')) }

# ---- 3. 消息契约（flows 只在内存） ----
$script:Msgs = @()
function Send-ToUi($m) { $script:Msgs += $m }
$script:NetDiagEStats.Active = $true
$script:NetDiagEStats.State = 'active'
$script:NetDiagEStats.Since = '2026-12-12 10:00:00'
$script:NetDiagEStats.Flows = @(@{ pid = 1; name = 'x'; local = '127.0.0.1:1'; remote = '127.0.0.1:2'; cwnd = 1 })
Send-NetDiagEStatsMsg
$m = $script:Msgs | Select-Object -Last 1
if ($m.type -eq 'netDiagEStats' -and $m.active -eq $true -and @($m.flows).Count -eq 1 -and $m.since) {
    Ok 'netDiagEStats 消息含 active/since/flows'
} else { Bad 'netDiagEStats 消息契约不符' }
$script:NetDiagEStats.Active = $false
$script:NetDiagEStats.Flows = @()

# ---- 4. Top N 上限 ----
$pids = @(Get-NetDiagEStatsTopPids)
if ($pids.Count -le 10) { Ok ('Top N PID 数 ≤10（实际 ' + $pids.Count + '）') } else { Bad ('Top N 超限: ' + $pids.Count) }

# ---- 5. 真实启停配对（需管理员） ----
if (-not (Test-NetDiagEStatsAdmin)) {
    $out.Add('  WARN  非管理员：跳过 live EStats 段')
} else {
    $listener = $null; $client = $null; $server = $null
    try {
        $listener = New-Object Net.Sockets.TcpListener -ArgumentList ([Net.IPAddress]::Loopback), 0
        $listener.Start()
        $port = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
        $client = New-Object Net.Sockets.TcpClient
        $client.Connect('127.0.0.1', $port)
        $server = $listener.AcceptTcpClient()
        Start-Sleep -Milliseconds 400
        $conns = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -eq $port -or $_.RemotePort -eq $port })
        $rows = @()
        foreach ($c in $conns) {
            $r = New-NetDiagEStatsRow $c
            if ($r) { $rows += $r }
        }
        if ($rows.Count -ge 1) { Ok ('回环连接构造 EStats 行 ' + $rows.Count + ' 条') } else { Bad '无法从回环连接构造行' }

        $types = @([PcNetDiagEStats]::TcpConnectionEstatsData, [PcNetDiagEStats]::TcpConnectionEstatsSndCong,
            [PcNetDiagEStats]::TcpConnectionEstatsPath, [PcNetDiagEStats]::TcpConnectionEstatsRec)
        $masks = @([PcNetDiagEStats]::MaskData, [PcNetDiagEStats]::MaskSnd,
            [PcNetDiagEStats]::MaskPath, [PcNetDiagEStats]::MaskRec)
        $enabled = 0
        foreach ($r in $rows) {
            for ($i = 0; $i -lt $types.Count; $i++) {
                $rc = 0
                if ($r.v4) { $rc = [PcNetDiagEStats]::EnableV4($r.row, $types[$i], $true) }
                else { $rc = [PcNetDiagEStats]::EnableV6($r.row, $types[$i], $true) }
                if ($rc -eq 0) { $enabled++ }
            }
        }
        if ($enabled -ge 1) { Ok ('EStats 启用成功 ' + $enabled + ' 次（四类/两端）') } else { Bad 'EStats 启用全部失败' }

        $buf = New-Object byte[] 4096
        try { $client.GetStream().Write($buf, 0, $buf.Length); $client.GetStream().Flush() } catch { }
        try { [void]$server.GetStream().Read($buf, 0, $buf.Length) } catch { }
        Start-Sleep -Milliseconds 500

        $fullMask = 15
        $got = $false
        foreach ($r in $rows) {
            $f = $null
            try {
                if ($r.v4) { [void][PcNetDiagEStats]::ReadV4($r.row, $fullMask, [ref]$f) }
                else { [void][PcNetDiagEStats]::ReadV6($r.row, $fullMask, [ref]$f) }
                if ($f -and $f.ErrData -eq 0 -and (($f.BytesIn + $f.BytesOut) -gt 0)) { $got = $true }
            } catch { }
        }
        if ($got) { Ok '启用后读到自启用起的收发字节（>0）' } else { Bad '启用后没有读到字节增量' }

        # 关键：Get 对未启用类型也返回 0（ROD 是垃圾内存），必须靠掩码跳过。
        # 这里只传 MaskData，断言 Snd/Path/Rec 一律 ErrNotEnabled=255、值保持 0。
        $r0 = $rows[0]
        $fk = $null
        if ($r0.v4) { [void][PcNetDiagEStats]::ReadV4($r0.row, [PcNetDiagEStats]::MaskData, [ref]$fk) }
        else { [void][PcNetDiagEStats]::ReadV6($r0.row, [PcNetDiagEStats]::MaskData, [ref]$fk) }
        if ($fk.ErrSnd -eq 255 -and $fk.ErrPath -eq 255 -and $fk.ErrRec -eq 255 -and $fk.Cwnd -eq 0 -and $fk.Rwin -eq 0) {
            Ok '未启用类型被掩码跳过（err=255，不取值）'
        } else {
            Bad ('掩码未生效: errS=' + $fk.ErrSnd + ' errP=' + $fk.ErrPath + ' errR=' + $fk.ErrRec + ' cwnd=' + $fk.Cwnd)
        }

        # Update 生产路径：掩码=Data 的条目必须给出 cwnd/rwnd/rtt=null，而不是垃圾数字
        $script:Msgs = @()
        $script:NetDiagEStats.Active = $true
        $script:NetDiagEStats.State = 'active'
        $script:NetDiagEStats.Enabled = @{ 'probe' = @{ v4 = $r0.v4; row = $r0.row; mask = [PcNetDiagEStats]::MaskData
                meta = @{ pid = 1; name = 'probe'; local = '127.0.0.1:1'; remote = '127.0.0.1:2' } } }
        Update-NetDiagEStats
        $fl = @($script:NetDiagEStats.Flows)
        if ($fl.Count -eq 1 -and $null -eq $fl[0].cwnd -and $null -eq $fl[0].rwnd -and $null -eq $fl[0].rtt -and $null -ne $fl[0].bytesOut) {
            Ok 'Update 按掩码出 flows（未启用类为 null，不填垃圾）'
        } else {
            Bad ('Update 掩码口径不符: count=' + $fl.Count + ' cwnd=' + $fl[0].cwnd + ' rwnd=' + $fl[0].rwnd + ' rtt=' + $fl[0].rtt)
        }
        $script:NetDiagEStats.Active = $false
        $script:NetDiagEStats.Enabled = @{}
        $script:NetDiagEStats.Flows = @()

        foreach ($r in $rows) {
            foreach ($t in $types) {
                if ($r.v4) { [void][PcNetDiagEStats]::EnableV4($r.row, $t, $false) }
                else { [void][PcNetDiagEStats]::EnableV6($r.row, $t, $false) }
            }
        }
        # 禁用后内核释放统计结构，Get 仍返回 0 但内容是垃圾 → 生产路径必须"禁用即不再读"。
        # 这里断言：Stop 清空 Enabled，之后 Update 一个连接都不读、不发 flows。
        $script:NetDiagEStats.Enabled = @{ 'x' = @{ v4 = $r0.v4; row = $r0.row; mask = 15
                meta = @{ pid = 1; name = 'x'; local = 'a:1'; remote = 'b:2' } } }
        $script:Msgs = @()
        Stop-NetDiagEStats
        $afterStop = (@($script:NetDiagEStats.Enabled.Keys).Count -eq 0 -and -not $script:NetDiagEStats.Active)
        Update-NetDiagEStats
        $noFlows = (@($script:NetDiagEStats.Flows).Count -eq 0)
        if ($afterStop -and $noFlows) { Ok '禁用后不再读该连接（Enabled 清空 / Update 不出 flows）' } else { Bad '禁用后仍有残留读取路径' }
    } catch {
        Bad ('live 段异常: ' + $_.Exception.Message)
    } finally {
        try { if ($client) { $client.Close() } } catch { }
        try { if ($server) { $server.Close() } } catch { }
        try { if ($listener) { $listener.Stop() } } catch { }
    }
}

# ---- 6. 生命周期 Start → Stop ----
try {
    Start-NetDiagEStats
    $afterStart = [bool]$script:NetDiagEStats.Active
    Stop-NetDiagEStats -Silent
    if (-not $script:NetDiagEStats.Active -and @($script:NetDiagEStats.Enabled.Keys).Count -eq 0 -and @($script:NetDiagEStats.Flows).Count -eq 0) {
        Ok 'Start → Stop 后 Active=false / Enabled=0 / flows 清空'
    } else {
        Bad 'Stop 后仍有状态残留'
    }
} catch {
    Bad ('生命周期异常: ' + $_.Exception.Message)
}

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-netdiag-estats.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-netdiag-estats.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
