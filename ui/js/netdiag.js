'use strict';
/* 网络诊断卡（2.2.33 · P1）
   口径（规划 §0.2）：数据全部来自宿主 netDiag 推送（1 Hz）——
   - 利用率 = 单方向峰值速率 ×8 ÷ 协商速率（全双工按 max，不用 sum）；
   - 错包/丢包/超时/重复段都是「距上次采样的增量」，不是开机总量（total 只进 title）；
   - 拿不到的字段显示「—」+ missing 原因码映射的文案，绝不显示 0。
   页面无定时器；进出页面由宿主门控（页面关闭宿主即停采样）。
   时间轴：本地环形缓冲 300 点（约 5 分钟），条带只画最近 60 秒。 */
(function () {
  const RING_MAX = 300;      // 与宿主 window.points 契约一致
  const STRIP_MAX = 60;      // 条带只画最近 60 秒
  /* missing 原因码的回退文案（与 i18n 的 netdiag.m.* 一致；i18n 缺键时兜底，不让裸码见人） */
  const MISSING_FALLBACK = {
    retrans: '重传率待采样',
    tcpTimeouts: 'TCP 超时待采样',
    lossRecovery: '丢包恢复待采样',
    dupSeg: '重复段待采样',
    closedWin: '零窗口待采样',
    outsideWin: '窗口外丢弃待采样',
    qosDropped: '无 QoS 策略命中',
    dpc: 'DPC 待低频采样',
    mtu: 'MTU 待低频采样'
  };
  const state = {
    diag: null,
    ringUtil: new Map(),     // ifIndex -> [utilPct...] 最新在尾
    ringRetrans: [],         // 重传率序列（宿主级）
    deep: { active: false, starting: false, flows: [] },
    iperf: { running: false },
    wizard: { index: 0 }
  };

  function $(id) { return document.getElementById(id); }
  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }
  /* 文案走全局 t（i18n.js 提供）；探针桩里可能是空实现，回退到 fb */
  function tx(k, fb) {
    try { const v = t(k, fb); return (v == null || v === k) ? fb : v; } catch (e) { return fb; }
  }
  function fmtPct(v) { return (v == null) ? '—' : (Number(v).toFixed(1) + '%'); }
  function fmtCount(v) { return (v == null) ? '—' : String(Math.round(Number(v))); }
  function fmtRate(bps) {
    if (bps == null) return '—';
    const units = ['B/s', 'KB/s', 'MB/s', 'GB/s'];
    let n = Number(bps), i = 0;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
    return (i === 0 ? String(Math.round(n)) : n.toFixed(1)) + ' ' + units[i];
  }
  function fmtBpsBits(bps) {
    if (bps == null || !(Number(bps) > 0)) return '—';
    const units = ['bps', 'Kbps', 'Mbps', 'Gbps'];
    let n = Number(bps), i = 0;
    while (n >= 1000 && i < units.length - 1) { n /= 1000; i += 1; }
    return (i === 0 ? String(Math.round(n)) : n.toFixed(1)) + ' ' + units[i];
  }
  /* 字节数（不是速率）：用于 cwnd / ssthresh / rwnd / 自启用起收发 */
  function fmtBytes(b) {
    if (b == null) return '—';
    const units = ['B', 'KB', 'MB', 'GB'];
    let n = Number(b), i = 0;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
    return (i === 0 ? String(Math.round(n)) : n.toFixed(1)) + ' ' + units[i];
  }

  function pushRing(map, key, v) {
    if (v == null) return;
    let a = map.get(String(key));
    if (!a) { a = []; map.set(String(key), a); }
    a.push(Number(v));
    while (a.length > RING_MAX) a.shift();
  }

  function ringStrip(values, levelMap) {
    const strip = el('span', 'ntd-strip');
    const tail = values.slice(-STRIP_MAX);
    for (let i = 0; i < STRIP_MAX; i++) {
      const b = el('i');
      const v = tail[i];
      if (v != null) {
        b.style.height = Math.max(8, Math.round(Number(v))) + '%';
        if (levelMap) { const c = levelMap(Number(v)); if (c) b.className = c; }
      }
      strip.appendChild(b);
    }
    return strip;
  }

  function utilLevel(v) { return v >= 85 ? 'is-crit' : (v >= 70 ? 'is-warn' : ''); }

  function metricRow(label, value, tip, extraCls) {
    const row = el('div', 'ntd-mrow' + (extraCls ? ' ' + extraCls : ''));
    const l = el('span', 'ntd-mlabel', label);
    if (tip) l.setAttribute('title', tip);
    row.appendChild(l);
    row.appendChild(el('span', 'ntd-mvalue', value));
    return row;
  }

  function renderIfRow(it) {
    const row = el('div', 'ntd-if');
    const down = (it.status && String(it.status).toLowerCase() !== 'up');
    const head = el('div', 'ntd-if-head');
    head.appendChild(el('span', 'ntd-if-name', String(it.name || ('ifIndex ' + it.ifIndex))));
    if (down) head.appendChild(el('span', 'ntd-if-down', tx('netdiag.down', '已断开')));
    head.appendChild(el('span', 'ntd-if-link', fmtBpsBits(it.linkSpeedBps)));
    row.appendChild(head);

    const main = el('div', 'ntd-if-main');
    const utilBox = el('div', 'ntd-if-util');
    const uTxt = el('span', 'ntd-util-big' + (it.utilPct != null && Number(it.utilPct) >= 85 ? ' is-crit' : (it.utilPct != null && Number(it.utilPct) >= 70 ? ' is-warn' : '')),
      down ? '—' : fmtPct(it.utilPct));
    uTxt.setAttribute('title', tx('netdiag.tipUtil', '利用率 = 单方向最大速率×8 ÷ 协商速率（全双工按 max）'));
    utilBox.appendChild(uTxt);
    utilBox.appendChild(el('span', 'ntd-util-sub',
      tx('netdiag.utilPeak', '峰值') + ' ' + fmtPct(it.utilPeak) + ' · ' +
      tx('netdiag.utilAvg', '均值') + ' ' + fmtPct(it.utilAvg)));
    main.appendChild(utilBox);
    const rates = el('div', 'ntd-if-rates');
    rates.appendChild(el('div', 'ntd-rate', '↓ ' + fmtRate(it.recvBps)));
    rates.appendChild(el('div', 'ntd-rate', '↑ ' + fmtRate(it.sentBps)));
    main.appendChild(rates);
    const nums = el('div', 'ntd-if-nums');
    nums.appendChild(metricRow(tx('netdiag.dropRecv', '收丢弃'), fmtCount(it.recvDiscard), tx('netdiag.tipDelta', '增量 = 距上次采样；首次读取无增量')));
    nums.appendChild(metricRow(tx('netdiag.dropSent', '发丢弃'), fmtCount(it.sentDiscard)));
    nums.appendChild(metricRow(tx('netdiag.errRecv', '收错误'), fmtCount(it.recvErr)));
    nums.appendChild(metricRow(tx('netdiag.errSent', '发错误'), fmtCount(it.sentErr)));
    if (it.mtu != null) nums.appendChild(metricRow('MTU', String(it.mtu)));
    main.appendChild(nums);
    row.appendChild(main);

    const ru = state.ringUtil.get(String(it.ifIndex)) || [];
    row.appendChild(ringStrip(ru, utilLevel));
    return row;
  }

  function renderHostBlock(h) {
    const box = el('div', 'ntd-host');
    box.appendChild(metricRow(tx('netdiag.retrans', '重传率'), fmtPct(h.retransRate), tx('netdiag.tipRetrans', '重传段 ÷ 发送段；只反映本机 TCP 协议栈')));
    /* total（自开机累计）必须拼在 tx 之外：tx 的回退文案在 i18n 键存在时不会生效，拼里面会被覆盖 */
    const tTip = tx('netdiag.tipTimeouts', '重传超时次数') + '；total=' +
      (h.tcpTimeoutsTotal == null ? '—' : h.tcpTimeoutsTotal) + '（自开机累计）';
    const tRow = metricRow(tx('netdiag.timeouts', 'TCP 超时'), fmtCount(h.tcpTimeoutsDelta), tTip);
    box.appendChild(tRow);
    box.appendChild(metricRow(tx('netdiag.lossRecovery', '丢包恢复'), fmtCount(h.lossRecoveryDelta)));
    box.appendChild(metricRow(tx('netdiag.dupSeg', '重复段'), fmtCount(h.dupSegDelta)));
    box.appendChild(metricRow(tx('netdiag.closedWin', '零窗口'), fmtCount(h.closedWinDelta)));
    box.appendChild(metricRow(tx('netdiag.outsideWin', '窗口外丢弃'), fmtCount(h.outsideWinDelta)));
    if (h.dpcPerCpu && h.dpcPerCpu.length) {
      const top = h.dpcPerCpu.slice().sort(function (a, b) { return (b.value || 0) - (a.value || 0); }).slice(0, 4);
      const txt = top.map(function (x) { return 'CPU' + x.cpu + ' ' + (x.value == null ? '—' : x.value) + '/s'; }).join(' · ');
      const r = metricRow(tx('netdiag.dpc', '网卡 DPC/中断（按核）'), txt, tx('netdiag.tipDpc', '网卡驱动每核排队 DPC，持续偏高可能是网卡/驱动问题'));
      box.appendChild(r);
      box.appendChild(el('div', 'ntd-lf-note', tx('netdiag.tipLowFreq', '低频采样（约 45 秒一次）')));
    }
    box.appendChild(metricRow(tx('netdiag.qosDrop', 'QoS 丢包'), h.qosDropped == null ? '—' : fmtCount(h.qosDropped)));
    /* 2.2.35 · P2：低资源丢包指示——语义是驱动因资源不足丢弃的收包速率，不是 ring buffer 容量 */
    box.appendChild(metricRow(tx('netdiag.lowRes', '低资源丢包'),
      h.lowResRecv == null ? '—' : (fmtCount(h.lowResRecv) + '/s'),
      tx('netdiag.tipLowRes', '驱动因资源不足丢弃的收包速率；不是缓冲区容量或占用率')));
    box.appendChild(ringStrip(state.ringRetrans, utilLevel));
    return box;
  }

  function render() {
    const body = $('netDiagBody');
    if (!body) return;
    while (body.firstChild) body.removeChild(body.firstChild);
    const m = state.diag;
    if (!m || !m.ifs || m.ifs.length === 0) {
      const empty = el('div', 'net-empty');
      empty.appendChild(el('div', 'nt-empty-main', tx('netdiag.noData', '暂无诊断数据')));
      empty.appendChild(el('div', 'nt-empty-sub', tx('netdiag.noDataSub', '产生流量并保持本页打开后显示')));
      body.appendChild(empty);
      return;
    }
    const ifsBox = el('div', 'ntd-ifs');
    m.ifs.forEach(function (it) { ifsBox.appendChild(renderIfRow(it)); });
    body.appendChild(ifsBox);
    if (m.host) body.appendChild(renderHostBlock(m.host));
    body.appendChild(el('div', 'ntd-caliber', tx('netdiag.caliber',
      '口径：利用率为单方向峰值 ÷ 协商速率；重传/丢弃是本机协议栈总量，不是单连接数据')));
    if (m.missing && m.missing.length) {
      const txt = m.missing.map(function (c) { return tx('netdiag.m.' + c, MISSING_FALLBACK[c] || c); }).join('、');
      const note = el('div', 'ntd-note', tx('netdiag.partial', '部分指标暂缺') + '：' + txt);
      note.setAttribute('role', 'status');
      body.appendChild(note);
    }
  }

  /* ---------- 系统工具（2.2.35 · P2）：tracert / pathping / rtt / pmtu / wlan ---------- */
  /* 按钮只发命令，执行全在宿主异步 runspace；这里不跑任何网络请求，也不自建定时器。 */
  const TOOL_LABEL = {
    tracert: 'netdiag.tool.tracert', pathping: 'netdiag.tool.pathping',
    rtt: 'netdiag.tool.rtt', pmtu: 'netdiag.tool.pmtu', wlan: 'netdiag.tool.wlan'
  };
  const TOOL_ERR = {
    badTarget: '目标格式不支持（只接受 IP 或域名）',
    ipv6Unsupported: '路径 MTU 暂只支持 IPv4',
    timeout: '执行超时',
    cancelled: '已停止',
    noData: '没有解析到结果',
    noReply: '目标无响应',
    pmtuBlackhole: '1200 字节也不通，路径可能阻断 ICMP',
    busy: '已有任务在运行',
    badTool: '未知工具',
    exception: '执行失败（详见日志）'
  };
  /* i18n 缺键时的兜底标签：不让裸 key（ssid / recv）见人 */
  const WLAN_LABEL = {
    ssid: 'SSID', state: '状态', signal: '信号',
    recv: '接收速率', sent: '发送速率', channel: '信道', radio: '无线电类型'
  };

  function postCmd(msg) {
    try { if (typeof send === 'function') send(msg); } catch (e) { }
  }
  function toolOut() { return $('netDiagToolOut'); }

  function setToolRunning(on) {
    const run = $('netDiagToolRun'), stop = $('netDiagToolStop');
    const sel = $('netDiagToolSel'), inp = $('netDiagToolTarget');
    if (run) run.disabled = !!on;
    if (stop) stop.hidden = !on;
    if (sel) sel.disabled = !!on;
    if (inp) inp.disabled = !!on || (sel && sel.value === 'wlan');
  }

  function syncToolTarget() {
    const sel = $('netDiagToolSel'), inp = $('netDiagToolTarget');
    if (!sel || !inp) return;
    const isWlan = sel.value === 'wlan';
    inp.disabled = isWlan;
    if (isWlan) inp.value = '';
    inp.placeholder = tx('netdiag.toolTarget', '输入 IP 或域名');
    try { inp.setAttribute('aria-label', inp.placeholder); } catch (e) { }
  }

  function renderToolState(text, isErr) {
    const out = toolOut();
    if (!out) return;
    while (out.firstChild) out.removeChild(out.firstChild);
    out.appendChild(el('div', 'ntd-tool-msg' + (isErr ? ' is-err' : ''), text));
  }

  function runTool() {
    const sel = $('netDiagToolSel'), inp = $('netDiagToolTarget');
    if (!sel) return;
    const tool = sel.value;
    const target = (inp && !inp.disabled) ? String(inp.value || '').trim() : '';
    if (tool !== 'wlan' && !target) {
      renderToolState(tx('netdiag.err.needTarget', '请输入 IP 或域名'), true);
      return;
    }
    setToolRunning(true);
    renderToolState(tx('netdiag.toolRunning', '正在运行…') + (target ? (' · ' + target) : ''), false);
    postCmd({ cmd: 'netDiagTool', action: 'run', tool: tool, target: target });
  }

  function stopTool() {
    renderToolState(tx('netdiag.toolStopping', '正在停止…'), false);
    postCmd({ cmd: 'netDiagTool', action: 'stop' });
  }

  function renderHopRows(out, msg) {
    const rows = msg.rows || [];
    rows.forEach(function (r) {
      const row = el('div', 'ntd-hop' + (msg.kind === 'pathping' ? ' is-pathping' : '') + (r.jump ? ' is-jump' : ''));
      row.appendChild(el('span', 'ntd-hop-n', String(r.hop)));
      if (msg.kind === 'tracert') {
        const cells = r.rtt || [null, null, null];
        cells.forEach(function (v) { row.appendChild(el('span', 'ntd-hop-rtt', v == null ? '*' : (v + ' ms'))); });
      } else {
        row.appendChild(el('span', 'ntd-hop-rtt', r.rtt == null ? '*' : (r.rtt + ' ms')));
        row.appendChild(el('span', 'ntd-hop-loss', r.loss == null ? '—' : (r.loss + '%')));
      }
      row.appendChild(el('span', 'ntd-hop-addr' + (r.addr ? '' : ' is-muted'), r.addr || tx('netdiag.timeout', '请求超时')));
      out.appendChild(row);
      if (r.jump) {
        out.appendChild(el('div', 'ntd-hop-hint',
          tx('netdiag.hintHopJump', '该跳比上一跳高 50ms 以上：可能是跨网或拥塞节点（仅提示，不构成结论）')));
      }
    });
  }

  function renderRttRows(out, msg) {
    const s = msg.summary || {};
    const head = el('div', 'ntd-tool-summary');
    head.appendChild(el('span', '', tx('netdiag.avg', '平均') + ' ' + (s.avg == null ? '—' : (s.avg + ' ms'))));
    head.appendChild(el('span', '', tx('netdiag.jitter', '抖动') + ' ' + (s.jitter == null ? '—' : (s.jitter + ' ms'))));
    head.appendChild(el('span', '', tx('netdiag.loss', '丢包') + ' ' + (s.lossPct == null ? '—' : (s.lossPct + '%'))));
    out.appendChild(head);
    const strip = el('div', 'ntd-tool-rtt');
    (msg.rows || []).forEach(function (r) {
      const b = el('i', r.ok ? '' : 'is-bad');
      b.style.height = Math.max(8, Math.min(100, (Number(r.rtt) || 0) / 2)) + '%';
      try { b.setAttribute('title', r.ok ? (r.rtt + ' ms') : tx('netdiag.timeout', '请求超时')); } catch (e) { }
      strip.appendChild(b);
    });
    out.appendChild(strip);
  }

  function renderPmtu(out, msg) {
    const s = msg.summary || {};
    const line = el('div', 'ntd-tool-big');
    line.appendChild(el('span', 'ntd-tool-big-v', s.mtu == null ? '—' : (s.mtu + ' B')));
    if (msg.note === 'capped') {
      line.appendChild(el('span', 'ntd-tool-inline', tx('netdiag.pmtuCapped', '1500 字节可通；实际 MTU 可能更大')));
    }
    out.appendChild(line);
    if (msg.errorCode === 'pmtuBlackhole') {
      out.appendChild(el('div', 'ntd-tool-err',
        tx('netdiag.hintPmtuBlackhole', '1200 字节也不通：可能阻断 ICMP 或链路异常，不能据此断定 MTU 很小')));
    }
  }

  function renderWlan(out, msg) {
    (msg.rows || []).forEach(function (r) {
      const row = el('div', 'ntd-tool-row');
      row.appendChild(el('span', 'ntd-mlabel', tx('netdiag.wlan.' + r.key, WLAN_LABEL[r.key] || r.key)));
      row.appendChild(el('span', 'ntd-mvalue', String(r.value)));
      out.appendChild(row);
    });
    if (msg.note === 'disconnected') {
      out.appendChild(el('div', 'ntd-tool-err', tx('netdiag.wlanDown', '无线未连接（没有读到 SSID）')));
    }
  }

  function renderToolResult(msg) {
    if (!msg) return;
    if (msg.state === 'running') {
      setToolRunning(true);
      renderToolState(tx('netdiag.toolRunning', '正在运行…') + (msg.target ? (' · ' + msg.target) : ''), false);
      return;
    }
    setToolRunning(false);
    const out = toolOut();
    if (!out) return;
    while (out.firstChild) out.removeChild(out.firstChild);
    const head = el('div', 'ntd-tool-head');
    head.appendChild(el('span', 'ntd-tool-kind', tx(TOOL_LABEL[msg.kind] || msg.kind, msg.kind)));
    if (msg.target) head.appendChild(el('span', 'ntd-tool-target', msg.target));
    if (msg.state) {
      const cls = msg.state === 'ok' ? 'is-ok' : (msg.state === 'partial' ? 'is-warn' : 'is-bad');
      head.appendChild(el('span', 'ntd-tool-state ' + cls, tx('netdiag.state.' + msg.state, msg.state)));
    }
    out.appendChild(head);
    if (msg.errorCode) {
      out.appendChild(el('div', 'ntd-tool-err',
        tx('netdiag.err.' + msg.errorCode, TOOL_ERR[msg.errorCode] || msg.errorCode)));
    }
    if (msg.kind === 'tracert' || msg.kind === 'pathping') { renderHopRows(out, msg); }
    else if (msg.kind === 'rtt') { renderRttRows(out, msg); }
    else if (msg.kind === 'pmtu') { renderPmtu(out, msg); }
    else if (msg.kind === 'wlan') { renderWlan(out, msg); }
  }

  /* ---------- 连接级深度诊断（2.2.36 · P3） ---------- */
  /* EStats 数据只在本机界面内存出现：不写日志、不进报告、不落盘、不上传。
     计数自「启用该连接」起，界面必须带 since 与口径提示。 */
  const DEEP_ERR = {
    notElevated: '需要管理员权限（请以管理员身份运行）',
    noConnections: '没有可用的已建立连接，请先产生流量',
    enableFailed: '系统拒绝启用扩展统计',
    busy: '已有任务在运行'
  };

  function renderDeep(msg) {
    const start = $('netDiagDeepStart'), stop = $('netDiagDeepStop');
    const stateEl = $('netDiagDeepState'), table = $('netDiagDeepTable');
    const st = msg.state || 'off';
    const busy = st === 'starting' || msg.active === true;
    if (start) start.disabled = busy;
    if (stop) stop.hidden = !(msg.active === true);
    if (stateEl) {
      let txt = tx('netdiag.deepOff', '未开启');
      if (st === 'starting') txt = tx('netdiag.deepStarting', '正在启用…');
      else if (msg.active === true) {
        txt = tx('netdiag.deepActive', '深度诊断进行中');
        if (msg.since) txt += ' · ' + tx('netdiag.deepSince', '自启用起') + ' ' + msg.since;
      } else if (st === 'fail') {
        txt = tx('netdiag.err.' + msg.errorCode, DEEP_ERR[msg.errorCode] || tx('netdiag.deepFail', '启用失败'));
      }
      stateEl.textContent = txt;
      stateEl.className = 'ntd-tool-state ' + (msg.active ? 'is-ok' : (st === 'fail' ? 'is-bad' : ''));
    }
    if (!table) return;
    while (table.firstChild) table.removeChild(table.firstChild);
    if (msg.active !== true) return;
    const head = el('div', 'ntd-deep-row is-head');
    [
      tx('netdiag.deepProc', '进程'), tx('netdiag.deepPath', '本地 → 远端'),
      'cwnd', 'ssthresh', 'rwnd', 'RTT',
      tx('netdiag.dupAck', 'dupAck'), tx('netdiag.reorder', '重排'),
      tx('netdiag.deepBytes', '收/发')
    ].forEach(function (h) { head.appendChild(el('span', '', h)); });
    table.appendChild(head);
    const flows = msg.flows || [];
    flows.forEach(function (f) {
      const row = el('div', 'ntd-deep-row');
      row.appendChild(el('span', 'ntd-deep-name', f.name || ('PID ' + f.pid)));
      row.appendChild(el('span', 'ntd-deep-path', (f.local || '—') + ' → ' + (f.remote || '—')));
      row.appendChild(el('span', '', fmtBytes(f.cwnd)));
      row.appendChild(el('span', '', fmtBytes(f.ssthresh)));
      row.appendChild(el('span', f.zeroWin ? 'is-zero' : '', fmtBytes(f.rwnd)));
      row.appendChild(el('span', '', f.rtt == null ? '—' : (f.rtt + ' ms')));
      row.appendChild(el('span', '', fmtCount(f.dupAck)));
      row.appendChild(el('span', '', fmtBytes(f.reorder)));
      row.appendChild(el('span', '', '↓' + fmtBytes(f.bytesIn) + ' ↑' + fmtBytes(f.bytesOut)));
      table.appendChild(row);
    });
    if (!flows.length) {
      table.appendChild(el('div', 'ntd-tool-msg', tx('netdiag.deepWaiting', '等待连接数据…')));
    }
  }

  function bindDeep() {
    const start = $('netDiagDeepStart'), stop = $('netDiagDeepStop');
    const card = document.querySelector('.netdiag-card');
    if (start) {
      start.addEventListener('click', function () {
        start.disabled = true;
        state.deep.starting = true;
        renderDeep({ active: false, state: 'starting' });
        postCmd({ cmd: 'netDiagEStats', action: 'start' });
      });
    }
    if (stop) {
      stop.addEventListener('click', function () {
        postCmd({ cmd: 'netDiagEStats', action: 'stop' });
      });
    }
    /* 卡片折叠 = 停止：与宿主「页面离开即禁用」同一条纪律，避免后台残留 */
    const toggle = card ? card.querySelector('.card-toggle') : null;
    if (toggle) {
      toggle.addEventListener('click', function () {
        setTimeout(function () {
          if (toggle.getAttribute('aria-expanded') !== 'false') return;
          if (state.deep.active || state.deep.starting) {
            postCmd({ cmd: 'netDiagEStats', action: 'stop' });
          }
          /* 压测同理：收起卡片就结束本软件启动的 iperf3 进程 */
          if (state.iperf.running) { postCmd({ cmd: 'netDiagIperf', action: 'stop' }); }
        }, 0);
      });
    }
    renderDeep({ active: false, state: 'off' });
  }

  /* ---------- 吞吐压测（2.2.37 · P4）：iperf3 工具型扩展 ---------- */
  /* 工具本体由扩展中心下载并校验；这里只发起一次客户端测试并展示结果。
     对端地址只在界面内存出现：不写日志、不落盘、不上传（宿主侧同样如此）。
     口径：只报实测吞吐/流数/时长，不做因果推断；失败按 errorCode 如实提示。 */
  const IPERF_ERR = {
    notInstalled: '尚未安装 iperf3 工具：请到扩展中心安装',
    notEnabled: 'iperf3 工具未启用：请到扩展中心启用后再试',
    badTarget: '对端格式不支持（只接受 IP 或域名）',
    badArgs: '时长或端口不合法',
    busy: '已有压测在运行',
    timeout: '压测超时',
    cancelled: '已停止',
    noData: '没有解析到结果',
    noThroughput: '没有拿到吞吐数据',
    serverError: '对端返回错误',
    badOutput: '结果格式无法解析',
    exception: '执行失败（详见日志）'
  };

  function iperfOut() { return $('netDiagIperfOut'); }

  function setIperfRunning(on) {
    const run = $('netDiagIperfRun'), stop = $('netDiagIperfStop');
    const tgt = $('netDiagIperfTarget'), sec = $('netDiagIperfSeconds');
    state.iperf.running = !!on;
    if (run) run.disabled = !!on;
    if (stop) stop.hidden = !on;
    if (tgt) tgt.disabled = !!on;
    if (sec) sec.disabled = !!on;
  }

  function renderIperfState(text, cls) {
    const st = $('netDiagIperfState');
    if (!st) return;
    st.textContent = text || '';
    st.className = 'ntd-tool-state' + (cls ? ' ' + cls : '');
  }

  function iperfRow(label, value) {
    const row = el('div', 'ntd-tool-row');
    row.appendChild(el('span', 'ntd-mlabel', label));
    row.appendChild(el('span', 'ntd-mvalue', value));
    return row;
  }

  function renderIperf(msg) {
    if (!msg) return;
    const out = iperfOut();
    if (msg.state === 'running') {
      setIperfRunning(true);
      renderIperfState(tx('netdiag.iperfRunning', '压测进行中…'), '');
      if (out) {
        while (out.firstChild) out.removeChild(out.firstChild);
        out.appendChild(el('div', 'ntd-tool-msg',
          tx('netdiag.iperfRunningHint', '正在向对端发起 {s} 秒压测，请保持本页打开').replace('{s}', String(msg.seconds || ''))));
      }
      return;
    }
    setIperfRunning(false);
    if (!out) return;
    while (out.firstChild) out.removeChild(out.firstChild);
    if (msg.state === 'ok') {
      renderIperfState(tx('netdiag.iperfDone', '压测完成'), 'is-ok');
      const head = el('div', 'ntd-tool-head');
      head.appendChild(el('span', 'ntd-tool-kind', 'iperf3'));
      if (msg.protocol) head.appendChild(el('span', 'ntd-tool-target', String(msg.protocol)));
      head.appendChild(el('span', 'ntd-tool-state is-ok', tx('netdiag.state.ok', 'ok')));
      out.appendChild(head);
      const big = el('div', 'ntd-tool-big');
      big.appendChild(el('span', 'ntd-tool-big-v',
        msg.goodputMbps == null ? '—' : (Number(msg.goodputMbps).toFixed(1) + ' Mbps')));
      big.appendChild(el('span', 'ntd-tool-inline',
        tx('netdiag.iperfGoodput', '实测吞吐（收到）')));
      out.appendChild(big);
      if (msg.streams != null) out.appendChild(iperfRow(tx('netdiag.iperfStreams', '并发流'), String(msg.streams)));
      if (msg.seconds != null) out.appendChild(iperfRow(tx('netdiag.iperfDuration', '时长'), String(msg.seconds) + ' s'));
      if (msg.bytes != null) out.appendChild(iperfRow(tx('netdiag.iperfBytes', '传输量'), fmtBytes(msg.bytes)));
      if (msg.lossPct != null) out.appendChild(iperfRow(tx('netdiag.iperfLoss', 'UDP 丢包'), String(msg.lossPct) + '%'));
      out.appendChild(el('div', 'ntd-tool-note', tx('netdiag.iperfCaliber', '只反映这一次客户端到对端的实测吞吐，不代表运营商带宽或游戏延迟')));
      return;
    }
    renderIperfState(tx('netdiag.iperfFailed', '压测失败'), 'is-bad');
    out.appendChild(el('div', 'ntd-tool-err',
      tx('netdiag.err.' + msg.errorCode, IPERF_ERR[msg.errorCode] || tx('netdiag.iperfFailed', '压测失败'))));
    if (msg.note) out.appendChild(el('div', 'ntd-tool-note', String(msg.note)));
  }

  function runIperf() {
    const tgt = $('netDiagIperfTarget'), sec = $('netDiagIperfSeconds');
    const target = tgt ? String(tgt.value || '').trim() : '';
    if (!target) {
      renderIperf({ state: 'fail', errorCode: 'badTarget', note: '' });
      if (tgt) tgt.focus();
      return;
    }
    let seconds = sec ? parseInt(String(sec.value || '10'), 10) : 10;
    if (!(seconds >= 3)) seconds = 3;
    if (seconds > 30) seconds = 30;
    if (sec) sec.value = String(seconds);
    setIperfRunning(true);
    renderIperfState(tx('netdiag.iperfStarting', '正在启动…'), '');
    postCmd({ cmd: 'netDiagIperf', action: 'run', target: target, seconds: seconds });
  }

  function stopIperf() {
    renderIperfState(tx('netdiag.iperfStopping', '正在停止…'), '');
    postCmd({ cmd: 'netDiagIperf', action: 'stop' });
  }

  function bindIperf() {
    const run = $('netDiagIperfRun'), stop = $('netDiagIperfStop'), tgt = $('netDiagIperfTarget');
    if (!run) return;
    run.addEventListener('click', runIperf);
    if (stop) stop.addEventListener('click', stopIperf);
    if (tgt) tgt.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); runIperf(); } });
    setIperfRunning(false);
    renderIperfState(tx('netdiag.iperfIdle', '未开始'), '');
    const out = iperfOut();
    if (out) {
      while (out.firstChild) out.removeChild(out.firstChild);
      out.appendChild(el('div', 'ntd-tool-msg', tx('netdiag.iperfIdleHint', '安装并启用 iperf3 工具后，填入对端地址即可压测')));
    }
  }

  /* ---------- 诊断向导（2.2.37 · P4） ----------
     按「先确认上限 → 排除主机自限 → 区分物理/协议 → 逐跳锁定 → 时间轴与连接级对照」组织，
     每步只说「看哪个数字、怎么判读」。只做数据组织与规则提示，不做自动因果推断。 */
  const WIZARD = ['limit', 'self', 'phys', 'hop', 'conn'];
  /* i18n 缺键时的兜底（不让空标题/空说明见人；与 zh-CN 文案一致） */
  const WIZARD_FB = {
    limit: { t: '先确认物理上限', h: '利用率接近 100% 说明瓶颈在链路本身（Wi-Fi 半双工、光猫口、路由器口），先别怀疑游戏或驱动。' },
    self: { t: '排除主机自限', h: '重传率持续 >2% 或 TCP 超时不断增长，说明本机协议栈/网卡驱动在丢包重传；持续为 0 则可往下走。' },
    phys: { t: '区分物理与协议', h: '错包增长多于丢弃，多是物理链路问题（网线、水晶头、无线干扰）；只有丢弃增长，更像驱动/缓冲配置。' },
    hop: { t: '逐跳锁定', h: '用上方「逐跳路由 / 逐跳丢包」看哪一跳开始跳升或丢包；单跳异常只说明这一段链路，不等于对端服务有问题。' },
    conn: { t: '时间轴与连接级对照', h: '零窗口多说明对端应用读得慢；cwnd 长期很小多半是丢包或 RTT 在限速；结合利用率条带看是否同一时段发生（只是可能相关）。' }
  };

  function maxUtil() {
    const m = state.diag;
    if (!m || !m.ifs || !m.ifs.length) return null;
    let best = null, link = 0, name = '';
    m.ifs.forEach(function (it) {
      if (it.utilPct != null && (best == null || Number(it.utilPct) > best)) { best = Number(it.utilPct); name = it.name || ''; }
      if (it.linkSpeedBps && Number(it.linkSpeedBps) > link) link = Number(it.linkSpeedBps);
    });
    if (best == null) return null;
    return fmtPct(best) + (name ? (' · ' + name) : '') + (link ? (' · ' + fmtBpsBits(link)) : '');
  }

  function hostVal(key, suffix) {
    const m = state.diag;
    if (!m || !m.host) return null;
    const v = m.host[key];
    if (v == null) return null;
    return String(v) + (suffix || '');
  }

  function ifSum(keys) {
    const m = state.diag;
    if (!m || !m.ifs) return null;
    let sum = 0, any = false;
    m.ifs.forEach(function (it) {
      keys.forEach(function (k) { if (it[k] != null) { sum += Number(it[k]); any = true; } });
    });
    return any ? sum : null;
  }

  function zeroWinCount() {
    const flows = state.deep.flows || [];
    return flows.filter(function (f) { return f && f.zeroWin === true; }).length;
  }

  function wizardLive(step) {
    const ret = tx('netdiag.wizard.noData', '暂无数据');
    if (step === 'limit') { const v = maxUtil(); return v == null ? ret : v; }
    if (step === 'self') {
      const a = hostVal('retransRate', '%');
      const b = hostVal('tcpTimeoutsDelta', '');
      if (a == null && b == null) return ret;
      return tx('netdiag.wizard.selfLive', '重传率 {r} · TCP 超时 +{t}')
        .replace('{r}', a == null ? '—' : a).replace('{t}', b == null ? '—' : b);
    }
    if (step === 'phys') {
      const err = ifSum(['recvErr', 'sentErr']);
      const drop = ifSum(['recvDiscard', 'sentDiscard']);
      if (err == null && drop == null) return ret;
      return tx('netdiag.wizard.physLive', '错包 {e} · 丢弃 {d}')
        .replace('{e}', err == null ? '—' : String(err)).replace('{d}', drop == null ? '—' : String(drop));
    }
    if (step === 'hop') {
      const out = toolOut();
      const txt = out ? String(out.textContent || '').trim() : '';
      return txt ? txt.slice(0, 80) : ret;
    }
    if (step === 'conn') {
      if (!state.deep.active) return ret;
      const flows = state.deep.flows || [];
      if (!flows.length) return ret;
      return tx('netdiag.wizard.connLive', '{n} 条连接 · 零窗口 {z} 条')
        .replace('{n}', String(flows.length)).replace('{z}', String(zeroWinCount()));
    }
    return ret;
  }

  function renderWizard() {
    const body = $('netDiagWizardBody'), pos = $('netDiagWizardPos');
    const idx = state.wizard.index;
    const step = WIZARD[idx];
    if (pos) pos.textContent = tx('netdiag.wizard.pos', '第 {n} / {total} 步').replace('{n}', String(idx + 1)).replace('{total}', String(WIZARD.length));
    const prev = $('netDiagWizardPrev'), next = $('netDiagWizardNext');
    if (prev) prev.disabled = idx <= 0;
    if (next) next.disabled = idx >= WIZARD.length - 1;
    if (!body) return;
    while (body.firstChild) body.removeChild(body.firstChild);
    const fb = WIZARD_FB[step] || { t: step, h: '' };
    const head = el('div', 'ntd-wizard-step', tx('netdiag.wizard.' + step + '.title', fb.t));
    body.appendChild(head);
    const live = el('div', 'ntd-wizard-live');
    live.appendChild(el('span', 'ntd-mlabel', tx('netdiag.wizard.what', '看哪个数字')));
    live.appendChild(el('span', 'ntd-mvalue', wizardLive(step)));
    body.appendChild(live);
    body.appendChild(el('div', 'ntd-wizard-how',
      tx('netdiag.wizard.how', '怎么判读') + '：' + tx('netdiag.wizard.' + step + '.how', fb.h)));
    body.appendChild(el('div', 'ntd-tool-note', tx('netdiag.wizard.caveat', '只给判读方向，不构成因果结论')));
  }

  function bindWizard() {
    const prev = $('netDiagWizardPrev'), next = $('netDiagWizardNext');
    if (prev) prev.addEventListener('click', function () { if (state.wizard.index > 0) { state.wizard.index -= 1; renderWizard(); } });
    if (next) next.addEventListener('click', function () { if (state.wizard.index < WIZARD.length - 1) { state.wizard.index += 1; renderWizard(); } });
    renderWizard();
  }

  function bindTools() {    const sel = $('netDiagToolSel'), run = $('netDiagToolRun'), stop = $('netDiagToolStop'), inp = $('netDiagToolTarget');
    if (!sel || !run) return;
    sel.addEventListener('change', syncToolTarget);
    run.addEventListener('click', runTool);
    if (stop) stop.addEventListener('click', stopTool);
    if (inp) inp.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); runTool(); } });
    syncToolTarget();
    renderToolState(tx('netdiag.toolIdle', '选择工具并输入目标后开始'), false);
  }
  bindTools();
  bindDeep();
  bindIperf();
  bindWizard();

  function handle(msg) {
    if (!msg || !msg.type) return;
    if (msg.type === 'netDiagTool') { renderToolResult(msg); return; }
    if (msg.type === 'netDiagIperf') { renderIperf(msg); return; }
    if (msg.type === 'netDiagEStats') {
      state.deep.active = msg.active === true;
      state.deep.starting = msg.state === 'starting';
      state.deep.flows = msg.flows || [];
      renderDeep(msg);
      renderWizard();
      return;
    }
    if (msg.type !== 'netDiag') return;
    const ifs = msg.ifs || [];
    ifs.forEach(function (it) { pushRing(state.ringUtil, it.ifIndex, it.utilPct); });
    const alive = {};
    ifs.forEach(function (it) { alive[String(it.ifIndex)] = true; });
    Array.from(state.ringUtil.keys()).forEach(function (k) { if (!alive[k]) state.ringUtil.delete(k); });
    if (msg.host && msg.host.retransRate != null) {
      state.ringRetrans.push(Number(msg.host.retransRate));
      while (state.ringRetrans.length > RING_MAX) state.ringRetrans.shift();
    }
    state.diag = msg;
    render();
    renderWizard();
  }

  window.PerfNetDiag = {
    handle: handle, state: state, render: render,
    tool: { run: runTool, stop: stopTool, sync: syncToolTarget },
    iperf: { run: runIperf, stop: stopIperf },
    wizard: { render: renderWizard, steps: WIZARD.length, go: function (i) { state.wizard.index = Math.max(0, Math.min(WIZARD.length - 1, i | 0)); renderWizard(); } }
  };
})();
