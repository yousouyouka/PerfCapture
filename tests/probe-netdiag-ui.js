/* 网络诊断卡 UI 探针（2.2.33 · P1）：不依赖宿主，喂构造 netDiag 消息验证渲染。
   断言目标：利用率/峰值/均值渲染、缺字段显示「—」、missing→文案映射、
   85%+ 高亮、300 点环形缓冲、断开网卡态、无 setInterval、无网络请求。 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

let pass = 0, fail = 0;
function ok(cond, name, extra) {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name + (extra ? ' —— ' + extra : '')); }
}

/* ---- 迷你 DOM 桩（仿 probe-network-ui.js） ---- */
class FakeEl {
  constructor(tag) {
    this.tagName = tag; this.children = []; this.className = '';
    this._text = ''; this.dataset = {}; this.attrs = {};
    this.hidden = false; this.parentNode = null; this.style = {};
    this.value = ''; this.disabled = false;
    this.listeners = {};
  }
  appendChild(c) { c.parentNode = this; this.children.push(c); return c; }
  addEventListener(t, fn) { (this.listeners[t] = this.listeners[t] || []).push(fn); }
  dispatch(t, ev) { (this.listeners[t] || []).forEach((fn) => fn(ev || { key: '', preventDefault() { } })); }
  focus() { this.focused = true; }
  querySelectorAll() { return []; }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k]; }
  remove() { }
  removeChild(c) {
    const i = this.children.indexOf(c);
    if (i >= 0) this.children.splice(i, 1);
    c.parentNode = null;
    return c;
  }
  get firstChild() { return this.children.length ? this.children[0] : null; }
}

const ids = {};
['netDiagBody', 'netDiagIfs', 'netDiagHost', 'netDiagNote', 'netDiagEmpty',
  'netDiagToolSel', 'netDiagToolTarget', 'netDiagToolRun', 'netDiagToolStop', 'netDiagToolOut',
  'netDiagDeepStart', 'netDiagDeepStop', 'netDiagDeepState', 'netDiagDeepTable',
  'netDiagIperfTarget', 'netDiagIperfSeconds', 'netDiagIperfRun', 'netDiagIperfStop',
  'netDiagIperfState', 'netDiagIperfOut',
  'netDiagWizardBody', 'netDiagWizardPos', 'netDiagWizardPrev', 'netDiagWizardNext'
].forEach((id) => { ids[id] = new FakeEl('div'); });
ids.netDiagToolSel.value = 'tracert';
const sent = [];
/* 折叠 = 停止的驱动：卡片桩带 .card-toggle（aria-expanded=false 表示收起） */
FakeEl.prototype.querySelector = function (sel) { return null; };
const toggleEl = new FakeEl('button');
toggleEl.setAttribute('aria-expanded', 'false');
const cardEl = new FakeEl('section');
cardEl.querySelector = function (sel) { return sel === '.card-toggle' ? toggleEl : null; };
const ctx = {
  document: {
    getElementById: (id) => ids[id] || null,
    createElement: (tag) => new FakeEl(tag),
    querySelector: () => cardEl,
  },
  window: {},
  send: (m) => { sent.push(m); },
  t: (k, fb) => (fb != null ? fb : k),   // i18n 桩：返回回退文案，便于断言映射
  /* 同步执行定时器：折叠回调用 setTimeout(...,0) 读 aria-expanded，探针要能立即断言 */
  setTimeout: (fn) => { fn(); return 0; },
  console,
};
vm.createContext(ctx);
vm.runInContext(fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'netdiag.js'), 'utf8'), ctx, { filename: 'netdiag.js' });

const D = ctx.window.PerfNetDiag;
ok(!!D, 'window.PerfNetDiag 已暴露');

