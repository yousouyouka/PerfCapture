'use strict';
/* 系统日志页 UI 探针（2.3.0 · P3）：不依赖宿主，用迷你 DOM 桩驱动 syslogs.js。
   断言：默认关闭不发命令、开关/范围持久化、扫描忙态、四种状态（N/A / 空 / 有事件 / 筛选无匹配）、
   筛选不因二次回推重置、展开行含解释与建议、导出文本、页面无定时器与网络请求。 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

let pass = 0, fail = 0;
function ok(cond, name, extra) {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name + (extra ? ' —— ' + extra : '')); }
}

/* ---- 迷你 DOM 桩 ---- */
class FakeEl {
  constructor(tag) {
    this.tagName = tag; this.children = []; this.className = '';
    this._text = ''; this.dataset = {}; this.attrs = {};
    this.hidden = false; this.disabled = false; this.checked = false;
    this.parentNode = null; this.style = {}; this._listeners = {};
    const self = this;
    this.classList = {
      toggle: function (cls, on) {
        const cur = String(self.className || '').split(/\s+/).filter(function (x) { return x; });
        const i = cur.indexOf(cls);
        if (on && i < 0) cur.push(cls);
        if (!on && i >= 0) cur.splice(i, 1);
        self.className = cur.join(' ');
      },
      contains: function (cls) { return String(self.className || '').split(/\s+/).indexOf(cls) >= 0; }
    };
  }
  appendChild(c) { c.parentNode = this; this.children.push(c); return c; }
  addEventListener(type, fn) { (this._listeners[type] = this._listeners[type] || []).push(fn); }
  fire(type) { (this._listeners[type] || []).forEach(function (fn) { fn({ currentTarget: this, target: this }); }, this); }
  click() { this.fire('click'); }
  querySelectorAll() { return []; }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k]; }
  remove() {
    if (this.parentNode) {
      const i = this.parentNode.children.indexOf(this);
      if (i >= 0) this.parentNode.children.splice(i, 1);
    }
  }
  removeChild(c) {
    const i = this.children.indexOf(c);
    if (i >= 0) this.children.splice(i, 1);
    c.parentNode = null;
    return c;
  }
  get firstChild() { return this.children.length ? this.children[0] : null; }
}

function mkSeg(id, attr, values) {
  const box = new FakeEl('div');
  box.id = id;
  values.forEach(function (v, i) {
    const b = new FakeEl('button');
    b.dataset[attr === 'cat' ? 'cat' : attr] = v;
    if (i === 0) b.className = 'syslogs-seg-btn is-on';
    else b.className = 'syslogs-seg-btn';
    box.appendChild(b);
  });
  return box;
}
function allText(node) {
  let s = node && node._text ? node._text : '';
  (node && node.children || []).forEach(function (c) {
    const t = allText(c);
    if (t) s += (s ? ' ' : '') + t;
  });
  return s;
}
function findRow(list, title) {
  return (list.children || []).find(function (r) { return allText(r).indexOf(title) >= 0; });
}

const ids = {};
['sysLogState', 'sysLogScanBtn', 'sysLogExportBtn', 'sysLogStatus', 'sysLogFilters',
 'sysLogList', 'sysLogEmpty', 'sysLogEmptyMain', 'sysLogEmptySub', 'chkSysLogScan', 'chkSysLogTrayAlert'].forEach(function (id) {
  ids[id] = new FakeEl('div');
});
ids.chkSysLogScan.checked = false;
ids.sysLogFilters.hidden = true;
ids.sysLogEmpty.hidden = false;
ids.sysLogRange = mkSeg('sysLogRange', 'range', ['1h', '24h', '7d']);
ids.sysLogLevel = mkSeg('sysLogLevel', 'level', ['', 'error', 'warn', 'info']);
ids.sysLogCat = mkSeg('sysLogCat', 'cat', ['', 'hardware', 'power', 'crash', 'gpu', 'cpu', 'disk']);
ids.sysLogTime = mkSeg('sysLogTime', 'time', ['', '1h', '24h']);
Object.keys(ids).forEach(function (k) { if (ids[k].id == null) ids[k].id = k; });

