'use strict';
/* 网络页 DOM 探针（2.1.18）：不依赖宿主，喂构造样本验证渲染与启停消息。
   断言目标：消息形状、每接口卡片/曲线/累计、合计口径（只算物理）、
   计数器回退不造数、接口消失清行、启停命令、语言刷新。 */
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
    this.hidden = false; this.parentNode = null; this.style = {};
  }
  appendChild(c) { c.parentNode = this; this.children.push(c); return c; }
  addEventListener() { }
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
  querySelector(sel) {
    const m = sel.startsWith('.');
    const want = m ? sel.slice(1) : null;
    for (const c of this.children) {
      if (m && String(c.className).split(' ').indexOf(want) >= 0) return c;
    }
    return null;
  }
}
const ids = {};
['netState', 'netStateText', 'netTotalRecv', 'netTotalSent', 'netTotalAcc', 'netTotalScope', 'netIfs', 'netEmpty',
 'netToday', 'netRange', 'netRangeSub', 'netRangeBtn', 'netCal', 'netCalTitle', 'netCalWeek', 'netCalGrid',
 'netCalQuick', 'netCalTip', 'netCalCancel', 'netCalPrev', 'netCalNext',
 'netIfFilter', 'netIfSub',
 'netBarsDays', 'netBarsMonths', 'netHistEmpty',
 'netPktmon', 'netPktmonCmd1', 'netPktmonCmd2', 'netPktmonCmd3', 'netPktmonCmd4', 'netPktmonNote',
 'netExportCsv', 'netExportJson', 'netExportNote',
 'netAlertIfRows', 'netAlertReset', 'netAlertResetNote',
 'netConnBody', 'netConnEmpty', 'netConnHint', 'netConnSearch', 'netConnProto', 'netConnSvc', 'netConnNoMatch'].forEach((id) => { ids[id] = new FakeEl('div'); });
const pageEl = new FakeEl('section');
pageEl.hidden = true;

const documentStub = {
  getElementById: (id) => ids[id] || null,
  createElement: (tag) => new FakeEl(tag),
  createElementNS: (ns, tag) => new FakeEl(tag),
  querySelector: (sel) => (sel === '.page[data-page="network"]' ? pageEl : null),
};

const sent = [];
const ctx = {
  document: documentStub,
  window: {},
  MutationObserver: function (cb) { ctx.__lastObserverCb = cb; this.observe = function () { }; },
  send: (m) => sent.push(m),
  t: (k, fb) => (fb != null ? fb : k),
  fmtBytes: (b) => { const n = Number(b); if (!(n > 0)) return ''; const u = ['B', 'KB', 'MB', 'GB']; let n2 = n, i = 0; while (n2 >= 1024 && i < u.length - 1) { n2 /= 1024; i += 1; } return (i === 0 ? String(Math.round(n2)) : n2.toFixed(1)) + ' ' + u[i]; },
  console,
};
vm.createContext(ctx);
vm.runInContext(fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'network.js'), 'utf8'), ctx, { filename: 'network.js' });

const P = ctx.window.PerfNetwork;
ok(!!P, 'window.PerfNetwork 已暴露');

/* ---- 样本 1：三块网卡（Wi-Fi 有速率、以太网有速率、VPN 有速率） ---- */
const s1 = {
  type: 'netSample',
  sample: {
    at: '2026-11-23 18:30:00',
    ifs: [
      { ifIndex: 5, name: 'WLAN', desc: 'Intel Wi-Fi', kind: 'wifi', status: 'Up', linkSpeed: '866.7 Mbps', recvBps: 1546, sentBps: 300, recvTotal: 1000, sentTotal: 200 },
      { ifIndex: 20, name: '以太网', desc: 'Realtek', kind: 'ethernet', status: 'Up', linkSpeed: '1 Gbps', recvBps: 1024, sentBps: 100, recvTotal: 500, sentTotal: 50 },
      { ifIndex: 12, name: 'Radmin VPN', desc: 'Radmin', kind: 'virtual', status: 'Up', linkSpeed: '100 Mbps', recvBps: 800, sentBps: 40, recvTotal: 999, sentTotal: 99 }
    ]
  }
};
P.handle(s1);