const msg1 = {
  type: 'netDiag',
  at: '2026-12-09 12:00:00',
  state: 'partial',
  missing: ['retrans', 'qosDropped'],
  window: { points: 300, seconds: 300 },
  ifs: [
    { ifIndex: 5, name: 'WLAN', kind: 'wifi', status: 'Up', mtu: 1500, linkSpeedBps: 573500000,
      utilPct: 72.3, utilPeak: 85.2, utilAvg: 40.0, over70: 12, over85: 3,
      recvBps: 70000000, sentBps: 1000000, recvDiscard: 4, sentDiscard: null, recvErr: 0, sentErr: 2 },
    { ifIndex: 9, name: '以太网', kind: 'ethernet', status: 'Down', mtu: null, linkSpeedBps: 0,
      utilPct: null, utilPeak: null, utilAvg: null, over70: null, over85: null,
      recvBps: null, sentBps: null, recvDiscard: null, sentDiscard: null, recvErr: null, sentErr: null }
  ],
  host: { retransRate: 1.2, tcpTimeoutsDelta: 4, tcpTimeoutsTotal: 948, lossRecoveryDelta: null,
          dupSegDelta: 10, closedWinDelta: 0, outsideWinDelta: null,
          dpcPerCpu: [{ cpu: 2, value: 120.5 }, { cpu: 3, value: 80 }], interruptsPerCpu: [], qosDropped: null }
};
D.handle(msg1);

const body = ids.netDiagBody;
/* 递归收集整棵树的 textContent 与 className（不能 JSON.stringify：FakeEl 有 parentNode 环） */
function collect(node, texts, classes, titles, depth) {
  if (!node || depth > 40) return;
  if (node._text && node._text.length) texts.push(node._text);
  if (node.className) String(node.className).split(' ').forEach((c) => { if (c) classes.add(c); });
  const title = node.attrs ? node.attrs.title : null;
  if (title) titles.add(String(title));
  (node.children || []).forEach((c) => collect(c, texts, classes, titles, depth + 1));
}
function treeText(node) { const t = []; collect(node, t, new Set(), new Set(), 0); return t.join('\n'); }
function treeClasses(node) { const t = [], s = new Set(), ti = new Set(); collect(node, t, s, ti, 0); return s; }
function treeTitles(node) { const t = [], s = new Set(), ti = new Set(); collect(node, t, s, ti, 0); return Array.from(ti).join('\n'); }
const allText = treeText(body);
ok(body.children.length >= 3, '渲染接口区 + 主机区 + 口径行', '实际 ' + body.children.length);
ok(allText.indexOf('WLAN') >= 0, '接口行含网卡名');
ok(allText.indexOf('72.3%') >= 0, '利用率渲染（72.3%）');
ok(allText.indexOf('85.2%') >= 0 && allText.indexOf('40.0%') >= 0, '峰值/均值渲染');
ok(allText.indexOf('—') >= 0, '缺字段显示「—」');
ok(allText.indexOf('null') < 0, '没有把 null 文本直接渲染出来');
ok(allText.indexOf('重传率待采样') >= 0, 'missing → i18n 映射（重传率待采样）');
ok(allText.indexOf('无 QoS 策略命中') >= 0, 'missing → i18n 映射（QoS）');
ok(allText.indexOf('已断开') >= 0, '断开网卡显示「已断开」');
ok(allText.indexOf('MTU') >= 0 && allText.indexOf('1500') >= 0, 'MTU 渲染');
ok(allText.indexOf('CPU2') >= 0, 'DPC 按核渲染');
ok(treeTitles(body).indexOf('total=948') >= 0, 'TCP 超时 total 进 title（自开机累计口径）');

/* 85%+ 高亮：utilPct 72.3 主体不高亮；造一条 90% 的再断言 */
const msg2 = JSON.parse(JSON.stringify(msg1));
msg2.ifs = [Object.assign({}, msg1.ifs[0], { utilPct: 90.0 })];
D.handle(msg2);
ok(treeClasses(body).has('is-crit'), '90% 时出现 is-crit 高亮');

