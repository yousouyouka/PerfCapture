# GUI 审计用：真 WebView2 逐页渲染并截图，同时回读布局度量。
# 用法：powershell -STA -NoProfile -ExecutionPolicy Bypass -File tests\probe-ui-audit-shots.ps1 [-FullPage]
param([switch]$FullPage, [string]$Theme = 'light', [string[]]$Pages = @('capture', 'reports', 'realtime', 'network', 'settings', 'updates', 'survey', 'extensions'), [switch]$CaptureHelp)

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.WinForms.dll')

$work = Join-Path $env:TEMP ('PerfCapture-AUDIT-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $work -Force)
$outDir = Join-Path $root '.workbuddy\audit-shots'
[void](New-Item -ItemType Directory -Path $outDir -Force)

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
function Shot([string]$Name) {
    $extra = if ($FullPage) { ',"captureBeyondViewport":true' } else { '' }
    $json = '{"format":"png","fromSurface":true' + $extra + '}'
    $cap = $wv.CoreWebView2.CallDevToolsProtocolMethodAsync('Page.captureScreenshot', $json)
    if (-not (Await-Task $cap 30000)) { throw ('capture timeout: ' + $Name) }
    $raw = [string]$cap.GetAwaiter().GetResult()
    $m = [regex]::Match($raw, '"data"\s*:\s*"([^"]+)"')
    if (-not $m.Success) { throw ('capture failed: ' + $Name) }
    $bytes = [Convert]::FromBase64String($m.Groups[1].Value)
    $suffix = if ($FullPage) { '-full' } else { '' }
    $path = Join-Path $outDir ($Name + $suffix + '.png')
    [IO.File]::WriteAllBytes($path, $bytes)
    return $path
}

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
    Pump 2200
    [void](Exec ("document.documentElement.setAttribute('data-theme','$Theme'); true"))
    Pump 300

    foreach ($pg in $Pages) {
        $js = "(function(){var b=document.querySelector('button.nav-item[data-page=""$pg""]');if(b)b.click();return true;})()"
        [void](Exec $js)
        Pump 550
        $m = Exec @"
(function(){
  var p = document.querySelector('.page[data-page="$pg"]');
  if (!p) return JSON.stringify({ err: 'no page' });
  var vis = function(e){ var s=getComputedStyle(e); var r=e.getBoundingClientRect(); return s.display!=='none'&&s.visibility!=='hidden'&&r.width>0&&r.height>0; };
  var all = p.querySelectorAll('button,input,select,a');
  var shown = Array.prototype.filter.call(all, vis);
  var txt = (p.innerText||'').replace(/\s+/g,'');
  return JSON.stringify({
    scrollH: p.scrollHeight, clientH: p.clientHeight,
    controls: all.length, visibleControls: shown.length,
    chars: txt.length,
    hOverflow: p.scrollWidth - p.clientWidth,
    hiddenLeaks: Array.prototype.filter.call(p.querySelectorAll('[hidden]'), function(e){ return getComputedStyle(e).display !== 'none'; }).map(function(e){ return e.tagName.toLowerCase() + '#' + (e.id||'') + '.' + (e.className||''); }),
    buttons: Array.prototype.map.call(shown, function(e){return (e.innerText||e.getAttribute('aria-label')||'').trim();}).filter(function(s){return s.length>0&&s.length<20;}).slice(0,60)
  });
})()
"@
        $path = Shot $pg
        Write-Output ("PAGE $pg | scrollH=$($m.scrollH) clientH=$($m.clientH) controls=$($m.controls)/$($m.visibleControls) chars=$($m.chars) hOverflow=$($m.hOverflow) | $path")
        Write-Output ("HIDDEN-LEAKS: " + ($m.hiddenLeaks -join ' | '))
        Write-Output ("BUTTONS: " + ($m.buttons -join ' | '))
    }
    if ($CaptureHelp) {
        [void](Exec "(function(){document.querySelector('button.nav-item[data-page=""capture""]').click();document.getElementById('btnCapHelp').click();return true;})()")
        Pump 500
        $path = Shot 'capture-help'
        Write-Output ("HELP POPUP | $path")
    }
} finally {
    $form.Dispose()
}
