# 系统日志检查（P1 · 数据层）
#
# 规则见《系统日志检查功能规划.md》§2/§4。要点：
#   - 唯一来源：Get-WinEvent 只读本机 System / Application 日志；不读 Security、不写日志、不解析 evtx 文件。
#   - 白名单数据驱动：$script:SysEventRules 是唯一事件表；新增事件只改表，不改查询代码。
#   - 查询失败与「查成功但没有匹配事件」必须分开：前者 ok=false + reason，后者 ok=true + 空 items。
#   - 窗口外的事件一律不显示；同 provider+id 5 分钟内的事件聚合，避免刷屏。
#   - 结论只说「可能相关」，不做因果诊断、不写事件原文到网络。
#   - 纯函数（ConvertFrom-SysEventXml / Get-SysEventFindings）可用合成数据单测，不依赖真机出过错。

# 规则表：一条 = 一个白名单条目。
# provider 数组（OR）；id 数组（OR），id=@(0) 表示不限 ID、按 Provider 全收。
# key 是 i18n 后缀；title/explain 是中文基准，前端按 i18nKey 取三语文案、缺了回落 title。
$script:SysEventRules = @(
    @{ log = 'System'; provider = @('Microsoft-Windows-WHEA-Logger'); id = @(0);
       category = 'hardware'; level = 'error'; key = 'hardware';
       title = '硬件错误'; explain = '硬件报告了错误，可能与供电、PCIe 或内存有关'; max = 200 },
    # 41 与 6008 的 Provider 不同，必须拆成两条规则，否则 FilterHashtable 交叉匹配查不到
    @{ log = 'System'; provider = @('Microsoft-Windows-Kernel-Power'); id = @(41);
       category = 'power'; level = 'warn'; key = 'uncleanShutdown';
       title = '异常关机'; explain = '上次不是正常关机'; max = 100 },
    @{ log = 'System'; provider = @('EventLog'); id = @(6008);
       category = 'power'; level = 'warn'; key = 'uncleanShutdown';
       title = '异常关机'; explain = '上次不是正常关机'; max = 100 },
    @{ log = 'System'; provider = @('Microsoft-Windows-Kernel-Power'); id = @(105);
       category = 'power'; level = 'info'; key = 'powerChange';
       title = '电源状态变化'; explain = '电源状态变了（掉电或切到电池）'; max = 100 },
    @{ log = 'Application'; provider = @('Application Error'); id = @(1000);
       category = 'crash'; level = 'error'; key = 'appCrash';
       title = '程序崩溃'; explain = '某个程序崩溃了'; max = 100 },
    @{ log = 'Application'; provider = @('Windows Error Reporting'); id = @(1001);
       category = 'crash'; level = 'error'; key = 'appCrash';
       title = '程序崩溃'; explain = '某个程序崩溃了'; max = 100 },
    @{ log = 'System'; provider = @('nvlddmkm'); id = @(4101);
       category = 'gpu'; level = 'warn'; key = 'gpuReset';
       title = '显卡驱动重置'; explain = '显卡驱动刚刚重启过，画面可能卡住过'; max = 100 },
    @{ log = 'System'; provider = @('Microsoft-Windows-WER-SystemErrorReporting'); id = @(117, 141);
       category = 'gpu'; level = 'warn'; key = 'gpuReset';
       title = '显卡驱动重置'; explain = '显卡驱动刚刚重启过，画面可能卡住过'; max = 100 },
    @{ log = 'System'; provider = @('Microsoft-Windows-Kernel-Processor-Power'); id = @(37);
       category = 'cpu'; level = 'warn'; key = 'cpuThrottle';
       title = 'CPU 固件限速'; explain = '固件限制了处理器性能，原因未知'; max = 100 },
    @{ log = 'System'; provider = @('Disk'); id = @(7, 11, 51, 55);
       category = 'disk'; level = 'warn'; key = 'diskError';
       title = '磁盘错误'; explain = '磁盘读写报错，可能影响加载速度'; max = 100 }
)

