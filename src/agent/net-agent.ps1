# 后台流量累计代理（2.2.15 · 批次 F2）
#
# 由用户级计划任务在登录时拉起（RunLevel Limited，不需要管理员），无窗口常驻：
#   - 每 5 秒读一次网卡计数器，15 秒落盘一次；程序关着也继续累计。
#   - 只写 traffic\days.json，且必须持有 traffic\collector.json 租约（单写者），绝不与宿主并行写。
#   - 不加载 WinForms、不 dot-source 宿主；只依赖 net-store.ps1（宿主与代理共用存储层）。
#   - 任何异常只记日志与 agent.json 的 error 字段，不让任务层崩掉。
#
# 参数：-IntervalMs / -FlushSec / -DataDir / -Ticks / -ProviderScript / -ClaimWaitSec
#   -Ticks / -ProviderScript / -ClaimWaitSec 仅测试用；日常由计划任务无参启动。
# 停止：宿主写 traffic\agent.stop，本进程下一 tick 落盘退出并删除该文件。

param(
    [int]$IntervalMs = 5000,
    [int]$FlushSec = 15,
    [string]$DataDir = '',
    [int]$Ticks = 0,
    [string]$ProviderScript = '',
    [int]$ClaimWaitSec = 60
)

$ErrorActionPreference = 'Continue'

# ---------- 基础路径 ----------
if (-not $DataDir) { $DataDir = Join-Path $env:LOCALAPPDATA 'PerfCapture' }
$script:DataDir = $DataDir
$trafficDir = Join-Path $DataDir 'traffic'
$logDir = Join-Path $DataDir 'logs'
try { if (-not (Test-Path -LiteralPath $trafficDir)) { New-Item -ItemType Directory -Path $trafficDir -Force | Out-Null } } catch { }
try { if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } } catch { }
$script:LogPath = Join-Path $logDir 'net-agent.log'
$claimPath = Join-Path $trafficDir 'collector.json'
$statePath = Join-Path $trafficDir 'agent.json'
$stopPath = Join-Path $trafficDir 'agent.stop'

$script:StartedAt = (Get-Date).ToString('o')
$script:LastTick = ''
$script:AppVersion = '0.0.0'
try {
    $verPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'VERSION'
    if (Test-Path -LiteralPath $verPath) { $script:AppVersion = (Get-Content -LiteralPath $verPath -Raw -Encoding UTF8).Trim() }
} catch { }

