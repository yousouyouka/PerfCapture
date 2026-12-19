# 系统日志 P3 宿主探针（2.3.0）：配置四段、老配置补缺、Start-SysLogScan 契约。
# 不启动窗口、不依赖 WebView2；真机只读查询用于确认 sysEvents 消息形状。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-syslogs-host.ps1
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent $PSScriptRoot

$script:fail = 0
$script:pass = 0
function Assert($cond, $name, $detail) {
    if ($cond) { $script:pass++; Write-Host ('  PASS ' + $name) -ForegroundColor DarkGray }
    else { $script:fail++; Write-Host ('  FAIL ' + $name + '  ' + $detail) -ForegroundColor Red }
}

$script:CfgPath = Join-Path $env:TEMP ('perf-syslogs-cfg-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
$script:LogLines = New-Object System.Collections.ArrayList
$script:SentMsgs = New-Object System.Collections.ArrayList
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { [void]$script:LogLines.Add([string]$lvl + '|' + $m) }
function Send-ToUi($m) { [void]$script:SentMsgs.Add($m) }
function Set-NetTotalsNoop { }

try {
    . (Join-Path $root 'src\app\20-Settings.ps1')
    . (Join-Path $root 'src\app\sys-events.ps1')

    Write-Host '== 1. 默认值（四段之一）==' -ForegroundColor Cyan
    $def = New-DefaultConfig
    Assert ($def.sysLogScan.enabled -eq $false) 'sysLogScan.enabled 默认 false' ('实际 ' + $def.sysLogScan.enabled)
    Assert ($def.sysLogScan.range -eq '24h') 'sysLogScan.range 默认 24h' ('实际 ' + $def.sysLogScan.range)
    Assert ($def.sysLogScan.lastScanAt -eq '') 'sysLogScan.lastScanAt 默认空串' ('实际 ' + $def.sysLogScan.lastScanAt)

    Write-Host '== 2. 校验与白名单 ==' -ForegroundColor Cyan
    Set-ConfigValue 'sysLogScan' ([pscustomobject]@{ enabled = $true; range = '7d' })
    Assert ($script:Cfg.sysLogScan.enabled -eq $true) '合法 enabled=true 被接受'
    Assert ($script:Cfg.sysLogScan.range -eq '7d') '合法 range=7d 被接受' ('实际 ' + $script:Cfg.sysLogScan.range)
    Set-ConfigValue 'sysLogScan' ([pscustomobject]@{ enabled = 'yes'; range = '99d' })
    Assert ($script:Cfg.sysLogScan.enabled -eq $true) '非布尔 enabled 被忽略（保留原值）' ('实际 ' + $script:Cfg.sysLogScan.enabled)
    Assert ($script:Cfg.sysLogScan.range -eq '7d') '非法 range 被忽略（保留原值）' ('实际 ' + $script:Cfg.sysLogScan.range)
    $warnHit = @($script:LogLines | Where-Object { $_ -match 'sysLogScan' -and $_ -match 'WARN' }).Count
    Assert ($warnHit -ge 2) '非法值记 WARN 日志' ('实际 ' + $warnHit)
    Set-ConfigValue 'sysLogScan' @{ enabled = $false; range = '1H' }
    Assert ($script:Cfg.sysLogScan.enabled -eq $false -and $script:Cfg.sysLogScan.range -eq '1h') '小写范围归一为 1h 并接受' ('实际 ' + $script:Cfg.sysLogScan.range)
    Set-ConfigValue 'sysLogScan' ([pscustomobject]@{ lastScanAt = ('x' * 64) })
    Assert ($script:Cfg.sysLogScan.lastScanAt -eq '') '超长 lastScanAt 被拒绝' ('实际 len=' + $script:Cfg.sysLogScan.lastScanAt.Length)
    Set-ConfigValue 'sysLogScan' 'not-an-object'
    Assert ($script:Cfg.sysLogScan.range -eq '1h') '非对象整体忽略，不破坏已有值'
    Set-ConfigValue 'sysLogScan' ([pscustomobject]@{ enabled = $true })
    Assert ($script:Cfg.sysLogScan.enabled -eq $true -and $script:Cfg.sysLogScan.range -eq '1h') '字段级覆盖：缺 range 时保留已有值'

    Write-Host '== 3. 老配置补缺（不覆盖用户值）==' -ForegroundColor Cyan
    $oldCfg = '{"theme":"dark","seconds":120,"netBackground":false}'
    [IO.File]::WriteAllText($script:CfgPath, $oldCfg, (New-Object Text.UTF8Encoding($true)))
    . (Join-Path $root 'src\app\20-Settings.ps1')
    Assert ($script:Cfg.theme -eq 'dark' -and $script:Cfg.seconds -eq 120) '老配置用户值保留' ('theme=' + $script:Cfg.theme + ' seconds=' + $script:Cfg.seconds)
    Assert ($script:Cfg.sysLogScan -ne $null -and $script:Cfg.sysLogScan.enabled -eq $false -and $script:Cfg.sysLogScan.range -eq '24h') '老配置缺 sysLogScan 时由默认值兜底（默认关闭）'

    Write-Host '== 4. 新配置载入 ==' -ForegroundColor Cyan
    $newCfg = '{"sysLogScan":{"enabled":true,"range":"7d","lastScanAt":"2026-12-19 08:00:00"}}'
    [IO.File]::WriteAllText($script:CfgPath, $newCfg, (New-Object Text.UTF8Encoding($true)))
    . (Join-Path $root 'src\app\20-Settings.ps1')
    Assert ($script:Cfg.sysLogScan.enabled -eq $true -and $script:Cfg.sysLogScan.range -eq '7d' -and $script:Cfg.sysLogScan.lastScanAt -eq '2026-12-19 08:00:00') '新配置三项都载入成功' (($script:Cfg.sysLogScan | ConvertTo-Json -Compress))

    Write-Host '== 5. 扫描窗口解析（纯函数）==' -ForegroundColor Cyan
    $now = [datetime]'2026-12-19 12:00:00'
    $w1 = Resolve-SysLogScanWindow '1h' $now
    $w7 = Resolve-SysLogScanWindow '7d' $now
    $w24 = Resolve-SysLogScanWindow 'bogus' $now
    Assert ($w1.range -eq '1h' -and ($now - $w1.from).TotalHours -eq 1) '1h 窗口：from = now - 1h'
    Assert ($w7.range -eq '7d' -and ($now - $w7.from).TotalDays -eq 7) '7d 窗口：from = now - 7d'
    Assert ($w24.range -eq '24h' -and ($now - $w24.from).TotalHours -eq 24) '未知范围回退 24h'
    Assert ($w1.to -eq $now -and $w24.to -eq $now) 'to = now'

    Write-Host '== 6. 未启用：回 reason=disabled，不冒充没问题 ==' -ForegroundColor Cyan
    $script:Cfg.sysLogScan.enabled = $false
    $script:Cfg.sysLogScan.lastScanAt = '2026-12-19 08:00:00'
    $script:SentMsgs.Clear()
    Start-SysLogScan ([pscustomobject]@{ range = '7d' })
    Assert ($script:SentMsgs.Count -eq 1) '未启用时仍回一条 sysEvents 状态' ('实际 ' + $script:SentMsgs.Count)
    $m0 = $script:SentMsgs[0]
    Assert ($m0.type -eq 'sysEvents' -and $m0.ok -eq $false -and $m0.reason -eq 'disabled') '未启用回 ok=false + reason=disabled' (($m0 | ConvertTo-Json -Compress))
    Assert (@($m0.items).Count -eq 0 -and $m0.busy -eq $false -and $m0.range -eq '7d') '不携带 items；busy=false；range 回显'
    Assert ($m0.lastScanAt -eq '2026-12-19 08:00:00') '未启用时保留上次扫描时间'

    Write-Host '== 7. 启用：真机只读扫描契约 ==' -ForegroundColor Cyan
    $script:Cfg.sysLogScan.enabled = $true
    $script:Cfg.sysLogScan.range = '1h'
    $script:SentMsgs.Clear()
    Start-SysLogScan ([pscustomobject]@{ range = '1h' })
    Assert ($script:SentMsgs.Count -eq 1) '扫描后回一条 sysEvents' ('实际 ' + $script:SentMsgs.Count)
    $m1 = $script:SentMsgs[0]
    Assert ($m1.type -eq 'sysEvents' -and ($m1.ok -is [bool])) 'type=sysEvents 且 ok 是布尔' ('ok=' + $m1.ok)
    $msgKeys = if ($m1 -is [System.Collections.IDictionary]) { @($m1.Keys) } else { @($m1.PSObject.Properties.Name) }
    foreach ($k in 'type', 'ok', 'reason', 'scannedFrom', 'scannedTo', 'items', 'truncated', 'source', 'range', 'lastScanAt', 'busy') {
        Assert ($msgKeys -contains $k) ("消息含字段 $k")
    }
    Assert ($m1.range -eq '1h' -and $m1.busy -eq $false) 'range=1h 且 busy=false'
    Assert ($m1.source -eq 'winevent') '来源标记 winevent'
    $sf = [datetime]::ParseExact([string]$m1.scannedFrom, 'yyyy-MM-dd HH:mm:ss', $null)
    $st = [datetime]::ParseExact([string]$m1.scannedTo, 'yyyy-MM-dd HH:mm:ss', $null)
    $spanMin = ($st - $sf).TotalMinutes
    Assert ($spanMin -ge 59 -and $spanMin -le 61) '扫描窗口约 1 小时' ('实际分钟 ' + $spanMin)
    Assert ($m1.lastScanAt -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$') 'lastScanAt 为本地时间格式' ([string]$m1.lastScanAt)
    Assert ($script:Cfg.sysLogScan.lastScanAt -eq $m1.lastScanAt) 'lastScanAt 同步回配置'
    $saved = Get-Content $script:CfgPath -Raw -Encoding UTF8
    Assert ($saved -match 'lastScanAt') '扫描后配置落盘（含 lastScanAt）'
    if ($m1.ok -eq $true) {
        Assert ($m1.reason -eq '' -and ($m1.items -is [array] -or $null -eq $m1.items)) 'ok=true 时 reason 为空、items 为数组'
    } else {
        Assert ($m1.reason -eq 'logUnavailable' -or $m1.reason -eq 'queryFailed') 'ok=false 时给出明确原因' ([string]$m1.reason)
    }

    $script:SentMsgs.Clear()
    Start-SysLogScan ([pscustomobject]@{ range = 'weird' })
    $m2 = $script:SentMsgs[0]
    Assert ($m2.range -eq '24h') '非法 range 回退 24h 并回显' ([string]$m2.range)
    $sf2 = [datetime]::ParseExact([string]$m2.scannedFrom, 'yyyy-MM-dd HH:mm:ss', $null)
    $st2 = [datetime]::ParseExact([string]$m2.scannedTo, 'yyyy-MM-dd HH:mm:ss', $null)
    $span2 = ($st2 - $sf2).TotalHours
    Assert ($span2 -ge 23.9 -and $span2 -le 24.1) '非法 range 走 24 小时窗口' ('实际小时 ' + $span2)
} finally {
    if (Test-Path -LiteralPath $script:CfgPath) { Remove-Item -LiteralPath $script:CfgPath -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:fail -gt 0) {
    Write-Host ('== 失败 ' + $script:fail + ' 项 / 通过 ' + $script:pass + ' 项 ==') -ForegroundColor Red
    exit 1
}
Write-Host ('== 通过 ' + $script:pass + ' 项 ==') -ForegroundColor Green
exit 0
