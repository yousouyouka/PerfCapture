# 后台累计：计划任务、单写者租约、只读模式（2.2.15 · 批次 F2）
#
# 设计（规划书 §8.3）：
#   - 登录触发的用户级计划任务（2.2.26 起 RunLevel Highest：应用用量 KNET ETW 需管理员），经 PerfCaptureAgent.exe
#     无控制台地跑 src\agent\net-agent.ps1；找不到 helper 时退回 powershell.exe（旧包兼容）；
#   - 同一时刻只允许一个写者：traffic\collector.json 租约 + traffic\agent.json 心跳；
#   - 宿主开启后台后转「只读」：不累加、不落盘，每 10 秒重载 days.json 并推送 netTotals；
#   - 代理心跳超过 180 秒 → 记 WARN、宿主接管写入、清空计数器基线（防跨期重复计）。
#   - 任何一步失败都回滚为关闭并如实回报，绝不「假装已开启」。
#
# 文件：traffic\collector.json（租约）、traffic\agent.json（心跳/诊断）、traffic\agent.stop（停止标志）

$script:NetAgentTaskName = 'PerfCapture-NetAgent'
$script:NetReadOnly = $false
$script:NetAgentLastCheck = $null
$script:NetReadOnlyReloadAt = $null

function Get-NetTrafficFile([string]$Name) {
    $dir = $script:NetTrafficDir
    if (-not $dir) { $dir = Join-Path $script:DataDir 'traffic' }
    try { if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null } } catch { }
    return (Join-Path $dir $Name)
}

# GUI 子系统的无控制台启动器：自身没有窗口，用 CreateNoWindow 拉起真正的 PowerShell 代理。
# 不能复用 PerfCapture.exe —— 它带 requireAdministrator 清单，Limited 计划任务会弹 UAC。
function Get-NetAgentLauncher {
    $candidate = Join-Path $script:Root 'PerfCaptureAgent.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return ''
}

function Get-NetAgentExe {
    $launcher = Get-NetAgentLauncher
    if ($launcher) { return $launcher }
    return 'powershell.exe'
}

function Get-NetAgentScriptPath {
    return (Join-Path $script:Root 'src\agent\net-agent.ps1')
}

function Get-NetAgentTaskArgs {
    $agent = Get-NetAgentScriptPath
    $launcher = Get-NetAgentLauncher
    if ($launcher) { return ('-Script "' + $agent + '"') }
    # 旧包/源码无 helper 时的兜底；脚本内 Hide-AgentConsole 仍会尽量自隐藏。
    return ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $agent + '"')
}

# ---------- 租约 ----------
function Read-NetClaim {
    $path = Get-NetTrafficFile 'collector.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $j = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        $age = 999999
        if ($j.heartbeat) {
            try { $age = [int]((Get-Date) - [datetime]$j.heartbeat).TotalSeconds } catch { }
        }
        return @{
            writer    = [string]$j.writer
            pid       = [int]$j.pid
            since     = [string]$j.since
            heartbeat = [string]$j.heartbeat
            ageSec    = [math]::Max(0, $age)
            fresh     = ($age -le $script:NetClaimFreshSec)
        }
    } catch { return $null }
}

function Set-NetClaim([string]$Writer, [int]$ClaimPid, [string]$Since) {
    $path = Get-NetTrafficFile 'collector.json'
    $doc = [ordered]@{
        writer    = $Writer
        pid       = $ClaimPid
        since     = $Since
        heartbeat = (Get-Date).ToString('o')
    }
    try {
        $json = $doc | ConvertTo-Json -Depth 3 -Compress
        $tmp = $path + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $path -Force
        return $true
    } catch {
        Write-AppLog ('租约写入失败: ' + $_.Exception.Message) 'WARN'
        return $false
    }
}

# 自己持有，或 writer 为空/none，或租约已过期（> NetClaimFreshSec 秒）时可用。
# 语义与代理侧 Read-Claim 对齐（2.2.17 · P2）：writer='none' 表示「无写者」，是可用而非占用。
function Test-NetClaimAvailable([string]$Self) {
    $c = Read-NetClaim
    if (-not $c) { return $true }
    if ($c.writer -eq $Self) { return $true }
    if ($c.writer -eq '' -or $c.writer -eq 'none') { return $true }
    return (-not $c.fresh)
}