const cards = ids.netIfs.children;
ok(cards.length === 3, '三块网卡三张卡', '实际 ' + cards.length);
ok(ids.netEmpty.hidden === true, '有数据时空状态隐藏');
/* 2.2.30：顶部「下行合计 / 上行合计 / 累计」三格已删除，融合进每块网卡卡片。
   口径纪律改由卡片内累计值 + scope 标签验证（下方 wifiCard 累计行断言）。 */
const htmlSrc = require('fs').readFileSync(require('path').join(__dirname, '..', 'ui/index.html'), 'utf8');
ok(htmlSrc.indexOf('id="netTotalRecv"') < 0, '顶部下行合计格已删除');
ok(htmlSrc.indexOf('id="netTotalSent"') < 0, '顶部上行合计格已删除');
ok(htmlSrc.indexOf('id="netTotalAcc"') < 0, '顶部累计流量格已删除');
ok(htmlSrc.indexOf('id="netToday"') >= 0 && htmlSrc.indexOf('id="netRange"') >= 0 && htmlSrc.indexOf('id="netIfFilter"') >= 0,
  '今日 / 区间 / 网卡筛选三格保留');
/* 2.2.14 批次 B：口径切换只改 scope 标签，不改每卡 */
P.setScope('all');
ok(ids.netTotalScope.textContent.indexOf('含虚拟接口合计') >= 0, '合计口径标签随开关切换', ids.netTotalScope.textContent);
ok(ids.netIfs.children.length === 3, '切口径不增删网卡卡片');
P.setScope('physical');
const wifiCard = cards.find((c) => c.children[0].children[0].textContent === 'WLAN');
ok(!!wifiCard, '找到 WLAN 卡');
ok(wifiCard.children[0].children[1].dataset.kind === 'wifi', 'Wi-Fi 徽标 data-kind=wifi');
ok(wifiCard.children[1].children[0].children[1].textContent === '1.5 KB/s', 'WLAN 下行 1546 B/s → 1.5 KB/s', '实际 ' + wifiCard.children[1].children[0].children[1].textContent);
ok(wifiCard.children[2].children[0].attrs['d'].length > 0, '下行曲线 path 已生成');
ok(wifiCard.children[2].children[1].attrs['d'].length > 0, '上行曲线 path 已生成');
ok(wifiCard.children[3].textContent.indexOf('1000') >= 0, '累计行含收发总量');
const vpnCard = cards.find((c) => c.children[0].children[0].textContent === 'Radmin VPN');
ok(vpnCard.children[0].children[1].dataset.kind === 'virtual', 'VPN 徽标 data-kind=virtual');

/* ---- 稳定排序：有速率在前按吞吐降序；首卡应为 WLAN（1874 > 1124 > 840） ---- */
ok(cards[0] === wifiCard, '排序：吞吐最大的 Wi-Fi 排第一');

/* ---- 样本 2：计数器回退 → 该秒不造数 ---- */
P.handle({
  type: 'netSample',
  sample: { at: 'x', ifs: [
    { ifIndex: 5, name: 'WLAN', kind: 'wifi', status: 'Up', recvBps: null, sentBps: null, recvTotal: 10, sentTotal: 5 },
    { ifIndex: 20, name: '以太网', kind: 'ethernet', status: 'Up', recvBps: 0, sentBps: 0, recvTotal: 500, sentTotal: 50 },
    { ifIndex: 12, name: 'Radmin VPN', kind: 'virtual', status: 'Up', recvBps: 0, sentBps: 0, recvTotal: 999, sentTotal: 99 }
  ] }
});
const wifi2 = ids.netIfs.children.find((c) => c.children[0].children[0].textContent === 'WLAN');
ok(wifi2.children[1].children[0].children[1].textContent === '—', '计数器回退时速率显示「—」不造数', '实际 ' + wifi2.children[1].children[0].children[1].textContent);

