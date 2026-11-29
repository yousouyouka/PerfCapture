# 后台累计真实链路自检（2.2.17 · P0）
#
# 2.2.16 核查抓出的 P0：用户点开关 → 代理接管 → 关程序 → 再打开 这条链路没有任何用例覆盖，
# 现有探针只断言了「错的那一半」（新鲜租约时代理拒绝启动），导致开启必然失败 + 孤儿代理双写。
# 本探针用真实 Set-NetBackground / Sync-NetBackground / Update-NetWriterMode / Stop-NetAgent
# 驱动真实代理进程（假计数器），只把计划任务层换成桩（探针不能注册系统任务）：
#   A. 宿主持有新鲜租约时点开关 → 交棒 → 代理接管 → 宿主转只读（P0 主路径，此前必然失败）
#   B. 只读期间宿主不累加不写盘，代理独立写 days.json，宿主既有数据不被覆盖
#   C. 关闭开关 → 代理确认退出、stop 清理、租约收回（不再留孤儿代理）
#   D. 关程序再打开（Sync-NetBackground）→ 代理再次接管
#   E. 配置已关但代理残留 → Update-NetWriterMode 强制清理（回滚残留兜底）
# 说明：不真等 190 秒——单写者不变量由「租约唯一持有人 + 进程存活 + 只读标志」结构性断言，
# 孤儿场景在 C/E 直接验证进程已死，等 190 秒只会复述同样的结论。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-chain.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

