# 检查更新：多源清单 → RSA 验签 → 版本比较 → 下载资产（边下边算 SHA-256）→ 本地校验
#
# 安全模型（四道闸，缺一不可）：
#   1) 清单必须用内置公钥的 RSA-2048/SHA-256 验签 —— 镜像/代理被劫持也只能拿到验不过的垃圾；
#   2) 安装包按**已验签清单**里的 sha256 + size 本地比对，不符立即删文件；
#   3) 只允许白名单主机；清单 ≤256 KB、资产 ≤60 MB；
#   4) 从不自动安装/执行：下载完只给"打开文件夹/运行安装包"，安装由用户点。
#
# 自动检查策略（用户 2026-11-15 定）：**每次启动最多检查一次**；
#   没发现新版本就停止本次会话的自动检查（下次启动恢复），发现新版本提示后同样不重复检查。
# Windows PowerShell 5.1 默认不加载 System.Net.Http：不显式加载的话，runspace 里
# New-Object System.Net.Http.HttpClient 会拿到 $null（报"不能对 Null 值表达式调用方法"）。
try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch { Write-AppLog ('加载 System.Net.Http 失败: ' + $_.Exception.Message) 'WARN' }


$script:UpdatePublicKeyXml = '<RSAKeyValue><Modulus>v74SUV20i/kw4EIzvlWr+OL5miN6dL8rvH9n0tvX9huqDIK8maFlIMOu3ROztgxzCBQhfW0XBE6SWYrwbJMA7s3YSPC+Ko4hBS0VwbjiBdZ+Dr2uZX6APNCLv7jKME0KeBVbnnRAdchISTHGdcZ1aiEjIfWrhvOMd5FesySJ5sUCZe7BlGPHlpJ2ffx/qJSKU7d/uSIibnUwBnQPKC/0Db2vPemb3Hu0qe/pLRwpXWNPHaxoyZfATauChLNSCWAbs0htQ0M020FmDFEzHkTkMKm8xNO7SGPDL6cgjSho4uV4DqzwCekbaPcwNdPSeLmV9zUMRGcL2OeZlTHEhAwRKQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'

# 只允许这些主机（拒绝重定向到别处也由这层兜底）
$script:UpdateAllowedHosts = @(
    'cdn.jsdelivr.net', 'fastly.jsdelivr.net',
    'raw.githubusercontent.com', 'api.github.com', 'objects.githubusercontent.com', 'github.com',
    'ghproxy.net', 'gitee.com'
)

# 清单源顺序：raw / api 直连仓库、内容即刻更新；jsDelivr 排最后 —— 2.0.21 发布后实测它
# 长时间（数小时以上）仍返回 2.0.10 的旧清单，排第一会把「有新版本」误判成「已是最新」。
# 注意：顺序如今只影响同版本并列时的取舍与日志，真正选中哪一份由 version/serial 最大者决定
# （见下方 UpdateFetchScript 的多源策略）。
$script:UpdateManifestSources = @(
    'https://raw.githubusercontent.com/yousouyouka/PerfCapture/main/updates/latest.json',
    'https://api.github.com/repos/yousouyouka/PerfCapture/contents/updates/latest.json',
    'https://cdn.jsdelivr.net/gh/yousouyouka/PerfCapture@main/updates/latest.json'
)
# B6: Gitee 清单源由 gitee.json 显式开启；默认关闭，不新增域名（gitee.com 已在白名单）。
try {
    $giteeCfg = Join-Path $script:Root 'gitee.json'
    if (Test-Path -LiteralPath $giteeCfg) {
        $gc = Get-Content -LiteralPath $giteeCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($gc -and $gc.enabled -eq $true -and [string]$gc.repoSlug -match '^[^/\s]+/[^/\s]+$') {
            $script:UpdateManifestSources += ('https://gitee.com/' + [string]$gc.repoSlug + '/raw/main/updates/latest.json')
        }
    }
} catch { }

$script:UpdateMaxManifestBytes = 262144
$script:UpdateMaxAssetBytes = 62914560
$script:UpdateAutoCheckDelayMs = 12000

$script:UpdateState = 'idle'        # idle|checking|latest|available|downloading|verifying|ready|error
# 检查失败自动重试：等待 15 秒再查，最多 3 次（失败多半是断网/镜像抖动，重启程序太粗暴）
$script:UpdateRetryCount = 0
$script:UpdateRetryTimer = $null
$script:UpdateExitTimer = $null
$script:UpdateExitRequested = $false
$script:UpdateAutoCheckDone = $false
$script:UpdateCtx = $null
$script:UpdateTimer = $null
$script:UpdateDelayTimer = $null   # 启动后自动检查的延时计时器

# ---------- 工具 ----------
function Compare-AppVersion {
    param([string]$A, [string]$B)
    $sa = @([string]$A -split '\.' | ForEach-Object { $n = 0; if ([int]::TryParse($_, [ref]$n)) { $n } else { 0 } })
    $sb = @([string]$B -split '\.' | ForEach-Object { $n = 0; if ([int]::TryParse($_, [ref]$n)) { $n } else { 0 } })
    $len = [Math]::Max($sa.Count, $sb.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $x = if ($i -lt $sa.Count) { $sa[$i] } else { 0 }
        $y = if ($i -lt $sb.Count) { $sb[$i] } else { 0 }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}

function Test-UpdateHost {
    param([string]$Url)
    try {
        $u = [Uri]$Url
        if ($u.Scheme -ne 'https') { return $false }
        return ($script:UpdateAllowedHosts -contains $u.Host.ToLowerInvariant())
    } catch { return $false }
}

function Test-UpdateSignature {
    param([byte[]]$Bytes, [byte[]]$Signature)
    try {
        $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString($script:UpdatePublicKeyXml)
        $hash = [System.Security.Cryptography.SHA256]::Create()
        $ok = $rsa.VerifyData($Bytes, $hash, $Signature)
        $hash.Dispose(); $rsa.Dispose()
        return $ok
    } catch {
        Write-AppLog ('验签异常: ' + $_.Exception.Message) 'WARN'
        return $false
    }
}

function Send-UpdateState {
    param([hashtable]$Payload)
    $msg = @{ type = 'update'; current = $script:AppVersion }
    foreach ($k in $Payload.Keys) { $msg[$k] = $Payload[$k] }
    Send-ToUi $msg
}

function Stop-UpdateTimer {
    if ($script:UpdateTimer) {
        try { $script:UpdateTimer.Stop(); $script:UpdateTimer.Dispose() } catch { }
        $script:UpdateTimer = $null
    }
}

# ---------- 后台线程里跑的脚本（runspace，不阻塞 UI 线程） ----------
$script:UpdateFetchScript = @'
param($ManifestUrls, $TimeoutSec, $PublicKeyXml, $AllowedHosts, [string]$NetProxyHelper)
if ($NetProxyHelper) { . ([scriptblock]::Create($NetProxyHelper)) }
# M1：显式使用系统代理；探测失败时把 proxy=... 一并带回去，日志里能看出走了哪条路。
$proxyInfo = Get-NetProxyDescriptor ([string]$ManifestUrls[0])
# 多源策略（2.0.22 起）：
#   1) 所有源**同时**取清单与签名，互不等待，总耗时约等于最慢的那个（串行最坏要 3 倍超时）；
#   2) 每个源各自独立验签，验签不过的直接丢弃 —— 镜像出现「新清单 + 旧签名」错配时不牵连其它源；
#   3) 全部收齐后按 version 取最大、同版本再比 serial。某个镜像缓存滞后（jsDelivr 实测长期吐 2.0.10）
#      不会再让检查更新误判成「已是最新」；
#   4) 源顺序只影响同版本并列时的取舍与日志，不再决定结果。
function Test-Host($uri) {
    # 与宿主版 Test-UpdateHost 保持一致：白名单主机 + 仅 HTTPS。
    # 少了 scheme 校验时，重定向到 http://白名单主机 会通过（虽然后面还有验签兜底）。
    try { return ($uri.Scheme -eq 'https' -and $AllowedHosts -contains $uri.Host.ToLowerInvariant()) } catch { return $false }
}
function Test-Sig([byte[]]$Data, [byte[]]$Sig) {
    try {
        $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString($PublicKeyXml)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $ok = $rsa.VerifyData($Data, $sha, $Sig)
        $sha.Dispose(); $rsa.Dispose()
        return $ok
    } catch { return $false }
}
function Compare-Ver([string]$A, [string]$B) {
    $sa = @([string]$A -split '\.' | ForEach-Object { $n = 0; if ([int]::TryParse($_, [ref]$n)) { $n } else { 0 } })
    $sb = @([string]$B -split '\.' | ForEach-Object { $n = 0; if ([int]::TryParse($_, [ref]$n)) { $n } else { 0 } })
    $len = [Math]::Max($sa.Count, $sb.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $x = if ($i -lt $sa.Count) { $sa[$i] } else { 0 }
        $y = if ($i -lt $sb.Count) { $sb[$i] } else { 0 }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}
$errs = @('proxy=' + $proxyInfo.label)
$sigFail = $false
$cands = @()
$http = New-ProxyHttpClient $proxyInfo ([int]($TimeoutSec * 1000))
try { $http.DefaultRequestHeaders.UserAgent.ParseAdd('PerfCapture/1.4') } catch {}
try { $http.DefaultRequestHeaders.Add('Accept', 'application/vnd.github.raw, application/json, */*') } catch {}
# 先把所有请求一次性发出去（清单与签名各一个 Task），再逐个收结果
$pending = @()
foreach ($u in $ManifestUrls) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $mt = $http.GetAsync($u)
        $st = $http.GetAsync($u + '.sig')
        $pending += [pscustomobject]@{ Url = $u; MT = $mt; ST = $st; Sw = $sw }
    } catch {
        $errs += ('{0} 请求未发出: {1}' -f $u, (($_.Exception.Message -split '\r?\n')[0]))
    }
}
foreach ($p in $pending) {
    $u = $p.Url
    try {
        $r = $p.MT.GetAwaiter().GetResult()
        if (-not $r.IsSuccessStatusCode) { $errs += ('{0} HTTP {1}' -f $u, [int]$r.StatusCode); continue }
        # 白名单要按**最终**地址判：允许自动重定向，但重定向到白名单外一律拒绝
        if (-not (Test-Host $r.RequestMessage.RequestUri)) {
            $errs += ('{0} 被重定向到白名单外主机 {1}' -f $u, $r.RequestMessage.RequestUri.Host); continue
        }
        $declared = $r.Content.Headers.ContentLength
        if ($declared -and $declared -gt 262144) { $errs += ('{0} 过大 {1} 字节' -f $u, $declared); continue }
        $mb = $r.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        if ($mb.Length -lt 2 -or $mb.Length -gt 262144) { $errs += ('{0} 大小异常 {1}' -f $u, $mb.Length); continue }

        $sr = $p.ST.GetAwaiter().GetResult()
        if (-not $sr.IsSuccessStatusCode) { $errs += ('{0}.sig HTTP {1}' -f $u, [int]$sr.StatusCode); continue }
        if (-not (Test-Host $sr.RequestMessage.RequestUri)) { $errs += ('{0}.sig 被重定向到白名单外主机' -f $u); continue }
        $sb = $sr.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $sigText = ([Text.Encoding]::ASCII.GetString($sb)) -replace '\s', ''
        $sigRaw = $null
        try { $sigRaw = [Convert]::FromBase64String($sigText) } catch { }
        if (-not $sigRaw -or $sigRaw.Length -ne 256) { $errs += ('{0} 签名不可用（{1} 字符）' -f $u, $sigText.Length); continue }

        if (-not (Test-Sig $mb $sigRaw)) {
            $sigFail = $true
            $errs += ('{0} 签名不符（镜像清单与签名不同步？）' -f $u)
            continue
        }
        # 验签通过还不够：要能读出 version 才能比较新旧，读不出的一律不当候选
        $ver = ''
        $ser = [long]0
        try {
            $jk = ([Text.Encoding]::UTF8.GetString($mb)) | ConvertFrom-Json
            $ver = [string]$jk.version
            if ($jk.serial) { $ser = [long]$jk.serial }
        } catch { }
        if (-not $ver) { $errs += ('{0} 清单缺少 version 字段' -f $u); continue }
        $cands += [pscustomobject]@{
            Url = $u; Ms = $p.Sw.ElapsedMilliseconds; Version = $ver; Serial = $ser
            Manifest = [Convert]::ToBase64String($mb); Sig = [Convert]::ToBase64String($sigRaw)
        }
    } catch {
        $errs += ('{0} 失败: {1}' -f $u, (($_.Exception.Message -split '\r?\n')[0]))
    } finally {
        try { $p.Sw.Stop() } catch { }
    }
}
if ($cands.Count -gt 0) {
    $best = $cands[0]
    foreach ($c in $cands) {
        $cmp = Compare-Ver $c.Version $best.Version
        if ($cmp -gt 0 -or ($cmp -eq 0 -and $c.Serial -gt $best.Serial)) { $best = $c }
    }
    $seen = @($cands | ForEach-Object { [pscustomobject]@{ url = $_.Url; version = $_.Version; serial = $_.Serial } })
    return [pscustomobject]@{
        ok = $true; url = $best.Url; ms = $best.Ms
        manifest = $best.Manifest; sig = $best.Sig; sigFail = $false; errors = $errs
        version = $best.Version; serial = $best.Serial; candidates = $seen; proxy = $proxyInfo.label
    }
}
return [pscustomobject]@{
    ok = $false; url = ''; ms = 0; manifest = ''; sig = ''; sigFail = $sigFail; errors = $errs
    version = ''; serial = [long]0; candidates = @(); proxy = $proxyInfo.label
}
'@