/* ---- 样本 3：以太网消失 → 行被清掉 ---- */
P.handle({
  type: 'netSample',
  sample: { at: 'x', ifs: [
    { ifIndex: 5, name: 'WLAN', kind: 'wifi', status: 'Up', recvBps: 100, sentBps: 10, recvTotal: 500, sentTotal: 50 },
    { ifIndex: 12, name: 'Radmin VPN', kind: 'virtual', status: 'Up', recvBps: 0, sentBps: 0, recvTotal: 999, sentTotal: 99 }
  ] }
});
ok(ids.netIfs.children.length === 2, '接口消失后卡片被清理', '实际 ' + ids.netIfs.children.length);

/* ---- 空样本：显示空状态 ---- */
P.handle({ type: 'netSample', sample: { at: 'x', ifs: [] } });
ok(ids.netEmpty.hidden === false, '无网卡时显示空状态');
ok(ids.netIfs.children.length === 0, '空样本清空列表');

/* ---- netCaps 驱动状态徽标 ---- */
P.handle({ type: 'netCaps', caps: { running: true } });
ok(ids.netState.dataset.state === 'on', 'netCaps.running=true → 状态徽标 on');
P.handle({ type: 'netCaps', caps: { running: false } });
ok(ids.netState.dataset.state === 'off', 'netCaps.running=false → 状态徽标 off');

/* ---- 进出页面自动启停 ---- */
sent.length = 0;
pageEl.hidden = false;
// 直接触发 observer 回调（桩里记录了 cb）
const obs = ctx.__lastObserverCb;
ok(typeof obs === 'function', '注册了页面显隐 observer');
obs();
ok(sent.some((m) => m.cmd === 'netStart'), '进页面发 netStart');
pageEl.hidden = true;
obs();
ok(sent.some((m) => m.cmd === 'netStop'), '离页面发 netStop');

/* ---- 持久化汇总：今日 / 本月 / 柱状图 ---- */
function mkDay(d, recv, sent) { return { d: d, recv: recv, sent: sent }; }
const totals1 = {
  today: { recv: 1024 * 100, sent: 1024 * 10 },
  month: { recv: 1024 * 1024 * 3, sent: 1024 * 1024 * 0.5 },
  days: Array.from({ length: 30 }, (_, i) => mkDay('2026-11-' + String(23 - i).padStart(2, '0'), i === 0 ? 1024 * 200 : 1024 * 50, 1024 * 5)),
  months: Array.from({ length: 12 }, (_, i) => ({ m: '2026-' + String(12 - i).padStart(2, '0'), recv: 1024 * 1024 * 30, sent: 1024 * 1024 * 3 })),
  ifDays: {
    '2026-11-22': { '5': { r: 1024, s: 100 }, '20': { r: 2048, s: 200 } },
    '2026-11-23': { '5': { r: 4096, s: 400 } }
  },
  meta: { '5': { name: 'WLAN', kind: 'wifi' }, '20': { name: '以太网', kind: 'ethernet' } },
  range: { mode: 'last30', from: '2026-10-25', to: '2026-11-23', recv: 1024 * 1024 * 3, sent: 1024 * 1024 * 0.5, partial: false, daysCovered: 30 },
  agent: { enabled: false, running: false, ageSec: 0, pid: 0, error: '' },
  ifFilter: '', ifFilterSaved: ''
};
P.handle({ type: 'netTotals', totals: totals1 });
ok(ids.netToday.textContent === '110.0 KB', '今日 = 收+发合计（100K+10K → 110.0 KB）', '实际 ' + ids.netToday.textContent);
ok(ids.netRange.textContent === '3.5 MB', '区间 = range 收+发合计（3.0M + 0.5M → 3.5 MB）', '实际 ' + ids.netRange.textContent);
ok(ids.netRangeSub.textContent.indexOf('近 30 天') >= 0, '区间副标题默认近 30 天', '实际 ' + ids.netRangeSub.textContent);

