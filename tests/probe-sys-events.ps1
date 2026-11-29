# 系统日志数据层自检（P1）
# 只驱动 sys-events.ps1：XML 纯函数、规则匹配、窗口、聚合、截断、降级、findings。
# 真机日志查询用函数打桩（不改产品代码），不造假数据、不要求管理员。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-sys-events.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

. (Join-Path $root 'src\app\sys-events.ps1')
Ok 'sys-events.ps1 dot-source 成功'

# ---- 1. ConvertFrom-SysEventXml：正常 / 空 / 坏 XML ----
$goodXml = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Application Error"/><EventID>1000</EventID></System><EventData><Data Name="ApplicationName">game.exe</Data><Data Name="ExceptionCode">3221225477</Data><Data Name="PositionalData">abc</Data><Data Name="Extra">def</Data><Data Name="Fifth">ghi</Data></EventData></Event>
'@
$p = ConvertFrom-SysEventXml $goodXml
if ($p.ok -eq $true -and $p.fields['ApplicationName'] -eq 'game.exe' -and $p.fields['ExceptionCode'] -eq '3221225477') { Ok 'XML 正常解析，带 Name 的 Data 命中' } else { Bad 'XML 解析失败' }
$plainXml = '<Event><EventData><Data>one</Data><Data>two</Data></EventData></Event>'
$p2 = ConvertFrom-SysEventXml $plainXml
if ($p2.ok -eq $true -and $p2.fields['Data1'] -eq 'one' -and $p2.fields['Data2'] -eq 'two') { Ok '无 Name 的 Data 按位置命名' } else { Bad '无 Name 的 Data 解析失败' }
if ((ConvertFrom-SysEventXml '').ok -eq $false) { Ok '空 XML 返回 ok=false' } else { Bad '空 XML 未降级' }
if ((ConvertFrom-SysEventXml '<not xml').ok -eq $false) { Ok '坏 XML 返回 ok=false' } else { Bad '坏 XML 未降级' }
$ev = Format-SysEventEvidence $p.fields
if ($ev -match 'ApplicationName=game.exe' -and ($ev.Split(';').Count -le 4)) { Ok 'evidence 摘要只取前 4 字段' } else { Bad ('evidence 字段数超限或无内容: ' + $ev) }

# ---- 2. 规则匹配：id=0 全收、多 ID、Provider 不符、日志不符 ----
$rWhea = $script:SysEventRules | Where-Object { $_.key -eq 'hardware' } | Select-Object -First 1
$r41 = $script:SysEventRules | Where-Object { $_.key -eq 'uncleanShutdown' -and $_.provider -contains 'Microsoft-Windows-Kernel-Power' } | Select-Object -First 1
$rDisk = $script:SysEventRules | Where-Object { $_.key -eq 'diskError' } | Select-Object -First 1
if ((Test-SysEventRuleMatch ([pscustomobject]@{ ProviderName='Microsoft-Windows-WHEA-Logger'; Id=17 }) $rWhea)) { Ok 'id=0 按 Provider 全收' } else { Bad 'id=0 未全收' }
if ((Test-SysEventRuleMatch ([pscustomobject]@{ ProviderName='Microsoft-Windows-Kernel-Power'; Id=41 }) $r41)) { Ok '精确 ID 命中' } else { Bad '精确 ID 未命中' }
if (-not (Test-SysEventRuleMatch ([pscustomobject]@{ ProviderName='Microsoft-Windows-Kernel-Power'; Id=42 }) $r41)) { Ok 'ID 不符不命中' } else { Bad 'ID 不符却命中' }
if (-not (Test-SysEventRuleMatch ([pscustomobject]@{ ProviderName='Other'; Id=41 }) $r41)) { Ok 'Provider 不符不命中' } else { Bad 'Provider 不符却命中' }
if ((Test-SysEventRuleMatch ([pscustomobject]@{ ProviderName='Disk'; Id=55 }) $rDisk)) { Ok '多 ID 规则命中（Disk 55）' } else { Bad '多 ID 规则未命中' }
if (-not ($script:SysEventRules | Where-Object { $_.id -contains 6008 -and $_.provider -contains 'Microsoft-Windows-Kernel-Power' })) { Ok '41/6008 已按 Provider 拆成两条规则' } else { Bad '41/6008 仍在同一条规则（会查不到）' }

