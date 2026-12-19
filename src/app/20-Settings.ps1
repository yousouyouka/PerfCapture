# 配置读写：所有来自磁盘 / 前端的值都必须过校验，越界或类型不符就忽略并记日志

function New-DefaultConfig {
    [pscustomobject]@{
        theme = 'system'; seconds = 180; minimize = $true; sound = $true; skip = ''
        # 关闭窗口时缩小到托盘 / 开机自启（2.2.2）：默认都关闭，开关即生效
        closeToTray = $false; autoStart = $false
        # 采集预设：首次安装默认「专业」档（180 秒 / 预热 5 秒 / 全部采集项），与 capture-options.json 的 pro 一致
        # customBase = 自定义是从哪一档改出来的（界面显示「自定义 · 基于专业」用）
        preset = 'pro'; customBase = 'pro'; warmup = 5
        language = 'zh-CN'
        lastPid = 0; windowW = 1180; windowH = 780
        # 实时监控的「目标进程」：0 = 跟随前台窗口；>0 = 固定采这个进程（rtTargetName 只用于显示/日志）
        rtTargetPid = 0; rtTargetName = ''
        # 检查更新：auto 关掉后不再自动查；skippedVersion 是用户点过「跳过此版本」的版本号
        updateCheck = @{ auto = $true; lastCheckAt = ''; skippedVersion = '' }
        # 网络流量告警（2.2.0）：今日/本月累计（物理接口）超过阈值（MB）时提醒一次；0 = 关闭
        netAlertDayMB = 0; netAlertMonthMB = 0
        # 按接口每日阈值（2.2.9）：接口名 → MB；0 / 未配置 = 不单独提醒
        netAlertIfMB = @{}
        # 历史保留天数（2.2.9）：30–3650，默认 400；改小立即裁剪
        netKeepDays = 400
        # 后台累计（2.2.15；2.2.27 起默认开启）：由登录计划任务继续累计，关掉程序也不中断
        netBackground = $true
        # 应用用量（2.2.26）：默认开启，无独立开关；随 netBackground 由后台代理统一累计
        netAppUsage = $true
        # 统计区间（2.2.15 · G）：默认滚动 30 天；custom 才存固定起止日期
        netRange = @{ mode = 'last30'; from = ''; to = '' }
        # 接口筛选（2.2.15 · H）：接口名，'' = 全部；找不到时回落全部但不清空配置
        netIfFilter = ''
        # 总量口径（2.2.14 批次 B）：physical = 只算物理网卡（默认）；all = 含 VPN / 虚拟网卡。
        # 只影响 L1 合计数字（实时合计 / 今日 / 本月 / 历史 / 托盘），不折算、不去重。
        netTotalScope = 'physical'
        # 反向 DNS（2.2.1）：连接视图里把远程 IP 解析成主机名；默认关（隐私优先）
        netReverseDns = $false
        # webhook 通知（2.2.11）：默认关闭；只向白名单内的 HTTPS 地址发送文本摘要
        # 2.3.1 · P4：sysEvents = 采集期间发现系统错误时推送摘要，默认关
        webhook = @{ enabled = $false; url = ''; capture = $true; netAlert = $true; sysEvents = $false }
        # 系统日志检查（2.3.0 · P3）：默认关闭；range 只允许 1h/24h/7d；lastScanAt 仅记录上次扫描时间
        sysLogScan = @{ enabled = $false; range = '24h'; lastScanAt = '' }
        # 系统日志联动（2.3.1 · P4）：托盘提醒默认关；lastRun = 上次已提醒的采集标识（同一份采集只提醒一次）
        sysLogAlert = @{ tray = $false; lastRun = '' }
        # 浮窗：items 是 16 项逐项勾选（老配置的 metrics 四族会一次性迁移过来，见 55-Overlay.ps1）
        overlay     = @{ visible = $false; x = -1; y = -1; opacity = 0; collapsed = $false; anchor = 'tr'; px = 100; py = 0; fontSize = 'normal'; fontColor = 'white'; layout = 'linear'; items = @('fps', 'gpuutil', 'gputemp', 'gpupower', 'ram'); hotkey = @{ ctrl = $true; alt = $true; shift = $false; key = 'M' } }
        # 扩展中心：id -> 状态对象（status/reason/installedAt/updatedAt）。老配置没有就空表。
        # 键是扩展 id，不是固定字段——载入侧必须整块遍历属性，别只挑几个键（overlay 整块丢失的教训）。
        extensions  = @{}
        # 全局热键（2.1.16 → 2.2.1）：**默认关闭**；开启但未设置时宿主用默认组合键。
        # 键位只支持 F1–F12，避免和输入法/组合键冲突；enabled=false 时不注册任何组合键
        hotkeys     = @{
            enabled = $false
            start   = @{ ctrl = $true; alt = $true; shift = $false; key = 'F9' }
            stop    = @{ ctrl = $true; alt = $true; shift = $false; key = 'F10' }
        }
    }
}