$script:UpdateDownloadScript = @'
param($Urls = $null, $OutPath = '', $PartPath = '', $MaxBytes, $ExpectedSize = 0, $AllowedHosts, $Token, $ProbeMs, $StallSec,
    $SampleBytes = 131072, $SampleMs = 2000, $MinBps = 65536, $SampleTopN = 3, $SwitchWindowSec = 6,
    $ProxyOverride = $null, $Assets = $null, $OutDir = '', [string]$NetProxyHelper)
if ($NetProxyHelper) { . ([scriptblock]::Create($NetProxyHelper)) }
# 资产模型（B3）：$Assets = 数组（Kind/Name/Urls/Size/Sha256/Inner*），候选 = 资产 × URL × 路由。
# 兼容旧调用（B137/B138/选源探针）：未传 $Assets 时用 Urls/OutPath/PartPath/ExpectedSize 合成单资产、保留固定输出路径。
$legacy = -not $Assets
$assetList = New-Object System.Collections.ArrayList
if ($legacy) {
    $nm = [string](Split-Path -Leaf ([string]$OutPath))
    [void]$assetList.Add([pscustomobject]@{ Kind = 'setup'; Name = $nm; Urls = @($Urls | Where-Object { $_ }); Size = [long]$ExpectedSize; Sha256 = ''; InnerName = ''; InnerSize = 0; InnerSha256 = ''; Out = [string]$OutPath; Part = [string]$PartPath })
} else {
    foreach ($a in @($Assets)) {
        $uList = @($a.Urls | Where-Object { $_ })
        if (-not $uList.Count) { continue }
        $safe = ([string]$a.Name) -replace '[\\/:*?"<>|]', '_'
        if (-not $safe) { $safe = 'PerfCapture-update.bin' }
        $aOut = Join-Path $OutDir $safe
        [void]$assetList.Add([pscustomobject]@{ Kind = [string]$a.Kind; Name = [string]$a.Name; Urls = $uList; Size = [long]$a.Size; Sha256 = [string]$a.Sha256; InnerName = [string]$a.InnerName; InnerSize = [long]$a.InnerSize; InnerSha256 = [string]$a.InnerSha256; Out = $aOut; Part = ($aOut + '.part') })
    }
}
$allUrls = @()
foreach ($a in $assetList) { foreach ($u in $a.Urls) { $allUrls += [string]$u } }
# $proxyInfo 仅用于汇总日志与直连兜底判断；实际候选路由按每个 URL 单独生成（PAC 可按主机给出不同结论）。
$proxyInfo = if ($allUrls.Count) { Get-NetProxyDescriptor ([string]$allUrls[0]) } else { Get-NetProxyDescriptor 'https://github.com/' }
$directInfo = Get-DirectProxyInfo
$curPart = [string]$PartPath
function Test-Host($uri) {
    # 与宿主版 Test-UpdateHost 保持一致：白名单主机 + 仅 HTTPS。
    # 少了 scheme 校验时，重定向到 http://白名单主机 会通过（虽然后面还有验签兜底）。
    try { return ($uri.Scheme -eq 'https' -and $AllowedHosts -contains $uri.Host.ToLowerInvariant()) } catch { return $false }
}
function Get-RouteCandidates($u) {
    $routes = @()
    try { if (Get-Command Get-NetRouteCandidates -ErrorAction SilentlyContinue) { $routes = @(Get-NetRouteCandidates ([string]$u) $ProxyOverride) } } catch { $routes = @() }
    if (-not $routes.Count) {
        # 兼容：助手未提供 Get-NetRouteCandidates 时按同一规则兜底构造
        $pi = $ProxyOverride
        if (-not $pi) { try { $pi = Get-NetProxyDescriptor ([string]$u) } catch { $pi = $null } }
        if ($pi -and $pi.active) { $routes += @{ label = [string]$pi.label; info = $pi } }
        $routes += @{ label = 'none'; info = (Get-DirectProxyInfo) }
    }
    return @($routes)
}
$log = New-Object System.Collections.Generic.List[string]
# 结构化诊断事实（B5）：每个候选源的 host / 资产 / 路由 / 状态码 / 首字节耗时 / 取样吞吐 / 状态。
# 只含主机名，不含 IP；state 取值：chosen / healthy / slow / timeout / range-unsupported / unreachable / unmeasured / failed / not-probed。
function Get-SourceFacts {
    param([string]$chosenUrl = '', [string]$chosenRoute = '', [string]$chosenKind = '')
    $rows = New-Object System.Collections.ArrayList
    $probed = @()
    try { if (Get-Variable -Name jobs -ErrorAction SilentlyContinue) { $probed = @($jobs) } } catch { $probed = @() }
    if ($probed.Count -gt 0) {
        foreach ($j in $probed) {
            $hostName = ''; try { $hostName = ([Uri][string]$j.Url).Host } catch { }
            $st = 'unreachable'
            if ($j.Ok) {
                $ss = [string]$j.SampleState
                if ($ss -eq 'ok') { $st = if ([double]$j.SampleBps -ge [double]$MinBps) { 'healthy' } else { 'slow' } }
                elseif ($ss -eq 'slow') { $st = 'slow' }
                elseif ($ss -eq 'timeout') { $st = 'timeout' }
                elseif ($ss -eq 'range-unsupported') { $st = 'range-unsupported' }
                elseif ($ss -eq '') { $st = 'unmeasured' }
                else { $st = 'failed' }
            }
            $chosen = ($j.Ok -and [string]$j.Url -eq $chosenUrl -and [string]$j.RouteLabel -eq $chosenRoute -and [string]$j.AssetKind -eq $chosenKind)
            if ($chosen) { $st = 'chosen' }
            [void]$rows.Add([pscustomobject]@{ host = $hostName; assetKind = [string]$j.AssetKind; route = [string]$j.RouteLabel; status = [int]$j.Status; ttfbMs = [int]$j.Ms; bps = [int]$j.SampleBps; state = $st; chosen = [bool]$chosen })
        }
    } else {
        $ol = @()
        try { if (Get-Variable -Name ordered -ErrorAction SilentlyContinue) { $ol = @($ordered) } } catch { $ol = @() }
        foreach ($c in $ol) {
            $hostName = ''; try { $hostName = ([Uri][string]$c.Url).Host } catch { }
            $chosen = ([string]$c.Url -eq $chosenUrl -and [string]$c.RouteLabel -eq $chosenRoute -and [string]$c.AssetKind -eq $chosenKind)
            [void]$rows.Add([pscustomobject]@{ host = $hostName; assetKind = [string]$c.AssetKind; route = [string]$c.RouteLabel; status = 0; ttfbMs = 0; bps = 0; state = $(if ($chosen) { 'chosen' } else { 'not-probed' }); chosen = [bool]$chosen })
        }
    }
    return $rows.ToArray()
}
function Fail([string]$code, [bool]$keepPart = $false) {
    # 全源失败时保留 .part：下次重试/重启后能接着下（大小与整包哈希仍会兜底校验）。
    if (-not $keepPart) {
        try { if ($curPart -and (Test-Path -LiteralPath $curPart)) { Remove-Item -LiteralPath $curPart -Force -ErrorAction SilentlyContinue } } catch { }
    }
    return [pscustomobject]@{ ok = $false; err = $code; sha256 = ''; size = 0; url = ''; proxy = $proxyInfo.label; assetKind = ''; name = ''; outPath = ''; sources = @(Get-SourceFacts); log = @($log) }
}
$ordered = New-Object System.Collections.ArrayList
foreach ($a in $assetList) {
    foreach ($u in $a.Urls) {
        foreach ($r in @(Get-RouteCandidates $u)) {
            [void]$ordered.Add([pscustomobject]@{ AssetKind = [string]$a.Kind; Asset = $a; Url = [string]$u; RouteLabel = [string]$r.label; Info = $r.info; Out = [string]$a.Out; Part = [string]$a.Part; ExpSize = [long]$a.Size })
        }
    }
}
$log.Add('assets ' + ((@($assetList | ForEach-Object { $_.Kind + ':' + $_.Name }) -join ',')))
$log.Add('proxy ' + ((@($ordered | ForEach-Object { $_.RouteLabel }) | Select-Object -Unique) -join ','))