/* ---- 2.2.15 · G：区间渲染与选择校验 ---- */
P.handle({ type: 'netTotals', totals: Object.assign({}, totals1, {
  range: { mode: 'custom', from: '2026-01-01', to: '2026-03-31', recv: 1024, sent: 0, partial: true, daysCovered: 40 }
}) });
ok(ids.netRange.textContent === '1.0 KB', '自定义区间数字来自 netTotals.range', '实际 ' + ids.netRange.textContent);
ok(ids.netRangeSub.textContent.indexOf('2026-01-01 → 2026-03-31') >= 0, '自定义区间副标题显示起止', '实际 ' + ids.netRangeSub.textContent);
ok(ids.netRangeSub.textContent.indexOf('部分数据') >= 0, 'partial 时副标题如实标注', '实际 ' + ids.netRangeSub.textContent);
let sel = null;
ok(P.applyRange('2026-01-01', '2026-01-31', (r) => { sel = r; }) === true && sel.mode === 'custom' && sel.from === '2026-01-01',
  '合法区间交给宿主保存');
ok(P.applyRange('2024-01-01', '2026-01-01', () => { }) === false, '跨度超过 365 天拒绝');
ok(P.applyRange('2026-03-01', '2026-02-01', () => { }) === false, '起点晚于终点拒绝');
let modeSel = null;
P.applyRangeMode('last7', (r) => { modeSel = r; });
ok(!!modeSel && modeSel.mode === 'last7' && modeSel.from === '', '快捷项按 mode 提交');
ok(P.rangeLabel({ mode: 'last90' }) === '近 90 天', '快捷项标签文案');

/* ---- 2.2.20：日历两点选区间（首点/次点/第三点重置） ---- */
const sentBeforePick = sent.length;
P.openCal();
ok(P.cal.from === '' && P.cal.to === '', '打开日历时清空旧选择（每轮都从零开始）');
ok(ids.netCalTip.textContent.indexOf('第一个') >= 0, '打开后提示先点起点', ids.netCalTip.textContent);
P.pickCalDay('2026-11-20');
ok(P.cal.from === '2026-11-20' && P.cal.to === '', '第一次点击只设起点');
ok(ids.netCalTip.textContent.indexOf('结束') >= 0, '第一次点击后提示再点终点', ids.netCalTip.textContent);
P.pickCalDay('2026-11-10');
const pickMsg = sent.slice(sentBeforePick).filter((m) => m.cmd === 'saveSettings' && m.settings && m.settings.netRange).pop();
ok(!!pickMsg && pickMsg.settings.netRange.mode === 'custom' &&
   pickMsg.settings.netRange.from === '2026-11-10' && pickMsg.settings.netRange.to === '2026-11-20',
   '第二次点击立即提交，且倒序点击自动按日期归一化');
ok(ids.netCal.hidden === true, '第二次点击后日历自动关闭');
const sentBeforeThird = sent.length;
P.pickCalDay('2026-11-05');
ok(P.cal.from === '2026-11-05' && P.cal.to === '', '第三次点击重置为新的起点');
ok(sent.length === sentBeforeThird, '第三次点击只重置，不提交区间');
P.openCal();
ok(P.cal.from === '' && P.cal.to === '', '再次打开日历仍是干净的新一轮');

