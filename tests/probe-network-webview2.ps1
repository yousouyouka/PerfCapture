# 网络页真 WebView2 探针（2.1.18）：offscreen Form 加载真实 ui/index.html，
# 点击侧边栏「网络」→ 注入两帧构造样本 → 回读 DOM 与计算样式。
# 断言：侧边栏入口存在、页面切换生效、卡片/曲线/合计真实渲染、
#       曲线颜色来自 tokens 变量（亮/暗两主题都可解析出具体色值）。
# CDP/脚本等待一律泵消息（DoEvents + Sleep），不用 .Result 阻塞。
# 用法：powershell -STA -NoProfile -ExecutionPolicy Bypass -File tests\probe-network-webview2.ps1

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host '== 网络页真 WebView2 自证 ==' -ForegroundColor Cyan

$work = Join-Path $env:TEMP ('PerfCapture-NET-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $work -Force)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try {
    Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.Core.dll') -ErrorAction Stop
    Add-Type -Path (Join-Path $root 'lib\Microsoft.Web.WebView2.WinForms.dll') -ErrorAction Stop
} catch { Bad ('WebView2 程序集加载失败: ' + $_.Exception.Message); exit 1 }

$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point(-3000, -3000)
$form.Size = New-Object System.Drawing.Size(1240, 800)
$wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
$wv.Dock = [System.Windows.Forms.DockStyle]::Fill
$form.Controls.Add($wv)
$env:WEBVIEW2_USER_DATA_FOLDER = Join-Path $work 'profile'

# 宿主收到的 UI 消息计数（进页面应自动发 netStart）
$script:UiMsgs = New-Object System.Collections.ArrayList
$wv.add_WebMessageReceived({
    param($s, $e)
    try { [void]$script:UiMsgs.Add([string]$e.WebMessageAsJson) } catch { }
})

function Await-Task($task, [int]$TimeoutMs) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $task.IsCompleted -and $sw.ElapsedMilliseconds -lt $TimeoutMs) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 25
    }
    return $task.IsCompleted
}
function Pump([int]$Ms) { for ($i = 0; $i -lt [Math]::Max(1, [int]($Ms / 25)); $i++) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 } }
function Exec([string]$Js, [int]$TimeoutMs = 8000) {
    $q = $wv.ExecuteScriptAsync($Js)
    if (-not (Await-Task $q $TimeoutMs)) { throw '脚本执行超时' }
    $raw = [string]$q.GetAwaiter().GetResult()
    $inner = $raw
    try { $tmp = $raw | ConvertFrom-Json; if ($tmp -is [string]) { $inner = $tmp } } catch { }
    return ($inner | ConvertFrom-Json)
}

try {
    $form.Show()
    $t = $wv.EnsureCoreWebView2Async($null)
    if (-not (Await-Task $t 30000)) { Bad 'WebView2 初始化超时'; $form.Dispose(); exit 1 }
    [void]$t.GetAwaiter().GetResult()
    Ok 'WebView2 offscreen 初始化成功'
    $idxPath = Join-Path $root 'ui\index.html'
    $null = $wv.CoreWebView2.Navigate(([Uri]$idxPath).AbsoluteUri)
    Pump 2500
    Ok '真实 ui/index.html 已加载（file://）'
} catch { Bad ('初始化失败: ' + $_.Exception.Message); $form.Dispose(); exit 1 }

# ---- 1. 侧边栏入口与页面切换 ----
$r1 = Exec "(function(){ var b=document.querySelector('button.nav-item[data-page=""network""]'); var p=document.querySelector('.page[data-page=""network""]'); return JSON.stringify({ nav: !!b, i18n: b ? b.textContent.trim() : '', pageHidden: p ? p.hidden : null, cssLoaded: !!Array.prototype.find.call(document.styleSheets, function(s){ try { return (s.href||'').indexOf('network.css') >= 0; } catch(e){ return false; } }) }); })()"
Assert ($r1.nav -eq $true) '侧边栏「网络」入口存在'
Assert ($r1.pageHidden -eq $true) '初始状态网络页隐藏'
Assert ($r1.cssLoaded -eq $true) 'network.css 已加载'

$null = Exec "document.querySelector('button.nav-item[data-page=""network""]').click(); true"
Pump 400
$r2 = Exec "(function(){ var p=document.querySelector('.page[data-page=""network""]'); return JSON.stringify({ visible: p && !p.hidden }); })()"
Assert ($r2.visible -eq $true) '点击后网络页显示'

$netStartSent = ($script:UiMsgs | Where-Object { $_ -match 'netStart' }).Count -gt 0
Assert $netStartSent '进页面已自动发送 netStart 命令'

# 2.2.27：设置区默认折叠（.card[data-collapse]）；下面要量阈值控件尺寸，先点右侧箭头按钮展开
$null = Exec "(function(){var b=document.querySelector('#netAlertBody').closest('.card').querySelector('.card-toggle'); if(b)b.click(); return true;})()"
Pump 250
$settingsOpen = Exec "(function(){var c=document.getElementById('netAlertBody').closest('.card'); return JSON.stringify({open:!c.classList.contains('is-collapsed')});})()"
Assert ($settingsOpen.open -eq $true) '点右侧箭头按钮后阈值控件可见'

# ---- 2. 注入两帧样本并回读渲染 ----
$inject = @'
(function(){
  function mk(ifIndex, name, kind, recvBps, sentBps, recvTotal, sentTotal, link){
    return { ifIndex: ifIndex, name: name, desc: name, kind: kind, status: 'Up',
             linkSpeed: link || '', recvBps: recvBps, sentBps: sentBps,
             recvTotal: recvTotal, sentTotal: sentTotal };
  }
  window.PerfNetwork.handle({ type: 'netSample', caps: { running: true }, sample: { at: 't1', ifs: [
      mk(5, 'WLAN', 'wifi', 1546, 300, 1048576, 204800, '866.7 Mbps'),
      mk(20, 'Ethernet', 'ethernet', 1024, 100, 524288, 51200, '1 Gbps'),
      mk(12, 'VPN', 'virtual', 800, 40, 4096, 4096, '100 Mbps')
  ] } });
  window.PerfNetwork.handle({ type: 'netSample', caps: { running: true }, sample: { at: 't2', ifs: [
      mk(5, 'WLAN', 'wifi', 1546000, 300, 1048576, 204800, '866.7 Mbps'),
      mk(20, 'Ethernet', 'ethernet', 1024, 100, 524288, 51200, '1 Gbps'),
      mk(12, 'VPN', 'virtual', 800, 40, 4096, 4096, '100 Mbps')
  ] } });
  return true;
})()
'@
$null = Exec $inject
Pump 300