# ---------- 1. 探测：并发 Range 0-0，按首字节耗时排队（代理/直连候选同池竞速） ----------
if ($ordered.Count -gt 1) {
    $clients = @{}
    $cts = $null
    try {
        try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch { throw 'nohttp' }
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([int]$ProbeMs)
        $jobs = @()
        foreach ($c in $ordered) {
            $http = $clients[[string]$c.RouteLabel]
            if (-not $http) {
                $http = New-ProxyHttpClient $c.Info ([int]$ProbeMs + 2000)
                try { $http.DefaultRequestHeaders.UserAgent.ParseAdd('PerfCapture/2.1') } catch { }
                $clients[[string]$c.RouteLabel] = $http
            }
            $w = [Diagnostics.Stopwatch]::StartNew()
            $t = $null
            try {
                $rq = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, [string]$c.Url)
                $rq.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue(0, 0)
                $t = $http.SendAsync($rq, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token)
            } catch { }
            $jobs += [pscustomobject]@{ Url = [string]$c.Url; RouteLabel = [string]$c.RouteLabel; Info = $c.Info; AssetKind = [string]$c.AssetKind; Asset = $c.Asset; Out = [string]$c.Out; Part = [string]$c.Part; ExpSize = [long]$c.ExpSize; Task = $t; Sw = $w; Ms = -1; Ok = $false; Status = 0; SoSettled = $false; SampleState = ''; SampleBps = 0.0 }
        }
        # 轮询直到全部完成或总预算用完：
        # 不能用 WaitAny（只等第一个完成，稍慢的可达源会被误判 unreachable），也不能等 WaitAll 之后再读耗时
        # （那样所有源的首字节耗时都会变成"最后一个完成的时间"，排序失去意义）。每个任务完成当下立刻记耗时。
        $waitSw = [Diagnostics.Stopwatch]::StartNew()
        while ($waitSw.ElapsedMilliseconds -lt [int]$ProbeMs) {
            $pending = $false
            foreach ($j in $jobs) {
                if ($j.SoSettled) { continue }
                if (-not $j.Task) { $j.SoSettled = $true; continue }
                if (-not $j.Task.IsCompleted) { $pending = $true; continue }
                try {
                    $rs = $j.Task.GetAwaiter().GetResult()
                    if ($rs) { $j.Status = [int]$rs.StatusCode }
                    if ($rs -and $rs.IsSuccessStatusCode) { $j.Ok = $true; $j.Ms = [int]$j.Sw.ElapsedMilliseconds }
                    if ($rs) { $rs.Dispose() }
                } catch { }
                try { $j.Sw.Stop() } catch { }
                $j.SoSettled = $true
            }
            if (-not $pending) { break }
            Start-Sleep -Milliseconds 15
        }
        $tasks = @($jobs | Where-Object { $_.Task } | ForEach-Object { $_.Task })
        # 阶段一收尾：取消未完成的探测任务并等待一小会儿，避免后台连接拖到下载阶段
        try { $cts.Cancel() } catch { }
        if ($tasks.Count) { try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks, 500) } catch { } }
        foreach ($j in $jobs) {
            if (-not $j.SoSettled) { try { $j.Sw.Stop() } catch { } }
            $log.Add('probe ' + $j.Url + ' via ' + $j.RouteLabel + ' -> ' + $(if ($j.Ok) { [string]$j.Ms + 'ms' } else { 'unreachable' }))
        }
        # ---------- 1b. 吞吐取样 + 排序（B1） ----------
        # 首字节快不等于下载快：对首字节最快的头几个可达源读一小段（Range 0-(SampleBytes-1)），
        # 按"首字节耗时 + 整包大小/实测吞吐"排序。只读内存、不落盘；取样失败只降级，不阻断下载。
        function Get-RankedUrls($jobs, [double]$minBps) {
            $ranked = New-Object System.Collections.Generic.List[object]
            $okJobs = @($jobs | Where-Object { $_.Ok })
            if ($okJobs.Count -eq 0) { return @() }
            $healthy = @(); $unmeasured = @(); $slow = @()
            foreach ($j in $okJobs) {
                $st = [string]$j.SampleState
                if ($st -eq 'ok' -and [double]$j.SampleBps -ge $minBps) { $healthy += $j }
                elseif ($st -eq '' -or $st -eq 'range-unsupported') { $unmeasured += $j }
                else { $slow += $j }
            }
            $hSorted = @($healthy | Sort-Object -Property @{ Expression = {
                        if ([long]$_.ExpSize -gt 0) { [double]$_.Ms + ([double]$_.ExpSize * 1000.0 / [math]::Max(1.0, [double]$_.SampleBps)) }
                        else { -[double]$_.SampleBps }
                    } }, @{ Expression = { [int]$_.Ms } })
            foreach ($j in $hSorted) { [void]$ranked.Add($j) }
            foreach ($j in @($unmeasured | Sort-Object -Property @{ Expression = { [int]$_.Ms } })) { [void]$ranked.Add($j) }
            foreach ($j in @($slow | Sort-Object -Property @{ Expression = { -[double]$_.SampleBps } }, @{ Expression = { [int]$_.Ms } })) { [void]$ranked.Add($j) }
            # 注意：List[object] 直接 @(...) 在 PowerShell 5.1 里会抛"Argument types do not match"，必须 ToArray()
            return $ranked.ToArray()
        }

        $good = @($jobs | Where-Object { $_.Ok } | Sort-Object -Property Ms)
        if ($SampleBytes -gt 0 -and $good.Count -gt 1) {
            $topN = if ($SampleTopN -gt 0) { [int]$SampleTopN } else { 3 }
            $cands = @($jobs | Where-Object { $_.Ok } | Sort-Object -Property Ms | Select-Object -First $topN)
            $sclients = @{}
            $scts = $null
            $sjobs = @()
            try {
                $scts = New-Object System.Threading.CancellationTokenSource
                $scts.CancelAfter([int]$SampleMs)
                foreach ($j in $cands) {
                    $scli = $sclients[[string]$j.RouteLabel]
                    if (-not $scli) {
                        $scli = New-ProxyHttpClient $j.Info ([int]$SampleMs + 2000)
                        try { $scli.DefaultRequestHeaders.UserAgent.ParseAdd('PerfCapture/2.1') } catch { }
                        $sclients[[string]$j.RouteLabel] = $scli
                    }
                    $sw = [Diagnostics.Stopwatch]::StartNew()
                    $t = $null
                    try {
                        $rq = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, [string]$j.Url)
                        $rq.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue(0, [int64]($SampleBytes - 1))
                        $t = $scli.SendAsync($rq, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $scts.Token)
                    } catch { }
                    $sjobs += [pscustomobject]@{ Url = [string]$j.Url; RouteLabel = [string]$j.RouteLabel; AssetKind = [string]$j.AssetKind; Job = $j; Task = $t; Resp = $null; ReadTask = $null; Sw = $sw; Done = $false; State = 'fail'; Bps = 0.0; Bytes = 0; Ms = 0 }
                }
                $sloop = [Diagnostics.Stopwatch]::StartNew()
                $sampledCancelled = $false
                while ($sloop.ElapsedMilliseconds -lt [int]$SampleMs) {
                    if ($Token -and $Token.IsCancellationRequested) { $sampledCancelled = $true; break }
                    $pendingCount = 0
                    foreach ($sj in $sjobs) {
                        if ($sj.Done) { continue }
                        if (-not $sj.Task) { $sj.Done = $true; $sj.State = 'fail'; continue }
                        if (-not $sj.Resp) {
                            if (-not $sj.Task.IsCompleted) { $pendingCount++; continue }
                            try {
                                $rs = $sj.Task.GetAwaiter().GetResult()
                                if ($rs -and $rs.IsSuccessStatusCode) {
                                    $code = [int]$rs.StatusCode
                                    $cr = ''
                                    try { if ($rs.Content.Headers.ContentRange) { $cr = [string]$rs.Content.Headers.ContentRange } } catch { }
                                    if ($code -eq 206 -and $cr -match '^bytes\s+0-') {
                                        $sj.Resp = $rs
                                        $sj.ReadTask = $rs.Content.ReadAsByteArrayAsync()
                                        $pendingCount++
                                    } else {
                                        # 200（忽略 Range）不读正文，避免把整包读进内存
                                        $sj.State = if ($code -eq 200) { 'range-unsupported' } else { 'fail' }
                                        $sj.Done = $true
                                        try { $rs.Dispose() } catch { }
                                    }
                                } else {
                                    $sj.State = 'fail'; $sj.Done = $true
                                    try { if ($rs) { $rs.Dispose() } } catch { }
                                }
                            } catch { $sj.State = 'fail'; $sj.Done = $true }
                        } elseif ($sj.ReadTask -and $sj.ReadTask.IsCompleted) {
                            try {
                                $arr = $sj.ReadTask.GetAwaiter().GetResult()
                                $len = if ($arr) { [int]$arr.Length } else { 0 }
                                $ms = [int]$sj.Sw.ElapsedMilliseconds
                                if ($ms -lt 1) { $ms = 1 }
                                $sj.Bytes = $len; $sj.Ms = $ms
                                if ($len -gt 0) {
                                    $sj.Bps = [math]::Round($len * 1000.0 / $ms, 0)
                                    $sj.State = if ($sj.Bps -ge $MinBps) { 'ok' } else { 'slow' }
                                } else { $sj.State = 'fail' }
                            } catch { $sj.State = 'timeout' }
                            $sj.Done = $true
                            try { if ($sj.Resp) { $sj.Resp.Dispose() } } catch { }
                        } else { $pendingCount++ }
                    }
                    if ($pendingCount -eq 0) { break }
                    Start-Sleep -Milliseconds 25
                }
                $anyPending = $false
                foreach ($sj in $sjobs) { if (-not $sj.Done) { $anyPending = $true } }
                if ($anyPending -or $sampledCancelled) { try { $scts.Cancel() } catch { } }
                if ($sampledCancelled) {
                    foreach ($sj in $sjobs) { if ($sj.Resp) { try { $sj.Resp.Dispose() } catch { } } }
                    return (Fail 'CANCELLED')
                }
                foreach ($sj in $sjobs) {
                    if (-not $sj.Done) { $sj.State = 'timeout'; $sj.Done = $true }
                    if ($sj.Resp) { try { $sj.Resp.Dispose() } catch { } }
                    foreach ($jj in $jobs) {
                        if ([string]$jj.Url -eq [string]$sj.Url -and [string]$jj.RouteLabel -eq [string]$sj.RouteLabel -and [string]$jj.AssetKind -eq [string]$sj.AssetKind) {
                            if ($sj.State -eq 'ok' -or $sj.State -eq 'slow') { $jj.SampleState = 'ok' } else { $jj.SampleState = $sj.State }
                            $jj.SampleBps = [double]$sj.Bps
                        }
                    }
                    $msTxt = if ($sj.Ms -gt 0) { [string]$sj.Ms } else { [string][int]$sj.Sw.ElapsedMilliseconds }
                    $log.Add('sample ' + $sj.Url + ' via ' + $sj.RouteLabel + ' -> ' + [string]$sj.Bps + 'B/s (' + $msTxt + 'ms, ' + [string]$sj.Bytes + 'B, ' + $sj.State + ')')
                }
                $good = @(Get-RankedUrls $jobs $MinBps)
            } catch {
                $log.Add('sample error: ' + [string]$_.Exception.Message)
            } finally {
                try { if ($scts) { $scts.Dispose() } } catch { }
                foreach ($c in @($sclients.Values)) { try { if ($c) { $c.Dispose() } } catch { } }
            }
        } else {
            if ($good.Count -ge 1 -and $SampleBytes -gt 0) { $log.Add('sample skipped(only)') }
            $good = @(Get-RankedUrls $jobs $MinBps)
        }
        # M1 直连回退：代理下所有源都探不通时，用直连再探一次（只多一次探测预算）。
        if (-not $good.Count -and $proxyInfo.active) {
            $log.Add('proxy unreachable -> retry probe direct')
            $dhttp = $null; $dcts = $null
            try {
                $dhttp = New-ProxyHttpClient $directInfo ([int]$ProbeMs + 2000)
                $dcts = New-Object System.Threading.CancellationTokenSource
                $dcts.CancelAfter([int]$ProbeMs)
                foreach ($j in $jobs) {
                    $t = $null
                    try {
                        $rq = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $j.Url)
                        $rq.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue(0, 0)
                        $t = $dhttp.SendAsync($rq, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $dcts.Token)
                        if ($t.IsCompleted) {
                            $rs = $t.GetAwaiter().GetResult()
                            if ($rs -and $rs.IsSuccessStatusCode) { $j.Ok = $true; $j.Ms = [int]$j.Sw.ElapsedMilliseconds; $j.RouteLabel = 'none'; $j.Info = $directInfo }
                            if ($rs) { $rs.Dispose() }
                        }
                    } catch { }
                    $log.Add('direct ' + $j.Url + ' -> ' + $(if ($j.Ok) { [string]$j.Ms + 'ms' } else { 'unreachable' }))
                }
                $good = @(Get-RankedUrls $jobs $MinBps)
            } catch { } finally {
                try { if ($dcts) { $dcts.Dispose() } } catch { }
                try { if ($dhttp) { $dhttp.Dispose() } } catch { }
            }
        }
        $bad = @($jobs | Where-Object { -not $_.Ok })
        if ($good.Count) { $ordered = @($good + $bad) }
    } catch {
    } finally {
        try { if ($cts) { $cts.Dispose() } } catch { }
        foreach ($c in @($clients.Values)) { try { if ($c) { $c.Dispose() } } catch { } }
    }
}