/* ---- 2.2.15 · H：接口筛选 ---- */
ok(ids.netIfFilter.children.length === 3, '筛选下拉 = 全部 + 两块物理网卡（实际 ' + ids.netIfFilter.children.length + '）');
ok(ids.netIfFilter.children[0].value === '' && ids.netIfFilter.children[0].textContent === '全部接口', '首项为「全部接口」');
ok(ids.netIfSub.textContent === '全部接口', '未筛选时副标题显示全部接口', '实际 ' + ids.netIfSub.textContent);
let ifSel = null;
ok(P.applyIfFilter('WLAN', (r) => { ifSel = r; }) === true && ifSel.netIfFilter === 'WLAN', '选择接口后提交 netIfFilter');
P.handle({ type: 'netTotals', totals: Object.assign({}, totals1, {
  ifFilter: '', ifFilterSaved: '消失的网卡'
}) });
ok(ids.netIfSub.textContent.indexOf('当前不可用') >= 0 && ids.netIfSub.textContent.indexOf('消失的网卡') >= 0,
  '配置的接口已失效时副标题提示（且不清空配置）', '实际 ' + ids.netIfSub.textContent);
ok(ids.netIfSub.className.indexOf('is-warn') >= 0, '失效提示使用警示样式');
P.setRange({ mode: 'last30', from: '', to: '' });
P.handle({ type: 'netTotals', totals: totals1 });
ok(ids.netBarsDays.children.filter((c) => c.className === 'nt-bar-col').length === 30,
  '近 30 天 30 根柱（实际 ' + ids.netBarsDays.children.filter((c) => c.className === 'nt-bar-col').length + '）');
ok(ids.netBarsMonths.children.filter((c) => c.className === 'nt-bar-col').length === 12, '近 12 个月 12 根柱');
const firstCol = ids.netBarsDays.children[0];
const firstBar = firstCol.children[0];
ok(!!firstBar.querySelector('.nt-bar-r') && !!firstBar.querySelector('.nt-bar-s'), '柱内含收（accent）与发（good）两段');
ok(firstCol.querySelector('.nt-bar-label').textContent.length === 5, '日柱标签为 MM-dd');
ok(ids.netHistEmpty.hidden === true, '有数据时历史空状态隐藏');

/* ---- 2.2.14 批次 A：历史趋势线 + pktmon 引导 ---- */
const trendDay = ids.netBarsDays.children.filter((c) => c.attrs.class === 'nt-trend');
const trendMonth = ids.netBarsMonths.children.filter((c) => c.attrs.class === 'nt-trend');
ok(trendDay.length === 1 && trendMonth.length === 1, '日/月图各叠加一条趋势线');
const trendPath = trendDay.length ? trendDay[0].children[0].attrs.d : '';
ok(!!trendPath && trendPath.startsWith('M0.00,') && trendPath.split('L').length === 30,
  '趋势线点数与日柱数一致（30）', trendPath.slice(0, 60));
ok(trendDay[0].attrs.viewBox === '0 0 100 100' && trendDay[0].attrs.preserveAspectRatio === 'none',
  '趋势线 viewBox 固定，窄窗口不溢出');
ids.netPktmonCmd1._text = 'pktmon filter add -p 443';
ids.netPktmonCmd4._text = 'pktmon etl2pcap PktMon.etl --out PktMon.pcapng';
let copied = '';
ok(P.copyPktmonCommand('netPktmonCmd1', (v) => { copied = v; }) === true && copied === 'pktmon filter add -p 443',
  'pktmon 命令可复制（不依赖剪贴板 API）');
ok(P.copyPktmonCommand('netPktmonCmd4', (v) => { copied = v; }) === true && copied.indexOf('etl2pcap') >= 0,
  '转换命令是官方 etl2pcap（不是 etl2pcapng）');
ids.netPktmonNote._text = '';
ok(P.copyPktmonCommand('netPktmonCmd1') === false &&
  ids.netPktmonNote.textContent.indexOf('复制失败') >= 0,
  '无剪贴板与 sink 时如实提示失败，不静默');