const bodyEl = new FakeEl('body');
const dest = new FakeEl('body');
const documentStub = {
  getElementById: function (id) { return ids[id] || null; },
  createElement: function (tag) { return new FakeEl(tag); },
  body: bodyEl
};

const I18N_MAP = {
  'sysEvent.hardware.title': '硬件错误',
  'sysEvent.hardware.how': '建议：更新显卡与主板驱动',
  'sysEvent.diskError.title': '磁盘错误',
  'sysEvent.diskError.how': '建议：先备份重要数据',
  'sysEvent.powerChange.title': '电源状态变化',
  'sysEvent.powerChange.how': '建议：确认是否拔插电源',
  'syslogs.offSub': '开启后可以手动扫描近 1 小时 / 24 小时 / 7 天的系统事件',
  'syslogs.reason.logUnavailable': 'Windows 系统日志读不到',
  'syslogs.unknownReason': '未知原因'
};
const sent = [];
const ctx = {
  document: documentStub,
  window: {},
  Blob: function (parts, opts) { this.parts = parts; this.opts = opts; },
  URL: { createObjectURL: function () { return 'blob:x'; }, revokeObjectURL: function () { } },
  setTimeout: function () { },
  send: function (m) { sent.push(m); },
  t: function (k, fb) { return Object.prototype.hasOwnProperty.call(I18N_MAP, k) ? I18N_MAP[k] : (fb != null ? fb : k); },
  console: console
};
vm.createContext(ctx);
const src = fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'syslogs.js'), 'utf8');
vm.runInContext(src, ctx, { filename: 'syslogs.js' });
const P = ctx.window.PerfSysLogs;

