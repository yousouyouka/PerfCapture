# iperf3 压测探针（2.2.37 · P4）
#
# 覆盖规划 §4.4：
#   1. 扩展 schema：iperf3-tool 必填字段 / category 枚举 / verifyKind=file / portable / 不提权 /
#      SHA-256 格式 / 许可证如实标注（BSD-3-Clause + Cygwin GPL，不写「官方 Windows 构建」）；
#   2. 供应层契约：verifyKind=file 不要求 shmName，工具型不启动常驻进程；
#   3. 解析：真实 iperf3 3.1.3 -J 结构（已脱敏）→ 吞吐 / 流数 / 协议 / 时长；错误样例 → 如实 errorCode；
#      UDP 样例 → 丢包率；不读 connected/system_info（隐私）；
#   4. 隐私：模块不落盘（无文件写入）、日志不含目标地址；
#   5. 启停配对：无扩展时如实 notInstalled；Stop 会结束 Ctl.pid 指向的子进程并复位状态；
#   6. 本机有 iperf3.exe 时跑一次真实回环压测（自起服务端 → 客户端 → 校验吞吐>0 / 流数=2 → 无残留）。
# 需要 iperf3.exe 时才跑 live 段；没有则如实跳过（不伪造数值）。

$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }
function Warn($m) { $out.Add('  WARN  ' + $m) }
$script:np = 0; $script:nf = 0

