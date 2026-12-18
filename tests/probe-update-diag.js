/* 更新下载诊断前端探针（B5）：用最小 DOM 桩驱动 ui/js/update.js，
   断言失败态诊断区渲染、复制诊断信息文本格式、复制下载链接。 */
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const root = path.join(__dirname, '..');
let fail = 0;
function ok(cond, label, detail) {
  if (cond) console.log('  \u2705 ' + label);
  else { console.log('  \u274c ' + label + (detail ? ' \u2014 ' + detail : '')); fail++; }
}

function makeEl(id) {
  const el = {
    id: id || '', hidden: false, textContent: '', disabled: false, checked: true, className: '',
    style: {}, children: [], listeners: {}, options: [], value: '',
    addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); },
    appendChild(c) { this.children.push(c); return c; },
    select() { }, focus() { }, click() { (this.listeners.click || []).forEach((fn) => fn({ target: this })); },
    querySelector() { return null; }, querySelectorAll() { return []; }
  };
  return el;
}

const ids = {};
const idList = ['updateBanner', 'updateBannerText', 'btnUpdateMain', 'btnUpdateSkip', 'updateStatus', 'btnCheckUpdate',
  'chkUpdateAuto', 'updModal', 'updModalText', 'updModalYes', 'updModalNo', 'updProgress', 'updProgressBar',
  'updProgressPct', 'updDiag', 'updDiagList', 'btnUpdCopyDiag', 'btnUpdCopyLink', 'sidebarVersion'];
idList.forEach((id) => { ids[id] = makeEl(id); });
ids.sidebarVersion.textContent = 'v2.2.44';

const copied = [];
const sent = [];
const documentStub = {
  getElementById(id) { return ids[id] || null; },
  createElement() { return makeEl(''); },
  querySelector() { return null; },
  body: makeEl('body'),
  execCommand() { return true; }
};

