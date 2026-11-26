# 网络历史存储层（2.2.15 · 批次 F1）
#
# 为什么单独成文件：宿主（36-NetMetrics）与后台采集代理（src\agent\net-agent.ps1）
# 必须共用**同一套**读盘 / 折月 / 原子落盘逻辑，否则两边各写一份必然漂移。
#
# 约定（重要）：
#   - 变量声明只在本文件出现一次（NetTrafficDir / NetDaysPath / NetDays / NetMonths / NetMeta / NetKeepDays）。
#     dot-source 顺序是 net-store → 36-NetMetrics → 37-NetAgent；任何地方再写一次 `= @{}` 都会把刚载入的数据清空。
#   - 本文件不依赖宿主 UI/WinForms，可被无窗口代理直接 dot-source。
#   - 未知顶层字段（第三方或未来版本写入）原样保留在 NetDocExtra 里，保存时写回，不做静默丢弃。
#   - 落盘一律「临时文件 + Move-Item -Force」，失败重试 5×200ms；写失败返回 $false，绝不抛到计时器/任务层。

$script:NetTrafficDir = $null
$script:NetDaysPath = $null
$script:NetDays = @{}            # 'yyyy-MM-dd' -> ifIndex -> @{ r; s }（日明细）
$script:NetMonths = @{}          # 'yyyy-MM' -> ifIndex -> @{ r; s }（过期日明细折成的月汇总）
$script:NetMeta = @{}            # ifIndex -> @{ name; kind }
$script:NetKeepDays = 400        # 日明细保留天数（配置 netKeepDays 的缓存值）
$script:NetDocExtra = [ordered]@{}   # 未知顶层字段，原样保留

# 租约/心跳阈值（2.2.17 · P2 提为常量）：宿主与代理共用同一套判定，防止两边语义漂移。
$script:NetClaimFreshSec = 120   # 租约心跳超过该秒数视为过期
$script:NetAgentStaleSec = 180   # 代理心跳超过该秒数视为失联（宿主接管）
$script:NetLeaseRetrySec = 60    # 代理等待宿主交棒的重试间隔

# 接口分类（宿主 36-NetMetrics 的 Get-NetKind 与代理共用这一份实体，2.2.17 · P2 合并）
function Get-NetAdapterKindShared($m) {
    if ($null -eq $m) { return 'other' }
    try { if ($m.Virtual) { return 'virtual' } } catch { }
    $mt = ''; $d = ''
    try { $mt = [string]$m.MediaType } catch { }
    try { $d = [string]$m.InterfaceDescription } catch { }
    if ($mt -match '802\.11' -or $d -match 'wi-?fi|wireless|802\.11') { return 'wifi' }
    if ($d -match 'bluetooth') { return 'bluetooth' }
    if ($mt -match '802\.3' -or $d -match 'ethernet|realtek|gigabit|2\.5g|10g') { return 'ethernet' }
    return 'other'
}

function Convert-NetDayNode($node) {
    $h = @{}
    if ($null -eq $node) { return $h }
    foreach ($p in $node.PSObject.Properties) {
        try { $idx = [int]$p.Name } catch { continue }
        $r = 0.0; $s = 0.0
        try { $r = [double]$p.Value.r } catch { }
        try { $s = [double]$p.Value.s } catch { }
        $h[$idx] = @{ r = $r; s = $s }
    }
    return $h
}

# 过期日明细先折进月汇总再删除：保留期只约束「日明细」粒度，月汇总体量恒定，长期保留供趋势图。
# 折叠是纯加法、折完即删，重复调用安全；返回本次折叠的天数。
function Compress-NetExpiredDays {
    param([int]$Days = 0)
    $keep = if ($Days -ge 30 -and $Days -le 3650) { $Days } else { $script:NetKeepDays }
    if (-not ($keep -ge 30 -and $keep -le 3650)) { $keep = 400 }
    $cutoff = (Get-Date).AddDays(-$keep).ToString('yyyy-MM-dd')
    $folded = 0
    foreach ($k in @($script:NetDays.Keys)) {
        if ($k -ge $cutoff -or $k.Length -lt 7) { continue }
        $monthKey = $k.Substring(0, 7)
        if (-not $script:NetMonths.ContainsKey($monthKey)) { $script:NetMonths[$monthKey] = @{} }
        $mNode = $script:NetMonths[$monthKey]
        foreach ($idx in $script:NetDays[$k].Keys) {
            if (-not $mNode.ContainsKey($idx)) { $mNode[$idx] = @{ r = 0.0; s = 0.0 } }
            $mNode[$idx].r += [double]$script:NetDays[$k][$idx].r
            $mNode[$idx].s += [double]$script:NetDays[$k][$idx].s
        }
        [void]$script:NetDays.Remove($k)
        $folded++
    }
    return $folded
}

