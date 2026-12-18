# 打包更新说明提取探针（B5）：pack.ps1 的 Get-PackChangelogNotes 兼容有/无全角括号摘要两种标题。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-pack-notes.ps1

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 打包更新说明提取探针（B5）==' -ForegroundColor Cyan
$src = [IO.File]::ReadAllText((Join-Path $root 'build\pack.ps1'))
$m = [regex]::Match($src, '(?ms)^function Get-PackChangelogNotes \{.*?^\}')
Assert ($m.Success) '找到 Get-PackChangelogNotes 定义' 'pack.ps1 里找不到 Get-PackChangelogNotes'
if ($m.Success) { . ([scriptblock]::Create($m.Value)) }

# 1) 标题带全角括号摘要
$t1 = "## 1.0.0 — 2026-01-01（括号里的摘要）`n`n- **修复** 某事"
$r1 = ''
try { $r1 = Get-PackChangelogNotes -Text $t1 -Version '1.0.0' } catch { }
Assert ($r1 -eq '括号里的摘要') "带括号标题取括号内摘要（$r1）" "带括号标题结果不对：$r1"

# 2) 当前 CHANGELOG 风格：标题无括号，正文首行是引用
$t2 = "## 2.2.44 — 2026-12-18`n`n> 更新下载：可观测与自助。未发布。`n`n- **新增** 某功能`n`n## 2.2.43 — 2026-12-17`n`n- 旧版本"
$r2 = ''
try { $r2 = Get-PackChangelogNotes -Text $t2 -Version '2.2.44' } catch { }
Assert ($r2 -eq '更新下载：可观测与自助。未发布。') "无括号标题取首行正文并去掉引用符（$r2）" "无括号标题结果不对：$r2"

# 3) 无引用时取首条列表正文并去掉 Markdown 前缀
$t3 = "## 1.2.3 — 2026-02-02`n`n- **修复** 下载失败的问题`n"
$r3 = ''
try { $r3 = Get-PackChangelogNotes -Text $t3 -Version '1.2.3' } catch { }
Assert ($r3 -eq '修复 下载失败的问题') "列表首行去掉 Markdown 前缀（$r3）" "列表首行结果不对：$r3"

# 4) 超长截断
$longText = '本来很长' + ('甲' * 100)
$t4 = "## 1.2.4 — 2026-02-03`n`n> $longText`n"
$r4 = ''
try { $r4 = Get-PackChangelogNotes -Text $t4 -Version '1.2.4' } catch { }
Assert ($r4.Length -le 81 -and $r4.EndsWith('…')) "超长说明截断到约 80 字（len=$($r4.Length)）" "超长说明未截断：len=$($r4.Length)"

# 5) 版本不存在 / 标题后紧跟下一版本 → 空串
$t5 = "## 1.2.5 — 2026-02-04`n## 1.2.6 — 2026-02-05`n- 下个版本"
$r5 = ''
try { $r5 = Get-PackChangelogNotes -Text $t5 -Version '1.2.5' } catch { }
Assert ($r5 -eq '') "空正文版本返回空串（'$r5'）" "空正文版本结果不对：$r5"
$r6 = ''
try { $r6 = Get-PackChangelogNotes -Text $t1 -Version '9.9.9' } catch { }
Assert ($r6 -eq '') "不存在的版本返回空串（'$r6'）" "不存在的版本结果不对：$r6"

# 6) 当前 CHANGELOG 顶部版本能取到非占位摘要
$cl = [IO.File]::ReadAllText((Join-Path $root 'CHANGELOG.md'))
$ver = (Get-Content (Join-Path $root 'VERSION') -Raw -Encoding UTF8).Trim()
$r7 = ''
try { $r7 = Get-PackChangelogNotes -Text $cl -Version $ver } catch { }
Assert ($r7.Length -gt 0 -and -not $r7.StartsWith('发布 ')) "当前版本 $ver 能取到真实说明（$r7）" "当前版本 $ver 取不到说明：'$r7'"

Write-Host ''
if ($fail -eq 0) { Write-Host '== 更新说明提取探针全部通过 ==' -ForegroundColor Green; exit 0 }
Write-Host "== 失败 $fail 项 ==" -ForegroundColor Red
exit 1