# 注入持久化汇总（宿主 netTotals 的形状）
$null = Exec @'
(function(){
  function mk(d, recv, sent){ return { d: d, recv: recv, sent: sent }; }
  var days = [], months = [];
  for (var i = 29; i >= 0; i--) days.push(mk('2026-11-' + (23 - i < 10 ? '0' + (23 - i) : (23 - i)), i === 0 ? 204800 : 51200, 5120));
  for (var j = 11; j >= 0; j--) months.push(mk('2026-' + (12 - j < 10 ? '0' + (12 - j) : (12 - j)), 31457280, 3145728));
  /* 走真实 bridge 分发（不是直接调 PerfNetwork.handle）：2.2.1 的根因就是 bridge 漏转发 netTotals */
  handleMessage({ type: 'netTotals', totals: {
    today: { recv: 102400, sent: 10240 }, month: { recv: 3145728, sent: 524288 },
    days: days, months: months,
    range: { mode: 'last30', from: '2026-10-25', to: '2026-11-23', recv: 3145728, sent: 524288, partial: false, daysCovered: 30 },
    agent: { enabled: false, running: false, ageSec: 0, pid: 0, error: '' },
    ifDays: { '2026-11-22': { '5': { r: 1024, s: 100 } },
              '2026-11-23': { '5': { r: 4096, s: 400 }, '20': { r: 2048, s: 200 } } },
    meta: { '5': { name: 'WLAN', kind: 'wifi' }, '20': { name: 'Ethernet', kind: 'ethernet' } } } });
  return true;
})()
'@
Pump 200

$r3 = Exec @"
(function(){
  function cs(el,p){ return el ? getComputedStyle(el).getPropertyValue(p).trim() : ''; }
  var cards = document.querySelectorAll('.nt-card');
  var recvLine = document.querySelector('.nt-line-recv');
  var sentLine = document.querySelector('.nt-line-sent');
  var first = cards[0];
  return JSON.stringify({
    cards: cards.length,
    firstName: first ? first.querySelector('.nt-name').textContent : '',
    chipKind: first ? first.querySelector('.nt-chip').dataset.kind : '',
    recvText: first ? first.querySelector('.nt-rate-recv .nt-v').textContent : '',
    totalsText: first ? first.querySelector('.nt-totals').textContent : '',
    recvPathD: recvLine ? recvLine.getAttribute('d') : '',
    sentPathD: sentLine ? sentLine.getAttribute('d') : '',
    recvStroke: cs(recvLine, 'stroke'),
    totalRecv: document.getElementById('netTotalRecv').textContent,
    totalSent: document.getElementById('netTotalSent').textContent,
    stateAttr: document.getElementById('netState').dataset.state,
    chipFont: cs(document.querySelector('.nt-chip'), 'font-size')
  });
})()
"@
Assert ($r3.cards -eq 3) '三块网卡渲染出三张卡（实际 ' + $r3.cards + '）'
Assert ($r3.firstName -eq 'WLAN') '排序后首卡是吞吐最大的 WLAN'
Assert ($r3.chipKind -eq 'wifi') 'WLAN 徽标标记为 Wi-Fi'
Assert ($r3.recvText -eq '1.5 MB/s') '下行速率格式化正确（1546000 → 1.5 MB/s，实际 ' + $r3.recvText + '）'
Assert ($r3.recvPathD -and $r3.recvPathD.Length -gt 10) '下行曲线 path 已真实绘制'
Assert ($r3.sentPathD -and $r3.sentPathD.Length -gt 10) '上行曲线 path 已真实绘制'
Assert ($r3.recvStroke -match '^\s*(rgb|rgba|hsl|#)') "曲线颜色来自 tokens（实际 $($r3.recvStroke)）"
Assert ($r3.totalRecv -ne '—' -and $r3.totalRecv.Length -gt 0) '顶部下行合计有值（实际 ' + $r3.totalRecv + '）'
Assert ($r3.stateAttr -eq 'on') '状态徽标为采样中'
Assert ($r3.chipFont -ne '' -and [double]($r3.chipFont -replace '[a-z]', '') -gt 0 -and [double]($r3.chipFont -replace '[a-z]', '') -lt 12) '徽标字号落在小字规范内（实际 ' + $r3.chipFont + '）'
Assert ($r3.totalsText -match '1048576|1\.0 MB') '每卡累计行含计数器总量（实际 ' + $r3.totalsText + '）'

# ---- 3. 暗色主题同样成立 ----
$null = Exec "document.documentElement.setAttribute('data-theme','dark'); true"
Pump 200
$r4 = Exec "(function(){ var el=document.querySelector('.nt-line-recv'); var card=document.querySelector('.nt-card'); return JSON.stringify({ stroke: getComputedStyle(el).getPropertyValue('stroke').trim(), cardBg: getComputedStyle(card).getPropertyValue('background-color') }); })()"
Assert ($r4.stroke -match '^\s*(rgb|rgba|hsl|#)') '暗色主题下曲线颜色仍可解析'

# ---- 4. 持久化汇总渲染 ----
$r5 = Exec "(function(){ return JSON.stringify({ today: document.getElementById('netToday').textContent, range: document.getElementById('netRange').textContent, rangeSub: document.getElementById('netRangeSub').textContent, dayBars: document.querySelectorAll('#netBarsDays .nt-bar-col').length, monthBars: document.querySelectorAll('#netBarsMonths .nt-bar-col').length, histHidden: document.getElementById('netHistEmpty').hidden, barR: getComputedStyle(document.querySelector('.nt-bar-r')).backgroundColor, trendDays: document.querySelectorAll('#netBarsDays .nt-trend .nt-trend-line').length, trendMonths: document.querySelectorAll('#netBarsMonths .nt-trend .nt-trend-line').length, trendStroke: (function(){ var e=document.querySelector('.nt-trend-line'); return e ? getComputedStyle(e).stroke : ''; })() }); })()"
Assert ($r5.today -eq '110.0 KB') '今日合计 = 110.0 KB（实际 ' + $r5.today + '）'
Assert ($r5.range -eq '3.5 MB') '区间合计 = 3.5 MB（实际 ' + $r5.range + '）'
Assert ($r5.rangeSub -match '近 30 天') "区间副标题默认近 30 天（实际 '$($r5.rangeSub)'）"
Assert ($r5.dayBars -eq 30) '近 30 天渲染 30 根柱（实际 ' + $r5.dayBars + '）'
Assert ($r5.monthBars -eq 12) '近 12 个月渲染 12 根柱'
Assert ($r5.histHidden -eq $true) '有数据时历史空状态隐藏'
Assert ($r5.barR -match 'rgb') "柱状收段颜色来自 tokens（实际 $($r5.barR)）"
Assert ($r5.trendDays -eq 1 -and $r5.trendMonths -eq 1) '日/月图各有一条趋势线'
Assert ($r5.trendStroke -match '^\s*(rgb|rgba|hsl|#)') "趋势线颜色来自 tokens（实际 $($r5.trendStroke)）"