const zhDiag = {
  'update.diag.routeDirect': '直连',
  'update.diag.stateChosen': '已选中', 'update.diag.stateHealthy': '正常', 'update.diag.stateSlow': '偏慢',
  'update.diag.stateTimeout': '取样超时', 'update.diag.stateUnsupported': '不支持分段',
  'update.diag.stateUnreachable': '不可达', 'update.diag.stateUnmeasured': '未取样',
  'update.diag.stateFailed': '失败', 'update.diag.stateNotProbed': '未探测',
  'update.diag.copied': '已复制诊断信息', 'update.diag.linkCopied': '已复制下载链接'
};
const sandbox = {
  console,
  setTimeout, clearTimeout,
  Promise,
  navigator: { clipboard: { writeText(txt) { copied.push(String(txt)); return Promise.resolve(); } } },
  document: documentStub,
  t: (k, fb) => Object.prototype.hasOwnProperty.call(zhDiag, k) ? zhDiag[k] : fb,
  send: (m) => sent.push(m),
  fmtBytes: (b) => {
    const v = Number(b) || 0;
    if (v >= 1048576) return (v / 1048576).toFixed(1) + ' MB';
    if (v >= 1024) return (v / 1024).toFixed(1) + ' KB';
    return Math.round(v) + ' B';
  }
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;

const code = fs.readFileSync(path.join(root, 'ui/js/update.js'), 'utf8');
vm.runInNewContext(code, sandbox, { filename: 'update.js' });
ok(sandbox.PerfUpdate && typeof sandbox.PerfUpdate.handle === 'function', 'update.js 已加载并提供 PerfUpdate.handle');

function tick(ms) { return new Promise((r) => setTimeout(r, ms || 5)); }

(async () => {
  // 1) available：有下载链接，诊断区仍隐藏
  sandbox.PerfUpdate.handle({
    state: 'available', version: '2.2.44', name: 'PerfCapture-Setup-2.2.44.exe', size: 1024, sha256: 'x',
    urls: ['https://cdn.jsdelivr.net/gh/a/b@updates/bin/a.zip', 'https://raw.githubusercontent.com/a/b/updates/bin/a.zip']
  });
  ok(ids.updDiag.hidden === true, '非失败态不显示诊断区');

  // 2) error + sourceList：渲染每源一行
  sandbox.PerfUpdate.handle({
    state: 'error', detail: 'NO_SOURCE', hint: 'update.hint.download', current: '2.2.44', proxyLabel: 'proxy(127.0.0.1:7890)',
    sourceList: [
      { host: 'cdn.jsdelivr.net', assetKind: 'setup', route: 'none', status: 206, ttfbMs: 120, bps: 850000, state: 'chosen', chosen: true },
      { host: 'raw.githubusercontent.com', assetKind: 'setup', route: 'proxy(127.0.0.1:7890)', status: 0, ttfbMs: 12, bps: 8000, state: 'slow', chosen: false }
    ]
  });
  ok(ids.updDiag.hidden === false, '失败态且带 sourceList 时显示诊断区');
  ok(ids.updDiagList.children.length === 2, '诊断区逐源渲染 2 行', '实际 ' + ids.updDiagList.children.length);
  const r0 = ids.updDiagList.children[0];
  const r1 = ids.updDiagList.children[1];
  ok(r0.children.length === 2 && r0.children[0].textContent === 'cdn.jsdelivr.net', '第 1 行 host 正确');
  ok(r0.children[1].textContent.indexOf('直连') >= 0 && r0.children[1].textContent.indexOf('已选中') >= 0 &&
     r0.children[1].textContent.indexOf('120 ms') >= 0 && r0.children[1].textContent.indexOf('/s') >= 0,
     '第 1 行展示路由/状态/耗时/速率', r0.children[1].textContent);
  ok(r0.className.indexOf('is-chosen') >= 0 && r1.className.indexOf('is-chosen') < 0, '选中行高亮标记正确');
  ok(r1.children[1].textContent.indexOf('proxy(127.0.0.1:7890)') >= 0 && r1.children[1].textContent.indexOf('偏慢') >= 0,
     '第 2 行展示代理路由与慢源状态', r1.children[1].textContent);
  ok(ids.btnUpdCopyLink.hidden === false, '有下载链接时显示“复制下载链接”');

  // 3) 复制诊断信息（机器可读格式）
  ids.btnUpdCopyDiag.click();
  await tick();
  const diag = copied[copied.length - 1] || '';
  ok(diag.startsWith('PerfCapture 2.2.44 \u00b7 proxy=proxy(127.0.0.1:7890) \u00b7 asset=setup'), '诊断首行含版本/代理/资产', diag.split('\n')[0]);
  ok(diag.indexOf('cdn.jsdelivr.net via direct chosen ttfb=120ms speed=850000B/s') >= 0, '诊断含选中源行（direct/chosen/ttfb/speed）', diag);
  ok(diag.indexOf('raw.githubusercontent.com via proxy(127.0.0.1:7890) slow ttfb=12ms speed=8000B/s') >= 0, '诊断含慢源行（路由标签/中文状态映射为英文机器值）', diag);
  ok(ids.btnUpdCopyDiag.textContent === '已复制诊断信息', '复制后按钮短暂显示已复制文案');

  // 4) 复制下载链接
  ids.btnUpdCopyLink.click();
  await tick();
  const links = copied[copied.length - 1] || '';
  ok(links.split('\n').length === 2 && links.indexOf('cdn.jsdelivr.net') >= 0 && links.indexOf('raw.githubusercontent.com') >= 0,
     '复制下载链接为逐行候选 URL', links);

  // 5) 回到 latest：诊断区隐藏、旧行清空
  sandbox.PerfUpdate.handle({ state: 'latest', version: '2.2.44' });
  ok(ids.updDiag.hidden === true && ids.updDiagList.textContent === '', '离开失败态后诊断区隐藏且清空列表');

  console.log('');
  if (fail) { console.log('== 更新下载诊断前端探针失败 ' + fail + ' 项 =='); process.exit(1); }
  console.log('== 更新下载诊断前端探针全部通过 ==');
  process.exit(0);
})();