# ---------- 1. 扩展注册表 ----------
$reg = Get-Content (Join-Path $root 'extensions.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$entry = @($reg.extensions | Where-Object { $_.id -eq 'iperf3-tool' })[0]
if (-not $entry) {
    Bad 'extensions.json 缺 iperf3-tool'
} else {
    Ok '扩展注册表含 iperf3-tool'
    if (@('datasource', 'sensor', 'display') -contains [string]$entry.category) { Ok ('category 合法（' + $entry.category + '）') }
    else { Bad ('category 不在枚举内：' + $entry.category) }
    foreach ($f in 'id', 'name', 'desc', 'metrics', 'detect', 'payload', 'lifecycle', 'package', 'source', 'permission') {
        if ($null -eq $entry.$f) { Bad ('条目缺字段 ' + $f) }
    }
    if ([string]$entry.mode -eq 'measurement-tool') { Ok 'mode=measurement-tool（按需运行，不常驻）' } else { Bad ('mode 应为 measurement-tool：' + $entry.mode) }
    if ($entry.lifecycle -and $entry.lifecycle.managed -and $entry.lifecycle.stopOnDisable -and -not $entry.lifecycle.autoStart) {
        Ok 'lifecycle：托管 / 关闭即停 / 不自启'
    } else { Bad 'lifecycle 不符（需 managed + stopOnDisable + 非 autoStart）' }
    $pkg = $entry.package
    if (-not $pkg) { Bad '缺 package' } else {
        foreach ($k in 'version', 'url', 'sha256', 'installerRelative', 'processCommand') {
            if (-not $pkg.$k) { Bad ('package 缺字段 ' + $k) }
        }
        if ($pkg.sha256 -match '^[0-9A-F]{64}$') { Ok ('SHA-256 为 64 位大写十六进制（' + $pkg.sha256.Substring(0, 12) + '…）') }
        else { Bad ('sha256 格式不对：' + $pkg.sha256) }
        if ([string]$pkg.url -match '^https://') { Ok '下载地址为 https' } else { Bad '下载地址不是 https' }
        if ([string]$pkg.installerKind -eq 'portable') { Ok 'installerKind=portable（整目录复制，无安装器）' } else { Bad 'installerKind 应为 portable' }
        if ([string]$pkg.verifyKind -eq 'file') { Ok 'verifyKind=file（只校验副本，不启动常驻进程）' } else { Bad 'verifyKind 应为 file' }
        if (-not [bool]$pkg.elevateInstall -and -not [bool]$pkg.requireSignature) { Ok '不提权、不依赖 Authenticode' } else { Bad '工具型扩展不应提权或强制签名' }
        if ($pkg.pageUrl) { Ok '提供官方下载页（手动导入兜底）' } else { Bad '缺 pageUrl' }
        if ([string]$pkg.processCommand -match '\{DIR\}') { Ok 'processCommand 用 {DIR} 模板（不硬编码路径）' } else { Bad 'processCommand 未用 {DIR} 模板' }
    }
    $src = [string]$entry.source + ' ' + [string]$entry.desc
    if ($src -match 'BSD-3-Clause' -and $src -match 'GPL') { Ok '许可证如实标注（iperf3 BSD-3-Clause + Cygwin GPL）' }
    else { Bad 'source 未如实标注许可证（BSD-3-Clause / Cygwin GPL）' }
    if ($src -match '官方 Windows 构建') { Bad '不得把社区 Cygwin 构建写成「官方 Windows 构建」' } else { Ok '未把社区构建写成官方 Windows 构建' }
    if ([string]$entry.permission -match '不落盘') { Ok 'permission 写明目标地址不落盘' } else { Bad 'permission 未写明不落盘' }
}

# ---------- 2. 供应层契约 ----------
. (Join-Path $root 'src\app\85-ExtensionProvision.ps1')
$script:DataDir = Join-Path $env:TEMP ('pciperf-data-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$script:LogDir = $script:DataDir
$script:Root = $root
$spec = $null
try {
    $spec = New-ExtensionProvisionSpec $entry 'install'
    Ok 'New-ExtensionProvisionSpec 接受 verifyKind=file（不要求 shmName）'
} catch {
    Bad ('工具型 spec 构造失败：' + $_.Exception.Message)
}
if ($spec) {
    if ([string]$spec.verifyKind -eq 'file' -and [string]$spec.installerKind -eq 'portable') { Ok 'spec：file + portable' } else { Bad 'spec 类型不符' }
    if ($spec.archiveName -eq 'iperf-3.1.3-win64.zip') { Ok ('归档名来自注册表（' + $spec.archiveName + '）') } else { Bad 'archiveName 未生效' }
    if ([int64]$spec.maxBytes -gt 0 -and [int64]$spec.maxBytes -lt 16777216) { Ok ('maxBytes 合理（' + $spec.maxBytes + '）') } else { Bad 'maxBytes 不合理' }
}
$provSrc = Get-Content (Join-Path $root 'src\app\85-ExtensionProvision.ps1') -Raw -Encoding UTF8
if ($provSrc -match "verifyKind -ne 'file'") { Ok 'worker 对 file 类型跳过 start 阶段' } else { Bad 'worker 未跳过工具型的 start 阶段' }
if ($provSrc -match "verifyKind -eq 'file'") { Ok 'worker 对 file 类型走副本存在校验' } else { Bad 'worker 缺 file 校验分支' }
if ($provSrc -match "'shm', 'process', 'file'") { Ok 'verifyKind 白名单含 file' } else { Bad 'verifyKind 白名单未含 file' }

# ---------- 3. 解析（真实 3.1.3 -J 结构，已脱敏：去掉 system_info / connected） ----------
. (Join-Path $root 'src\app\netdiag-tools.ps1')
. (Join-Path $root 'src\app\netdiag-iperf.ps1')

$sampleTcp = @'
iperf 3.1.3
{
  "start": { "connected": [], "version": "iperf 3.1.3",
    "test_start": { "protocol": "TCP", "num_streams": 2, "blksize": 131072, "duration": 3 } },
  "intervals": [ { "streams": [ { "socket": 4, "bits_per_second": 1.04e10 }, { "socket": 6, "bits_per_second": 1.04e10 } ],
    "sum": { "start": 0, "end": 3.0, "seconds": 3.0, "bytes": 7800000000, "bits_per_second": 2.08e10 } } ],
  "end": { "streams": [ { "sender": { "socket": 4, "bits_per_second": 1.04e10 }, "receiver": { "socket": 4, "bits_per_second": 1.04e10 } },
                       { "sender": { "socket": 6, "bits_per_second": 1.04e10 }, "receiver": { "socket": 6, "bits_per_second": 1.04e10 } } ],
    "sum_sent": { "start": 0, "end": 3.0002, "seconds": 3.0002, "bytes": 7800500000, "bits_per_second": 20800350000.0 },
    "sum_received": { "start": 0, "end": 3.0002, "seconds": 3.0002, "bytes": 7800000000, "bits_per_second": 20799000000.0 },
    "cpu_utilization_percent": { "host_total": 95.5 } }
}
'@
$r1 = ConvertFrom-NetDiagIperfJson $sampleTcp
if ($r1.state -eq 'ok' -and [double]$r1.goodputMbps -eq 20799.0) { Ok ('吞吐解析正确（' + $r1.goodputMbps + ' Mbps，取 sum_received）') }
else { Bad ('吞吐解析不符：state=' + $r1.state + ' goodput=' + $r1.goodputMbps) }
if ([int]$r1.streams -eq 2) { Ok '流数解析正确（num_streams=2）' } else { Bad ('流数解析不符：' + $r1.streams) }
if ([string]$r1.protocol -eq 'TCP') { Ok '协议解析正确（TCP）' } else { Bad ('协议解析不符：' + $r1.protocol) }
if ([double]$r1.seconds -eq 3.0 -and [long]$r1.bytes -eq 7800000000) { Ok '时长与字节解析正确' } else { Bad ('时长/字节不符：' + $r1.seconds + ' / ' + $r1.bytes) }
if ($null -eq $r1.lossPct) { Ok 'TCP 结果不填 UDP 丢包率（缺就留空）' } else { Bad 'TCP 结果错误地给出丢包率' }

$sampleUdp = @'
{ "start": { "test_start": { "protocol": "UDP", "num_streams": 1, "duration": 3 } },
  "end": { "streams": [ { "udp": { "jitter_ms": 0.05, "lost_packets": 3, "lost_percent": 0.31 } } ],
    "sum": { "start": 0, "end": 3, "seconds": 3, "bytes": 360000000, "bits_per_second": 960000000, "jitter_ms": 0.05, "lost_percent": 0.31 } } }
'@
$rUdp = ConvertFrom-NetDiagIperfJson $sampleUdp
if ($rUdp.state -eq 'ok' -and [double]$rUdp.lossPct -eq 0.31 -and [string]$rUdp.protocol -eq 'UDP') { Ok 'UDP 样例：吞吐 + 丢包率 + 协议' }
else { Bad ('UDP 样例解析不符：state=' + $rUdp.state + ' loss=' + $rUdp.lossPct) }

$rErr = ConvertFrom-NetDiagIperfJson '{ "error": "unable to connect to server: Connection refused" }'
if ($rErr.state -eq 'fail' -and $rErr.errorCode -eq 'serverError' -and $rErr.note -match 'refused') { Ok '错误 JSON → serverError + 原始原因' }
else { Bad ('错误样例解析不符：' + $rErr.errorCode) }
$rEmpty = ConvertFrom-NetDiagIperfJson ''
if ($rEmpty.errorCode -eq 'noData') { Ok '空输出 → noData' } else { Bad ('空输出应报 noData，实际 ' + $rEmpty.errorCode) }
$rJunk = ConvertFrom-NetDiagIperfJson 'iperf3: error - something odd happened'
if ($rJunk.errorCode -eq 'noData') { Ok '无 JSON 输出 → noData（不编数值）' } else { Bad ('无 JSON 应报 noData，实际 ' + $rJunk.errorCode) }
$rZero = ConvertFrom-NetDiagIperfJson '{ "start": { "test_start": { "protocol": "TCP", "num_streams": 1 } }, "end": { "sum_sent": { "bits_per_second": 0 } } }'
if ($rZero.state -eq 'fail' -and $rZero.errorCode -eq 'noThroughput') { Ok '吞吐为 0 → noThroughput（不冒充成功）' } else { Bad ('零吞吐应报 noThroughput，实际 ' + $rZero.errorCode) }

# 隐私：解析结果不含地址/主机名
$keys = @($r1.Keys)
if (-not ($keys -contains 'remote') -and -not ($keys -contains 'local') -and -not ($keys -contains 'systemInfo')) { Ok '解析结果不含地址/主机名（隐私）' }
else { Bad ('解析结果混入地址字段：' + ($keys -join ',')) }

# ---------- 4. 隐私：不落盘 / 日志不含目标 ----------
$iperfSrc = Get-Content (Join-Path $root 'src\app\netdiag-iperf.ps1') -Raw -Encoding UTF8
if ($iperfSrc -notmatch 'Set-Content|Out-File|Add-Content|WriteAllText|GetTempFileName') { Ok '模块不写任何文件（目标地址不经 temp 落盘）' }
else { Bad '模块出现文件写入调用' }
$badLog = @()
foreach ($line in ($iperfSrc -split "`r?`n")) {
    if ($line -match 'Write-AppLog' -and $line -match '\$t\b|\$Target\b|target') { $badLog += $line.Trim() }
}
if ($badLog.Count -eq 0) { Ok '日志不含目标地址' } else { Bad ('日志含目标地址：' + ($badLog -join ' | ')) }
if ($iperfSrc -match 'RedirectStandardOutput') { Bad '模块自己拼了重定向（应复用 Invoke-NetDiagProcess）' } else { Ok '复用 Invoke-NetDiagProcess（内存读输出）' }

# ---------- 5. 启停配对 ----------
$script:Msgs = @()
function Send-ToUi($m) { $script:Msgs += $m }
# 先测「无扩展」：不应创建 runspace，只如实回报 notInstalled
$script:NetDiagIperfState.Running = $false
Start-NetDiagIperfJob '127.0.0.1' 5201 3 1
$last = $script:Msgs | Select-Object -Last 1
if ($last.type -eq 'netDiagIperf' -and $last.state -eq 'fail' -and $last.errorCode -eq 'notInstalled') { Ok '扩展层缺失 → notInstalled（不伪造压测）' }
else { Bad ('无扩展时应报 notInstalled，实际 ' + $last.errorCode) }

# 非法目标：白名单拒绝
$script:Msgs = @()
Start-NetDiagIperfJob '1.2.3.4; calc' 5201 3 1
$last = $script:Msgs | Select-Object -Last 1
if ($last.errorCode -eq 'badTarget') { Ok '目标白名单拒绝注入串' } else { Bad ('非法目标应报 badTarget，实际 ' + $last.errorCode) }

# Stop 必须结束 Ctl.pid 且复位状态
$victim = Start-Process -FilePath 'ping.exe' -ArgumentList @('-n', '60', '127.0.0.1') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 300
$script:NetDiagIperfState.Running = $true
$script:NetDiagIperfState.Ctl = [hashtable]::Synchronized(@{ stop = $false; pid = [int]$victim.Id })
$script:NetDiagIperfState.Seconds = 3
$script:NetDiagIperfState.StartedAt = Get-Date
$script:Msgs = @()
Stop-NetDiagIperfJob
Start-Sleep -Milliseconds 400
$alive = Get-Process -Id $victim.Id -ErrorAction SilentlyContinue
if (-not $alive -and -not $script:NetDiagIperfState.Running -and $script:NetDiagIperfState.PS -eq $null) {
    Ok 'Stop 结束子进程并复位状态（无残留）'
} else { Bad 'Stop 后仍有残留进程或状态未复位' }
$last = $script:Msgs | Select-Object -Last 1
if ($last -and $last.type -eq 'netDiagIperf' -and $last.errorCode -eq 'cancelled') { Ok 'Stop 回推 cancelled 状态' } else { Bad 'Stop 未回推 cancelled' }

# 消息契约：Send-NetDiagIperfMsg 自动补 type
$script:Msgs = @()
Send-NetDiagIperfMsg @{ state = 'ok'; goodputMbps = 1.0; streams = 1 }
if ($script:Msgs.Count -eq 1 -and $script:Msgs[0].type -eq 'netDiagIperf') { Ok 'netDiagIperf 消息带 type（bridge 才认）' } else { Bad '消息缺 type' }

# ---------- 6. 真实回环压测（有 iperf3.exe 才跑） ----------
$cands = @()
if ($env:PERFCAPTURE_IPERF3) { $cands += $env:PERFCAPTURE_IPERF3 }
$vendor = Join-Path $env:TEMP 'iperf-probe\x\iperf-3.1.3-win64\iperf3.exe'
$cands += $vendor
$exe = @($cands | Where-Object { $_ -and (Test-Path -LiteralPath $_) })[0]
if (-not $exe) {
    Warn '本机没有 iperf3.exe：跳过真实回环压测（不伪造数值；设置 PERFCAPTURE_IPERF3 可启用）'
} else {
    $port2 = 5393
    $srv = $null
    try {
        $srv = Start-Process -FilePath $exe -ArgumentList @('-s', '-p', [string]$port2, '-1') -PassThru -WindowStyle Hidden
        Start-Sleep -Milliseconds 900
        $ctl = [hashtable]::Synchronized(@{ stop = $false; pid = 0 })
        $raw = Invoke-NetDiagProcess $exe @('-c', '127.0.0.1', '-p', [string]$port2, '-t', '1', '-P', '2', '-J') 40 $ctl
        $parsed = ConvertFrom-NetDiagIperfJson ([string]$raw.out)
        if ($parsed.state -eq 'ok' -and [double]$parsed.goodputMbps -gt 0) { Ok ('真实回环压测：' + $parsed.goodputMbps + ' Mbps') }
        else { Bad ('真实回环压测未拿到吞吐：' + $parsed.errorCode + ' / ' + ([string]$raw.err).Trim()) }
        if ([int]$parsed.streams -eq 2) { Ok '真实结果流数=2' } else { Bad ('真实结果流数不符：' + $parsed.streams) }
        if ([string]$parsed.protocol -eq 'TCP') { Ok '真实结果协议=TCP' } else { Bad ('真实结果协议不符：' + $parsed.protocol) }
    } catch {
        Bad ('真实回环压测异常：' + $_.Exception.Message)
    } finally {
        try { if ($srv -and -not $srv.HasExited) { Stop-Process -Id $srv.Id -Force } } catch { }
        Start-Sleep -Milliseconds 300
        $left = @(Get-Process -Name 'iperf3' -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) { Ok '压测结束无 iperf3 残留进程' } else { Bad ('仍有 iperf3 残留：' + (($left | ForEach-Object { $_.Id }) -join ',')) }
    }
}

# ---------- 6b. 真实归档：哈希 + portable 布线（有网络才跑，下载失败只 WARN） ----------
if ($entry -and $entry.package) {
    $cache = Join-Path $env:TEMP ('iperf-verify-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $zip = Join-Path $cache 'iperf.zip'
    $downloaded = $false
    try {
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        Invoke-WebRequest -Uri ([string]$entry.package.url) -OutFile $zip -TimeoutSec 120 -UseBasicParsing
        $downloaded = $true
    } catch {
        Warn ('下载归档失败，跳过哈希/布线校验：' + $_.Exception.Message)
    }
    if ($downloaded) {
        try {
            $sha = (Get-FileHash $zip -Algorithm SHA256).Hash
            if ($sha -eq ([string]$entry.package.sha256).ToUpperInvariant()) { Ok '下载归档 SHA-256 与注册表一致（不是编的）' }
            else { Bad ('下载归档哈希不符：注册表 ' + $entry.package.sha256 + ' / 实际 ' + $sha) }
            $x = Join-Path $cache 'x'
            Expand-Archive -LiteralPath $zip -DestinationPath $x -Force
            $rel = [string]$entry.package.installerRelative
            $inner = Join-Path $x $rel
            if (Test-Path -LiteralPath $inner) { Ok ('归档内含 installerRelative（' + $rel + '）') } else { Bad '归档内找不到 installerRelative' }
            # portable 布线：整目录复制到 vendor，再按 {DIR} 展开 processCommand（与 worker 同一步骤）
            $vendor = Join-Path $cache 'vendor'
            New-Item -ItemType Directory -Path $vendor -Force | Out-Null
            Get-ChildItem -LiteralPath $x -Force | Copy-Item -Destination $vendor -Recurse -Force
            $cmd = ([string]$entry.package.processCommand).Replace('{DIR}', $vendor)
            if (Test-Path -LiteralPath $cmd) { Ok 'portable 复制后 {DIR} 展开的 exe 存在' } else { Bad ('复制后找不到 exe：' + $cmd) }
            if (Test-Path -LiteralPath $cmd) {
                $ver = & $cmd -v 2>&1 | Out-String
                if ($LASTEXITCODE -eq 0 -and $ver -match 'iperf') { Ok ('副本可执行（' + (($ver -split "`r?`n")[0]).Trim() + '）') }
                else { Bad ('副本不可执行：' + $ver) }
            }
        } catch {
            Bad ('归档校验异常：' + $_.Exception.Message)
        } finally {
            try { Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

# ---------- 7. 接线守卫 ----------
$capTxt = Get-Content (Join-Path $root 'src\app\60-Capture.ps1') -Raw -Encoding UTF8
if ($capTxt -match "'netDiagIperf'") { Ok 'KnownCommands 含 netDiagIperf' } else { Bad 'KnownCommands 缺 netDiagIperf' }
if ($capTxt -match 'Invoke-NetDiagIperfCommand') { Ok '60-Capture 有 netDiagIperf 分发分支' } else { Bad '缺 netDiagIperf 分发' }
$entryTxt = Get-Content (Join-Path $root 'src\PerfCapture.ps1') -Raw -Encoding UTF8
if ($entryTxt -match 'netdiag-iperf\.ps1') { Ok '入口已登记 netdiag-iperf.ps1' } else { Bad '入口未登记 netdiag-iperf.ps1' }
$netTxt = Get-Content (Join-Path $root 'src\app\36-NetMetrics.ps1') -Raw -Encoding UTF8
if ($netTxt -match 'Update-NetDiagIperfJob' -and $netTxt -match 'Stop-NetDiagIperfJob') { Ok '36 已接 tick + 离页停止' } else { Bad '36 缺 tick 或离页停止' }
$mainTxt = Get-Content (Join-Path $root 'src\app\90-Main.ps1') -Raw -Encoding UTF8
if ($mainTxt -match 'Stop-NetDiagIperfJob') { Ok '90 退出时结束压测进程' } else { Bad '90 退出未结束压测进程' }
$bridgeTxt = Get-Content (Join-Path $root 'ui\js\bridge.js') -Raw -Encoding UTF8
if ($bridgeTxt -match "case 'netDiagIperf'") { Ok 'bridge.js 转发 netDiagIperf' } else { Bad 'bridge.js 缺 netDiagIperf 分发' }
$extTxt = Get-Content (Join-Path $root 'src\app\80-Extensions.ps1') -Raw -Encoding UTF8
if ($extTxt -match 'measurement-tool' -and $extTxt -match 'Stop-NetDiagIperfJob') { Ok '关闭扩展时结束正在跑的压测' } else { Bad '关闭扩展未结束压测' }

$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-netdiag-iperf.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-netdiag-iperf.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