# ---- 4b. 批次 A：pktmon 引导页 ----
$rPkt = Exec @"
(function(){
  var d = document.getElementById('netPktmon');
  var cmds = ['netPktmonCmd1','netPktmonCmd2','netPktmonCmd3','netPktmonCmd4'].map(function(id){ var e=document.getElementById(id); return e ? e.textContent.trim() : ''; });
  var btn = d ? d.querySelector('[data-copy]') : null;
  function rect(e){ if(!e) return null; var r=e.getBoundingClientRect(); return { w:r.width, h:r.height }; }
  return JSON.stringify({
    exists: !!d,
    title: d ? (d.querySelector('[data-i18n="net.pktmonTitle"]')||{}).textContent : '',
    cmd1: cmds[0], cmd4: cmds[3],
    copyBtn: !!btn,
    copyRect: rect(btn),
    note: (document.getElementById('netPktmonNote')||{}).textContent || ''
  });
})()
"@
Assert ($rPkt.exists -eq $true) '网络页有 pktmon 引导折叠区'
Assert ($rPkt.title -and $rPkt.title -notmatch '^net\.') 'pktmon 引导标题已本地化（非 key 原文）'
Assert ($rPkt.cmd1 -eq 'pktmon filter add -p 443') '过滤命令与官方文档一致'
Assert ($rPkt.cmd4 -eq 'pktmon etl2pcap PktMon.etl --out PktMon.pcapng') '转换命令是官方 etl2pcap'
Assert ($rPkt.copyBtn -eq $true -and $rPkt.copyRect.w -gt 0) '复制按钮真实可见'

# ---- 4c. 批次 B：合计口径开关 ----
$rScope = Exec @"
(function(){
  var el = document.getElementById('netTotalScopeSel');
  /* 用小速率样本避免 MB/s 四舍五入掩盖差异 */
  window.PerfNetwork.handle({ type: 'netSample', sample: { at: 'scope', ifs: [
    { ifIndex: 5, name: 'W', kind: 'wifi', status: 'Up', recvBps: 1000, sentBps: 0, recvTotal: 0, sentTotal: 0 },
    { ifIndex: 12, name: 'V', kind: 'virtual', status: 'Up', recvBps: 1000, sentBps: 0, recvTotal: 0, sentTotal: 0 }
  ] } });
  var before = document.getElementById('netTotalRecv').textContent;
  if (el) { el.value = 'all'; window.PerfNetwork.setScope('all'); }
  var after = document.getElementById('netTotalRecv').textContent;
  var label = (document.getElementById('netTotalScope')||{}).textContent || '';
  if (el) { el.value = 'physical'; window.PerfNetwork.setScope('physical'); }
  return JSON.stringify({ exists: !!el, def: el ? el.value : '', before: before, after: after, label: label,
    options: el ? el.options.length : 0 });
})()
"@
Assert ($rScope.exists -eq $true -and $rScope.options -eq 2) '网络设置卡有合计口径选择框（两个选项）'
Assert ($rScope.before -ne $rScope.after) "切换口径后合计数字实时变化" "切换口径后合计未变化（$($rScope.before) → $($rScope.after)）"
Assert ($rScope.label -match '含虚拟|Including|仮想') '合计口径标签随开关本地化更新'

# ---- 5. 第二轮验收三条：热键搬家 / 告警卡位置与排版（2.2.1） ----
$r6 = Exec @"
(function(){
  var setPage = document.querySelector('.page[data-page="settings"]');
  var capPage = document.querySelector('.page[data-page="capture"]');
  var netPage = document.querySelector('.page[data-page="network"]');
  var hk = document.getElementById('chkHotkeys');
  var startBtn = document.getElementById('hkStartBtn');
  var stopBtn = document.getElementById('hkStopBtn');
  var oldInputs = document.getElementById('hkStartKey') || document.getElementById('hkStartCtrl') || document.getElementById('hkStopKey');
  var alertCard = netPage ? netPage.querySelector('.net-alertcard') : null;
  var dayInput = document.getElementById('netAlertDay');
  var dayLabel = dayInput && dayInput.closest('.nt-field') ? dayInput.closest('.nt-field').querySelector('span') : null;
  function rect(e){ if(!e) return null; var r=e.getBoundingClientRect(); return { l:r.left, r:r.right, t:r.top, b:r.bottom, w:r.width, h:r.height }; }
  return JSON.stringify({
    hkInCapture: !!(capPage && capPage.contains(hk)),
    hkInSettings: !!(setPage && setPage.contains(hk)),
    oldLabels: !!document.getElementById('hkStartLabel') || !!document.getElementById('hkFailRow'),
    startLabel: startBtn ? startBtn.textContent.trim() : '',
    hasStopBtn: !!stopBtn,
    oldInputs: !!oldInputs,
    alertInNet: !!alertCard,
    alertInSettings: !!(setPage && setPage.querySelector('#netAlertDay')),
    labelR: rect(dayLabel), inputR: rect(dayInput),
    hintText: (function(){ var e=document.querySelector('[data-i18n="settings.hotkeySetHint"]'); return e ? e.textContent : ''; })(),
    alertHintText: (function(){ var e=document.querySelector('.net-alertcard [data-i18n="net.alertHint"]'); return e ? e.textContent : ''; })()
  });
})()
"@
Assert ($r6.hkInCapture -eq $true) '热键开关已在「采集设置」页内'
Assert ($r6.hkInSettings -eq $false) '设置页不再有热键开关'
Assert ($r6.oldLabels -eq $false) '设置页旧快捷键卡（hkStartLabel/hkFailRow）已删除'
Assert ($r6.hasStopBtn -eq $true) '停止热键捕获按钮存在（hkStopBtn）'
Assert ($r6.oldInputs -eq $false) '旧的下拉/修饰键勾选（hkStartKey/hkStartCtrl/hkStopKey）已删除'
Assert ($r6.startLabel -match 'Ctrl\+Alt\+F9') "开始按钮显示当前热键（实际 '$($r6.startLabel)'）"
Assert ($r6.alertInNet -eq $true) '流量告警卡已在网络页内'
Assert ($r6.alertInSettings -eq $false) '设置页不再有流量告警'
Assert ($r6.labelR.w -gt 0 -and $r6.inputR.w -gt 0) '阈值标签与输入框都有实际尺寸'
Assert ($r6.inputR.l -ge ($r6.labelR.r - 1)) "阈值标签不遮挡输入框（label 右 $($r6.labelR.r) ≤ input 左 $($r6.inputR.l)）"
Assert ($r6.hintText -ne '' -and $r6.hintText -notmatch 'settings\.hotkeySetHint') '热键说明文案已渲染（不是 key 原文）'
Assert ($r6.alertHintText -ne '' -and $r6.alertHintText -notmatch 'net\.alertHint') '告警说明文案已渲染（不是 key 原文）'