# ---------- 校验 ----------
function ConvertTo-ConfigInt {
    param($Value)
    if ($null -eq $Value) { return $null }
    $n = 0
    if ([int]::TryParse([string]$Value, [ref]$n)) { return $n }
    return $null
}

function Set-ConfigValue {
    param([string]$Key, $Value)
    if ($null -eq $Value) { return }
    switch ($Key) {
        'theme' {
            if ($Value -in @('system', 'light', 'dark')) { $script:Cfg.theme = [string]$Value }
            else { Write-AppLog ("配置 theme=$Value 非法，已忽略") 'WARN' }
        }
        'language' {
            if ($Value -in @('zh-CN', 'en-US', 'ja-JP')) { $script:Cfg.language = [string]$Value }
            else { Write-AppLog ("配置 language=$Value 非法，已忽略") 'WARN' }
        }
        'seconds' {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 10 -and $n -le 1800) { $script:Cfg.seconds = $n }
            else { Write-AppLog ("配置 seconds=$Value 越界（10-1800），已忽略") 'WARN' }
        }
        'minimize' { if ($Value -is [bool]) { $script:Cfg.minimize = $Value } }
        'sound'    { if ($Value -is [bool]) { $script:Cfg.sound = $Value } }
        'closeToTray' { if ($Value -is [bool]) { $script:Cfg.closeToTray = $Value } }
        'autoStart'   { if ($Value -is [bool]) { $script:Cfg.autoStart = $Value; Set-PerfAutoStart $Value } }
        'skip'     { if ($Value -is [string]) { $script:Cfg.skip = $Value } }
        'preset'   {
            # 只接受清单里存在的档位；空串 = 自定义
            if ($Value -is [string] -and ($Value -eq '' -or $Value -in @('quick', 'standard', 'pro'))) { $script:Cfg.preset = [string]$Value }
            else { Write-AppLog ("配置 preset=$Value 非法，已忽略") 'WARN' }
        }
        'customBase' {
            # 自定义是从哪一档改出来的：只接受三档 id，非法值退回 standard
            if ($Value -is [string] -and ($Value -in @('quick', 'standard', 'pro'))) { $script:Cfg.customBase = [string]$Value }
        }
        'warmup'   {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 0 -and $n -le 30) { $script:Cfg.warmup = $n }
            else { Write-AppLog ("配置 warmup=$Value 越界（0–30），已忽略") 'WARN' }
        }
        'lastPid' {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 0) { $script:Cfg.lastPid = $n }
        }
        'windowW' {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 980 -and $n -le 10000) { $script:Cfg.windowW = $n }
            else { Write-AppLog ("配置 windowW=$Value 越界，已忽略") 'WARN' }
        }
        'windowH' {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 640 -and $n -le 10000) { $script:Cfg.windowH = $n }
            else { Write-AppLog ("配置 windowH=$Value 越界，已忽略") 'WARN' }
        }
        { $_ -in @('netAlertDayMB', 'netAlertMonthMB') } {
            # 0 = 关闭；上限 1,000,000 MB（约 1 TB）足够任何家用场景
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 0 -and $n -le 1000000) {
                if ($_ -eq 'netAlertDayMB') { $script:Cfg.netAlertDayMB = $n } else { $script:Cfg.netAlertMonthMB = $n }
            }
            else { Write-AppLog ("配置 $_=$Value 越界（0-1000000），已忽略") 'WARN' }
        }
        'netKeepDays' {
            $n = ConvertTo-ConfigInt $Value
            if ($null -ne $n -and $n -ge 30 -and $n -le 3650) {
                $script:Cfg.netKeepDays = $n
                if (Get-Command Set-NetRetention -ErrorAction SilentlyContinue) { Set-NetRetention $n }
            }
            else { Write-AppLog ("配置 netKeepDays=$Value 越界（30-3650），已忽略") 'WARN' }
        }
        'netAlertIfMB' {
            # 整块替换（2.2.9）：接口名 → 每日阈值 MB；空对象 = 全部清除。
            # 只收 1–1000000，最多 16 个接口；非法项跳过而不是整块丢弃。
            $pairs = @()
            if ($Value -is [hashtable]) {
                foreach ($k in @($Value.Keys)) { $pairs += ,@([string]$k, $Value[$k]) }
            } elseif ($Value -is [pscustomobject]) {
                foreach ($p in $Value.PSObject.Properties) { $pairs += ,@([string]$p.Name, $p.Value) }
            } else { return }
            $h = @{}
            foreach ($pair in $pairs) {
                $nm = ([string]$pair[0]).Trim()
                $n = ConvertTo-ConfigInt $pair[1]
                if (-not $nm -or $nm.Length -gt 64) { continue }
                if ($null -eq $n -or $n -le 0 -or $n -gt 1000000) { continue }
                if ($h.Count -ge 16) { break }
                $h[$nm] = $n
            }
            $script:Cfg.netAlertIfMB = $h
        }
        'netBackground' {
            # 后台累计开关（2.2.15 · F2）：只接受布尔；注册/启动失败时 Set-NetBackground 会把配置回滚为 false
            if ($Value -isnot [bool]) { return }
            $script:Cfg.netBackground = $Value
            if (Get-Command Set-NetBackground -ErrorAction SilentlyContinue) { Set-NetBackground $Value }
        }
        'netAppUsage' {
            # 2.2.26：无独立开关——应用用量随 netBackground 由后台代理统一启停。
            # 保留键只为老配置兼容：只落配置值，不再触发宿主侧独立 ETW 会话。
            if ($Value -isnot [bool]) { return }
            $script:Cfg.netAppUsage = $Value
        }
        'netRange' {
            # 统计区间（2.2.15 · G）：mode 五选一；custom 校验失败整块回退 last30 并记 WARN
            if ($Value -isnot [pscustomobject] -and $Value -isnot [hashtable]) { return }
            $mode = ([string]$Value.mode).ToLowerInvariant()
            if ($mode -notin @('last7', 'last30', 'thisMonth', 'last90', 'custom')) { $mode = 'last30' }
            $from = [string]$Value.from
            $to = [string]$Value.to
            if ($mode -eq 'custom') {
                $ok = $false
                try {
                    $d1 = [datetime]::ParseExact($from, 'yyyy-MM-dd', $null)
                    $d2 = [datetime]::ParseExact($to, 'yyyy-MM-dd', $null)
                    $ok = ($d1 -le $d2) -and ($d2 -le (Get-Date).Date) -and (($d2 - $d1).Days -le 365)
                } catch { }
                if (-not $ok) {
                    Write-AppLog ('配置 netRange 非法（' + $from + ' → ' + $to + '），已回退近 30 天') 'WARN'
                    $mode = 'last30'; $from = ''; $to = ''
                }
            } else {
                $from = ''; $to = ''
            }
            $script:Cfg.netRange = @{ mode = $mode; from = $from; to = $to }
            if ((Get-Command Send-NetTotals -ErrorAction SilentlyContinue) -and $script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
        }
        'netIfFilter' {
            # 接口筛选（2.2.15 · H）：只存接口名；当前不存在也保留配置（界面提示不可用）
            if ($Value -isnot [string]) { return }
            $nm = ([string]$Value).Trim()
            if ($nm.Length -gt 64) { $nm = $nm.Substring(0, 64) }
            $script:Cfg.netIfFilter = $nm
            if ((Get-Command Send-NetTotals -ErrorAction SilentlyContinue) -and $script:NetConsumers.ContainsKey('page')) { Send-NetTotals }
        }
        'netReverseDns' { if ($Value -is [bool]) { $script:Cfg.netReverseDns = $Value; if (Get-Command Set-NetReverseDns -ErrorAction SilentlyContinue) { Set-NetReverseDns $Value } } }
        'netTotalScope' {
            # 只认两个口径值；非法值一律忽略，老配置缺键由 New-DefaultConfig 兜底为 physical
            $scope = ([string]$Value).ToLowerInvariant()
            if ($scope -in @('physical', 'all')) {
                $script:Cfg.netTotalScope = $scope
                if (Get-Command Set-NetTotalScope -ErrorAction SilentlyContinue) { Set-NetTotalScope $scope }
            }
            else { Write-AppLog ("配置 netTotalScope=$Value 非法（physical/all），已忽略") 'WARN' }
        }
        'webhook' {
            # 整块字段级覆盖（2.2.11）：开关 / URL / 事件勾选；URL 必须过白名单（模块未加载时先原样保存，
            # 发送前还有一次 Test-WebhookUrl 兜底，非法地址永远不会被请求）
            if ($Value -isnot [pscustomobject] -and $Value -isnot [hashtable]) { return }
            $wh = $script:Cfg.webhook
            if ($null -eq $wh) {
                $wh = @{ enabled = $false; url = ''; capture = $true; netAlert = $true; sysEvents = $false }
                $script:Cfg.webhook = $wh
            }
            if ($null -ne $Value.enabled) { $wh.enabled = [bool]$Value.enabled }
            if ($null -ne $Value.capture) { $wh.capture = [bool]$Value.capture }
            if ($null -ne $Value.netAlert) { $wh.netAlert = [bool]$Value.netAlert }
            if ($null -ne $Value.sysEvents) {
                if ($Value.sysEvents -is [bool]) { $wh.sysEvents = [bool]$Value.sysEvents }
                else { Write-AppLog ("配置 webhook.sysEvents=$($Value.sysEvents) 非布尔，已忽略") 'WARN' }
            }
            if ($null -ne $Value.url) {
                $u = ([string]$Value.url).Trim()
                if ($u.Length -gt 512) { $u = $u.Substring(0, 512) }
                $okUrl = $true
                if (Get-Command Test-WebhookUrl -ErrorAction SilentlyContinue) { $okUrl = Test-WebhookUrl $u }
                if ($u -eq '' -or $okUrl) { $wh.url = $u }
                else { Write-AppLog ('webhook 地址被拒绝（仅支持内置白名单内的 HTTPS 地址）: ' + $u) 'WARN' }
            }
        }
        'sysLogScan' {
            # 系统日志检查（2.3.0 · P3）：字段级覆盖；enabled 必须是 bool，range ∈ 1h/24h/7d，
            # 非法值忽略并记日志（不静默写坏）；缺字段保留已有值（老配置补缺由默认值兜底）
            if ($Value -isnot [pscustomobject] -and $Value -isnot [hashtable]) { return }
            $sl = $script:Cfg.sysLogScan
            if ($null -eq $sl) { $sl = @{ enabled = $false; range = '24h'; lastScanAt = '' }; $script:Cfg.sysLogScan = $sl }
            if ($null -ne $Value.enabled) {
                if ($Value.enabled -is [bool]) { $sl.enabled = [bool]$Value.enabled }
                else { Write-AppLog ("配置 sysLogScan.enabled=$($Value.enabled) 非布尔，已忽略") 'WARN' }
            }
            if ($null -ne $Value.range) {
                $r = ([string]$Value.range).ToLowerInvariant()
                if ($r -in @('1h', '24h', '7d')) { $sl.range = $r }
                else { Write-AppLog ("配置 sysLogScan.range=$($Value.range) 非法（1h/24h/7d），已忽略") 'WARN' }
            }
            if ($null -ne $Value.lastScanAt) {
                $at = ([string]$Value.lastScanAt).Trim()
                if ($at.Length -le 32) { $sl.lastScanAt = $at }
            }
        }
        'sysLogAlert' {
            # 系统日志联动（2.3.1 · P4）：tray 必须 bool（默认关）；lastRun 只记录内部采集标识
            if ($Value -isnot [pscustomobject] -and $Value -isnot [hashtable]) { return }
            $sa = $script:Cfg.sysLogAlert
            if ($null -eq $sa) { $sa = @{ tray = $false; lastRun = '' }; $script:Cfg.sysLogAlert = $sa }
            if ($null -ne $Value.tray) {
                if ($Value.tray -is [bool]) { $sa.tray = [bool]$Value.tray }
                else { Write-AppLog ("配置 sysLogAlert.tray=$($Value.tray) 非布尔，已忽略") 'WARN' }
            }
            if ($null -ne $Value.lastRun) {
                $lr = ([string]$Value.lastRun).Trim()
                if ($lr.Length -le 128) { $sa.lastRun = $lr }
            }
        }
        'hotkeys' {
            # 整块校验（2.2.1：采集设置里的热键编辑随 saveSettings 走）；
            # 键名只认 F1–F12，非法保留原值并记日志；改完即时重注册
            if ($Value -isnot [pscustomobject] -and $Value -isnot [hashtable]) { return }
            $hk = $script:Cfg.hotkeys
            if ($null -ne $Value.enabled) { $hk.enabled = [bool]$Value.enabled }
            foreach ($side in 'start', 'stop') {
                $v = $Value.$side
                if ($null -eq $v) { continue }
                $key = ([string]$v.key).ToUpperInvariant()
                if ($key -match '^F([1-9]|1[0-2])$') {
                    $hk[$side] = @{ ctrl = [bool]$v.ctrl; alt = [bool]$v.alt; shift = [bool]$v.shift; key = $key }
                } else {
                    Write-AppLog ("热键 $side 的键名非法（$key），保留原值") 'WARN'
                }
            }
            if (Get-Command Register-PerfHotkeys -ErrorAction SilentlyContinue) { try { [void](Register-PerfHotkeys) } catch { } }
        }
        default { Write-AppLog ("未知配置项 $Key，已忽略") 'WARN' }
    }
}