$script:SysEventAggregateWindowSec = 300   # 同 provider+id 5 分钟内的事件聚合为一条
$script:SysEventMaxPerLog = 500            # 每个日志最多取多少条；触顶置 truncated

# 只读探测：用一次最简单的读取判定日志是否可读。
# 不靠错误文案（系统语言会变），靠行为——与 cpu-throttle.ps1 同一纪律。
function Test-SysEventLogReadable {
    try {
        $null = Get-WinEvent -LogName 'System' -MaxEvents 1 -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

# 纯函数：从事件 XML 的 EventData.Data 提取 name -> value 摘要。
# 带 Name 的节点是 XmlElement；只有位置、没有 Name 的节点会被适配成 string。
function ConvertFrom-SysEventXml([string]$XmlText) {
    $out = [ordered]@{ ok = $false; detail = ''; fields = @{} }
    if (-not $XmlText) { $out.detail = 'empty'; return $out }
    try { $x = [xml]$XmlText } catch { $out.detail = 'bad xml'; return $out }
    $ed = $x.Event.EventData
    if ($null -eq $ed) { $out.detail = 'no eventdata'; return $out }
    $nodes = @($ed.Data)
    if ($nodes.Count -eq 0) { $out.detail = 'no data'; return $out }
    $fields = @{}
    $idx = 0
    foreach ($n in $nodes) {
        $idx++
        if ($n -is [string]) { $fields['Data' + $idx] = [string]$n; continue }
        $name = [string]$n.Name
        if (-not $name) { $name = 'Data' + $idx }
        $fields[$name] = [string]$n.'#text'
    }
    $out.fields = $fields
    $out.ok = $true
    return $out
}

# evidence：取前 4 个字段摘要，单值截到 80 字符，避免把原始 XML 全量带进报告
function Format-SysEventEvidence($Fields) {
    if (-not $Fields -or $Fields.Count -eq 0) { return '' }
    $parts = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($k in $Fields.Keys) {
        $i++
        if ($i -gt 4) { break }
        $v = [string]$Fields[$k]
        if ($v.Length -gt 80) { $v = $v.Substring(0, 80) + '…' }
        [void]$parts.Add([string]$k + '=' + $v)
    }
    return ($parts -join '; ')
}

# 纯函数：判断一条事件是否命中某条规则
function Test-SysEventRuleMatch($Event, $Rule) {
    $p = [string]$Event.ProviderName
    if (@($Rule.provider) -notcontains $p) { return $false }
    $ids = @($Rule.id)
    if ($ids.Count -eq 1 -and [int]$ids[0] -eq 0) { return $true }
    return ($ids -contains [int]$Event.Id)
}

# 聚合一条：保持 §4.1 的固定字段，只增 count/firstAt/lastAt
function New-SysEventAggregate($Bucket) {
    $first = $Bucket[0]
    $last = $Bucket[$Bucket.Count - 1]
    return [ordered]@{
        at       = [string]$first.at
        source   = [string]$first.source
        log      = [string]$first.log
        provider = [string]$first.provider
        id       = [int]$first.id
        level    = [string]$first.level
        category = [string]$first.category
        title    = [string]$first.title
        i18nKey  = [string]$first.i18nKey
        explain  = [string]$first.explain
        evidence = [string]$first.evidence
        count    = [int]$Bucket.Count
        firstAt  = [string]$first.firstAt
        lastAt   = [string]$last.lastAt
    }
}

# 纯函数：同 provider+id 的事件按 5 分钟窗口聚合（相邻间隔超阈值就切新组）
function Get-SysEventAggregated($Items) {
    $groups = @{}
    foreach ($it in $Items) {
        $k = [string]$it.provider + '|' + [string]$it.id
        if (-not $groups.ContainsKey($k)) { $groups[$k] = New-Object System.Collections.ArrayList }
        [void]$groups[$k].Add($it)
    }
    $result = New-Object System.Collections.ArrayList
    foreach ($k in $groups.Keys) {
        $list = @($groups[$k] | Sort-Object { [datetime]$_.at })
        $bucket = @()
        $lastT = [datetime]::MinValue
        foreach ($it in $list) {
            $t = [datetime]$it.at
            if ($bucket.Count -gt 0 -and ($t - $lastT).TotalSeconds -gt $script:SysEventAggregateWindowSec) {
                [void]$result.Add((New-SysEventAggregate $bucket))
                $bucket = @()
            }
            $bucket += $it
            $lastT = $t
        }
        if ($bucket.Count -gt 0) { [void]$result.Add((New-SysEventAggregate $bucket)) }
    }
    return @($result | Sort-Object { [datetime]$_.at })
}

# 主入口：按日志一次查询 + 内存白名单过滤（2 次 Get-WinEvent，避免逐规则查询拖慢）
# 返回 §4.4 契约：{ ok, reason, scannedFrom, scannedTo, items, truncated, source }
function Get-SysEvents([datetime]$From, [datetime]$To, [int]$MaxEvents = 0) {
    $base = [ordered]@{
        ok = $false; reason = ''; scannedFrom = ''; scannedTo = ''
        items = @(); truncated = $false; source = 'winevent'
    }
    if (-not $From -or -not $To -or $To -lt $From) { $base.reason = 'invalidWindow'; return $base }
    $base.scannedFrom = $From.ToString('yyyy-MM-dd HH:mm:ss')
    $base.scannedTo = $To.ToString('yyyy-MM-dd HH:mm:ss')
    if ($MaxEvents -le 0) { $MaxEvents = $script:SysEventMaxPerLog }

    $logs = @('System', 'Application')
    $raw = New-Object System.Collections.ArrayList
    $logReadable = $null
    $readFail = 0
    foreach ($logName in $logs) {
        try {
            $ev = @(Get-WinEvent -FilterHashtable @{
                    LogName = $logName; StartTime = $From; EndTime = $To
                } -MaxEvents $MaxEvents -ErrorAction Stop)
            [void]$raw.AddRange($ev)
            if ($ev.Count -ge $MaxEvents) { $base.truncated = $true }
        } catch {
            # 「没有匹配事件」与「日志读不了」分开：用一次最简单的读取来判定，不靠错误文案
            if ($null -eq $logReadable) { $logReadable = Test-SysEventLogReadable }
            if (-not $logReadable) { $readFail++ }
        }
    }
    if ($readFail -ge $logs.Count) {
        $base.reason = 'logUnavailable'
        return $base
    }
    $base.ok = $true

    $items = New-Object System.Collections.ArrayList
    foreach ($e in $raw) {
        $t = [datetime]$e.TimeCreated
        # 窗口外的事件一律不显示（FilterHashtable 已过滤一次，这里再兜底防精度边界）
        if ($t -lt $From -or $t -gt $To) { continue }
        $hit = $null
        foreach ($rule in $script:SysEventRules) {
            if ([string]$rule.log -ne [string]$e.LogName) { continue }
            if (Test-SysEventRuleMatch $e $rule) { $hit = $rule; break }
        }
        if (-not $hit) { continue }
        $parsed = ConvertFrom-SysEventXml ([string]$e.ToXml())
        $evidence = if ($parsed.ok) { Format-SysEventEvidence $parsed.fields } else { '' }
        $ts = $t.ToString('yyyy-MM-dd HH:mm:ss')
        [void]$items.Add([ordered]@{
            at = $ts; source = ('winevent:' + ([string]$e.LogName).ToLowerInvariant())
            log = [string]$e.LogName; provider = [string]$e.ProviderName; id = [int]$e.Id
            level = [string]$hit.level; category = [string]$hit.category
            title = [string]$hit.title; i18nKey = ('sysEvent.' + [string]$hit.key + '.title')
            explain = [string]$hit.explain; evidence = $evidence
            count = 1; firstAt = $ts; lastAt = $ts
        })
    }
    $base.items = @(Get-SysEventAggregated $items)
    return $base
}

# 纯函数：把事件按类别分组，输出报告/界面可直接渲染的 findings
# 输入 §4.4 结构；输出数组，每项 { level, title, explain, i18nKey, category, count, firstAt, lastAt }
function Get-SysEventFindings($SysEvents) {
    if (-not $SysEvents -or $SysEvents.ok -ne $true) { return @() }
    $items = @($SysEvents.items)
    if ($items.Count -eq 0) { return @() }
    $groups = @{}
    foreach ($it in $items) {
        $k = [string]$it.category
        if (-not $groups.ContainsKey($k)) { $groups[$k] = New-Object System.Collections.ArrayList }
        [void]$groups[$k].Add($it)
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($k in $groups.Keys) {
        $list = @($groups[$k] | Sort-Object { [datetime]$_.at })
        $count = 0
        $level = 'info'
        foreach ($it in $list) {
            $count += [int]$it.count
            if ($it.level -eq 'error') { $level = 'error' }
            elseif ($it.level -eq 'warn' -and $level -ne 'error') { $level = 'warn' }
        }
        $first = $list[0]
        [void]$out.Add([ordered]@{
            level = $level; title = [string]$first.title; explain = [string]$first.explain
            i18nKey = [string]$first.i18nKey; category = $k; count = $count
            firstAt = [string]$first.firstAt; lastAt = [string]$list[$list.Count - 1].lastAt
        })
    }
    return @($out | Sort-Object {
        if ($_.level -eq 'error') { 0 } elseif ($_.level -eq 'warn') { 1 } else { 2 }
    })
}

# ---------- P3 界面层（2.3.0）：独立扫描入口 ----------
# 扫描是同步只读查询（System / Application 各一次 Get-WinEvent，实测毫秒级）；
# 不占用全局 busy（那会禁用采集页控件），忙态由前端按钮本地管理。
# 未开启时必须回 reason='disabled'，不许用空数组冒充「没问题」。
function Resolve-SysLogScanWindow([string]$Range, [datetime]$Now = (Get-Date)) {
    switch (([string]$Range).ToLowerInvariant()) {
        '1h' { return @{ range = '1h'; from = $Now.AddHours(-1); to = $Now } }
        '7d' { return @{ range = '7d'; from = $Now.AddDays(-7); to = $Now } }
        default { return @{ range = '24h'; from = $Now.AddHours(-24); to = $Now } }
    }
}

function Send-SysLogScanResult($Result) {
    if (-not (Get-Command Send-ToUi -ErrorAction SilentlyContinue)) { return }
    Send-ToUi @{
        type = 'sysEvents'; ok = [bool]$Result.ok; reason = [string]$Result.reason
        scannedFrom = [string]$Result.scannedFrom; scannedTo = [string]$Result.scannedTo
        items = @($Result.items); truncated = [bool]$Result.truncated; source = [string]$Result.source
        range = [string]$Result.range; lastScanAt = [string]$Result.lastScanAt; busy = $false
    }
}

function Start-SysLogScan($Msg) {
    $rng = ([string]$Msg.range).ToLowerInvariant()
    if ($rng -notin @('1h', '24h', '7d')) { $rng = '24h' }
    $cfg = $script:Cfg.sysLogScan
    if ($null -eq $cfg -or $cfg.enabled -ne $true) {
        $at = if ($cfg) { [string]$cfg.lastScanAt } else { '' }
        Send-SysLogScanResult ([ordered]@{
            ok = $false; reason = 'disabled'; scannedFrom = ''; scannedTo = ''
            items = @(); truncated = $false; source = 'winevent'; range = $rng; lastScanAt = $at
        })
        return
    }
    $win = Resolve-SysLogScanWindow $rng
    $result = $null
    try {
        $result = Get-SysEvents -From $win.from -To $win.to
    } catch {
        Write-AppLog ('系统日志扫描失败: ' + $_.Exception.Message) 'WARN'
        $result = [ordered]@{
            ok = $false; reason = 'queryFailed'
            scannedFrom = $win.from.ToString('yyyy-MM-dd HH:mm:ss'); scannedTo = $win.to.ToString('yyyy-MM-dd HH:mm:ss')
            items = @(); truncated = $false; source = 'winevent'
        }
    }
    $at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $result.range = $rng
    $result.lastScanAt = $at
    try {
        $cfg.lastScanAt = $at
        if (Get-Command Save-Config -ErrorAction SilentlyContinue) { Save-Config }
    } catch { }
    if ($result.ok) {
        Write-AppLog ('系统日志扫描完成: range=' + $rng + ' items=' + @($result.items).Count + ' truncated=' + [bool]$result.truncated)
    } else {
        Write-AppLog ('系统日志扫描未完成: range=' + $rng + ' reason=' + [string]$result.reason) 'WARN'
    }
    Send-SysLogScanResult $result
}

# ---------- P4 联动层（2.3.1）：采集结束后的系统错误提醒 ----------
# 口径：只提取错误级别事件的「次数 / 类别 / 时间窗口」，不取标题、解释、evidence、provider、进程名或 XML。
# 通知失败只记日志，绝不影响采集结果，也不弹错误框。

function Get-SysLogErrorSummary($SysEvents) {
    if ($null -eq $SysEvents -or $SysEvents.ok -ne $true) { return $null }
    $errs = @($SysEvents.items | Where-Object { $_ -and ([string]$_.level) -eq 'error' })
    if ($errs.Count -eq 0) { return $null }
    $count = 0
    $cats = New-Object System.Collections.ArrayList
    foreach ($e in $errs) {
        $c = 0
        try { $c = [int]$e.count } catch { $c = 0 }
        if ($c -le 0) { $c = 1 }
        $count += $c
        $cat = [string]$e.category
        if ($cat -and ($cats -notcontains $cat)) { [void]$cats.Add($cat) }
    }
    return @{
        count      = $count
        categories = @($cats)
        window     = @{ from = [string]$SysEvents.scannedFrom; to = [string]$SysEvents.scannedTo }
    }
}

# webhook 文本摘要：只有次数 / 类别 / 窗口，没有事件原文
function Get-SysLogWebhookSummaryText($Summary) {
    if ($null -eq $Summary) { return '' }
    $cats = @($Summary.categories)
    $catText = if ($cats.Count) { $cats -join ', ' } else { '-' }
    $from = ''; $to = ''
    if ($Summary.window) { $from = [string]$Summary.window.from; $to = [string]$Summary.window.to }
    $win = if ($from -or $to) { ' · 窗口 ' + $from + ' ~ ' + $to } else { '' }
    return ('系统错误 ' + [int]$Summary.count + ' 条 · 类别: ' + $catText + $win)
}

# 诊断包摘要文件：只写类别、时间与次数，不写原文
function Get-SysLogBundleSummaryText($SysEvents) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('PerfCapture 系统日志摘要 / sys-events-summary')
    [void]$sb.AppendLine('说明: 只包含类别、时间与次数，不含事件原文、XML、进程名或原始字段')
    if ($null -eq $SysEvents) {
        [void]$sb.AppendLine('N/A —— 尚无采集报告，未执行系统日志检查')
        return $sb.ToString()
    }
    $from = [string]$SysEvents.scannedFrom; $to = [string]$SysEvents.scannedTo
    [void]$sb.AppendLine('扫描区间: ' + $(if ($from) { $from } else { '—' }) + ' ~ ' + $(if ($to) { $to } else { '—' }))
    if ($SysEvents.ok -ne $true) {
        [void]$sb.AppendLine('N/A —— 原因: ' + [string]$SysEvents.reason)
        return $sb.ToString()
    }
    $items = @($SysEvents.items)
    if ($items.Count -eq 0) {
        [void]$sb.AppendLine('未记录到相关事件')
        return $sb.ToString()
    }
    foreach ($it in $items) {
        if ($null -eq $it) { continue }
        $c = 0; try { $c = [int]$it.count } catch { $c = 0 }; if ($c -le 0) { $c = 1 }
        [void]$sb.AppendLine([string]$it.at + ' | ' + [string]$it.category + ' | ' + $c)
    }
    if ($SysEvents.truncated -eq $true) { [void]$sb.AppendLine('注意: 日志较多，仅包含最近的记录') }
    return $sb.ToString()
}

# 托盘气泡：复用现有托盘图标（没有就先建）；无头环境返回 false，不抛异常
function Show-PerfSysLogTrayAlert([string]$Text) {
    try {
        if (Get-Command Initialize-NetTray -ErrorAction SilentlyContinue) { Initialize-NetTray }
        if ($script:NetTray) {
            $script:NetTray.BalloonTipTitle = 'PerfCapture · 系统错误提醒'
            $script:NetTray.BalloonTipText = [string]$Text
            $script:NetTray.ShowBalloonTip(10000)
            return $true
        }
    } catch {
        Write-AppLog ('系统错误托盘提示失败: ' + $_.Exception.Message) 'WARN'
    }
    return $false
}

# 采集完成入口：托盘提醒 + webhook 摘要；默认全关；同一份采集只处理一次（lastRun 落盘）
function Invoke-SysLogCaptureAlerts($Data, [string]$RunKey) {
    try {
        $se = $null
        if ($null -ne $Data) {
            $names = if ($Data -is [System.Collections.IDictionary]) { @($Data.Keys) } else { @($Data.PSObject.Properties.Name) }
            if ($names -contains 'sysEvents') { $se = $Data.sysEvents }
        }
        $sum = Get-SysLogErrorSummary $se
        if ($null -eq $sum) { return }
        $al = $null; try { $al = $script:Cfg.sysLogAlert } catch { }
        $wh = $null; try { $wh = $script:Cfg.webhook } catch { }
        $trayOn = ($null -ne $al -and $al.tray -eq $true)
        $webhookOn = ($null -ne $wh -and $wh.enabled -eq $true -and $wh.sysEvents -eq $true)
        # 两个联动开关都关时不写配置、不发任何通知
        if (-not $trayOn -and -not $webhookOn) { return }
        $key = [string]$RunKey
        if (-not $key -and $sum.window) { $key = [string]$sum.window.to }
        if ($key -and $al -and ([string]$al.lastRun) -eq $key) { return }
        if ($trayOn) {
            $okTray = Show-PerfSysLogTrayAlert ('检测到 ' + [int]$sum.count + ' 条系统错误，查看报告了解详情')
            if (-not $okTray) { Write-AppLog '系统错误托盘提示不可用（无托盘或创建失败），已仅记日志' 'WARN' }
        }
        if ($webhookOn) {
            if (Get-Command Send-PerfWebhook -ErrorAction SilentlyContinue) {
                try { Send-PerfWebhook 'sysEvents' (Get-SysLogWebhookSummaryText $sum) }
                catch { Write-AppLog ('系统错误 webhook 触发失败: ' + $_.Exception.Message) 'WARN' }
            }
        }
        if ($al -and $key) {
            $al.lastRun = $key
            try { if (Get-Command Save-Config -ErrorAction SilentlyContinue) { Save-Config } } catch { }
        }
    } catch {
        Write-AppLog ('系统日志联动失败: ' + $_.Exception.Message) 'WARN'
    }
}