# 读盘（2.2.17 · P1 抗损）：先解析到临时表，全部成功才交换进正式表；
# 解析失败把坏文件改名留档（days.bad-<时间戳>.json）并按空历史返回 $false——
# 绝不直接清空三张表，否则下一次落盘会用空数据覆盖掉整个历史。
function Import-NetDaysFile {
    param([string]$Path = '')
    $p = if ($Path) { $Path } else { $script:NetDaysPath }
    $tmpDays = @{}
    $tmpMonths = @{}
    $tmpMeta = @{}
    $tmpExtra = [ordered]@{}
    if (-not $p -or -not (Test-Path -LiteralPath $p)) {
        $script:NetDays = @{}; $script:NetMonths = @{}; $script:NetMeta = @{}
        $script:NetDocExtra = [ordered]@{}
        return $false
    }
    $parsed = $false
    try {
        $doc = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $doc.PSObject.Properties) {
            if ($prop.Name -eq '__meta') {
                foreach ($mp in $prop.Value.PSObject.Properties) {
                    try {
                        $tmpMeta[[int]$mp.Name] = @{
                            name = [string]$mp.Value.name
                            kind = [string]$mp.Value.kind
                        }
                    } catch { }
                }
                continue
            }
            if ($prop.Name -eq '__months') {
                foreach ($mp in $prop.Value.PSObject.Properties) {
                    if ($mp.Name -match '^\d{4}-\d{2}$') { $tmpMonths[$mp.Name] = Convert-NetDayNode $mp.Value }
                }
                continue
            }
            if ($prop.Name -match '^\d{4}-\d{2}-\d{2}$') {
                $tmpDays[$prop.Name] = Convert-NetDayNode $prop.Value
                continue
            }
            $tmpExtra[$prop.Name] = $prop.Value
        }
        $parsed = $true
    } catch {
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('网络历史读取失败: ' + $_.Exception.Message) 'WARN'
        }
    }
    if (-not $parsed) {
        # 坏文件留档（同名 .bad 已存在时按时间戳区分），原位置清空交给下次落盘重建
        try {
            $bad = $p + '.bad-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json'
            Move-Item -LiteralPath $p -Destination $bad -Force
            if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
                Write-AppLog ('坏文件已留档: ' + $bad) 'WARN'
            }
        } catch { }
        $script:NetDays = @{}; $script:NetMonths = @{}; $script:NetMeta = @{}
        $script:NetDocExtra = [ordered]@{}
        return $false
    }
    $script:NetDays = $tmpDays
    $script:NetMonths = $tmpMonths
    $script:NetMeta = $tmpMeta
    $script:NetDocExtra = $tmpExtra
    return $true
}

# 原子落盘：写临时文件再替换；失败重试 5×200ms，仍失败返回 $false（原文件保持不动）。
function Save-NetDaysFile {
    param([string]$Path = '')
    $p = if ($Path) { $Path } else { $script:NetDaysPath }
    if (-not $p) { return $false }
    try {
        $doc = [ordered]@{}
        $metaOut = [ordered]@{}
        foreach ($idx in $script:NetMeta.Keys) {
            $metaOut[[string]$idx] = @{ name = $script:NetMeta[$idx].name; kind = $script:NetMeta[$idx].kind }
        }
        $doc['__meta'] = $metaOut
        $monthsOut = [ordered]@{}
        foreach ($mk in ($script:NetMonths.Keys | Sort-Object)) {
            $mNode = [ordered]@{}
            foreach ($idx in $script:NetMonths[$mk].Keys) {
                $mNode[[string]$idx] = @{
                    r = [math]::Round([double]$script:NetMonths[$mk][$idx].r, 0)
                    s = [math]::Round([double]$script:NetMonths[$mk][$idx].s, 0)
                }
            }
            $monthsOut[$mk] = $mNode
        }
        $doc['__months'] = $monthsOut
        # 未知字段原样写回（不覆盖同名的已知键）
        foreach ($k in $script:NetDocExtra.Keys) {
            if (-not $doc.Contains($k)) { $doc[$k] = $script:NetDocExtra[$k] }
        }
        foreach ($k in ($script:NetDays.Keys | Sort-Object)) {
            $node = [ordered]@{}
            foreach ($idx in $script:NetDays[$k].Keys) {
                $node[[string]$idx] = @{
                    r = [math]::Round([double]$script:NetDays[$k][$idx].r, 0)
                    s = [math]::Round([double]$script:NetDays[$k][$idx].s, 0)
                }
            }
            $doc[$k] = $node
        }
        $json = $doc | ConvertTo-Json -Depth 6 -Compress
        $tmp = $p + '.tmp'
        $lastErr = $null
        for ($i = 0; $i -lt 5; $i++) {
            try {
                [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
                Move-Item -LiteralPath $tmp -Destination $p -Force
                return $true
            } catch {
                $lastErr = $_
                Start-Sleep -Milliseconds 200
            }
        }
        if ($lastErr) { throw $lastErr }
    } catch {
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('网络历史落盘失败: ' + $_.Exception.Message) 'WARN'
        }
        return $false
    }
}