# ---- 6. 今日必须在本月左侧且同排（2.2.2） ----
$r7 = Exec "(function(){ var t=document.getElementById('netToday').getBoundingClientRect(); var m=document.getElementById('netRange').getBoundingClientRect(); return JSON.stringify({ tl: t.left, tt: t.top, ml: m.left, mt: m.top }); })()"
Assert ([double]$r7.tl -lt [double]$r7.ml) "今日在区间左侧（今日左 $($r7.tl) / 区间左 $($r7.ml)）"
Assert ([math]::Abs([double]$r7.tt - [double]$r7.mt) -lt 1) "今日与区间同一排（top $($r7.tt) / $($r7.mt)）"

# ---- 7. 批次 A（2.2.6）：连接视图过滤与搜索 + 四层口径表 ----
$null = Exec @'
(function(){
  PerfNetwork.handle({ type: 'netSample', caps: { running: true }, sample: { at: 'f1', ifs: [], conns: [
    { p: 10, n: 'alpha', pr: 'TCP', la: '192.168.1.5', lp: 5000, ra: '203.0.113.9', rp: 443, st: 'ESTABLISHED', sv: 'HTTPS', hn: 'cdn.example.com', li: 5, ln: 'WLAN', lk: 'wifi' },
    { p: 20, n: 'beta', pr: 'UDP', la: '0.0.0.0', lp: 5353, ra: '*', rp: 0, st: '', sv: 'mDNS', hn: '' }
  ] } });
  return true;
})()
'@
Pump 200
$r8 = Exec @"
(function(){
  PerfNetwork.applyConnFilters('alpha','','');
  var q1 = document.querySelectorAll('#netConnBody tr').length;
  PerfNetwork.applyConnFilters('','UDP','');
  var q2 = document.querySelectorAll('#netConnBody tr').length;
  PerfNetwork.applyConnFilters('','','mDNS');
  var q3 = document.querySelectorAll('#netConnBody tr').length;
  PerfNetwork.applyConnFilters('zzz','','');
  var q4 = document.querySelectorAll('#netConnBody tr').length;
  var noMatch = document.getElementById('netConnNoMatch').hidden;
  var hint = document.getElementById('netConnHint').textContent;
  PerfNetwork.applyConnFilters('','','');
  var q5 = document.querySelectorAll('#netConnBody tr').length;
  var d = document.getElementById('netCaliber');
  d.classList.remove('is-collapsed');   /* 2.2.27：从 <details> 改为 .card 折叠 */
  var rows = d.querySelectorAll('tbody tr').length;
  var badges = d.querySelectorAll('.nt-src').length;
  var totalBadges = document.querySelectorAll('.net-total-cell .nt-src').length;
  var ph = document.getElementById('netConnSearch').placeholder;
  var ths = Array.prototype.map.call(document.querySelectorAll('.net-conn th'), function(t){ return t.textContent.trim(); });
  var rowsTr = document.querySelectorAll('#netConnBody tr');
  var ifA = rowsTr.length ? rowsTr[0].children[3] : null;
  var ifB = rowsTr.length > 1 ? rowsTr[1].children[3] : null;
  return JSON.stringify({
    q1: q1, q2: q2, q3: q3, q4: q4, q5: q5,
    noMatch: noMatch, hint: hint,
    rows: rows, badges: badges, totalBadges: totalBadges,
    ph: ph,
    thCount: ths.length, thList: ths.join('|'),
    ifA: ifA ? ifA.textContent : '', ifAKind: ifA ? (ifA.dataset.kind || '') : '',
    ifB: ifB ? ifB.textContent : '',
    openH: d.getBoundingClientRect().height
  });
})()
"@
Assert ($r8.q1 -eq 1) '搜索进程名只保留 1 行（实际 ' + $r8.q1 + '）'
Assert ($r8.q2 -eq 1) 'UDP 筛选只保留 1 行（实际 ' + $r8.q2 + '）'
Assert ($r8.q3 -eq 1) '服务标签筛选只保留 1 行（实际 ' + $r8.q3 + '）'
Assert ($r8.q4 -eq 0 -and $r8.noMatch -eq $false) '无匹配时清空表格并显示空状态'
Assert ($r8.hint -match '0\s*/\s*(共\s*)?2') "筛选计数显示 0 / 2（实际 '$($r8.hint)'）"
Assert ($r8.q5 -eq 2) '清空筛选恢复全部 2 行'
Assert ($r8.rows -eq 4) '口径表 L1–L4 共 4 行（实际 ' + $r8.rows + '）'
Assert ($r8.badges -ge 4) '口径表每层都有来源角标'
Assert ($r8.totalBadges -eq 6) '汇总六个数字/筛选旁都有 L1 角标（实际 ' + $r8.totalBadges + '）'
Assert ($r8.ph -ne '' -and $r8.ph -notmatch 'net\.') '搜索框占位文案已渲染（不是 key）'
Assert ([double]$r8.openH -gt 80) '展开后口径表有实际高度（实际 ' + $r8.openH + '）'
Assert ($r8.thCount -eq 6 -and $r8.thList -match '本机网卡') "连接表新增「本机网卡」列（实际 '$($r8.thList)'）"
Assert ($r8.ifA -eq 'WLAN' -and $r8.ifAKind -eq 'wifi') "有归因的连接显示接口名与种类（实际 '$($r8.ifA)' / '$($r8.ifAKind)'）"
Assert ($r8.ifB -eq '—') "无法归因的连接显示 —（实际 '$($r8.ifB)'）"
$r9 = Exec "(function(){ var zh=t('net.calL1'); setLanguage('en-US'); var en=t('net.calL1'); var allOpt=document.querySelector('#netConnSvc option').textContent; setLanguage('ja-JP'); var ja=t('net.calL1'); setLanguage('zh-CN'); return JSON.stringify({ zh: zh, en: en, ja: ja, allOpt: allOpt }); })()"
Assert ($r9.zh -ne '' -and $r9.en -ne '' -and $r9.ja -ne '' -and $r9.zh -ne $r9.en -and $r9.en -ne $r9.ja) '口径表三语文案齐全（zh/en/ja 各不相同）'
Assert ($r9.allOpt -match 'All services') "语言切换后服务下拉首项也翻译（实际 '$($r9.allOpt)'）"

