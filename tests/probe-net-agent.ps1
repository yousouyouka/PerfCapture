# 后台采集代理自检（2.2.15 · 批次 F2）
# 用 -ProviderScript 注入假计数器，在临时 DataDir 里真实启动代理进程，验证：
#   增量正确 / 计数器回退不产生负值 / 重启不重复计 / agent.stop 生效并清租约 / 新鲜 app 租约拒绝启动。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-agent.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
$script:np = 0; $script:nf = 0

$work = Join-Path $env:TEMP ('PerfCap-net-agent-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$traffic = Join-Path $work 'traffic'
New-Item -ItemType Directory -Path $traffic -Force | Out-Null
$agent = Join-Path $root 'src\agent\net-agent.ps1'
$daysPath = Join-Path $traffic 'days.json'
$claimPath = Join-Path $traffic 'collector.json'
# 与用户真实后台代理（Local\PerfCapture-NetAgent）隔离，否则它持锁时测试代理一启动就退出
$script:ProbeMutex = 'Local\PerfCapture-NetAgent-Probe-' + $PID

function Run-Agent([string]$Provider, [int]$Ticks, [int]$WaitSec = 0, [int]$IntervalMs = 120) {
    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $agent,
        '-DataDir', $work, '-Ticks', $Ticks, '-IntervalMs', $IntervalMs, '-FlushSec', 1,
        '-ClaimWaitSec', $WaitSec, '-MutexName', $script:ProbeMutex)
    if ($Provider) { $args += @('-ProviderScript', $Provider) }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -PassThru -WindowStyle Hidden
    [void]$p.WaitForExit(60000)
    return [int]$p.ExitCode
}

function Read-DayTotal {
    if (-not (Test-Path -LiteralPath $daysPath)) { return -1 }
    try {
        $doc = Get-Content -LiteralPath $daysPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $dayKey = (Get-Date).ToString('yyyy-MM-dd')
        $n = 0.0
        foreach ($p in $doc.PSObject.Properties) {
            if ($p.Name -match '^\d{4}-\d{2}-\d{2}$' -and $p.Name -eq $dayKey) {
                foreach ($ip in $p.Value.PSObject.Properties) { $n += [double]$ip.Value.r + [double]$ip.Value.s }
            }
        }
        return $n
    } catch { return -2 }
}

# ---- 1. 3 tick 增量正确（500 → 1000 → 1500，前 2 个差值 = 1000） ----
$provSeq = Join-Path $work 'provider-seq.ps1'
@'
$script:SeqIdx = 0
function Get-NetAgentCounters {
    $script:SeqIdx++
    $v = switch ($script:SeqIdx) { 1 { 500 } 2 { 1000 } 3 { 1500 } default { 1500 } }
    return @([ordered]@{ ifIndex = 7; name = 'FakeWifi'; kind = 'wifi'; recvTotal = $v; sentTotal = 0 })
}
'@ | Set-Content -LiteralPath $provSeq -Encoding UTF8
$code = Run-Agent $provSeq 3
$total = Read-DayTotal
if ($code -eq 0) { Ok '代理正常退出（exit 0）' } else { Bad ('代理退出码异常: ' + $code) }
if ($total -eq 1000) { Ok ('3 tick 增量正确（500→1500 累计 1000，实际 ' + $total + '）') } else { Bad ('增量不正确: ' + $total) }
if (Test-Path -LiteralPath (Join-Path $traffic 'agent.json')) { Ok 'agent.json 心跳文件已写' } else { Bad 'agent.json 缺失' }
$claim = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($claim.writer -ne 'agent') { Ok ('退出后租约已释放（writer=' + $claim.writer + '）') } else { Bad '退出后租约仍是 agent' }

# ---- 2. 计数器回退不产生负值（1000 → 3000 → 500 → 800：+2000，回退，再 +300） ----
Remove-Item -LiteralPath $daysPath -Force -ErrorAction SilentlyContinue
$provRoll = Join-Path $work 'provider-rollback.ps1'
@'
$script:SeqIdx = 0
function Get-NetAgentCounters {
    $script:SeqIdx++
    $v = switch ($script:SeqIdx) { 1 { 1000 } 2 { 3000 } 3 { 500 } 4 { 800 } default { 800 } }
    return @([ordered]@{ ifIndex = 7; name = 'FakeWifi'; kind = 'wifi'; recvTotal = $v; sentTotal = 0 })
}
'@ | Set-Content -LiteralPath $provRoll -Encoding UTF8
$code = Run-Agent $provRoll 4
$total = Read-DayTotal
if ($code -eq 0 -and $total -eq 2300) { Ok ('计数器回退不产生负值（应 2300，实际 ' + $total + '）') } else { Bad ('回退处理不正确: code=' + $code + ' total=' + $total) }