# ---------- 状态 ----------
function Get-NetAgentStatus {
    $enabled = $false
    try { $enabled = [bool]$script:Cfg.netBackground } catch { }
    $path = Get-NetTrafficFile 'agent.json'
    $age = -1; $agentPid = 0; $err = ''; $state = ''
    try {
        if (Test-Path -LiteralPath $path) {
            $j = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            $agentPid = [int]$j.pid
            $err = [string]$j.error
            try { $state = [string]$j.state } catch { }
            if ($j.heartbeat) {
                try { $age = [int]((Get-Date) - [datetime]$j.heartbeat).TotalSeconds } catch { }
            }
        }
    } catch { }
    # 心跳在 stale 阈值内且进程确实存活才算运行中：代理正常退出 / 被杀后，
    # agent.json 的心跳还会在阈值内残留一段时间，不能拿旧值冒充「运行中」（2.2.17 · P2）
    $procAlive = ($agentPid -gt 0 -and (Get-Process -Id $agentPid -ErrorAction SilentlyContinue))
    $hb = ($age -ge 0 -and $age -le $script:NetAgentStaleSec -and $procAlive)
    return @{
        enabled     = $enabled
        running     = $hb
        ageSec      = $age
        pid         = $agentPid
        error       = $err
        agentState  = $state
        heartbeatOk = $hb
        # 供 Update-NetWriterMode 判断「心跳还在但进程已死」（2.2.18 · P2）：
        # 用户关掉代理窗口时进程被直接终止，agent.json 心跳会残留到 stale 阈值，
        # 只看 ageSec 会让宿主白等 3 分钟、期间无人累计。
        procAlive   = [bool]$procAlive
    }
}