# ---- 8. 批次 B（2.2.8）：历史导出 CSV / JSON ----
$r10 = Exec @"
(function(){
  function rect(e){ if(!e) return null; var r=e.getBoundingClientRect(); return { l:r.left, r:r.right, w:r.width, h:r.height }; }
  var c = document.getElementById('netExportCsv'), j = document.getElementById('netExportJson');
  var n = document.getElementById('netExportNote'), card = document.querySelector('.net-hist');
  window.__exp = {};
  var okCsv = PerfNetwork.doExport('csv', function(name, text){ window.__exp.csv = { name: name, text: text }; return true; });
  var okJson = PerfNetwork.doExport('json', function(name, text){ window.__exp.json = { name: name, text: text }; return true; });
  var jo = window.__exp.json ? JSON.parse(window.__exp.json.text) : null;
  return JSON.stringify({
    csvLabel: c ? c.textContent.trim() : '', jsonLabel: j ? j.textContent.trim() : '',
    insideCard: !!(card && c && card.contains(c) && card.contains(n)),
    cb: rect(c), jb: rect(j), card: rect(card),
    note: n ? n.textContent : '',
    okCsv: okCsv, okJson: okJson,
    csvName: window.__exp.csv ? window.__exp.csv.name : '',
    csvBom: window.__exp.csv ? (window.__exp.csv.text.charCodeAt(0) === 0xFEFF) : false,
    csvHead: window.__exp.csv ? window.__exp.csv.text.split('\r\n')[0].slice(1) : '',
    csvRows: window.__exp.csv ? window.__exp.csv.text.split('\r\n').length : 0,
    jsonMetaName: jo ? jo.__meta['5'].name : '',
    jsonRecv: jo ? jo['2026-11-23']['5'].r : -1,
    jsonDates: jo ? Object.keys(jo).filter(function(k){ return k !== '__meta'; }).join(',') : ''
  });
})()
"@
Assert ($r10.csvLabel -eq '导出 CSV') '导出 CSV 按钮文案已渲染（实际 ' + $r10.csvLabel + '）'
Assert ($r10.jsonLabel -eq '导出 JSON') '导出 JSON 按钮文案已渲染（实际 ' + $r10.jsonLabel + '）'
Assert ($r10.insideCard -eq $true) '导出按钮与状态提示都在历史用量卡内'
Assert ([double]$r10.cb.w -gt 0 -and [double]$r10.jb.w -gt 0) '两个导出按钮都有实际尺寸'
Assert ([double]$r10.cb.r -le ([double]$r10.card.r + 1)) '导出按钮不溢出历史卡右边界'
Assert ($r10.okCsv -eq $true -and $r10.okJson -eq $true) 'CSV / JSON 导出路径都成功返回'
Assert ($r10.csvName -match '^PerfCapture-net-\d{4}-\d{2}-\d{2}\.csv$') "CSV 文件名带日期（实际 '$($r10.csvName)'）"
Assert ($r10.csvBom -eq $true) 'CSV 带 UTF-8 BOM（Excel 不乱码）'
Assert ($r10.csvHead -eq 'date,interface,recv_bytes,sent_bytes') "CSV 表头为四列固定字段（实际 '$($r10.csvHead)'）"
Assert ($r10.csvRows -ge 4) "CSV 含表头与 3 行明细（实际行数 $($r10.csvRows)）"
Assert ($r10.jsonMetaName -eq 'WLAN') 'JSON __meta 使用接口名'
Assert ([double]$r10.jsonRecv -eq 4096) 'JSON 日期节点 r 值与输入一致'
Assert ($r10.jsonDates -eq '2026-11-22,2026-11-23') 'JSON 日期键升序且与 days.json 同构'
Assert ($r10.note -match '2\s*天' -and $r10.note -match '2\s*个') "导出后状态提示含天数与接口数（实际 '$($r10.note)'）"
$r11 = Exec "(function(){ setLanguage('ja-JP'); var a=document.getElementById('netExportCsv').textContent.trim(); setLanguage('zh-CN'); var b=document.getElementById('netExportCsv').textContent.trim(); return JSON.stringify({ ja: a, zh: b }); })()"
Assert ($r11.ja -eq 'CSV 出力') "导出按钮跟随语言切换（实际 '$($r11.ja)'）"
Assert ($r11.zh -eq '导出 CSV') '切回中文后导出按钮恢复中文'

