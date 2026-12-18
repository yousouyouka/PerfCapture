# 更新公告精简回归探针（2.2.22）：默认只显示最近条目，但全部版本数据必须仍可展开查看。
# 用法：powershell -STA -NoProfile -ExecutionPolicy Bypass -File tests\probe-updates-ui.ps1

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.WinForms.dll')

$work = Join-Path $env:TEMP ('PerfCapture-UPD-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $work -Force)
$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point(-3000, -3000)
$form.Size = New-Object System.Drawing.Size(1180, 780)
$wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
$wv.Dock = [System.Windows.Forms.DockStyle]::Fill
$form.Controls.Add($wv)
$udf = Join-Path $work 'profile'
$env:WEBVIEW2_USER_DATA_FOLDER = $udf

function Await-Task($task, [int]$TimeoutMs) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $task.IsCompleted -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 25
    }
    return $task.IsCompleted
}
function Pump([int]$Ms) {
    for ($i = 0; $i -lt [Math]::Max(1, [int]($Ms / 25)); $i++) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 25
    }
}
function Exec([string]$Js) {
    $q = $wv.ExecuteScriptAsync($Js)
    if (-not (Await-Task $q 10000)) { throw 'script timeout' }
    $raw = [string]$q.GetAwaiter().GetResult()
    $tmp = $raw | ConvertFrom-Json
    if ($tmp -is [string]) { return ($tmp | ConvertFrom-Json) }
    return $tmp
}

Write-Host '== 更新公告精简回归 ==' -ForegroundColor Cyan
try {
    $form.Show()
    $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
    if (-not (Await-Task $envTask 30000)) { throw 'WebView2 环境初始化超时' }
    $coreEnv = $envTask.GetAwaiter().GetResult()
    $t = $wv.EnsureCoreWebView2Async($coreEnv)
    if (-not (Await-Task $t 30000)) { throw 'WebView2 init timeout' }
    [void]$t.GetAwaiter().GetResult()
    $idxPath = Join-Path $root 'ui\index.html'
    $null = $wv.CoreWebView2.Navigate(([Uri]$idxPath).AbsoluteUri)
    # 固定 Pump 时长不可靠：页面变重后 2.2 s 不够，脚本执行会撞上仍在导航的 E_ACCESSDENIED。
    # 改成轮询 readyState + 关键 DOM，最多 15 s。
    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 250
        try {
            $q = $wv.ExecuteScriptAsync("document.readyState === 'complete' && !!document.getElementById('updatesEntries')")
            if ($q.IsCompleted -and ([string]$q.GetAwaiter().GetResult()) -match 'true') { $ready = $true; break }
        } catch { }
    }
    if (-not $ready) { throw '页面就绪超时' }
    [void](Exec "(function(){document.querySelector('button.nav-item[data-page=""updates""]').click();return true;})()")
    Pump 500

    $s0 = Exec @'
(function(){
  var vis = function(e){ return getComputedStyle(e).display !== 'none'; };
  return JSON.stringify({
    total: window.PerfUpdates.length,
    rendered: document.querySelectorAll('#updatesEntries .update-entry').length,
    navHidden: document.getElementById('updatesNavZone').hidden,
    datesHidden: document.getElementById('updatesDatesBox').hidden,
    toggleVisible: vis(document.getElementById('updFilterToggle')),
    moreVisible: vis(document.getElementById('updatesMore')),
    moreText: document.getElementById('updatesMore').textContent,
    chars: (document.querySelector('.page[data-page="updates"]').innerText||'').replace(/\s+/g,'').length
  });
})()
'@
    Assert ($s0.total -gt 8) "数据表含 $($s0.total) 条更新（全部版本信息仍在）"
    Assert ($s0.rendered -eq 8) "首屏只渲染 8 条（实际 $($s0.rendered)）"
    Assert ($s0.navHidden -eq $true -and $s0.datesHidden -eq $true) '筛选与日期导航默认收起'
    Assert ($s0.toggleVisible -eq $true) '右上角「筛选与导航」按钮可见'
    Assert ($s0.moreVisible -eq $true -and $s0.moreText -match '全部') "「查看全部」入口可见（$($s0.moreText)）"
    Assert ($s0.chars -lt 3000) "首屏文字量降到 $($s0.chars) 字（原 27,324）"

    $null = Exec "document.getElementById('updatesMore').click(); true"
    Pump 400
    $s1 = Exec @'
(function(){
  return JSON.stringify({
    rendered: document.querySelectorAll('#updatesEntries .update-entry').length,
    moreText: document.getElementById('updatesMore').textContent,
    oldest: document.querySelector('#updatesEntries .update-entry:last-child').dataset.date
  });
})()
'@
    Assert ($s1.rendered -eq $s0.total) "点「查看全部」后渲染全部 $($s1.rendered) 条，无版本丢失"
    Assert ($s1.moreText -match '最近') '展开后按钮变为「只看最近更新」'

    $null = Exec "document.getElementById('updFilterToggle').click(); true"
    Pump 400
    $s2 = Exec @'
(function(){
  var vis = function(e){ return getComputedStyle(e).display !== 'none'; };
  var areas = document.getElementById('updatesAreas');
  var dates = document.getElementById('updatesDates');
  return JSON.stringify({
    navVisible: vis(document.getElementById('updatesNavZone')),
    datesVisible: vis(document.getElementById('updatesDatesBox')),
    areaBtns: Array.prototype.filter.call(areas.querySelectorAll('button'), vis).length,
    dateBtns: Array.prototype.filter.call(dates.querySelectorAll('.date-link'), vis).length,
    expanded: document.getElementById('updFilterToggle').getAttribute('aria-expanded'),
    toggleText: document.getElementById('updFilterToggle').textContent
  });
})()
'@
    Assert ($s2.navVisible -eq $true -and $s2.datesVisible -eq $true) '点按钮后筛选与日期导航展开'
    Assert ($s2.areaBtns -ge 5) "板块筛选按钮恢复可见（$($s2.areaBtns) 个）"
    Assert ($s2.dateBtns -ge 10) "所有日期导航恢复可见（$($s2.dateBtns) 个）"
    Assert ($s2.expanded -eq 'true' -and $s2.toggleText -match '收起') '按钮状态与文案同步切换'

    $null = Exec "document.getElementById('updFilterToggle').click(); document.getElementById('updatesMore').click(); true"
    Pump 300
    $s3 = Exec "(function(){return JSON.stringify({rendered:document.querySelectorAll('#updatesEntries .update-entry').length,navHidden:document.getElementById('updatesNavZone').hidden});})()"
    Assert ($s3.rendered -eq 8 -and $s3.navHidden -eq $true) '再次收起后回到精简视图（数据未丢）'
} catch {
    Bad ('探针异常: ' + $_.Exception.Message)
} finally {
    $form.Dispose()
}

Write-Host '== 更新公告精简回归结束 ==' -ForegroundColor Cyan
if ($fail -gt 0) { Write-Host ("失败 $fail 项") -ForegroundColor Red; exit 1 }
exit 0