# ---------- 计划任务 ----------
function Test-NetAgentTaskCurrent {
    try {
        $t = Get-ScheduledTask -TaskName $script:NetAgentTaskName -ErrorAction SilentlyContinue
        if (-not $t) { return $false }
        $a = @($t.Actions | Select-Object -First 1)
        if (-not $a) { return $false }
        $wantExe = (Get-NetAgentExe).Trim('"')
        $actualExe = ([string]$a.Execute).Trim('"')
        if (Get-NetAgentLauncher) {
            # 有 helper 时必须精确匹配它：旧的 powershell.exe 动作也要被迁移掉
            $sameExe = ($actualExe.TrimEnd('\').ToLowerInvariant() -eq $wantExe.TrimEnd('\').ToLowerInvariant())
        } else {
            $sameExe = $actualExe.ToLowerInvariant().EndsWith('powershell.exe')
        }
        $sameArg = ([string]$a.Arguments).IndexOf('net-agent.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0
        # 2.2.26：应用用量 KNET ETW 需管理员，任务权限从 Limited 升到 Highest；
        # 旧的 Limited 任务必须被识别为「过期」并重建，否则应用用量在后台无法启动。
        $highest = $false
        try { $highest = ([string]$t.Principal.RunLevel -eq 'Highest') } catch { }
        return ($sameExe -and $sameArg -and $highest)
    } catch { return $false }
}

function Register-NetAgentTask {
    $agent = Get-NetAgentScriptPath
    if (-not (Test-Path -LiteralPath $agent)) { throw ('采集代理脚本不存在: ' + $agent) }
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { throw 'ScheduledTasks 模块不可用' }
    $userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute (Get-NetAgentExe) -Argument (Get-NetAgentTaskArgs)
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    # 2.2.26：KNET ETW 按进程统计需要管理员权限；代理提升为 Highest，一个进程同时管历史用量与应用用量
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Highest
    try {
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Hidden `
            -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    } catch {
        # 个别系统缺参数：退回最小集合，仍然保证隐藏与单实例
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    }
    Register-ScheduledTask -TaskName $script:NetAgentTaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Write-AppLog ('后台累计任务已注册（登录触发 · 管理员权限，供 KNET ETW 应用用量使用）: ' + $agent)
}

function Unregister-NetAgentTask {
    try {
        if (-not (Get-Command Unregister-ScheduledTask -ErrorAction SilentlyContinue)) { return }
        $t = Get-ScheduledTask -TaskName $script:NetAgentTaskName -ErrorAction SilentlyContinue
        if ($t) { Unregister-ScheduledTask -TaskName $script:NetAgentTaskName -Confirm:$false -ErrorAction Stop }
    } catch {
        Write-AppLog ('删除后台累计任务失败: ' + $_.Exception.Message) 'WARN'
    }
}

function Start-NetAgent {
    if (-not (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue)) { throw 'ScheduledTasks 模块不可用' }
    Start-ScheduledTask -TaskName $script:NetAgentTaskName -ErrorAction Stop
}

function Stop-NetAgent {
    $stopPath = Get-NetTrafficFile 'agent.stop'
    try {
        [IO.File]::WriteAllText($stopPath, (Get-Date).ToString('o'), (New-Object Text.UTF8Encoding($false)))
    } catch { }
    $agentPid = 0
    $st = Get-NetAgentStatus
    if ($st) { $agentPid = [int]$st.pid }
    for ($i = 0; $i -lt 10; $i++) {
        if ($agentPid -le 0) { break }
        if (-not (Get-Process -Id $agentPid -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }
    if ($agentPid -gt 0 -and (Get-Process -Id $agentPid -ErrorAction SilentlyContinue)) {
        try { Stop-Process -Id $agentPid -Force -ErrorAction SilentlyContinue } catch { }
        Write-AppLog ('后台累计代理未按时退出，已强制结束 pid=' + $agentPid) 'WARN'
    }
    # 被强杀时代理来不及删 stop 文件；这里清掉，否则下次启动会立刻退出
    try { Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue } catch { }
}

# ---------- 只读模式 ----------
function Enter-NetReadOnly {
    if ($script:NetReadOnly) { return }
    # 只在还有未落盘增量时才 flush：Set-NetBackground 已在交棒前 flush 过，
    # 这里若再无条件落盘，会在代理已接管租约后抢写 days.json（2.2.17 · P0 时序）
    if ($script:NetDayAcc.Count -gt 0) { try { Flush-NetStats } catch { } }
    $script:NetReadOnly = $true
    $script:NetDayAcc = @{}
    $script:NetLastTotals = @{}
    $script:NetReadOnlyReloadAt = $null
    Write-AppLog '后台累计已接管写入，本程序转只读（每 10 秒重载历史）'
    if ($script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
}

function Exit-NetReadOnly {
    if ($script:NetReadOnly) { Write-AppLog '本程序恢复网络统计写入' }
    $script:NetReadOnly = $false
    $script:NetDayAcc = @{}
    $script:NetLastTotals = @{}
    $script:NetReadOnlyReloadAt = $null
    try { [void](Import-NetDaysFile) } catch { }
    if ($script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
}

# 每 5 秒由 Invoke-NetTick 调用：判定写者、看护心跳、只读时重载
function Update-NetWriterMode {
    $enabled = $false
    try { $enabled = [bool]$script:Cfg.netBackground } catch { }
    if (-not $enabled) {
        if ($script:NetReadOnly) { Exit-NetReadOnly }
        # 配置已关但代理仍在（回滚残留 / 崩溃残留）：强制清理，绝不与宿主双写（2.2.17 · P0）
        $st = Get-NetAgentStatus
        $claim = Read-NetClaim
        $alive = ($st -and [int]$st.pid -gt 0 -and (Get-Process -Id ([int]$st.pid) -ErrorAction SilentlyContinue))
        if ($alive) {
            Write-AppLog '后台累计已关闭但代理进程仍在，强制停止残留代理' 'WARN'
            try { Stop-NetAgent } catch { }
            Unregister-NetAgentTask
        }
        if ($claim -and [string]$claim.writer -eq 'agent') {
            # 代理租约（无论新鲜与否）一律收回：宿主是唯一写者
            [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
        }
        return
    }
    $st = Get-NetAgentStatus
    if (-not $script:NetReadOnly) {
        if ($st.heartbeatOk) { Enter-NetReadOnly }
        elseif ([int]$st.ageSec -ge 0) {
            # 宿主是实际写者，但租约可能还挂在已退出的代理名下（崩溃残留）：
            # 立即收回，不留「租约写着 agent、实际是宿主在写」的空窗（2.2.17 · P0）
            $c = Read-NetClaim
            if ($c -and [string]$c.writer -eq 'agent') {
                [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
            }
        }
        return
    }
    if (-not $st.heartbeatOk) {
        # 进程已死就立即接管，不要空等 stale 阈值（2.2.18 · P2）：
        # 用户关掉代理的控制台窗口 = 进程被强杀，心跳残留但 procAlive=false。
        # ageSec < 0 表示没有心跳记录（还没启动过），不抢，避免误判。
        $procGone = ($st.ageSec -ge 0 -and -not [bool]$st.procAlive)
        if ($st.ageSec -gt $script:NetAgentStaleSec -or $procGone) {
            $why = if ($procGone) { '代理进程已退出' } else { ('心跳超时 ' + $st.ageSec + ' 秒') }
            Write-AppLog ('后台累计代理失联（' + $why + '），本程序接管写入') 'WARN'
            [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
            $script:NetLastTotals = @{}
            Exit-NetReadOnly
            try { Send-ToUi @{ type = 'status'; text = '后台累计代理无响应，已恢复本程序统计' } } catch { }
        }
        return
    }
    if (-not $script:NetReadOnlyReloadAt -or ((Get-Date) - $script:NetReadOnlyReloadAt).TotalSeconds -ge 10) {
        $script:NetReadOnlyReloadAt = Get-Date
        try { [void](Import-NetDaysFile) } catch { }
        # 告警恢复（2.2.17 · P1）：只读模式下落盘分支永不触发，阈值检查挂在每次重载后，
        # 否则「后台累计开启 = 今日/月/按接口三种告警全部静默失效」。
        if (Get-Command Invoke-NetAlertCheck -ErrorAction SilentlyContinue) {
            try { Invoke-NetAlertCheck } catch { }
        }
        if ($script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
    }
}

# ---------- 开关 ----------
function Wait-NetAgentHeartbeat([int]$Seconds = 5) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $st = Get-NetAgentStatus
        if ($st.heartbeatOk) { return $true }
        Start-Sleep -Milliseconds 300
    }
    return $false
}

function Set-NetBackground([bool]$Enabled) {
    if (-not $Enabled) {
        try { Stop-NetAgent } catch { }
        Unregister-NetAgentTask
        Exit-NetReadOnly
        [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
        $script:NetDayAcc = @{}
        $script:NetLastTotals = @{}
        # 2.2.26：应用用量随后台累计一起停，通知页面清除「运行中」状态
        if (Get-Command Send-NetAppUsage -ErrorAction SilentlyContinue) {
            try { $script:NetAppState = 'off'; Send-NetAppUsage } catch { }
        }
        Write-AppLog '后台累计已关闭（任务已注销，历史用量与应用用量均恢复本程序写入）'
        return
    }
    try {
        if (Get-Command Flush-NetStats -ErrorAction SilentlyContinue) { Flush-NetStats }
        $script:NetLastTotals = @{}
        # 开启前先交棒：租约置 none，让代理启动后能立即接管，不必等宿主租约过期（2.2.17 · P0）
        [void](Set-NetClaim 'none' 0 (Get-Date).ToString('o'))
        Register-NetAgentTask
        Start-NetAgent
        if (-not (Wait-NetAgentHeartbeat 5)) { throw '后台代理 5 秒内没有心跳' }
        Enter-NetReadOnly
        # 2.2.26：应用用量随后台累计一起在代理里跑（代理已提权，KNET ETW 可用）
        if (Get-Command Send-NetAppUsage -ErrorAction SilentlyContinue) {
            try { Send-NetAppUsage } catch { }
        }
        Write-AppLog '后台累计已开启（登录任务 · 管理员权限 · 历史用量与应用用量每 5 秒采样）'
    } catch {
        Write-AppLog ('后台累计开启失败，已回滚: ' + $_.Exception.Message) 'WARN'
        try { Stop-NetAgent } catch { }
        Unregister-NetAgentTask
        # 交棒出去的租约必须收回，否则代理退了之后 120 秒内没人认领（2.2.17 · P0）
        [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
        $script:NetReadOnly = $false
        try { $script:Cfg.netBackground = $false } catch { }
        $script:NetDayAcc = @{}
        $script:NetLastTotals = @{}
        try { Send-ToUi @{ type = 'status'; text = ('后台累计开启失败：' + $_.Exception.Message) } } catch { }
        if ($script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
    }
}

# 启动时校正（配置是唯一事实来源）：只做「注册/启动/清理」，不重复走开关动画
function Sync-NetBackground {
    $enabled = $false
    try { $enabled = [bool]$script:Cfg.netBackground } catch { }
    if (-not $enabled) {
        Unregister-NetAgentTask
        $script:NetReadOnly = $false
        # 只在租约可用（无写者 / 已过期）时认领；有新鲜代理租约时不抢，
        # 交给 Update-NetWriterMode 的关闭分支按「配置为准」清理（2.2.17 · P0）
        if (Test-NetClaimAvailable 'app') {
            [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
        }
        Update-NetWriterMode
        return
    }
    $taskStale = -not (Test-NetAgentTaskCurrent)
    if ($taskStale) {
        try { Register-NetAgentTask } catch { Write-AppLog ('后台累计任务注册失败: ' + $_.Exception.Message) 'WARN' }
    }
    $st = Get-NetAgentStatus
    if ($taskStale -and $st.heartbeatOk) {
        # 2.2.19：任务动作从 powershell.exe 迁移到无控制台 helper 时，旧进程仍在跑旧动作。
        # 让它体面落盘退出，再用新动作拉起，避免「任务已更新但本次登录仍用旧启动方式」。
        Write-AppLog '后台累计启动方式已升级，正在重启代理（无控制台启动器）'
        try { Stop-NetAgent } catch { }
        [void](Set-NetClaim 'none' 0 (Get-Date).ToString('o'))
        $st = Get-NetAgentStatus
    }
    if (-not $st.heartbeatOk) {
        # 代理没在跑：宿主先交棒（租约置 none）再拉起，让代理启动后立即接管，
        # 否则代理等宿主租约过期、宿主转只读等代理心跳，两边互相等（2.2.17 · P0）
        if (Test-NetClaimAvailable 'app') {
            [void](Set-NetClaim 'none' 0 (Get-Date).ToString('o'))
        }
        try { Start-NetAgent } catch { Write-AppLog ('后台累计任务启动失败: ' + $_.Exception.Message) 'WARN' }
    }
    Update-NetWriterMode
}