# ---------- 日志（1 MB 轮转，只记启动/停止/异常/落盘失败） ----------
function Write-AgentLog([string]$Message) {
    try {
        if ((Test-Path -LiteralPath $script:LogPath) -and ((Get-Item -LiteralPath $script:LogPath).Length -gt 1048576)) {
            Move-Item -LiteralPath $script:LogPath -Destination ($script:LogPath + '.1') -Force
        }
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message + "`r`n"
        [IO.File]::AppendAllText($script:LogPath, $line, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Write-AgentJson([string]$Err = '') {
    $doc = [ordered]@{
        pid       = $PID
        startedAt = $script:StartedAt
        heartbeat = (Get-Date).ToString('o')
        lastTick  = $script:LastTick
        version   = $script:AppVersion
        error     = $Err
    }
    try {
        $tmp = $statePath + '.tmp'
        [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 3 -Compress), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $statePath -Force
    } catch { }
}

function Set-AgentClaim([string]$Writer, [int]$ClaimPid, [string]$Since) {
    $doc = [ordered]@{ writer = $Writer; pid = $ClaimPid; since = $Since; heartbeat = (Get-Date).ToString('o') }
    try {
        $tmp = $claimPath + '.tmp'
        [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 3 -Compress), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $claimPath -Force
    } catch { }
}

function Read-Claim {
    if (-not (Test-Path -LiteralPath $claimPath)) { return $null }
    try {
        $j = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $age = 999999
        if ($j.heartbeat) { try { $age = [int]((Get-Date) - [datetime]$j.heartbeat).TotalSeconds } catch { } }
        return @{ writer = [string]$j.writer; ageSec = [math]::Max(0, $age); fresh = ($age -le 120) }
    } catch { return $null }
}

# ---------- 单实例（占不到直接退出，不报错） ----------
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\PerfCapture-NetAgent')
    if (-not $mutex.WaitOne(0)) { exit 0 }
} catch { }

# ---------- 存储层 ----------
$store = Join-Path (Split-Path $PSScriptRoot -Parent) 'app\net-store.ps1'
if (-not (Test-Path -LiteralPath $store)) { Write-AgentLog '缺少 net-store.ps1，退出'; exit 1 }
. $store
$script:NetTrafficDir = $trafficDir
$script:NetDaysPath = Join-Path $trafficDir 'days.json'
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { Write-AgentLog ($lvl + ' ' + $m) }

# 保留天数只读配置；坏值 → 400（绝不写配置文件）
try {
    $cfgPath = Join-Path $DataDir 'PerfCapture.settings.json'
    if (Test-Path -LiteralPath $cfgPath) {
        $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $k = [int]$cfg.netKeepDays
        if ($k -ge 30 -and $k -le 3650) { $script:NetKeepDays = $k }
    }
} catch { }

# ---------- 租约（规则 2：新鲜 app 租约 → 等待重试，最多 3 次） ----------
$waited = 0
while ($true) {
    $c = Read-Claim
    if (-not $c -or $c.writer -ne 'app' -or -not $c.fresh) { break }
    if ($waited -ge 3) { Write-AgentLog '宿主仍持有租约，代理退出（不并行写）'; exit 0 }
    if ($ClaimWaitSec -le 0) { exit 0 }
    Write-AgentLog ('宿主持有租约，等待 ' + $ClaimWaitSec + ' 秒后重试')
    Start-Sleep -Seconds $ClaimWaitSec
    $waited++
}
$claimSince = (Get-Date).ToString('o')
Set-AgentClaim 'agent' $PID $claimSince
[void](Import-NetDaysFile)
$script:AgentDayKey = (Get-Date).ToString('yyyy-MM-dd')
$script:AgentAcc = @{}
$prev = @{}

function Flush-AgentStats {
    if ($script:AgentAcc.Count -eq 0) { return $true }
    if (-not $script:NetDays.ContainsKey($script:AgentDayKey)) { $script:NetDays[$script:AgentDayKey] = @{} }
    $node = $script:NetDays[$script:AgentDayKey]
    foreach ($idx in $script:AgentAcc.Keys) {
        $a = $script:AgentAcc[$idx]
        if (-not $node.ContainsKey($idx)) { $node[$idx] = @{ r = 0.0; s = 0.0 } }
        $node[$idx].r += [double]$a.r
        $node[$idx].s += [double]$a.s
    }
    $script:AgentAcc = @{}
    [void](Compress-NetExpiredDays)
    $ok = Save-NetDaysFile
    if (-not $ok) { Write-AgentLog '落盘失败（已重试），下一周期继续' }
    return $ok
}

# ---------- 计数器 ----------
# 测试注入：ProviderScript 只在这里 dot-source 一次（每 tick 重复 dot-source 会把假计数器序列重置）
$script:AgentUseProvider = $false
if ($ProviderScript -and (Test-Path -LiteralPath $ProviderScript)) {
    . $ProviderScript
    $script:AgentUseProvider = $true
}

function Get-AgentKind($m) {
    # 分类规则与 36-NetMetrics.ps1 的 Get-NetKind 保持一致：物理（wifi/ethernet）与虚拟分开标。
    if ($null -eq $m) { return 'other' }
    try { if ($m.Virtual) { return 'virtual' } } catch { }
    $mt = ''; $d = ''
    try { $mt = [string]$m.MediaType } catch { }
    try { $d = [string]$m.InterfaceDescription } catch { }
    if ($mt -match '802\.11' -or $d -match 'wi-?fi|wireless|802\.11') { return 'wifi' }
    if ($d -match 'bluetooth') { return 'bluetooth' }
    if ($mt -match '802\.3' -or $d -match 'ethernet|realtek|gigabit|2\.5g|10g') { return 'ethernet' }
    return 'other'
}

function Get-AgentCounters {
    if ($script:AgentUseProvider) {
        if (Get-Command Get-NetAgentCounters -ErrorAction SilentlyContinue) { return @(Get-NetAgentCounters) }
        return @()
    }
    $out = @()
    $meta = @{}
    try {
        foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
            try { $meta[[string]$a.Name] = $a } catch { }
        }
    } catch { }
    try {
        foreach ($s in @(Get-NetAdapterStatistics -ErrorAction SilentlyContinue)) {
            try {
                $m = $meta[[string]$s.Name]
                $idx = 0
                if ($m) { $idx = [int]$m.InterfaceIndex }
                if ($idx -le 1) { continue }
                $out += @{
                    ifIndex  = $idx
                    name     = [string]$s.Name
                    kind     = Get-AgentKind $m
                    recvTotal= [double]$s.ReceivedBytes
                    sentTotal= [double]$s.SentBytes
                }
            } catch { }
        }
    } catch { }
    return $out
}

# ---------- 主循环 ----------
Write-AgentLog ('代理启动 pid=' + $PID + ' 数据目录=' + $DataDir)
Write-AgentJson ''
$lastFlush = Get-Date
$stopRequested = $false
try {
    while ($true) {
        if (Test-Path -LiteralPath $stopPath) { $stopRequested = $true; break }
        try {
            $now = Get-Date
            $dayKey = $now.ToString('yyyy-MM-dd')
            if ($dayKey -ne $script:AgentDayKey) {
                [void](Flush-AgentStats)
                $script:AgentDayKey = $dayKey
                $prev = @{}
            }
            foreach ($c in @(Get-AgentCounters)) {
                try {
                    $idx = [int]$c.ifIndex
                    if ($idx -le 1) { continue }
                    if ($null -ne $c.name) { $script:NetMeta[$idx] = @{ name = [string]$c.name; kind = [string]$c.kind } }
                    $r = [double]$c.recvTotal
                    $s = [double]$c.sentTotal
                    $old = if ($prev.ContainsKey($idx)) { $prev[$idx] } else { $null }
                    if ($old) {
                        $dr = $r - [double]$old.r
                        $ds = $s - [double]$old.s
                        if ($dr -ge 0 -and $ds -ge 0 -and ($dr -gt 0 -or $ds -gt 0)) {
                            if (-not $script:AgentAcc.ContainsKey($idx)) { $script:AgentAcc[$idx] = @{ r = 0.0; s = 0.0 } }
                            $script:AgentAcc[$idx].r += $dr
                            $script:AgentAcc[$idx].s += $ds
                        }
                        # 计数器回退（网卡重连/驱动重置）：不累计，基线随新值走
                    }
                    $prev[$idx] = @{ r = $r; s = $s }
                } catch { }
            }
            $script:LastTick = $now.ToString('o')
            if ($script:AgentAcc.Count -gt 0 -and ($now - $lastFlush).TotalSeconds -ge $FlushSec) {
                [void](Flush-AgentStats)
                $lastFlush = Get-Date
            }
            # 心跳：每 tick 刷新 agent.json 与租约，宿主据此判定代理存活
            Write-AgentJson ''
            Set-AgentClaim 'agent' $PID $claimSince
        } catch {
            try { Write-AgentJson ($_.Exception.Message) } catch { }
            Write-AgentLog ('采样异常: ' + $_.Exception.Message)
        }
        if ($Ticks -gt 0) {
            $Ticks--
            if ($Ticks -le 0) { break }
        }
        $sleepLeft = [Math]::Max(100, $IntervalMs)
        while ($sleepLeft -gt 0) {
            if (Test-Path -LiteralPath $stopPath) { break }
            $step = [Math]::Min(100, $sleepLeft)
            Start-Sleep -Milliseconds $step
            $sleepLeft -= $step
        }
    }
} finally {
    [void](Flush-AgentStats)
    if ($stopRequested) { Write-AgentLog '收到停止标志，落盘退出' }
    Set-AgentClaim 'none' 0 (Get-Date).ToString('o')
    Write-AgentJson ''
    try { if (Test-Path -LiteralPath $stopPath) { Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue } } catch { }
    Write-AgentLog '代理退出'
    try { [void]$mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
}
exit 0
