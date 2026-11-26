# 后台累计：计划任务、单写者租约、只读模式（2.2.15 · 批次 F2）
#
# 设计（规划书 §8.3）：
#   - 登录触发的用户级计划任务（RunLevel Limited，不需要管理员），跑 src\agent\net-agent.ps1；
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

function Get-NetAgentExe {
    return 'powershell.exe'
}

function Get-NetAgentScriptPath {
    return (Join-Path $script:Root 'src\agent\net-agent.ps1')
}

function Get-NetAgentTaskArgs {
    return ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Get-NetAgentScriptPath) + '"')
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
            fresh     = ($age -le 120)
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

# 自己是持有者，或租约已过期（>120 秒）时可用
function Test-NetClaimAvailable([string]$Self) {
    $c = Read-NetClaim
    if (-not $c) { return $true }
    if ($c.writer -eq $Self) { return $true }
    return (-not $c.fresh)
}

# ---------- 状态 ----------
function Get-NetAgentStatus {
    $enabled = $false
    try { $enabled = [bool]$script:Cfg.netBackground } catch { }
    $path = Get-NetTrafficFile 'agent.json'
    $age = -1; $agentPid = 0; $err = ''
    try {
        if (Test-Path -LiteralPath $path) {
            $j = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            $agentPid = [int]$j.pid
            $err = [string]$j.error
            if ($j.heartbeat) {
                try { $age = [int]((Get-Date) - [datetime]$j.heartbeat).TotalSeconds } catch { }
            }
        }
    } catch { }
    $hb = ($age -ge 0 -and $age -le 120)
    return @{
        enabled     = $enabled
        running     = $hb
        ageSec      = [math]::Max(0, $age)
        pid         = $agentPid
        error       = $err
        heartbeatOk = $hb
    }
}

# ---------- 计划任务 ----------
function Test-NetAgentTaskCurrent {
    try {
        $t = Get-ScheduledTask -TaskName $script:NetAgentTaskName -ErrorAction SilentlyContinue
        if (-not $t) { return $false }
        $a = @($t.Actions | Select-Object -First 1)
        if (-not $a) { return $false }
        $sameExe = ([string]$a.Execute).ToLowerInvariant().EndsWith('powershell.exe')
        $sameArg = ([string]$a.Arguments).IndexOf('net-agent.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0
        $limited = $false
        try { $limited = ([string]$t.Principal.RunLevel -eq 'Limited') } catch { }
        return ($sameExe -and $sameArg -and $limited)
    } catch { return $false }
}

function Register-NetAgentTask {
    $agent = Get-NetAgentScriptPath
    if (-not (Test-Path -LiteralPath $agent)) { throw ('采集代理脚本不存在: ' + $agent) }
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { throw 'ScheduledTasks 模块不可用' }
    $userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute (Get-NetAgentExe) -Argument (Get-NetAgentTaskArgs)
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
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
    Write-AppLog ('后台累计任务已注册（登录触发 · 用户权限）: ' + $agent)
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
    try { Flush-NetStats } catch { }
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
        return
    }
    $st = Get-NetAgentStatus
    if (-not $script:NetReadOnly) {
        if ($st.heartbeatOk) { Enter-NetReadOnly }
        return
    }
    if (-not $st.heartbeatOk) {
        if ($st.ageSec -gt 180) {
            Write-AppLog ('后台累计代理心跳超时（' + $st.ageSec + ' 秒），本程序接管写入') 'WARN'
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
        Write-AppLog '后台累计已关闭（任务已注销，恢复本程序写入）'
        return
    }
    try {
        if (Get-Command Flush-NetStats -ErrorAction SilentlyContinue) { Flush-NetStats }
        $script:NetLastTotals = @{}
        Register-NetAgentTask
        Start-NetAgent
        if (-not (Wait-NetAgentHeartbeat 5)) { throw '后台代理 5 秒内没有心跳' }
        Enter-NetReadOnly
        Write-AppLog '后台累计已开启（登录任务 · 用户权限 · 每 5 秒采样）'
    } catch {
        Write-AppLog ('后台累计开启失败，已回滚: ' + $_.Exception.Message) 'WARN'
        try { Stop-NetAgent } catch { }
        Unregister-NetAgentTask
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
        [void](Set-NetClaim 'app' $PID (Get-Date).ToString('o'))
        return
    }
    if (-not (Test-NetAgentTaskCurrent)) {
        try { Register-NetAgentTask } catch { Write-AppLog ('后台累计任务注册失败: ' + $_.Exception.Message) 'WARN' }
    }
    $st = Get-NetAgentStatus
    if (-not $st.heartbeatOk) {
        try { Start-NetAgent } catch { Write-AppLog ('后台累计任务启动失败: ' + $_.Exception.Message) 'WARN' }
    }
    Update-NetWriterMode
}