# ---------- 2. 多源接力：续传写入 .part，失败换源继续 ----------
$ok = $false
$usedUrl = ''
$usedRoute = [string]$proxyInfo.label
$usedAssetKind = ''
$usedName = ''
$lastPart = ''
# 尝试表就是排序后的候选（每个候选自带 资产 / Url / 路由 Info），代理、直连、setup、wrapper 同池竞争。
$attempts = @($ordered)
$curPart = [string]$PartPath
foreach ($a in $attempts) {
    $u = [string]$a.Url
    $pi = $a.Info
    $routeLabel = [string]$a.RouteLabel
    $asset = $a.Asset
    $outPath = [string]$a.Out
    $partPath = [string]$a.Part
    $expSize = [long]$a.ExpSize
    # 换资产：上一个资产留下的 .part 不再有用，先删掉再开始新资产（R6）
    if ($lastPart -and $lastPart -ne $partPath) {
        try { if (Test-Path -LiteralPath $lastPart) { Remove-Item -LiteralPath $lastPart -Force -ErrorAction SilentlyContinue } } catch { }
    }
    $lastPart = $partPath
    $curPart = $partPath
    $log.Add('attempt ' + $u + ' via ' + $routeLabel)
    if ($Token -and $Token.IsCancellationRequested) { return (Fail 'CANCELLED') }
    $existing = 0
    try { if (Test-Path -LiteralPath $partPath) { $existing = [int64](Get-Item -LiteralPath $partPath).Length } } catch { $existing = 0 }
    if ($expSize -gt 0 -and $existing -ge $expSize) { break }
    $req = [System.Net.HttpWebRequest]::Create([string]$u)
    [void](Set-RequestProxy $req $pi)
    $req.Method = 'GET'
    $req.AllowAutoRedirect = $true
    $req.UserAgent = 'PerfCapture/2.1'
    $req.Timeout = 20000
    $req.ReadWriteTimeout = [int]([math]::Max(5, [int]$StallSec) * 1000)
    if ($existing -gt 0) { [void]$req.AddRange([int64]$existing) }
    $resp = $null
    try { $resp = $req.GetResponse() }
    catch [System.Net.WebException] {
        $st = 0
        try { if ($_.Exception.Response) { $st = [int]$_.Exception.Response.StatusCode } } catch { }
        if ($st -eq 416) { try { Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue } catch { } }
        $log.Add($u + ' -> ' + $st + ' / connect-or-stall')
        continue
    } catch {
        $log.Add($u + ' -> ' + (($_.Exception.Message -split "`r?`n")[0]))
        continue
    }
    $fs = $null
    $stream = $null
    try {
        if (-not (Test-Host $resp.ResponseUri)) { $log.Add($u + ' -> redirect ' + $resp.ResponseUri.Host); continue }
        $code = [int]$resp.StatusCode
        # 续写必须有连续性证据（R3）：206 且 Content-Range 起点 == 现有 .part 长度；否则删 .part 从 0 重下
        $append = ($code -eq 206 -and $existing -gt 0)
        if ($append) {
            $cr = ''
            try { $cr = [string]$resp.Headers['Content-Range'] } catch { }
            if (-not ($cr -match ('^bytes\s+' + [string][int64]$existing + '-'))) {
                $log.Add($u + ' via ' + $routeLabel + ' -> bad Content-Range (' + $cr + '), restart')
                $append = $false
            }
        }
        if (-not $append) {
            $existing = 0
            try { if (Test-Path -LiteralPath $partPath) { Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue } } catch { }
        }
        $len = [int64]$resp.ContentLength
        $total = if ($len -ge 0) { $len + $existing } else { [int64]0 }
        if ($expSize -gt 0 -and $total -gt 0 -and $total -ne $expSize) {
            $log.Add($u + ' -> size ' + $total + ' != ' + $expSize); continue
        }
        if ($MaxBytes -gt 0 -and $total -gt $MaxBytes) { return (Fail 'TOO_LARGE') }
        $mode = if ($append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
        $fs = [IO.File]::Open($partPath, $mode, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $stream = $resp.GetResponseStream()
        $buf = New-Object byte[] 65536
        $recv = $existing
        # 慢源中途切换（B2）：每 SwitchWindowSec 秒算一次窗口速率；低于 MinBps 且剩余不少时换下一个候选
        $winSw = [Diagnostics.Stopwatch]::StartNew()
        $winBytes = [int64]$recv
        while ($true) {
            if ($Token -and $Token.IsCancellationRequested) { throw 'CANCELLED' }
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $fs.Write($buf, 0, $n)
            $recv += $n
            if ($MaxBytes -gt 0 -and $recv -gt $MaxBytes) { throw 'TOO_LARGE' }
            if ($SwitchWindowSec -gt 0 -and $winSw.Elapsed.TotalSeconds -ge [double]$SwitchWindowSec) {
                $winRate = ($recv - $winBytes) / [math]::Max(0.001, $winSw.Elapsed.TotalSeconds)
                $remain = if ($expSize -gt 0) { [int64]$expSize - [int64]$recv } else { [int64]999999999 }
                if ($winRate -lt [double]$MinBps -and $remain -gt (4.0 * [double]$MinBps * [double]$SwitchWindowSec)) {
                    $log.Add('slow ' + [int]$winRate + 'B/s -> switch')
                    throw 'SLOW_SWITCH'
                }
                $winBytes = [int64]$recv
                $winSw.Restart()
            }
        }
        $fs.Flush()
        $fs.Dispose(); $fs = $null
        $stream.Dispose(); $stream = $null
        $resp.Close()
        $got = [int64]0
        try { $got = (Get-Item -LiteralPath $partPath).Length } catch { $got = $recv }
        if ($expSize -gt 0 -and $got -ne $expSize) {
            $log.Add($u + ' -> incomplete ' + $got + '/' + $expSize)
            continue
        }
        $ok = $true
        $usedUrl = [string]$u
        $usedRoute = $routeLabel
        $usedAssetKind = [string]$asset.Kind
        $usedName = [string]$asset.Name
        break
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg -eq 'TOO_LARGE' -or $msg -eq 'CANCELLED') {
            try { if ($fs) { $fs.Dispose() } } catch { }
            try { if ($stream) { $stream.Dispose() } } catch { }
            return (Fail $msg)
        }
        if ($msg -eq 'SLOW_SWITCH') {
            $log.Add($u + ' via ' + $routeLabel + ' -> slow, switch')
            continue
        }
        $log.Add($u + ' -> ' + (($msg -split "`r?`n")[0]))
    } finally {
        try { if ($fs) { $fs.Dispose() } } catch { }
        try { if ($stream) { $stream.Dispose() } } catch { }
        try { if ($resp) { $resp.Close() } } catch { }
    }
}
if (-not $ok) { return (Fail 'NO_SOURCE' $true) }

# ---------- 3. 收尾：.part 转正 + 整体哈希 ----------
try {
    if (Test-Path -LiteralPath $outPath) { Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue }
    Move-Item -LiteralPath $partPath -Destination $outPath -Force
} catch {
    return (Fail ('MOVE ' + (($_.Exception.Message -split "`r?`n")[0])))
}
$size = 0
try { $size = (Get-Item -LiteralPath $outPath).Length } catch { }
$hex = ''
try { $hex = (Get-FileHash -LiteralPath $outPath -Algorithm SHA256).Hash.ToLowerInvariant() } catch { }
return [pscustomobject]@{ ok = $true; err = ''; sha256 = $hex; size = $size; url = $usedUrl; proxy = $usedRoute; assetKind = $usedAssetKind; name = $usedName; outPath = $outPath; sources = @(Get-SourceFacts $usedUrl $usedRoute $usedAssetKind); log = @($log) }
'@

# ---------- 检查更新（异步） ----------
function Start-UpdateCheck {
    param([string]$Reason = 'manual')
    if ($script:UpdateCtx) { Write-AppLog ("已有任务在进行（$($script:UpdateCtx.Kind)），忽略本次检查") 'WARN'; return }
    if ($script:UpdateDelayTimer) { try { $script:UpdateDelayTimer.Stop(); $script:UpdateDelayTimer.Dispose() } catch { }; $script:UpdateDelayTimer = $null }
    $script:UpdateState = 'checking'
    Send-UpdateState @{ state = 'checking'; reason = $Reason }
    Write-AppLog ("检查更新开始（$Reason）")

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:UpdateFetchScript)
    [void]$ps.AddParameter('ManifestUrls', $script:UpdateManifestSources)
    [void]$ps.AddParameter('TimeoutSec', 6)
    [void]$ps.AddParameter('PublicKeyXml', $script:UpdatePublicKeyXml)
    [void]$ps.AddParameter('AllowedHosts', $script:UpdateAllowedHosts)
    [void]$ps.AddParameter('NetProxyHelper', $script:NetProxyHelper)
    $handle = $ps.BeginInvoke()
    $script:UpdateCtx = @{ Kind = 'check'; PS = $ps; Handle = $handle; Reason = $Reason; Started = (Get-Date) }

    Stop-UpdateTimer
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $timer.add_Tick({
        try { Invoke-UpdateTick } catch { Write-AppLog ('更新计时器异常: ' + $_.Exception.Message) 'WARN'; Stop-UpdateTimer }
    })
    $timer.Start()
    $script:UpdateTimer = $timer
}

