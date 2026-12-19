/* 与宿主通信：postMessage 通道、全局状态、宿主消息分发 */

const bridge = window.chrome && window.chrome.webview ? window.chrome.webview : null;
const send = (msg) => { if (bridge) bridge.postMessage(msg); };

/* ── 状态 ── */
const state = {
  procs: [],
  selectedPid: 0,
  selectedName: '',
  selectedText: '',
  themeMode: 'system',
  language: 'zh-CN',
  busy: false,
  report: null,
};

/* 滚动统一交给浏览器原生处理：
   自己用 rAF 插值会踩两个坑 —— 小增量（触摸板）时 cur + delta*0.24 取整后原地不动，
   表现为「滚不动 / 极慢」；拖动滚动条时 rAF 又会把 scrollTop 拽回旧目标，表现为「拖了没用」。 */
/* ── 与宿主通信 ── */
function handleMessage(msg) {
  if (!msg || !msg.type) return;
  switch (msg.type) {
    case 'init': {
      const s = msg.settings || {};
      if (s.seconds) $('#seconds').value = s.seconds;
      $('#chkMin').checked = s.minimize !== false;
      $('#chkSound').checked = s.sound !== false;
      // 网络流量告警阈值（2.2.0）：0 = 关闭；非法值回落 0
      const nd = Number(s.netAlertDayMB), nm = Number(s.netAlertMonthMB);
      const dayEl = document.getElementById('netAlertDay'), monEl = document.getElementById('netAlertMonth');
      if (dayEl) dayEl.value = (Number.isFinite(nd) && nd >= 0) ? nd : 0;
      if (monEl) monEl.value = (Number.isFinite(nm) && nm >= 0) ? nm : 0;
      const dnsEl = document.getElementById('chkNetDns');
      if (dnsEl) dnsEl.checked = s.netReverseDns === true;
      /* 2.2.11：webhook 通知（默认关闭；只发文本摘要） */
      const wh = s.webhook || {};
      const whOn = document.getElementById('chkWebhook');
      if (whOn) whOn.checked = wh.enabled === true;
      const whCap = document.getElementById('chkWebhookCapture');
      if (whCap) whCap.checked = wh.capture !== false;
      const whNet = document.getElementById('chkWebhookNet');
      if (whNet) whNet.checked = wh.netAlert !== false;
      /* 2.3.1 · P4：系统错误推送独立开关，默认关（老配置缺键按关处理） */
      const whSys = document.getElementById('chkWebhookSysEvents');
      if (whSys) whSys.checked = wh.sysEvents === true;
      const whUrl = document.getElementById('webhookUrl');
      if (whUrl) whUrl.value = (typeof wh.url === 'string') ? wh.url : '';
      /* 2.2.9：历史保留天数与按接口每日阈值（接口名 → MB） */
      const keepEl = document.getElementById('netKeepDays');
      const kd = Number(s.netKeepDays);
      if (keepEl) keepEl.value = (Number.isFinite(kd) && kd >= 30 && kd <= 3650) ? kd : 400;
      const bgEl = document.getElementById('chkNetBackground');
      if (bgEl) bgEl.checked = s.netBackground === true;
      /* 2.2.26：应用用量无独立开关，统一受 netBackground 控制；此处不再读写开关状态 */
      /* 2.2.15 · G：统计区间以宿主配置为准（netTotals.range 会再校正一次） */
      if (window.PerfNetwork && window.PerfNetwork.setRange) window.PerfNetwork.setRange(s.netRange || { mode: 'last30', from: '', to: '' });
      /* 2.2.15 · H：接口筛选（实际生效值由 netTotals.ifFilter 校正） */
      if (window.PerfNetwork && window.PerfNetwork.setIfFilter) window.PerfNetwork.setIfFilter(s.netIfFilter || '');
      /* 2.2.14 批次 B：合计口径以宿主配置为唯一事实来源；老配置缺键回落 physical */
      const scope = s.netTotalScope === 'all' ? 'all' : 'physical';
      const scopeEl = document.getElementById('netTotalScopeSel');
      if (scopeEl) scopeEl.value = scope;
      if (window.PerfNetwork && window.PerfNetwork.setScope) window.PerfNetwork.setScope(scope);
      if (window.PerfNetwork && window.PerfNetwork.setAlertIf) {
        window.PerfNetwork.setAlertIf(s.netAlertIfMB || {});
      }
      /* 窗口与启动（2.2.2）：默认关闭，只有明确 true 才勾上 */
      const trayEl = document.getElementById('chkCloseToTray');
      if (trayEl) trayEl.checked = s.closeToTray === true;
      const autoEl = document.getElementById('chkAutoStart');
      if (autoEl) autoEl.checked = s.autoStart === true;

      /* 顺序不能反：先按 capture-options.json 渲染出勾选框，再套用配置里保存的 skip。
         反过来的话，新增或改名的采集项会拿到错误状态。 */
      const cap = msg.options || null;
      /* 指标字典（含「暂不可用」与原因）：报告与详细说明都从这里取，缺了也能跑 */
      if (msg.metrics) window.PerfMetricsDoc = msg.metrics;
      const note = $('.card-note');
      if (cap && cap.hint && note) note.dataset.i18n = cap.hint;
      renderCaptureOptions(cap ? cap.options : null, cap ? cap.presets : null, cap ? cap.groups : null);
      if (typeof s.skip === 'string') {
        const skip = expandSkip(s.skip);   // 旧配置的 gpu / mem 会展开成拆后的四个
        $$('.collect-grid input').forEach(el => { if (!el.disabled) el.checked = !skip.includes(el.dataset.skip); });
      }
      restorePresetState(s.preset || '', Number(s.warmup), s.customBase || 'standard');
      applyTheme(s.theme || 'system');
      if (s.language) { state.language = s.language; setLanguage(s.language); }
      if (window.PerfUpdate) window.PerfUpdate.init(s.updateCheck);
      if (window.PerfHotkeysUI) window.PerfHotkeysUI.apply(s.hotkeys);
      if (msg.procs) setProcs(msg.procs);
      /* 扩展中心状态随 init 下发；宿主侧是唯一事实来源，前端不再只靠本地镜像 */
      if (msg.extensions && window.PerfExtensionsUI) window.PerfExtensionsUI.apply(msg.extensions, msg.fpsSource);
      /* 2.3.0 · P3：系统日志检查配置（默认关闭） */
      if (window.PerfSysLogs && window.PerfSysLogs.apply) window.PerfSysLogs.apply(s.sysLogScan, s.sysLogAlert);
      applyTranslations();
      break;
    }
    case 'procs': setProcs(msg.procs || []); break;
    case 'status': setStatus(msg.text || ''); break;
    case 'exportable': {
      $('#btnExport').disabled = !msg.value;
      $('#btnExportPng').disabled = !msg.value;
      // 有报告才有「再采一次」的意义（否则等于普通开始）
      const rr = $('#btnRerun'); if (rr) rr.disabled = !msg.value;
      break;
    }
    case 'pngDone': {
      // 长图导出收尾：退出导出视图，图表按正常栅格重画
      document.documentElement.classList.remove('is-exporting');
      redrawCharts();
      break;
    }
    case 'progress': setProgress(msg.pct || 0); break;
    case 'log': addLog(msg.text || '', msg.cls || ''); break;
    case 'report': renderReport(msg.data); break;
    // 2.1.13 历史报告库：列表 / 详情 / 对比 / 删除结果
    case 'reports':
    case 'reportDetail':
    case 'reportCompare':
    case 'reportDeleted': if (window.PerfReports) window.PerfReports.handle(msg); break;
    case 'busy': setBusy(!!msg.value); if (window.PerfUpdate) window.PerfUpdate.busy(!!msg.value); break;
    case 'theme': applyTheme(msg.mode); break;
    case 'update': if (window.PerfUpdate) window.PerfUpdate.handle(msg); break;
    case 'metricSample': if (window.PerfRealtime) window.PerfRealtime.handle(msg); break;
    case 'metricsCaps': if (window.PerfRealtime) window.PerfRealtime.handle(msg); break;
    case 'overlayState': if (window.PerfRealtime) window.PerfRealtime.handle(msg); break;
    // 2.2.11 webhook：测试 / 事件发送结果（设置卡状态提示）
    case 'webhook': {
      const wn = document.getElementById('webhookNote');
      if (wn) {
        const ok = msg.ok === true;
        wn.textContent = ok ? t('settings.webhookOk', '已送达') : t('settings.webhookFail', '发送失败（详见日志）');
        wn.className = 'webhook-note ' + (ok ? 'is-ok' : 'is-bad');
      }
      break;
    }
    // 2.1.18 网络页：L1 接口总量口径的实时速率
    case 'netSample': if (window.PerfNetwork) window.PerfNetwork.handle(msg); break;
    case 'netCaps': if (window.PerfNetwork) window.PerfNetwork.handle(msg); break;
    case 'netTotals': if (window.PerfNetwork) window.PerfNetwork.handle(msg); break;
    case 'netAppUsage': if (window.PerfNetwork) window.PerfNetwork.handle(msg); break;
    case 'netDiag': if (window.PerfNetDiag) window.PerfNetDiag.handle(msg); break;
    /* 2.2.35 · P2：系统工具结果（tracert/pathping/rtt/pmtu/wlan） */
    case 'netDiagTool': if (window.PerfNetDiag) window.PerfNetDiag.handle(msg); break;
    /* 2.2.36 · P3：连接级 EStats（仅内存，界面可见不落盘） */
    case 'netDiagEStats': if (window.PerfNetDiag) window.PerfNetDiag.handle(msg); break;
    /* 2.2.37 · P4：iperf3 吞吐压测结果/状态 */
    case 'netDiagIperf': if (window.PerfNetDiag) window.PerfNetDiag.handle(msg); break;
    /* 2.3.0 · P3：系统日志独立扫描结果 */
    case 'sysEvents': if (window.PerfSysLogs) window.PerfSysLogs.handle(msg); break;
    case 'extensions': if (window.PerfExtensionsUI) window.PerfExtensionsUI.apply(msg.extensions, msg.fpsSource); break;
    case 'extensionState': if (window.PerfExtensionsUI) window.PerfExtensionsUI.state(msg); break;
    case 'extensionError': if (window.PerfExtensionsUI) window.PerfExtensionsUI.error(msg); break;
    case 'extensionProgress': if (window.PerfExtensionsUI) window.PerfExtensionsUI.progress(msg); break;
    /* 2.1.16 全局热键：宿主只通知「按了哪个键」，真正的开始/停止仍走界面同一条路径 */
    case 'hotkey': if (window.PerfHotkeyAction) window.PerfHotkeyAction(msg.action); break;
    case 'hotkeys': if (window.PerfHotkeysUI) window.PerfHotkeysUI.update(msg); break;
    // 2.1.8：手动导入——宿主弹完文件框后把选中的路径回传，前端据此发起导入
    case 'extensionPackagePicked': if (window.PerfExtensionsUI) window.PerfExtensionsUI.picked(msg); break;
    case 'extensionPackagePickCancelled': if (window.PerfExtensionsUI) window.PerfExtensionsUI.pickCancelled(msg); break;
    case 'fpsSource': if (window.PerfExtensionsUI) window.PerfExtensionsUI.apply(null, msg.source); break;
    case 'error': addLog('[错误] ' + msg.text, 'ln-warn'); setStatus(msg.text || '出错'); break;
    default: break;
  }
}

function setProcs(items) {
  state.procs = items || [];
  /* 进程列表变了：通知实时监控页刷新「目标进程」下拉（那边不直接读 state） */
  try { document.dispatchEvent(new CustomEvent('perf:procs', { detail: { procs: state.procs } })); } catch (e) { }
  if (!state.procs.length) {
    $('#procText').textContent = '（没有找到带窗口的进程）';
    return;
  }
  const keep = state.procs.find(p => p.pid === state.selectedPid);
  const pick = keep || state.procs.find(p => /^Endfield/i.test(p.name)) || state.procs[0];
  state.selectedPid = pick.pid;
  state.selectedName = pick.name;
  state.selectedText = pick.text;
  $('#procText').textContent = pick.text;
}

if (bridge) bridge.addEventListener('message', (e) => handleMessage(e.data));
