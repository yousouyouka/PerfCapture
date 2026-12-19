# 系统日志 P3 界面层探针（2.3.0）：真 WebView2 加载 ui\index.html，验证页面/默认关闭/四态渲染/筛选/展开/三语/两主题/尺寸。
# 用法：powershell -STA -NoProfile -ExecutionPolicy Bypass -File tests\probe-syslogs-webview2.ps1
$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  OK   $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  FAIL $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$c, [string]$ok, [string]$bad) { if ($c) { Ok $ok } else { Bad $bad } }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.WinForms.dll')

$work = Join-Path $env:TEMP ('PerfCap-SL-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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

Write-Host '== 系统日志 P3 界面层探针（WebView2）==' -ForegroundColor Cyan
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

    # ---- 0. 新页面不破坏既有更新公告页 ----
    $r0 = Exec @'
(function(){
  var b = document.querySelector('button.nav-item[data-page="updates"]');
  var ent = document.getElementById('updatesEntries');
  return JSON.stringify({ nav: !!b, entries: !!ent, updateData: !!(window.PerfUpdates && window.PerfUpdates.length), firstVer: window.PerfUpdates ? window.PerfUpdates[0].version : '' });
})()
'@
    Assert ($r0.nav -eq $true -and $r0.entries -eq $true -and $r0.updateData -eq $true) "既有更新公告页仍正常挂载（entries=$($r0.entries)）"
    Assert ($r0.firstVer -match '^2\.3\.') "更新公告首条属于 2.3 线（实际 $($r0.firstVer)）"

    # ---- 1. 侧边栏入口 + 页面切换 ----
    $r1 = Exec @'
(function(){
  var nav = document.querySelector('.nav-item[data-page="syslogs"]');
  if (!nav) return JSON.stringify({ ok:false });
  var label = nav.querySelector('.nav-label').textContent;
  nav.click();
  var pg = document.querySelector('.page[data-page="syslogs"]');
  var cap = document.querySelector('.page[data-page="capture"]');
  return JSON.stringify({ ok:true, label: label, sw: getComputedStyle(pg).display, cap: getComputedStyle(cap).display, title: pg.querySelector('h1').textContent });
})()
'@
    Assert ($r1.ok -eq $true -and $r1.label -eq '系统日志') "侧边栏有「系统日志」入口（实际 $($r1.label)）"
    Assert ($r1.sw -ne 'none' -and $r1.cap -eq 'none') "点击后页面显示且采集页隐藏（display=$($r1.sw) / $($r1.cap)）"
    Assert ($r1.title -eq '系统日志') "页头标题本地化（$($r1.title)）"

    # ---- 2. 默认关闭：开关未勾、扫描与导出禁用、引导文案、筛选隐藏 ----
    $r2 = Exec @'
(function(){
  var cb = document.getElementById('chkSysLogScan');
  var scan = document.getElementById('sysLogScanBtn');
  var exp = document.getElementById('sysLogExportBtn');
  var flt = document.getElementById('sysLogFilters');
  var emp = document.getElementById('sysLogEmpty');
  var rangeOn = document.querySelector('#sysLogRange .syslogs-seg-btn.is-on');
  return JSON.stringify({
    checked: cb.checked, scanDisabled: scan.disabled, expDisabled: exp.disabled,
    filterDisplay: getComputedStyle(flt).display, emptyDisplay: getComputedStyle(emp).display,
    emptyText: emp.innerText, rangeOn: rangeOn ? rangeOn.getAttribute('data-range') : ''
  });
})()
'@
    Assert ($r2.checked -eq $false) 'chkSysLogScan 默认未勾选'
    Assert ($r2.scanDisabled -eq $true -and $r2.expDisabled -eq $true) '未启用时扫描与导出按钮禁用'
    Assert ($r2.filterDisplay -eq 'none') "未启用时筛选条 computed display=none（$($r2.filterDisplay)）"
    Assert ($r2.emptyText -match '未启用') "未启用时结果区显示引导文案（$($r2.emptyText)）"
    Assert ($r2.rangeOn -eq '24h') "默认范围高亮 24 小时（$($r2.rangeOn)）"

    # ---- 2b. P4 托盘提醒开关：存在、默认关、说明可见 ----
    $r2b = Exec @'
(function(){
  var cb = document.getElementById('chkSysLogTrayAlert');
  var hint = document.querySelector('.syslogs-alert-hint');
  return JSON.stringify({ exists: !!cb, checked: cb ? cb.checked : null,
    hint: hint ? hint.textContent : '', hintVisible: hint ? getComputedStyle(hint).display !== 'none' : false });
})()
'@
    Assert ($r2b.exists -eq $true -and $r2b.checked -eq $false) '托盘提醒开关存在且默认未勾选'
    Assert ($r2b.hint -match '默认关闭' -and $r2b.hintVisible -eq $true) "托盘提醒说明可见（$($r2b.hint)）"

    # ---- 3. 开启：init 回填 CSS/状态 ----
    $r3 = Exec @'
(function(){
  PerfSysLogs.apply({ enabled:true, range:'24h', lastScanAt:'2026-12-19 08:00:00' }, { tray:true });
  var cb = document.getElementById('chkSysLogScan');
  var scan = document.getElementById('sysLogScanBtn');
  return JSON.stringify({ checked: cb.checked, scanDisabled: scan.disabled, emptyText: document.getElementById('sysLogEmpty').innerText,
    status: document.getElementById('sysLogStatus').innerText });
})()
'@
    Assert ($r3.checked -eq $true -and $r3.scanDisabled -eq $false) 'apply() 后开关勾选、扫描可用'
    Assert ($r3.emptyText -match '还没有扫描结果') "开启后显示「还没有扫描结果」（$($r3.emptyText)）"
    Assert ($r3.status -match '上次扫描 2026-12-19 08:00:00') "状态行显示上次扫描时间（$($r3.status)）"
    $r3b = Exec "(function(){ var cb=document.getElementById('chkSysLogTrayAlert'); var before=cb.checked; cb.click(); var after=cb.checked; var st=PerfSysLogs.state.trayAlert; return JSON.stringify({before:before, after:after, st:st}); })()"
    Assert ($r3b.before -eq $true -and $r3b.after -eq $false -and $r3b.st -eq $false) '托盘提醒开关可点击切换并同步状态'
    $null = Exec "PerfSysLogs.apply({ enabled:true, range:'24h', lastScanAt:'2026-12-19 08:00:00' }, { tray:false }); true"

    # ---- 4. 点扫描：页内忙态 ----
    $r4 = Exec @'
(function(){
  document.getElementById('sysLogScanBtn').click();
  var scan = document.getElementById('sysLogScanBtn');
  return JSON.stringify({ busy: PerfSysLogs.state.busy, disabled: scan.disabled,
    status: document.getElementById('sysLogStatus').innerText, pill: document.getElementById('sysLogState').textContent });
})()
'@
    Assert ($r4.busy -eq $true -and $r4.disabled -eq $true) '点击扫描进入页内忙态并禁用按钮'
    Assert ($r4.status -match '正在扫描' -and $r4.pill -match '正在扫描') "忙态文案正确（$($r4.status)）"

    # ---- 5. 不可读 → N/A + 原因 ----
    $r5 = Exec @'
(function(){
  PerfSysLogs.handle({ type:'sysEvents', ok:false, reason:'logUnavailable', scannedFrom:'2026-12-18 11:00:00', scannedTo:'2026-12-19 11:00:00', items:[], truncated:false, source:'winevent', range:'24h', lastScanAt:'2026-12-19 11:00:00', busy:false });
  var emp = document.getElementById('sysLogEmpty');
  return JSON.stringify({ busy: PerfSysLogs.state.busy, text: emp.innerText, display: getComputedStyle(emp).display,
    expDisabled: document.getElementById('sysLogExportBtn').disabled, pill: document.getElementById('sysLogState').textContent });
})()
'@
    Assert ($r5.busy -eq $false -and $r5.expDisabled -eq $true) '失败回推后忙态复位、导出禁用'
    Assert ($r5.text -match 'N/A' -and $r5.text -match '读不到' -and $r5.display -ne 'none') "不可读渲染 N/A + 原因且可见（$($r5.text)）"
    Assert ($r5.pill -eq 'N/A') "徽标显示 N/A（$($r5.pill)）"

    # ---- 6. 查到没事件 → 未记录到 ----
    $r6 = Exec @'
(function(){
  PerfSysLogs.handle({ type:'sysEvents', ok:true, reason:'', scannedFrom:'2026-12-18 11:00:00', scannedTo:'2026-12-19 11:00:00', items:[], truncated:false, source:'winevent', range:'24h', lastScanAt:'2026-12-19 11:00:00', busy:false });
  return JSON.stringify({ text: document.getElementById('sysLogEmpty').innerText,
    filterDisplay: getComputedStyle(document.getElementById('sysLogFilters')).display });
})()
'@
    Assert ($r6.text -match '未记录到相关事件') "无事件渲染「未记录到相关事件」（$($r6.text)）"
    Assert ($r6.filterDisplay -eq 'none') '无事件时筛选条隐藏'

    # ---- 7. 有事件：渲染/排序/尺寸/展开/样式 ----
    $r7 = Exec @'
(function(){
  PerfSysLogs.handle({ type:'sysEvents', ok:true, reason:'', scannedFrom:'2026-12-18 11:00:00', scannedTo:'2026-12-19 11:00:00',
    truncated:true, source:'winevent', range:'24h', lastScanAt:'2026-12-19 11:00:00', busy:false, items:[
      { at:'2026-12-19 10:00:00', source:'winevent:system', log:'System', provider:'Microsoft-Windows-WHEA-Logger', id:17,
        level:'error', category:'hardware', title:'硬件错误', i18nKey:'sysEvent.hardware.title', explain:'硬件报告了错误，可能与供电有关', evidence:'', count:2, firstAt:'2026-12-19 10:00:00', lastAt:'2026-12-19 10:02:00' },
      { at:'2026-12-18 09:00:00', source:'winevent:system', log:'System', provider:'Disk', id:7,
        level:'warn', category:'disk', title:'磁盘错误', i18nKey:'sysEvent.diskError.title', explain:'磁盘读写报错，可能影响加载速度', evidence:'', count:1, firstAt:'2026-12-18 09:00:00', lastAt:'2026-12-18 09:00:00' },
      { at:'2026-12-19 10:50:00', source:'winevent:system', log:'System', provider:'Microsoft-Windows-Kernel-Power', id:105,
        level:'info', category:'power', title:'电源状态变化', i18nKey:'sysEvent.powerChange.title', explain:'电源状态变了（掉电或切到电池）', evidence:'', count:1, firstAt:'2026-12-19 10:50:00', lastAt:'2026-12-19 10:50:00' }
    ] });
  var rows = Array.from(document.querySelectorAll('#sysLogList .syslogs-row'));
  var panel = document.getElementById('sysLogPanel');
  var scan = document.getElementById('sysLogScanBtn');
  var exp = document.getElementById('sysLogExportBtn');
  var flt = document.getElementById('sysLogFilters');
  var r0 = rows[0].getBoundingClientRect();
  return JSON.stringify({
    rows: rows.length, first: rows[0].innerText, status: document.getElementById('sysLogStatus').innerText,
    filterDisplay: getComputedStyle(flt).display, expDisabled: exp.disabled,
    rowW: r0.width, rowH: r0.height,
    cornerTL: getComputedStyle(panel).borderTopLeftRadius,
    cornerTR: getComputedStyle(panel).borderTopRightRadius,
    cornerBL: getComputedStyle(panel).borderBottomLeftRadius,
    cornerBR: getComputedStyle(panel).borderBottomRightRadius,
    panelShadow: getComputedStyle(panel).boxShadow,
    scanRadius: getComputedStyle(scan).borderRadius,
    expRadius: getComputedStyle(exp).borderRadius,
    badgeRadius: getComputedStyle(rows[0].querySelector('.syslogs-row-level')).borderRadius,
    bodyWeight: getComputedStyle(document.body).fontWeight,
    rowColor: getComputedStyle(rows[0].querySelector('.syslogs-row-title')).color,
    overflow: panel.scrollWidth - panel.clientWidth
  });
})()
'@
    Assert ([int]$r7.rows -eq 3) "三条事件渲染三行（实际 $($r7.rows)）"
    Assert ($r7.first -match '电源状态变化') "按时间倒序，最新在前（$($r7.first)）"
    Assert ($r7.filterDisplay -ne 'none' -and $r7.expDisabled -eq $false) '有事件时筛选条显示、导出可用'
    Assert ($r7.status -match '扫描区间' -and $r7.status -match '日志较多' -and $r7.status -match '上次扫描') "状态行含区间/截断/上次扫描（$($r7.status)）"
    Assert ([double]$r7.rowW -gt 100 -and [double]$r7.rowH -gt 10) "事件行有实际尺寸（$([int]$r7.rowW)x$([int]$r7.rowH)）"
    Assert ($r7.cornerTL -eq '14px' -and $r7.cornerBR -eq '14px' -and $r7.cornerTR -eq '0px' -and $r7.cornerBL -eq '0px') ("板块容器四角走 card-radius 变量（TL=" + $r7.cornerTL + " TR=" + $r7.cornerTR + " BL=" + $r7.cornerBL + " BR=" + $r7.cornerBR + "）")
    Assert ($r7.panelShadow -ne 'none') "板块容器有阴影"
    Assert ($r7.scanRadius -eq '8px' -and $r7.expRadius -eq '8px') ("按钮圆角 8px（scan=" + $r7.scanRadius + " export=" + $r7.expRadius + "）")
    Assert ($r7.badgeRadius -eq '99px') "级别徽标药丸 99px（$($r7.badgeRadius)）"
    Assert ($r7.bodyWeight -eq '400') "字重 400（$($r7.bodyWeight)）"
    Assert ([int]$r7.overflow -le 1) "面板无横向溢出（scrollWidth-clientWidth=$($r7.overflow)）"

    $r7b = Exec @'
(function(){
  var rows = Array.from(document.querySelectorAll('#sysLogList .syslogs-row'));
  var hw = rows.find(function(r){ return r.innerText.indexOf('硬件错误') >= 0; });
  var before = hw.getBoundingClientRect().height;
  var open0 = hw.open;
  hw.querySelector('summary').click();
  var after = hw.getBoundingClientRect().height;
  return JSON.stringify({ open0: open0, open: hw.open, before: before, after: after, text: hw.innerText,
    countText: hw.querySelector('.syslogs-row-count') ? hw.querySelector('.syslogs-row-count').textContent : '' });
})()
'@
    Assert ($r7b.open0 -eq $false -and $r7b.open -eq $true) '事件行默认折叠，点击展开'
    Assert ([double]$r7b.after -gt [double]$r7b.before) "展开后高度增加（$([int]$r7b.before) → $([int]$r7b.after)）"
    Assert ($r7b.text -match '硬件报告了错误' -and $r7b.text -match '建议：更新') "展开含可能含义与建议（$($r7b.text -replace "`n",' / ')）"
    Assert ($r7b.countText -match '2 次') "聚合次数显示「2 次」（$($r7b.countText)）"

    # ---- 8. 筛选：级别 / 类别 / 时间 + 二次回推不重置 ----
    $r8 = Exec @'
(function(){
  function rowCount(){ return document.querySelectorAll('#sysLogList .syslogs-row').length; }
  document.querySelector('#sysLogLevel .syslogs-seg-btn[data-level="error"]').click();
  var c1 = rowCount();
  document.querySelector('#sysLogLevel .syslogs-seg-btn[data-level=""]').click();
  document.querySelector('#sysLogCat .syslogs-seg-btn[data-cat="disk"]').click();
  var c2 = rowCount();
  document.querySelector('#sysLogCat .syslogs-seg-btn[data-cat=""]').click();
  document.querySelector('#sysLogTime .syslogs-seg-btn[data-time="1h"]').click();
  var c3 = rowCount();
  var timeText = document.getElementById('sysLogList').innerText;
  document.querySelector('#sysLogTime .syslogs-seg-btn[data-time=""]').click();
  document.querySelector('#sysLogLevel .syslogs-seg-btn[data-level="error"]').click();
  PerfSysLogs.handle({ type:'sysEvents', ok:true, reason:'', scannedFrom:'2026-12-18 11:00:00', scannedTo:'2026-12-19 11:00:00', truncated:false,
    source:'winevent', range:'24h', lastScanAt:'2026-12-19 11:00:00', busy:false, items:[
      { at:'2026-12-19 10:00:00', level:'error', category:'hardware', title:'硬件错误', i18nKey:'sysEvent.hardware.title', explain:'x', count:2 },
      { at:'2026-12-18 09:00:00', level:'warn', category:'disk', title:'磁盘错误', i18nKey:'sysEvent.diskError.title', explain:'y', count:1 },
      { at:'2026-12-19 10:50:00', level:'info', category:'power', title:'电源状态变化', i18nKey:'sysEvent.powerChange.title', explain:'z', count:1 }
    ] });
  var c4 = rowCount();
  return JSON.stringify({ c1:c1, c2:c2, c3:c3, c4:c4, timeText: timeText,
    keptOn: document.querySelector('#sysLogLevel .syslogs-seg-btn[data-level="error"]').classList.contains('is-on') });
})()
'@
    Assert ([int]$r8.c1 -eq 1) '级别筛选：错误级别 1 行'
    Assert ([int]$r8.c2 -eq 1) '类别筛选：磁盘 1 行'
    Assert ([int]$r8.c3 -eq 2 -and $r8.timeText -notmatch '磁盘错误') '时间筛选：1 小时内排除前一天事件（2 行）'
    Assert ([int]$r8.c4 -eq 1 -and $r8.keptOn -eq $true) '再次回推不重置筛选（仍为错误级别 1 行）'

    # ---- 9. 三语切换 ----
    $r9 = Exec @'
(function(){
  PerfSysLogs.apply({ enabled:true, range:'24h', lastScanAt:'' });
  PerfSysLogs.handle({ type:'sysEvents', ok:true, reason:'', scannedFrom:'2026-12-18 11:00:00', scannedTo:'2026-12-19 11:00:00', truncated:false,
    source:'winevent', range:'24h', lastScanAt:'2026-12-19 11:00:00', busy:false, items:[
      { at:'2026-12-19 10:00:00', level:'error', category:'hardware', title:'硬件错误', i18nKey:'sysEvent.hardware.title', explain:'x', count:1 }
    ] });
  function snap(lang){
    setLanguage(lang);
    var pg = document.querySelector('.page[data-page="syslogs"]');
    return { nav: document.querySelector('.nav-item[data-page="syslogs"] .nav-label').textContent,
      title: pg.querySelector('h1').textContent, scan: document.getElementById('sysLogScanBtn').textContent,
      row: document.getElementById('sysLogList').innerText, body: pg.innerText };
  }
  var en = snap('en-US');
  var ja = snap('ja-JP');
  var zh = snap('zh-CN');
  var state = JSON.stringify(PerfSysLogs.state.filter) + '|' + PerfSysLogs.state.enabled;
  return JSON.stringify({ en:en, ja:ja, zh:zh, state:state });
})()
'@
    Assert ($r9.en.nav -eq 'System logs' -and $r9.en.title -eq 'System logs' -and $r9.en.scan -eq 'Scan now') "英文切换生效（$($r9.en.title) / $($r9.en.scan)）"
    Assert ($r9.en.row -match 'Hardware error') '英文事件标题走 i18n'
    Assert ($r9.ja.title -eq 'システムログ' -and $r9.ja.row -match 'ハードウェアエラー') "日文切换生效（$($r9.ja.title)）"
    Assert ($r9.zh.title -eq '系统日志' -and $r9.zh.row -match '硬件错误') '切回中文正常'
    Assert ($r9.state -eq '{"level":"","category":"","time":""}|true') '语言切换不重置页面状态'

    # ---- 10. 两主题像素/颜色可读 ----
    $r10 = Exec @'
(function(){
  var panel = document.getElementById('sysLogPanel');
  document.documentElement.setAttribute('data-theme', 'light');
  var l = getComputedStyle(panel);
  var light = { bg: l.backgroundColor, color: l.color };
  document.documentElement.setAttribute('data-theme', 'dark');
  var d = getComputedStyle(panel);
  var dark = { bg: d.backgroundColor, color: d.color };
  document.documentElement.setAttribute('data-theme', 'light');
  return JSON.stringify({ light: light, dark: dark });
})()
'@
    Assert ($r10.light.bg -ne '' -and $r10.dark.bg -ne '' -and $r10.light.bg -ne $r10.dark.bg) "亮/暗两套主题背景不同且非空（$($r10.light.bg) / $($r10.dark.bg)）"
    Assert ($r10.light.color -ne '' -and $r10.dark.color -ne '' -and $r10.light.color -ne $r10.dark.color) "亮/暗两套主题文字色不同且非空"

    # ---- 11. 导出文本 ----
    $r11 = Exec @'
(function(){
  var txt = PerfSysLogs.buildExportText();
  return JSON.stringify({ hasHeader: txt.indexOf('PerfCapture 系统日志扫描') >= 0, hasEvent: txt.indexOf('硬件错误') >= 0,
    hasExplain: txt.indexOf(' | x') >= 0, expDisabled: document.getElementById('sysLogExportBtn').disabled });
})()
'@
    Assert ($r11.hasHeader -eq $true -and $r11.hasEvent -eq $true -and $r11.hasExplain -eq $true) '导出文本含标题、事件与解释'
    Assert ($r11.expDisabled -eq $false) '有结果时导出按钮可用'
} catch {
    Bad ('探针异常: ' + $_.Exception.Message)
} finally {
    $form.Dispose()
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
Write-Host '== 系统日志 P3 界面层探针结束 ==' -ForegroundColor Cyan
if ($fail -gt 0) { Write-Host ("失败 $fail 项") -ForegroundColor Red; exit 1 }
exit 0
