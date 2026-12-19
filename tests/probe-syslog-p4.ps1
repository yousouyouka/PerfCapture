# 系统日志 P4 联动层探针（2.3.1）
# 覆盖：三个开关默认全关、配置四段、摘要纯函数（不含原文/XML/进程名）、webhook 门控与文本、
#       托盘提醒每份采集一次（lastRun 落盘）、失败只记日志不抛异常、诊断包 sys-events-summary.txt 无原文。
# 不发起任何真实网络请求；不依赖 WebView2。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-syslog-p4.ps1
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent $PSScriptRoot

$script:pass = 0
$script:fail = 0
function Assert($cond, $name, $detail) {
    if ($cond) { $script:pass++; Write-Host ('  OK   ' + $name) -ForegroundColor DarkGray }
    else { $script:fail++; Write-Host ('  FAIL ' + $name + '  ' + $detail) -ForegroundColor Red }
}

Add-Type -AssemblyName System.Windows.Forms
$script:LogLines = New-Object System.Collections.ArrayList
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { [void]$script:LogLines.Add([string]$lvl + '|' + $m) }
function Send-Log([string]$m, [string]$cls = '') { }
function Send-ToUi($m) { }
function Get-CimInstance { return $null }

$work = Join-Path $env:TEMP ('perf-p4-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $work -Force)
$script:CfgPath = Join-Path $work 'settings.json'

try {
    . (Join-Path $root 'src\app\20-Settings.ps1')
    . (Join-Path $root 'src\app\58-Webhook.ps1')
    . (Join-Path $root 'src\app\sys-events.ps1')
    . (Join-Path $root 'src\app\60-Capture.ps1')
    # 保存真实托盘实现（后面会替换成计数桩）
    $script:RealShowFn = (Get-Command Show-PerfSysLogTrayAlert -CommandType Function).ScriptBlock

    Write-Host '== 1. 默认值：三个开关全关 ==' -ForegroundColor Cyan
    $def = New-DefaultConfig
    Assert ($def.webhook.enabled -eq $false) 'webhook.enabled 默认关'
    Assert ($def.webhook.sysEvents -eq $false) 'webhook.sysEvents 默认关' ('实际 ' + $def.webhook.sysEvents)
    Assert ($def.sysLogAlert.tray -eq $false) 'sysLogAlert.tray 默认关' ('实际 ' + $def.sysLogAlert.tray)
    Assert ($def.sysLogAlert.lastRun -eq '') 'sysLogAlert.lastRun 默认空串'
    Assert ($def.webhook.capture -eq $true -and $def.webhook.netAlert -eq $true) '既有 capture/netAlert 默认值不变（默认态零变化）'

    Write-Host '== 2. 校验与白名单 ==' -ForegroundColor Cyan
    $validUrl = 'https://open.feishu.cn/open-apis/bot/v2/hook/abc'
    Set-ConfigValue 'webhook' ([pscustomobject]@{ enabled = $true; url = $validUrl; capture = $true; netAlert = $true; sysEvents = $true })
    Assert ($script:Cfg.webhook.sysEvents -eq $true) 'webhook.sysEvents=true 被接受'
    Set-ConfigValue 'webhook' ([pscustomobject]@{ sysEvents = 'yes' })
    Assert ($script:Cfg.webhook.sysEvents -eq $true) '非布尔 sysEvents 被忽略并保留原值' ('实际 ' + $script:Cfg.webhook.sysEvents)
    $warn1 = @($script:LogLines | Where-Object { $_ -match 'webhook\.sysEvents' -and $_ -match 'WARN' }).Count
    Assert ($warn1 -ge 1) '非布尔 sysEvents 记 WARN' ('实际 ' + $warn1)
    Set-ConfigValue 'webhook' ([pscustomobject]@{ sysEvents = $false })
    Assert ($script:Cfg.webhook.sysEvents -eq $false -and $script:Cfg.webhook.url -eq $validUrl) '字段级覆盖：关 sysEvents 不丢 url'

    Set-ConfigValue 'sysLogAlert' ([pscustomobject]@{ tray = $true })
    Assert ($script:Cfg.sysLogAlert.tray -eq $true) 'sysLogAlert.tray=true 被接受'
    Set-ConfigValue 'sysLogAlert' ([pscustomobject]@{ tray = 'yes' })
    Assert ($script:Cfg.sysLogAlert.tray -eq $true) '非布尔 tray 被忽略并保留原值'
    Set-ConfigValue 'sysLogAlert' ([pscustomobject]@{ lastRun = ('x' * 200) })
    Assert ($script:Cfg.sysLogAlert.lastRun -eq '') '超长 lastRun 被拒绝'
    Set-ConfigValue 'sysLogAlert' ([pscustomobject]@{ lastRun = 'run-abc_123' })
    Assert ($script:Cfg.sysLogAlert.lastRun -eq 'run-abc_123' -and $script:Cfg.sysLogAlert.tray -eq $true) '合法 lastRun 被接受且不丢 tray'
    Set-ConfigValue 'sysLogAlert' 'not-an-object'
    Assert ($script:Cfg.sysLogAlert.tray -eq $true) '非对象忽略，不破坏已有值'

    Write-Host '== 3. 老配置补缺（缺新键按关处理）==' -ForegroundColor Cyan
    $oldCfg = '{"theme":"dark","webhook":{"enabled":true,"url":"https://open.feishu.cn/x","capture":true,"netAlert":true}}'
    [IO.File]::WriteAllText($script:CfgPath, $oldCfg, (New-Object Text.UTF8Encoding($true)))
    . (Join-Path $root 'src\app\20-Settings.ps1')
    Assert ($script:Cfg.webhook.sysEvents -eq $false) '老配置 webhook 无 sysEvents 时按关处理' ('实际 ' + $script:Cfg.webhook.sysEvents)
    Assert ($script:Cfg.sysLogAlert.tray -eq $false -and $script:Cfg.sysLogAlert.lastRun -eq '') '老配置无 sysLogAlert 时默认关'
    Assert ($script:Cfg.theme -eq 'dark' -and $script:Cfg.webhook.enabled -eq $true) '用户已有值保留'
    $newCfg = '{"webhook":{"enabled":true,"url":"https://open.feishu.cn/x","sysEvents":true},"sysLogAlert":{"tray":true,"lastRun":"run-old"}}'
    [IO.File]::WriteAllText($script:CfgPath, $newCfg, (New-Object Text.UTF8Encoding($true)))
    . (Join-Path $root 'src\app\20-Settings.ps1')
    Assert ($script:Cfg.webhook.sysEvents -eq $true -and $script:Cfg.sysLogAlert.tray -eq $true -and $script:Cfg.sysLogAlert.lastRun -eq 'run-old') '新配置三项正常载入'

    Write-Host '== 4. 错误摘要纯函数（不含原文/XML/进程名）==' -ForegroundColor Cyan
    $rawSecret = 'SECRET_RAW_EVIDENCE <Event><Provider>procmon.exe</Provider><Data>进程 game.exe 崩溃</Data></Event>'
    $seObj = [pscustomobject]@{
        ok = $true; reason = ''; scannedFrom = '2026-12-19 10:00:00'; scannedTo = '2026-12-19 10:00:30'; truncated = $false
        items = @(
            [pscustomobject]@{ at = '2026-12-19 10:00:05'; level = 'error'; category = 'hardware'; title = '硬件错误'; explain = '机密原文'; evidence = $rawSecret; provider = 'procmon.exe'; id = 17; count = 2 },
            [pscustomobject]@{ at = '2026-12-19 10:00:10'; level = 'error'; category = 'hardware'; title = '硬件错误'; explain = '机密原文'; evidence = $rawSecret; provider = 'procmon.exe'; id = 17; count = 1 },
            [pscustomobject]@{ at = '2026-12-19 10:00:12'; level = 'error'; category = 'disk'; title = '磁盘错误'; explain = '机密原文'; evidence = $rawSecret; provider = 'Disk'; id = 7; count = 1 },
            [pscustomobject]@{ at = '2026-12-19 10:00:15'; level = 'warn'; category = 'crash'; title = '程序崩溃'; explain = 'x'; evidence = $rawSecret; count = 5 },
            [pscustomobject]@{ at = '2026-12-19 10:00:20'; level = 'info'; category = 'power'; title = '电源'; explain = 'x'; count = 1 }
        )
    }
    $sum = Get-SysLogErrorSummary $seObj
    Assert ($null -ne $sum) '有错误级别时生成摘要'
    Assert ([int]$sum.count -eq 4) '错误次数按 count 求和（2+1+1=4，忽略 warn/info）' ('实际 ' + $sum.count)
    Assert (@($sum.categories).Count -eq 2 -and ($sum.categories -contains 'hardware') -and ($sum.categories -contains 'disk')) '类别去重只收错误级别' (($sum.categories -join ','))
    Assert ($sum.window.from -eq '2026-12-19 10:00:00' -and $sum.window.to -eq '2026-12-19 10:00:30') '窗口来自 scannedFrom/To'
    $sumJson = $sum | ConvertTo-Json -Compress -Depth 4
    Assert ($sumJson -notmatch 'SECRET|procmon|game\.exe|机密原文|硬件错误|<Event') '摘要对象不含原文/标题/XML/进程名' $sumJson
    Assert (@($sum.Keys | Sort-Object) -join ',' -eq 'categories,count,window') '摘要只含 count/categories/window 三个键' (@($sum.Keys) -join ',')
    Assert ($null -eq (Get-SysLogErrorSummary $null)) '无数据返回 null'
    Assert ($null -eq (Get-SysLogErrorSummary ([pscustomobject]@{ ok = $false; reason = 'logUnavailable'; items = @() }))) 'ok=false 不产生摘要'
    Assert ($null -eq (Get-SysLogErrorSummary ([pscustomobject]@{ ok = $true; items = @([pscustomobject]@{ level = 'warn'; category = 'crash'; count = 3 }) }))) '只有 warn/info 不产生摘要'
    $text = Get-SysLogWebhookSummaryText $sum
    Assert ($text -match '4' -and $text -match 'hardware' -and $text -match 'disk' -and $text -match '10:00:00' -and $text -match '10:00:30') 'webhook 文本含次数/类别/窗口' $text
    Assert ($text -notmatch 'SECRET|procmon|game\.exe|机密原文|硬件错误|<Event') 'webhook 文本不含原文/XML/进程名' $text

    Write-Host '== 5. 诊断包摘要文本（无原文）==' -ForegroundColor Cyan
    $bNull = Get-SysLogBundleSummaryText $null
    Assert ($bNull -match 'N/A' -and $bNull -match '尚无采集报告') '无报告时写 N/A 原因' $bNull
    $bFail = Get-SysLogBundleSummaryText ([pscustomobject]@{ ok = $false; reason = 'logUnavailable'; scannedFrom = '2026-12-19 10:00:00'; scannedTo = '2026-12-19 10:00:30'; items = @() })
    Assert ($bFail -match 'N/A' -and $bFail -match 'logUnavailable' -and $bFail -match '扫描区间') '不可读时写 N/A + reason + 区间'
    $bOk = Get-SysLogBundleSummaryText $seObj
    Assert ($bOk -match '2026-12-19 10:00:05 \| hardware \| 2' -and $bOk -match '2026-12-19 10:00:12 \| disk \| 1') '摘要行只含 时间|类别|次数' $bOk
    Assert ($bOk -notmatch 'SECRET|procmon|game\.exe|机密原文|硬件错误|<Event|evidence') '诊断摘要不含原文/标题/XML/进程名' $bOk
    $bEmpty = Get-SysLogBundleSummaryText ([pscustomobject]@{ ok = $true; reason = ''; scannedFrom = 'a'; scannedTo = 'b'; truncated = $false; items = @() })
    Assert ($bEmpty -match '未记录到相关事件') '查到没事件明确写「未记录到相关事件」'
    $bTrunc = Get-SysLogBundleSummaryText ([pscustomobject]@{ ok = $true; reason = ''; scannedFrom = 'a'; scannedTo = 'b'; truncated = $true; items = @([pscustomobject]@{ at = 't'; category = 'gpu'; count = 1 }) })
    Assert ($bTrunc -match '日志较多') '截断时写明只含最近记录'

    Write-Host '== 6. webhook 门控与文本（零真实请求）==' -ForegroundColor Cyan
    $script:WhSent = New-Object System.Collections.ArrayList
    function Start-WebhookSend([string]$Url, [string]$Text, [string]$Label) { [void]$script:WhSent.Add(@{ label = $Label; text = $Text }); return $true }
    $script:Cfg.webhook = @{ enabled = $false; url = $validUrl; capture = $true; netAlert = $true; sysEvents = $true }
    Send-PerfWebhook 'sysEvents' 'x'
    Assert ($script:WhSent.Count -eq 0) 'enabled=false 时 sysEvents 不发'
    $script:Cfg.webhook = @{ enabled = $true; url = $validUrl; capture = $true; netAlert = $true; sysEvents = $false }
    Send-PerfWebhook 'sysEvents' 'x'
    Assert ($script:WhSent.Count -eq 0) 'sysEvents=false 时 sysEvents 不发'
    $script:Cfg.webhook = @{ enabled = $true; url = $validUrl; capture = $true; netAlert = $true }
    Send-PerfWebhook 'sysEvents' 'x'
    Assert ($script:WhSent.Count -eq 0) '老配置缺 sysEvents 键时不发'
    $script:Cfg.webhook = @{ enabled = $true; url = $validUrl; capture = $true; netAlert = $true; sysEvents = $true }
    Send-PerfWebhook 'sysEvents' (Get-SysLogWebhookSummaryText $sum)
    Assert ($script:WhSent.Count -eq 1 -and $script:WhSent[0].label -eq 'sysEvents') '开关全开时按 sysEvents 标签发送'
    Assert ($script:WhSent[0].text -match '系统错误 4 条' -and $script:WhSent[0].text -match '类别: hardware, disk') '发送文本为统计摘要' $script:WhSent[0].text
    Assert ($script:WhSent[0].text -notmatch 'SECRET|procmon|game\.exe|机密原文|硬件错误|<Event') '发送文本不含原文/XML/进程名'
    $script:Cfg.webhook.url = 'https://evil.example.com/hook'
    Send-PerfWebhook 'sysEvents' (Get-SysLogWebhookSummaryText $sum)
    Assert ($script:WhSent.Count -eq 1) '白名单外地址不发'
    $script:Cfg.webhook.url = $validUrl
    $script:Cfg.webhook.capture = $true
    Send-PerfWebhook 'capture' 'ok'
    Assert ($script:WhSent.Count -eq 2) '既有 capture 推送不受影响（默认态零变化回归）'

    Write-Host '== 7. 采集完成联动：托盘一次、开关独立、失败不抛 ==' -ForegroundColor Cyan
    $script:TrayCalls = New-Object System.Collections.ArrayList
    $script:AlertWhCalls = New-Object System.Collections.ArrayList
    $script:SaveCalls = 0
    function Show-PerfSysLogTrayAlert([string]$Text) { [void]$script:TrayCalls.Add($Text); return $true }
    function Send-PerfWebhook([string]$Event, [string]$Text) { [void]$script:AlertWhCalls.Add(@{ ev = $Event; text = $Text }) }
    function Save-Config { $script:SaveCalls++ }
    $data = [pscustomobject]@{ run = 'run-1'; avg_fps = 60; sysEvents = $seObj }

    $script:Cfg.sysLogAlert = @{ tray = $false; lastRun = '' }
    $script:Cfg.webhook = @{ enabled = $false; url = $validUrl; sysEvents = $false }
    Invoke-SysLogCaptureAlerts $data 'run-1'
    Assert ($script:TrayCalls.Count -eq 0 -and $script:AlertWhCalls.Count -eq 0 -and $script:SaveCalls -eq 0) '联动开关全关时不提醒、不发送、不写配置'

    $script:Cfg.sysLogAlert = @{ tray = $true; lastRun = '' }
    Invoke-SysLogCaptureAlerts $data 'run-1'
    Assert ($script:TrayCalls.Count -eq 1) '仅开托盘时弹一次托盘提醒'
    Assert ($script:TrayCalls[0] -eq '检测到 4 条系统错误，查看报告了解详情') '托盘文案为次数+引导，不列原文' ([string]$script:TrayCalls[0])
    Assert ($script:AlertWhCalls.Count -eq 0) '未开 webhook.sysEvents 时不发送 webhook'
    Assert ($script:SaveCalls -eq 1 -and $script:Cfg.sysLogAlert.lastRun -eq 'run-1') '提示记录 lastRun 落盘' ('save=' + $script:SaveCalls + ' lastRun=' + $script:Cfg.sysLogAlert.lastRun)
    Invoke-SysLogCaptureAlerts $data 'run-1'
    Assert ($script:TrayCalls.Count -eq 1 -and $script:SaveCalls -eq 1) '同一份采集（run-1）再次调用不重复提醒'
    Invoke-SysLogCaptureAlerts $data 'run-2'
    Assert ($script:TrayCalls.Count -eq 2 -and $script:Cfg.sysLogAlert.lastRun -eq 'run-2') '新的采集（run-2）再次提醒一次'

    $script:Cfg.sysLogAlert = @{ tray = $false; lastRun = '' }
    $script:Cfg.webhook = @{ enabled = $true; url = $validUrl; sysEvents = $true }
    $script:TrayCalls.Clear(); $script:AlertWhCalls.Clear(); $script:SaveCalls = 0
    Invoke-SysLogCaptureAlerts $data 'run-3'
    Assert ($script:TrayCalls.Count -eq 0 -and $script:AlertWhCalls.Count -eq 1) '仅开 webhook.sysEvents 时只发 webhook'
    Assert ($script:AlertWhCalls[0].ev -eq 'sysEvents' -and $script:AlertWhCalls[0].text -match '系统错误 4 条') 'webhook 收到 sysEvents 摘要' ([string]$script:AlertWhCalls[0].text)
    Assert ($script:AlertWhCalls[0].text -notmatch 'SECRET|procmon|game\.exe|<Event') '联动 webhook 文本不含原文/进程名'
    Assert ($script:SaveCalls -eq 1 -and $script:Cfg.sysLogAlert.lastRun -eq 'run-3') 'webhook 路径也记录 lastRun 避免重复'
    Invoke-SysLogCaptureAlerts $data 'run-3'
    Assert ($script:AlertWhCalls.Count -eq 1) '同一份采集 webhook 不重复发送'

    $script:Cfg.sysLogAlert = @{ tray = $true; lastRun = '' }
    $script:TrayCalls.Clear(); $script:AlertWhCalls.Clear()
    $warnOnly = [pscustomobject]@{ run = 'w'; sysEvents = [pscustomobject]@{ ok = $true; reason = ''; scannedFrom = 'a'; scannedTo = 'b'; items = @([pscustomobject]@{ level = 'warn'; category = 'crash'; count = 3 }) } }
    Invoke-SysLogCaptureAlerts $warnOnly 'run-warn'
    Assert ($script:TrayCalls.Count -eq 0 -and $script:AlertWhCalls.Count -eq 0) '只有 warn/info 时不提醒'
    $noField = [pscustomobject]@{ run = 'n'; avg_fps = 60 }
    Invoke-SysLogCaptureAlerts $noField 'run-none'
    Assert ($script:TrayCalls.Count -eq 0 -and $script:AlertWhCalls.Count -eq 0) '报告没有 sysEvents 字段时不提醒'
    $badSe = [pscustomobject]@{ run = 'b'; sysEvents = [pscustomobject]@{ ok = $false; reason = 'logUnavailable'; items = @() } }
    Invoke-SysLogCaptureAlerts $badSe 'run-bad'
    Assert ($script:TrayCalls.Count -eq 0) 'ok=false 时不提醒（N/A 不当错误告警）'

    # 失败路径：托盘/发送抛异常只落日志，不向上抛、不影响采集
    $script:LogLines.Clear()
    $script:Cfg.sysLogAlert = @{ tray = $true; lastRun = '' }
    function Show-PerfSysLogTrayAlert([string]$Text) { throw 'tray boom' }
    $threw = $false
    try { Invoke-SysLogCaptureAlerts $data 'run-fail' } catch { $threw = $true }
    Assert (-not $threw) '托盘抛异常时 Invoke 不向外抛（不影响采集结果）'
    $warnFail = @($script:LogLines | Where-Object { $_ -match 'WARN' }).Count
    Assert ($warnFail -ge 1) '托盘/联动失败落 WARN 日志' ('实际 ' + $warnFail)
    Assert (@($script:LogLines | Where-Object { $_ -match 'tray boom|系统日志联动失败' }).Count -ge 1) '日志记录失败原因'

    # 真实实现在无托盘环境返回 false 且不抛异常
    $script:NetTray = $null
    $r = $true
    try { $r = & $script:RealShowFn 'x' } catch { }
    Assert ($r -eq $false) '无托盘环境安全返回 false（真实实现）'

    Write-Host '== 8. 诊断包：sys-events-summary.txt 存在且无原文 ==' -ForegroundColor Cyan
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $script:TempDir = Join-Path $work 'tmp'; [void](New-Item -ItemType Directory -Path $script:TempDir -Force)
    $script:LogDir = Join-Path $work 'logs'; [void](New-Item -ItemType Directory -Path $script:LogDir -Force)
    $script:DataDir = Join-Path $work 'data'; [void](New-Item -ItemType Directory -Path $script:DataDir -Force)
    $script:AppVersion = '2.3.1'; $isAdmin = $false; $script:WV2Version = ''
    $script:Cfg = New-DefaultConfig
    $script:CfgPath = Join-Path $work 'diag-settings.json'
    [IO.File]::WriteAllText($script:CfgPath, '{"theme":"system"}', (New-Object Text.UTF8Encoding($true)))
    $reportPath = Join-Path $work 'report.json'
    $reportObj = @{ run = 'run-diag'; sysEvents = $seObj }
    [IO.File]::WriteAllText($reportPath, ($reportObj | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($true)))
    $script:LastJson = $reportPath
    $zip = Join-Path $work 'diag.zip'
    Export-DiagBundle -Path $zip
    Assert (Test-Path -LiteralPath $zip) 'Export-DiagBundle 生成诊断包'
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $names = @($z.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
        Assert ($names -contains 'sys-events-summary.txt') '诊断包含 sys-events-summary.txt' ($names -join ',')
        Assert ($names -contains 'environment.txt') '诊断包仍含 environment.txt'
        $entry = $z.Entries | Where-Object { $_.FullName.Replace('\', '/') -eq 'sys-events-summary.txt' } | Select-Object -First 1
        $sr = New-Object IO.StreamReader($entry.Open(), [Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd(); $sr.Dispose()
        Assert ($txt -match '10:00:05 \| hardware \| 2') '诊断包摘要含 时间|类别|次数' $txt
        Assert ($txt -notmatch 'SECRET|procmon|game\.exe|机密原文|硬件错误|<Event') '诊断包摘要不含原文/XML/进程名' $txt
    } finally { $z.Dispose() }

    $script:LastJson = ''
    $zip2 = Join-Path $work 'diag2.zip'
    Export-DiagBundle -Path $zip2
    $z2 = [IO.Compression.ZipFile]::OpenRead($zip2)
    try {
        $entry2 = $z2.Entries | Where-Object { $_.FullName.Replace('\', '/') -eq 'sys-events-summary.txt' } | Select-Object -First 1
        $sr2 = New-Object IO.StreamReader($entry2.Open(), [Text.Encoding]::UTF8)
        $txt2 = $sr2.ReadToEnd(); $sr2.Dispose()
        Assert ($txt2 -match 'N/A' -and $txt2 -match '尚无采集报告') '没有采集报告时诊断包仍写 N/A 原因' $txt2
    } finally { $z2.Dispose() }
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:fail -gt 0) {
    Write-Host ('== 失败 ' + $script:fail + ' 项 / 通过 ' + $script:pass + ' 项 ==') -ForegroundColor Red
    exit 1
}
Write-Host ('== 通过 ' + $script:pass + ' 项 ==') -ForegroundColor Green
exit 0