/* 环形缓冲 300 点封顶 + 条带 ≤60 格 */
for (let i = 0; i < 310; i++) {
  const m = JSON.parse(JSON.stringify(msg1));
  m.ifs = [{ ifIndex: 5, name: 'WLAN', kind: 'wifi', status: 'Up', mtu: 1500, linkSpeedBps: 573500000,
    utilPct: (i % 100), utilPeak: 90, utilAvg: 50, over70: 0, over85: 0,
    recvBps: 1000, sentBps: 1000, recvDiscard: 0, sentDiscard: 0, recvErr: 0, sentErr: 0 }];
  m.host = { retransRate: (i % 50) / 10, tcpTimeoutsDelta: 0, tcpTimeoutsTotal: 948, lossRecoveryDelta: 0, dupSegDelta: 0, closedWinDelta: 0, outsideWinDelta: 0, dpcPerCpu: [], interruptsPerCpu: [], qosDropped: null };
  D.handle(m);
}
ok(D.state.ringUtil.get('5').length === 300, 'util 环形缓冲封顶 300 点', '实际 ' + D.state.ringUtil.get('5').length);
ok(D.state.ringRetrans.length <= 300, 'retrans 环形缓冲 ≤300');
const strips = [];
(function collect(node) {
  if (!node) return;
  if (String(node.className).indexOf('ntd-strip') >= 0) strips.push(node);
  (node.children || []).forEach(collect);
})(body);
const stripCells = strips.length ? strips[0].children.length : 0;
ok(stripCells === 60, '条带只画最近 60 秒', '实际 ' + stripCells);

/* 网卡消失 → ring 清理 */
const msg3 = JSON.parse(JSON.stringify(msg1));
msg3.ifs = [];
D.handle(msg3);
ok(D.state.ringUtil.size === 0, '接口消失后环形缓冲清理');

/* ---- 系统工具（2.2.35 · P2） ---- */
ok(!!(D.tool && D.tool.run), 'PerfNetDiag.tool 已暴露');
ok(ids.netDiagToolOut.children.length >= 1, '工具区初始提示已渲染');

ids.netDiagToolSel.value = 'wlan';
ids.netDiagToolSel.dispatch('change');
ok(ids.netDiagToolTarget.disabled === true && ids.netDiagToolTarget.value === '', '选无线时目标框禁用并清空');

ids.netDiagToolSel.value = 'tracert';
ids.netDiagToolSel.dispatch('change');
ok(ids.netDiagToolTarget.disabled === false, '切回逐跳后目标框恢复');
ids.netDiagToolTarget.value = '8.8.8.8';
sent.length = 0;
ids.netDiagToolRun.dispatch('click');
const runMsg = sent.find((m) => m && m.cmd === 'netDiagTool' && m.action === 'run');
ok(!!runMsg && runMsg.tool === 'tracert' && runMsg.target === '8.8.8.8', '开始按钮发送正确命令与目标');
ok(ids.netDiagToolRun.disabled === true && ids.netDiagToolStop.hidden === false, '运行中：开始禁用、停止可见');

sent.length = 0;
ids.netDiagToolStop.dispatch('click');
ok(sent.length === 1 && sent[0].cmd === 'netDiagTool' && sent[0].action === 'stop', '停止按钮发送 stop');

D.handle({ type: 'netDiagTool', kind: 'tracert', target: '8.8.8.8', state: 'ok', errorCode: '', rows: [
  { hop: 1, rtt: [1, 1, 1], addr: '192.168.1.1', timeout: false, jump: false },
  { hop: 2, rtt: [60, 59, 61], addr: '203.0.113.9', timeout: false, jump: true }
] });
const tOut = treeText(ids.netDiagToolOut);
ok(tOut.indexOf('192.168.1.1') >= 0 && tOut.indexOf('203.0.113.9') >= 0, '逐跳结果渲染地址');
ok(treeClasses(ids.netDiagToolOut).has('is-jump') && tOut.indexOf('50ms') >= 0, '跳升行高亮 + 提示文案');
ok(ids.netDiagToolStop.hidden === true && ids.netDiagToolRun.disabled === false, '结果到达后按钮复位');