# ---- 3. 聚合：同 provider+id 5 分钟内合并，超窗切新组 ----
$baseAt = [datetime]'2026-11-27 20:00:00'
function New-Item2($provider, $id, $at, $count) {
    [ordered]@{ at=$at.ToString('yyyy-MM-dd HH:mm:ss'); source='winevent:system'; log='System'; provider=$provider; id=$id; level='warn'; category='gpu'; title='显卡驱动重置'; i18nKey='sysEvent.gpuReset.title'; explain='显卡驱动刚刚重启过'; evidence=''; count=$count; firstAt=$at.ToString('yyyy-MM-dd HH:mm:ss'); lastAt=$at.ToString('yyyy-MM-dd HH:mm:ss') }
}
$aggItems = @(
    (New-Item2 'nvlddmkm' 4101 $baseAt 1),
    (New-Item2 'nvlddmkm' 4101 $baseAt.AddMinutes(4) 1),
    (New-Item2 'nvlddmkm' 4101 $baseAt.AddMinutes(10) 1),
    (New-Item2 'Disk' 7 $baseAt.AddMinutes(1) 1)
)
$agg = @(Get-SysEventAggregated $aggItems)
if ($agg.Count -eq 3) { Ok "聚合正确（4 条 → 3 组，实际 $($agg.Count)）" } else { Bad "聚合组数错误: $($agg.Count)" }
$g1 = $agg | Where-Object { $_.provider -eq 'nvlddmkm' -and $_.at -eq '2026-11-27 20:00:00' } | Select-Object -First 1
if ($g1.count -eq 2 -and $g1.lastAt -eq '2026-11-27 20:04:00') { Ok '5 分钟内 2 条合并为 1 组，count/lastAt 正确' } else { Bad '聚合 count/lastAt 错误' }
$frozen = @(Get-SysEventAggregated @((New-Item2 'nvlddmkm' 4101 $baseAt 1)))
if ($frozen[0].count -eq 1 -and $frozen[0].firstAt -eq $frozen[0].lastAt) { Ok '单条事件也保持固定字段' } else { Bad '单条事件字段异常' }

# ---- 4. findings：按类别分组、级别取最高、错误优先排序 ----
$findSrc = [ordered]@{ ok=$true; reason=''; scannedFrom='2026-11-27 19:00:00'; scannedTo='2026-11-27 20:00:00'; source='winevent'; truncated=$false; items=@(
    [ordered]@{ at='2026-11-27 19:10:00'; provider='Disk'; id=7; level='warn'; category='disk'; title='磁盘错误'; explain='磁盘读写报错'; i18nKey='sysEvent.diskError.title'; count=2; firstAt='2026-11-27 19:10:00'; lastAt='2026-11-27 19:14:00' },
    [ordered]@{ at='2026-11-27 19:20:00'; provider='Application Error'; id=1000; level='error'; category='crash'; title='程序崩溃'; explain='某个程序崩溃了'; i18nKey='sysEvent.appCrash.title'; count=1; firstAt='2026-11-27 19:20:00'; lastAt='2026-11-27 19:20:00' }
) }
$findings = @(Get-SysEventFindings $findSrc)
if ($findings.Count -eq 2) { Ok 'findings 按类别分成 2 组' } else { Bad "findings 组数错误: $($findings.Count)" }
if ($findings[0].level -eq 'error' -and $findings[0].category -eq 'crash') { Ok 'error 级别排在 warn 之前' } else { Bad 'findings 排序不对' }
if ($findings[0].count -eq 1 -and $findings[1].count -eq 2) { Ok 'findings count 保留聚合后的数量' } else { Bad 'findings count 错误' }
if (@(Get-SysEventFindings ([ordered]@{ ok=$false; items=@() })).Count -eq 0) { Ok 'ok=false 时 findings 为空' } else { Bad 'ok=false 仍产出 findings' }

# ---- 5. 降级：日志不可读 → ok=false + reason，items 为空 ----
$script:origReadable = Get-Command Test-SysEventLogReadable
function Test-SysEventLogReadable { return $false }
function Get-MockedWinEvent { param($FilterHashtable, $MaxEvents); throw 'log unreadable' }
$oldWinEvent = Get-Command Get-WinEvent
# 用函数覆盖（仅本 runspace 的探针进程内）
function Get-WinEvent { param($FilterHashtable, $MaxEvents, $Path, $Oldest, $ErrorAction); throw 'mocked unreadable' }
$bad = Get-SysEvents ([datetime]'2026-11-27 19:00:00') ([datetime]'2026-11-27 20:00:00') 10
if ($bad.ok -eq $false -and $bad.reason -eq 'logUnavailable' -and @($bad.items).Count -eq 0) { Ok '日志不可读返回 ok=false + logUnavailable，items 为空' } else { Bad ('降级结果错误: ' + ($bad | ConvertTo-Json -Compress)) }
Remove-Item function:Test-SysEventLogReadable -ErrorAction SilentlyContinue
Remove-Item function:Get-WinEvent -ErrorAction SilentlyContinue
. (Join-Path $root 'src\app\sys-events.ps1')   # 恢复真实函数定义

