# 系统日志检查 P2 报告层探针：真 WebView2 走 renderReport 完整路径。
# 覆盖四种状态（不可读 / 无事件 / 有事件 / 老报告缺字段）、折叠展开、三语与尺寸。
# 用法：powershell -STA -NoProfile -ExecutionPolicy Bypass -File tests\probe-sys-events-report.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$c, [string]$ok, [string]$bad) { if ($c) { Ok $ok } else { Bad $bad } }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.WinForms.dll')

$work = Join-Path $env:TEMP ('PerfCap-SE-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25
    }
    return $task.IsCompleted
}
function Pump([int]$Ms) {
    for ($i = 0; $i -lt [Math]::Max(1, [int]($Ms / 25)); $i++) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
}
function Exec([string]$Js) {
    $q = $wv.ExecuteScriptAsync($Js)
    if (-not (Await-Task $q 10000)) { throw 'script timeout' }
    $raw = [string]$q.GetAwaiter().GetResult()
    $tmp = $raw | ConvertFrom-Json
    if ($tmp -is [string]) { return ($tmp | ConvertFrom-Json) }
    return $tmp
}

Write-Host '== 系统日志 P2 报告层自证 ==' -ForegroundColor Cyan
try {
    $form.Show()
    $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
    if (-not (Await-Task $envTask 30000)) { throw 'WebView2 环境初始化超时' }
    $coreEnv = $envTask.GetAwaiter().GetResult()
    $t = $wv.EnsureCoreWebView2Async($coreEnv)
    if (-not (Await-Task $t 30000)) { throw 'WebView2 init timeout' }
    [void]$t.GetAwaiter().GetResult()
    $idx = Join-Path $root 'ui\index.html'
    $null = $wv.CoreWebView2.Navigate(([Uri]$idx).AbsoluteUri)
    Pump 2200

    # ---- 1. 老报告缺字段：不显示空框、不抛异常 ----
    $old = Exec @'
(function(){
  try {
    renderReport({ process:'game.exe', avg_fps:60, frames:100, captured_seconds:10 });
    var el = document.getElementById('preview');
    return JSON.stringify({ ok:true, hasSys: el.innerHTML.indexOf('这台机器发生了什么') >= 0, len: el.innerHTML.length });
  } catch(e) { return JSON.stringify({ ok:false, err:String(e) }); }
})()
'@
    Assert ($old.ok -eq $true) "老报告渲染不抛异常（$($old.err)）"
    Assert ($old.hasSys -eq $false) '老报告缺 sysEvents 时不显示空节'

    # ---- 2. 读不到：N/A + 原因，不显示空列表 ----
    $na = Exec @'
(function(){
  renderReport({ process:'game.exe', avg_fps:60, frames:100, captured_seconds:10,
    sysEvents:{ ok:false, reason:'logUnavailable', scannedFrom:'', scannedTo:'', items:[], truncated:false, source:'winevent' } });
  var el = document.getElementById('preview');
  return JSON.stringify({ text: el.innerText, rows: el.querySelectorAll('.rp-sysev').length });
})()
'@
    Assert ($na.text -match '这台机器发生了什么') '不可读时仍显示小节标题'
    Assert ($na.text -match 'N/A' -and $na.text -match '读不到') '不可读时显示 N/A + 原因（不是空列表）'
    Assert ([int]$na.rows -eq 0) '不可读时没有事件行'

    # ---- 3. 查到没事件：明确「未记录到」 ----
    $none = Exec @'
(function(){
  renderReport({ process:'game.exe', avg_fps:60, frames:100, captured_seconds:10,
    sysEvents:{ ok:true, reason:'', scannedFrom:'2026-11-27 20:00:00', scannedTo:'2026-11-27 20:03:00', items:[], truncated:false, source:'winevent' } });
  return JSON.stringify({ text: document.getElementById('preview').innerText });
})()
'@
    Assert ($none.text -match '未记录到相关事件') '查到没事件时写「未记录到」，不是 N/A'

    # ---- 4. 有事件：折叠行、count、点击展开、尺寸 ----
    $data = Exec @'
(function(){
  renderReport({ process:'game.exe', avg_fps:60, frames:100, captured_seconds:10,
    sysEvents:{ ok:true, reason:'', scannedFrom:'2026-11-27 20:00:00', scannedTo:'2026-11-27 20:03:00', truncated:true, source:'winevent', items:[
      { at:'2026-11-27 20:01:00', source:'winevent:system', log:'System', provider:'Microsoft-Windows-WHEA-Logger', id:17,
        level:'error', category:'hardware', title:'硬件错误', i18nKey:'sysEvent.hardware.title', explain:'可能与供电有关', evidence:'', count:2, firstAt:'2026-11-27 20:01:00', lastAt:'2026-11-27 20:02:00' },
      { at:'2026-11-27 20:02:30', source:'winevent:system', log:'System', provider:'Disk', id:7,
        level:'warn', category:'disk', title:'磁盘错误', i18nKey:'sysEvent.diskError.title', explain:'可能影响加载速度', evidence:'', count:1, firstAt:'2026-11-27 20:02:30', lastAt:'2026-11-27 20:02:30' }
    ] } });
  var el = document.getElementById('preview');
  var rows = el.querySelectorAll('.rp-sysev');
  var first = rows[0];
  var r = first ? first.getBoundingClientRect() : { width:0, height:0 };
  return JSON.stringify({ rows: rows.length, text: el.innerText, countText: first ? first.innerText : '',
    w: r.width, h: r.height, open: first ? first.open : false,
    errColor: first ? getComputedStyle(first.querySelector('.k')).color : '' });
})()
'@
    Assert ([int]$data.rows -eq 2) "有事件时渲染 2 行（实际 $($data.rows)）"
    Assert ($data.text -match '硬件错误' -and $data.text -match '磁盘错误') '两类别标题都渲染'
    Assert ($data.countText -match '2 次') '聚合 count 显示为「2 次」'
    Assert ($data.open -eq $false) '事件行默认折叠（不刷屏）'
    Assert ([double]$data.w -gt 100 -and [double]$data.h -gt 10) "折叠行有实际尺寸（$([int]$data.w)x$([int]$data.h)）"
    Assert ($data.text -match '仅显示最近记录') 'truncated 时显示提示'

    $expand = Exec @'
(function(){
  var d = document.querySelector('.rp-sysev');
  d.querySelector('summary').click();
  var r = d.getBoundingClientRect();
  return JSON.stringify({ open:d.open, h:r.height, detail:d.querySelector('.d').innerText });
})()
'@
    Assert ($expand.open -eq $true) '点击 summary 后展开'
    Assert ($expand.detail -match '可能与供电有关') '展开后显示人话解释'
    Assert ([double]$expand.h -gt [double]$data.h) "展开后高度增加（$([int]$data.h) → $([int]$expand.h)）"

    # ---- 5. 三语切换 ----
    $en = Exec @'
(function(){
  setLanguage('en-US');
  var txt = document.getElementById('preview').innerText;
  setLanguage('zh-CN');
  return JSON.stringify({ txt: txt });
})()
'@
    Assert ($en.txt -match 'What happened on this PC' -and $en.txt -match 'Hardware error') '英文标题与类别名走 i18n'
    $ja = Exec @'
(function(){
  setLanguage('ja-JP');
  var txt = document.getElementById('preview').innerText;
  setLanguage('zh-CN');
  return JSON.stringify({ txt: txt });
})()
'@
    Assert ($ja.txt -match 'この PC で起きたこと' -and $ja.txt -match 'ハードウェアエラー') '日文标题与类别名走 i18n'

    # ---- 6. 导出 HTML 报告含新节 ----
    $html = Exec @'
(function(){
  try {
    renderReport({ process:'game.exe', avg_fps:60, frames:100, captured_seconds:10,
      sysEvents:{ ok:true, reason:'', items:[{ at:'2026-11-27 20:01:00', title:'硬件错误', i18nKey:'sysEvent.hardware.title', explain:'可能与供电有关', level:'error', count:1 }], truncated:false } });
    var h = buildExportHtml();
    return JSON.stringify({ ok:true, has:h.indexOf('这台机器发生了什么')>=0, detail:h.indexOf('可能与供电有关')>=0 });
  } catch(e) { return JSON.stringify({ ok:false, err:String(e) }); }
})()
'@
    Assert ($html.ok -eq $true -and $html.has -eq $true) "导出 HTML 含系统日志节（$($html.err)）"
    Assert ($html.detail -eq $true) '导出 HTML 含事件解释'
} catch {
    Bad ('探针异常: ' + $_.Exception.Message)
} finally {
    $form.Dispose()
}
Write-Host '== 系统日志 P2 报告层自证结束 ==' -ForegroundColor Cyan
if ($fail -gt 0) { Write-Host ("失败 $fail 项") -ForegroundColor Red; exit 1 }
exit 0