D.handle({ type: 'netDiagTool', kind: 'wlan', target: '', state: 'ok', errorCode: '', note: '', rows: [
  { key: 'ssid', value: 'MyWiFi' }, { key: 'signal', value: '82%' }
] });
const wOut = treeText(ids.netDiagToolOut);
ok(wOut.indexOf('SSID') >= 0 && wOut.indexOf('MyWiFi') >= 0 && wOut.indexOf('82%') >= 0, '无线结果渲染（键名走 i18n）');

D.handle({ type: 'netDiagTool', kind: 'pmtu', target: '8.8.8.8', state: 'ok', errorCode: '', note: 'capped', summary: { mtu: 1500 }, rows: [{ size: 1500, ok: true }] });
ok(treeText(ids.netDiagToolOut).indexOf('1500 B') >= 0, '路径 MTU 渲染');

D.handle({ type: 'netDiagTool', kind: 'tracert', target: 'x', state: 'fail', errorCode: 'badTarget', rows: [] });
ok(treeText(ids.netDiagToolOut).indexOf('目标格式不支持') >= 0, '错误码映射为文案');

/* ---- 连接级深度诊断（2.2.36 · P3） ---- */
ok(ids.netDiagDeepState._text.indexOf('未开启') >= 0, '深度诊断初始为「未开启」');
ok(ids.netDiagDeepStop.hidden === true && ids.netDiagDeepStart.disabled === false, '初始：开始可点、停止隐藏');

sent.length = 0;
ids.netDiagDeepStart.dispatch('click');
const startMsg = sent.find((m) => m && m.cmd === 'netDiagEStats' && m.action === 'start');
ok(!!startMsg, '开始按钮发送 netDiagEStats/start');
ok(ids.netDiagDeepStart.disabled === true && ids.netDiagDeepState._text.indexOf('正在启用') >= 0, '启用中：按钮禁用 + 状态文案');

D.handle({
  type: 'netDiagEStats', active: true, state: 'active', errorCode: '', since: '2026-12-12 10:00:00',
  flows: [
    { pid: 1234, name: 'chrome.exe', local: '10.0.0.2:51000', remote: '203.0.113.5:443',
      cwnd: 65536, ssthresh: 262144, rwnd: 0, zeroWin: true, rtt: 21.5, dupAck: 3, reorder: 0,
      bytesIn: 1048576, bytesOut: 4096 },
    { pid: 5678, name: 'game.exe', local: '10.0.0.2:51001', remote: '203.0.113.6:443',
      cwnd: null, ssthresh: null, rwnd: null, zeroWin: null, rtt: null, dupAck: null, reorder: null,
      bytesIn: null, bytesOut: null }
  ]
});
const dState = ids.netDiagDeepState._text;
ok(dState.indexOf('2026-12-12 10:00:00') >= 0 && dState.indexOf('自启用起') >= 0, 'active 状态带 since（自启用起口径）');
ok(ids.netDiagDeepStart.disabled === true && ids.netDiagDeepStop.hidden === false, 'active：开始禁用、停止可见');
const dTable = ids.netDiagDeepTable;
const dText = treeText(dTable);
ok(dTable.children.length === 3, '深度表 = 表头 + 2 条连接', '实际 ' + dTable.children.length);
ok(dText.indexOf('chrome.exe') >= 0 && dText.indexOf('203.0.113.5:443') >= 0, '连接渲染进程名与本地→远端');
ok(dText.indexOf('64.0 KB') >= 0 && dText.indexOf('256.0 KB') >= 0, 'cwnd / ssthresh 按字节渲染');
ok(dText.indexOf('21.5 ms') >= 0, 'RTT 渲染');
ok(dText.indexOf('1.0 MB') >= 0, '自启用起收/发字节渲染');
ok(treeClasses(dTable).has('is-zero'), '零窗口行高亮 is-zero');
ok(dTable.children[2] && treeText(dTable.children[2]).indexOf('—') >= 0, '未启用类（null）显示「—」不填 0');
ok(treeText(dTable.children[2]).indexOf('null') < 0, 'null 不会被当成文本渲染');

