/* 检查更新（前端）：只负责显示与转发命令。
   网络请求、清单验签（RSA-2048/SHA-256）、安装包 SHA-256 校验与下载都在宿主（src/app/70-Updates.ps1）。
   状态机：idle → checking → latest | available → downloading → verifying → ready | error */

(function initUpdateUi() {
  const byId = (id) => document.getElementById(id);
  const banner = byId('updateBanner');
  const bannerText = byId('updateBannerText');
  const btnMain = byId('btnUpdateMain');
  const btnSkip = byId('btnUpdateSkip');
  const statusEl = byId('updateStatus');
  const btnCheck = byId('btnCheckUpdate');
  const chkAuto = byId('chkUpdateAuto');
  const modal = byId('updModal');
  const modalText = byId('updModalText');
  const btnYes = byId('updModalYes');
  const btnNo = byId('updModalNo');
  const progWrap = byId('updProgress');
  const progBar = byId('updProgressBar');
  const progPct = byId('updProgressPct');
  const diagWrap = byId('updDiag');
  const diagList = byId('updDiagList');
  const btnCopyDiag = byId('btnUpdCopyDiag');
  const btnCopyLink = byId('btnUpdCopyLink');
  if (!banner || !btnCheck) return;

  let phase = 'idle';
  let info = {};
  let pendingApply = false;     // 用户点过「立即更新」：下载完成后直接进安装并退出当前进程
  let askedVersion = '';        // 本次会话已经问过哪个版本，避免重复弹窗
  let promptPending = false;    // 采集中检测到新版：先压住，采集结束再弹

  const tx = (k, fb) => (typeof t === 'function' ? t(k, fb) : fb);
  const fill = (tpl, p) => Object.keys(p).reduce((s, k) => s.split('{' + k + '}').join(p[k]), tpl);
  const lang = () => ((typeof state !== 'undefined' && state && state.language) || 'zh-CN');
  const note = () => {
    const n = info.notes || {};
    return n[lang()] || n.zh || n.en || '';
  };
  const setStatus = (s) => { if (statusEl) statusEl.textContent = s; };
  const bannerHead = () => fill(tx('update.banner', '有新版本 v{v}'), { v: info.version || '' });
  const fmtBytes = (typeof window.fmtBytes === 'function') ? window.fmtBytes : (b) => '';
  const DIAG_STATE_KEYS = {
    chosen: 'update.diag.stateChosen', healthy: 'update.diag.stateHealthy', slow: 'update.diag.stateSlow',
    timeout: 'update.diag.stateTimeout', 'range-unsupported': 'update.diag.stateUnsupported',
    unreachable: 'update.diag.stateUnreachable', unmeasured: 'update.diag.stateUnmeasured',
    failed: 'update.diag.stateFailed', 'not-probed': 'update.diag.stateNotProbed'
  };
  const diagStateText = (st) => tx(DIAG_STATE_KEYS[st] || '', st || '');
  const diagRouteText = (r) => (!r || r === 'none') ? tx('update.diag.routeDirect', '直连') : r;

  /* 下载诊断（B5）：失败时逐源展示探测/取样结果；复制文本用稳定的机器可读格式，不含 IP 等隐私。 */
  function diagText() {
    const list = Array.isArray(info.sourceList) ? info.sourceList : [];
    const ver = info.current || String(((byId('sidebarVersion') || {}).textContent) || '').replace(/^v/, '');
    const asset = info.assetKind || ((list[0] && list[0].assetKind) || '-');
    const head = 'PerfCapture ' + ver + ' · proxy=' + (info.proxyLabel || 'none') + ' · asset=' + asset;
    const lines = list.map((s) => {
      const route = (!s.route || s.route === 'none') ? 'direct' : s.route;
      return String(s.host || '?') + ' via ' + route + ' ' + String(s.state || 'unknown') +
        ' ttfb=' + (Number(s.ttfbMs) || 0) + 'ms speed=' + (Number(s.bps) || 0) + 'B/s';
    });
    return [head].concat(lines).join('\n');
  }
  function renderDiag() {
    if (!diagWrap) return;
    const list = (phase === 'error' && Array.isArray(info.sourceList)) ? info.sourceList : [];
    if (!list.length) {
      diagWrap.hidden = true;
      if (diagList) diagList.textContent = '';
      return;
    }
    diagWrap.hidden = false;
    if (btnCopyLink) btnCopyLink.hidden = !(Array.isArray(info.urls) && info.urls.length);
    if (!diagList) return;
    diagList.textContent = '';
    list.forEach((s) => {
      const row = document.createElement('div');
      row.className = 'upd-diag-row' + (s.chosen ? ' is-chosen' : '');
      const host = document.createElement('span');
      host.className = 'upd-diag-host';
      host.textContent = String(s.host || '?');
      const meta = document.createElement('span');
      meta.className = 'upd-diag-meta';
      const parts = [diagRouteText(s.route), diagStateText(s.state)];
      if (Number(s.ttfbMs) > 0) parts.push(Number(s.ttfbMs) + ' ms');
      if (Number(s.bps) > 0) parts.push(fmtBytes(Number(s.bps)) + '/s');
      meta.textContent = parts.join(' · ');
      row.appendChild(host);
      row.appendChild(meta);
      diagList.appendChild(row);
    });
  }
  function fallbackCopy(text) {
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand('copy');
      document.body.removeChild(ta);
      return !!ok;
    } catch (e) { return false; }
  }
  function copyText(text) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        return navigator.clipboard.writeText(text).then(() => true, () => fallbackCopy(text));
      }
    } catch (e) { }
    return Promise.resolve(fallbackCopy(text));
  }
  function flashButton(btn, key, fallback) {
    if (!btn) return;
    const old = btn.textContent;
    btn.textContent = tx(key, fallback);
    setTimeout(() => { try { btn.textContent = old; } catch (e) { } }, 1800);
  }

  function showBanner(text, mainLabel, skipVisible) {
    banner.hidden = false;
    bannerText.textContent = text;
    btnMain.textContent = mainLabel;
    btnMain.disabled = false;
    btnSkip.hidden = !skipVisible;
  }
  function hideBanner() { banner.hidden = true; }

  /* 下载进度条：只在下载阶段显示（设置页「检查更新」下方） */
  function setProgress(pct, visible) {
    if (!progWrap) return;
    progWrap.hidden = !visible;
    if (!visible) return;
    const v = Math.max(0, Math.min(100, Math.round(pct || 0)));
    if (progBar) progBar.style.width = v + '%';
    if (progPct) progPct.textContent = v + '%';
  }

  /* 选择下载后立刻切到设置页 → 进度条马上可见 */
  function goSettings() {
    try {
      if (typeof showPage === 'function') { showPage('settings'); return; }
      const btn = document.querySelector('.nav-item[data-page="settings"]');
      if (btn) btn.click();
    } catch (e) { }
  }

  /* ── 新版本二选一弹窗 ──
     用户选择「以后再说」→ 只关弹窗（本次会话不再问同一版本，横幅仍可手动更新）；
     选择「立即更新」→ 下载 → 校验 → 启动安装程序 → 宿主退出当前进程。 */
  function openPrompt() {
    if (!modal) return;
    const v = info.version || '';
    if (askedVersion === v) return;      // 同一版本只问一次
    askedVersion = v;
    if (modalText) {
      modalText.textContent = fill(tx('update.dialogText', '新版本 v{v} 已发布。现在更新吗？'), { v: v });
    }
    modal.hidden = false;
    try { if (btnYes) btnYes.focus(); } catch (e) { }
  }
  function closePrompt() { if (modal) modal.hidden = true; }

  /* 采集中先压住：把「该弹窗」记下来，等采集结束（busy=false）再弹。
     理由：采集中途盖一层遮罩会挡住停止按钮，也打断正在看的数据。 */
  function tryPrompt() {
    const v = info.version || '';
    if (!v) return;
    if (askedVersion === v) { promptPending = false; return; }   // 问过就不再压
    if (typeof state !== 'undefined' && state && state.busy === true) { promptPending = true; return; }
    promptPending = false;
    openPrompt();
  }

  /** 交给宿主：先启动安装窗口，随后宿主关闭当前进程（避免覆盖正在使用的 dll） */
  function applyNow() {
    if (!info.path) { pendingApply = false; return; }
    send({ cmd: 'applyUpdate', path: info.path, sha256: info.sha256 });
  }

  function render() {
    setProgress(0, false);              // 非下载阶段：进度条一律隐藏
    switch (phase) {
      case 'checking':
        hideBanner();
        setStatus(tx('update.checking', '正在检查更新…'));
        btnCheck.disabled = true;
        break;
      case 'latest':
        hideBanner();
        setStatus(fill(tx('update.latest', '已是最新版本（v{v}）'), { v: info.version || info.current || '' }));
        btnCheck.disabled = false;
        break;
      case 'available': {
        setStatus(fill(tx('update.available', '发现新版本 v{v}'), { v: info.version || '' }));
        const extra = note();
        showBanner(bannerHead() + (extra ? ' · ' + extra : ''), tx('update.download', '下载'), true);
        btnCheck.disabled = false;
        tryPrompt();
        break;
      }
      case 'downloading': {
        // 速度与剩余时间由宿主按采样算好后下发；拿不到就只显示百分比，不编数字。
        const pct = info.progress || 0;
        let extra = '';
        const bps = Number(info.bps) || 0;
        if (bps > 0) {
          const speed = fmtBytes(bps) + '/s';
          const eta = Number(info.eta) > 0
            ? fill(tx('update.etaSeconds', '剩余 {s} 秒'), { s: info.eta })
            : tx('update.etaUnknown', '剩余时间未知');
          extra = fill(tx('update.speedEta', ' · {speed} · {eta}'), { speed: speed, eta: eta });
        }
        const line = fill(tx('update.downloading', '正在下载… {pct}%'), { pct: pct }) + extra;
        setStatus(line);
        showBanner(line, tx('update.cancel', '取消'), false);
        setProgress(pct, true);
        break;
      }
      case 'verifying':
        hideBanner();
        setStatus(tx('update.verifying', '正在校验完整性…'));
        btnCheck.disabled = true;
        break;
      case 'ready':
        setStatus(tx('update.ready', '已下载并通过校验，可以安装'));
        showBanner(bannerHead(), tx('update.runInstaller', '运行安装包'), false);
        btnCheck.disabled = false;
        closePrompt();
        if (pendingApply) { pendingApply = false; applyNow(); }
        break;
      case 'error':
        hideBanner();
        closePrompt();
        pendingApply = false;
        setStatus(tx('update.error', '检查更新失败') + (info.hint ? ' · ' + tx(info.hint, '') : ''));
        btnCheck.disabled = false;
        break;
      default:
        setStatus(tx('settings.updateIdle', '启动后会自动检查一次，也可以手动点按钮'));
        btnCheck.disabled = false;
        break;
    }
    renderDiag();
  }

  const handlers = {
    checking: (m) => { phase = 'checking'; info = Object.assign({}, info, m); },
    latest: (m) => { phase = 'latest'; info = Object.assign({}, info, m); },
    available: (m) => { phase = 'available'; info = Object.assign({}, info, m); },
    downloading: (m) => { phase = 'downloading'; info = Object.assign({}, info, m); },
    verifying: (m) => { phase = 'verifying'; info = Object.assign({}, info, m); },
    ready: (m) => { phase = 'ready'; info = Object.assign({}, info, m); },
    error: (m) => { phase = 'error'; info = Object.assign({}, info, m); },
    idle: () => { phase = 'idle'; },
  };

  btnCheck.addEventListener('click', () => {
    phase = 'checking';
    render();
    send({ cmd: 'checkUpdate' });
  });

  btnMain.addEventListener('click', () => {
    if (phase === 'available') {
      goSettings();                     // 选下载就切到设置页（进度条在「检查更新」下方）
      send({ cmd: 'downloadUpdate', name: info.name, sha256: info.sha256, size: info.size, urls: info.urls || [] });
    } else if (phase === 'downloading') {
      // 下载中这个按钮就是「取消」：宿主取消后会把 .part 一起删掉并回到 idle。
      send({ cmd: 'cancelUpdate' });
    } else if (phase === 'ready') {
      // 横幅上的「运行安装包」：只起安装程序（宿主不退出）；弹窗里的「立即更新」才会装完退出
      send({ cmd: 'runUpdateInstaller', path: info.path, sha256: info.sha256 });
    }
  });

  // 弹窗：否 → 只关；是 → 下载（若已就绪直接安装）
  if (btnNo) {
    btnNo.addEventListener('click', () => { closePrompt(); });
  }
  if (btnYes) {
    btnYes.addEventListener('click', () => {
      closePrompt();
      if (phase === 'ready') { applyNow(); return; }
      pendingApply = true;
      goSettings();                     // 立即跳到设置页，进度条当场可见
      send({ cmd: 'downloadUpdate', name: info.name, sha256: info.sha256, size: info.size, urls: info.urls || [] });
    });
  }

  btnSkip.addEventListener('click', () => {
    if (info.version) send({ cmd: 'skipUpdateVersion', version: info.version });
  });

  if (chkAuto) {
    chkAuto.addEventListener('change', () => send({ cmd: 'setUpdateAuto', auto: chkAuto.checked }));
  }

  if (btnCopyDiag) {
    btnCopyDiag.addEventListener('click', () => {
      copyText(diagText()).then((ok) => { if (ok) flashButton(btnCopyDiag, 'update.diag.copied', '已复制诊断信息'); });
    });
  }
  if (btnCopyLink) {
    btnCopyLink.addEventListener('click', () => {
      const urls = Array.isArray(info.urls) ? info.urls : [];
      if (!urls.length) return;
      copyText(urls.join('\n')).then((ok) => { if (ok) flashButton(btnCopyLink, 'update.diag.linkCopied', '已复制下载链接'); });
    });
  }

  window.PerfUpdate = {
    handle(msg) {
      const h = handlers[msg.state];
      if (h) h(msg);
      render();
    },
    init(cfg) {
      if (chkAuto) chkAuto.checked = !(cfg && cfg.auto === false);
      if (cfg && cfg.lastCheckAt) {
        setStatus(fill(tx('settings.updateLast', '上次检查：{t}'), { t: cfg.lastCheckAt }));
      } else {
        setStatus(tx('settings.updateIdle', '启动后会自动检查一次，也可以手动点按钮'));
      }
    },
    refresh() { render(); },
    /* 采集状态变化：采集刚结束（busy=false）时，把被压住的弹窗补上 */
    busy(value) {
      if (value || !promptPending) return;
      promptPending = false;
      openPrompt();
    },
    current() { return { phase: phase, info: info }; },
  };

  render();
})();
