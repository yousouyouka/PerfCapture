/* bridge 转发探针（2.2.33 · P1）：走真实 ui/js/bridge.js 的 handleMessage 分发，
   断言 netDiag 被转发到 PerfNetDiag.handle —— 2.2.1（netTotals 静默丢包）的老坑必须有守卫。
   不直接调 PerfNetDiag.handle，那验证不了 bridge 的 switch 白名单。 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

let pass = 0, fail = 0;
function ok(cond, name, extra) {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name + (extra ? ' —— ' + extra : '')); }
}

class FakeEl {
  constructor(tag) {
    this.tagName = tag; this.children = []; this.className = '';
    this._text = ''; this.dataset = {}; this.attrs = {};
    this.hidden = false; this.style = {};
  }
  appendChild(c) { this.children.push(c); return c; }
  addEventListener() { }
  querySelectorAll() { return []; }
  querySelector() { return null; }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  setAttribute() { }
  getAttribute() { return null; }
  get firstChild() { return this.children.length ? this.children[0] : null; }
  classList = {
    add() { }, remove() { }, toggle() { }
  };
}

const anyEl = () => new FakeEl('div');
const documentStub = {
  getElementById: () => anyEl(),
  createElement: (t) => anyEl(),
  querySelector: () => null,
  querySelectorAll: () => [],
  addEventListener() { },
  body: anyEl(),
};

const ctx = {
  document: documentStub,
  window: { addEventListener() { }, chrome: undefined },
  console,
  setTimeout,
  clearTimeout,
  setInterval,
  clearInterval,
};
ctx.window.window = ctx.window;
vm.createContext(ctx);

const bridgeSrc = fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'bridge.js'), 'utf8');
vm.runInContext(bridgeSrc, ctx, { filename: 'bridge.js' });

/* 关键：netDiag 分发前 bridge.js 顶部/switch 里不能引用未定义函数而炸掉 */
let calls = 0;
const seen = [];
ctx.window.PerfNetDiag = { handle: function (msg) { calls++; seen.push(msg && msg.type); if (!msg || (msg.type !== 'netDiag' && msg.type !== 'netDiagTool' && msg.type !== 'netDiagEStats' && msg.type !== 'netDiagIperf')) throw new Error('bad msg'); } };

/* 1. 未知类型不抛 */
let threw = false;
try { ctx.handleMessage({ type: '__nope__' }); } catch (e) { threw = true; }
ok(!threw, '未知消息类型不抛异常');

/* 2. netDiag 被转发（不是静默丢弃） */
ctx.handleMessage({ type: 'netDiag', at: 't', ifs: [{ ifIndex: 5 }], host: {}, state: 'partial', missing: [] });
ok(calls === 1, 'netDiag 经真实 handleMessage 转发到 PerfNetDiag.handle', '实际调用 ' + calls + ' 次');

/* 3. 再次分发仍可达（switch 不消费/不注销） */
ctx.handleMessage({ type: 'netDiag', at: 't2', ifs: [], host: {}, state: 'ok', missing: [] });
ok(calls === 2, '重复分发依然转发');

/* 2.2.35 · P2：系统工具结果也必须转发（否则按钮点了永远没结果） */
ctx.handleMessage({ type: 'netDiagTool', kind: 'wlan', target: '', state: 'ok', errorCode: '', rows: [] });
ok(calls === 3 && seen[2] === 'netDiagTool', 'netDiagTool 经真实 handleMessage 转发');

/* 2.2.36 · P3：连接级 EStats 状态/数据同样必须转发 */
ctx.handleMessage({ type: 'netDiagEStats', active: true, state: 'active', errorCode: '', since: 't', flows: [] });
ok(calls === 4 && seen[3] === 'netDiagEStats', 'netDiagEStats 经真实 handleMessage 转发');

/* 2.2.37 · P4：iperf3 压测结果/状态 */
ctx.handleMessage({ type: 'netDiagIperf', state: 'ok', goodputMbps: 940.5, streams: 2, protocol: 'TCP' });
ok(calls === 5 && seen[4] === 'netDiagIperf', 'netDiagIperf 经真实 handleMessage 转发');

/* 4. 静态守卫：switch 白名单里存在 netDiag / netDiagTool / netDiagEStats 分支 */
const src = fs.readFileSync(path.join(__dirname, '..', 'ui', 'js', 'bridge.js'), 'utf8');
ok(/case 'netDiag':\s*if \(window\.PerfNetDiag\) window\.PerfNetDiag\.handle\(msg\); break;/.test(src),
  'bridge.js 含 case \'netDiag\' 分支（静态守卫）');
ok(/case 'netDiagTool':\s*if \(window\.PerfNetDiag\) window\.PerfNetDiag\.handle\(msg\); break;/.test(src),
  'bridge.js 含 case \'netDiagTool\' 分支（静态守卫）');
ok(/case 'netDiagEStats':\s*if \(window\.PerfNetDiag\) window\.PerfNetDiag\.handle\(msg\); break;/.test(src),
  'bridge.js 含 case \'netDiagEStats\' 分支（静态守卫）');
ok(/case 'netDiagIperf':\s*if \(window\.PerfNetDiag\) window\.PerfNetDiag\.handle\(msg\); break;/.test(src),
  'bridge.js 含 case \'netDiagIperf\' 分支（静态守卫）');

console.log('');
console.log('结果：' + pass + ' 通过 / ' + fail + ' 失败');
process.exit(fail > 0 ? 1 : 0);