D.handle({ type: 'netDiagEStats', active: false, state: 'fail', errorCode: 'notElevated', since: '', flows: [] });
ok(ids.netDiagDeepState._text.indexOf('需要管理员权限') >= 0, 'fail/notElevated 如实提示（不做假开关）');
ok(String(ids.netDiagDeepState.className).indexOf('is-bad') >= 0, 'fail 状态用 is-bad');
ok(ids.netDiagDeepTable.children.length === 0 && ids.netDiagDeepStop.hidden === true, 'fail 时清空表格、隐藏停止');

D.handle({ type: 'netDiagEStats', active: false, state: 'off', errorCode: '', since: '', flows: [] });
ok(ids.netDiagDeepState._text.indexOf('未开启') >= 0, 'off 复位于「未开启」');
ok(ids.netDiagDeepStart.disabled === false, 'off 时开始按钮恢复可用');

/* 折叠卡片 = 停止（与页面离开/退出同一条纪律） */
D.handle({ type: 'netDiagEStats', active: true, state: 'active', errorCode: '', since: '2026-12-12 10:00:00', flows: [] });
sent.length = 0;
toggleEl.dispatch('click');
const collapseStop = sent.find((m) => m && m.cmd === 'netDiagEStats' && m.action === 'stop');
ok(!!collapseStop, '卡片收起（aria-expanded=false）时发 stop，避免后台残留');

sent.length = 0;
ids.netDiagDeepStop.dispatch('click');
ok(sent.length === 1 && sent[0].cmd === 'netDiagEStats' && sent[0].action === 'stop', '停止按钮发送 netDiagEStats/stop');

/* ---- 吞吐压测（2.2.37 · P4） ---- */
ok(ids.netDiagIperfState._text.indexOf('未开始') >= 0, '压测初始状态「未开始」');
ok(ids.netDiagIperfRun.disabled === false && ids.netDiagIperfStop.hidden === true, '初始：开始可点、停止隐藏');
ok(treeText(ids.netDiagIperfOut).indexOf('安装并启用') >= 0, '初始提示指向扩展中心安装');

sent.length = 0;
ids.netDiagIperfTarget.value = '';
ids.netDiagIperfRun.dispatch('click');
ok(sent.length === 0, '空目标不发命令');
ok(treeText(ids.netDiagIperfOut).indexOf('对端格式不支持') >= 0, '空目标提示格式问题');

ids.netDiagIperfTarget.value = '192.168.1.9';
ids.netDiagIperfSeconds.value = '99';
sent.length = 0;
ids.netDiagIperfRun.dispatch('click');
const iperfRun = sent.find((m) => m && m.cmd === 'netDiagIperf' && m.action === 'run');
ok(!!iperfRun && iperfRun.target === '192.168.1.9' && iperfRun.seconds === 30, '开始压测发送命令并把时长夹到 30 秒');
ok(ids.netDiagIperfRun.disabled === true && ids.netDiagIperfStop.hidden === false, '运行中：开始禁用、停止可见');

D.handle({ type: 'netDiagIperf', state: 'running', target: '192.168.1.9', seconds: 10, streams: 1 });
ok(ids.netDiagIperfState._text.indexOf('压测进行中') >= 0, 'running 状态文案');
ok(treeText(ids.netDiagIperfOut).indexOf('10 秒') >= 0, 'running 提示带时长');

D.handle({ type: 'netDiagIperf', state: 'ok', goodputMbps: 940.5, streams: 2, bytes: 1200000000, seconds: 10, protocol: 'TCP', lossPct: null, errorCode: '', note: '' });
const okOut = treeText(ids.netDiagIperfOut);
ok(okOut.indexOf('940.5 Mbps') >= 0, '结果渲染吞吐');
ok(okOut.indexOf('并发流') >= 0 && okOut.indexOf('2') >= 0, '结果渲染流数');
ok(okOut.indexOf('TCP') >= 0 && okOut.indexOf('10 s') >= 0, '结果渲染协议与时长');
ok(ids.netDiagIperfState._text.indexOf('压测完成') >= 0, '完成状态文案');

