# 网络历史存储层自检（2.2.15 · 批次 F1）
# 只驱动 net-store.ps1 的纯函数：读/写往返、折月、未知键保留、坏文件、写失败不破坏原文件。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-store.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Object System.Collections.Generic.List[string]
function Ok($m) { $out.Add('  PASS ' + $m); $script:np++ }
function Bad($m) { $out.Add('  FAIL ' + $m); $script:nf++ }

$script:np = 0; $script:nf = 0
$script:Logs = New-Object System.Collections.ArrayList
function Write-AppLog([string]$m, [string]$lvl = 'INFO') { [void]$script:Logs.Add($lvl + ' ' + $m) }

$work = Join-Path $env:TEMP ('PerfCap-net-store-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $work -Force | Out-Null

. (Join-Path $root 'src\app\net-store.ps1')
$script:NetDaysPath = Join-Path $work 'days.json'
Ok 'net-store.ps1 dot-source 成功'

# ---- 1. 存读往返：日明细 + 月汇总 + 元数据 + 未知字段 ----
$script:NetMeta[5] = @{ name = 'WLAN'; kind = 'wifi' }
$script:NetMeta[20] = @{ name = 'Ethernet'; kind = 'ethernet' }
$script:NetDays['2026-11-24'] = @{ 5 = @{ r = 1024.0; s = 128.0 }; 20 = @{ r = 4096.0; s = 256.0 } }
$script:NetDays['2026-11-25'] = @{ 5 = @{ r = 2048.0; s = 64.0 } }
$script:NetMonths['2026-09'] = @{ 5 = @{ r = 999.0; s = 111.0 } }
$script:NetDocExtra['__thirdparty'] = 'keep-me'
if (Save-NetDaysFile) { Ok '落盘成功' } else { Bad '落盘失败' }
if (Test-Path -LiteralPath $script:NetDaysPath) { Ok 'days.json 已生成' } else { Bad 'days.json 不存在' }

$script:NetDays = @{}; $script:NetMonths = @{}; $script:NetMeta = @{}; $script:NetDocExtra = [ordered]@{}
if (Import-NetDaysFile) { Ok '读盘成功' } else { Bad '读盘失败' }
if ($script:NetDays['2026-11-24'][5].r -eq 1024 -and $script:NetDays['2026-11-25'][5].r -eq 2048) { Ok '日明细往返一致' } else { Bad '日明细往返不一致' }
if ($script:NetMonths['2026-09'][5].r -eq 999) { Ok '月汇总往返一致' } else { Bad '月汇总往返不一致' }
if ($script:NetMeta[20].kind -eq 'ethernet' -and $script:NetMeta[5].name -eq 'WLAN') { Ok '接口元数据往返一致' } else { Bad '接口元数据往返不一致' }
if ($script:NetDocExtra['__thirdparty'] -eq 'keep-me') { Ok '未知顶层字段原样保留' } else { Bad '未知顶层字段被丢弃' }

# ---- 2. 折月：过期日明细先进月汇总再删除，且可重复调用 ----
$script:NetDays = @{}
$old = (Get-Date).AddDays(-200).ToString('yyyy-MM-dd')
$oldMonth = $old.Substring(0, 7)
$fresh = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
$script:NetDays[$old] = @{ 5 = @{ r = 300.0; s = 30.0 } }
$script:NetDays[$fresh] = @{ 5 = @{ r = 7.0; s = 1.0 } }
$folded = Compress-NetExpiredDays -Days 90
if ($folded -eq 1 -and -not $script:NetDays.ContainsKey($old)) { Ok '过期日明细已删除' } else { Bad ('折月异常: folded=' + $folded) }
if ($script:NetMonths[$oldMonth][5].r -eq 300 -and $script:NetMonths[$oldMonth][5].s -eq 30) { Ok '折进月汇总的数值正确' } else { Bad '折进月汇总的数值不对' }
if ($script:NetDays.ContainsKey($fresh)) { Ok '保留期内日明细不受影响' } else { Bad '折月误删了保留期内的日明细' }
if ((Compress-NetExpiredDays -Days 90) -eq 0) { Ok '重复折月安全（第二次折 0 天）' } else { Bad '重复折月又折了一次' }

# ---- 3. 坏文件：按空历史处理且原文件改名留档，绝不让下一次落盘清掉历史（2.2.17 · P1 抗损） ----
[IO.File]::WriteAllText($script:NetDaysPath, '{ this is not json', (New-Object Text.UTF8Encoding($false)))
$okBad = Import-NetDaysFile
if ($okBad -eq $false -and $script:NetDays.Count -eq 0 -and $script:NetMonths.Count -eq 0) { Ok '坏文件按空历史处理（返回 false，不抛异常）' } else { Bad '坏文件处理不正确' }
$badArchived = @(Get-ChildItem -LiteralPath $work -Filter 'days.json.bad-*.json' -ErrorAction SilentlyContinue)
if (-not (Test-Path -LiteralPath $script:NetDaysPath) -and $badArchived.Count -eq 1) { Ok '坏文件已改名留档（原位置清空，留档可查）' } else { Bad ('坏文件留档不对: 留档数=' + $badArchived.Count + ' 原文件存在=' + (Test-Path -LiteralPath $script:NetDaysPath)) }
if ($badArchived.Count -eq 1 -and ([IO.File]::ReadAllText($badArchived[0].FullName)).StartsWith('{ this is not json')) { Ok '留档内容是坏文件原文（可人工排查）' } else { Bad '留档内容不是原文' }
# 坏文件后的首次落盘得到的是全新历史，不会把空表覆盖到留档上
$script:NetDays['2026-11-26'] = @{ 5 = @{ r = 1.0; s = 1.0 } }
if ((Save-NetDaysFile) -and (Test-Path -LiteralPath $script:NetDaysPath)) { Ok '坏文件后的落盘正常重建 days.json' } else { Bad '坏文件后落盘失败' }

# ---- 4. 写失败不破坏原文件 ----
[IO.File]::WriteAllText($script:NetDaysPath, '{"__meta":{},"2026-11-25":{"5":{"r":1,"s":2}}}', (New-Object Text.UTF8Encoding($false)))
$before = [IO.File]::ReadAllText($script:NetDaysPath)
$tmpAsDir = $script:NetDaysPath + '.tmp'
New-Item -ItemType Directory -Path $tmpAsDir -Force | Out-Null
$script:NetDays = @{ '2026-11-26' = @{ 5 = @{ r = 9.0; s = 9.0 } } }
$okSave = Save-NetDaysFile
$after = [IO.File]::ReadAllText($script:NetDaysPath)
if ($okSave -eq $false) { Ok '写失败返回 false（不抛到调用方）' } else { Bad '写失败却返回 true' }
if ($after -eq $before) { Ok '写失败时原文件未被破坏' } else { Bad '写失败却改动了原文件' }
Remove-Item -LiteralPath $tmpAsDir -Recurse -Force -ErrorAction SilentlyContinue

# ---- 5. Convert-NetDayNode：坏键/坏值跳过 ----
$n = Convert-NetDayNode ([pscustomobject]@{ '5' = [pscustomobject]@{ r = 10; s = 2 }; 'abc' = [pscustomobject]@{ r = 1; s = 1 } })
if ($n.Count -eq 1 -and $n[5].r -eq 10) { Ok '坏接口键被跳过（只留 5）' } else { Bad ('坏键处理不对: ' + $n.Count) }

try { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
$out.Add('')
if ($script:nf -eq 0) { $out.Add("== 全部通过（$script:np 项）==") } else { $out.Add("== 失败 $script:nf 项 / 通过 $script:np 项 ==") }
[IO.File]::WriteAllLines((Join-Path $root 'tests\probe-net-store.log'), $out, (New-Object Text.UTF8Encoding($true)))
Write-Host ('完成：tests\probe-net-store.log（失败 ' + $script:nf + '）')
if ($script:nf -gt 0) { exit 1 } else { exit 0 }