/* ---- 2.2.8 批次 B：历史导出（CSV / JSON） ---- */
const rows1 = P.exportRows();
ok(rows1.length === 3, '导出明细 3 行（2 天 × 接口）', '实际 ' + rows1.length);
ok(rows1[0].d === '2026-11-22' && rows1[0].name === 'WLAN' && rows1[0].recv === 1024, '明细按日期升序、接口名取自 meta');
const csv1 = P.buildCsv(rows1);
ok(csv1.split('\r\n')[0] === 'date,interface,recv_bytes,sent_bytes', 'CSV 表头固定四列');
ok(csv1.indexOf('2026-11-22,WLAN,1024,100\r\n') >= 0, 'CSV 数据行：日期,接口,收,发', csv1);
const csvEsc = P.buildCsv([{ d: '2026-11-24', name: 'a,"b"', recv: 1, sent: 2 }]);
ok(csvEsc.indexOf('"a,""b"""') >= 0, 'CSV 接口名含逗号/引号时按标准转义', csvEsc);
const json1 = JSON.parse(P.buildJson(rows1));
ok(json1.__meta['5'].name === 'WLAN' && json1.__meta['20'].kind === 'ethernet', 'JSON 带 __meta（名称/种类）');
ok(json1['2026-11-23']['5'].r === 4096 && json1['2026-11-23']['5'].s === 400, 'JSON 日期节点与 days.json 同构（r/s）');
ok(Object.keys(json1).filter((k) => k !== '__meta').join(',') === '2026-11-22,2026-11-23', 'JSON 日期键升序');
let cap1 = null;
const wrote1 = P.doExport('csv', (name, text) => { cap1 = { name: name, text: text }; return true; });
ok(wrote1 === true && !!cap1 && /^PerfCapture-net-\d{4}-\d{2}-\d{2}\.csv$/.test(cap1.name), 'CSV 文件名带日期', cap1 && cap1.name);
ok(!!cap1 && cap1.text.charCodeAt(0) === 0xFEFF && cap1.text.indexOf('date,interface') === 1, 'CSV 带 UTF-8 BOM（Excel 不乱码）');
ok(ids.netExportNote.textContent === '已导出 2 天 · 2 个接口',
  '导出后提示天数与接口数', ids.netExportNote.textContent);
let cap2 = null;
P.doExport('json', (name, text) => { cap2 = { name: name, text: text }; return true; });
ok(!!cap2 && /\.json$/.test(cap2.name) && !!JSON.parse(cap2.text).__meta, 'JSON 导出内容可解析');
const failWrote = P.doExport('csv', () => false);
ok(failWrote === false && ids.netExportNote.textContent.indexOf('导出失败') >= 0, '写入失败时给出失败提示');

/* ---- 2.2.9 批次 C：按接口每日阈值行 ---- */
P.setAlertIf({ 'WLAN': 500 });
const rowsBox = ids.netAlertIfRows;
ok(rowsBox.children.length === 2, '按接口阈值按物理网卡生成两行', '实际 ' + rowsBox.children.length);
const ifRow0 = rowsBox.children[0];
ok(ifRow0.children[0].textContent === 'WLAN', '行首为接口名', ifRow0.children[0].textContent);
ok(ifRow0.children[1].value === '500', '已配置值回填到输入框', ifRow0.children[1].value);
ok(JSON.stringify(P.alertIfValue()) === '{"WLAN":500}', '读取配置值只含非零项', JSON.stringify(P.alertIfValue()));
P.setAlertIf({ 'WLAN': 0 });
ok(Object.keys(P.alertIfValue()).length === 0, '0 = 不单独提醒（不提交该接口）');

/* 全零历史 → 空状态出现 */
const zeroTotals = { today: { recv: 0, sent: 0 }, month: { recv: 0, sent: 0 },
  days: Array.from({ length: 30 }, () => mkDay('x', 0, 0)),
  months: Array.from({ length: 12 }, () => ({ m: 'y', recv: 0, sent: 0 })) };