D.handle({ type: 'netDiagIperf', state: 'fail', errorCode: 'notInstalled', note: '' });
ok(treeText(ids.netDiagIperfOut).indexOf('扩展中心安装') >= 0, '未安装时指向扩展中心');
ok(String(ids.netDiagIperfState.className).indexOf('is-bad') >= 0, '失败状态 is-bad');

sent.length = 0;
ids.netDiagIperfStop.dispatch('click');
ok(sent.length === 1 && sent[0].cmd === 'netDiagIperf' && sent[0].action === 'stop', '停止按钮发送 stop');

/* ---- 诊断向导（2.2.37 · P4） ---- */
ok(!!(D.wizard && D.wizard.steps === 5), '向导共 5 步');
ok(ids.netDiagWizardPos._text.indexOf('1 / 5') >= 0, '初始在第 1 步');
ok(ids.netDiagWizardPrev.disabled === true, '第 1 步时「上一步」禁用');

D.handle({
  type: 'netDiag', at: 't', state: 'ok', missing: [],
  ifs: [{ ifIndex: 5, name: 'WLAN', kind: 'wifi', status: 'Up', linkSpeedBps: 866700000,
    utilPct: 72.3, utilPeak: 80, utilAvg: 40, recvBps: 1000, sentBps: 1000,
    recvDiscard: 2, sentDiscard: 1, recvErr: 3, sentErr: 0 }],
  host: { retransRate: 1.2, tcpTimeoutsDelta: 4, tcpTimeoutsTotal: 100, lossRecoveryDelta: 0, dupSegDelta: 0,
    closedWinDelta: 0, outsideWinDelta: 0, dpcPerCpu: [], interruptsPerCpu: [], qosDropped: null }
});
D.wizard.go(0);
ok(treeText(ids.netDiagWizardBody).indexOf('先确认物理上限') >= 0, '第 1 步标题渲染');
ok(treeText(ids.netDiagWizardBody).indexOf('72.3%') >= 0, '第 1 步带实时利用率');
D.wizard.go(1);
ok(treeText(ids.netDiagWizardBody).indexOf('重传率 1.2%') >= 0 && treeText(ids.netDiagWizardBody).indexOf('+4') >= 0, '第 2 步带重传率与超时增量');
D.wizard.go(2);
ok(treeText(ids.netDiagWizardBody).indexOf('错包 3') >= 0 && treeText(ids.netDiagWizardBody).indexOf('丢弃 3') >= 0, '第 3 步带错包与丢弃合计');
D.wizard.go(4);
ok(treeText(ids.netDiagWizardBody).indexOf('暂无数据') >= 0, '未开深度诊断时第 5 步如实「暂无数据」');
D.handle({ type: 'netDiagEStats', active: true, state: 'active', since: 't', flows: [
  { name: 'a', zeroWin: true, cwnd: 1 }, { name: 'b', zeroWin: false, cwnd: 2 }] });
ok(treeText(ids.netDiagWizardBody).indexOf('2 条连接') >= 0 && treeText(ids.netDiagWizardBody).indexOf('零窗口 1 条') >= 0, '第 5 步带连接数与零窗口计数');
ok(ids.netDiagWizardNext.disabled === true && ids.netDiagWizardPrev.disabled === false, '最后一步：下一步禁用、上一步可用');
ids.netDiagWizardPrev.dispatch('click');
ok(ids.netDiagWizardPos._text.indexOf('4 / 5') >= 0, '点上一步回到第 4 步');

/* 纪律：无 setInterval / 无网络请求 */
const src = fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'netdiag.js'), 'utf8');
ok(src.indexOf('setInterval') < 0, '不用 setInterval（刷新由宿主推送驱动）');
ok(src.indexOf('localStorage') < 0 && src.indexOf('sessionStorage') < 0, '深度诊断不落盘（无本地存储调用）');
ok(src.indexOf('fetch(') < 0 && src.indexOf('XMLHttpRequest') < 0, '不发任何网络请求');

console.log('');
console.log('结果：' + pass + ' 通过 / ' + fail + ' 失败');
process.exit(fail > 0 ? 1 : 0);