function Complete-UpdateCheck {
    param($Ctx)
    $result = $null
    try { $result = $Ctx.PS.EndInvoke($Ctx.Handle) } catch { Write-AppLog ('取更新结果失败: ' + $_.Exception.Message) 'WARN' }
    try { $Ctx.PS.Dispose() } catch { }
    Stop-UpdateTimer
    $script:UpdateCtx = $null

    $obj = $null
    if ($result) { $obj = @($result)[0] }
    if (-not $obj -or -not $obj.ok) {
        $detail = ''
        if ($obj -and $obj.errors) { $detail = (@($obj.errors) -join '；') }
        if ($obj -and $obj.proxy) { $detail += '；proxy=' + $obj.proxy }
        if ($obj -and $obj.sigFail) {
            # 至少有一个源确实取到了文件，但签名对不上 —— 按被篡改处理，不降级接受
            Write-AppLog ('所有可取到的清单都验签失败，已拒绝: ' + $detail) 'WARN'
            $script:UpdateState = 'error'
            Send-UpdateState @{ state = 'error'; reason = $Ctx.Reason; detail = 'signature'; hint = 'update.hint.tampered'; sources = $detail }
            Schedule-UpdateRetry $Ctx.Reason
            return
        }
        Write-AppLog ('检查更新失败（所有源都不通）: ' + $detail) 'WARN'
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; reason = $Ctx.Reason; detail = $detail; hint = 'update.hint.offline' }
            Schedule-UpdateRetry $Ctx.Reason
        return
    }

    $bytes = [Convert]::FromBase64String($obj.manifest)
    $sig = [Convert]::FromBase64String($obj.sig)
    if (-not (Test-UpdateSignature -Bytes $bytes -Signature $sig)) {
        Write-AppLog ('清单验签失败，已拒绝: ' + $obj.url) 'WARN'
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; reason = $Ctx.Reason; detail = 'signature'; hint = 'update.hint.tampered' }
            Schedule-UpdateRetry $Ctx.Reason
        return
    }
    # 有源被跳过（签名错配 / 体积超限 / 重定向等）：正常也要记一笔，方便排查镜像问题
    if ($obj.errors -and @($obj.errors).Count) {
        Write-AppLog ('已跳过 ' + @($obj.errors).Count + ' 个清单源：' + (@($obj.errors) -join '；')) 'WARN'
    }

    $man = $null
    try { $man = ([Text.Encoding]::UTF8.GetString($bytes)) | ConvertFrom-Json } catch { }
    if (-not $man -or -not $man.version) {
        Write-AppLog '清单内容不合法（缺 version）' 'WARN'
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; reason = $Ctx.Reason; detail = 'schema'; hint = 'update.hint.tampered' }
            Schedule-UpdateRetry $Ctx.Reason
        return
    }

    $newer = (Compare-AppVersion $man.version $script:AppVersion) -gt 0
    $skipped = ($script:Cfg.updateCheck -and $script:Cfg.updateCheck.skippedVersion -eq $man.version)
    Write-AppLog ("清单版本 {0}（serial {1}），当前 {2}，来源 {3}（{4} ms，proxy={5}）" -f $man.version, $obj.serial, $script:AppVersion, $obj.url, $obj.ms, $obj.proxy)
    # 多源候选一并记下：日后排查「某镜像缓存滞后」不必再手动 curl
    if ($obj.candidates -and @($obj.candidates).Count -gt 1) {
        Write-AppLog ('多源候选：' + (@($obj.candidates | ForEach-Object { '{0}={1}/s{2}' -f $_.url, $_.version, $_.serial }) -join '；'))
    }

    if (-not $newer -or $skipped) {
        $script:UpdateState = 'latest'
        $script:UpdateAutoCheckDone = $true
        Send-UpdateState @{ state = 'latest'; reason = $Ctx.Reason; version = $man.version; source = $obj.url; skipped = [bool]$skipped }
        Set-UpdateCheckedAt
        return
    }

    $asset = $null
    if ($man.assets) { $asset = @($man.assets | Where-Object { $_.kind -eq 'setup' } | Select-Object -First 1)[0] }
    if (-not $asset -and $man.assets) { $asset = @($man.assets)[0] }
    $urls = @()
    if ($asset -and $asset.urls) { $urls = @($asset.urls | Where-Object { Test-UpdateHost $_ }) }

    # 资产元信息必须自洽：文件名不带路径（防目录穿越）、sha256 是 64 位十六进制、大小为正、地址能用
    $assetOk = [bool]$asset
    if ($assetOk) {
        if ([string]$asset.name -ne (Split-Path -Leaf ([string]$asset.name))) { $assetOk = $false }
        if ([string]$asset.sha256 -notmatch '^[0-9a-fA-F]{64}$') { $assetOk = $false }
        if (-not ([long]$asset.size -gt 0)) { $assetOk = $false }
        if (-not $urls.Count) { $assetOk = $false }
    }
    if (-not $assetOk) {
        Write-AppLog '清单里的资产信息不合法（名称/大小/哈希/地址），已拒绝' 'WARN'
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; reason = $Ctx.Reason; detail = 'asset'; hint = 'update.hint.tampered' }
        Schedule-UpdateRetry $Ctx.Reason
        return
    }

    # M3：setup 全源失败后的 wrapper 回退资产。清单已验签，这里只做结构校验；
    # 老客户端不认 kind=wrapper，仍按 setup 走，互不影响。
    $primaryInfo = New-UpdateAssetInfo $asset 'setup'
    $fallbackInfo = $null
    if ($man.assets) {
        foreach ($cand in @($man.assets | Where-Object { $_.kind -eq 'wrapper' })) {
            $candInfo = New-UpdateAssetInfo $cand 'wrapper'
            if ($candInfo) { $fallbackInfo = $candInfo; break }
        }
    }
    $script:UpdateOffer = @{ Primary = $primaryInfo; Fallback = $fallbackInfo; Version = [string]$man.version }
    if ($fallbackInfo) {
        Write-AppLog ("jsDelivr 回退包已登记: $($fallbackInfo.Name)（内层 $($fallbackInfo.InnerName)）")
    }

    $script:UpdateState = 'available'
    $script:UpdateAutoCheckDone = $true
    Send-UpdateState @{
        state = 'available'; reason = $Ctx.Reason
        version = $man.version; date = $man.date; notes = $man.notes
        size = $asset.size; sha256 = $asset.sha256; name = $asset.name; urls = $urls
        source = $obj.url; fallback = $fallbackInfo
    }
    Set-UpdateCheckedAt
}

