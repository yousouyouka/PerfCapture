'use strict';
/* 系统日志页（2.3.0 · P3）
   口径（内部资料\系统日志检查功能规划.md §6.3）：
   - 默认关闭：chkSysLogScan 未勾选时不发 scanSysLogs，结果区只显示引导文案；
   - 数据全部来自宿主 sysEvents 消息（ok/reason/scannedFrom/scannedTo/items/truncated）；
   - 读不到标 N/A + 原因，与「查到没事件」严格分开；
   - 筛选（级别 / 类别 / 时间）只作用于渲染层，宿主再次回推不重置用户已选条件；
   - 页面无定时器、不发任何网络请求；导出走 Blob 下载，不经过宿主、不落临时文件。 */
(function () {
  var RANGES = ['1h', '24h', '7d'];
  var REASON_KEYS = {
    logUnavailable: 'syslogs.reason.logUnavailable',
    queryFailed: 'syslogs.reason.queryFailed',
    disabled: 'syslogs.reason.disabled',
    invalidWindow: 'syslogs.reason.invalidWindow'
  };
  var state = {
    enabled: false,
    range: '24h',
    lastScanAt: '',
    busy: false,
    result: null,
    note: '',
    trayAlert: false,
    filter: { level: '', category: '', time: '' }
  };

  function $(id) { return document.getElementById(id); }
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }
  /* 文案走全局 t（i18n.js）；探针桩缺键时回退 fb，不让裸 key 见人 */
  function tx(k, fb) {
    try { var v = t(k, fb); return (v == null || v === k) ? fb : v; } catch (e) { return fb; }
  }
  function fill(tpl, params) {
    return String(tpl == null ? '' : tpl).replace(/\{(\w+)\}/g, function (m, k) {
      return (params && params[k] != null) ? String(params[k]) : m;
    });
  }
  function clearNode(node) {
    if (!node) return;
    while (node.firstChild) node.removeChild(node.firstChild);
  }
  function toggleCls(node, cls, on) {
    if (!node) return;
    if (node.classList && node.classList.toggle) { node.classList.toggle(cls, !!on); return; }
    var cur = String(node.className || '').split(/\s+/).filter(function (x) { return x; });
    var idx = cur.indexOf(cls);
    if (on && idx < 0) cur.push(cls);
    if (!on && idx >= 0) cur.splice(idx, 1);
    node.className = cur.join(' ');
  }
  function parseAt(s) {
    var m = /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})/.exec(String(s || ''));
    if (!m) return NaN;
    return new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]).getTime();
  }
  function sortItems(items) {
    var arr = Array.isArray(items) ? items.slice() : [];
    arr.sort(function (a, b) {
      var ta = parseAt(a && a.at), tb = parseAt(b && b.at);
      if (isNaN(ta) && isNaN(tb)) return 0;
      if (isNaN(ta)) return 1;
      if (isNaN(tb)) return -1;
      return tb - ta;
    });
    return arr;
  }
  function reasonText(reason) {
    var key = REASON_KEYS[String(reason || '')];
    return key ? tx(key, tx('syslogs.unknownReason', '未知原因')) : tx('syslogs.unknownReason', '未知原因');
  }
  function filtered() {
    var r = state.result;
    if (!r || r.ok !== true) return [];
    var items = sortItems(r.items || []);
    var f = state.filter;
    var end = parseAt(r.scannedTo);
    var cutoff = NaN;
    if (f.time === '1h' && !isNaN(end)) cutoff = end - 3600000;
    else if (f.time === '24h' && !isNaN(end)) cutoff = end - 86400000;
    return items.filter(function (it) {
      if (!it) return false;
      if (f.level && String(it.level || '') !== f.level) return false;
      if (f.category && String(it.category || '') !== f.category) return false;
      if (!isNaN(cutoff)) {
        var ts = parseAt(it.at);
        if (!isNaN(ts) && ts < cutoff) return false;
      }
      return true;
    });
  }
  function stamp() {
    var d = new Date();
    var p = function (n) { return n < 10 ? '0' + n : String(n); };
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
  }
  function download(name, text, mime) {
    try {
      var blob = new Blob([text], { type: mime });
      var url = URL.createObjectURL(blob);
      var a = document.createElement('a');
      a.href = url; a.download = name; a.style.display = 'none';
      document.body.appendChild(a);
      a.click();
      setTimeout(function () { try { a.remove(); URL.revokeObjectURL(url); } catch (e) { } }, 2000);
      return true;
    } catch (e) { return false; }
  }

  function buildExportText() {
    var r = state.result;
    if (!r) return '';
    var lines = [tx('syslogs.exportHeader', 'PerfCapture 系统日志扫描')];
    lines.push(fill(tx('syslogs.rangeShown', '扫描区间 {a} ~ {b}'), { a: r.scannedFrom || '—', b: r.scannedTo || '—' }));
    if (r.ok !== true) {
      lines.push('N/A — ' + reasonText(r.reason));
      return lines.join('\r\n') + '\r\n';
    }
    var items = sortItems(r.items || []);
    if (!items.length) {
      lines.push(tx('syslogs.none', '该时间范围内未记录到相关事件'));
      return lines.join('\r\n') + '\r\n';
    }
    for (var i = 0; i < items.length; i++) {
      var it = items[i] || {};
      var title = tx(it.i18nKey || '', '') || String(it.title || '');
      var n = Number(it.count) || 1;
      lines.push([String(it.at || ''), String(it.level || ''), String(it.category || ''), title, 'x' + n, String(it.explain || '')].join(' | '));
    }
    if (r.truncated) lines.push(tx('syslogs.truncated', '日志较多，仅显示最近记录'));
    return lines.join('\r\n') + '\r\n';
  }

  function renderRow(it) {
    var d = el('details', 'syslogs-row is-' + String(it.level || 'info'));
    var s = el('summary', 'syslogs-row-head');
    s.appendChild(el('span', 'syslogs-row-time', String(it.at || '')));
    s.appendChild(el('span', 'syslogs-row-title', tx(it.i18nKey || '', '') || String(it.title || '')));
    s.appendChild(el('span', 'syslogs-row-cat', tx('syslogs.cat.' + String(it.category || ''), String(it.category || ''))));
    s.appendChild(el('span', 'syslogs-row-level', tx('syslogs.level.' + String(it.level || 'info'), String(it.level || 'info'))));
    var n = Number(it.count) || 1;
    if (n > 1) s.appendChild(el('span', 'syslogs-row-count', fill(tx('syslogs.times', '{n} 次'), { n: String(n) })));
    d.appendChild(s);
    var body = el('div', 'syslogs-row-body');
    var what = el('div', 'syslogs-row-line');
    what.appendChild(el('span', 'syslogs-row-label', tx('syslogs.what', '可能含义')));
    what.appendChild(el('span', 'syslogs-row-text', String(it.explain || '')));
    body.appendChild(what);
    var how = tx(String(it.i18nKey || '').replace(/\.title$/, '.how'), '');
    if (how) {
      var howLine = el('div', 'syslogs-row-line');
      howLine.appendChild(el('span', 'syslogs-row-label', tx('syslogs.how', '建议做什么')));
      howLine.appendChild(el('span', 'syslogs-row-text', how));
      body.appendChild(howLine);
    }
    d.appendChild(body);
    return d;
  }

  function showEmpty(main, sub) {
    var box = $('sysLogEmpty');
    if (!box) return;
    box.hidden = false;
    var m = $('sysLogEmptyMain'); if (m) m.textContent = main || '';
    var s = $('sysLogEmptySub');
    if (s) { s.textContent = sub || ''; s.hidden = !sub; }
  }
  function paintRange() {
    var box = $('sysLogRange');
    if (!box) return;
    var list = box.children || [];
    for (var i = 0; i < list.length; i++) {
      var b = list[i];
      var v = (b.dataset && b.dataset.range != null) ? b.dataset.range : (b.getAttribute ? b.getAttribute('data-range') : '');
      var on = String(v) === String(state.range);
      toggleCls(b, 'is-on', on);
      if (b.setAttribute) b.setAttribute('aria-pressed', on ? 'true' : 'false');
    }
  }
  function paintSeg(id, attr, val) {
    var box = $(id);
    if (!box) return;
    var list = box.children || [];
    for (var i = 0; i < list.length; i++) {
      var b = list[i];
      var v = (b.dataset && b.dataset[attr] != null) ? b.dataset[attr] : (b.getAttribute ? b.getAttribute('data-' + attr) : '');
      var on = String(v) === String(val);
      toggleCls(b, 'is-on', on);
      if (b.setAttribute) b.setAttribute('aria-pressed', on ? 'true' : 'false');
    }
  }

  function render() {
    var cb = $('chkSysLogScan');
    if (cb) cb.checked = !!state.enabled;
    var trayCb = $('chkSysLogTrayAlert');
    if (trayCb) trayCb.checked = !!state.trayAlert;
    paintRange();
    paintSeg('sysLogLevel', 'level', state.filter.level);
    paintSeg('sysLogCat', 'cat', state.filter.category);
    paintSeg('sysLogTime', 'time', state.filter.time);

    var scanBtn = $('sysLogScanBtn'), expBtn = $('sysLogExportBtn');
    var filters = $('sysLogFilters'), list = $('sysLogList'), empty = $('sysLogEmpty');
    var pill = $('sysLogState'), statusEl = $('sysLogStatus');
    var parts = [];
    clearNode(list);

    if (!state.enabled) {
      if (scanBtn) scanBtn.disabled = true;
      if (expBtn) expBtn.disabled = true;
      if (filters) filters.hidden = true;
      if (pill) pill.textContent = tx('syslogs.offMain', '系统日志检查未启用');
      showEmpty(tx('syslogs.offMain', '系统日志检查未启用'), tx('syslogs.offSub', ''));
      if (state.lastScanAt) parts.push(fill(tx('syslogs.lastScan', '上次扫描 {at}'), { at: state.lastScanAt }));
      if (state.note) parts.push(state.note);
      if (statusEl) statusEl.textContent = parts.join(' · ');
      return;
    }
    if (scanBtn) scanBtn.disabled = !!state.busy;
    var r = state.result;
    if (state.busy) {
      if (expBtn) expBtn.disabled = true;
      if (pill) pill.textContent = tx('syslogs.scanning', '正在扫描…');
      parts.push(tx('syslogs.scanning', '正在扫描…'));
      if (statusEl) statusEl.textContent = parts.join(' · ');
      if (!r) showEmpty(tx('syslogs.scanning', '正在扫描…'), '');
      return;
    }
    if (!r) {
      if (expBtn) expBtn.disabled = true;
      if (filters) filters.hidden = true;
      if (pill) pill.textContent = tx('syslogs.notScanned', '还没有扫描结果');
      showEmpty(tx('syslogs.notScanned', '还没有扫描结果'), tx('syslogs.notScannedSub', '选择时间范围后点「立即扫描」'));
      if (state.lastScanAt) parts.push(fill(tx('syslogs.lastScan', '上次扫描 {at}'), { at: state.lastScanAt }));
      if (state.note) parts.push(state.note);
      if (statusEl) statusEl.textContent = parts.join(' · ');
      return;
    }
    if (r.scannedFrom || r.scannedTo) {
      parts.push(fill(tx('syslogs.rangeShown', '扫描区间 {a} ~ {b}'), { a: r.scannedFrom || '—', b: r.scannedTo || '—' }));
    }
    if (r.ok !== true) {
      if (expBtn) expBtn.disabled = true;
      if (filters) filters.hidden = true;
      if (pill) pill.textContent = 'N/A';
      showEmpty('N/A —— ' + reasonText(r.reason), '');
      if (r.truncated) parts.push(tx('syslogs.truncated', '日志较多，仅显示最近记录'));
      if (state.lastScanAt) parts.push(fill(tx('syslogs.lastScan', '上次扫描 {at}'), { at: state.lastScanAt }));
      if (state.note) parts.push(state.note);
      if (statusEl) statusEl.textContent = parts.join(' · ');
      return;
    }
    var all = sortItems(r.items || []);
    if (!all.length) {
      if (expBtn) expBtn.disabled = true;
      if (filters) filters.hidden = true;
      if (pill) pill.textContent = fill(tx('syslogs.shown', '显示 {n} / {total} 条'), { n: '0', total: '0' });
      showEmpty(tx('syslogs.none', '该时间范围内未记录到相关事件'), '');
      if (state.lastScanAt) parts.push(fill(tx('syslogs.lastScan', '上次扫描 {at}'), { at: state.lastScanAt }));
      if (state.note) parts.push(state.note);
      if (statusEl) statusEl.textContent = parts.join(' · ');
      return;
    }
    if (filters) filters.hidden = false;
    if (expBtn) expBtn.disabled = false;
    var rows = filtered();
    if (pill) pill.textContent = fill(tx('syslogs.shown', '显示 {n} / {total} 条'), { n: String(rows.length), total: String(all.length) });
    if (!rows.length) {
      showEmpty(tx('syslogs.noneFilter', '没有符合筛选条件的事件'), '');
    } else {
      if (empty) empty.hidden = true;
      for (var i = 0; i < rows.length; i++) {
        if (list) list.appendChild(renderRow(rows[i]));
      }
    }
    parts.push(fill(tx('syslogs.shown', '显示 {n} / {total} 条'), { n: String(rows.length), total: String(all.length) }));
    if (r.truncated) parts.push(tx('syslogs.truncated', '日志较多，仅显示最近记录'));
    if (state.lastScanAt) parts.push(fill(tx('syslogs.lastScan', '上次扫描 {at}'), { at: state.lastScanAt }));
    if (state.note) parts.push(state.note);
    if (statusEl) statusEl.textContent = parts.join(' · ');
  }

  function persist() {
    try {
      if (typeof send === 'function') {
        send({ cmd: 'saveSettings', settings: { sysLogScan: { enabled: !!state.enabled, range: state.range } } });
      }
    } catch (e) { }
  }

  function persistAlert() {
    try {
      if (typeof send === 'function') {
        send({ cmd: 'saveSettings', settings: { sysLogAlert: { tray: !!state.trayAlert } } });
      }
    } catch (e) { }
  }

  function apply(cfg, alertCfg) {
    var c = cfg || {};
    state.enabled = c.enabled === true;
    state.range = RANGES.indexOf(c.range) >= 0 ? c.range : '24h';
    state.lastScanAt = (typeof c.lastScanAt === 'string') ? c.lastScanAt : '';
    state.busy = false;
    state.result = null;
    state.note = '';
    state.trayAlert = !!(alertCfg && alertCfg.tray === true);
    state.filter = { level: '', category: '', time: '' };
    render();
  }

  function handle(msg) {
    if (!msg || msg.type !== 'sysEvents') return;
    if (msg.busy === true) { state.busy = true; state.note = ''; render(); return; }
    state.busy = false;
    state.result = {
      ok: msg.ok === true,
      reason: String(msg.reason || ''),
      scannedFrom: String(msg.scannedFrom || ''),
      scannedTo: String(msg.scannedTo || ''),
      items: Array.isArray(msg.items) ? msg.items.slice() : [],
      truncated: msg.truncated === true,
      source: String(msg.source || 'winevent')
    };
    if (typeof msg.lastScanAt === 'string' && msg.lastScanAt) state.lastScanAt = msg.lastScanAt;
    if (msg.range && RANGES.indexOf(msg.range) >= 0) state.range = msg.range;
    state.note = '';
    /* 筛选条件不重置（与网络页同一纪律：回推只更新数据） */
    render();
  }

  function scan() {
    if (!state.enabled) { state.note = ''; render(); return false; }
    if (state.busy) return false;
    state.busy = true;
    state.note = '';
    render();
    try {
      if (typeof send === 'function') send({ cmd: 'scanSysLogs', range: state.range });
    } catch (e) {
      state.busy = false;
      render();
      return false;
    }
    return true;
  }

  function doExport(sink) {
    if (!state.enabled || !state.result) {
      state.note = tx('syslogs.exportEmpty', '暂无可导出的结果');
      render();
      return false;
    }
    var text = buildExportText();
    if (!text) {
      state.note = tx('syslogs.exportEmpty', '暂无可导出的结果');
      render();
      return false;
    }
    var r = state.result;
    var count = (r.ok === true) ? (r.items || []).length : 0;
    var write = (typeof sink === 'function') ? sink : download;
    var ok = write('PerfCapture-syslogs-' + stamp() + '.txt', '\ufeff' + text, 'text/plain;charset=utf-8');
    if (!ok) {
      state.note = tx('syslogs.exportFail', '导出失败，请重试');
      render();
      return false;
    }
    state.note = fill(tx('syslogs.exportDone', '已导出 {n} 条'), { n: String(count) });
    render();
    return true;
  }

  /* ---- 事件绑定（DOM 在脚本之前已就绪） ---- */
  function bindSeg(id, attr, onPick) {
    var box = $(id);
    if (!box) return;
    var list = box.children || [];
    for (var i = 0; i < list.length; i++) {
      (function (b) {
        if (!b || !b.addEventListener) return;
        b.addEventListener('click', function () {
          var v = (b.dataset && b.dataset[attr] != null) ? b.dataset[attr] : (b.getAttribute ? b.getAttribute('data-' + attr) : '');
          onPick(String(v == null ? '' : v));
        });
      })(list[i]);
    }
  }
  (function bind() {
    var cb = $('chkSysLogScan');
    if (cb && cb.addEventListener) {
      cb.addEventListener('change', function () {
        state.enabled = !!cb.checked;
        state.note = '';
        if (!state.enabled) {
          state.result = null;
          state.busy = false;
          state.filter = { level: '', category: '', time: '' };
        }
        persist();
        render();
      });
    }
    var trayCb = $('chkSysLogTrayAlert');
    if (trayCb && trayCb.addEventListener) {
      trayCb.addEventListener('change', function () {
        state.trayAlert = !!trayCb.checked;
        state.note = '';
        persistAlert();
        render();
      });
    }
    bindSeg('sysLogRange', 'range', function (v) {
      if (RANGES.indexOf(v) < 0) return;
      state.range = v;
      state.note = '';
      persist();
      paintRange();
    });
    bindSeg('sysLogLevel', 'level', function (v) {
      state.filter.level = v; state.note = ''; render();
    });
    bindSeg('sysLogCat', 'cat', function (v) {
      state.filter.category = v; state.note = ''; render();
    });
    bindSeg('sysLogTime', 'time', function (v) {
      state.filter.time = v; state.note = ''; render();
    });
    var scanBtn = $('sysLogScanBtn');
    if (scanBtn && scanBtn.addEventListener) scanBtn.addEventListener('click', function () { scan(); });
    var expBtn = $('sysLogExportBtn');
    if (expBtn && expBtn.addEventListener) expBtn.addEventListener('click', function () { doExport(); });
  })();

  render();

  window.PerfSysLogs = {
    apply: apply, handle: handle, refresh: render, scan: scan, doExport: doExport,
    buildExportText: buildExportText, filtered: filtered, state: state
  };
})();
