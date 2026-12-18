# Gitee Release 镜像上传脚本（B6）
# 前置：PowerShell 7；仓库已按 gitee.json 配置；令牌从环境变量 GITEE_TOKEN 读取。
# 用法：
#   预览：$env:GITEE_TOKEN='...'; pwsh -NoProfile -File build\push-gitee.ps1
#   执行：pwsh -NoProfile -File build\push-gitee.ps1 -Apply
# 安全：不写 tag、不推 GitHub、不改本地清单；只上传已签名字节并做 sha256 校验。
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$RepoSlug = '',
    [string]$Token = '',
    [string]$TargetCommitish = 'main',
    [int]$KeepReleases = 0,
    [switch]$Apply,
    [switch]$NoVerifyRemote
)

if ($PSVersionTable.PSVersion.Major -lt 7) { throw '需要 PowerShell 7（Invoke-RestMethod -Form）' }
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (-not $Version) { $Version = (Get-Content (Join-Path $root 'VERSION') -Raw -Encoding UTF8).Trim() }
if (-not $Token) { $Token = [Environment]::GetEnvironmentVariable('GITEE_TOKEN') }
if (-not $Token) { throw '缺少 GITEE_TOKEN 环境变量或 -Token 参数' }

$gcfg = Get-Content (Join-Path $root 'gitee.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $RepoSlug) { $RepoSlug = [string]$gcfg.repoSlug }
if ($RepoSlug -notmatch '^[^/\s]+/[^/\s]+$') { throw 'gitee.json 的 repoSlug 无效（应为 owner/repo）' }
if ($KeepReleases -le 0) { $KeepReleases = [int]$gcfg.keepReleases; if ($KeepReleases -lt 2) { $KeepReleases = 3 } }

$base = "https://gitee.com/api/v5/repos/$RepoSlug"
function Api([string]$Path, [string]$Method = 'Get', $Body = $null) {
    $sep = if ($Path -match '\?') { '&' } else { '?' }
    $uri = "$base/$Path$sep" + "access_token=$Token"
    $p = @{ Uri = $uri; Method = $Method; TimeoutSec = 60 }
    if ($null -ne $Body) {
        $p.Body = ($Body | ConvertTo-Json -Depth 6 -Compress)
        $p.ContentType = 'application/json'
    }
    try { return (Invoke-RestMethod @p) }
    catch { throw ("Gitee API 失败: $Method $Path -> " + $_.Exception.Message) }
}

# ---------- 1. 本地清单与资产自证 ----------
$manifest = Join-Path $root 'updates\latest.json'
$man = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
if ($man.version -ne $Version) { throw "latest.json 版本 $($man.version) 与 VERSION($Version) 不一致" }
$verify = & (Join-Path $root 'build\sign-manifest.ps1') -Path $manifest -Verify 2>&1
if ($LASTEXITCODE -ne 0) { throw ('清单验签失败: ' + ($verify -join ' ')) }

$assets = @()
foreach ($a in @($man.assets)) {
    $p = Join-Path $root ("dist\" + [string]$a.name)
    if (-not (Test-Path -LiteralPath $p)) { throw "缺少 dist 资产: $($a.name)" }
    $sha = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne ([string]$a.sha256).ToLowerInvariant()) { throw "资产 sha256 不符: $($a.name)" }
    if ((Get-Item -LiteralPath $p).Length -ne [long]$a.size) { throw "资产大小不符: $($a.name)" }
    $assets += [pscustomobject]@{ Path = $p; Name = [string]$a.name; Sha = $sha }
}
foreach ($n in @('latest.json', 'latest.json.sig', "manifest-$Version.json", "manifest-$Version.json.sig")) {
    $p = Join-Path $root ("updates\" + $n)
    if (-not (Test-Path -LiteralPath $p)) { throw "缺少清单文件: $n" }
    $assets += [pscustomobject]@{ Path = $p; Name = $n; Sha = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
}

Write-Host "== Gitee Release 镜像 $Version -> $RepoSlug =="
Write-Host ("  本地资产: " + $assets.Count + " 项；清单验签通过")
if (-not $Apply) { Write-Host '  预览模式：不会创建/上传/删除任何内容。确认后加 -Apply。' -ForegroundColor Yellow }

# ---------- 2. 找/建 Release ----------
$rels = @(Api ('releases?per_page=100&page=1'))
$tag = "v$Version"
$rel = @($rels | Where-Object { $_.tag_name -eq $tag })[0]
if (-not $rel) {
    if (-not $Apply) { Write-Host "  · 将创建 Release $tag"; $rel = $null }
    else {
        $rel = Api 'releases' -Method Post -Body @{
            tag_name = $tag; name = $tag; body = "PerfCapture $Version";
            target_commitish = $TargetCommitish; prerelease = $false
        }
        Write-Host "  ✅ 已创建 Release $tag"
    }
}

# ---------- 3. 上传附件 ----------
$existing = @()
if ($rel) { $existing = @(Api ("releases/$($rel.id)/attach_files?per_page=100&page=1")) }
foreach ($a in $assets) {
    $hit = @($existing | Where-Object { $_.name -eq $a.Name -and [long]$_.size -eq (Get-Item -LiteralPath $a.Path).Length })[0]
    if ($hit) {
        Write-Host "  · 已存在，跳过: $($a.Name)"
        continue
    }
    if (-not $Apply) { Write-Host "  · 将上传: $($a.Name)"; continue }
    $form = @{ access_token = $Token; file = (Get-Item -LiteralPath $a.Path) }
    try {
        [void](Invoke-RestMethod -Uri "$base/releases/$($rel.id)/attach_files" -Method Post -Form $form -TimeoutSec 300)
        Write-Host "  ✅ 已上传: $($a.Name)"
    } catch { throw ("上传失败 $($a.Name): " + $_.Exception.Message) }
}

# ---------- 4. 远端字节校验 ----------
if ($Apply -and -not $NoVerifyRemote) {
    $existing = @(Api ("releases/$($rel.id)/attach_files?per_page=100&page=1"))
    $tmp = Join-Path $env:TEMP ('gitee-verify-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        foreach ($a in $assets) {
            $att = @($existing | Where-Object { $_.name -eq $a.Name })[0]
            if (-not $att) { throw "远端缺少附件: $($a.Name)" }
            $out = Join-Path $tmp $a.Name
            Invoke-WebRequest -Uri "$base/releases/$($rel.id)/attach_files/$($att.id)/download`?access_token=$Token" -OutFile $out -TimeoutSec 300
            $rh = (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($rh -ne $a.Sha) { throw "远端 sha256 不符: $($a.Name)" }
        }
        Write-Host '  ✅ 远端附件 sha256 全部一致'
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- 5. 旧 Release 清理（仅 -Apply）----------
$numbered = @()
foreach ($r in $rels) {
    if ($r.tag_name -match '^v(\d+)\.(\d+)\.(\d+)$') {
        $numbered += [pscustomobject]@{ Release = $r; Key = ([int]$Matches[1] * 1000000 + [int]$Matches[2] * 1000 + [int]$Matches[3]) }
    }
}
$ordered = @($numbered | Sort-Object Key -Descending)
$drop = @($ordered | Select-Object -Skip $KeepReleases)
foreach ($d in $drop) {
    if ($d.Release.tag_name -eq $tag) { continue }
    if (-not $Apply) { Write-Host "  · 将清理旧 Release: $($d.Release.tag_name)"; continue }
    [void](Api "releases/$($d.Release.id)" -Method Delete)
    Write-Host "  ✅ 已清理旧 Release: $($d.Release.tag_name)"
}

Write-Host "`nGitee 地址："
Write-Host "  https://gitee.com/$RepoSlug/releases/download/$tag/$($assets[0].Name)"
Write-Host "  https://gitee.com/$RepoSlug/raw/$TargetCommitish/updates/latest.json"
Write-Host '完成。'