$work = Join-Path $env:TEMP ('PerfCap-net-chain-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$traffic = Join-Path $work 'traffic'
New-Item -ItemType Directory -Path $traffic -Force | Out-Null
$daysPath = Join-Path $traffic 'days.json'
$claimPath = Join-Path $traffic 'collector.json'
$statePath = Join-Path $traffic 'agent.json'
$stopPath = Join-Path $traffic 'agent.stop'
# 与用户真实后台代理隔离（它持全局锁时，测试代理会一启动就退出）
$script:ProbeMutex = 'Local\PerfCapture-NetAgent-Chain-' + $PID

# ---- 桩：宿主环境 ----
$script:DataDir = $work
$script:Root = $root
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { $out.Add('  [log:' + $lvl + '] ' + $m) }
function Send-ToUi($payload) { }
$script:Cfg = @{ netBackground = $false; netAlertDayMB = 0; netAlertMonthMB = 0; netAlertIfMB = @{}; netKeepDays = 400 }

. (Join-Path $root 'src\app\net-store.ps1')
. (Join-Path $root 'src\app\36-NetMetrics.ps1')
. (Join-Path $root 'src\app\37-NetAgent.ps1')

# ---- 桩：计划任务层（真实开关/租约/心跳/只读逻辑全部保留） ----
$script:StubTaskOn = $false
$script:StubAgentProc = $null
$provFile = Join-Path $work 'provider-chain.ps1'
@'
$script:ChainSeq = 0
function Get-NetAgentCounters {
    $script:ChainSeq += 700
    return @([ordered]@{ ifIndex = 9; name = 'ChainIf'; kind = 'ethernet'; recvTotal = $script:ChainSeq; sentTotal = 0 })
}
'@ | Set-Content -LiteralPath $provFile -Encoding UTF8
function Register-NetAgentTask { $script:StubTaskOn = $true }
function Unregister-NetAgentTask { $script:StubTaskOn = $false }
function Test-NetAgentTaskCurrent { return $script:StubTaskOn }
function Start-NetAgent {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'src\agent\net-agent.ps1'),
        '-DataDir', $work, '-ProviderScript', $provFile,
        '-IntervalMs', 200, '-FlushSec', 1, '-ClaimWaitSec', 10,
        '-MutexName', $script:ProbeMutex) `
        -PassThru -WindowStyle Hidden
    $script:StubAgentProc = $p
}
function Test-AgentAlive {
    if (-not $script:StubAgentProc) { return $false }
    return [bool](Get-Process -Id $script:StubAgentProc.Id -ErrorAction SilentlyContinue)
}
function Wait-ClaimWriter([string]$Writer, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $c = $null
        try { if (Test-Path -LiteralPath $claimPath) { $c = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
        if ($c -and [string]$c.writer -eq $Writer) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}
function Wait-AgentState([string]$State, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try {
            if (Test-Path -LiteralPath $statePath) {
                $j = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([string]$j.state -eq $State) { return $true }
            }
        } catch { }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

# 队列手工创建（不走 Set-NetConsumer，避免拉起真实 CIM 采样 worker）
$script:NetQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
Initialize-NetPersistence

# ---- A. 宿主持有新鲜租约时点开关（P0 主路径） ----
$script:NetDays[(Get-Date).ToString('yyyy-MM-dd')] = @{ 5 = @{ r = 1000.0; s = 0.0 } }
[void](Save-NetDaysFile)
[void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))   # 模拟宿主正在写入（P0 触发前提）
$script:Cfg.netBackground = $true
$enableErr = $null
try { Set-NetBackground $true } catch { $enableErr = $_ }
if (-not $enableErr) { Ok '带新鲜租约点开关不抛异常（旧版此处必失败）' } else { Bad ('开启抛异常: ' + $enableErr.Exception.Message) }
if ($script:Cfg.netBackground -eq $true) { Ok '开启未被回滚（配置保持开启）' } else { Bad '开启被回滚为关闭（复现 2.2.16 的 P0）' }
if ($script:NetReadOnly) { Ok '宿主已转只读' } else { Bad '宿主没有进入只读' }
if (Wait-ClaimWriter 'agent' 15) { Ok '代理已接管租约（writer=agent）' } else { Bad '15 秒内代理没有接管租约' }
if (Wait-AgentState 'running' 15) { Ok '代理进入 running 状态' } else { Bad '代理没有进入 running 状态' }
if (Test-AgentAlive) { Ok '代理进程存活' } else { Bad '代理进程已退出' }

# ---- B. 只读期间宿主不写盘，代理独立累计 ----
$ifRO = [ordered]@{ ifIndex = 5; name = 'WLAN'; desc = 'Intel'; kind = 'wifi'; status = 'Up'; linkSpeed = ''; recvBps = 1; sentBps = 1; recvTotal = 99000000; sentTotal = 900000 }
$payload = [ordered]@{ at = 'chain1'; ifs = @($ifRO); conns = @(); connTruncated = $false }
[void]$script:NetQueue.Enqueue(($payload | ConvertTo-Json -Depth 6 -Compress))
Invoke-NetTick
if ($script:NetDayAcc.Count -eq 0) { Ok '只读期间宿主不累加' } else { Bad '只读期间宿主仍在累加' }
$deadlineB = (Get-Date).AddSeconds(10)
$agentRecv = 0.0
while ((Get-Date) -lt $deadlineB) {
    try {
        $doc = Get-Content -LiteralPath $daysPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $dk = (Get-Date).ToString('yyyy-MM-dd')
        $dn = $doc.PSObject.Properties[$dk]
        if ($dn -and $dn.Value.'9') { $agentRecv = [double]$dn.Value.'9'.r + [double]$dn.Value.'9'.s; break }
    } catch { }
    Start-Sleep -Milliseconds 300
}
if ($agentRecv -ge 1400) { Ok ('代理独立写 days.json（ChainIf 累计 ' + $agentRecv + '）') } else { Bad ('代理没有落盘: ChainIf=' + $agentRecv) }
$hostKept = $false
try {
    $doc2 = Get-Content -LiteralPath $daysPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $dn2 = $doc2.PSObject.Properties[(Get-Date).ToString('yyyy-MM-dd')]
    if ($dn2 -and $dn2.Value.'5' -and [double]$dn2.Value.'5'.r -eq 1000) { $hostKept = $true }
} catch { }
if ($hostKept) { Ok '宿主开启前的既有数据保留（不被代理覆盖）' } else { Bad '宿主既有数据被覆盖（单写者交换丢失更新）' }

# ---- C. 关闭开关：代理确认退出，不再留孤儿 ----
$script:Cfg.netBackground = $false
try { Set-NetBackground $false } catch { }
$deadlineC = (Get-Date).AddSeconds(10)
while ((Get-Date) -lt $deadlineC -and (Test-AgentAlive)) { Start-Sleep -Milliseconds 250 }
if (-not (Test-AgentAlive)) { Ok '关闭后代理进程确认退出（无孤儿）' } else { Bad '关闭后代理进程仍在（孤儿代理，复现 2.2.16 P0）' }
if (-not (Test-Path -LiteralPath $stopPath)) { Ok '停止标志已清理' } else { Bad 'agent.stop 残留' }
$cC = $null
try { $cC = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($cC -and [string]$cC.writer -eq 'app') { Ok '关闭后租约回到宿主（writer=app）' } else { Bad ('关闭后租约异常: ' + ($cC | ConvertTo-Json -Compress)) }
if (-not $script:NetReadOnly) { Ok '关闭后宿主恢复写入模式' } else { Bad '关闭后宿主仍是只读' }

# ---- D. 关程序再打开（Sync-NetBackground 启动校正链路） ----
$script:Cfg.netBackground = $true
$script:StubTaskOn = $false   # 模拟重装/重启后任务缺失，由 Sync 重新注册
try { Sync-NetBackground } catch { Bad ('Sync 抛异常: ' + $_.Exception.Message) }
if ($script:StubTaskOn) { Ok 'Sync 重新注册任务（桩）' } else { Bad 'Sync 没有注册任务' }
if (Wait-ClaimWriter 'agent' 20) { Ok '重开后代理接管租约' } else { Bad '重开后代理没有接管租约（双等窗口）' }
# 真实应用里 Invoke-NetTick 每 5 秒跑一次写者判定；这里泵 tick（强制过 5 秒闸）等宿主转只读
$deadlineD = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $deadlineD -and -not $script:NetReadOnly) {
    $script:NetAgentLastCheck = $null
    try { Invoke-NetTick } catch { }
    Start-Sleep -Milliseconds 500
}
if ($script:NetReadOnly) { Ok '重开后宿主转只读' } else { Bad '重开后宿主没有进入只读' }
if (Test-AgentAlive) { Ok '重开后代理进程存活' } else { Bad '重开后代理进程未运行' }

# ---- E. 配置已关但代理残留 → Update-NetWriterMode 强制清理 ----
$script:Cfg.netBackground = $false   # 模拟回滚残留：不调用 Set-NetBackground，直接改配置
$deadlineE = (Get-Date).AddSeconds(20)
$cleaned = $false
while ((Get-Date) -lt $deadlineE) {
    Invoke-NetTick   # 每 5 秒判定一次；这里连跑几轮强制触发清理分支
    Start-Sleep -Milliseconds 500
    if (-not (Test-AgentAlive)) { $cleaned = $true; break }
}
if ($cleaned) { Ok 'enabled=false 时残留代理被强制清理' } else { Bad '残留代理没有被清理（会与宿主双写）' }
$cE = $null
try { $cE = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($cE -and [string]$cE.writer -eq 'app') { Ok '清理后租约回到宿主（writer=app）' } else { Bad ('清理后租约异常: ' + ($cE | ConvertTo-Json -Compress)) }
if (-not (Test-Path -LiteralPath $stopPath)) { Ok 'E 段停止标志已清理' } else { Bad 'E 段 agent.stop 残留' }

# ---- F. 用户关掉代理控制台窗口（= 进程被强杀、无 stop 标志）→ 宿主立即接管（2.2.18 · P2） ----
# 点窗口 X 不会走 agent.stop 契约：agent.json 心跳仍新鲜、state=running，但进程已死。
# 旧逻辑只看 ageSec，宿主要空等 NetAgentStaleSec（180 秒）才接管，这段时间无人累计。
$script:Cfg.netBackground = $true
try { Set-NetBackground $true } catch { }
if (Wait-ClaimWriter 'agent' 15 -and Wait-AgentState 'running' 15) { Ok 'F 段代理重新接管' } else { Bad 'F 段代理未能接管' }
if (Test-AgentAlive) {
    try { Stop-Process -Id $script:StubAgentProc.Id -Force -ErrorAction SilentlyContinue } catch { }
}
$deadlineF0 = (Get-Date).AddSeconds(5)
while ((Get-Date) -lt $deadlineF0 -and (Test-AgentAlive)) { Start-Sleep -Milliseconds 100 }
if (-not (Test-AgentAlive)) { Ok '强杀代理进程（模拟关窗口）' } else { Bad '模拟关窗口失败：代理仍存活' }
$fHbAge = -1
try {
    $jF = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($jF.heartbeat) { $fHbAge = [int]((Get-Date) - [datetime]$jF.heartbeat).TotalSeconds }
} catch { }
if ($fHbAge -ge 0 -and $fHbAge -lt $script:NetAgentStaleSec) {
    Ok ('心跳仍新鲜（' + $fHbAge + ' 秒）但进程已死：命中立即接管分支')
} else {
    Bad ('模拟场景不成立：心跳年龄 ' + $fHbAge + ' 秒')
}
$swF = [Diagnostics.Stopwatch]::StartNew()
$script:NetAgentLastCheck = $null
Invoke-NetTick
$swF.Stop()
if (-not $script:NetReadOnly) {
    Ok ('进程已死后立即恢复写入（' + $swF.ElapsedMilliseconds + ' ms，未等 180 秒）')
} else {
    Bad '宿主仍在只读，等待 stale 阈值才接管（2.2.17 残留 P2）'
}
$cF = $null
try { $cF = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($cF -and [string]$cF.writer -eq 'app') { Ok 'F 段租约立即回到宿主' } else { Bad ('F 段租约异常: ' + ($cF | ConvertTo-Json -Compress)) }

# ---- 清理 ----
if (Test-AgentAlive) { try { Stop-Process -Id $script:StubAgentProc.Id -Force -ErrorAction SilentlyContinue } catch { } }
$script:Cfg.netBackground = $false
try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-chain.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-chain.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