# ---- 9. 批次 C（2.2.9）：保留天数 / 按接口阈值 / 清除提醒记录 ----
$r12 = Exec @"
(function(){
  function rect(e){ if(!e) return null; var r=e.getBoundingClientRect(); return { l:r.left, r:r.right, t:r.top, b:r.bottom, w:r.width, h:r.height }; }
  var keep = document.getElementById('netKeepDays');
  var box = document.getElementById('netAlertIfRows');
  PerfNetwork.setAlertIf({ WLAN: 300 });
  var rows = box ? Array.prototype.slice.call(box.children) : [];
  var byName = {};
  rows.forEach(function(r){ var nm = r.querySelector('.nt-if-name'); if (nm) byName[nm.textContent] = r; });
  var wRow = byName['WLAN'];
  var wName = wRow ? wRow.querySelector('.nt-if-name') : null;
  var wInp = wRow ? wRow.querySelector('input') : null;
  var unit = wRow ? wRow.querySelector('.nt-if-unit') : null;
  var btn = document.getElementById('netAlertReset');
  var card = document.querySelector('.net-alertcard');
  return JSON.stringify({
    keepExists: !!keep, keepValue: keep ? keep.value : '',
    keepInCard: !!(card && keep && card.contains(keep)),
    rows: rows.length, names: Object.keys(byName).join(','),
    wVal: wInp ? wInp.value : '',
    valMap: PerfNetwork.alertIfValue(),
    nameR: rect(wName), inputR: rect(wInp), cardR: rect(card),
    unit: unit ? unit.textContent : '',
    btnText: btn ? btn.textContent.trim() : '',
    btnInCard: !!(card && btn && card.contains(btn))
  });
})()
"@
Assert ($r12.keepExists -eq $true -and $r12.keepValue -eq '400') "历史保留输入框存在且默认 400（实际 '$($r12.keepValue)'）"
Assert ($r12.keepInCard -eq $true) '保留天数输入框在网络设置卡内'
Assert ($r12.rows -eq 2) "按接口阈值按物理网卡生成两行（实际 $($r12.rows)）"
Assert ($r12.names -eq 'Ethernet,WLAN') "接口行按名称排序（实际 '$($r12.names)'）"
Assert ($r12.wVal -eq '300') "已配置阈值回填到 WLAN 输入框（实际 '$($r12.wVal)'）"
Assert ([double]$r12.valMap.WLAN -eq 300) 'alertIfValue 读回按接口阈值'
Assert ($r12.unit -eq 'MB') "阈值单位渲染为 MB（实际 '$($r12.unit)'）"
Assert ($r12.nameR.w -gt 0 -and $r12.inputR.w -gt 0 -and [double]$r12.inputR.l -ge ([double]$r12.nameR.r - 1)) "接口名不遮挡输入框（name 右 $($r12.nameR.r) ≤ input 左 $($r12.inputR.l)）"
Assert ([double]$r12.inputR.r -le ([double]$r12.cardR.r + 1)) '阈值输入框不溢出卡片右边界'
Assert ($r12.btnText -eq '清除提醒记录' -and $r12.btnInCard -eq $true) "清除提醒记录按钮在卡内（实际 '$($r12.btnText)'）"

$r13 = Exec "(function(){ var b=document.getElementById('netAlertReset'); b.click(); return JSON.stringify({ note: document.getElementById('netAlertResetNote').textContent }); })()"
Pump 200
$resetSent = ($script:UiMsgs | Where-Object { $_ -match 'resetNetAlerts' }).Count -gt 0
Assert $resetSent '点击清除按钮已发送 resetNetAlerts 命令'
Assert ($r13.note -match '已清除') "点击后状态提示已更新（实际 '$($r13.note)'）"

$r14 = Exec "(function(){ setLanguage('ja-JP'); var a=document.getElementById('netAlertReset').textContent.trim(); setLanguage('zh-CN'); var b=document.getElementById('netAlertReset').textContent.trim(); return JSON.stringify({ ja: a, zh: b }); })()"
Assert ($r14.ja -eq '通知記録をクリア') "清除按钮跟随语言切换（实际 '$($r14.ja)'）"
Assert ($r14.zh -eq '清除提醒记录') '切回中文后清除按钮恢复中文'

$r15 = Exec @"
(function(){
  PerfNetwork.handle({ type: 'netTotals', totals: { today: { recv: 0, sent: 0 }, month: { recv: 0, sent: 0 },
    days: [], months: [], ifDays: {}, meta: {} } });
  PerfNetwork.setAlertIf({});
  var box = document.getElementById('netAlertIfRows');
  return JSON.stringify({ rows: box.children.length, empty: box.children.length === 1 && box.children[0].className === 'nt-if-empty',
    emptyText: box.children.length ? box.children[0].textContent : '' });
})()
"@
Assert ($r15.empty -eq $true) "无物理网卡时按接口阈值区显示空状态（实际 '$($r15.emptyText)'）"
Assert ($r15.emptyText -match '物理网卡') '空状态文案已渲染（不是 key 原文）'

# ---- 10. 批次 E（2.2.11）：webhook 设置卡 ----
$null = Exec "document.querySelector('button.nav-item[data-page=""settings""]').click(); true"
Pump 300
$r16 = Exec @"
(function(){
  function rect(e){ if(!e) return null; var r=e.getBoundingClientRect(); return { l:r.left, r:r.right, w:r.width, h:r.height }; }
  var card = document.getElementById('cardWebhook');
  var url = document.getElementById('webhookUrl');
  var btn = document.getElementById('btnWebhookTest');
  var on = document.getElementById('chkWebhook');
  var cap = document.getElementById('chkWebhookCapture');
  var net = document.getElementById('chkWebhookNet');
  var hint = card ? card.querySelector('[data-i18n="settings.webhookHint"]') : null;
  return JSON.stringify({
    inSettings: !!(card && document.querySelector('.page[data-page="settings"]').contains(card)),
    urlW: url ? rect(url).w : 0, cardW: card ? rect(card).w : 0,
    hasOn: !!on, onChecked: on ? on.checked : null,
    hasEvents: !!(cap && net), capChecked: cap ? cap.checked : null,
    btnText: btn ? btn.textContent.trim() : '',
    hint: hint ? hint.textContent : ''
  });
})()
"@
Assert ($r16.inSettings -eq $true) 'webhook 设置卡在设置页内'
Assert ([double]$r16.urlW -gt 200 -and [double]$r16.urlW -le ([double]$r16.cardW + 1)) "URL 输入框占满一行且不溢出（$($r16.urlW) / $($r16.cardW)）"
Assert ($r16.hasOn -eq $true -and $r16.onChecked -eq $false) 'webhook 开关存在且默认关闭'
Assert ($r16.hasEvents -eq $true -and $r16.capChecked -eq $true) '两个事件勾选存在且默认为开'
Assert ($r16.btnText -eq '发送测试') "测试按钮文案已渲染（实际 '$($r16.btnText)'）"
Assert ($r16.hint -match '飞书|企业微信') '说明文案已渲染（不是 key 原文）'
$r17 = Exec "(function(){ setLanguage('ja-JP'); var t1=document.querySelector('[data-i18n=""settings.webhook""]').textContent.trim(); setLanguage('zh-CN'); return JSON.stringify({ ja: t1 }); })()"
Assert ($r17.ja -eq '通知') "消息通知卡标题跟随语言切换（实际 '$($r17.ja)'）"
$null = Exec "document.querySelector('button.nav-item[data-page=""network""]').click(); true"

