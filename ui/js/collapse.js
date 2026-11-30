/* 卡片折叠：标题右侧的箭头按钮收起卡片正文，状态记在 localStorage 里，重启后保持。
   需要折叠的卡片在 HTML 上写 data-collapse="唯一键" 即可，无需改这里的代码。 */

const COLLAPSE_KEY = 'perf.collapsed';

/* 2.2.27：从「数组（只记收起项）」升级为「对象（每项都记 true/false）」。
   旧数组格式自动迁移：数组里的 key = 收起，其余按 DOM 默认值。
   只有对象格式才能区分「用户主动展开」与「从未访问」，从而既默认收起又能记住展开。 */
function loadCollapsed() {
  try {
    const v = JSON.parse(localStorage.getItem(COLLAPSE_KEY) || 'null');
    if (Array.isArray(v)) {
      const o = {};
      v.forEach(k => { o[String(k)] = true; });
      return o;
    }
    if (v && typeof v === 'object') return v;
  } catch (e) { /* 坏数据按无记录处理 */ }
  return {};
}

function saveCollapsed(map) {
  try { localStorage.setItem(COLLAPSE_KEY, JSON.stringify(map)); } catch (e) { /* 隐私模式等：忽略 */ }
}

function applyCollapse(card, collapsed) {
  card.classList.toggle('is-collapsed', collapsed);
  const btn = card.querySelector('.card-toggle');
  if (btn) btn.setAttribute('aria-expanded', String(!collapsed));
}

function initCollapse() {
  const states = loadCollapsed();
  $$('.card[data-collapse]').forEach((card) => {
    const key = String(card.dataset.collapse);
    const btn = card.querySelector('.card-toggle');
    /* DOM 上的 aria-expanded 是「首次访问的默认态」；有存储记录时以用户选择为准。 */
    const domDefault = btn ? (btn.getAttribute('aria-expanded') !== 'true') : false;
    const collapsed = Object.prototype.hasOwnProperty.call(states, key)
      ? !!states[key]
      : domDefault;
    applyCollapse(card, collapsed);

    if (!btn) return;
    btn.addEventListener('click', () => {
      const next = !card.classList.contains('is-collapsed');
      applyCollapse(card, next);
      states[key] = next;
      saveCollapsed(states);
    });
  });
}

initCollapse();