function Set-UpdateCheckedAt {
    try {
        if (-not $script:Cfg.updateCheck) { $script:Cfg.updateCheck = @{ auto = $true; lastCheckAt = ''; skippedVersion = '' } }
        $script:Cfg.updateCheck.lastCheckAt = (Get-Date -Format 'yyyy-MM-dd HH:mm')
        Save-Config
    } catch { }
}

# R4：.part 的续传身份（期望 sha256 + size）。返回 $true 表示已有 .part 可续（meta 匹配且未满）；
# 否则删掉不可信的 .part/meta，并写入本次的 meta。任何异常都不阻断下载。
function Initialize-UpdatePartResume {
    param([string]$Part, [string]$Meta, [string]$Sha256, [long]$Size)
    $resume = $false
    try {
        if (Test-Path -LiteralPath $Part) {
            $metaOk = $false
            if (Test-Path -LiteralPath $Meta) {
                try {
                    $mj = ([IO.File]::ReadAllText($Meta, [Text.Encoding]::UTF8)) | ConvertFrom-Json
                    if ($mj -and ([string]$mj.sha256).ToLowerInvariant() -eq ([string]$Sha256).ToLowerInvariant() -and [long]$mj.size -eq [long]$Size) { $metaOk = $true }
                } catch { $metaOk = $false }
            }
            $plen = 0
            try { $plen = (Get-Item -LiteralPath $Part).Length } catch { $plen = 0 }
            if ($metaOk -and -not ($Size -gt 0 -and $plen -ge $Size)) {
                $resume = $true
            } else {
                try { Remove-Item -LiteralPath $Part -Force -ErrorAction SilentlyContinue } catch { }
                try { Remove-Item -LiteralPath $Meta -Force -ErrorAction SilentlyContinue } catch { }
            }
        } elseif (Test-Path -LiteralPath $Meta) {
            try { Remove-Item -LiteralPath $Meta -Force -ErrorAction SilentlyContinue } catch { }
        }
        if ($Size -gt 0 -and $Sha256) {
            $metaJson = '{"sha256":"' + ([string]$Sha256).ToLowerInvariant() + '","size":' + [string][long]$Size + '}'
            [IO.File]::WriteAllText($Meta, $metaJson, (New-Object System.Text.UTF8Encoding($false)))
        }
    } catch { }
    return $resume
}

# ---------- 下载残留清理（B3 多资产）：清掉每个资产的 out/.part/.meta 与解包目录 ----------
# 成功时可保留选中资产的文件与解包目录（KeepOut / KeepUnpack）；其余一律清掉。
function Clear-UpdateDownloadResidues {
    param($Ctx, [string]$KeepOut = '', [string]$KeepUnpack = '')
    if (-not $Ctx) { return }
    foreach ($a in @($Ctx.Assets)) {
        if (-not $a) { continue }
        $out = [string]$a.Out
        if ($out -and $out -ne $KeepOut) { try { if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue } } catch { } }
        foreach ($p in @([string]$a.Part, [string]$a.Meta)) {
            if ($p) { try { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } } catch { } }
        }
        $ud = [string]$a.UnpackDir
        if ($ud -and $ud -ne $KeepUnpack) { try { Remove-UpdateUnpackDir $ud } catch { } }
    }
}

# ---------- 退出清理（R7）：有下载在跑 → 同取消清理；没有 → 清掉所有 .part* ----------
function Clear-UpdateTempOnExit {
    try {
        if ($script:UpdateCtx -and $script:UpdateCtx.Kind -eq 'download') {
            try { if ($script:UpdateCtx.Cts) { $script:UpdateCtx.Cts.Cancel() } } catch { }
            try { $script:UpdateCtx.PS.Stop() } catch { }
            try { $script:UpdateCtx.PS.Dispose() } catch { }
            Clear-UpdateDownloadResidues -Ctx $script:UpdateCtx
            $script:UpdateCtx = $null
        } else {
            $root = Get-UpdateUnpackRoot
            if (Test-Path -LiteralPath $root) {
                foreach ($f in @(Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue)) {
                    if ($f.Name -match '\.part(\.|$)') {
                        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch { }
                    }
                }
            }
        }
    } catch { }
}