ok(!!P, 'window.PerfSysLogs 已暴露');
ok(!/setInterval\s*\(/.test(src), 'syslogs.js 不建定时器');
ok(!/XMLHttpRequest|fetch\s*\(/.test(src), 'syslogs.js 不发任何网络请求');

/* ---- 1. 默认关闭 ---- */
ok(P.state.enabled === false, '默认关闭（enabled=false）');
ok(ids.chkSysLogScan.checked === false, '开关默认未勾选');
ok(ids.sysLogScanBtn.disabled === true, '未启用时「立即扫描」按钮禁用');
ok(ids.sysLogEmptyMain.textContent.indexOf('未启用') >= 0, '未启用时结果区显示引导文案', ids.sysLogEmptyMain.textContent);
ok(ids.sysLogFilters.hidden === true, '未启用时筛选条隐藏');
const rangeBtns = ids.sysLogRange.children;
ok(rangeBtns[1].className.indexOf('is-on') >= 0 && rangeBtns[0].className.indexOf('is-on') < 0, '默认范围高亮 24 小时');
ok(P.scan() === false && sent.length === 0, '未启用时点扫描不发任何命令');

/* ---- 2. 开启：通知宿主持久化 ---- */
ids.chkSysLogScan.checked = true;
ids.chkSysLogScan.fire('change');
const sv1 = sent[sent.length - 1];
ok(sv1 && sv1.cmd === 'saveSettings' && sv1.settings.sysLogScan.enabled === true && sv1.settings.sysLogScan.range === '24h',
  '开启后发 saveSettings 写入 enabled 与 range', JSON.stringify(sv1));
ok(ids.sysLogScanBtn.disabled === false, '开启后扫描按钮可用');
ok(ids.sysLogEmptyMain.textContent.indexOf('还没有扫描结果') >= 0, '开启后显示「还没有扫描结果」引导');
ok(ids.sysLogEmptySub.textContent.length > 0, '引导有副文说明');

/* ---- 3. 范围切换 ---- */
rangeBtns[2].fire('click');
ok(P.state.range === '7d', '点「7 天」切换范围');
ok(rangeBtns[2].className.indexOf('is-on') >= 0 && rangeBtns[1].className.indexOf('is-on') < 0, '范围 chip 高亮跟随切换');
const sv2 = sent[sent.length - 1];
ok(sv2 && sv2.cmd === 'saveSettings' && sv2.settings.sysLogScan.range === '7d', '切换范围持久化到配置');

/* ---- 4. 扫描：发命令 + 页内忙态 ---- */
ok(P.scan() === true, 'scan() 返回 true');
const sc = sent[sent.length - 1];
ok(sc && sc.cmd === 'scanSysLogs' && sc.range === '7d', '发出 scanSysLogs 且带当前范围', JSON.stringify(sc));
ok(ids.sysLogScanBtn.disabled === true, '扫描中按钮禁用（页内忙态，不动全局 busy）');
ok(ids.sysLogStatus.textContent.indexOf('正在扫描') >= 0, '扫描中状态行提示');

/* ---- 5. 不可读：N/A + 原因，不是空列表 ---- */
P.handle({ type: 'sysEvents', ok: false, reason: 'logUnavailable', scannedFrom: '2026-12-18 11:00:00', scannedTo: '2026-12-19 11:00:00', items: [], truncated: false, source: 'winevent', range: '7d', lastScanAt: '2026-12-19 11:00:00', busy: false });
ok(ids.sysLogScanBtn.disabled === false, '回推后扫描按钮复位');
ok(ids.sysLogState.textContent === 'N/A', '不可读状态徽标显示 N/A');
ok(ids.sysLogEmptyMain.textContent.indexOf('N/A') >= 0 && ids.sysLogEmptyMain.textContent.indexOf('读不到') >= 0,
  '不可读显示 N/A —— 原因', ids.sysLogEmptyMain.textContent);
ok(ids.sysLogFilters.hidden === true, '不可读时筛选条隐藏');
ok(ids.sysLogExportBtn.disabled === true, '不可读时导出按钮禁用');
let exportText = P.buildExportText();
ok(exportText.indexOf('N/A') >= 0 && exportText.indexOf('读不到') >= 0, '不可读时导出文本含 N/A 状态行（不导空文件）');

/* ---- 6. 查到没事件：明确「未记录到」，不是 N/A ---- */
P.handle({ type: 'sysEvents', ok: true, reason: '', scannedFrom: '2026-12-18 11:00:00', scannedTo: '2026-12-19 11:00:00', items: [], truncated: false, source: 'winevent', range: '7d', lastScanAt: '2026-12-19 11:00:00', busy: false });
ok(ids.sysLogEmptyMain.textContent.indexOf('未记录到相关事件') >= 0, '查到没事件显示「未记录到相关事件」', ids.sysLogEmptyMain.textContent);
ok(ids.sysLogState.textContent.indexOf('0') >= 0, '空结果徽标显示 0 条');
ok(ids.sysLogExportBtn.disabled === true, '空结果导出禁用');

/* ---- 7. 有事件：渲染、排序、聚合次数、解释与建议 ---- */
const MSG = {
  type: 'sysEvents', ok: true, reason: '', scannedFrom: '2026-12-18 11:00:00', scannedTo: '2026-12-19 11:00:00',
  truncated: true, source: 'winevent', range: '7d', lastScanAt: '2026-12-19 11:00:00', busy: false,
  items: [
    { at: '2026-12-19 10:00:00', source: 'winevent:system', log: 'System', provider: 'Microsoft-Windows-WHEA-Logger', id: 17,
      level: 'error', category: 'hardware', title: '硬件错误', i18nKey: 'sysEvent.hardware.title', explain: '硬件报告了错误，可能与供电有关', evidence: '', count: 2, firstAt: '2026-12-19 10:00:00', lastAt: '2026-12-19 10:02:00' },
    { at: '2026-12-18 09:00:00', source: 'winevent:system', log: 'System', provider: 'Disk', id: 7,
      level: 'warn', category: 'disk', title: '磁盘错误', i18nKey: 'sysEvent.diskError.title', explain: '磁盘读写报错', evidence: '', count: 1, firstAt: '2026-12-18 09:00:00', lastAt: '2026-12-18 09:00:00' },
    { at: '2026-12-19 10:50:00', source: 'winevent:system', log: 'System', provider: 'Microsoft-Windows-Kernel-Power', id: 105,
      level: 'info', category: 'power', title: '电源状态变化', i18nKey: 'sysEvent.powerChange.title', explain: '电源状态变了', evidence: '', count: 1, firstAt: '2026-12-19 10:50:00', lastAt: '2026-12-19 10:50:00' }
  ]
};
P.handle(MSG);
ok(ids.sysLogList.children.length === 3, '三条事件渲染三行', '实际 ' + ids.sysLogList.children.length);
ok(ids.sysLogFilters.hidden === false, '有事件时筛选条显示');
ok(ids.sysLogExportBtn.disabled === false, '有结果时导出可用');
const firstRow = ids.sysLogList.children[0];
ok(allText(firstRow).indexOf('电源状态变化') >= 0, '按时间倒序：最新的电源事件排第一', allText(firstRow));
const hwRow = findRow(ids.sysLogList, '硬件错误');
ok(!!hwRow, '找到硬件错误行');
ok(allText(hwRow).indexOf('2 次') >= 0, '聚合次数显示「2 次」', allText(hwRow));
ok(allText(hwRow).indexOf('硬件报告了错误') >= 0, '展开内容含可能含义', allText(hwRow));
ok(allText(hwRow).indexOf('建议：更新显卡与主板驱动') >= 0, '展开内容含建议做什么（i18n .how）', allText(hwRow));
ok(allText(hwRow).indexOf('sysEvent.') < 0, '不出现裸 i18n key');
ok(ids.sysLogStatus.textContent.indexOf('扫描区间') >= 0 && ids.sysLogStatus.textContent.indexOf('日志较多') >= 0 && ids.sysLogStatus.textContent.indexOf('上次扫描') >= 0,
  '状态行含扫描区间、截断提示与上次扫描时间', ids.sysLogStatus.textContent);

/* ---- 8. 筛选：级别 / 类别 / 时间，只作用渲染层 ---- */
function clickBtn(box, attr, val) {
  const b = (box.children || []).find(function (x) { return String(x.dataset[attr]) === val; });
  if (b) b.fire('click');
  return !!b;
}
clickBtn(ids.sysLogLevel, 'level', 'error');
ok(ids.sysLogList.children.length === 1 && allText(ids.sysLogList.children[0]).indexOf('硬件错误') >= 0, '按级别筛选：只剩错误级别 1 行');
ok(ids.sysLogState.textContent.indexOf('1 / 3') >= 0, '徽标显示筛选后数量 1 / 3', ids.sysLogState.textContent);
clickBtn(ids.sysLogLevel, 'level', '');
clickBtn(ids.sysLogCat, 'cat', 'disk');
ok(ids.sysLogList.children.length === 1 && allText(ids.sysLogList.children[0]).indexOf('磁盘错误') >= 0, '按类别筛选：只剩磁盘 1 行');
clickBtn(ids.sysLogCat, 'cat', '');
clickBtn(ids.sysLogTime, 'time', '1h');
ok(ids.sysLogList.children.length === 2, '时间筛选 1 小时内：排除前一天 09:00 的磁盘事件（剩 2 行）', '实际 ' + ids.sysLogList.children.length);
ok(allText(ids.sysLogList).indexOf('磁盘错误') < 0, '时间筛选后旧事件不显示');
clickBtn(ids.sysLogTime, 'time', '');
P.handle(MSG);
ok(ids.sysLogList.children.length === 3, '再次回推恢复全部 3 行');
clickBtn(ids.sysLogLevel, 'level', 'error');
P.handle(MSG);
ok(ids.sysLogList.children.length === 1 && ids.sysLogLevel.children[1].className.indexOf('is-on') >= 0,
  '再次回推不重置用户已选筛选（级别仍为错误）');
clickBtn(ids.sysLogCat, 'cat', 'disk');
ok(ids.sysLogEmpty.hidden === false && ids.sysLogEmptyMain.textContent.indexOf('没有符合筛选条件') >= 0,
  '筛选无匹配时显示「没有符合筛选条件的事件」');
ok(ids.sysLogList.children.length === 0, '筛选无匹配时列表为空');
ok(ids.sysLogExportBtn.disabled === false, '筛选无匹配不影响导出可用（结果仍在）');
clickBtn(ids.sysLogLevel, 'level', '');
clickBtn(ids.sysLogCat, 'cat', '');

/* ---- 9. 导出：Blob 文本 + 计数提示 ---- */
let sinkArgs = null;
const expOk = P.doExport(function (name, text, mime) { sinkArgs = { name: name, text: text, mime: mime }; return true; });
ok(expOk === true, 'doExport() 返回 true');
ok(!!sinkArgs && /^PerfCapture-syslogs-\d{4}-\d{2}-\d{2}\.txt$/.test(sinkArgs.name), '导出文件名格式正确', sinkArgs && sinkArgs.name);
ok(!!sinkArgs && sinkArgs.text.charCodeAt(0) === 0xFEFF, '导出文本带 UTF-8 BOM（Excel/记事本中文不乱码）');
ok(!!sinkArgs && sinkArgs.text.indexOf('PerfCapture 系统日志扫描') >= 0 && sinkArgs.text.indexOf('硬件错误') >= 0 && sinkArgs.text.indexOf('x2') >= 0 && sinkArgs.text.indexOf('硬件报告了错误') >= 0,
  '导出文本含标题、事件、聚合次数与解释');
ok(!!sinkArgs && sinkArgs.text.indexOf('日志较多') >= 0, '导出文本含截断提示');
ok(ids.sysLogStatus.textContent.indexOf('已导出 3 条') >= 0, '导出后状态行提示数量', ids.sysLogStatus.textContent);
const expFail = P.doExport(function () { return false; });
ok(expFail === false && ids.sysLogStatus.textContent.indexOf('导出失败') >= 0, '写入失败时返回 false 并提示');

/* ---- 10. 关闭：清结果、回到引导、不扫描 ---- */
ids.chkSysLogScan.checked = false;
ids.chkSysLogScan.fire('change');
ok(P.state.enabled === false && P.state.result === null, '关闭后清空结果');
ok(ids.sysLogScanBtn.disabled === true && ids.sysLogExportBtn.disabled === true, '关闭后扫描与导出均禁用');
ok(ids.sysLogEmptyMain.textContent.indexOf('未启用') >= 0, '关闭后回到引导文案');
const sv3 = sent[sent.length - 1];
ok(sv3.cmd === 'saveSettings' && sv3.settings.sysLogScan.enabled === false, '关闭状态写入配置');

/* ---- 11. 宿主 init 回填 ---- */
P.apply({ enabled: true, range: '1h', lastScanAt: '2026-12-19 09:00:00' });
ok(P.state.enabled === true && P.state.range === '1h', 'apply() 回填开关与范围');
ok(ids.chkSysLogScan.checked === true && ids.sysLogRange.children[0].className.indexOf('is-on') >= 0, 'apply() 后开关与范围 chip 同步');
ok(ids.sysLogStatus.textContent.indexOf('上次扫描 2026-12-19 09:00:00') >= 0, 'apply() 后显示上次扫描时间', ids.sysLogStatus.textContent);
P.apply({ enabled: false, range: 'bogus' });
ok(P.state.range === '24h', '非法范围回退 24h');

/* ---- 12. P4 联动：托盘提醒开关（默认关 + init 回填 + 持久化） ---- */
ok(P.state.trayAlert === false && ids.chkSysLogTrayAlert.checked === false, '托盘提醒开关默认关闭');
ids.chkSysLogTrayAlert.checked = true;
ids.chkSysLogTrayAlert.fire('change');
const alMsg = sent[sent.length - 1];
ok(!!alMsg && alMsg.cmd === 'saveSettings' && alMsg.settings.sysLogAlert && alMsg.settings.sysLogAlert.tray === true,
  '勾选托盘提醒写入 sysLogAlert.tray=true', JSON.stringify(alMsg));
ok(P.state.trayAlert === true, '托盘提醒状态同步为 true');
P.apply({ enabled: true, range: '24h' }, { tray: true });
ok(P.state.trayAlert === true && ids.chkSysLogTrayAlert.checked === true, 'apply(scan, alert) 回填托盘提醒开');
P.apply({ enabled: false });
ok(P.state.trayAlert === false && ids.chkSysLogTrayAlert.checked === false, '老配置缺 sysLogAlert 时按关闭处理');

console.log('\n== 系统日志页 UI 探针：通过 ' + pass + ' 项，失败 ' + fail + ' 项 ==');
if (fail > 0) process.exit(1);