# ---- 11. 批次 G（2.2.15）：统计区间日历 ----
Pump 200
$r18 = Exec @"
(function(){
  var btn = document.getElementById('netRangeBtn');
  var box = document.getElementById('netCal');
  var displayBefore = getComputedStyle(box).display;
  btn.click();
  var r = box.getBoundingClientRect();
  var grid = document.getElementById('netCalGrid');
  var days = grid.querySelectorAll('[data-day]').length;
  return JSON.stringify({ open: !box.hidden, displayBefore: displayBefore, displayAfter: getComputedStyle(box).display,
    w: r.width, h: r.height, right: r.right, bottom: r.bottom,
    vw: window.innerWidth, vh: window.innerHeight, days: days,
    cancelText: document.getElementById('netCalCancel').textContent.trim(),
    stateText: document.getElementById('netAgentState').textContent });
})()
"@
Assert ($r18.displayBefore -eq 'none') "未点击时日历不可见（display=$($r18.displayBefore)）"
Assert ($r18.open -eq $true -and $r18.displayAfter -ne 'none') '点「选择区间」后日历才展开'
Assert ([double]$r18.w -gt 200 -and [double]$r18.h -gt 150) "日历有实际尺寸（$($r18.w)x$($r18.h)）"
Assert ([double]$r18.right -le ([double]$r18.vw + 1) -and [double]$r18.bottom -le ([double]$r18.vh + 1)) "日历不溢出视口（$($r18.right)/$($r18.vw) · $($r18.bottom)/$($r18.vh)）"
Assert ($r18.days -ge 28) "日历渲染当月日期（$($r18.days) 天）"
Assert ($r18.cancelText -eq '取消') '两点选完即提交，日历只留「取消」按钮'
Assert ($r18.stateText -match '后台累计未开启') "后台累计状态行默认文案（实际 '$($r18.stateText)'）"

$r18b = Exec @"
(function(){
  var btn = document.getElementById('netRangeBtn');
  var box = document.getElementById('netCal');
  document.querySelector('.net-title-line h1').click();
  var afterOutside = getComputedStyle(box).display;
  btn.click();
  var reopened = getComputedStyle(box).display;
  document.getElementById('netCalCancel').click();
  var afterCancel = getComputedStyle(box).display;
  return JSON.stringify({ afterOutside: afterOutside, reopened: reopened, afterCancel: afterCancel });
})()
"@
Assert ($r18b.afterOutside -eq 'none') "点别处关闭日历（display=$($r18b.afterOutside)）"
Assert ($r18b.reopened -ne 'none' -and $r18b.afterCancel -eq 'none') '取消按钮关闭日历'

$sentRangeBefore = ($script:UiMsgs | Where-Object { $_ -match 'netRange' }).Count
$r19 = Exec @"
(function(){
  document.getElementById('netRangeBtn').click();
  var grid = document.getElementById('netCalGrid');
  var list = function(){ return Array.prototype.slice.call(grid.querySelectorAll('[data-day]')); };
  if (list().length < 5) return JSON.stringify({ ok: false });
  list()[1].click();
  var firstFrom = window.PerfNetwork.cal.from;
  var firstTo = window.PerfNetwork.cal.to;
  var tipAfterFirst = document.getElementById('netCalTip').textContent;
  var hiddenAfterFirst = document.getElementById('netCal').hidden;
  list()[4].click();
  var cal = window.PerfNetwork.cal;
  var box = document.getElementById('netCal');
  return JSON.stringify({ ok: true, firstFrom: firstFrom, firstTo: firstTo, tipAfterFirst: tipAfterFirst,
    hiddenAfterFirst: hiddenAfterFirst, from: cal.from, to: cal.to, hidden: box.hidden,
    display: getComputedStyle(box).display });
})()
"@
Pump 250
$sentRangeAfter = ($script:UiMsgs | Where-Object { $_ -match 'netRange' }).Count
Assert ($r19.ok -eq $true) '日历能渲染可点击的日期按钮'
Assert ([bool]$r19.firstFrom -and -not [bool]$r19.firstTo) '第一次点日期只设起点'
Assert ($r19.hiddenAfterFirst -eq $false) '第一次点日期后日历保持展开（否则无法再点终点）' "第一次点日期后日历被误关（hidden=$($r19.hiddenAfterFirst)）"
Assert ($r19.tipAfterFirst -match '结束') '第一次点日期后提示再选终点' "第一次点日期后提示不对（实际 '$($r19.tipAfterFirst)'）"
Assert ([bool]$r19.from -and [bool]$r19.to -and ([string]$r19.from -lt [string]$r19.to)) '第二次点日期形成完整区间'
Assert ($r19.hidden -eq $true) '第二次点日期后日历自动关闭（无需再点应用）' '两次点选后日历没有关闭'
Assert ($r19.display -eq 'none') "自动关闭后计算样式为 none（display=$($r19.display)）"
Assert ($sentRangeAfter -gt $sentRangeBefore) '两次点日期即发送 saveSettings(netRange)' ('没有收到 netRange 命令；最近消息: ' + (($script:UiMsgs | Select-Object -Last 1) -join ''))

$r19b = Exec @"
(function(){
  document.getElementById('netRangeBtn').click();
  var grid = document.getElementById('netCalGrid');
  var list = function(){ return Array.prototype.slice.call(grid.querySelectorAll('[data-day]')); };
  var fresh = { from: window.PerfNetwork.cal.from, to: window.PerfNetwork.cal.to };
  if (list().length < 3) return JSON.stringify({ ok: false, fresh: fresh });
  list()[2].click();
  return JSON.stringify({ ok: true, fresh: fresh, from: window.PerfNetwork.cal.from, to: window.PerfNetwork.cal.to });
})()
"@
Assert ($r19b.ok -eq $true -and -not [bool]$r19b.fresh.from -and -not [bool]$r19b.fresh.to) '重新打开日历是新一轮（旧区间不回填）'
Assert ([bool]$r19b.from -and -not [bool]$r19b.to) '新一轮第一次点日期仍是起点（第三点重置语义）'
$null = Exec "document.getElementById('netCalCancel').click(); true"

$r20 = Exec @"
(function(){
  document.getElementById('netRangeBtn').click();
  var q = document.querySelector('#netCalQuick [data-mode="last7"]');
  if (q) q.click();
  return JSON.stringify({ hidden: document.getElementById('netCal').hidden });
})()
"@
Pump 250
$sentLast7 = ($script:UiMsgs | Where-Object { $_ -match 'last7' }).Count -gt 0
Assert ($r20.hidden -eq $true -and $sentLast7) '快捷项「近 7 天」直接提交并关闭' ('quick 未提交: hidden=' + $r20.hidden + ' sent=' + $sentLast7)