# ---------- 下载残留清理（单流旧助手）：out / .part / .part.meta 一起清 ----------
function Remove-UpdateDownloadResidue {
    param([string]$Out, [string]$Part, [string]$Meta)
    foreach ($p in @($Out, $Part, $Meta)) {
        if ($p -and (Test-Path -LiteralPath $p)) { try { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

# ---------- 下载（异步，边下边算进度） ----------
# B3：一次下载可以带多个资产（setup 主资产 + wrapper 回退包），worker 把「资产 × URL × 路由」
# 放进同一候选池实测竞速，按预计总耗时选资产与源；不再固定先 setup 全源失败才换 wrapper。
function Start-UpdateDownload {
    param([object[]]$Assets)
    if ($script:UpdateCtx) { Write-AppLog '已有下载/检查任务在进行' 'WARN'; return }
    $dir = Join-Path $env:TEMP 'PerfCapture\updates'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $prep = New-Object System.Collections.ArrayList
    foreach ($a in @($Assets)) {
        if (-not $a) { continue }
        $kind = if ($a.Kind) { [string]$a.Kind } else { 'setup' }
        # 资产名只取文件名，杜绝用 ../ 之类写到目录外
        $nm = [string](Split-Path -Leaf ([string]$a.Name))
        $safe = ($nm -replace '[\\/:*?"<>|]', '_')
        if (-not $safe) { $safe = 'PerfCapture-update.exe' }
        $allowed = @()
        foreach ($u in @($a.Urls)) {
            if ($u -and (Test-UpdateHost $u) -and ($allowed -notcontains [string]$u)) { $allowed += [string]$u }
        }
        if (-not $allowed.Count) { continue }
        $out = Join-Path $dir $safe
        $part = $out + '.part'
        $meta = $part + '.meta'
        $sha = ([string]$a.Sha256).ToLowerInvariant()
        $sz = [long]$a.Size
        # .part 续传（R4）：每个资产各有一份 meta；缺失/不符/已满 → 删掉重下
        try { [void](Initialize-UpdatePartResume -Part $part -Meta $meta -Sha256 $sha -Size $sz) } catch { }
        if (Test-Path $out) { Remove-Item $out -Force -ErrorAction SilentlyContinue }
        # wrapper 的内层 exe 落到受控的 unpack-<版本> 目录，安装启动后再清掉。
        $unpackDir = ''
        if ($kind -eq 'wrapper') {
            $vm = [regex]::Match($safe, '^PerfCapture-Update-(\d+\.\d+\.\d+)\.zip$')
            $v = if ($vm.Success) { $vm.Groups[1].Value } else { 'unknown' }
            $unpackDir = Join-Path $dir ('unpack-' + $v)
            Remove-UpdateUnpackDir $unpackDir
        }
        [void]$prep.Add([pscustomobject]@{
                Kind = $kind; Name = $nm; Safe = $safe; Urls = $allowed
                Size = $sz; Sha256 = $sha
                InnerName = [string]$a.InnerName; InnerSize = [long]$a.InnerSize; InnerSha256 = ([string]$a.InnerSha256).ToLowerInvariant()
                Out = $out; Part = $part; Meta = $meta; UnpackDir = $unpackDir
            })
    }
    if (-not $prep.Count) {
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; detail = 'url'; hint = 'update.hint.offline' }
        return
    }
    $passAssets = @()
    foreach ($a in $prep) {
        $passAssets += @{ Kind = $a.Kind; Name = $a.Name; Urls = @($a.Urls); Size = $a.Size; Sha256 = $a.Sha256; InnerName = $a.InnerName; InnerSize = $a.InnerSize; InnerSha256 = $a.InnerSha256 }
    }

    $cts = New-Object System.Threading.CancellationTokenSource
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:UpdateDownloadScript)
    [void]$ps.AddParameter('Assets', $passAssets)
    [void]$ps.AddParameter('OutDir', $dir)
    [void]$ps.AddParameter('MaxBytes', $script:UpdateMaxAssetBytes)
    [void]$ps.AddParameter('AllowedHosts', $script:UpdateAllowedHosts)
    [void]$ps.AddParameter('Token', $cts.Token)
    # 探测 6 秒定序、取样 2 秒（B1）；单次读 12 秒无数据即换源（更新包 12 MB，12 秒没有任何字节就说明这条连接废了）；
    # 60 秒宿主看门狗覆盖 6s+2s 探测/取样 + 多次接力，不会在正常换源途中误杀。
    [void]$ps.AddParameter('ProbeMs', 6000)
    [void]$ps.AddParameter('StallSec', 12)
    [void]$ps.AddParameter('SampleBytes', 131072)
    [void]$ps.AddParameter('SampleMs', 2000)
    [void]$ps.AddParameter('MinBps', 65536)
    [void]$ps.AddParameter('SampleTopN', 3)
    [void]$ps.AddParameter('SwitchWindowSec', 6)
    [void]$ps.AddParameter('NetProxyHelper', $script:NetProxyHelper)
    $handle = $ps.BeginInvoke()
    $first = $prep[0]
    $script:UpdateState = 'downloading'
    $script:UpdateCtx = @{
        Kind = 'download'; PS = $ps; Handle = $handle; Assets = @($prep)
        Cts = $cts; LastBytes = 0; LastAt = (Get-Date); Samples = $null
    }
    Send-UpdateState @{ state = 'downloading'; progress = 0; name = $first.Safe; source = $first.Urls[0]; assetKind = $first.Kind }
    $allSrc = @()
    foreach ($a in $prep) { $allSrc += $a.Urls }
    Write-AppLog ("开始下载更新（$($prep.Count) 个资产、$($allSrc.Count) 个候选源）: " + ($allSrc -join ' | '))

    Stop-UpdateTimer
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250
    $timer.add_Tick({
        try { Invoke-UpdateTick } catch { Write-AppLog ('下载计时器异常: ' + $_.Exception.Message) 'WARN'; Stop-UpdateTimer }
    })
    $timer.Start()
    $script:UpdateTimer = $timer
}

function Complete-UpdateDownload {
    param($Ctx)
    $res = $null
    try { $res = @($Ctx.PS.EndInvoke($Ctx.Handle))[0] } catch { $res = [pscustomobject]@{ ok = $false; err = $_.Exception.Message; sha256 = ''; size = 0; assetKind = ''; log = @() } }
    try { $Ctx.PS.Dispose() } catch { }
    Stop-UpdateTimer
    $script:UpdateCtx = $null
    if ($Ctx.Cts) { try { $Ctx.Cts.Dispose() } catch { } }

    $err = ''
    if (-not $res) { $err = 'unknown' } elseif (-not $res.ok) { $err = [string]$res.err }

    if ($err) {
        if ($err -eq 'CANCELLED') {
            Clear-UpdateDownloadResidues -Ctx $Ctx
            Write-AppLog '用户取消了下载'
            $script:UpdateState = 'idle'
            Send-UpdateState @{ state = 'idle'; detail = 'cancelled' }
            return
        }
        Clear-UpdateDownloadResidues -Ctx $Ctx
        # 换源/换资产都在 worker 内部完成，这里只负责如实汇报每个候选的结果。
        $trail = ''
        if ($res -and $res.log) { $trail = '；' + (@($res.log) -join '；') }
        $srcList = @()
        if ($res -and $res.sources) { $srcList = @($res.sources) }
        Write-AppLog ('下载失败: ' + $err + '；proxy=' + [string]$res.proxy + $trail) 'WARN'
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; detail = $err; hint = 'update.hint.download'; sources = $trail.TrimStart('；'); sourceList = $srcList; proxyLabel = [string]$res.proxy }
        return
    }

    # B3：按 worker 回报的 assetKind 取对应资产元数据（setup / wrapper 同池竞速后由实测选出）
    $asset = $null
    foreach ($a in @($Ctx.Assets)) { if ([string]$a.Kind -eq [string]$res.assetKind) { $asset = $a; break } }
    if (-not $asset) { $asset = @($Ctx.Assets)[0] }
    $assetOut = [string]$asset.Out
    $script:UpdateState = 'verifying'
    Send-UpdateState @{ state = 'verifying'; name = (Split-Path $assetOut -Leaf) }

    # 本地完整性校验：worker 边下边算的 SHA-256 + 落盘大小，都要和已验签清单里该资产一致
    $actual = 0
    $okSize = $true
    try { $actual = (Get-Item -LiteralPath $assetOut).Length } catch { $okSize = $false }
    if ($asset.Size -gt 0) {
        $okSize = ($okSize -and $actual -eq $asset.Size -and [long]$res.size -eq $asset.Size)
        if (-not $okSize) { Write-AppLog ("资产大小不符: 期望 $($asset.Size)，落盘 $actual，流 $($res.size)") 'WARN' }
    }
    $okHash = $true
    if ($asset.Sha256) {
        $okHash = ([string]$res.sha256).ToLowerInvariant() -eq ([string]$asset.Sha256).ToLowerInvariant()
        if (-not $okHash) { Write-AppLog ("SHA-256 不符: 期望 $($asset.Sha256)，实际 $($res.sha256)") 'WARN' }
    }
    if (-not ($okSize -and $okHash)) {
        Clear-UpdateDownloadResidues -Ctx $Ctx
        $script:UpdateState = 'error'
        Send-UpdateState @{ state = 'error'; detail = 'integrity'; hint = 'update.hint.tampered' }
        return
    }

    $readyPath = $assetOut
    $readySha = $asset.Sha256
    $readyName = Split-Path $assetOut -Leaf
    if ($asset.Kind -eq 'wrapper') {
        $script:UpdateState = 'verifying'
        Send-UpdateState @{ state = 'verifying'; name = $asset.InnerName }
        try {
            $meta = @{
                Kind = 'wrapper'; InnerName = [string]$asset.InnerName
                InnerSize = [long]$asset.InnerSize; InnerSha256 = [string]$asset.InnerSha256
            }
            $readyPath = Expand-UpdateWrapper -ZipPath $assetOut -Dest ([string]$asset.UnpackDir) -Info $meta
            $readySha = [string]$asset.InnerSha256
            $readyName = [string]$asset.InnerName
        } catch {
            Clear-UpdateDownloadResidues -Ctx $Ctx
            Write-AppLog ("回退包解包失败: " + $_.Exception.Message) 'WARN'
            $script:UpdateState = 'error'
            Send-UpdateState @{ state = 'error'; detail = 'unpack'; hint = 'update.hint.tampered' }
            return
        }
    }

    # 成功（R6）：保留选中资产的文件与解包目录；其它资产的 .part/.meta/out 与解包目录全部清掉
    Clear-UpdateDownloadResidues -Ctx $Ctx -KeepOut $assetOut -KeepUnpack ([string]$asset.UnpackDir)
    $script:UpdateState = 'ready'
    Send-UpdateState @{ state = 'ready'; name = $readyName; path = $readyPath; sha256 = $readySha; assetKind = $asset.Kind }
    Write-AppLog ("更新包已下载并通过本地校验: $readyPath（源 " + [string]$res.url + "，proxy=" + [string]$res.proxy + "）")
}

# ---------- 计时器总入口 ----------
function Invoke-UpdateTick {
    $ctx = $script:UpdateCtx
    if (-not $ctx) { Stop-UpdateTimer; return }

    if ($ctx.Kind -eq 'check') {
        if (-not $ctx.Handle.IsCompleted) {
            if (((Get-Date) - $ctx.Started).TotalSeconds -gt 45) {
                try { $ctx.PS.Stop() } catch { }
                try { $ctx.PS.Dispose() } catch { }
                $script:UpdateCtx = $null
                Stop-UpdateTimer
                $script:UpdateState = 'error'
                Send-UpdateState @{ state = 'error'; detail = 'timeout'; hint = 'update.hint.offline' }
            }
            return
        }
        Complete-UpdateCheck -Ctx $ctx
        return
    }

    if ($ctx.Kind -eq 'download') {
        $len = [int64]0
        $size = [int64]0
        $name = ''
        # 进度读各资产的 .part（下载期间数据只写 .part，完成后 worker 才转正）；取已写字节最多的资产作为显示对象
        foreach ($a in @($ctx.Assets)) {
            $l = [int64]0
            try {
                if ($a.Part -and (Test-Path -LiteralPath $a.Part)) { $l = [int64](Get-Item -LiteralPath $a.Part).Length }
                elseif ($a.Out -and (Test-Path -LiteralPath $a.Out)) { $l = [int64](Get-Item -LiteralPath $a.Out).Length }
            } catch { }
            if ($l -gt $len) { $len = $l; $size = [long]$a.Size; $name = [string]$a.Safe }
        }
        if (-not $name -and @($ctx.Assets).Count) { $name = [string]@($ctx.Assets)[0].Safe; if ($size -le 0) { $size = [long]@($ctx.Assets)[0].Size } }
        if ($len -ne $ctx.LastBytes) { $ctx.LastBytes = $len; $ctx.LastAt = Get-Date }
        $pct = 0
        if ($size -gt 0) { $pct = [int][Math]::Min(99, [Math]::Floor(100.0 * $len / $size)) }
        # 速度/剩余时间：用最近若干次采样的增量算，单次抖动不会让数字乱跳。
        if (-not $ctx.Samples) { $ctx.Samples = New-Object System.Collections.Generic.Queue[object] }
        $ctx.Samples.Enqueue(@((Get-Date), $len))
        while ($ctx.Samples.Count -gt 9) { [void]$ctx.Samples.Dequeue() }
        $bps = 0
        $eta = -1
        if ($ctx.Samples.Count -gt 1) {
            $first = @($ctx.Samples.Peek())
            $dt = ((Get-Date) - $first[0]).TotalSeconds
            if ($dt -gt 0.8) {
                $delta = $len - [long]$first[1]
                if ($delta -gt 0) { $bps = [int64]($delta / $dt) }
            }
        }
        if ($bps -gt 0 -and $size -gt $len) { $eta = [int][Math]::Ceiling(($size - $len) / [double]$bps) }
        Send-UpdateState @{ state = 'downloading'; progress = $pct; received = $len; size = $size; bps = $bps; eta = $eta; name = $name }
        if ($ctx.Handle.IsCompleted) { Complete-UpdateDownload -Ctx $ctx; return }
        # 停滞看门狗：60 秒没有任何新增（探测 6s+取样 2s、单次读 20s 都在其内）就整体放弃。
        # 换源/换资产由 worker 内部接力完成，这里只在「连 worker 都卡住」时兜底。
        if (((Get-Date) - $ctx.LastAt).TotalSeconds -gt 60) {
            Write-AppLog '下载停滞超过 60 秒，放弃本次下载' 'WARN'
            try { $ctx.Cts.Cancel() } catch { }
            try { $ctx.PS.Stop() } catch { }
            try { $ctx.PS.Dispose() } catch { }
            Clear-UpdateDownloadResidues -Ctx $ctx
            $script:UpdateCtx = $null
            Stop-UpdateTimer
            $script:UpdateState = 'error'
            Send-UpdateState @{ state = 'error'; detail = 'stalled'; hint = 'update.hint.download' }
        }
        return
    }
}

# ---------- 启动后自动检查一次 ----------
function Start-UpdateAutoCheck {
    Clear-StaleUpdateTemp
    if ($script:Cfg.updateCheck -and $script:Cfg.updateCheck.auto -eq $false) { Write-AppLog '自动检查更新已在设置里关闭'; return }
    if ($script:UpdateAutoCheckDone) { return }
    Write-AppLog ("将在 {0} 秒后自动检查一次更新（本次会话只查一次）" -f [int]($script:UpdateAutoCheckDelayMs / 1000))
    $delay = New-Object System.Windows.Forms.Timer
    $delay.Interval = $script:UpdateAutoCheckDelayMs
    $delay.add_Tick({
        try { $delay.Stop(); $delay.Dispose() } catch { }
        if ($script:UpdateAutoCheckDone) { return }
        $script:UpdateAutoCheckDone = $true
        Start-UpdateCheck -Reason 'auto'
    })
    $delay.Start()
    $script:UpdateDelayTimer = $delay
}

# ---------- 检查失败：等 15 秒再来一次（启动自动检查最多 10 次；手动检查不重试） ----------
function Schedule-UpdateRetry([string]$Reason) {
    # 手动点的检查：失败就失败，不自动重试（用户就在屏幕前，让他自己决定）
    if ($Reason -eq 'manual') { return }
    if ($script:Cfg.updateCheck -and $script:Cfg.updateCheck.auto -eq $false) { return }
    if ($script:UpdateRetryCount -ge 10) {
        Write-AppLog '检查更新连续失败 10 次，本次会话不再重试'
        return
    }
    $script:UpdateRetryCount++
    if ($script:UpdateRetryTimer) { try { $script:UpdateRetryTimer.Stop(); $script:UpdateRetryTimer.Dispose() } catch { }; $script:UpdateRetryTimer = $null }
    $n = $script:UpdateRetryCount
    $rt = New-Object System.Windows.Forms.Timer
    $rt.Interval = 15000
    $rt.add_Tick({
        try { $rt.Stop(); $rt.Dispose() } catch { }
        $script:UpdateRetryTimer = $null
        Write-AppLog ("检查更新失败，15 秒后自动重试（第 {0} / 10 次）" -f $n)
        Start-UpdateCheck -Reason 'retry'
    })
    $rt.Start()
    $script:UpdateRetryTimer = $rt
    Write-AppLog ("检查更新失败（$Reason），15 秒后重试（第 $n 次）")
}

# ---------- 校验并定位下载好的安装包（只认更新目录内的文件 + 二次校验哈希） ----------
function Resolve-UpdateInstaller([string]$path, [string]$sha256) {
    $root = [IO.Path]::GetFullPath((Join-Path $env:TEMP 'PerfCapture\updates'))
    $full = ''
    try { $full = [IO.Path]::GetFullPath($path) } catch { }
    # 只允许运行我们自己下载到临时目录里的文件（UI 消息被伪造也执行不到别处）
    if (-not $full -or -not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $full)) {
        Write-AppLog ('拒绝运行不在更新目录内的文件: ' + $path) 'ERROR'
        Send-UpdateState @{ state = 'error'; detail = 'path'; hint = 'update.hint.tampered' }
        return $null
    }
    if ($sha256 -match '^[0-9a-fA-F]{64}$') {
        $h = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne $sha256.ToLowerInvariant()) {
            Write-AppLog '安装包哈希已变化，拒绝运行' 'ERROR'
            Send-UpdateState @{ state = 'error'; detail = 'integrity'; hint = 'update.hint.tampered' }
            return $null
        }
    } else {
        Write-AppLog '缺少可用哈希，拒绝运行安装包' 'ERROR'
        Send-UpdateState @{ state = 'error'; detail = 'integrity'; hint = 'update.hint.tampered' }
        return $null
    }
    return $full
}