P.handle({ type: 'netTotals', totals: zeroTotals });
ok(ids.netHistEmpty.hidden === false, '全零历史显示空状态');
let capEmpty = null;
const emptyWrote = P.doExport('csv', () => { capEmpty = true; return true; });
ok(emptyWrote === false && capEmpty === null && ids.netExportNote.textContent.indexOf('暂无') >= 0,
  '无历史数据时不产出文件并提示', ids.netExportNote.textContent);
P.setAlertIf({});
ok(ids.netAlertIfRows.children.length === 1 && ids.netAlertIfRows.children[0].className === 'nt-if-empty',
  '无物理网卡时按接口阈值区显示空状态');
P.handle({ type: 'netTotals', totals: totals1 });

/* ---- 消息链回归（2.2.1 根因）：bridge 必须把 netTotals 转发给 PerfNetwork ----
   曾经 bridge 只转发 netSample / netCaps，宿主推的 netTotals 被丢掉，
   于是「今日 / 本月 / 历史」永远是「—」而实时速率正常。这里直接驱动真实 bridge.js。 */
vm.runInContext(fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'bridge.js'), 'utf8'), ctx, { filename: 'bridge.js' });
ok(typeof ctx.handleMessage === 'function', 'bridge.js 的 handleMessage 已加载');
ids.netToday.textContent = '—';
ids.netRange.textContent = '—';
ctx.handleMessage({ type: 'netTotals', totals: {
  today: { recv: 1024, sent: 0 },
  month: { recv: 2048, sent: 0 },
  range: { mode: 'last30', from: '2026-10-25', to: '2026-11-23', recv: 2048, sent: 0, partial: false, daysCovered: 1 },
  days: [], months: []
} });
ok(ids.netToday.textContent === '1.0 KB', 'bridge 转发 netTotals：今日不再是「—」', '实际 ' + ids.netToday.textContent);
ok(ids.netRange.textContent === '2.0 KB', 'bridge 转发 netTotals：区间不再是「—」', '实际 ' + ids.netRange.textContent);

/* ---- 连接/会话视图 ---- */
const conns = [
  { p: 1000, n: 'game', pr: 'TCP', la: '192.168.1.5', lp: 52300, ra: '203.0.113.9', rp: 443, st: 'ESTABLISHED', sv: 'HTTPS', hn: 'cdn.example.com', li: 5, ln: 'WLAN', lk: 'wifi' },
  { p: 4004, n: 'svchost', pr: 'UDP', la: '0.0.0.0', lp: 5353, ra: '*', rp: 0, st: '', sv: 'mDNS', hn: '' }
];
P.handle({ type: 'netSample', sample: { at: 'x', ifs: s1.sample.ifs, conns: conns, connTruncated: false } });
ok(ids.netConnBody.children.length === 2, '两条连接渲染两行', '实际 ' + ids.netConnBody.children.length);
ok(ids.netConnEmpty.hidden === true, '有连接时空状态隐藏');
const row0 = ids.netConnBody.children[0];
ok(row0.children[0].textContent === 'game', '连接行首列是进程名');
ok(row0.children[3].textContent === 'WLAN' && row0.children[3].dataset.kind === 'wifi', '本地接口列显示 WLAN（data-kind=wifi）', '实际 ' + row0.children[3].textContent);
ok(row0.children[4].textContent.indexOf('cdn.example.com') >= 0, '开了反查时远程列显示主机名');
ok(row0.children[4].textContent.indexOf('203.0.113.9') >= 0, '远程列同时保留 IP');
const row1 = ids.netConnBody.children[1];
ok(row1.children[3].textContent === '—', '无法归因时本地接口列显示 —（UDP 通配地址）', '实际 ' + row1.children[3].textContent);
ok(row1.children[4].textContent === '—', 'UDP 远程列显示 —（无对端概念）');
ok(row1.children[5].textContent === 'mDNS', '服务推断列输出 mDNS');
const before = ids.netConnBody.children[0];
P.handle({ type: 'netSample', sample: { at: 'y', ifs: s1.sample.ifs, conns: conns, connTruncated: false } });
ok(ids.netConnBody.children[0] === before, '连接未变化时不重建 DOM');
P.handle({ type: 'netSample', sample: { at: 'z', ifs: s1.sample.ifs, conns: [], connTruncated: false } });
ok(ids.netConnEmpty.hidden === false && ids.netConnBody.children.length === 0, '无连接时显示空状态');
P.handle({ type: 'netSample', sample: { at: 'w', ifs: s1.sample.ifs, conns: conns, connTruncated: false } });