# ---- 12. 批次 H（2.2.15）：接口筛选 ----
$r21 = Exec @"
(function(){
  /* 重新注入带 meta 的汇总：批次 C 的空状态用例把 meta 清空过，这里恢复后再量下拉 */
  handleMessage({ type: 'netTotals', totals: {
    today: { recv: 0, sent: 0 }, month: { recv: 0, sent: 0 }, days: [], months: [], ifDays: {},
    meta: { '5': { name: 'WLAN', kind: 'wifi' }, '20': { name: 'Ethernet', kind: 'ethernet' } },
    range: { mode: 'last30', from: '2026-10-25', to: '2026-11-23', recv: 0, sent: 0, partial: false, daysCovered: 0 },
    agent: { enabled: false, running: false, ageSec: 0, pid: 0, error: '' } } });
  var sel = document.getElementById('netIfFilter');
  var opts = sel ? Array.prototype.slice.call(sel.options) : [];
  var sub0 = document.getElementById('netIfSub').textContent;
  sel.value = 'WLAN';
  sel.dispatchEvent(new Event('change'));
  var sub1 = document.getElementById('netIfSub').textContent;
  return JSON.stringify({ nOpts: opts.length, optList: opts.map(function(o){ return o.textContent; }).join(','), subBefore: sub0, subAfter: sub1 });
})()
"@
Pump 250
$sentIf = ($script:UiMsgs | Where-Object { $_ -match 'netIfFilter' }).Count -gt 0
Assert ($r21.nOpts -eq 3) "接口下拉 = 全部 + 两块物理网卡（实际 $($r21.nOpts)）"
Assert ($r21.optList -match 'WLAN' -and $r21.optList -match 'Ethernet') "下拉包含两块物理网卡（实际 '$($r21.optList)'）"
Assert ($r21.subBefore -match '全部接口') "默认副标题为全部接口（实际 '$($r21.subBefore)'）"
Assert $sentIf '选择接口后发送 netIfFilter 保存命令' '没有收到 netIfFilter 命令'
Assert ($r21.subAfter -eq $r21.subBefore) '界面不做乐观更新（等宿主回传生效值）'

# ---- 13. 2.2.25：应用用量卡（KNET 自测）状态与区间 ----
$r22 = Exec @"
(function(){
  handleMessage({ type:'netAppUsage', enabled:false, state:'off', error:'', lost:0, ranges:{} });
  return JSON.stringify({
    chk: document.getElementById('chkNetAppUsage').checked,
    main: document.getElementById('netAppEmptyMain').textContent,
    rows: document.getElementById('netAppList').children.length,
    total: document.getElementById('netAppTotal').textContent,
    src: (document.querySelector('.net-app .nt-src') || {}).textContent || ''
  });
})()
"@
Assert ($r22.chk -eq $false) '未开启时复选框为未勾选'
Assert ($r22.main -match '未开启') "未开启时显示引导文案（实际 '$($r22.main)'）"
Assert ($r22.rows -eq 0 -and $r22.total -eq '—') '未开启时不显示排行与数字'
Assert ($r22.src -match '本程序') "来源徽标标为本程序（实际 '$($r22.src)'）"

$r23 = Exec @"
(function(){
  handleMessage({ type:'netAppUsage', enabled:true, state:'running', error:'', lost:0, ranges:{
    today:{ total:3150, other:0, top:[{name:'a.exe',r:3000,s:150,total:3150},{name:'b.exe',r:50,s:10,total:60}] },
    d7:{ total:9999, other:123, top:[{name:'c.exe',r:9000,s:999,total:9999}] },
    d30:{ total:12345, other:0, top:[{name:'d.exe',r:1,s:1,total:2}] } } });
  var t0 = document.getElementById('netAppTotal').textContent;
  var rows0 = document.getElementById('netAppList').children.length;
  var bar = document.querySelector('#netAppList .nt-app-bar > i');
  var w = bar ? bar.style.width : '';
  document.querySelector('#netAppRange [data-range="d7"]').click();
  var t7 = document.getElementById('netAppTotal').textContent;
  var rows7 = document.getElementById('netAppList').children.length;
  var otherRow = document.querySelector('#netAppList .is-other .nt-app-name');
  return JSON.stringify({ chk: document.getElementById('chkNetAppUsage').checked, t0:t0, rows0:rows0, width:w,
    t7:t7, rows7:rows7, other: otherRow ? otherRow.textContent : '',
    emptyHidden: document.getElementById('netAppEmpty').hidden,
    state: document.getElementById('netAppState').textContent });
})()
"@
Assert ($r23.chk -eq $true) '宿主回传 enabled=true 时复选框跟随勾选'
Assert ($r23.rows0 -eq 2) "今日排行渲染 2 行（实际 $($r23.rows0)）"
Assert ($r23.width -match '%') "占比条宽度已设置（实际 '$($r23.width)'）"
Assert ($r23.t0 -ne '—' -and $r23.t7 -ne '—' -and $r23.t0 -ne $r23.t7) '切换区间后合计重新计算'
Assert ($r23.rows7 -eq 2 -and $r23.other -match '其他') '近 7 天包含「其他」聚合行'
Assert ($r23.emptyHidden -eq $true) '有数据时空状态隐藏'
Assert ($r23.state -match '本程序') '状态行标注来源与口径'

$r24 = Exec @"
(function(){
  handleMessage({ type:'netAppUsage', enabled:true, state:'paused', error:'', lost:0, ranges:{} });
  var paused = document.getElementById('netAppEmptyMain').textContent;
  handleMessage({ type:'netAppUsage', enabled:true, state:'notElevated', error:'', lost:0, ranges:{} });
  var admin = document.getElementById('netAppEmptyMain').textContent;
  return JSON.stringify({ paused: paused, admin: admin });
})()
"@
Assert ($r24.paused -match '暂停') "采集期间显示暂停（实际 '$($r24.paused)'）"
Assert ($r24.admin -match '管理员') "未提权显示需要管理员（实际 '$($r24.admin)'）"

$null = Exec "document.getElementById('chkNetAppUsage').click(); true"
Pump 250
$sentApp = ($script:UiMsgs | Where-Object { $_ -match 'netAppUsage' }).Count -gt 0
Assert $sentApp '切换应用用量开关发送 netAppUsage 保存命令' '没有收到 netAppUsage 命令'

if ($fail -eq 0) { Ok '网络页真 WebView2 自证全部通过' } else { Write-Host "失败 $fail 项" -ForegroundColor Red }
try { $form.Dispose() } catch { }
if ($fail -gt 0) { exit 1 } else { exit 0 }