# ---- 6. 查成功无事件 / 窗口过滤 / 截断 ----
# 必须定义成 ScriptMethod；写成 ToXml={...} 只是脚本块属性，PowerShell 不会当方法调用
function New-EventFixture([string]$provider, [int]$id, [datetime]$at, [string]$xml) {
    $e = [pscustomobject]@{ LogName='System'; ProviderName=$provider; Id=$id; TimeCreated=$at; _xml=$xml }
    $e | Add-Member -MemberType ScriptMethod -Name ToXml -Value ([scriptblock]::Create('return $this._xml')) -Force
    return $e
}
$fixture = @(
    (New-EventFixture 'Disk' 7 ([datetime]'2026-11-27 19:30:00') '<Event><EventData><Data Name="Device">Disk#0</Data></EventData></Event>'),
    (New-EventFixture 'Disk' 7 ([datetime]'2026-11-27 18:00:00') '<Event><EventData/></Event>'),
    (New-EventFixture 'NoMatch' 999 ([datetime]'2026-11-27 19:31:00') '<Event><EventData/></Event>')
)
function Get-WinEvent { param($FilterHashtable, $MaxEvents); return @($script:FixtureEvents) }
$script:FixtureEvents = $fixture
$empty = Get-SysEvents ([datetime]'2026-11-27 20:00:00') ([datetime]'2026-11-27 21:00:00') 10
if ($empty.ok -eq $true -and @($empty.items).Count -eq 0 -and -not $empty.reason) { Ok '窗口内无事件：ok=true + 空 items，reason 为空' } else { Bad '无事件结果错误' }
$win = Get-SysEvents ([datetime]'2026-11-27 19:00:00') ([datetime]'2026-11-27 20:00:00') 10
if ($win.ok -eq $true -and @($win.items).Count -eq 1 -and $win.items[0].at -eq '2026-11-27 19:30:00') { Ok '窗口外事件与未命中事件被过滤' } else { Bad ('窗口过滤错误: ' + (@($win.items) | ConvertTo-Json -Compress)) }
if ($win.items[0].evidence -match 'Device=Disk#0') { Ok 'evidence 摘要进入事件对象' } else { Bad 'evidence 未写入' }
if ($win.items[0].source -eq 'winevent:system' -and $win.items[0].i18nKey -eq 'sysEvent.diskError.title') { Ok '来源标记与 i18nKey 正确' } else { Bad '来源/i18nKey 错误' }
$script:FixtureEvents = @()
function Get-WinEvent { param($FilterHashtable, $MaxEvents); $n = [Math]::Min($MaxEvents, 3); $a = @(); for($i=0;$i -lt $n;$i++){ $a += (New-EventFixture 'Disk' 7 ([datetime]'2026-11-27 19:30:00') '<Event><EventData/></Event>') }; return $a }
$tr = Get-SysEvents ([datetime]'2026-11-27 19:00:00') ([datetime]'2026-11-27 20:00:00') 2
if ($tr.truncated -eq $true) { Ok 'MaxEvents 触顶置 truncated=true' } else { Bad 'truncated 未置位' }
Remove-Item function:Get-WinEvent -ErrorAction SilentlyContinue
. (Join-Path $root 'src\app\sys-events.ps1')

# ---- 7. 真机只读探测：日志可读时能在窗口内跑完（不要求有事件） ----
$sw = [Diagnostics.Stopwatch]::StartNew()
$real = Get-SysEvents (Get-Date).AddMinutes(-2) (Get-Date) 100
$sw.Stop()
if ($real.ok -eq $true -or $real.reason -eq 'logUnavailable') { Ok "真机只读查询完成（ok=$($real.ok) reason=$($real.reason) 耗时 $([int]$sw.ElapsedMilliseconds)ms）" } else { Bad ('真机查询异常: ' + ($real | ConvertTo-Json -Compress)) }
if ($sw.ElapsedMilliseconds -lt 1000) { Ok '单次查询耗时 < 1s（目标 < 500ms）' } else { Bad ('查询过慢: ' + [int]$sw.ElapsedMilliseconds + 'ms') }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-sys-events.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-sys-events.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