# ---------- 开机自启（2.2.5）----------
# 程序自身必须提权（PresentMon 需要 ETW），而 HKCU Run 只能以普通权限拉起：
# 登录时先起 launcher，再被 10-Bootstrap 的 RunAs 拦在 UAC —— 登录瞬间往往没人点确认，
# 于是「开了自启却没启动」。改用计划任务（登录触发 + RunLevel Highest），由 Windows 直接
# 以管理员身份拉起，不弹 UAC。计划任务建不了时才退回 Run 登录项（会弹 UAC，日志明确标注）。
$script:AutoStartTaskName = 'PerfCapture-Autostart'
$script:AutoStartRunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

function Get-PerfAutoStartExe {
    $candidates = @(
        (Join-Path $script:Root 'PerfCapture.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\PerfCapture\PerfCapture.exe')
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

function Remove-PerfAutoStartRunValue {
    try {
        if (Test-Path -LiteralPath $script:AutoStartRunKey) {
            Remove-ItemProperty -Path $script:AutoStartRunKey -Name 'PerfCapture' -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Remove-PerfAutoStartTask {
    try {
        if (-not (Get-Command Unregister-ScheduledTask -ErrorAction SilentlyContinue)) { return }
        $t = Get-ScheduledTask -TaskName $script:AutoStartTaskName -ErrorAction SilentlyContinue
        if ($t) { Unregister-ScheduledTask -TaskName $script:AutoStartTaskName -Confirm:$false -ErrorAction Stop }
    } catch {
        Write-AppLog ('删除开机自启任务失败: ' + $_.Exception.Message) 'WARN'
    }
}

# 任务是否已经是「当前 exe + --autostart + 最高权限」：是就不重复写，避免每次启动都改计划任务
function Test-PerfAutoStartTaskCurrent {
    param([string]$Exe)
    try {
        $t = Get-ScheduledTask -TaskName $script:AutoStartTaskName -ErrorAction SilentlyContinue
        if (-not $t) { return $false }
        $a = @($t.Actions | Select-Object -First 1)
        if (-not $a) { return $false }
        $sameExe = ([string]$a.Execute -eq $Exe)
        $sameArg = ([string]$a.Arguments).Trim() -eq '--autostart'
        $highest = $false
        try { $highest = ([string]$t.Principal.RunLevel -eq 'Highest') } catch { }
        return ($sameExe -and $sameArg -and $highest)
    } catch { return $false }
}

function Set-PerfAutoStart {
    param([bool]$Enabled)
    if (-not $Enabled) {
        Remove-PerfAutoStartTask
        Remove-PerfAutoStartRunValue
        Write-AppLog '开机自启已关闭（计划任务与登录项均已清理）'
        return
    }
    $exe = Get-PerfAutoStartExe
    if (-not $exe) {
        Write-AppLog '开机自启：未找到 PerfCapture.exe（开发态），未写入计划任务' 'WARN'
        return
    }
    if (Test-PerfAutoStartTaskCurrent $exe) {
        # 已经是正确任务：顺手清掉 2.2.4 及更早写下的 Run 值，避免登录时启动两份
        Remove-PerfAutoStartRunValue
        return
    }
    try {
        if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { throw 'ScheduledTasks 模块不可用' }
        $userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action = New-ScheduledTaskAction -Execute $exe -Argument '--autostart'
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
        $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
        Register-ScheduledTask -TaskName $script:AutoStartTaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Remove-PerfAutoStartRunValue
        Write-AppLog ('开机自启已开启（计划任务 · 最高权限 · 登录时）: ' + $exe + ' --autostart')
    } catch {
        # 兜底：写回 HKCU Run。这条路径登录时会弹 UAC，但总比完全不启动好。
        # 先清掉可能残留的旧任务，避免「任务 + 登录项」同时拉起两份。
        Remove-PerfAutoStartTask
        try {
            if (-not (Test-Path -LiteralPath $script:AutoStartRunKey)) { New-Item -Path $script:AutoStartRunKey -Force | Out-Null }
            $cmd = '"' + $exe + '" --autostart'
            Set-ItemProperty -Path $script:AutoStartRunKey -Name 'PerfCapture' -Value $cmd -Type String
            Write-AppLog ('计划任务创建失败，已退回登录项（登录时会弹 UAC）: ' + $_.Exception.Message) 'WARN'
        } catch {
            Write-AppLog ('开机自启设置失败: ' + $_.Exception.Message) 'WARN'
        }
    }
}

function Sync-PerfAutoStart {
    if ([bool]$script:Cfg.autoStart) {
        Set-PerfAutoStart $true
    } else {
        # 关闭态只清理、不创建；每次启动都执行也不会产生写入
        Remove-PerfAutoStartTask
        Remove-PerfAutoStartRunValue
    }
}

# ---------- 载入 ----------
$script:Cfg = New-DefaultConfig
if (Test-Path $script:CfgPath) {
    try {
        $j = Get-Content $script:CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        # 与 60-Capture.ps1 的 saveSettings 白名单保持一致：preset / customBase / warmup
        # 以前只写不读，重启后又被默认值覆盖（用户选的档位与预热时长静默丢失）。
        foreach ($k in 'theme', 'language', 'seconds', 'minimize', 'sound', 'skip',
                       'preset', 'customBase', 'warmup', 'lastPid', 'windowW', 'windowH',
                       'netAlertDayMB', 'netAlertMonthMB', 'netAlertIfMB', 'netKeepDays', 'netBackground', 'netAppUsage', 'netRange', 'netIfFilter', 'netReverseDns', 'netTotalScope', 'webhook', 'sysLogScan', 'sysLogAlert',
                       'closeToTray', 'autoStart') {
            if ($null -ne $j.$k) { Set-ConfigValue $k $j.$k }
        }
        # 实时监控目标进程（新增键，老配置没有就用默认 0 = 跟随前台）
        $rtp = ConvertTo-ConfigInt $j.rtTargetPid
        if ($null -ne $rtp -and $rtp -ge 0 -and $rtp -le 1000000) { $script:Cfg.rtTargetPid = $rtp }
        if ($null -ne $j.rtTargetName) { $script:Cfg.rtTargetName = [string]$j.rtTargetName }
        if ($null -ne $j.overlay) {
            foreach ($ok in $j.overlay.PSObject.Properties) { $script:Cfg.overlay[$ok.Name] = $ok.Value }
            # 老配置只有 metrics 四族、没有 items：删掉默认 items，交给 55-Overlay 走「族 → 项」迁移；
            # 否则用户以前选的四族会被新版本的默认 6 项顶掉。
            if ($null -ne $j.overlay.metrics -and $null -eq $j.overlay.items) {
                if ($script:Cfg.overlay -is [hashtable]) { [void]$script:Cfg.overlay.Remove('items') }
            }
        }
        # 全局热键（2.1.16）：整块读；键名只认 F1–F12，非法就保留默认并记日志。
        # 字段级覆盖而不是整块替换——老配置缺 shift 时不该把它当 false 以外的值。
        if ($null -ne $j.hotkeys) {
            if ($null -ne $j.hotkeys.enabled) { $script:Cfg.hotkeys.enabled = [bool]$j.hotkeys.enabled }
            foreach ($side in 'start', 'stop') {
                $v = $j.hotkeys.$side
                if ($null -eq $v) { continue }
                $key = ([string]$v.key).ToUpperInvariant()
                if ($key -match '^F([1-9]|1[0-2])$') {
                    $script:Cfg.hotkeys[$side] = @{ ctrl = [bool]$v.ctrl; alt = [bool]$v.alt; shift = [bool]$v.shift; key = $key }
                } else {
                    Write-AppLog ("热键 $side 的键名非法（$key），保留默认") 'WARN'
                }
            }
        }
        # 扩展状态：整块遍历属性（每个 id 一项），不做固定键挑选——否则新增扩展装过一次后重启就丢。
        # ConvertFrom-Json 对空对象返回 PSCustomObject，要把每个属性拷进 hashtable 供 80-Extensions 用。
        if ($null -ne $j.extensions) {
            foreach ($ek in $j.extensions.PSObject.Properties) {
                $v = $ek.Value
                # 状态对象可能带嵌套属性，转成 hashtable 保留（status / reason / installedAt / updatedAt）
                if ($v -is [pscustomobject]) {
                    $h = @{}
                    foreach ($vp in $v.PSObject.Properties) { $h[$vp.Name] = $vp.Value }
                    $script:Cfg.extensions[$ek.Name] = $h
                } else {
                    $script:Cfg.extensions[$ek.Name] = $v
                }
            }
        }
        Write-AppLog ('配置已载入: ' + $script:CfgPath)
    } catch {
        Write-AppLog ('配置解析失败，改用默认值: ' + $_.Exception.Message) 'ERROR'
    }
}

function Save-Config {
    try {
        $script:Cfg | ConvertTo-Json -Depth 4 | Set-Content -Path $script:CfgPath -Encoding UTF8
    } catch {
        Write-AppLog ('配置保存失败: ' + $_.Exception.Message) 'ERROR'
    }
}