# ---- 3. 重启不重复计（同一计数器状态文件跨两次启动：500+500） ----
Remove-Item -LiteralPath $daysPath -Force -ErrorAction SilentlyContinue
$provState = Join-Path $work 'provider-state.ps1'
@'
function Get-NetAgentCounters {
    $f = $env:PERF_AGENT_FAKE_STATE
    $cur = 0
    if ((Test-Path -LiteralPath $f)) { $cur = [int](Get-Content -LiteralPath $f -Raw) }
    $cur += 500
    Set-Content -LiteralPath $f -Value $cur -NoNewline
    return @([ordered]@{ ifIndex = 7; name = 'FakeWifi'; kind = 'wifi'; recvTotal = $cur; sentTotal = 0 })
}
'@ | Set-Content -LiteralPath $provState -Encoding UTF8
$stateFile = Join-Path $work 'fake-counter.txt'
$env:PERF_AGENT_FAKE_STATE = $stateFile
[void](Run-Agent $provState 2)
[void](Run-Agent $provState 2)
$total = Read-DayTotal
if ($total -eq 1000) { Ok ('两次启动各累计各的增量（应 1000，实际 ' + $total + '）') } else { Bad ('重启重复计: ' + $total) }
Remove-Item Env:PERF_AGENT_FAKE_STATE -ErrorAction SilentlyContinue

# ---- 4. 新鲜 app 租约 → 代理拒绝启动 ----
Remove-Item -LiteralPath $daysPath -Force -ErrorAction SilentlyContinue
$doc = [ordered]@{ writer = 'app'; pid = $PID; since = (Get-Date).ToString('o'); heartbeat = (Get-Date).ToString('o') }
[IO.File]::WriteAllText($claimPath, ($doc | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
$code = Run-Agent $provSeq 2 0
$claim2 = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($code -eq 0 -and $claim2.writer -eq 'app' -and -not (Test-Path -LiteralPath $daysPath)) { Ok '新鲜 app 租约时代理拒绝启动（未写 days.json）' } else { Bad 'app 租约保护失效' }

# ---- 5. agent.stop 生效、清租约、删停止标志 ----
Remove-Item -LiteralPath $claimPath -Force -ErrorAction SilentlyContinue
$args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $agent, '-DataDir', $work,
    '-Ticks', 0, '-IntervalMs', 200, '-FlushSec', 1, '-ClaimWaitSec', 0, '-ProviderScript', $provSeq,
    '-MutexName', $script:ProbeMutex)
$bg = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -PassThru -WindowStyle Hidden
# 必须等代理真正认领租约（writer=agent）再发 stop：心跳先行设计下「等待租约」阶段也会写心跳，
# 那个阶段收到 stop 的契约是清场退出（不认领、不留残留），不是运行中退出（2.2.17）
$started = $false
for ($i = 0; $i -lt 60; $i++) {
    try {
        if ((Test-Path -LiteralPath $claimPath) -and
            ((Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json).writer -eq 'agent')) {
            $started = $true; break
        }
    } catch { }
    Start-Sleep -Milliseconds 250
}
if ($started) { Ok '常驻代理已启动（租约已认领）' } else { Bad '常驻代理没有认领租约' }
$stopPath = Join-Path $traffic 'agent.stop'
[IO.File]::WriteAllText($stopPath, (Get-Date).ToString('o'), (New-Object Text.UTF8Encoding($false)))
$exited = $bg.WaitForExit(10000)
if (-not $exited) { try { Stop-Process -Id $bg.Id -Force } catch { } }
$claim3 = $null
try { $claim3 = Get-Content -LiteralPath $claimPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
if ($exited -and $claim3 -and $claim3.writer -ne 'agent') { Ok 'agent.stop 后代理退出并释放租约' } else { Bad ('agent.stop 未生效: exited=' + $exited) }
if (-not (Test-Path -LiteralPath $stopPath)) { Ok '停止标志已自动删除' } else { Bad '停止标志残留' }

try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-agent.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-agent.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
