# Gitee 镜像静态探针（B6）：配置默认关闭、无令牌入库、打包与客户端按配置接线。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-gitee-mirror.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$c, [string]$ok, [string]$bad) { if ($c) { Ok $ok } else { Bad $bad } }

Write-Host '== Gitee 镜像静态探针（B6）==' -ForegroundColor Cyan
$cfgPath = Join-Path $root 'gitee.json'
Assert (Test-Path -LiteralPath $cfgPath) 'gitee.json 存在' '缺 gitee.json'
if (Test-Path -LiteralPath $cfgPath) {
    $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert ($cfg.enabled -eq $false) '默认关闭镜像' 'gitee.json 默认必须 enabled=false'
    Assert ([string]::IsNullOrWhiteSpace([string]$cfg.repoSlug)) 'repoSlug 默认为空' 'repoSlug 不应预填，避免写死个人仓库'
    Assert ([int]$cfg.keepReleases -ge 2) 'keepReleases 至少 2' 'keepReleases 无效'
}

$pack = Get-Content -LiteralPath (Join-Path $root 'build\pack.ps1') -Raw -Encoding UTF8
Assert ($pack -match 'gitee\.json') 'pack.ps1 读取 gitee.json' 'pack.ps1 未读取镜像配置'
Assert ($pack -match 'releases/download/v') 'pack.ps1 生成 Release 附件地址' 'pack.ps1 未生成 Gitee 附件地址'
Assert ($pack -match '\$giteeMirror') 'pack.ps1 有镜像开关变量' 'pack.ps1 缺镜像开关变量'

$upd = Get-Content -LiteralPath (Join-Path $root 'src\app\70-Updates.ps1') -Raw -Encoding UTF8
Assert ($upd -match "'gitee\.com'") '白名单已含 gitee.com' '白名单缺 gitee.com'
Assert ($upd -match 'gitee\.json') '客户端读取 gitee.json' '客户端未读取镜像配置'
Assert ($upd -match 'raw/main/updates/latest\.json') '客户端含 Gitee 清单源模板' '客户端未配置镜像清单源'

$push = Join-Path $root 'build\push-gitee.ps1'
Assert (Test-Path -LiteralPath $push) 'push-gitee.ps1 存在' '缺上传脚本'
if (Test-Path -LiteralPath $push) {
    $t = Get-Content -LiteralPath $push -Raw -Encoding UTF8
    Assert ($t -match 'GITEE_TOKEN') '令牌从环境变量读取' '未使用 GITEE_TOKEN'
    Assert ($t -notmatch 'access_token\s*=\s*[A-Za-z0-9]{20,}') '未硬编码令牌' '疑似硬编码令牌'
    Assert ($t -match 'attach_files') '使用 Gitee attach_files API' '未使用附件接口'
    Assert ($t -match '-Form') '使用 multipart 上传' '未使用 -Form 上传'
    Assert ($t -match '-Verify') '上传前验签' '上传前未验签'
    Assert ($t -match 'KeepReleases') '含旧版本清理' '缺旧版本清理'
    Assert ($t -match 'if \(-not \$Apply\)') '默认预览不改动' '默认应只预览'
}

$smoke = Get-Content -LiteralPath (Join-Path $root 'tests\smoke.ps1') -Raw -Encoding UTF8
Assert ($smoke -match 'probe-gitee-mirror') '冒烟已登记该探针' '冒烟未登记 Gitee 探针'
Assert ($smoke -match 'gitee\.json') '冒烟检查 gitee.json' '冒烟未检查配置文件'

Write-Host "== Gitee 镜像静态探针结束：$fail 项失败 =="
if ($fail -gt 0) { exit 1 }