# ---------- 当前安装目录（更新要直接覆盖这里，不再让用户选路径） ----------
function Get-UpdateInstallDir {
    try {
        $reg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\PerfCapture'
        if (Test-Path $reg) {
            $v = (Get-ItemProperty -Path $reg -Name 'InstallLocation' -ErrorAction SilentlyContinue).InstallLocation
            if ($v -and (Test-Path -LiteralPath $v)) { return [IO.Path]::GetFullPath([string]$v) }
        }
    } catch { }
    # 没有注册表信息（绿色版）就覆盖当前正在运行的这份
    if ($script:Root) { return [IO.Path]::GetFullPath($script:Root) }
    return ''
}

# wrapper 解包目录的延迟清理：安装包进程起来后再删，避免占用内层 exe。
function Get-UpdateUnpackDirForPath([string]$path) {
    $root = Get-UpdateUnpackRoot
    $full = ''
    try { $full = [IO.Path]::GetFullPath($path) } catch { return '' }
    if (-not $full.StartsWith($root + '\unpack-', [StringComparison]::OrdinalIgnoreCase)) { return '' }
    $rel = $full.Substring($root.Length + 1)
    $m = [regex]::Match($rel, '^(unpack-[^\\]+)\\')
    if (-not $m.Success) { return '' }
    return (Join-Path $root $m.Groups[1].Value)
}

function Schedule-UpdateUnpackCleanup([string]$Dir) {
    if (-not $Dir) { return }
    if (-not $script:UpdateCleanupTimers) { $script:UpdateCleanupTimers = New-Object System.Collections.ArrayList }
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 8000
    $t.add_Tick({
        try { $t.Stop(); $t.Dispose() } catch { }
        try { [void]$script:UpdateCleanupTimers.Remove($t) } catch { }
        Remove-UpdateUnpackDir $Dir
    })
    [void]$script:UpdateCleanupTimers.Add($t)
    $t.Start()
}

# ---------- 更新安装窗口起来后，退出当前进程 ----------
# 不退出的话安装程序写 lib\*.dll 会被占用（实测 IOException），用户眼前也会留个旧实例。
function Request-AppExitForUpdate {
    $script:UpdateExitRequested = $true
    if ($script:UpdateExitTimer) { try { $script:UpdateExitTimer.Stop(); $script:UpdateExitTimer.Dispose() } catch { }; $script:UpdateExitTimer = $null }
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 1500
    $t.add_Tick({
        try { $t.Stop(); $t.Dispose() } catch { }
        $script:UpdateExitTimer = $null
        try {
            if ($script:MainForm) { $script:MainForm.Close() }
            elseif ($form) { $form.Close() }
        } catch {
            Write-AppLog ('退出进程失败: ' + $_.Exception.Message) 'WARN'
        }
    })
    $t.Start()
    $script:UpdateExitTimer = $t
}

# ---------- 公开操作（供桥接调用） ----------
function Invoke-UpdateCommand {
    param($Msg)
    switch ($Msg.cmd) {
        'checkUpdate' { Start-UpdateCheck -Reason 'manual' }
        'downloadUpdate' {
            # 资产信息以验签后的清单为准，不直接信 UI 传来的参数（UI 只负责发起动作）。
            # B3：setup 与 wrapper 两个资产一起交给下载引擎同池实测竞速，不再固定先 setup 后 wrapper。
            $offer = $script:UpdateOffer
            if ($offer -and $offer.Primary) {
                $assets = @()
                $assets += $offer.Primary
                if ($offer.Fallback) { $assets += $offer.Fallback }
                Start-UpdateDownload -Assets $assets
            } else {
                $urls = @($Msg.urls | Where-Object { $_ })
                Start-UpdateDownload -Assets @(@{ Kind = 'setup'; Name = [string]$Msg.name; Urls = $urls; Size = [long]$Msg.size; Sha256 = [string]$Msg.sha256; InnerName = ''; InnerSize = 0; InnerSha256 = '' })
            }
        }
        'cancelUpdate' {
            if ($script:UpdateCtx) {
                try { if ($script:UpdateCtx.Cts) { $script:UpdateCtx.Cts.Cancel() } } catch { }
                try { $script:UpdateCtx.PS.Stop() } catch { }
                try { $script:UpdateCtx.PS.Dispose() } catch { }
                # 取消后不留半截文件（含各资产的 .part/.part.meta 与解包目录），免得下次续到用户以为已取消的包上
                try { Clear-UpdateDownloadResidues -Ctx $script:UpdateCtx } catch { }
                $script:UpdateCtx = $null
            }
            Stop-UpdateTimer
            $script:UpdateState = 'idle'
            Send-UpdateState @{ state = 'idle'; detail = 'cancelled'; current = $script:AppVersion }
        }
        'openUpdatePage' {
            try { Start-Process 'https://github.com/yousouyouka/PerfCapture/releases' } catch { }
        }
        'runUpdateInstaller' {
            $full = Resolve-UpdateInstaller ([string]$Msg.path) ([string]$Msg.sha256)
            if (-not $full) { return }
            try {
                Start-Process -FilePath $full
                Schedule-UpdateUnpackCleanup (Get-UpdateUnpackDirForPath $full)
            } catch { Write-AppLog ('启动安装包失败: ' + $_.Exception.Message) 'ERROR' }
        }
        'applyUpdate' {
            # 用户点了「立即更新」：静默覆盖安装到**当前安装目录**（不弹路径选择、不建快捷方式），
            # 安装完成后自动运行新版本，并把当前进程退出（否则 lib\*.dll 被占用）。
            $full = Resolve-UpdateInstaller ([string]$Msg.path) ([string]$Msg.sha256)
            if (-not $full) { return }
            $dir = Get-UpdateInstallDir
            try {
                $args = @('/S', ('/D="' + $dir + '"'), '/NODESKTOP', '/NOMENU', '/RUN')
                Write-AppLog ('启动安装程序（静默覆盖）: ' + $full + ' → ' + $dir)
                Start-Process -FilePath $full -ArgumentList $args
                Schedule-UpdateUnpackCleanup (Get-UpdateUnpackDirForPath $full)
                Request-AppExitForUpdate
            } catch {
                Write-AppLog ('启动安装包失败: ' + $_.Exception.Message) 'ERROR'
                Send-UpdateState @{ state = 'error'; detail = 'launch'; hint = 'update.hint.download' }
            }
        }
        'openUpdateFolder' {
            $path = [string]$Msg.path
            $root = [IO.Path]::GetFullPath((Join-Path $env:TEMP 'PerfCapture\updates'))
            $full = ''
            try { $full = [IO.Path]::GetFullPath($path) } catch { }
            if ($full -and $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $full)) {
                try { Start-Process 'explorer.exe' ('/select,"' + $full + '"') } catch { }
            } else {
                try { Start-Process 'explorer.exe' $root } catch { }
            }
        }
        'skipUpdateVersion' {
            $v = [string]$Msg.version
            if ($v) {
                if (-not $script:Cfg.updateCheck) { $script:Cfg.updateCheck = @{ auto = $true; lastCheckAt = ''; skippedVersion = '' } }
                $script:Cfg.updateCheck.skippedVersion = $v
                Save-Config
                Write-AppLog ("已跳过版本 $v")
                Send-UpdateState @{ state = 'latest'; version = $v; skipped = $true }
            }
        }
        'setUpdateAuto' {
            $on = [bool]$Msg.auto
            if (-not $script:Cfg.updateCheck) { $script:Cfg.updateCheck = @{ auto = $true; lastCheckAt = ''; skippedVersion = '' } }
            $script:Cfg.updateCheck.auto = $on
            Save-Config
            Send-UpdateState @{ state = $script:UpdateState; auto = $on; current = $script:AppVersion }
        }
    }
}