/* ---- 2.2.6 过滤与搜索（只作用于渲染层） ---- */
P.applyConnFilters('game', '', '');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[0].textContent === 'game', '按进程名搜索');
P.applyConnFilters('443', '', '');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[5].textContent === 'HTTPS', '按远程端口搜索');
P.applyConnFilters('203.0.113', '', '');
ok(ids.netConnBody.children.length === 1, '按远程地址搜索');
P.applyConnFilters('WLAN', '', '');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[0].textContent === 'game', '按本地接口名搜索');
P.applyConnFilters('', 'UDP', '');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[0].textContent === 'svchost', 'TCP/UDP 筛选');
P.applyConnFilters('', 'TCP', '');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[0].textContent === 'game', 'TCP 筛选');
P.applyConnFilters('', '', 'HTTPS');
ok(ids.netConnBody.children.length === 1 && ids.netConnBody.children[0].children[0].textContent === 'game', '服务标签筛选');
P.applyConnFilters('nothing-matches', '', '');
ok(ids.netConnBody.children.length === 0 && ids.netConnNoMatch.hidden === false, '无匹配时显示空状态');
ok(ids.netConnHint.textContent.indexOf('0 / 共 2') >= 0, '筛选后显示「筛选后 0 / 共 2 条」', '实际 ' + ids.netConnHint.textContent);
P.applyConnFilters('', '', '');
ok(ids.netConnBody.children.length === 2 && ids.netConnNoMatch.hidden === true, '清空筛选恢复全部');
/* 同一批连接、只改变 truncated：提示也要更新（key 必须含 truncated） */
P.handle({ type: 'netSample', sample: { at: 'u', ifs: s1.sample.ifs, conns: conns, connTruncated: true } });
ok(ids.netConnHint.textContent.indexOf('100') >= 0, '截断状态变化触发提示更新', '实际 ' + ids.netConnHint.textContent);
P.handle({ type: 'netSample', sample: { at: 't', ifs: s1.sample.ifs, conns: conns, connTruncated: false } });
ok(ids.netConnSearch.value === undefined || ids.netConnSearch.value === '', '筛选状态不写回输入框（刷新不重置）');
/* 1 Hz 刷新期间筛选条件保持 */
P.applyConnFilters('game', '', '');
P.handle({ type: 'netSample', sample: { at: 'v', ifs: s1.sample.ifs, conns: conns, connTruncated: false } });
ok(ids.netConnBody.children.length === 1, '1 Hz 刷新不重置筛选条件');
P.applyConnFilters('', '', '');

/* ---- 语言切换刷新不崩且重画 ---- */
P.handle({ type: 'netSample', sample: s1.sample });
let threw = false;
try { P.refresh(); } catch (e) { threw = true; }
ok(!threw, '语言切换 refresh() 不抛异常');

/* ---- 静态守卫 ---- */
const src = fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'network.js'), 'utf8');
const code = src.split('\n').filter((l) => !/^\s*\/\//.test(l) && !/^\s*\*/.test(l)).join('\n');
ok(!/setInterval\s*\(/.test(code), '不用 setInterval（刷新由宿主推送驱动）');
ok(!/fetch\(|XMLHttpRequest/.test(code), '不发任何网络请求');

console.log('\n结果：' + pass + ' 通过 / ' + fail + ' 失败');
process.exit(fail ? 1 : 0);
