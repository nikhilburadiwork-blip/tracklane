'use strict';
/* =====================================================================
   Ticker — a local issue tracker
   Vanilla JS single-page app. Talks to server.ps1 via /api/*.
   ===================================================================== */

// ---------- small utils ----------
const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const store = (k, v) => { try { v === undefined ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch (e) {} };
const load = (k, d) => { try { return localStorage.getItem(k) ?? d; } catch (e) { return d; } };

const S = {
  db: null,
  view: load('tl-view', 'list'),
  theme: load('tl-theme', 'system'),
  groupBy: load('tl-group', 'status'),
  rail: load('tl-rail', '0') === '1',
  health: null,
  filters: emptyFilters(),
  collapsed: {},
  tsMember: null,      // admin looking at someone else's timesheet (TRK-37)
  tsExtra: {},         // week -> issue ids added by hand to the timesheet
  hours: { range: load('tl-hours-range', 'this-month'), by: load('tl-hours-by', 'project'), estBy: load('tl-est-by', 'project'), from: null, to: null },
  ctx: { base: () => true, defaults: {} },
  listKey: null,
  menu: null, overlay: null, modal: null, draft: null, pal: null,
  navOpen: false,
};
function emptyFilters() { return { q: '', status: [], priority: [], assignee: [], label: [], project: [] }; }

// ---------- domain ----------
const STATUSES = [
  { id: 'backlog', name: 'Backlog' }, { id: 'todo', name: 'Todo' }, { id: 'in_progress', name: 'In Progress' },
  { id: 'in_review', name: 'In Review' }, { id: 'done', name: 'Done' }, { id: 'canceled', name: 'Canceled' },
];
const STATUS_MAP = Object.fromEntries(STATUSES.map((s) => [s.id, s]));
const PRIORITIES = [
  { id: 1, name: 'Urgent' }, { id: 2, name: 'High' }, { id: 3, name: 'Medium' }, { id: 4, name: 'Low' }, { id: 0, name: 'No priority' },
];
const PRIO_MAP = Object.fromEntries(PRIORITIES.map((p) => [p.id, p]));
const PSTATUS = [
  { id: 'planned', name: 'Planned', color: '#9c998f' }, { id: 'in_progress', name: 'In progress', color: '#d4932f' },
  { id: 'paused', name: 'Paused', color: '#e5484d' }, { id: 'completed', name: 'Completed', color: '#6b74d6' },
];
const PSTATUS_MAP = Object.fromEntries(PSTATUS.map((p) => [p.id, p]));
const MEMBER_COLORS = ['#c96442', '#5b8def', '#3f9f6e', '#a970d6', '#d4932f', '#e5484d', '#3fb5b5', '#8a8780'];
const isOpen = (i) => i.status !== 'done' && i.status !== 'canceled';

const me = () => S.user?.id ?? S.db.meta.currentUserId;   // the signed-in person (TRK-24)
const isAdmin = () => S.user?.role === 'admin';
const canEdit = () => S.user?.role === 'admin' || S.user?.role === 'member';   // Viewers (TRK-35) only look...
const canComment = () => !!S.user;   // ...but can comment and keep their own timesheet (TRK-47)
const ROLE_NAMES = { admin: 'Admin', member: 'Member', viewer: 'Viewer' };
const roleName = (r) => ROLE_NAMES[r] || 'Member';
const roleOptions = (cur) => Object.entries(ROLE_NAMES).reverse().map(([v, n]) => `<option value="${v}" ${(cur || 'member') === v ? 'selected' : ''}>${n}</option>`).join('');
const VIEW_ONLY ='As a viewer you can comment and log your own time. Ask an admin for Member access to make other changes.';
// Clicks a Viewer can't use (the server refuses them anyway)
const EDIT_ACTS = new Set(['new-issue', 'create-issue', 'delete-issue', 'new-project', 'edit-project', 'save-project', 'delete-project']);
// Issues are loaded a page at a time (TRK-22); every issue the app has seen is kept here by id.
const issueCache = new Map();
const remember = (list) => { for (const i of list || []) issueCache.set(i.id, i); return list; };
const byId = (col, id) => (!id ? undefined : col === 'issues' ? issueCache.get(id) : S.db[col].find((x) => x.id === id));
const member = (id) => byId('members', id);
/** People who can be assigned work: everyone except sign-ups still waiting for approval (TRK-34). */
const people = () => S.db.members.filter((m) => !m.pending);
const issueKey = (i) => `${S.db.meta.teamKey}-${i.number}`;

function relTime(ms) {
  const d = (Date.now() - ms) / 1000;
  if (d < 60) return 'just now';
  if (d < 3600) return `${Math.floor(d / 60)}m ago`;
  if (d < 86400) return `${Math.floor(d / 3600)}h ago`;
  if (d < 86400 * 30) return `${Math.floor(d / 86400)}d ago`;
  return new Date(ms).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}
const shortDate = (ms) => new Date(ms).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
const fmtDue = (s) => (s ? new Date(s + 'T00:00:00').toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: new Date(s).getFullYear() !== new Date().getFullYear() ? 'numeric' : undefined }) : '');
const isOverdue = (s) => !!s && new Date(s + 'T23:59:59') < new Date();

// ---------- icons ----------
const svg = (inner, size = 16) => `<svg width="${size}" height="${size}" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">${inner}</svg>`;
const I = {
  plus: svg('<path d="M8 3.5v9M3.5 8h9"/>'),
  search: svg('<circle cx="7" cy="7" r="4.5"/><path d="M10.5 10.5L14 14"/>'),
  chev: svg('<path d="M4.5 6.5L8 10l3.5-3.5"/>', 14),
  chevR: svg('<path d="M6.5 4.5L10 8l-3.5 3.5"/>', 12),
  chevL: svg('<path d="M9.5 4.5L6 8l3.5 3.5"/>', 12),
  spark: svg('<path d="M8 2.5l1.3 3.2L12.5 7l-3.2 1.3L8 11.5 6.7 8.3 3.5 7l3.2-1.3z"/><path d="M12.5 11.5l.5 1.2 1.2.5-1.2.5-.5 1.2-.5-1.2-1.2-.5 1.2-.5z"/>', 14),
  clock: svg('<circle cx="8" cy="8" r="6"/><path d="M8 4.8V8l2.3 1.4"/>'),
  chart: svg('<path d="M2.5 13.5h11"/><path d="M4.5 11V7.5M8 11V4M11.5 11V8.5"/>'),
  check: svg('<path d="M3.5 8.5l3 3 6-7"/>', 14),
  x: svg('<path d="M4.5 4.5l7 7M11.5 4.5l-7 7"/>'),
  note: svg('<path d="M3 4.5A1.5 1.5 0 014.5 3h7A1.5 1.5 0 0113 4.5v5a1.5 1.5 0 01-1.5 1.5H7l-3 2.5V11h.5"/><path d="M5.5 6h5M5.5 8h3"/>', 14),
  lock: svg('<rect x="3.5" y="7" width="9" height="6.5" rx="1.5"/><path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2"/>'),
  list: svg('<path d="M3 4.5h10M3 8h10M3 11.5h10"/>', 14),
  board: svg('<rect x="2.5" y="3" width="3" height="10" rx="1"/><rect x="6.5" y="3" width="3" height="7" rx="1"/><rect x="10.5" y="3" width="3" height="5" rx="1"/>', 14),
  home: svg('<path d="M2.5 7.2L8 2.8l5.5 4.4v6.3a.5.5 0 01-.5.5H3a.5.5 0 01-.5-.5z"/><path d="M6.5 14v-4h3v4"/>'),
  me: svg('<circle cx="8" cy="5.5" r="2.5"/><path d="M3 13.5c.8-2.4 2.8-3.5 5-3.5s4.2 1.1 5 3.5"/>'),
  issues: svg('<path d="M8 2l6 3-6 3-6-3z"/><path d="M2 8l6 3 6-3"/><path d="M2 11l6 3 6-3"/>'),
  projects: svg('<path d="M8 1.8l5.5 3v6.4L8 14.2l-5.5-3V4.8z"/><path d="M2.5 4.8L8 8l5.5-3.2M8 8v6.2"/>'),
  settings: svg('<path d="M2.5 4.5h7M12.5 4.5h1M2.5 11.5h1M6.5 11.5h7"/><circle cx="11" cy="4.5" r="1.5"/><circle cx="5" cy="11.5" r="1.5"/>'),
  trash: svg('<path d="M3 4.5h10M6.5 4.5V3h3v1.5M4.5 4.5l.6 8.5h5.8l.6-8.5"/>', 14),
  link: svg('<path d="M7 9a2.5 2.5 0 003.5 0l2-2a2.5 2.5 0 00-3.5-3.5l-.7.7"/><path d="M9 7a2.5 2.5 0 00-3.5 0l-2 2a2.5 2.5 0 003.5 3.5l.7-.7"/>', 14),
  menu: svg('<path d="M2.5 4h11M2.5 8h11M2.5 12h11"/>'),
  moon: svg('<path d="M13 9.5A5.5 5.5 0 016.5 3a5.5 5.5 0 106.5 6.5z"/>'),
  sun: svg('<circle cx="8" cy="8" r="2.8"/><path d="M8 1.5v1.3M8 13.2v1.3M1.5 8h1.3M13.2 8h1.3M3.4 3.4l.9.9M11.7 11.7l.9.9M3.4 12.6l.9-.9M11.7 4.3l.9-.9"/>'),
  monitor: svg('<rect x="2" y="3" width="12" height="8.5" rx="1.2"/><path d="M6 14h4M8 11.5V14"/>'),
  edit: svg('<path d="M10.5 3l2.5 2.5L6 12.5H3.5V10z"/>'),
  tag: svg('<path d="M2.5 2.5h5l6 6-5 5-6-6z"/><circle cx="5.3" cy="5.3" r=".8"/>', 14),
  cal: svg('<rect x="2.5" y="3.5" width="11" height="10" rx="1.5"/><path d="M2.5 6.5h11M5.5 2v3M10.5 2v3"/>', 14),
  db: svg('<ellipse cx="8" cy="3.8" rx="5" ry="1.8"/><path d="M3 3.8v8.4c0 1 2.2 1.8 5 1.8s5-.8 5-1.8V3.8"/><path d="M3 8c0 1 2.2 1.8 5 1.8s5-.8 5-1.8"/>', 14),
  rail: svg('<rect x="2" y="2.5" width="12" height="11" rx="2"/><path d="M6 2.5v11"/>'),
  group: svg('<path d="M2.5 4h11M4.5 8h9M6.5 12h7"/>', 14),
  logout: svg('<path d="M6.5 2.5h-3v11h3M10 5l3 3-3 3M13 8H6"/>'),
  eye: svg('<path d="M1.5 8S4 3.5 8 3.5 14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z"/><circle cx="8" cy="8" r="2"/>'),
  eyeOff: svg('<path d="M1.5 8S4 3.5 8 3.5 14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z"/><circle cx="8" cy="8" r="2"/><path d="M2.5 13.5l11-11"/>'),
  alert: svg('<circle cx="8" cy="8" r="6"/><path d="M8 4.8v3.6"/><circle cx="8" cy="11" r=".4" fill="currentColor"/>'),
};
const LOGO = `<svg viewBox="0 0 20 20" width="22" height="22"><rect width="20" height="20" rx="5" fill="var(--accent)"/><path d="M5 13.5l4-7M9 13.5l4-7M13 13.5l2-3.5" stroke="#fff" stroke-width="1.8" stroke-linecap="round"/></svg>`;

function statusIcon(id, size = 14) {
  const w = (inner) => `<svg width="${size}" height="${size}" viewBox="0 0 14 14" fill="none">${inner}</svg>`;
  switch (id) {
    case 'backlog': return w('<circle cx="7" cy="7" r="5.75" stroke="#9c998f" stroke-width="1.5" stroke-dasharray="2.2 2.2"/>');
    case 'todo': return w('<circle cx="7" cy="7" r="5.75" stroke="#9c998f" stroke-width="1.5"/>');
    case 'in_progress': return w('<circle cx="7" cy="7" r="5.75" stroke="#d4932f" stroke-width="1.5"/><path d="M7 3.5a3.5 3.5 0 010 7z" fill="#d4932f"/>');
    case 'in_review': return w('<circle cx="7" cy="7" r="5.75" stroke="#3f9f6e" stroke-width="1.5"/><path d="M7 7V3.5a3.5 3.5 0 11-3.5 3.5z" fill="#3f9f6e"/>');
    case 'done': return w('<circle cx="7" cy="7" r="6.5" fill="#6b74d6"/><path d="M4.4 7.2l1.8 1.8 3.4-3.7" stroke="#fff" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>');
    case 'canceled': return w('<circle cx="7" cy="7" r="6.5" fill="#9c998f"/><path d="M5 5l4 4M9 5l-4 4" stroke="#fff" stroke-width="1.5" stroke-linecap="round"/>');
    default: return w('');
  }
}
function prioIcon(p, size = 14) {
  const w = (inner) => `<svg width="${size}" height="${size}" viewBox="0 0 14 14">${inner}</svg>`;
  if (p === 1) return w('<rect x=".5" y=".5" width="13" height="13" rx="3" fill="#e5573f"/><path d="M7 3.5v4.2" stroke="#fff" stroke-width="1.8" stroke-linecap="round"/><circle cx="7" cy="10.2" r="1" fill="#fff"/>');
  if (!p) return w('<g fill="var(--faint)"><circle cx="3" cy="7" r="1.1"/><circle cx="7" cy="7" r="1.1"/><circle cx="11" cy="7" r="1.1"/></g>');
  const on = { 2: 3, 3: 2, 4: 1 }[p];
  const bar = (x, y, h, k) => `<rect x="${x}" y="${y}" width="3" height="${h}" rx="1" fill="var(--muted)" opacity="${k < on ? 1 : 0.3}"/>`;
  return w(bar(1.5, 8, 4.5, 0) + bar(5.5, 5.5, 7, 1) + bar(9.5, 2.5, 10, 2));
}
const dot = (c) => `<span class="dot" style="background:${esc(c)}"></span>`;
function avatar(id, size = '') {
  const m = member(id);
  if (!m) return `<span class="av av-empty ${size}" title="Unassigned"></span>`;
  const ini = m.name.trim().split(/\s+/).map((s) => s[0]).slice(0, 2).join('').toUpperCase();
  return `<span class="av ${size}" style="background:${esc(m.color)}" title="${esc(m.name)}">${esc(ini)}</span>`;
}
const themeIcon = () => ({ light: I.sun, dark: I.moon, system: I.monitor }[S.theme] || I.monitor);

// ---------- API ----------
const api = {
  async call(method, url, body) {
    const res = await fetch(url, { method, headers: body ? { 'Content-Type': 'application/json' } : {}, body: body ? JSON.stringify(body) : undefined });
    if (!res.ok) {
      let msg = res.statusText, data = null;
      try { data = await res.json(); msg = data.error || msg; } catch (e) {}
      // Session ended (expired, signed out elsewhere, deactivated): back to the sign-in screen
      if (res.status === 401 && !url.startsWith('/api/auth/') && S.db) authScreen('login', 'Your session has ended. Please sign in again.');
      throw Object.assign(new Error(msg), { status: res.status, data });
    }
    return res.status === 204 ? null : res.json();
  },
  state: () => api.call('GET', '/api/state'),
  /** One page of issues. Arrays become comma lists; empty values are left out. */
  issues: async (params) => {
    const qs = new URLSearchParams();
    for (const [k, v] of Object.entries(params)) {
      const s = Array.isArray(v) ? v.join(',') : v === true ? '1' : v ?? '';
      if (s !== '' && v !== false) qs.set(k, s);
    }
    const r = await api.call('GET', '/api/issues?' + qs);
    remember(r.items);
    return r;
  },
  create: (col, data) => api.call('POST', `/api/${col}`, data),
  update: (col, id, data) => saveWithConflictCheck(col, id, data),
  remove: (col, id) => api.call('DELETE', `/api/${col}/${id}`),
  meta: (data) => api.call('PATCH', '/api/meta', data),
};
// ---------- conflicting edits (TRK-20) ----------
// Every save says which version of the item it was based on (updatedAt). If someone
// else saved in between, the server answers 409 and we ask the user what to do.
// Saves to the same item run one after another, so a quick second save from this tab
// is based on the first one's result instead of looking like a conflict.
const saveQueues = {};
function saveWithConflictCheck(col, id, data) {
  const key = col + '/' + id;
  const run = async () => {
    const send = (base) => api.call('PATCH', `/api/${col}/${id}`, { ...data, baseUpdatedAt: base ?? null });
    let r;
    try { r = await send(byId(col, id)?.updatedAt); }
    catch (e) {
      if (e.status !== 409 || !e.data?.current) throw e;
      const choice = await askConflict(col, e.data.current, data);
      if (choice !== 'mine') {
        replaceLocal(col, e.data.current);
        render();
        throw Object.assign(new Error('Kept the other version'), { quiet: true });
      }
      r = await send(e.data.current.updatedAt);
    }
    replaceLocal(col, r);
    return r;
  };
  const p = (saveQueues[key] || Promise.resolve()).catch(() => {}).then(run);
  saveQueues[key] = p;
  return p;
}
function replaceLocal(col, item) { const cur = byId(col, item.id); if (cur) Object.assign(cur, item); }

const FIELD_NAMES = { estimate: 'Estimate (h)', title: 'Title', description: 'Description', status: 'Status', priority: 'Priority', assigneeId: 'Assignee', projectId: 'Project', dueDate: 'Due date', labelIds: 'Labels', name: 'Name', body: 'Text', color: 'Colour' };
function showValue(k, v) {
  if (v == null || v === '' || (Array.isArray(v) && !v.length)) return '<span class="muted">(empty)</span>';
  if (k === 'status') return esc(STATUS_MAP[v]?.name || v);
  if (k === 'assigneeId') return esc(member(v)?.name || v);
  if (k === 'projectId') return esc(byId('projects', v)?.name || v);
  if (k === 'labelIds') return esc(v.map((x) => byId('labels', x)?.name || x).join(', '));
  const s = String(v);
  return esc(s.length > 160 ? s.slice(0, 160) + '…' : s);
}
/** Show "theirs vs yours" for the fields this save touches; resolves 'mine' or 'theirs'. */
function askConflict(col, current, mine) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (v) => { if (done) return; done = true; closeModal(); resolve(v); };
    const what = col === 'issues' ? issueKey(current) : (current.name || 'This item');
    const rows = Object.keys(mine).map((k) => `<tr><th>${esc(FIELD_NAMES[k] || k)}</th><td>${showValue(k, current[k])}</td><td>${showValue(k, mine[k])}</td></tr>`).join('');
    openModal(`
      <div class="modal-head">${I.alert}<b>${esc(what)} was changed by someone else</b><span class="spacer"></span></div>
      <div class="modal-body">
        <p class="muted">It was saved somewhere else after you opened it. Saving yours now would overwrite that change.</p>
        <table class="conflict"><thead><tr><th></th><th>Saved now</th><th>Your change</th></tr></thead><tbody>${rows}</tbody></table>
      </div>
      <div class="modal-foot"><span class="spacer"></span>
        <button class="btn ghost" id="cf-theirs">Keep theirs</button>
        <button class="btn primary" id="cf-mine">Overwrite with mine</button></div>`, 'modal-conflict');
    $('#cf-theirs').onclick = () => finish('theirs');
    $('#cf-mine').onclick = () => finish('mine');
    // Closing the dialog any other way (Esc, clicking outside) = keep theirs: nothing gets overwritten.
    const ov = S.overlay;
    new MutationObserver((_, obs) => { if (!ov.isConnected) { obs.disconnect(); finish('theirs'); } }).observe(document.body, { childList: true });
  });
}

// ---------- data for the current page (TRK-22) ----------
// Each page asks viewData() for what it shows. The first call starts loading and returns
// null (the page shows "Loading…"); when the data arrives the page is drawn again.
// Pages of the same kind (e.g. the issue list with different filters) keep showing the
// previous data while the new data loads, so typing in the search box doesn't flicker.
const V = { sig: null, kind: null, data: null, error: null, loader: null, seq: 0, loading: false };
function viewData(kind, sig, loader) {
  if (V.sig !== sig) {
    if (V.kind !== kind) { V.data = null; V.error = null; }
    V.sig = sig; V.kind = kind; V.loader = loader;
    fetchView(true);
  }
  return V.data;
}
async function fetchView(redraw) {
  const my = ++V.seq;
  V.loading = true;
  try {
    const d = await V.loader(!redraw);   // loader(true) = reloading the same page after a change
    if (my !== V.seq) return;
    V.data = d; V.error = null;
  } catch (e) {
    if (my !== V.seq) return;
    V.error = e; V.data = null;
  } finally { if (my === V.seq) V.loading = false; }
  if (redraw) { if ($('#issues-body')) refreshIssues(false); else render(); }
}
/** Load the current page's data again (after a change), keeping what's on screen until it arrives. */
const refreshView = () => (V.loader ? fetchView(false) : Promise.resolve());
const loadingHtml = () => `<div class="loading" role="status"><span class="spinner"></span>Loading…</div>`;
function loadErrorHtml(what) {
  return `<div class="empty"><h3>Couldn't load ${what}</h3><p>${esc(V.error?.message || '')}</p><button class="btn" data-act="retry">Try again</button></div>`;
}

/** Run a write, reload the workspace summary and the current page, re-render. */
async function mutate(fn, okMsg) {
  try {
    const r = await fn();
    S.db = await api.state();
    await refreshView();
    render();
    if (okMsg) toast(typeof okMsg === 'function' ? okMsg(r) : okMsg);
    if (S.tape) refreshTape();   // your own change shows up on the tape straight away
    return r ?? true;
  } catch (e) {
    if (!e.quiet) toast('Error: ' + e.message, true);
    refreshHealth();
    return null;
  }
}
/** Ask the server which database it is using; shown as a badge in the sidebar
 *  and as a banner while the database (or the Ticker server) is unreachable. */
async function refreshHealth() {
  const before = JSON.stringify(S.health);
  const wasDown = S.health && !S.health.ok;
  try { S.health = await api.call('GET', '/api/health'); }
  catch (e) { S.health = { ok: false, serverDown: e instanceof TypeError }; } // TypeError = no response at all
  showOffline(S.health);
  if (S.health.ok && wasDown && S.db) {
    // Back online: reload so the screen matches what is really saved.
    try { S.db = await api.state(); await refreshView(); toast('Reconnected to the database'); } catch (e) {}
  }
  if (JSON.stringify(S.health) !== before && S.db) render();
}
/** Keep checking: every 15 s normally, every 5 s while offline so recovery shows up quickly. */
function watchHealth() {
  setTimeout(async () => { await refreshHealth(); watchHealth(); }, S.health && !S.health.ok ? 5000 : 15000);
}
function showOffline(h) {
  let b = $('#offline');
  if (!b) {
    b = document.createElement('div');
    b.id = 'offline'; b.className = 'offline-banner'; b.setAttribute('role', 'alert'); b.hidden = true;
    document.body.prepend(b);
  }
  b.hidden = !!h?.ok;
  if (!h?.ok) {
    b.innerHTML = `${I.alert}<span><b>${h?.serverDown ? "Can't reach the Ticker server." : "Can't reach the database."}</b>
      Changes won't be saved until it's back. Retrying automatically…</span>`;
  }
}
/** Save without re-rendering (used while the user is typing). */
async function saveQuiet(id, patch) {
  try {
    const r = await api.update('issues', id, patch);
    const i = byId('issues', id); if (i) Object.assign(i, r);
  } catch (e) { if (!e.quiet) toast('Error: ' + e.message, true); refreshHealth(); }
}
const timers = {};
const debounce = (key, ms, fn) => { clearTimeout(timers[key]); timers[key] = setTimeout(fn, ms); };

// ---------- theme ----------
function applyTheme() {
  if (S.theme === 'light' || S.theme === 'dark') document.documentElement.dataset.theme = S.theme;
  else delete document.documentElement.dataset.theme;
}
function setTheme(t) { S.theme = t; store('tl-theme', t === 'system' ? undefined : t); applyTheme(); render(); }
const cycleTheme = () => setTheme({ system: 'light', light: 'dark', dark: 'system' }[S.theme] || 'system');

// ---------- toast ----------
function toast(msg, err) {
  const el = document.createElement('div');
  el.className = 'toast' + (err ? ' err' : '');
  el.textContent = msg;
  $('#toasts').appendChild(el);
  setTimeout(() => { el.classList.add('out'); setTimeout(() => el.remove(), 300); }, 2600);
}

// ---------- router ----------
function parseRoute() {
  const parts = location.hash.replace(/^#\/?/, '').split('/').filter(Boolean);
  return { name: parts[0] || 'overview', arg: parts[1] ? decodeURIComponent(parts[1]) : null };
}
window.addEventListener('hashchange', () => {
  S.navOpen = false; closeMenu(); closeModal(); render();
  $('main')?.scrollTo(0, 0);
});

function render() {
  if (!S.db) return;
  const r = parseRoute();
  S.ctx = { query: {}, defaults: {} };
  const main = page(r);
  $('#app').className = (S.rail ? 'rail' : '') + (canEdit() ? '' : ' read-only');
  $('#app').innerHTML = `<aside class="sidebar ${S.navOpen ? 'open' : ''}">${sidebar(r)}</aside><div class="scrim" data-act="close-nav"></div><main>${main}</main>`;
  const t = $('#f-title'); if (t) autosize(t);
  const d = $('#f-desc'); if (d) autosize(d);
  updateCount();
  watchMore();
  document.title = pageTitle(r) + ' · Ticker';
}
function page(r) {
  switch (r.name) {
    case 'overview': return overviewPage();
    case 'my-issues': return issuesPage({ key: 'my', title: 'My issues', subtitle: 'Issues assigned to you.', query: { assignee: [me()] }, defaults: { assigneeId: me() } });
    case 'issues': return issuesPage({ key: 'all', title: 'Issues', subtitle: `All issues in ${esc(S.db.meta.workspace)}.` });
    case 'projects': return r.arg ? projectPage(r.arg) : projectsPage();
    case 'issue': return issuePage(r.arg);
    case 'settings': return settingsPage();
    case 'timesheet': return timesheetPage(r.arg);
    case 'hours': return hoursPage();
    case 'recap': return recapPage(r.arg);
    default: return notFound('Page not found');
  }
}
function pageTitle(r) {
  if (r.name === 'issue') { const i = V.kind === 'issue' ? V.data?.issue : null; return i ? `${issueKey(i)} ${i.title}` : 'Issue'; }
  if (r.name === 'projects' && r.arg) return byId('projects', r.arg)?.name || 'Project';
  return { overview: 'Overview', 'my-issues': 'My issues', issues: 'Issues', projects: 'Projects', settings: 'Settings', timesheet: 'Timesheet', hours: 'Hours' }[r.name] || 'Ticker';
}
const navToggle = () => `<button class="ib nav-toggle" data-act="toggle-nav" title="Menu">${I.menu}</button>`;
const notFound = (msg) => `<div class="empty"><h3>${esc(msg)}</h3><p>It may have been deleted.</p><a class="btn" href="#/issues">Back to issues</a></div>`;

// ---------- sidebar ----------
function sidebar(r) {
  const nav = (href, icon, label, active, count = '') =>
    `<a class="nav ${active ? 'on' : ''}" href="${href}" title="${label}">${icon}<span class="nav-text">${label}</span>${count !== '' ? `<span class="nav-count">${count}</span>` : ''}</a>`;
  const myOpen = S.db.stats.memberOpen[me()] || 0;
  const projects = S.db.projects.filter((p) => p.status !== 'completed');
  const h = S.health;
  const dbBadge = h?.ok
    ? `<div class="db-badge" title="Connected to ${esc(h.engine)} ${esc(h.version)} — ${esc(h.server)} / ${esc(h.database)}">${I.db}<span class="nav-text">${esc(h.engine)} · ${esc(h.database)}</span><i class="db-dot ok"></i></div>`
    : `<div class="db-badge bad" title="The database is not reachable">${I.alert}<span class="nav-text">Database offline</span><i class="db-dot"></i></div>`;
  return `
    <div class="ws"><span class="ws-logo">${LOGO}</span><span class="ws-name">${esc(S.db.meta.workspace)}</span>
      <button class="ib rail-toggle" data-act="toggle-rail" title="${S.rail ? 'Expand' : 'Collapse'} sidebar">${I.rail}</button></div>
    <div class="side-actions">
      <button class="side-search" data-act="palette" title="Search (Ctrl+K)">${I.search}<span>Search</span><kbd>Ctrl K</kbd></button>
      <button class="ib new" data-act="new-issue" title="New issue (C)">${I.edit}</button>
    </div>
    <nav class="nav-group">
      ${nav('#/overview', I.home, 'Overview', r.name === 'overview')}
      ${nav('#/my-issues', I.me, 'My issues', r.name === 'my-issues', myOpen || '')}
      ${nav('#/issues', I.issues, 'Issues', r.name === 'issues' || r.name === 'issue')}
      ${nav('#/projects', I.projects, 'Projects', r.name === 'projects' && !r.arg)}
      ${canLogTime() || isAdmin() ? nav('#/timesheet', I.clock, 'Timesheet', r.name === 'timesheet') : ''}
      ${nav('#/hours', I.chart, 'Hours', r.name === 'hours')}
      ${nav('#/recap', I.spark, 'Your week', r.name === 'recap')}
    </nav>
    <div class="nav-label">Active projects</div>
    <nav class="nav-group">
      ${projects.map((p) => nav('#/projects/' + p.id, `<span class="nav-dot" style="background:${esc(p.color)}"></span>`, esc(p.name), r.name === 'projects' && r.arg === p.id)).join('')}
      <button class="nav" data-act="new-project" title="New project">${I.plus}<span class="nav-text">New project</span></button>
    </nav>
    <div class="side-foot">
      ${nav('#/settings', I.settings, 'Settings', r.name === 'settings', isAdmin() ? S.db.members.filter((m) => m.pending).length || '' : '')}
      ${dbBadge}
      <div class="me-row">${avatar(me(), 'sm')}<span class="me-name">${esc(member(me())?.name || '')}</span>
        <button class="ib" data-act="cycle-theme" title="Theme: ${S.theme}">${themeIcon()}</button>
        <button class="ib" data-act="sign-out" title="Sign out">${I.logout}</button></div>
    </div>`;
}

// ---------- shared bits ----------
const labelsHtml = (i) => (i.labelIds || []).map((id) => { const l = byId('labels', id); return l ? `<span class="lbl"><i style="background:${esc(l.color)}"></i>${esc(l.name)}</span>` : ''; }).join('');
const projChip = (i) => { const p = byId('projects', i.projectId); return p ? `<span class="proj-chip">${dot(p.color)}${esc(p.name)}</span>` : ''; };
const dueChip = (i) => (i.dueDate ? `<span class="due ${isOverdue(i.dueDate) && isOpen(i) ? 'overdue' : ''}" title="Due date">${I.cal}${fmtDue(i.dueDate)}</span>` : '');
/** Hours logged vs estimate (TRK-39): "4.5/6 h", red once it runs over. Nothing when there's neither. */
function estChip(i) {
  const e = i.estimate, l = i.logged || 0;
  if (!e && !l) return '';
  const over = !!e && l > e;
  const tip = !e ? `${fmtH(l)} h logged, no estimate`
    : over ? `${fmtH(l)} h logged: ${fmtH(l - e)} h over the ${fmtH(e)} h estimate` : `${fmtH(l)} of ${fmtH(e)} h estimated`;
  return `<span class="est-chip ${over ? 'over' : ''}" title="${tip}">${I.clock}${e ? `${fmtH(l)}/${fmtH(e)} h` : `${fmtH(l)} h`}</span>`;
}
const pstatusChip = (s) => { const x = PSTATUS_MAP[s] || PSTATUS[0]; return `<span class="pstatus"><i style="background:${x.color}"></i>${x.name}</span>`; };
function projStats(pid) {
  const { total = 0, done = 0 } = S.db.stats.projects[pid] || {};
  return { total, done, pct: total ? Math.round((done * 100) / total) : 0 };
}

// ---------- dependencies (TRK-45) ----------
const isClosed = (s) => s === 'done' || s === 'canceled';
const depKey = (d) => `${S.db.meta.teamKey}-${d.number}`;
/** "Blocked" chip with what it's waiting on in the tooltip. */
function blockedChip(i) {
  if (!i.blocked) return '';
  const open = (i.blockedBy || []).filter((d) => !isClosed(d.status));
  return `<span class="blocked-chip" title="${esc('Blocked by ' + open.map((d) => `${depKey(d)} ${d.title}`).join(', '))}">${I.lock}Blocked</span>`;
}
function depList(i, side) {
  const list = side === 'by' ? i.blockedBy || [] : i.blocks || [];
  const rm = (d) => canEdit() ? `<button class="ib sm dep-x" data-act="dep-remove" data-blocker="${side === 'by' ? d.id : i.id}" data-blocked="${side === 'by' ? i.id : d.id}" title="Remove this link" aria-label="Remove this link">${I.x}</button>` : '';
  return list.map((d) => `<div class="dep ${isClosed(d.status) ? 'closed' : ''}">${statusIcon(d.status)}<a href="#/issue/${depKey(d)}"><span class="mono">${depKey(d)}</span> ${esc(d.title)}</a>${rm(d)}</div>`).join('');
}
function depsHtml(i) {
  const add = (side) => canEdit() ? `<div class="dep-add"><input class="dep-input" data-side="${side}" data-id="${i.id}" list="dep-options" placeholder="${side === 'by' ? 'Add a blocker' : 'Add an issue this blocks'}: ${S.db.meta.teamKey}-12" aria-label="${side === 'by' ? 'Issue that blocks this one' : 'Issue this one blocks'}" autocomplete="off"></div>` : '';
  const opts = [...issueCache.values()].filter((x) => x.id !== i.id && !isClosed(x.status)).slice(0, 200)
    .map((x) => `<option value="${esc(`${issueKey(x)} ${x.title}`)}"></option>`).join('');
  return `<div class="deps">
    <div class="dep-h">Blocked by</div>${depList(i, 'by') || (canEdit() ? '' : '<div class="muted dep-none">Nothing</div>')}${add('by')}
    <div class="dep-h">Blocks</div>${depList(i, 'blocks') || (canEdit() ? '' : '<div class="muted dep-none">Nothing</div>')}${add('blocks')}
    <datalist id="dep-options">${opts}</datalist></div>`;
}
/** Overview: your issues that just got unblocked. */
function unblockedCard(list) {
  if (!list?.length) return '';
  return `<section class="card unblocked-card"><div class="card-head"><h2>Unblocked for you</h2><span class="muted watch-sub">What you were waiting on is done</span></div>
    <div class="mini-list">${list.map((i) => { const was = (i.blockedBy || []).filter((d) => isClosed(d.status)).map(depKey); return issueRow(byId('issues', i.id) || i, true).replace('<span class="row-meta">', `<span class="row-meta"><span class="muted unb-why">${esc(was.join(', '))} closed ${relTime(i.unblockedAt)}</span>`); }).join('')}</div></section>`;
}
async function addDep(input) {
  const raw = input.value.trim(); if (!raw) return;
  const m = raw.match(/^(?:[A-Za-z0-9]+-)?(\d+)\b/);
  if (!m) return toast(`Type an issue number like ${S.db.meta.teamKey}-12.`, true);
  const other = `${S.db.meta.teamKey}-${m[1]}`, me_ = input.dataset.id;
  const body = input.dataset.side === 'by' ? { blockerId: other, blockedId: me_ } : { blockerId: me_, blockedId: other };
  await mutate(() => api.call('POST', '/api/dependencies', body), input.dataset.side === 'by' ? `Now blocked by ${other}` : `Now blocks ${other}`);
}

function issueRow(i, compact = false) {
  return `<div class="row ${i.blocked ? 'is-blocked' : ''}" data-open="${i.id}">
    <button class="ib sm" data-menu="priority" data-id="${i.id}" title="Priority: ${PRIO_MAP[i.priority]?.name}">${prioIcon(i.priority)}</button>
    <span class="key">${issueKey(i)}</span>
    <button class="ib sm" data-menu="status" data-id="${i.id}" title="Status: ${STATUS_MAP[i.status]?.name}">${statusIcon(i.status)}</button>
    <span class="row-title">${esc(i.title)}</span>
    <span class="row-meta">
      ${compact ? blockedChip(i) + estChip(i) + dueChip(i) : `${blockedChip(i)}${labelsHtml(i)}${projChip(i)}${estChip(i)}${dueChip(i)}<span class="date">${shortDate(i.createdAt)}</span>`}
      <button class="ib sm" data-menu="assignee" data-id="${i.id}" title="Assignee">${avatar(i.assigneeId)}</button>
    </span>
  </div>`;
}

// ---------- issues page (list + board) ----------
const FILTERS = [
  { key: 'status', label: 'Status', items: () => STATUSES.map((s) => ({ value: s.id, label: s.name, icon: statusIcon(s.id) })) },
  { key: 'priority', label: 'Priority', items: () => PRIORITIES.map((p) => ({ value: p.id, label: p.name, icon: prioIcon(p.id) })) },
  { key: 'assignee', label: 'Assignee', items: () => [{ value: 'none', label: 'Unassigned', icon: avatar(null, 'xs') }, ...people().map((m) => ({ value: m.id, label: m.name, icon: avatar(m.id, 'xs') }))] },
  { key: 'label', label: 'Label', items: () => S.db.labels.map((l) => ({ value: l.id, label: l.name, icon: dot(l.color) })) },
  { key: 'project', label: 'Project', items: () => [{ value: 'none', label: 'No project', icon: I.projects }, ...S.db.projects.map((p) => ({ value: p.id, label: p.name, icon: dot(p.color) }))] },
];
const hasFilters = () => FILTERS.some((x) => S.filters[x.key].length) || !!S.filters.q.trim();

// The server filters, sorts and pages the issues (TRK-22). A page's own scope (e.g. "assigned
// to me") and the filter bar both apply: where both pick values for the same field, only
// values in both count; if none are, nothing matches.
const PAGE = 50;
const NOTHING = '~none~';
function both(scope = [], picked = []) {
  if (!scope.length) return picked;
  if (!picked.length) return scope;
  const x = scope.filter((v) => picked.includes(v));
  return x.length ? x : [NOTHING];
}
function issueQuery() {
  const f = S.filters, s = S.ctx.query || {};
  return {
    status: both(s.status, f.status), priority: both(s.priority, f.priority), assignee: both(s.assignee, f.assignee),
    label: both(s.label, f.label), project: both(s.project, f.project), q: f.q.trim(),
  };
}
/** Loads at least `want` issues (in pages of up to 200), so a refresh keeps what was already scrolled in. */
async function loadIssues(params, want = PAGE) {
  const items = []; let r;
  do {
    r = await api.issues({ ...params, offset: items.length, limit: Math.min(200, Math.max(PAGE, want - items.length)) });
    items.push(...r.items);
  } while (items.length < want && items.length < r.total && r.items.length);
  return { ...r, items };
}
/** The data for the issue list or board on screen: { items, total, counts } or, for the board, { cols }. */
function issuesData() {
  const q = issueQuery();
  const kind = 'issues:' + S.listKey + ':' + S.view;
  const sig = JSON.stringify([kind, q, S.view === 'list' ? S.groupBy : '']);
  if (S.view === 'board') {
    return viewData(kind, sig, async (refresh) => {
      const prev = refresh ? V.data?.cols : null;
      const cols = {};
      await Promise.all(STATUSES.map(async (s) => {
        const st = both(q.status, [s.id]);
        cols[s.id] = st[0] === NOTHING ? { items: [], total: 0 } : await loadIssues({ ...q, status: st }, prev?.[s.id]?.items.length || PAGE);
      }));
      return { cols };
    });
  }
  return viewData(kind, sig, (refresh) => loadIssues({ ...q, groupBy: S.groupBy }, refresh ? V.data?.items.length || PAGE : PAGE));
}

function issuesPage({ key, title, subtitle = '', query = {}, defaults = {}, headerExtra = '', crumbs = '', titleIcon = '' }) {
  S.ctx = { query, defaults };
  if (S.listKey !== key) { S.filters = emptyFilters(); S.listKey = key; }
  return `
  <header class="page-head">
    ${crumbs ? `<div class="crumbs-top">${crumbs}</div>` : ''}
    <div class="page-head-row">
      ${navToggle()}
      <div><h1 class="page-title">${titleIcon}${esc(title)}</h1>${subtitle ? `<p class="page-sub">${subtitle}</p>` : ''}</div>
      <span class="spacer"></span>
      <div class="seg">
        <button class="${S.view === 'list' ? 'on' : ''}" data-act="view" data-view="list">${I.list}<span class="btn-t">List</span></button>
        <button class="${S.view === 'board' ? 'on' : ''}" data-act="view" data-view="board">${I.board}<span class="btn-t">Board</span></button>
      </div>
      <button class="btn primary" data-act="new-issue">${I.plus}<span class="btn-t">New issue</span></button>
    </div>
    ${headerExtra}
    ${filterBar()}
  </header>
  <section id="issues-body" class="issues-body ${S.view}">${issuesBody()}</section>`;
}

function filterBar() {
  const f = S.filters;
  return `<div class="filters">
    <label class="search-box">${I.search}<input id="issue-search" placeholder="Search issues…  ( / )" value="${esc(f.q)}" autocomplete="off"></label>
    ${FILTERS.map((x) => { const n = f[x.key].length; return `<button class="chip ${n ? 'on' : ''}" data-act="filter" data-key="${x.key}">${x.label}${n ? ` <b>${n}</b>` : ''}${I.chev}</button>`; }).join('')}
    ${hasFilters() ? `<button class="chip ghost" data-act="clear-filters">Clear</button>` : ''}
    <span class="spacer"></span><span class="count" id="issue-count"></span>
    ${S.view === 'list' ? `<button class="chip on" data-act="group-by" title="Group issues by">${I.group}${(GROUPINGS[S.groupBy] || GROUPINGS.status).label}${I.chev}</button>` : ''}
  </div>`;
}

// How the list view can be grouped. Each group knows how to match issues and what a new issue in it defaults to.
const GROUPINGS = {
  status: { label: 'Status', groups: () => STATUSES.map((s) => ({ key: s.id, name: s.name, icon: statusIcon(s.id), match: (i) => i.status === s.id, defaults: { status: s.id } })) },
  priority: { label: 'Priority', groups: () => PRIORITIES.map((p) => ({ key: 'p' + p.id, name: p.name, icon: prioIcon(p.id), match: (i) => i.priority === p.id, defaults: { priority: p.id } })) },
  assignee: {
    label: 'Assignee', groups: () => [
      ...people().map((m) => ({ key: m.id, name: m.name, icon: avatar(m.id, 'xs'), match: (i) => i.assigneeId === m.id, defaults: { assigneeId: m.id } })),
      { key: 'none', name: 'Unassigned', icon: avatar(null, 'xs'), match: (i) => !member(i.assigneeId), defaults: { assigneeId: null } },
    ],
  },
  project: {
    label: 'Project', groups: () => [
      ...S.db.projects.map((p) => ({ key: p.id, name: p.name, icon: dot(p.color), match: (i) => i.projectId === p.id, defaults: { projectId: p.id } })),
      { key: 'none', name: 'No project', icon: I.projects, match: (i) => !byId('projects', i.projectId), defaults: { projectId: null } },
    ],
  },
  none: { label: 'No grouping', groups: () => [{ key: 'all', name: 'All issues', icon: I.issues, match: () => true, defaults: {} }] },
};
const currentGroups = () => (GROUPINGS[S.groupBy] || GROUPINGS.status).groups();

function issuesBody() {
  const d = issuesData();
  if (!d) return V.error ? loadErrorHtml('issues') : loadingHtml();
  if (S.view === 'board') return boardHtml(d.cols);
  if (!d.total) return emptyIssues();
  // Issues arrive in group order, so a group shows once its first issues are loaded; its count is the full count.
  const groups = currentGroups().map((g, ix) => ({ g, ix, items: d.items.filter(g.match), n: S.groupBy === 'none' ? d.total : d.counts[g.key] || 0 })).filter((x) => x.items.length);
  const left = d.total - d.items.length;
  return groups.map(({ g, ix, items, n }) => {
    const ck = S.groupBy + ':' + g.key;
    return `
    <div class="group">
      <div class="group-head" data-act="toggle-group" data-key="${esc(ck)}">
        <span class="caret ${S.collapsed[ck] ? 'closed' : ''}">${I.chev}</span>${g.icon}
        <span>${esc(g.name)}</span><span class="cnt">${n}</span><span class="spacer"></span>
        <button class="ib sm" data-act="new-issue" data-group="${ix}" title="New issue in ${esc(g.name)}">${I.plus}</button>
      </div>
      ${S.collapsed[ck] ? '' : items.map((i) => issueRow(i)).join('')}
    </div>`;
  }).join('') + (left > 0 ? moreHtml(left) : '');
}
const moreHtml = (left, status = '') =>
  `<div class="more" ${status ? `data-col="${status}"` : 'data-more="list"'}><button class="btn ghost sm" data-act="load-more" ${status ? `data-status="${status}"` : ''}>Show ${Math.min(left, PAGE)} more <span class="muted">(${left} left)</span></button></div>`;

/** Loads the next page of the list, or of one board column, and adds it to what's on screen. */
async function loadMore(status = '') {
  const d = V.data, sig = V.sig;
  const target = status ? d?.cols?.[status] : d;
  if (!target || target.items.length >= target.total || target.busy) return;
  target.busy = true;
  try {
    const q = issueQuery();
    const r = await api.issues(status ? { ...q, status: both(q.status, [status]), offset: target.items.length, limit: PAGE }
      : { ...q, groupBy: S.groupBy, offset: target.items.length, limit: PAGE });
    if (V.sig !== sig) return;   // the filters changed meanwhile
    const have = new Set(target.items.map((i) => i.id));   // an issue can move between pages if it changed meanwhile
    target.items.push(...r.items.filter((i) => !have.has(i.id)));
    target.total = r.total; if (r.counts) target.counts = r.counts;
  } catch (e) { toast('Error: ' + e.message, true); return; }
  finally { target.busy = false; }
  refreshIssues(false);
}
// Loads more automatically when the end of the list scrolls into view.
const moreObserver = 'IntersectionObserver' in window
  ? new IntersectionObserver((entries) => { for (const e of entries) if (e.isIntersecting) loadMore(e.target.dataset.col || ''); }, { rootMargin: '400px' })
  : null;
function watchMore() {
  if (!moreObserver) return;
  moreObserver.disconnect();
  $$('.more').forEach((el) => moreObserver.observe(el));
}
function emptyIssues() {
  return hasFilters()
    ? `<div class="empty"><h3>No matching issues</h3><p>Try changing or clearing your filters.</p><button class="btn" data-act="clear-filters">Clear filters</button></div>`
    : `<div class="empty"><h3>No issues here yet</h3><p>Create an issue to start tracking work.</p><button class="btn primary" data-act="new-issue">${I.plus} New issue</button></div>`;
}
function boardHtml(cols) {
  return `<div class="board">${STATUSES.map((s) => {
    const c = cols[s.id] || { items: [], total: 0 };
    const left = c.total - c.items.length;
    return `<div class="col" data-status="${s.id}">
      <div class="col-head">${statusIcon(s.id)}<span>${s.name}</span><span class="cnt">${c.total}</span><span class="spacer"></span>
        <button class="ib sm" data-act="new-issue" data-status="${s.id}" title="New issue">${I.plus}</button></div>
      <div class="col-body">${c.items.map(cardHtml).join('')}${left > 0 ? moreHtml(left, s.id) : ''}</div></div>`;
  }).join('')}</div>`;
}
function cardHtml(i) {
  return `<div class="card-i ${i.blocked ? 'is-blocked' : ''}" draggable="${canEdit()}" data-open="${i.id}">
    <div class="ci-top"><span class="key">${issueKey(i)}</span><span class="spacer"></span>
      <button class="ib sm" data-menu="assignee" data-id="${i.id}">${avatar(i.assigneeId, 'xs')}</button></div>
    <div class="ci-title">${statusIcon(i.status)}<span>${esc(i.title)}</span></div>
    <div class="ci-meta"><button class="ib sm" data-menu="priority" data-id="${i.id}" title="Priority">${prioIcon(i.priority)}</button>${blockedChip(i)}${labelsHtml(i)}${estChip(i)}${dueChip(i)}</div>
  </div>`;
}
function refreshIssues(withFilters = true) {
  const body = $('#issues-body'); if (!body) return;
  body.innerHTML = issuesBody();
  body.classList.toggle('stale', V.loading && !!V.data);
  if (withFilters) { const fb = $('.filters'); if (fb) fb.outerHTML = filterBar(); }
  updateCount();
  watchMore();
}
function updateCount() {
  const c = $('#issue-count'); if (!c) return;
  const d = V.kind?.startsWith('issues:') ? V.data : null;
  if (!d) { c.textContent = ''; return; }
  const n = d.cols ? Object.values(d.cols).reduce((a, x) => a + x.total, 0) : d.total;
  c.textContent = `${n} issue${n === 1 ? '' : 's'}`;
}

// ---------- issue detail ----------
function issuePage(key) {
  const d = viewData('issue', 'issue:' + key.toLowerCase(), async () => {
    const r = await api.call('GET', `/api/issues/${encodeURIComponent(key)}/full`);
    remember([r.issue]);
    return r;
  });
  if (!d) {
    if (V.error?.status === 404) return notFound('Issue not found');
    return `<header class="page-head slim"><div class="page-head-row">${navToggle()}<nav class="crumbs"><a href="#/issues">Issues</a>${I.chevR}<span class="cur">${esc(key)}</span></nav></div></header>
      ${V.error ? loadErrorHtml('this issue') : loadingHtml()}`;
  }
  const iss = byId('issues', d.issue.id) || d.issue;
  const proj = byId('projects', iss.projectId);
  const feed = d.comments;
  const ro = canEdit() ? '' : 'readonly';
  return `
  <header class="page-head slim"><div class="page-head-row">${navToggle()}
    <nav class="crumbs"><a href="#/issues">Issues</a>${proj ? `${I.chevR}<a href="#/projects/${proj.id}">${esc(proj.name)}</a>` : ''}${I.chevR}<span class="cur">${issueKey(iss)}</span></nav>
    <span class="spacer"></span>
    ${canLogTime() ? (S.focus?.issueId === iss.id
      ? `<button class="btn sm focus-btn on" data-act="focus-open">${I.clock}<span class="btn-t">Focusing</span></button>`
      : `<button class="btn sm focus-btn" data-act="focus-start" data-id="${iss.id}" title="Work on just this issue with a timer; the time goes into your timesheet">${I.clock}<span class="btn-t">Focus</span></button>`) : ''}
    <button class="btn ghost sm" data-act="copy-link">${I.link}<span class="btn-t">Copy link</span></button>
    <button class="btn ghost sm danger" data-act="delete-issue" data-id="${iss.id}">${I.trash}<span class="btn-t">Delete</span></button>
  </div></header>
  <div class="issue-layout">
    <article class="issue-main">
      <textarea class="issue-title" id="f-title" rows="1" data-id="${iss.id}" aria-label="Title" ${ro}>${esc(iss.title)}</textarea>
      <textarea class="issue-desc" id="f-desc" data-id="${iss.id}" placeholder="${ro ? 'No description' : 'Add a description…'}" aria-label="Description" ${ro}>${esc(iss.description || '')}</textarea>
      <div class="activity"><h3>Activity</h3>
        <div class="feed">
          <div class="feed-item">${avatar(iss.creatorId, 'xs')}<span><b>${esc(member(iss.creatorId)?.name || 'Someone')}</b> created the issue</span><span class="when">${relTime(iss.createdAt)}</span></div>
          ${feed.map(feedItem).join('')}
        </div>
        <div class="composer">${avatar(me(), 'sm')}
          <div class="comment-box"><textarea id="f-comment" placeholder="Leave a comment…"></textarea>
            <div class="comment-actions"><span class="hint" style="margin-right:auto">Ctrl+Enter to send</span><button class="btn primary sm" data-act="comment" data-id="${iss.id}">Comment</button></div></div>
        </div>
      </div>
    </article>
    <aside class="issue-side"><div class="side-inner">${propsPanel(iss)}</div></aside>
  </div>`;
}
function activityText(c) {
  const k = (n) => `<b>${esc(S.db.meta.teamKey)}-${esc(n)}</b>`;
  if (c.field === 'blockedBy') return c.to ? `marked this as blocked by ${k(c.to)}` : `removed the block from ${k(c.from)}`;
  if (c.field === 'unblocked') return `closed ${k(c.to)}, so this is no longer waiting on it`;
  const names = {
    status: (v) => STATUS_MAP[v]?.name, priority: (v) => PRIO_MAP[v]?.name,
    assigneeId: (v) => (v ? member(v)?.name : 'Unassigned'), projectId: (v) => (v ? byId('projects', v)?.name : 'No project'),
    estimate: (v) => (v ? `${v} h` : 'no estimate'),
  };
  const label = { status: 'status', priority: 'priority', assigneeId: 'assignee', projectId: 'project', estimate: 'estimate' }[c.field] || c.field;
  const n = names[c.field] || ((v) => v);
  return `changed ${label} from <b>${esc(n(c.from) || 'none')}</b> to <b>${esc(n(c.to) || 'none')}</b>`;
}
function feedItem(c) {
  const who = esc(member(c.authorId)?.name || 'Someone');
  if (c.kind === 'activity') return `<div class="feed-item">${avatar(c.authorId, 'xs')}<span><b>${who}</b> ${activityText(c)}</span><span class="when">${relTime(c.createdAt)}</span></div>`;
  const tsTag = c.workDate ? `<span class="tag ts-tag" title="Written on the timesheet">${I.clock}Timesheet note for ${esc(fmtDay(c.workDate))}</span>` : '';
  return `<div class="comment"><div class="comment-head">${avatar(c.authorId, 'xs')}<b>${who}</b>${tsTag}<span class="when">${relTime(c.createdAt)}</span>
    ${(c.authorId === me() && canComment()) || isAdmin() ? `<button class="ib sm" data-act="delete-comment" data-id="${c.id}" title="Delete comment">${I.trash}</button>` : ''}</div>
    <div class="comment-body">${esc(c.body).replace(/\n/g, '<br>')}</div></div>`;
}
/** Logged hours (everyone's timesheets) against the estimate, with a small bar (TRK-39). */
function loggedHtml(i) {
  const e = i.estimate, l = i.logged || 0;
  if (!e) return `<span class="est-logged">${fmtH(l)} h<span class="muted">${l ? ' from timesheets' : ', none yet'}</span></span>`;
  const over = l > e, pct = Math.min(100, (l * 100) / e);
  return `<div class="est-logged"><span>${fmtH(l)} of ${fmtH(e)} h</span>
    <span class="est-bar ${over ? 'over' : ''}"><i style="width:${pct}%"></i></span>
    <span class="est-note ${over ? 'over' : ''}">${over ? `${fmtH(l - e)} h over the estimate` : `${fmtH(e - l)} h left`}</span></div>`;
}
function propsPanel(i) {
  const p = byId('projects', i.projectId);
  const prop = (name, html) => `<div class="prop"><span class="prop-name">${name}</span><div>${html}</div></div>`;
  return `<div class="props">
    ${prop('Status', `<button class="prop-btn" data-menu="status" data-id="${i.id}">${statusIcon(i.status)} ${STATUS_MAP[i.status]?.name}</button>`)}
    ${prop('Priority', `<button class="prop-btn" data-menu="priority" data-id="${i.id}">${prioIcon(i.priority)} ${PRIO_MAP[i.priority]?.name}</button>`)}
    ${prop('Assignee', `<button class="prop-btn" data-menu="assignee" data-id="${i.id}">${avatar(i.assigneeId, 'xs')} ${esc(member(i.assigneeId)?.name || 'Unassigned')}</button>`)}
    ${prop('Labels', `<div class="prop-labels">${labelsHtml(i)}<button class="prop-btn add" data-menu="labels" data-id="${i.id}">${I.plus}${(i.labelIds || []).length ? '' : 'Add label'}</button></div>`)}
    ${prop('Project', `<button class="prop-btn" data-menu="project" data-id="${i.id}">${p ? dot(p.color) : I.projects} ${esc(p?.name || 'No project')}</button>`)}
    ${prop('Due date', `<input type="date" class="prop-date" data-id="${i.id}" value="${esc(i.dueDate || '')}" ${canEdit() ? '' : 'disabled'}>`)}
    ${prop('Estimate', `<span class="est-prop"><input class="prop-est" inputmode="decimal" autocomplete="off" data-id="${i.id}" value="${i.estimate ? fmtH(i.estimate) : ''}" placeholder="${canEdit() ? 'Add' : 'None'}" aria-label="Estimate in hours" ${canEdit() ? '' : 'disabled'}><span class="muted">hours</span></span>`)}
    ${prop('Logged', loggedHtml(i))}
    ${prop('Dependencies', depsHtml(i))}
  </div>
  <div class="side-meta">Created ${relTime(i.createdAt)} by ${esc(member(i.creatorId)?.name || 'someone')}<br>Updated ${relTime(i.updatedAt)}</div>`;
}
function autosize(el) { el.style.height = 'auto'; el.style.height = el.scrollHeight + 'px'; }

// ---------- property menus (used by rows, cards, detail panel and the new-issue modal) ----------
function propTarget(id) {
  if (id === 'draft') return { get: () => S.draft, set: (patch) => { Object.assign(S.draft, patch); refreshDraft(); } };
  return { get: () => byId('issues', id), set: (patch) => mutate(() => api.update('issues', id, patch)) };
}
function openPropMenu(anchor, kind, id) {
  const t = propTarget(id), cur = t.get();
  if (!cur) return;
  const cfg = {
    status: () => ({ items: STATUSES.map((s) => ({ value: s.id, label: s.name, icon: statusIcon(s.id) })), selected: [cur.status], onPick: (v) => t.set({ status: v }) }),
    priority: () => ({ items: PRIORITIES.map((p) => ({ value: p.id, label: p.name, icon: prioIcon(p.id) })), selected: [cur.priority], onPick: (v) => t.set({ priority: v }) }),
    assignee: () => ({ items: [{ value: null, label: 'Unassigned', icon: avatar(null, 'xs') }, ...people().map((m) => ({ value: m.id, label: m.name + (m.id === me() ? ' (you)' : ''), icon: avatar(m.id, 'xs') }))], selected: [cur.assigneeId ?? null], onPick: (v) => t.set({ assigneeId: v }) }),
    project: () => ({ items: [{ value: null, label: 'No project', icon: I.projects }, ...S.db.projects.map((p) => ({ value: p.id, label: p.name, icon: dot(p.color) }))], selected: [cur.projectId ?? null], onPick: (v) => t.set({ projectId: v }) }),
    labels: () => ({ multi: true, items: S.db.labels.map((l) => ({ value: l.id, label: l.name, icon: dot(l.color) })), selected: [...(cur.labelIds || [])], onPick: (v) => t.set({ labelIds: v }) }),
  }[kind];
  if (cfg) openMenu(anchor, cfg());
}

function openMenu(anchor, { items, selected = [], multi = false, onPick }) {
  closeMenu();
  let sel = [...selected], q = '', active = 0;
  const el = document.createElement('div');
  el.className = 'menu';
  el.innerHTML = `<input class="menu-search" placeholder="Filter…" autocomplete="off"><div class="menu-list"></div>`;
  document.body.appendChild(el);
  const list = $('.menu-list', el), input = $('.menu-search', el);
  const visible = () => items.filter((it) => it.label.toLowerCase().includes(q.toLowerCase()));
  const draw = () => {
    const v = visible(); active = Math.min(active, Math.max(0, v.length - 1));
    list.innerHTML = v.length ? v.map((it, ix) => `<div class="menu-item ${ix === active ? 'active' : ''}" data-ix="${ix}"><span class="mi-icon">${it.icon || ''}</span><span class="mi-label">${esc(it.label)}</span>${sel.includes(it.value) ? `<span class="mi-check">${I.check}</span>` : ''}</div>`).join('') : `<div class="menu-empty">No results</div>`;
  };
  const setActive = (ix) => { active = ix; $$('.menu-item', list).forEach((m) => m.classList.toggle('active', +m.dataset.ix === ix)); $(`.menu-item[data-ix="${ix}"]`, list)?.scrollIntoView({ block: 'nearest' }); };
  const pick = (ix) => {
    const it = visible()[ix]; if (!it) return;
    if (multi) { sel = sel.includes(it.value) ? sel.filter((x) => x !== it.value) : [...sel, it.value]; draw(); onPick(sel); }
    else { closeMenu(); onPick(it.value); }
  };
  list.addEventListener('mousedown', (e) => e.preventDefault());
  list.addEventListener('click', (e) => { const m = e.target.closest('.menu-item'); if (m) pick(+m.dataset.ix); });
  list.addEventListener('mousemove', (e) => { const m = e.target.closest('.menu-item'); if (m && +m.dataset.ix !== active) setActive(+m.dataset.ix); });
  input.addEventListener('input', () => { q = input.value; active = 0; draw(); });
  input.addEventListener('keydown', (e) => {
    const n = visible().length;
    if (e.key === 'ArrowDown' && n) { e.preventDefault(); setActive((active + 1) % n); }
    else if (e.key === 'ArrowUp' && n) { e.preventDefault(); setActive((active - 1 + n) % n); }
    else if (e.key === 'Enter') { e.preventDefault(); e.stopPropagation(); pick(active); }
    else if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); closeMenu(); }
  });
  draw();
  const r = anchor.getBoundingClientRect();
  el.style.left = Math.max(8, Math.min(r.left, innerWidth - 248)) + 'px';
  el.style.top = r.bottom + 4 + 'px';
  const h = el.offsetHeight;
  if (r.bottom + 4 + h > innerHeight - 8) el.style.top = Math.max(8, r.top - h - 4) + 'px';
  input.focus();
  S.menu = el;
}
function closeMenu() { S.menu?.remove(); S.menu = null; }
document.addEventListener('mousedown', (e) => { if (S.menu && !S.menu.contains(e.target)) closeMenu(); }, true);

// ---------- modals ----------
function openModal(html, cls = '') {
  closeModal();
  const ov = document.createElement('div');
  ov.className = 'overlay';
  ov.innerHTML = `<div class="modal ${cls}" role="dialog" aria-modal="true">${html}</div>`;
  ov.addEventListener('mousedown', (e) => { if (e.target === ov) closeModal(); });
  document.body.appendChild(ov);
  S.overlay = ov; S.modal = ov.firstElementChild;
}
function closeModal() { S.overlay?.remove(); S.overlay = null; S.modal = null; }

function openNewIssue(over = {}) {
  closeMenu();
  S.draft = { title: '', description: '', status: 'todo', priority: 0, assigneeId: null, projectId: null, labelIds: [], dueDate: null, ...S.ctx.defaults, ...over };
  openModal(`
    <div class="modal-head"><span class="crumb-chip">${esc(S.db.meta.teamKey)}</span>${I.chevR}<span>New issue</span><span class="spacer"></span><button class="ib" data-act="close-modal" title="Close (Esc)">${I.x}</button></div>
    <input id="d-title" class="d-title" placeholder="Issue title" autocomplete="off">
    <textarea id="d-desc" class="d-desc" placeholder="Add a description…"></textarea>
    <div class="d-props" id="d-props">${draftProps()}</div>
    <div class="modal-foot"><span class="hint">Ctrl+Enter to create</span><span class="spacer"></span>
      <button class="btn ghost" data-act="close-modal">Cancel</button><button class="btn primary" data-act="create-issue">Create issue</button></div>`, 'modal-issue');
  $('#d-title').focus();
}
function draftProps() {
  const d = S.draft, p = byId('projects', d.projectId);
  return `
    <button class="pill" data-menu="status" data-id="draft">${statusIcon(d.status)} ${STATUS_MAP[d.status].name}</button>
    <button class="pill" data-menu="priority" data-id="draft">${prioIcon(d.priority)} ${d.priority ? PRIO_MAP[d.priority].name : 'Priority'}</button>
    <button class="pill" data-menu="assignee" data-id="draft">${avatar(d.assigneeId, 'xs')} ${d.assigneeId ? esc(member(d.assigneeId)?.name) : 'Assignee'}</button>
    <button class="pill" data-menu="project" data-id="draft">${p ? dot(p.color) : I.projects} ${p ? esc(p.name) : 'Project'}</button>
    <button class="pill" data-menu="labels" data-id="draft">${I.tag} ${d.labelIds.length ? d.labelIds.map((id) => esc(byId('labels', id)?.name)).join(', ') : 'Labels'}</button>
    <label class="pill date-pill" title="Due date">${I.cal}<input type="date" id="d-due" value="${esc(d.dueDate || '')}"></label>
    <label class="pill est-pill" title="Estimate in hours">${I.clock}<input id="d-est" inputmode="decimal" autocomplete="off" placeholder="Estimate" value="${esc(d.estimateText || '')}"><span class="muted">h</span></label>`;
}
function refreshDraft() { const el = $('#d-props'); if (el) el.innerHTML = draftProps(); }
async function createIssue() {
  const title = $('#d-title').value.trim();
  if (!title) { $('#d-title').focus(); toast('Give the issue a title', true); return; }
  const est = parseHours($('#d-est')?.value ?? '');
  if (est === null || est < 0) { $('#d-est').focus(); toast('Estimate must be a number of hours, like 6 or 1.5.', true); return; }
  const { estimateText, ...draft } = S.draft;
  const data = { ...draft, title, description: $('#d-desc').value, dueDate: $('#d-due').value || null, estimate: est || null, creatorId: me() };
  closeModal();
  await mutate(() => api.create('issues', data), (r) => `Created ${S.db.meta.teamKey}-${r.number}`);
}

const PROJECT_COLORS = ['#5b8def', '#c96442', '#3f9f6e', '#a970d6', '#d4932f', '#e5484d', '#3fb5b5', '#8a8780'];
function openProjectModal(p = null) {
  const v = p || { name: '', description: '', status: 'planned', leadId: me(), targetDate: '', color: PROJECT_COLORS[S.db.projects.length % PROJECT_COLORS.length] };
  const colors = PROJECT_COLORS.includes(v.color) ? PROJECT_COLORS : [v.color, ...PROJECT_COLORS];
  openModal(`
    <div class="modal-head"><b>${p ? 'Edit project' : 'New project'}</b><span class="spacer"></span><button class="ib" data-act="close-modal">${I.x}</button></div>
    <div class="form">
      <label>Name<input id="p-name" value="${esc(v.name)}" placeholder="e.g. Mobile app v2" autocomplete="off"></label>
      <label>Description<textarea id="p-desc" rows="3" placeholder="What is this project about?">${esc(v.description || '')}</textarea></label>
      <div class="form-row">
        <label>Status<select id="p-status">${PSTATUS.map((s) => `<option value="${s.id}" ${s.id === v.status ? 'selected' : ''}>${s.name}</option>`).join('')}</select></label>
        <label>Lead<select id="p-lead"><option value="">No lead</option>${people().map((m) => `<option value="${m.id}" ${m.id === v.leadId ? 'selected' : ''}>${esc(m.name)}</option>`).join('')}</select></label>
        <label>Target date<input type="date" id="p-target" value="${esc(v.targetDate || '')}"></label>
      </div>
      <label>Color<div class="swatches">${colors.map((c) => `<label class="sw"><input type="radio" name="p-color" value="${esc(c)}" ${c === v.color ? 'checked' : ''}><span style="background:${esc(c)}"></span></label>`).join('')}</div></label>
    </div>
    <div class="modal-foot">${p && isAdmin() ? `<button class="btn ghost danger" data-act="delete-project" data-id="${p.id}">${I.trash} Delete</button>` : ''}<span class="spacer"></span>
      <button class="btn ghost" data-act="close-modal">Cancel</button><button class="btn primary" data-act="save-project" data-id="${p?.id || ''}">${p ? 'Save changes' : 'Create project'}</button></div>`, 'modal-form');
  $('#p-name').focus();
}
async function saveProject(t) {
  const name = $('#p-name').value.trim();
  if (!name) { $('#p-name').focus(); toast('Project name is required', true); return; }
  const data = {
    name, description: $('#p-desc').value.trim(), status: $('#p-status').value, leadId: $('#p-lead').value || null,
    targetDate: $('#p-target').value || null, color: $('input[name="p-color"]:checked')?.value || PROJECT_COLORS[0],
  };
  const id = t.dataset.id;
  closeModal();
  const r = await mutate(() => (id ? api.update('projects', id, data) : api.create('projects', data)), id ? 'Project updated' : 'Project created');
  if (r && !id) location.hash = '#/projects/' + r.id;
}

// ---------- command palette ----------
function openPalette() {
  closeMenu();
  openModal(`<div class="pal-input-wrap">${I.search}<input id="pal-input" placeholder="Type a command or search issues…" autocomplete="off"></div>
    <div class="pal-list" id="pal-list"></div>
    <div class="pal-foot"><span><kbd>↑</kbd> <kbd>↓</kbd> to navigate</span><span><kbd>Enter</kbd> to select</span><span><kbd>Esc</kbd> to close</span></div>`, 'modal-pal');
  S.pal = { active: 0, items: [], fq: null, found: null };
  drawPalette();
  $('#pal-input').focus();
}
function paletteItems(q) {
  const ql = q.trim().toLowerCase();
  const go = (label, hash, icon) => ({ label, icon, group: 'Navigate', run: () => { location.hash = hash; } });
  const cmds = [
    canEdit() && { label: 'Create new issue', icon: I.plus, group: 'Actions', hint: 'C', run: () => openNewIssue() },
    canEdit() && { label: 'Create new project', icon: I.projects, group: 'Actions', run: () => openProjectModal() },
    { label: 'Switch theme', icon: themeIcon(), group: 'Actions', run: () => cycleTheme() },
    go('Go to Overview', '#/overview', I.home), go('Go to My issues', '#/my-issues', I.me), go('Go to Issues', '#/issues', I.issues),
    go('Go to Projects', '#/projects', I.projects), go('Go to Settings', '#/settings', I.settings),
  ].filter((x) => x && (!ql || x.label.toLowerCase().includes(ql)));
  // Issues come from the server (searchPalette); until they arrive only commands show.
  const issues = (S.pal.fq === q.trim() && S.pal.found ? S.pal.found : [])
    .map((i) => ({ label: i.title, key: issueKey(i), icon: statusIcon(i.status), group: ql ? 'Issues' : 'Recent issues', run: () => { location.hash = '#/issue/' + issueKey(i); } }));
  const projects = ql ? S.db.projects.filter((p) => p.name.toLowerCase().includes(ql)).map((p) => ({ label: p.name, icon: dot(p.color), group: 'Projects', run: () => { location.hash = '#/projects/' + p.id; } })) : [];
  return [...cmds, ...issues, ...projects];
}
/** Asks the server for issues matching the palette text (the 5 most recently updated when it's empty). */
function searchPalette(q) {
  const qt = q.trim();
  if (S.pal.fq === qt) return;
  S.pal.fq = qt; S.pal.found = null;
  debounce('pal', qt ? 150 : 0, async () => {
    try {
      const r = await api.issues({ q: qt, sort: 'updated', limit: qt ? 12 : 5 });
      if (S.pal?.fq === qt && $('#pal-input')) { S.pal.found = r.items; drawPalette(); }
    } catch (e) { /* the commands still work */ }
  });
}
function drawPalette() {
  searchPalette($('#pal-input').value);
  const items = paletteItems($('#pal-input').value);
  S.pal.items = items;
  S.pal.active = Math.min(S.pal.active, Math.max(items.length - 1, 0));
  let g = '';
  $('#pal-list').innerHTML = items.length ? items.map((it, ix) => {
    const head = it.group !== g ? `<div class="pal-group">${esc((g = it.group))}</div>` : '';
    return `${head}<div class="pal-item ${ix === S.pal.active ? 'active' : ''}" data-pal="${ix}"><span class="mi-icon">${it.icon}</span>${it.key ? `<span class="key">${it.key}</span>` : ''}<span class="pal-label">${esc(it.label)}</span>${it.hint ? `<kbd>${it.hint}</kbd>` : ''}</div>`;
  }).join('') : `<div class="menu-empty">No results</div>`;
  $('.pal-item.active')?.scrollIntoView({ block: 'nearest' });
}
function runPalette(ix) { const it = S.pal?.items[ix]; if (!it) return; closeModal(); it.run(); }

// ---------- overview ----------
// ---------- weekly recap (TRK-42) ----------
// "Your week in Ticker": what you closed, the hours, your biggest win and your streaks. Ready from Friday.
const recapSeenKey = (week) => `tl-recap-${me()}-${week}`;
/** Overview banner, Friday to Sunday, until you open the recap or dismiss it. */
function recapBanner() {
  const week = mondayOf(null);
  if (![5, 6, 0].includes(new Date().getDay())) return '';   // Friday, Saturday, Sunday
  if (load(recapSeenKey(week), '') === '1') return '';
  return `<div class="recap-banner">${I.spark}<span><b>Your week in Ticker is ready.</b> What you closed, your hours and your streaks.</span>
    <a class="btn sm primary" href="#/recap">See your week</a><button class="ib sm" data-act="recap-dismiss" title="Dismiss" aria-label="Dismiss">${I.x}</button></div>`;
}
function recapPage(weekArg) {
  const thisWeek = mondayOf(null);
  let week = mondayOf(weekArg && /^\d{4}-\d{2}-\d{2}$/.test(weekArg) ? weekArg : null);
  if (week > thisWeek) week = thisWeek;
  const memberId = isAdmin() && S.recapMember ? S.recapMember : me();
  const own = memberId === me();
  const d = viewData('recap', `recap:${memberId}:${week}`, () => api.call('GET', `/api/recap?week=${week}&member=${encodeURIComponent(memberId)}`));
  if (own && week === thisWeek && d?.ready) store(recapSeenKey(week), '1');
  const who = member(memberId);
  const pickWho = isAdmin()
    ? `<select class="ts-who" id="recap-member" title="Whose week">${people().map((m) => `<option value="${m.id}" ${m.id === memberId ? 'selected' : ''}>${esc(m.name)}${m.id === me() ? ' (you)' : ''}</option>`).join('')}</select>` : '';
  const head = `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title hero">${own ? 'Your week' : esc(who?.name || 'Someone') + "'s week"} in Ticker</h1><p class="page-sub">${weekLabel(week)}</p></div>
    <span class="spacer"></span>${pickWho}
    <div class="seg ts-weeknav"><button data-act="recap-week" data-week="${addDays(week, -7)}" title="Previous week">${I.chevL}</button><button data-act="recap-week" data-week="${thisWeek}" class="${week === thisWeek ? 'on' : ''}">This week</button><button data-act="recap-week" data-week="${addDays(week, 7)}" title="Next week" ${week >= thisWeek ? 'disabled' : ''}>${I.chevR}</button></div>
  </div></header>`;
  if (!d) return head + (V.error ? loadErrorHtml('the recap') : loadingHtml());
  if (d.week !== week || d.memberId !== memberId) return head + loadingHtml();
  const key = (n) => `${S.db.meta.teamKey}-${n}`;
  const link = (i, extra = '') => `<a class="recap-issue" href="#/issue/${key(i.number)}"><span class="mono">${key(i.number)}</span><span class="t">${esc(i.title)}</span>${extra}</a>`;
  const diff = d.hours - d.lastWeekHours;
  const stat = (label, value, sub) => `<div class="stat"><div class="stat-label">${label}</div><div class="stat-value">${value}</div><div class="stat-sub">${sub}</div></div>`;
  const quiet = !d.closed.length && !d.hours && !d.created && !d.comments;
  const streak = (n, one, many, none) => `<div class="streak ${n ? 'on' : ''}"><span class="streak-n">${n}</span><span>${n ? (n === 1 ? one : many) : none}</span></div>`;
  return head + `
  <div class="overview recap">
    ${!d.ready ? `<div class="ts-note">${own ? 'Your' : 'This'} recap is ready on Friday. Here's how the week is going so far.</div>` : ''}
    <div class="stats">
      ${stat('Issues closed', d.closed.length, d.closed.length ? (d.closed.length === 1 ? 'one done' : 'done and dusted') : 'none this week')}
      ${stat('Hours logged', fmtH(d.hours), d.lastWeekHours || d.hours ? `${diff === 0 ? 'same as' : `${fmtH(Math.abs(diff))} h ${diff > 0 ? 'more than' : 'less than'}`} last week` : 'nothing logged')}
      ${stat('Issues created', d.created, 'new this week')}
      ${stat('Comments', d.comments, d.leaveDays ? `${d.leaveDays} day${d.leaveDays === 1 ? '' : 's'} of leave too` : 'written this week')}
    </div>
    ${quiet ? `<div class="empty"><h3>A quiet week</h3><p>Nothing closed or logged ${own ? 'by you ' : ''}this week${d.leaveDays ? `, with ${d.leaveDays} day${d.leaveDays === 1 ? '' : 's'} of leave` : ''}.</p></div>` : ''}
    <div class="ov-grid">
      <section class="card recap-win"><div class="card-head"><h2>Biggest win</h2></div>
        ${d.win ? `<div class="win">${statusIcon('done')}<div>${link(d.win)}<div class="win-why">${esc(d.win.why)}${d.win.priority ? ` · ${esc(PRIORITIES.find((p) => p.id === d.win.priority)?.name || '')} priority` : ''}</div></div></div>`
          : '<div class="empty-sm">Close an issue and your biggest one shows up here.</div>'}</section>
      <section class="card"><div class="card-head"><h2>Streaks</h2></div>
        <div class="streaks">
          ${streak(d.streaks.onTime, 'week of on-time timesheets', 'weeks of on-time timesheets in a row', 'No on-time timesheet streak yet: submit by Monday to start one')}
          ${streak(d.streaks.closing, 'week closing issues', 'weeks in a row closing issues', 'Close an issue this week to start a streak')}
        </div></section>
      <section class="card"><div class="card-head"><h2>Closed this week</h2></div>
        ${d.closed.length ? `<div class="recap-list">${d.closed.map((i) => link(i, i.hours ? `<span class="muted">${fmtH(i.hours)} h</span>` : '')).join('')}</div>` : '<div class="empty-sm">Nothing closed this week.</div>'}</section>
      <section class="card"><div class="card-head"><h2>Hours by day</h2>${own && canLogTime() ? `<a class="link" href="#/timesheet${week === thisWeek ? '' : '/' + week}">Timesheet</a>` : ''}</div>
        ${barList(d.days.map((x) => ({ name: parseYmd(x.date).toLocaleDateString(undefined, { weekday: 'long' }), icon: '', n: x.hours })), d.hours, hoursUnit, fmtH)}
        ${d.topIssues.length ? `<h3 class="est-h3">Most time on</h3><div class="recap-list">${d.topIssues.map((i) => link(i, `<span class="muted">${fmtH(i.hours)} h</span>`)).join('')}</div>` : ''}</section>
    </div>
  </div>`;
}

// ---------- workload radar (TRK-40, admins only) ----------
const LONG_WEEK = 45;
/** Tiny weekly bars, one per week; weeks over the limit are drawn in the warning color. */
function weekBars(weeks, limit = LONG_WEEK) {
  const max = Math.max(limit + 10, ...weeks.map((w) => w.hours));
  return `<span class="wk-bars" role="img" aria-label="${esc(weeks.map((w) => `${weekLabel(w.weekStart)}: ${fmtH(w.hours)} h`).join(', '))}">${weeks.map((w) =>
    `<i class="${w.hours > limit ? 'long' : ''}" style="height:${w.hours ? Math.max(8, Math.round((w.hours * 100) / max)) : 0}%" data-tip="${esc(`${weekLabel(w.weekStart)}: ${fmtH(w.hours)} h`)}"></i>`).join('')}<b style="bottom:${Math.round((limit * 100) / max)}%"></b></span>`;
}
/** Overview: shown to admins only, and only when someone looks overworked. */
function watchCard(watch) {
  if (!watch?.length) return '';
  return `<section class="card watch-card"><div class="card-head"><h2>Worth a check-in</h2><span class="muted watch-sub">Only admins see this</span><span class="spacer"></span><a class="link" href="#/hours/workload">See workload</a></div>
    <div class="watch-list">${watch.map((p) => `<div class="watch-row">${avatar(p.memberId, 'sm')}<span class="watch-name"><b>${esc(member(p.memberId)?.name || 'Someone')}</b><span>${p.flags.map(esc).join(' · ')}</span></span>${weekBars(p.weeks)}</div>`).join('')}</div></section>`;
}
/** Hours page: everyone's last weeks, for admins. */
function workloadCard(w) {
  if (!w) return '';
  const L = w.limits;
  return `<section class="card workload-card" id="workload"><div class="card-head"><h2>Workload</h2><span class="muted watch-sub">Only admins see this</span></div>
    <p class="est-sum">Flags anyone over ${L.weekHours} h a week for ${L.weeksInARow} weeks in a row, or with no leave for ${L.daysWithoutLeave} days.</p>
    <table class="hours-table workload-table"><thead><tr><th>Person</th><th>Last ${w.weeks.length} weeks</th><th>Average week</th><th>Long weeks in a row</th><th>Last leave</th><th></th></tr></thead>
    <tbody>${w.people.map((p) => `<tr class="${p.flags.length ? 'flagged' : ''}"><td class="hn">${avatar(p.memberId, 'xs')}<span>${esc(member(p.memberId)?.name || 'Someone')}</span></td>
      <td>${weekBars(p.weeks, L.weekHours)}</td><td>${p.average ? fmtH(p.average) + ' h' : '<span class="muted">none</span>'}</td><td>${p.streak || '<span class="muted">0</span>'}</td>
      <td>${p.lastLeave ? fmtDue(p.lastLeave) : '<span class="muted">never</span>'}</td>
      <td class="watch-flags">${p.flags.map((f) => `<span class="flag">${esc(f)}</span>`).join('')}</td></tr>`).join('')}</tbody></table></section>`;
}
function overviewPage() {
  const o = viewData('overview', 'overview', async () => {
    const r = await api.call('GET', '/api/overview');
    remember(r.mine); remember(r.unblocked);
    return r;
  });
  const h = new Date().getHours();
  const greet = h < 12 ? 'Good morning' : h < 18 ? 'Good afternoon' : 'Good evening';
  const first = (member(me())?.name || '').split(' ')[0];
  const stat = (icon, label, value, sub, href, warn) =>
    `<a class="stat" href="${href}"><div class="stat-label"><span class="stat-icon">${icon}</span>${label}</div>
      <div class="stat-value ${warn && value ? 'warn' : ''}">${value}</div><div class="stat-sub">${sub}</div></a>`;
  const head = `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title hero">${greet}${first ? ', ' + esc(first) : ''}</h1><p class="page-sub">Here's what's happening in ${esc(S.db.meta.workspace)}.</p></div>
    <span class="spacer"></span><button class="btn primary" data-act="new-issue">${I.plus}<span class="btn-t">New issue</span></button>
  </div></header>`;
  if (!o) return head + (V.error ? loadErrorHtml('the overview') : loadingHtml());
  const { doneWeek, overdue, inProgress: inProg } = o;
  const mine = o.mine.map((i) => byId('issues', i.id) || i), recent = o.recent;
  const byStatus = STATUSES.map((s) => ({ name: s.name, icon: statusIcon(s.id), n: o.byStatus[s.id] || 0 }));
  const byPrio = PRIORITIES.map((p) => ({ name: p.name, icon: prioIcon(p.id), n: o.byPriority[p.id] || 0 }));
  const recentItem = (c) => {
    const key = `${S.db.meta.teamKey}-${c.issue.number}`;
    const link = `<a href="#/issue/${key}"><b>${key}</b> ${esc(c.issue.title)}</a>`;
    const what = c.kind === 'activity' ? `${activityText(c)} on ${link}` : `commented on ${link}`;
    return `<div class="feed-item">${avatar(c.authorId, 'xs')}<span><b>${esc(member(c.authorId)?.name || 'Someone')}</b> ${what}</span><span class="when">${relTime(c.createdAt)}</span></div>`;
  };
  return head + `
  <div class="overview">
    <div class="stats">
      ${stat(I.issues, 'Open issues', o.open, `of ${o.total} total`, '#/issues')}
      ${stat(statusIcon('in_progress'), 'In progress', inProg, 'being worked on now', '#/issues')}
      ${stat(statusIcon('done'), 'Completed', doneWeek, 'in the last 7 days', '#/issues')}
      ${stat(I.cal, 'Overdue', overdue, overdue ? 'past their due date' : 'nothing overdue', '#/issues', true)}
    </div>
    ${recapBanner()}
    ${unblockedCard(o.unblocked)}
    ${watchCard(o.watch)}
    <div class="ov-grid">
      <section class="card"><div class="card-head"><h2>Assigned to you</h2><a class="link" href="#/my-issues">View all</a></div>
        ${mine.length ? `<div class="mini-list">${mine.map((i) => issueRow(i, true)).join('')}</div>` : `<div class="empty-sm">Nothing assigned to you. Nice.</div>`}</section>
      <section class="card"><div class="card-head"><h2>Projects</h2><a class="link" href="#/projects">View all</a></div>
        <div class="mini-proj">${S.db.projects.filter((p) => p.status !== 'completed').map((p) => { const st = projStats(p.id); return `<a href="#/projects/${p.id}"><span class="pname">${dot(p.color)}${esc(p.name)}</span>${['at_risk', 'behind'].includes(fcOf(p.id)?.status) ? fcChip(p.id, false) : '<span></span>'}<span class="progress"><span class="bar"><i style="width:${st.pct}%;background:${esc(p.color)}"></i></span>${st.pct}%</span></a>`; }).join('') || `<div class="empty-sm">No active projects.</div>`}</div></section>
      <section class="card span2"><div class="card-head"><h2>Breakdown</h2></div>
        <div class="breakdown">
          <div><h3 class="bl-title">All issues by status</h3>${barList(byStatus, o.total)}</div>
          <div><h3 class="bl-title">Open issues by priority</h3>${barList(byPrio, o.open)}</div>
        </div></section>
      <section class="card span2"><div class="card-head"><h2>Recent activity</h2></div>
        <div class="feed">${recent.map(recentItem).join('') || `<div class="empty-sm">No activity yet.</div>`}</div></section>
    </div>
  </div>`;
}

/** Single-series horizontal bar list: label + bar + value per row, with a hover tooltip on the whole row. */
function barList(rows, total, unit = (n) => `${n} issue${n === 1 ? '' : 's'}`, show = (n) => n) {
  const max = Math.max(1, ...rows.map((r) => r.n));
  return `<div class="barlist" role="table">${rows.map((r) => {
    const pct = total ? Math.round((r.n * 100) / total) : 0;
    const tip = `${r.name}: ${unit(r.n)} (${pct}%)`;
    return `<div class="bl-row" role="row" data-tip="${esc(tip)}" aria-label="${esc(tip)}">
      <span class="bl-label" role="cell">${r.icon}<span>${esc(r.name)}</span></span>
      <span class="bl-track" role="cell"><i style="width:${r.n ? Math.max(2, (r.n * 100) / max) : 0}%"></i></span>
      <span class="bl-val" role="cell">${show(r.n)}</span></div>`;
  }).join('')}</div>`;
}

// ---------- timesheet (TRK-37) ----------
// One person's week, Monday to Sunday: hours per issue per day, plus leave days.
// Each cell saves on its own when you leave it (or press Enter). Submitting sends the week to an
// admin; an approved week is locked until an admin reopens it.
const ymd = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const parseYmd = (s) => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); };
const addDays = (s, n) => { const d = parseYmd(s); d.setDate(d.getDate() + n); return ymd(d); };
const mondayOf = (s) => { const d = s ? parseYmd(s) : new Date(); d.setDate(d.getDate() - ((d.getDay() + 6) % 7)); return ymd(d); };
const fmtH = (n) => String(Math.round((n || 0) * 100) / 100);
const hoursUnit = (n) => `${fmtH(n)} hour${n === 1 ? '' : 's'}`;
function weekLabel(monday) {
  const a = parseYmd(monday), b = parseYmd(addDays(monday, 6));
  const same = a.getMonth() === b.getMonth();
  return `${a.toLocaleDateString(undefined, same ? { day: 'numeric' } : { day: 'numeric', month: 'short' })} – ${b.toLocaleDateString(undefined, { day: 'numeric', month: 'short', year: 'numeric' })}`;
}
/** "7.5", "7,5" and "7:30" all mean seven and a half hours. Returns null when it isn't a number. */
function parseHours(text) {
  const s = String(text).trim().replace(',', '.');
  if (!s) return 0;
  const hm = s.match(/^(\d{1,2}):([0-5]\d)$/);
  const n = hm ? +hm[1] + +hm[2] / 60 : Number(s);
  return Number.isFinite(n) ? Math.round(n * 100) / 100 : null;
}
const canLogTime = () => canComment();   // everyone keeps their own timesheet, viewers too (TRK-47)
const fmtDay = (s) => parseYmd(s).toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' });
function timesheetPage(weekArg) {
  const week = mondayOf(weekArg && /^\d{4}-\d{2}-\d{2}$/.test(weekArg) ? weekArg : null);
  const memberId = isAdmin() && S.tsMember ? S.tsMember : me();
  const own = memberId === me();
  const d = viewData('timesheet', `ts:${memberId}:${week}`, async () => {
    const [sheet, pending] = await Promise.all([
      api.call('GET', `/api/timesheet?week=${week}&member=${encodeURIComponent(memberId)}`),
      isAdmin() ? api.call('GET', '/api/timesheet/pending') : Promise.resolve({ weeks: [] }),
    ]);
    remember(sheet.issues);
    return { ...sheet, pending: pending.weeks || [] };
  });
  const thisWeek = mondayOf(null);
  const who = member(memberId);
  const pickWho = isAdmin()
    ? `<select class="ts-who" id="ts-member" title="Whose timesheet">${people().map((m) => `<option value="${m.id}" ${m.id === memberId ? 'selected' : ''}>${esc(m.name)}${m.id === me() ? ' (you)' : ''}</option>`).join('')}</select>` : '';
  const head = `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title">Timesheet</h1><p class="page-sub">${own ? 'Your' : esc(who?.name || 'Someone') + "'s"} week: ${weekLabel(week)}${d ? ` · <b>${fmtH(d.total)} h</b> logged` : ''}</p></div>
    <span class="spacer"></span>${pickWho}
    <div class="seg ts-weeknav"><button data-act="ts-week" data-week="${addDays(week, -7)}" title="Previous week">${I.chevL}</button><button data-act="ts-week" data-week="${thisWeek}" class="${week === thisWeek ? 'on' : ''}">This week</button><button data-act="ts-week" data-week="${addDays(week, 7)}" title="Next week">${I.chevR}</button></div>
  </div><div class="filters" style="padding:8px 0 0;border:0"></div></header>`;
  if (!d) return head + (V.error ? loadErrorHtml('the timesheet') : loadingHtml());
  if (d.weekStart !== week || d.memberId !== memberId) return head + loadingHtml();

  const w = d.week;
  const locked = !!w || !own || !canLogTime();
  const hours = {};   // issueId -> date -> hours
  for (const e of d.entries) (hours[e.issueId] ||= {})[e.date] = e.hours;
  // Suggested hours (TRK-38): shown faintly in empty cells until accepted
  const sug = own && !locked && S.tsSuggest?.key === `${memberId}:${week}` ? S.tsSuggest : null;
  const sugAt = {};
  for (const s of sug?.items || []) if (!hours[s.issueId]?.[s.date]) (sugAt[s.issueId] ||= {})[s.date] = s;
  const sugLeft = Object.values(sugAt).flatMap((x) => Object.values(x));
  const ids = [...new Set([...d.issues.map((i) => i.id), ...(own && S.tsExtra?.[week] || []), ...sugLeft.map((s) => s.issueId)])];
  const rows = ids.map((id) => byId('issues', id)).filter(Boolean);
  const dayTotal = (date) => d.entries.filter((e) => e.date === date).reduce((s, e) => s + e.hours, 0);
  const rowTotal = (id) => Object.values(hours[id] || {}).reduce((s, h) => s + h, 0);
  const today = ymd(new Date());

  const banner = [];
  if (week !== thisWeek) banner.push(`<div class="ts-note">You're looking at ${week < thisWeek ? 'a past' : 'a future'} week. <a href="#/timesheet" data-act="ts-week" data-week="${thisWeek}">Back to this week</a></div>`);
  if (w?.status === 'approved') banner.push(`<div class="ts-note ok">${I.check} Approved by ${esc(member(w.approvedBy)?.name || 'an admin')} ${relTime(w.approvedAt)}. The hours are locked${isAdmin() ? '' : '; ask an admin if something needs changing'}.</div>`);
  else if (w?.status === 'submitted') banner.push(`<div class="ts-note warn">Submitted ${relTime(w.submittedAt)}, waiting for an admin to approve it.${own ? ' Withdraw it if you need to change something.' : ''}</div>`);
  if (sugLeft.length) {
    const sh = sugLeft.reduce((s, x) => s + x.hours, 0), days = new Set(sugLeft.map((x) => x.date)).size;
    banner.push(`<div class="ts-note suggest">${I.spark}<span>Suggested <b>${fmtH(sh)} h</b> over ${days} day${days === 1 ? '' : 's'} from what you did in Ticker, shown faintly below. Hover a cell to see why. Type over any you want to change, then accept the rest.</span>
      <span class="spacer"></span><button class="btn ghost sm" data-act="ts-dismiss">Dismiss</button><button class="btn primary sm" data-act="ts-accept">Accept ${sugLeft.length === 1 ? 'it' : `all ${sugLeft.length}`}</button></div>`);
  }

  const pendingCard = isAdmin() && d.pending.length ? `<section class="card attention ts-pending"><h2>Waiting for approval <span class="tag warn">${d.pending.length}</span></h2>
    <div>${d.pending.map((p) => `<div class="list-row">${avatar(p.memberId, 'sm')}<span style="flex:1"><b>${esc(member(p.memberId)?.name || 'Someone')}</b> <span class="muted">${weekLabel(p.weekStart)} · ${fmtH(p.hours)} h · sent ${relTime(p.submittedAt)}</span></span>
      <button class="btn ghost sm" data-act="ts-open" data-member="${p.memberId}" data-week="${p.weekStart}">Open</button>
      <button class="btn primary sm" data-act="ts-approve" data-member="${p.memberId}" data-week="${p.weekStart}">Approve</button></div>`).join('')}</div></section>` : '';

  let actions = '';
  if (own && canLogTime()) {
    if (!w) actions = `<button class="btn primary" data-act="ts-submit" data-week="${week}">Submit week</button>`;
    else if (w.status === 'submitted') actions = `<button class="btn" data-act="ts-withdraw" data-week="${week}">Withdraw</button>`;
  }
  if (isAdmin() && w) {
    actions += w.status === 'submitted' ? `<button class="btn primary" data-act="ts-approve" data-member="${memberId}" data-week="${week}">Approve</button>` : '';
    actions += `<button class="btn ghost" data-act="ts-reopen" data-member="${memberId}" data-week="${week}">Reopen</button>`;
  }
  const status = w ? `<span class="tag ${w.status === 'approved' ? 'ok' : 'warn'}">${w.status === 'approved' ? 'Approved' : 'Submitted'}</span>` : '<span class="tag">Not submitted</span>';
  const leaveDays = d.days.filter((x) => x.leave).length;

  const th = d.days.map((x, k) => {
    const dt = parseYmd(x.date), we = k >= 5;
    return `<th class="${we ? 'we' : ''} ${x.leave ? 'leave' : ''} ${x.date === today ? 'today' : ''}"><div class="ts-dow">${dt.toLocaleDateString(undefined, { weekday: 'short' })}</div><div class="ts-dom">${dt.getDate()}</div>
      ${we ? '' : `<label class="ts-leave" title="Mark ${dt.toLocaleDateString(undefined, { weekday: 'long' })} as leave"><input type="checkbox" data-ts-leave="${x.date}" ${x.leave ? 'checked' : ''} ${locked ? 'disabled' : ''}>Leave</label>`}</th>`;
  }).join('');
  const noteCount = (id) => (d.notes || []).filter((n) => n.issueId === id).length;
  const noteBtn = (i) => {
    const n = noteCount(i.id);
    if (!n && !own) return '';
    return `<button class="ib sm ts-note-btn ${n ? 'has' : ''}" data-act="ts-notes" data-issue="${i.id}" title="${n ? `${n} note${n === 1 ? '' : 's'} this week` : 'Add a note'}: posted as a comment on ${esc(issueKey(i))}" aria-label="Notes on ${esc(issueKey(i))}">${I.note}${n ? `<span>${n}</span>` : ''}</button>`;
  };
  const body = rows.map((i, r) => `<tr>
      <td class="ts-issue"><div class="ts-issue-top"><a href="#/issue/${issueKey(i)}"><span class="ts-key">${issueKey(i)}</span>${statusIcon(i.status)}<span class="ts-title">${esc(i.title)}</span></a>${noteBtn(i)}</div>
        <div class="ts-sub">${projChip(i) || '<span class="muted">No project</span>'}${estChip(i)}${i.assigneeId && i.assigneeId !== memberId ? ` <span class="muted">· ${esc(member(i.assigneeId)?.name || '')}</span>` : ''}</div></td>
      ${d.days.map((x, k) => {
        const h = hours[i.id]?.[x.date], s = sugAt[i.id]?.[x.date];
        const hint = s ? ` placeholder="${fmtH(s.hours)}" title="Suggested from: ${esc(s.reason)}"` : '';
        return `<td class="${k >= 5 ? 'we' : ''} ${x.leave ? 'leave' : ''}"><input class="ts-cell ${s ? 'suggested' : ''}" inputmode="decimal" autocomplete="off" aria-label="${esc(issueKey(i))} ${x.date}${s ? `, suggested ${fmtH(s.hours)} hours` : ''}" data-issue="${i.id}" data-date="${x.date}" data-r="${r}" data-c="${k}" value="${h ? fmtH(h) : ''}"${hint} ${locked ? 'disabled' : ''}></td>`; }).join('')}
      <td class="ts-total" data-row-total="${i.id}">${fmtH(rowTotal(i.id)) === '0' ? '' : fmtH(rowTotal(i.id))}</td></tr>`).join('');
  const foot = `<tr><td class="ts-issue muted">Day total</td>${d.days.map((x, k) => `<td class="${k >= 5 ? 'we' : ''} ${x.leave ? 'leave' : ''}" data-day-total="${x.date}">${dayTotal(x.date) ? fmtH(dayTotal(x.date)) : ''}</td>`).join('')}<td class="ts-total" id="ts-week-total">${fmtH(d.total)}</td></tr>`;

  return head + `
  <div class="timesheet">
    ${pendingCard}
    ${banner.join('')}
    <div class="ts-bar">
      <div class="ts-fig"><span class="muted">Logged</span><b id="ts-fig-total">${fmtH(d.total)} h</b></div>
      <div class="ts-fig"><span class="muted">Leave</span><b>${leaveDays} day${leaveDays === 1 ? '' : 's'}</b></div>
      <div class="ts-fig"><span class="muted">Status</span>${status}</div>
      <span class="spacer"></span>
      ${own && !locked ? `<button class="btn ghost" data-act="ts-suggest" title="Suggest hours for empty days from what you did in Ticker">${I.spark} Suggest hours</button><button class="btn ghost" data-act="ts-add">${I.plus} Add an issue</button>` : ''}${actions}
    </div>
    ${rows.length ? `<div class="ts-wrap"><table class="ts-grid">
      <thead><tr><th class="ts-issue">Issue</th>${th}<th class="ts-total">Total</th></tr></thead>
      <tbody>${body}</tbody><tfoot>${foot}</tfoot></table></div>
      ${locked ? '' : '<p class="hint ts-hint">Type hours like 7.5 or 7:30. Enter saves and moves down; arrow keys move between cells. Clear a cell to remove its hours.</p>'}`
      : `<div class="empty"><h3>Nothing to log yet</h3><p>Issues assigned to ${own ? 'you' : 'them'} show up here.${own && !locked ? ' You can also add any issue.' : ''}</p>${own && !locked ? `<button class="btn primary" data-act="ts-add">${I.plus} Add an issue</button>` : ''}</div>`}
  </div>`;
}
/** Save one cell; the server answers with the whole week, so totals always match the database. */
async function saveTsCell(input) {
  const v = parseHours(input.value);
  const prev = input.dataset.saved ?? input.defaultValue;
  if (v === null || v < 0 || v > 24) { toast('Hours must be a number from 0 to 24, like 7.5 or 7:30.', true); input.value = prev; return; }
  const shown = v ? fmtH(v) : '';
  if (shown === prev) { input.value = shown; return; }
  input.value = shown; input.classList.add('saving');
  try {
    const sheet = await api.call('POST', '/api/timesheet/hours', { issueId: input.dataset.issue, date: input.dataset.date, hours: v });
    input.dataset.saved = shown;
    if (V.kind === 'timesheet' && V.data) {
      V.data = { ...V.data, ...sheet, pending: V.data.pending };
      if (input.classList.contains('suggested')) {
        // The suggestion banner counts what's left, so redraw, keeping the cursor where it was
        const at = document.activeElement?.classList.contains('ts-cell') ? document.activeElement.dataset : null;
        render();
        if (at) $(`.ts-cell[data-issue="${at.issue}"][data-date="${at.date}"]`)?.focus();
      } else updateTsTotals();
    }
  } catch (e) {
    input.value = prev; toast('Error: ' + e.message, true);
  } finally { input.classList.remove('saving'); }
}
/** Notes on one timesheet row (TRK-47): this week's notes, and a box to add one for a day.
 *  Each note is saved as a comment on the issue, so it shows up there too. */
function openTsNotes(issueId) {
  const d = V.data, i = byId('issues', issueId); if (!d || !i) return;
  const own = d.memberId === me();
  const list = (d.notes || []).filter((n) => n.issueId === issueId);
  const today = ymd(new Date());
  const withHours = d.entries.filter((e) => e.issueId === issueId).map((e) => e.date).sort();
  const pick = d.days.some((x) => x.date === today) ? today : (withHours.at(-1) || d.weekStart);
  const hoursOn = (date) => d.entries.find((e) => e.issueId === issueId && e.date === date)?.hours;
  openModal(`
    <div class="modal-head"><span class="crumb-chip">${esc(issueKey(i))}</span><span class="tsn-title">${esc(i.title)}</span><span class="spacer"></span><button class="ib" data-act="close-modal" title="Close (Esc)">${I.x}</button></div>
    <div class="tsn-list">${list.length ? list.map((n) => `<div class="tsn-item"><div class="tsn-meta"><b>${esc(fmtDay(n.date))}</b>${hoursOn(n.date) ? ` · ${fmtH(hoursOn(n.date))} h` : ''}<span class="muted"> · ${relTime(n.createdAt)}</span></div><div class="tsn-body">${esc(n.body).replace(/\n/g, '<br>')}</div></div>`).join('')
      : `<p class="muted tsn-empty">No notes on this issue ${own ? 'from you ' : ''}this week.</p>`}</div>
    ${own ? `<div class="tsn-form">
      <label class="tsn-day">Day <select id="tsn-day">${d.days.map((x) => `<option value="${x.date}" ${x.date === pick ? 'selected' : ''}>${esc(fmtDay(x.date))}${hoursOn(x.date) ? ` (${fmtH(hoursOn(x.date))} h)` : ''}</option>`).join('')}</select></label>
      <textarea id="tsn-body" placeholder="What did you work on? This is posted as a comment on ${esc(issueKey(i))}."></textarea>
    </div>
    <div class="modal-foot"><span class="hint">Ctrl+Enter to post</span><span class="spacer"></span>
      <button class="btn ghost" data-act="close-modal">Close</button><button class="btn primary" data-act="ts-note-save" data-issue="${i.id}">Post note</button></div>` : ''}`, 'modal-tsn');
  $('#tsn-body')?.focus();
}
async function saveTsNote(issueId) {
  const ta = $('#tsn-body'), body = ta?.value.trim(), date = $('#tsn-day')?.value;
  if (!body) { ta?.focus(); return; }
  const i = byId('issues', issueId);
  try {
    await api.create('comments', { issueId, body, workDate: date });
  } catch (e) { toast('Error: ' + e.message, true); return; }
  closeModal();
  toast(`Note posted on ${i ? issueKey(i) : 'the issue'}`);
  await refreshView(); render();
}
function updateTsTotals() {
  const d = V.data; if (!d) return;
  const sum = (f) => d.entries.filter(f).reduce((s, e) => s + e.hours, 0);
  $$('[data-row-total]').forEach((el) => { const n = sum((e) => e.issueId === el.dataset.rowTotal); el.textContent = n ? fmtH(n) : ''; });
  $$('[data-day-total]').forEach((el) => { const n = sum((e) => e.date === el.dataset.dayTotal); el.textContent = n ? fmtH(n) : ''; });
  const t = $('#ts-week-total'); if (t) t.textContent = fmtH(d.total);
  const f = $('#ts-fig-total'); if (f) f.textContent = fmtH(d.total) + ' h';
  const sub = $('.page-sub b'); if (sub) sub.textContent = fmtH(d.total) + ' h';
}
function moveTsCell(from, dr, dc) {
  const r = +from.dataset.r + dr, c = +from.dataset.c + dc;
  const next = $(`.ts-cell[data-r="${r}"][data-c="${c}"]`);
  if (next) { next.focus(); next.select(); }
}
async function tsAction(path, body, okMsg) {
  try {
    const sheet = await api.call('POST', '/api/timesheet/' + path, body);
    if (okMsg) toast(okMsg);
    V.sig = null; render();
    return sheet;
  } catch (e) { toast('Error: ' + e.message, true); return null; }
}

// ---------- hours report (TRK-37) ----------
// "P&L", hours only for now: where the time went for a date range, by project, person or issue.
const HOUR_RANGES = {
  'this-week': { label: 'This week', get: () => { const a = mondayOf(null); return [a, addDays(a, 6)]; } },
  'last-week': { label: 'Last week', get: () => { const a = addDays(mondayOf(null), -7); return [a, addDays(a, 6)]; } },
  'this-month': { label: 'This month', get: () => { const n = new Date(); return [ymd(new Date(n.getFullYear(), n.getMonth(), 1)), ymd(new Date(n.getFullYear(), n.getMonth() + 1, 0))]; } },
  'last-month': { label: 'Last month', get: () => { const n = new Date(); return [ymd(new Date(n.getFullYear(), n.getMonth() - 1, 1)), ymd(new Date(n.getFullYear(), n.getMonth(), 0))]; } },
  'this-year': { label: 'This year', get: () => { const y = new Date().getFullYear(); return [`${y}-01-01`, `${y}-12-31`]; } },
};
function hoursRange() {
  if (S.hours.range === 'custom' && S.hours.from && S.hours.to) return [S.hours.from, S.hours.to];
  return (HOUR_RANGES[S.hours.range] || HOUR_RANGES['this-month']).get();
}
function hoursPage() {
  const [from, to] = hoursRange();
  const by = S.hours.by;
  const estBy = S.hours.estBy;
  const d = viewData('hours', `hours:${from}:${to}:${by}:${estBy}`, async () => {
    const [h, est, workload] = await Promise.all([api.call('GET', `/api/hours?from=${from}&to=${to}&by=${by}`), api.call('GET', `/api/estimates?by=${estBy}`),
      S.user?.role === 'admin' ? api.call('GET', '/api/workload') : null]);
    return { ...h, est, workload };
  });
  const head = `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title">Hours</h1><p class="page-sub">Where the time went, from everyone's timesheets.</p></div>
  </div>
  <div class="filters">
    <div class="seg">${Object.entries(HOUR_RANGES).map(([k, r]) => `<button data-act="hours-range" data-range="${k}" class="${S.hours.range === k ? 'on' : ''}">${r.label}</button>`).join('')}</div>
    <span class="hours-dates"><input type="date" id="hours-from" value="${from}" max="${to}" aria-label="From"> – <input type="date" id="hours-to" value="${to}" min="${from}" aria-label="To"></span>
    <span class="spacer"></span>
    <span class="muted" style="font-size:13px">Group by</span>
    <div class="seg">${[['project', 'Project'], ['member', 'Person'], ['issue', 'Issue']].map(([k, l]) => `<button data-act="hours-by" data-by="${k}" class="${by === k ? 'on' : ''}">${l}</button>`).join('')}</div>
  </div></header>`;
  if (!d) return head + (V.error ? loadErrorHtml('the hours') : loadingHtml());
  if (d.from !== from || d.to !== to || d.by !== by || d.est?.by !== estBy) return head + loadingHtml();
  if (parseRoute().arg === 'workload' && d.workload) setTimeout(() => { $('#workload')?.scrollIntoView({ block: 'start' }); history.replaceState(null, '', '#/hours'); }, 0);
  const name = (r) => by === 'project' ? (byId('projects', r.key)?.name || 'No project')
    : by === 'member' ? (member(r.key)?.name || 'Removed person')
    : `${S.db.meta.teamKey}-${r.number} ${r.title || ''}`;
  const icon = (r) => by === 'project' ? (byId('projects', r.key) ? dot(byId('projects', r.key).color) : I.projects)
    : by === 'member' ? avatar(r.key, 'xs') : I.issues;
  const link = (r) => by === 'project' ? (r.key ? `#/projects/${r.key}` : '') : by === 'issue' ? `#/issue/${S.db.meta.teamKey}-${r.number}` : '';
  const stat = (label, value, sub) => `<div class="stat"><div class="stat-label">${label}</div><div class="stat-value">${value}</div><div class="stat-sub">${sub}</div></div>`;
  const pct = d.total ? Math.round((d.approved * 100) / d.total) : 0;
  const peopleN = by === 'member' ? d.rows.length : Math.max(0, ...d.rows.map((r) => r.people));
  return head + `
  <div class="overview">
    <div class="stats">
      ${stat('Total hours', fmtH(d.total), `${fmtDue(from)} – ${fmtDue(to)}`)}
      ${stat('Approved', fmtH(d.approved), d.total ? `${pct}% of the hours` : 'nothing logged')}
      ${stat('Not approved yet', fmtH(d.total - d.approved), 'still open or waiting for an admin')}
      ${stat(by === 'member' ? 'People' : 'Most people on one ' + by, peopleN, by === 'member' ? 'logged time' : 'logged time on it')}
    </div>
    ${d.rows.length ? `<div class="ov-grid">
      <section class="card"><div class="card-head"><h2>Hours by ${by === 'member' ? 'person' : by}</h2></div>
        <table class="hours-table"><thead><tr><th>${by === 'member' ? 'Person' : by === 'project' ? 'Project' : 'Issue'}</th><th>Hours</th><th>Approved</th><th>Share</th><th>${by === 'member' ? 'Issues' : 'People'}</th></tr></thead>
        <tbody>${d.rows.map((r) => { const l = link(r); const n = `${icon(r)}<span>${esc(name(r))}</span>`; return `<tr>
          <td class="hn">${l ? `<a href="${l}">${n}</a>` : n}</td><td><b>${fmtH(r.hours)}</b></td><td>${fmtH(r.approved)}</td>
          <td>${d.total ? Math.round((r.hours * 100) / d.total) : 0}%</td><td>${by === 'member' ? r.issues : r.people}</td></tr>`; }).join('')}</tbody>
        <tfoot><tr><td>Total</td><td><b>${fmtH(d.total)}</b></td><td>${fmtH(d.approved)}</td><td>100%</td><td></td></tr></tfoot></table></section>
      <section class="card"><div class="card-head"><h2>Hours per week</h2></div>
        ${barList(d.weeks.map((x) => ({ name: weekLabel(x.weekStart), icon: '', n: x.hours })), d.total, hoursUnit, fmtH)}</section>
    </div>` : `<div class="empty"><h3>No hours in this period</h3><p>Hours show up here once people log them on their timesheet.</p>${canLogTime() ? '<a class="btn primary" href="#/timesheet">Open my timesheet</a>' : ''}</div>`}
    ${estimatesCard(d.est)}
    ${workloadCard(d.workload)}
  </div>`;
}

/** Done issues: what we guessed against what it took, all time (TRK-39). */
function estimatesCard(e) {
  const issueName = (i) => `${S.db.meta.teamKey}-${i.number}`;
  const keyName = (k) => e.by === 'project' ? (byId('projects', k)?.name || 'No project') : (byId('labels', k)?.name || 'No label');
  const keyIcon = (k) => { const x = byId(e.by === 'project' ? 'projects' : 'labels', k); return x ? dot(x.color) : (e.by === 'project' ? I.projects : I.labels || ''); };
  const ratio = (a, est) => est ? `<span class="est-ratio ${a > est ? 'over' : ''}">${Math.round((a * 100) / est)}%</span>` : '';
  const seg = `<div class="seg">${[['project', 'Project'], ['label', 'Label']].map(([k, l]) => `<button data-act="est-by" data-by="${k}" class="${e.by === k ? 'on' : ''}">${l}</button>`).join('')}</div>`;
  const head = `<div class="card-head"><h2>Estimates vs actual</h2><span class="spacer"></span>${seg}</div>`;
  if (!e.issues) return `<section class="card est-card">${head}<div class="empty-sm">No finished issues with an estimate yet. Add an estimate on an issue, log hours on it, and mark it Done to see how close the guess was.</div></section>`;
  return `<section class="card est-card">${head}
    <p class="est-sum">${e.issues} finished issue${e.issues === 1 ? '' : 's'}: estimated <b>${fmtH(e.estimate)} h</b>, took <b>${fmtH(e.actual)} h</b> ${ratio(e.actual, e.estimate)}</p>
    <div class="ov-grid">
      <table class="hours-table"><thead><tr><th>${e.by === 'project' ? 'Project' : 'Label'}</th><th>Issues</th><th>Estimated</th><th>Actual</th><th>Actual / estimate</th></tr></thead>
        <tbody>${e.rows.map((r) => `<tr><td class="hn">${keyIcon(r.key)}<span>${esc(keyName(r.key))}</span></td><td>${r.issues}</td><td>${fmtH(r.estimate)}</td><td><b>${fmtH(r.actual)}</b></td><td>${ratio(r.actual, r.estimate)}</td></tr>`).join('')}</tbody></table>
      <div><h3 class="est-h3">Biggest overruns</h3>${e.overruns.length ? `<ul class="est-over-list">${e.overruns.map((i) => `<li><a href="#/issue/${issueName(i)}"><span class="mono">${issueName(i)}</span> ${esc(i.title)}</a><span class="est-ratio over">${fmtH(i.actual)} of ${fmtH(i.estimate)} h</span></li>`).join('')}</ul>` : '<div class="empty-sm">Nothing went over its estimate.</div>'}</div>
    </div></section>`;
}

// ---------- projects ----------
function projectsPage() {
  const rows = S.db.projects.map((p) => {
    const st = projStats(p.id);
    return `<a class="prow" href="#/projects/${p.id}">
      <span class="pname">${dot(p.color)}${esc(p.name)}</span>
      <span>${pstatusChip(p.status)}</span>
      <span class="lead">${avatar(p.leadId, 'xs')}${esc(member(p.leadId)?.name || 'No lead')}</span>
      <span class="muted">${p.targetDate ? fmtDue(p.targetDate) : '—'}</span>
      <span class="fc-cell">${p.status === 'completed' ? '<span class="muted">—</span>' : fcChip(p.id)}</span>
      <span class="progress"><span class="bar"><i style="width:${st.pct}%;background:${esc(p.color)}"></i></span>${st.done}/${st.total}</span>
    </a>`;
  }).join('');
  return `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title">Projects</h1><p class="page-sub">Group issues into larger pieces of work with a target date.</p></div>
    <span class="spacer"></span><button class="btn primary" data-act="new-project">${I.plus}<span class="btn-t">New project</span></button>
  </div><div class="filters" style="padding:8px 0 0;border:0"></div></header>
  <div class="ptable">
    ${S.db.projects.length ? `<div class="prow head"><span>Name</span><span>Status</span><span>Lead</span><span>Target</span><span>Forecast</span><span>Progress</span></div>${rows}`
      : `<div class="empty"><h3>No projects yet</h3><p>Projects group related issues together.</p><button class="btn primary" data-act="new-project">${I.plus} New project</button></div>`}
  </div>`;
}
// ---------- finish forecast (TRK-44) ----------
const FC_LABEL = { on_track: 'On track', at_risk: 'At risk', behind: 'Behind', no_target: 'Likely', no_history: 'Not enough history', done: 'All done' };
const fcOf = (pid) => S.db.stats.projects[pid]?.forecast || null;
/** Plain-English explanation of a forecast, for tooltips and the project page. */
function fcWhy(f) {
  if (!f) return '';
  if (f.status === 'done') return 'Every issue in this project is done or canceled.';
  const left = `${f.remaining} open issue${f.remaining === 1 ? '' : 's'} left.`;
  if (!f.basis) return `${left} Not enough closed issues yet to see a pace: it needs 2 closed in the last 8 weeks${f.estimated ? ', or estimates on at least half the open issues plus hours logged' : ''}.`
    + (f.status === 'behind' ? ' The target date has already passed.' : '');
  const pace = f.basis === 'issues'
    ? `Based on ${f.closed8} issue${f.closed8 === 1 ? '' : 's'} closed in the last 8 weeks (${f.closed4} in the last 4).`
    : `Based on ${fmtH(f.hoursLeft)} h of estimated work left at the ${fmtH(f.hoursPerWeek)} h a week the team is logging.`;
  const target = !f.target ? 'No target date set.'
    : f.status === 'on_track' ? `Even the latest date beats the target of ${fmtDue(f.target)}.`
    : f.status === 'at_risk' ? `The likely date makes the target of ${fmtDue(f.target)}, but a slower pace would miss it.`
    : f.target < ymd(new Date()) ? `The target of ${fmtDue(f.target)} has passed with work still open.`
    : `At this pace it misses the target of ${fmtDue(f.target)}.`;
  return `${left} ${pace} Earliest ${fmtDue(f.earliest)}, latest ${fmtDue(f.latest)}. ${target}`;
}
/** Small status chip: "At risk · Jan 12". */
function fcChip(pid, withDate = true) {
  const f = fcOf(pid);
  if (!f) return '<span class="muted">—</span>';
  const date = withDate && f.likely ? ` · ${fmtDue(f.likely)}` : '';
  return `<span class="fc-chip fc-${f.status}" title="${esc(fcWhy(f))}"><i></i>${FC_LABEL[f.status]}${date}</span>`;
}
/** Project page: likely finish with its range. */
function fcStrip(pid) {
  const f = fcOf(pid);
  if (!f || f.status === 'done') return '';
  return `<span class="ps-item fc-strip" title="${esc(fcWhy(f))}">${fcChip(pid, false)}${f.likely
    ? `Likely done <b>${fmtDue(f.likely)}</b> <span class="muted">(${fmtDue(f.earliest)} – ${fmtDue(f.latest)})</span>`
    : '<span class="muted">No finish date yet</span>'}</span>`;
}
/** "12 of 40 h estimated" for a project's strip, from the workspace summary (TRK-39). */
function projHours(pid) {
  const { estimate = 0, logged = 0 } = S.db.stats.projects[pid] || {};
  if (!estimate && !logged) return '';
  const over = estimate && logged > estimate;
  return `<span class="ps-item ${over ? 'est-over' : ''}" title="Hours logged on this project's issues, against the total of their estimates">${I.clock}${estimate ? `${fmtH(logged)} of ${fmtH(estimate)} h estimated` : `${fmtH(logged)} h logged`}</span>`;
}
function projectPage(id) {
  const p = byId('projects', id);
  if (!p) return notFound('Project not found');
  const st = projStats(p.id);
  const extra = `<div class="proj-strip">${pstatusChip(p.status)}
    <span class="ps-item">${avatar(p.leadId, 'xs')}${esc(member(p.leadId)?.name || 'No lead')}</span>
    <span class="ps-item">${I.cal}${p.targetDate ? fmtDue(p.targetDate) : 'No target date'}</span>
    <span class="ps-item"><span class="bar"><i style="width:${st.pct}%;background:${esc(p.color)}"></i></span>${st.done}/${st.total} done · ${st.pct}%</span>
    ${projHours(p.id)}
    ${fcStrip(p.id)}
    <span class="spacer"></span><button class="btn ghost sm" data-act="edit-project" data-id="${p.id}">${I.edit} Edit project</button></div>`;
  return issuesPage({
    key: 'project:' + p.id, title: p.name, subtitle: esc(p.description || ''), base: (i) => i.projectId === p.id,
    defaults: { projectId: p.id }, headerExtra: extra, crumbs: `<a href="#/projects">Projects</a>${I.chevR}`, titleIcon: dot(p.color),
  });
}

// ---------- settings ----------
function settingsPage() {
  const m = S.db.meta;
  const openCount = (id) => S.db.stats.memberOpen[id] || 0;
  const useCount = (id) => S.db.stats.labelUse[id] || 0;
  const admin = isAdmin();
  const pending = S.db.members.filter((x) => x.pending);
  const signInState = (x) => (!x.active ? '<span class="tag bad">Deactivated</span>'
    : !x.username ? '<span class="tag">No sign-in</span>'
    : !x.hasPassword ? '<span class="tag warn">No password yet</span>'
    : x.mustChangePassword ? '<span class="tag warn">Temporary password</span>'
    : '<span class="tag ok">Can sign in</span>');
  const memberRow = (x) => admin
    ? `<div class="member-row ${x.active ? '' : 'inactive'}">
        <div class="mr-main">${avatar(x.id, 'sm')}
          <input class="inline" data-member="${x.id}" value="${esc(x.name)}" title="Name">
          <input class="inline mono" data-member-username="${x.id}" value="${esc(x.username || '')}" placeholder="add username" title="Username used to sign in" autocomplete="off">
          <select data-member-role="${x.id}" ${x.id === me() ? 'disabled title="You can\'t change your own role"' : 'title="Role"'}>${roleOptions(x.role)}</select></div>
        <div class="mr-sub">${signInState(x)}<span class="muted">${openCount(x.id)} open</span><span class="spacer"></span>
          ${x.id === me() ? '<span class="muted">This is you</span>' : `
            <button class="btn ghost sm" data-act="set-password" data-id="${x.id}" title="Set a temporary password">Set password</button>
            <button class="btn ghost sm" data-act="toggle-active" data-id="${x.id}">${x.active ? 'Deactivate' : 'Reactivate'}</button>
            <button class="ib sm" data-act="delete-member" data-id="${x.id}" title="Remove member">${I.trash}</button>`}</div></div>`
    : `<div class="list-row">${avatar(x.id, 'sm')}<span style="flex:1">${esc(x.name)}${x.id === me() ? ' <span class="muted">(you)</span>' : ''}</span><span class="muted">${roleName(x.role)} · ${openCount(x.id)} open</span></div>`;
  return `
  <header class="page-head"><div class="page-head-row">${navToggle()}
    <div><h1 class="page-title">Settings</h1><p class="page-sub">Manage your workspace, people and labels.</p></div></div>
    <div class="filters" style="padding:8px 0 0;border:0"></div></header>
  <div class="settings">
    <section class="card"><h2>Your account</h2>
      <p>Signed in as <b>${esc(S.user?.name || '')}</b> (<code>${esc(S.user?.username || '')}</code>) · ${roleName(S.user?.role)}${canEdit() ? '' : ' <span class="muted">(you can comment and log your own time; ask an admin if you need to make other changes)</span>'}</p>
      <form class="form-row" id="pw-form" autocomplete="off">
        <label>Current password${pwInput('name="currentPassword" autocomplete="current-password" required')}</label>
        <label>New password${pwInput('name="newPassword" autocomplete="new-password" minlength="8" required')}</label>
        <label>Repeat new password${pwInput('name="confirm" autocomplete="new-password" minlength="8" required')}</label>
        <button class="btn" type="submit">Change password</button>
      </form></section>
    <section class="card"><h2>Workspace</h2><p>${admin ? 'Changes save automatically.' : 'Only admins can change these.'}</p>
      <div class="form-row">
        <label>Workspace name<input data-meta="workspace" value="${esc(m.workspace)}" ${admin ? '' : 'disabled'}></label>
        <label>Issue ID prefix<input data-meta="teamKey" value="${esc(m.teamKey)}" maxlength="5" ${admin ? '' : 'disabled'}></label>
      </div>
      <label class="check-row"><input type="checkbox" data-meta-bool="allowSignup" ${m.allowSignup !== 'false' ? 'checked' : ''} ${admin ? '' : 'disabled'}>
        <span>Let people request an account from the sign-in screen<span class="muted"> — an admin approves each one</span></span></label></section>
    ${admin && pending.length ? `<section class="card attention"><h2>Waiting for approval <span class="tag warn">${pending.length}</span></h2>
      <p>These people asked for an account. Approve someone you know to let them sign in, as a <b>Member</b> (can make changes) or a <b>Viewer</b> (can only look). Turning a request down removes it.</p>
      <div>${pending.map((x) => `<div class="list-row">${avatar(x.id, 'sm')}<span style="flex:1"><b>${esc(x.name)}</b> <code>${esc(x.username)}</code> <span class="muted">asked ${relTime(x.createdAt)}</span></span>
        <select class="approve-role" data-approve-role="${x.id}" title="Role after approval"><option value="member" selected>Member</option><option value="viewer">Viewer</option></select>
        <button class="btn primary sm" data-act="approve-member" data-id="${x.id}">Approve</button>
        <button class="btn ghost sm danger" data-act="reject-member" data-id="${x.id}">Turn down</button></div>`).join('')}</div></section>` : ''}
    <section class="card"><h2>Members</h2>
      <p>${admin ? 'Give someone a username and use <b>Set password</b> to create a temporary password. They choose their own the first time they sign in. Members without a username can still be assigned issues.' : 'People in this workspace. Only admins can add or change members.'}</p>
      <div>${people().map(memberRow).join('')}</div>
      ${admin ? `<div class="add-row"><input type="text" id="new-member" placeholder="Full name"><input type="text" id="new-member-username" placeholder="username (optional)" autocomplete="off"><button class="btn" data-act="add-member">${I.plus} Add member</button></div>` : ''}</section>
    <section class="card"><h2>Labels</h2><p>Use labels to categorise issues.${admin ? '' : ' Only admins can add or delete labels.'}</p>
      <div>${S.db.labels.map((l) => `<div class="list-row">${dot(l.color)}<span style="flex:1">${esc(l.name)}</span><span class="muted">${useCount(l.id)} issues</span>${admin ? `<button class="ib sm" data-act="delete-label" data-id="${l.id}" title="Delete label">${I.trash}</button>` : ''}</div>`).join('')}</div>
      ${admin ? `<div class="add-row"><input type="color" id="new-label-color" value="#8e6fd8" title="Label color"><input type="text" id="new-label" placeholder="Label name"><button class="btn" data-act="add-label">${I.plus} Add label</button></div>` : ''}</section>
    <section class="card"><h2>Appearance</h2><p>Choose how Ticker looks on this device.</p>
      <div class="seg">${[['system', I.monitor, 'System'], ['light', I.sun, 'Light'], ['dark', I.moon, 'Dark']].map(([k, ic, n]) => `<button class="${S.theme === k ? 'on' : ''}" data-act="theme" data-theme="${k}">${ic}${n}</button>`).join('')}</div>
      <label class="check-row tape-setting"><input type="checkbox" data-act="tape-toggle" ${S.tape ? 'checked' : ''}><span><b>Ticker tape</b><br><span class="muted">A thin strip at the top with what just happened: issues created, moved or closed, and hours logged.</span></span></label></section>
    <section class="card"><h2>Data</h2>
      <p>${S.health?.ok
        ? `Stored in <b>${esc(S.health.engine)}</b> on <code>${esc(S.health.server)}</code>, database <code>${esc(S.health.database)}</code> (version ${esc(S.health.version)}).`
        : 'The database is not reachable right now.'}
        Download a JSON copy any time as an extra backup.</p>
      <a class="btn" href="/api/export" download="ticker-backup.json">Download backup</a></section>
  </div>`;
}

// ---------- actions ----------
const actions = {
  view: (t) => { S.view = t.dataset.view; store('tl-view', S.view); render(); },
  'new-issue': (t) => {
    if (t.dataset.status) return openNewIssue({ status: t.dataset.status });
    if (t.dataset.group !== undefined) return openNewIssue({ ...currentGroups()[+t.dataset.group]?.defaults });
    openNewIssue();
  },
  'group-by': (t) => openMenu(t, {
    items: Object.entries(GROUPINGS).map(([k, g]) => ({ value: k, label: g.label })),
    selected: [S.groupBy],
    onPick: (v) => { S.groupBy = v; store('tl-group', v); refreshIssues(); },
  }),
  'toggle-rail': () => { S.rail = !S.rail; store('tl-rail', S.rail ? '1' : '0'); render(); },
  filter: (t) => {
    const F = FILTERS.find((x) => x.key === t.dataset.key);
    openMenu(t, { multi: true, items: F.items(), selected: S.filters[F.key], onPick: (v) => { S.filters[F.key] = v; refreshIssues(); } });
  },
  'clear-filters': () => { S.filters = emptyFilters(); refreshIssues(); },
  'toggle-group': (t) => { S.collapsed[t.dataset.key] = !S.collapsed[t.dataset.key]; refreshIssues(false); },
  'close-modal': () => closeModal(),
  'create-issue': () => createIssue(),
  comment: async (t) => {
    const ta = $('#f-comment'); const body = ta.value.trim();
    if (!body) { ta.focus(); return; }
    await mutate(() => api.create('comments', { kind: 'comment', issueId: t.dataset.id, body, authorId: me() }));
  },
  'delete-comment': (t) => { if (confirm('Delete this comment?')) mutate(() => api.remove('comments', t.dataset.id), 'Comment deleted'); },
  'delete-issue': async (t) => {
    const i = byId('issues', t.dataset.id);
    if (!i || !confirm(`Delete ${issueKey(i)} "${i.title}"? This can't be undone.`)) return;
    const ok = await mutate(() => api.remove('issues', i.id), `Deleted ${issueKey(i)}`);
    if (ok) location.hash = '#/issues';
  },
  'copy-link': () => navigator.clipboard?.writeText(location.href).then(() => toast('Link copied')),
  palette: () => openPalette(),
  'toggle-nav': () => { S.navOpen = !S.navOpen; render(); },
  'close-nav': () => { S.navOpen = false; render(); },
  theme: (t) => setTheme(t.dataset.theme),
  'cycle-theme': () => cycleTheme(),
  'new-project': () => openProjectModal(),
  'edit-project': (t) => openProjectModal(byId('projects', t.dataset.id)),
  'save-project': (t) => saveProject(t),
  'delete-project': async (t) => {
    const p = byId('projects', t.dataset.id);
    if (!p || !confirm(`Delete project "${p.name}"? Its issues will be kept but unlinked.`)) return;
    closeModal();
    const ok = await mutate(() => api.remove('projects', p.id), 'Project deleted');
    if (ok) location.hash = '#/projects';
  },
  'add-member': () => {
    const el = $('#new-member'); const name = el.value.trim();
    if (!name) { el.focus(); return; }
    const username = $('#new-member-username')?.value.trim().toLowerCase() || null;
    mutate(() => api.create('members', { name, username, color: MEMBER_COLORS[S.db.members.length % MEMBER_COLORS.length] }), `Added ${name}`);
  },
  'set-password': (t) => openSetPassword(member(t.dataset.id)),
  'save-temp-password': async (t) => {
    const pw = $('#tp-input').value;
    if (pw.length < 8) { toast('Password must be at least 8 characters.', true); return; }
    const m = member(t.dataset.id);
    const ok = await mutate(() => api.call('POST', `/api/members/${t.dataset.id}/password`, { password: pw }), `Temporary password set for ${m?.name}`);
    if (ok) closeModal();
  },
  'gen-password': () => { const el = $('#tp-input'); el.value = randomPassword(); el.select(); },
  'toggle-active': (t) => {
    const m = member(t.dataset.id); if (!m) return;
    if (m.active && !confirm(`Deactivate ${m.name}? They are signed out at once and can't sign in until reactivated. Their issues stay as they are.`)) return;
    mutate(() => api.update('members', m.id, { active: !m.active }), m.active ? `${m.name} deactivated` : `${m.name} reactivated`);
  },
  'toggle-pw': (t) => togglePassword(t),
  'show-signup': () => authScreen('signup'),
  'show-login': () => authScreen('login'),
  'approve-member': (t) => {
    const m = member(t.dataset.id); if (!m) return;
    const role = $(`[data-approve-role="${m.id}"]`)?.value === 'viewer' ? 'viewer' : 'member';
    mutate(() => api.update('members', m.id, { pending: false, role }), `${m.name} can now sign in as a ${roleName(role)}`);
  },
  'reject-member': (t) => {
    const m = member(t.dataset.id);
    if (m && confirm(`Turn down ${m.name}'s request? Their account request is removed.`)) mutate(() => api.remove('members', m.id), 'Request turned down');
  },
  'load-more': (t) => loadMore(t.dataset.status || ''),
  // Timesheet and hours report (TRK-37)
  'ts-week': (t) => { location.hash = t.dataset.week === mondayOf(null) ? '#/timesheet' : '#/timesheet/' + t.dataset.week; },
  'ts-open': (t) => { S.tsMember = t.dataset.member; location.hash = '#/timesheet/' + t.dataset.week; V.sig = null; render(); },
  'ts-submit': (t) => {
    const total = V.data?.total || 0;
    if (!total && !confirm('No hours are logged this week. Submit it anyway?')) return;
    tsAction('submit', { week: t.dataset.week }, 'Week submitted for approval');
  },
  'ts-withdraw': (t) => tsAction('withdraw', { week: t.dataset.week }, 'Week withdrawn. You can change it again.'),
  'ts-approve': (t) => tsAction('approve', { memberId: t.dataset.member, week: t.dataset.week }, `Approved ${member(t.dataset.member)?.name || ''}'s week`),
  'ts-reopen': (t) => { if (confirm('Reopen this week? Its owner can change the hours again and will need to submit it again.')) tsAction('reopen', { memberId: t.dataset.member, week: t.dataset.week }, 'Week reopened'); },
  'ts-notes': (t) => openTsNotes(t.dataset.issue),
  'ts-note-save': (t) => saveTsNote(t.dataset.issue),
  'ts-add': async (t) => {
    const week = V.data?.weekStart; if (!week) return;
    let found;
    try { found = await api.issues({ open: true, sort: 'updated', limit: 200 }); } catch (e) { toast('Error: ' + e.message, true); return; }
    const shown = new Set($$('.ts-cell').map((x) => x.dataset.issue));
    const items = found.items.filter((i) => !shown.has(i.id)).map((i) => ({ value: i.id, label: `${issueKey(i)} ${i.title}`, icon: statusIcon(i.status) }));
    if (!items.length) { toast('Every open issue is already on your timesheet.'); return; }
    openMenu(t, { items, onPick: (id) => { (S.tsExtra[week] ||= []).push(id); render(); setTimeout(() => $(`.ts-cell[data-issue="${id}"]`)?.focus(), 0); } });
  },
  'ts-suggest': async (t) => {
    const d = V.data; if (!d) return;
    t.disabled = true;
    try {
      const r = await api.call('GET', `/api/timesheet/suggest?week=${d.weekStart}`);
      remember(r.issues);
      if (!r.items.length) { S.tsSuggest = null; toast('Nothing to suggest: no empty past weekdays with activity this week.'); render(); return; }
      S.tsSuggest = { key: `${d.memberId}:${d.weekStart}`, items: r.items };
      render();
    } catch (e) { toast('Error: ' + e.message, true); t.disabled = false; }
  },
  'ts-dismiss': () => { S.tsSuggest = null; render(); },
  'ts-accept': async (t) => {
    const d = V.data, s = S.tsSuggest; if (!d || !s) return;
    const filled = new Set(d.entries.map((e) => e.issueId + '|' + e.date));
    const items = s.items.filter((x) => !filled.has(x.issueId + '|' + x.date)).map(({ issueId, date, hours }) => ({ issueId, date, hours }));
    if (!items.length) { S.tsSuggest = null; render(); return; }
    t.disabled = true;
    try {
      const sheet = await api.call('POST', '/api/timesheet/fill', { week: d.weekStart, items });
      S.tsSuggest = null;
      V.data = { ...V.data, ...sheet, pending: V.data.pending };
      render();
      toast(`Saved ${sheet.saved} suggestion${sheet.saved === 1 ? '' : 's'}`);
    } catch (e) { toast('Error: ' + e.message, true); t.disabled = false; }
  },
  'hours-range': (t) => { S.hours.range = t.dataset.range; store('tl-hours-range', S.hours.range); render(); },
  'hours-by': (t) => { S.hours.by = t.dataset.by; store('tl-hours-by', S.hours.by); render(); },
  'dep-remove': (t) => mutate(() => api.call('DELETE', `/api/dependencies?blocker=${encodeURIComponent(t.dataset.blocker)}&blocked=${encodeURIComponent(t.dataset.blocked)}`), 'Link removed'),
  'focus-start': (t) => { const i = byId('issues', t.dataset.id); if (i) startFocus(i); },
  'focus-open': () => { if (S.focus) { S.focus.open = true; saveFocus(); drawFocus(); } },
  'focus-hide': (t) => { if (S.focus) { S.focus.open = false; saveFocus(); drawFocus(); } if (t.dataset.go) location.hash = t.dataset.go; else render(); },
  'focus-pause': () => { const f = S.focus; if (!f) return; if (f.since) { f.acc += Date.now() - f.since; f.since = null; } else f.since = Date.now(); saveFocus(); drawFocus(); },
  'focus-stop': () => { const f = S.focus; if (!f) return; if (f.since) { f.acc += Date.now() - f.since; f.since = null; } f.review = true; saveFocus(); drawFocus(); },
  'focus-back': () => { const f = S.focus; if (!f) return; f.review = false; f.since = Date.now(); saveFocus(); drawFocus(); },
  'focus-log': () => logFocus(),
  'focus-discard': () => { if (!S.focus) return; const k = `${S.db.meta.teamKey}-${S.focus.number}`; endFocus(); toast(`Stopped focusing on ${k}. Nothing logged.`); },
  'recap-week': (t) => { if (t.disabled) return; location.hash = t.dataset.week === mondayOf(null) ? '#/recap' : '#/recap/' + t.dataset.week; },
  'recap-dismiss': () => { store(recapSeenKey(mondayOf(null)), '1'); render(); },
  'tape-off': () => { setTape(false); toast('Ticker tape hidden. You can turn it back on in Settings.'); if (parseRoute().name === 'settings') render(); },
  'tape-toggle': (t) => { setTape(!S.tape); render(); },
  'est-by': (t) => { S.hours.estBy = t.dataset.by; store('tl-est-by', S.hours.estBy); render(); },
  retry: () => { V.sig = null; render(); },
  'sign-out': async () => {
    try { await api.call('POST', '/api/auth/logout'); } catch (e) {}
    location.hash = ''; location.reload();
  },
  'delete-member': (t) => { const m = member(t.dataset.id); if (m && confirm(`Remove ${m.name}? Their issues become unassigned.`)) mutate(() => api.remove('members', m.id), 'Member removed'); },
  'add-label': () => {
    const el = $('#new-label'); const name = el.value.trim();
    if (!name) { el.focus(); return; }
    mutate(() => api.create('labels', { name, color: $('#new-label-color').value }), `Added label ${name}`);
  },
  'delete-label': (t) => { const l = byId('labels', t.dataset.id); if (l && confirm(`Delete label "${l.name}"?`)) mutate(() => api.remove('labels', l.id), 'Label deleted'); },
};

// ---------- global events ----------
document.addEventListener('click', (e) => {
  const t = e.target.closest('[data-act],[data-menu],[data-open],[data-pal]');
  if (!t) return;
  if (t.dataset.pal !== undefined) return runPalette(+t.dataset.pal);
  if (!canEdit() && (t.dataset.menu || EDIT_ACTS.has(t.dataset.act))) { e.preventDefault(); e.stopPropagation(); return toast(VIEW_ONLY); }
  if (t.dataset.menu) { e.preventDefault(); e.stopPropagation(); return openPropMenu(t, t.dataset.menu, t.dataset.id); }
  if (t.dataset.act) { e.preventDefault(); return actions[t.dataset.act]?.(t, e); }
  if (t.dataset.open) { const i = byId('issues', t.dataset.open); if (i) location.hash = '#/issue/' + issueKey(i); }
});

document.addEventListener('keydown', (e) => {
  const tg = e.target;
  const typing = tg.closest?.('input,textarea,select,[contenteditable]');
  const mod = e.ctrlKey || e.metaKey;
  if (!S.db) return;   // signed out: no shortcuts on the sign-in screen

  if (S.focus?.open) {   // focus mode owns the keyboard: Esc steps back to Ticker, Enter logs the reviewed time
    if (e.key === 'Escape') { e.preventDefault(); actions['focus-hide']({ dataset: {} }); }
    else if (e.key === 'Enter' && tg.id === 'focus-hours') { e.preventDefault(); logFocus(); }
    return;
  }
  if (mod && e.key.toLowerCase() === 'k') { e.preventDefault(); S.modal?.classList.contains('modal-pal') ? closeModal() : openPalette(); return; }

  if (tg.id === 'pal-input') {
    const n = S.pal.items.length;
    if (e.key === 'ArrowDown' && n) { e.preventDefault(); S.pal.active = (S.pal.active + 1) % n; drawPalette(); return; }
    if (e.key === 'ArrowUp' && n) { e.preventDefault(); S.pal.active = (S.pal.active - 1 + n) % n; drawPalette(); return; }
    if (e.key === 'Enter') { e.preventDefault(); runPalette(S.pal.active); return; }
  }
  if (e.key === 'Escape') {
    if (tg.classList?.contains('ts-cell')) tg.value = tg.dataset.saved ?? tg.defaultValue;   // cancel the edit; blur then saves nothing
    if (S.menu) closeMenu(); else if (S.modal) closeModal(); else if (S.navOpen) { S.navOpen = false; render(); } else if (typing) tg.blur();
    return;
  }
  if (mod && e.key === 'Enter') {
    if (S.modal?.classList.contains('modal-issue')) { e.preventDefault(); createIssue(); }
    else if (S.modal?.classList.contains('modal-form')) { e.preventDefault(); $('[data-act="save-project"]')?.click(); }
    else if (tg.id === 'f-comment') { e.preventDefault(); $('[data-act="comment"]')?.click(); }
    else if (tg.id === 'tsn-body') { e.preventDefault(); $('[data-act="ts-note-save"]')?.click(); }
    return;
  }
  if (tg.id === 'f-title' && e.key === 'Enter') { e.preventDefault(); tg.blur(); return; }
  if (tg.id === 'd-title' && e.key === 'Enter') { e.preventDefault(); $('#d-desc').focus(); return; }
  if (tg.id === 'new-member' && e.key === 'Enter') { e.preventDefault(); actions['add-member'](); return; }
  if (tg.id === 'new-label' && e.key === 'Enter') { e.preventDefault(); actions['add-label'](); return; }
  if (tg.classList?.contains('ts-cell')) {
    // Leaving a cell saves it (focusout), so moving is all these keys need to do
    const atStart = tg.selectionStart === 0 && tg.selectionEnd === 0, atEnd = tg.selectionStart === tg.value.length;
    if (e.key === 'Enter') { e.preventDefault(); if (!$(`.ts-cell[data-r="${+tg.dataset.r + 1}"][data-c="${tg.dataset.c}"]`)) tg.blur(); else moveTsCell(tg, e.shiftKey ? -1 : 1, 0); return; }
    if (e.key === 'ArrowDown') { e.preventDefault(); moveTsCell(tg, 1, 0); return; }
    if (e.key === 'ArrowUp') { e.preventDefault(); moveTsCell(tg, -1, 0); return; }
    if (e.key === 'ArrowRight' && atEnd) { e.preventDefault(); moveTsCell(tg, 0, 1); return; }
    if (e.key === 'ArrowLeft' && atStart) { e.preventDefault(); moveTsCell(tg, 0, -1); return; }
  }

  if (typing || mod || e.altKey || S.modal) return;
  if (e.key === 'c') { e.preventDefault(); if (canEdit()) openNewIssue(); else toast(VIEW_ONLY); }
  else if (e.key === '/') { const s = $('#issue-search'); if (s) { e.preventDefault(); s.focus(); } }
});

document.addEventListener('input', (e) => {
  const t = e.target;
  if (t.id === 'issue-search') { S.filters.q = t.value; debounce('search', 250, () => refreshIssues(false)); }
  else if (t.id === 'f-title') autosize(t);
  else if (t.id === 'f-desc') { autosize(t); debounce('desc', 700, () => saveQuiet(t.dataset.id, { description: t.value })); }
  else if (t.id === 'pal-input') { S.pal.active = 0; drawPalette(); }
  else if (t.id === 'd-est' && S.draft) S.draft.estimateText = t.value;   // kept when the pills redraw
});

document.addEventListener('focusout', (e) => {
  const t = e.target;
  if (t.classList?.contains('ts-cell')) { saveTsCell(t); return; }
  if (t.id === 'f-title') {
    const i = byId('issues', t.dataset.id); const v = t.value.trim();
    if (!i) return;
    if (!v) { t.value = i.title; autosize(t); return; }
    if (v !== i.title) saveQuiet(i.id, { title: v }).then(() => { document.title = `${issueKey(i)} ${v} · Ticker`; });
  } else if (t.id === 'f-desc') {
    const i = byId('issues', t.dataset.id);
    if (i && t.value !== (i.description || '')) { clearTimeout(timers.desc); saveQuiet(i.id, { description: t.value }); }
  }
});

document.addEventListener('change', (e) => {
  const t = e.target;
  if (t.dataset.tsLeave) {
    api.call('POST', '/api/timesheet/leave', { date: t.dataset.tsLeave, leave: t.checked })
      .then((sheet) => { V.data = { ...V.data, ...sheet }; render(); })
      .catch((err) => { t.checked = !t.checked; toast('Error: ' + err.message, true); });
    return;
  }
  if (t.id === 'ts-member') { S.tsMember = t.value === me() ? null : t.value; render(); return; }
  if (t.classList.contains('dep-input')) { addDep(t); return; }
  if (t.id === 'recap-member') { S.recapMember = t.value === me() ? null : t.value; render(); return; }
  if (t.id === 'hours-from' || t.id === 'hours-to') {
    const [from, to] = hoursRange();
    S.hours = { ...S.hours, range: 'custom', from: t.id === 'hours-from' ? t.value || from : from, to: t.id === 'hours-to' ? t.value || to : to };
    if (S.hours.to < S.hours.from) S.hours.to = S.hours.from;
    render(); return;
  }
  if (t.classList.contains('prop-est')) {
    const v = parseHours(t.value), i = byId('issues', t.dataset.id);
    if (v === null || v < 0 || v > 9999) { toast('Estimate must be a number of hours, like 6 or 1.5.', true); t.value = i?.estimate ? fmtH(i.estimate) : ''; return; }
    if ((v || null) === (i?.estimate ?? null)) { t.value = v ? fmtH(v) : ''; return; }
    mutate(() => api.update('issues', t.dataset.id, { estimate: v || null }), v ? `Estimate set to ${fmtH(v)} h` : 'Estimate removed');
    return;
  }
  if (t.classList.contains('prop-date')) mutate(() => api.update('issues', t.dataset.id, { dueDate: t.value || null }));
  else if (t.id === 'd-due') S.draft.dueDate = t.value || null;
  else if (t.dataset.member) { const v = t.value.trim(); if (v) mutate(() => api.update('members', t.dataset.member, { name: v }), 'Saved'); }
  else if (t.dataset.memberUsername) { mutate(() => api.update('members', t.dataset.memberUsername, { username: t.value.trim().toLowerCase() || null }), 'Username saved').then((ok) => { if (!ok) render(); }); }
  else if (t.dataset.memberRole) { mutate(() => api.update('members', t.dataset.memberRole, { role: t.value }), 'Role saved').then((ok) => { if (!ok) render(); }); }
  else if (t.dataset.metaBool) mutate(() => api.meta({ [t.dataset.metaBool]: t.checked }), t.checked ? 'Sign-up switched on' : 'Sign-up switched off');
  else if (t.dataset.meta) {
    let v = t.value.trim();
    if (t.dataset.meta === 'teamKey') v = v.toUpperCase().replace(/[^A-Z0-9]/g, '');
    if (!v) { render(); return; }
    mutate(() => api.meta({ [t.dataset.meta]: v }), 'Saved');
  }
});

// Board drag & drop
document.addEventListener('dragstart', (e) => {
  const c = e.target.closest?.('.card-i'); if (!c) return;
  if (!canEdit()) { e.preventDefault(); return; }
  e.dataTransfer.setData('text/plain', c.dataset.open); e.dataTransfer.effectAllowed = 'move';
  c.classList.add('dragging');
});
document.addEventListener('dragend', () => { $$('.dragging').forEach((x) => x.classList.remove('dragging')); $$('.col.over').forEach((x) => x.classList.remove('over')); });
document.addEventListener('dragover', (e) => {
  const col = e.target.closest?.('.col'); if (!col) return;
  e.preventDefault();
  $$('.col.over').forEach((x) => x !== col && x.classList.remove('over'));
  col.classList.add('over');
});
document.addEventListener('drop', (e) => {
  const col = e.target.closest?.('.col'); if (!col) return;
  e.preventDefault();
  const i = byId('issues', e.dataTransfer.getData('text/plain'));
  if (i && i.status !== col.dataset.status) mutate(() => api.update('issues', i.id, { status: col.dataset.status }), `${issueKey(i)} → ${STATUS_MAP[col.dataset.status].name}`);
});

// ---------- sign-in (TRK-24) ----------
// A password box with an eye button that shows or hides what was typed.
function pwInput(attrs) {
  return `<span class="pw-wrap"><input type="password" ${attrs}>` +
    `<button type="button" class="pw-eye" data-act="toggle-pw" aria-label="Show password" aria-pressed="false" title="Show password">${I.eye}</button></span>`;
}
function togglePassword(btn) {
  const input = btn.parentElement.querySelector('input');
  const show = input.type === 'password';
  input.type = show ? 'text' : 'password';
  const label = show ? 'Hide password' : 'Show password';
  btn.innerHTML = show ? I.eyeOff : I.eye;
  btn.setAttribute('aria-pressed', String(show));
  btn.setAttribute('aria-label', label); btn.title = label;
  input.focus();
  const end = input.value.length; input.setSelectionRange(end, end);
}
const AUTH_COPY = {
  login:  { title: 'Sign in to Ticker', button: 'Sign in' },
  setup:  { title: 'Set up Ticker', button: 'Create admin account',
            intro: 'Create the first account. It becomes the Admin, who can add everyone else.' },
  change: { title: 'Choose a new password', button: 'Save new password',
            intro: 'You signed in with a temporary password. Choose your own to continue.' },
  signup: { title: 'Create an account', button: 'Request account',
            intro: 'An admin approves new accounts. You can sign in once yours is approved.' },
};
function authScreen(mode, notice = '') {
  S.db = null; closeModal(); closeMenu(); clearTimeout(tapeTimer); drawTape([]); S.focus = null; drawFocus();
  Object.assign(V, { sig: null, kind: null, data: null, error: null, loader: null }); V.seq++;   // nothing from the last session
  issueCache.clear();
  const c = AUTH_COPY[mode];
  const field = (name, label, type = 'text', extra = '') => type === 'password'
    ? `<label>${label}${pwInput(`name="${name}" ${extra} required`)}</label>`
    : `<label>${label}<input name="${name}" type="${type}" ${extra} required></label>`;
  const fields = {
    login: field('username', 'Username', 'text', 'autocomplete="username" autocapitalize="off" spellcheck="false" autofocus') +
           field('password', 'Password', 'password', 'autocomplete="current-password"'),
    setup: field('name', 'Your name', 'text', 'autocomplete="name" autofocus') +
           field('username', 'Username', 'text', 'autocomplete="username" autocapitalize="off" spellcheck="false" pattern="[a-zA-Z0-9._\\-]{2,40}" title="2-40 letters, digits, dot, dash or underscore"') +
           field('password', 'Password (at least 8 characters)', 'password', 'autocomplete="new-password" minlength="8"') +
           field('confirm', 'Repeat password', 'password', 'autocomplete="new-password" minlength="8"'),
    signup: field('name', 'Your name', 'text', 'autocomplete="name" maxlength="200" autofocus') +
            field('username', 'Username', 'text', 'autocomplete="username" autocapitalize="off" spellcheck="false" pattern="[a-zA-Z0-9._\\-]{2,40}" title="2-40 letters, digits, dot, dash or underscore"') +
            field('password', 'Password (at least 8 characters)', 'password', 'autocomplete="new-password" minlength="8"') +
            field('confirm', 'Repeat password', 'password', 'autocomplete="new-password" minlength="8"'),
    change: field('currentPassword', 'Temporary password', 'password', 'autocomplete="current-password" autofocus') +
            field('newPassword', 'New password (at least 8 characters)', 'password', 'autocomplete="new-password" minlength="8"') +
            field('confirm', 'Repeat new password', 'password', 'autocomplete="new-password" minlength="8"'),
  }[mode];
  $('#app').className = '';
  $('#app').innerHTML = `<div class="auth"><form class="auth-card" id="auth-form" data-mode="${mode}">
      <div class="auth-logo">${LOGO}<span>Ticker</span></div>
      <h1>${c.title}</h1>
      ${c.intro ? `<p class="muted">${c.intro}</p>` : ''}
      ${notice ? `<p class="auth-notice">${esc(notice)}</p>` : ''}
      ${fields}
      <p class="auth-error" id="auth-error" role="alert" hidden></p>
      <button class="btn primary" type="submit">${c.button}</button>
      ${mode === 'change' ? '<button class="btn ghost" type="button" data-act="sign-out">Sign out</button>' : ''}
      ${mode === 'login' && S.signupOpen ? '<p class="auth-alt">New here? <a href="#" data-act="show-signup">Create an account</a></p>' : ''}
      ${mode === 'signup' ? '<p class="auth-alt">Already have an account? <a href="#" data-act="show-login">Sign in</a></p>' : ''}
    </form></div>`;
  document.title = c.title + ' · Ticker';
  ($('#auth-form [autofocus]') || $('#auth-form input'))?.focus();
}
async function submitAuth(form) {
  const mode = form.dataset.mode, d = Object.fromEntries(new FormData(form));
  const err = $('#auth-error'), btn = form.querySelector('button[type=submit]');
  const fail = (m) => { err.textContent = m; err.hidden = false; btn.disabled = false; };
  if ('confirm' in d && d.confirm !== (d.password ?? d.newPassword)) return fail("The two passwords don't match.");
  btn.disabled = true; err.hidden = true;
  try {
    const path = { login: 'login', setup: 'setup', change: 'password', signup: 'signup' }[mode];
    const r = await api.call('POST', '/api/auth/' + path, d);
    if (mode === 'signup') {
      authScreen('login', `Thanks, ${d.name.trim().split(/\s+/)[0]}! An admin needs to approve your account. You can sign in as "${d.username.trim().toLowerCase()}" once they have.`);
      return;
    }
    S.user = r.user;
    await start();
  } catch (e) { fail(e.message); }
}
async function submitPasswordChange(form) {
  const d = Object.fromEntries(new FormData(form));
  if (d.newPassword !== d.confirm) { toast("The two new passwords don't match.", true); return; }
  try {
    const r = await api.call('POST', '/api/auth/password', d);
    S.user = r.user; form.reset();
    toast('Password changed. Other devices have been signed out.');
  } catch (e) { toast('Error: ' + e.message, true); }
}
document.addEventListener('submit', (e) => {
  if (e.target.id === 'auth-form') { e.preventDefault(); submitAuth(e.target); }
  else if (e.target.id === 'pw-form') { e.preventDefault(); submitPasswordChange(e.target); }
});

function randomPassword() {
  const abc = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  const b = crypto.getRandomValues(new Uint8Array(12));
  return Array.from(b, (x) => abc[x % abc.length]).join('');
}
function openSetPassword(m) {
  if (!m) return;
  if (!m.username) { toast(`Give ${m.name} a username first.`, true); return; }
  openModal(`
    <div class="modal-head"><b>Set a temporary password for ${esc(m.name)}</b><span class="spacer"></span><button class="ib" data-act="close-modal">${I.x}</button></div>
    <div class="modal-body">
      <p class="muted">Tell ${esc(m.name)} this password privately. They sign in as <code>${esc(m.username)}</code> and must choose their own password straight away. Any devices they're signed in on are signed out.</p>
      <div class="add-row"><input type="text" id="tp-input" class="mono" minlength="8" autocomplete="off" spellcheck="false" placeholder="At least 8 characters">
        <button class="btn" data-act="gen-password">Generate</button></div>
    </div>
    <div class="modal-foot"><span class="spacer"></span><button class="btn ghost" data-act="close-modal">Cancel</button>
      <button class="btn primary" data-act="save-temp-password" data-id="${m.id}">Set password</button></div>`, 'modal-small');
  $('#tp-input').focus();
}

// ---------- focus mode (TRK-43) ----------
// One issue, one timer, nothing else on screen. Stopping adds the time to your timesheet for that issue
// and the day you started. The timer lives in localStorage, so a reload or a closed tab doesn't lose it.
const focusKey = () => `tl-focus-${S.user?.id || ''}`;
let focusTick = null;
const focusMs = (f) => f.acc + (f.since ? Date.now() - f.since : 0);
function fmtClock(ms) {
  const s = Math.floor(ms / 1000), h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), x = s % 60;
  return `${h ? h + ':' : ''}${String(m).padStart(h ? 2 : 1, '0')}:${String(x).padStart(2, '0')}`;
}
const focusRound = (ms) => Math.round(ms / 900000) / 4;   // nearest quarter hour
function saveFocus() { store(focusKey(), S.focus ? JSON.stringify(S.focus) : undefined); }
function loadFocus() { try { S.focus = JSON.parse(load(focusKey(), 'null')); } catch (e) { S.focus = null; } }
function startFocus(issue) {
  if (S.focus && S.focus.issueId !== issue.id) { S.focus.open = true; drawFocus(); return toast(`Finish focusing on ${S.db.meta.teamKey}-${S.focus.number} first.`, true); }
  S.focus = S.focus || { issueId: issue.id, number: issue.number, title: issue.title, projectId: issue.projectId || null, date: ymd(new Date()), acc: 0, since: Date.now() };
  S.focus.open = true; S.focus.review = false;
  saveFocus(); drawFocus();
}
function endFocus() { S.focus = null; saveFocus(); drawFocus(); render(); }
function drawFocus() {
  const el = $('#focus'), f = S.user && S.db ? S.focus : null;
  clearInterval(focusTick);
  document.body.classList.toggle('focusing', !!f?.open);
  if (!f) { el.hidden = true; el.innerHTML = ''; return; }   // the next render() puts the page title back
  el.hidden = false;
  const key = `${S.db.meta.teamKey}-${f.number}`, ms = focusMs(f), proj = byId('projects', f.projectId);
  const day = parseYmd(f.date).toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' });
  if (!f.open) {
    el.className = 'focus-pill';
    el.innerHTML = `<button data-act="focus-open" title="Back to focus mode"><i class="${f.since ? 'run' : ''}"></i><span class="mono">${key}</span><b class="focus-time">${fmtClock(ms)}</b></button>`;
  } else {
    el.className = 'focus-screen';
    const hours = focusRound(ms);
    el.innerHTML = `<div class="focus-box" role="dialog" aria-label="Focus mode">
      <div class="focus-top"><span class="focus-label">${I.clock}Focus</span><span class="spacer"></span>
        <button class="btn ghost sm" data-act="focus-hide" title="Back to Ticker (the timer keeps going) · Esc">Back to Ticker</button></div>
      <div class="focus-issue"><span class="mono">${key}</span>${proj ? `<span class="proj-chip">${dot(proj.color)}${esc(proj.name)}</span>` : ''}</div>
      <h1 class="focus-title">${esc(f.title)}</h1>
      ${f.review ? `<div class="focus-review">
          <label>Log <input id="focus-hours" inputmode="decimal" autocomplete="off" value="${fmtH(hours)}" aria-label="Hours to log"> h on ${esc(day)}</label>
          <p class="muted">${fmtClock(ms)} of focus, rounded to the nearest 15 minutes. Change it if you need to.${ms > 10 * 3600000 ? ' <b class="warn-text">That is a long session: check the timer wasn\'t left running.</b>' : ''}</p>
          <div class="focus-actions"><button class="btn primary" data-act="focus-log">Log time</button><button class="btn" data-act="focus-back">Keep going</button><button class="btn ghost danger" data-act="focus-discard">Discard</button></div>
        </div>`
      : `<div class="focus-time big ${f.since ? '' : 'paused'}" aria-live="off">${fmtClock(ms)}</div>
        <p class="focus-sub">${f.since ? 'Focusing' : 'Paused'} · goes into your timesheet for ${esc(day)}</p>
        <div class="focus-actions">
          <button class="btn" data-act="focus-pause">${f.since ? 'Pause' : 'Resume'}</button>
          <button class="btn primary" data-act="focus-stop">Stop and log</button>
          <button class="btn ghost danger" data-act="focus-discard">Discard</button>
        </div>
        <a class="link focus-open-issue" href="#/issue/${key}" data-act="focus-hide" data-go="#/issue/${key}">Open the issue</a>`}
    </div>`;
    if (f.review) setTimeout(() => $('#focus-hours')?.select(), 0);
  }
  const tick = () => {
    const t = fmtClock(focusMs(f));
    el.querySelectorAll('.focus-time').forEach((x) => { x.textContent = t; });
    document.title = `${t} · ${key}`;
  };
  tick();
  if (f.since && !f.review) focusTick = setInterval(tick, 1000);
}
async function logFocus() {
  const f = S.focus, h = parseHours($('#focus-hours')?.value ?? '');
  if (h === null || h < 0 || h > 24) return toast('Hours must be a number like 1.5 or 1:30.', true);
  if (!h) { toast('Nothing logged.'); return endFocus(); }
  const key = `${S.db.meta.teamKey}-${f.number}`;
  const r = await mutate(() => api.call('POST', '/api/timesheet/add', { issueId: f.issueId, date: f.date, hours: h }),
    (x) => `Logged ${fmtH(x.added)} h on ${key} (${fmtH(x.hours)} h on it that day)`);
  if (r) endFocus();   // on an error (say the week is submitted) keep the timer so nothing is lost
}

// ---------- ticker tape (TRK-41) ----------
// A thin strip above everything with what just happened. Lives outside #app so redraws don't restart it.
const TAPE_EVERY = 30000;
let tapeTimer = null, tapeSig = '';
/** "Mo moved TRK-4 Fix login to In Progress": verb before the issue, anything after it. */
function tapeItem(t) {
  const key = `${S.db?.meta.teamKey || 'TRK'}-${t.number}`;
  const who = member(t.memberId)?.name || 'Someone';
  const [verb, after, icon] =
      t.kind === 'closed'   ? ['closed', '', statusIcon('done')]
    : t.kind === 'canceled' ? ['canceled', '', statusIcon('canceled')]
    : t.kind === 'created'  ? ['created', '', I.plus]
    : t.kind === 'hours'    ? [`logged ${fmtH(t.hours)} h on`, '', I.clock]
    : ['moved', `to ${STATUSES.find((s) => s.id === t.to)?.name || t.to}`, statusIcon(t.to)];
  const tip = `${who} ${verb} ${key} ${t.title}${after ? ' ' + after : ''} · ${relTime(t.at)}`;
  return `<a class="tape-item k-${t.kind}" href="#/issue/${key}" title="${esc(tip)}">${icon}<b>${esc(who.split(' ')[0])}</b> ${esc(verb)}
    <span class="tape-key">${key}</span><span class="tape-title">${esc(t.title)}</span>${after ? `<span>${esc(after)}</span>` : ''}<span class="tape-when">${relTime(t.at)}</span></a>`;
}
function drawTape(items) {
  const el = $('#tape');
  const on = S.tape && !!S.user && !!S.db;
  document.body.classList.toggle('has-tape', on);
  el.hidden = !on;
  if (!on) { el.innerHTML = ''; tapeSig = ''; return; }
  const sig = JSON.stringify(items.map((t) => [t.at, t.kind, t.number, t.hours]));
  if (sig === tapeSig && el.innerHTML) {   // same news: just refresh the "5m ago" bits, keep it scrolling
    el.querySelectorAll('.tape-when').forEach((w, n) => { const t = items[n % items.length]; if (t) w.textContent = relTime(t.at); });
    return;
  }
  tapeSig = sig;
  const row = items.map(tapeItem).join('<span class="tape-sep" aria-hidden="true">·</span>');
  el.innerHTML = `<span class="tape-label"><i></i>Live</span>
    <div class="tape-view" aria-live="off">${items.length
      ? `<div class="tape-track" style="--tape-secs:${Math.max(30, items.length * 7)}s"><div class="tape-run">${row}</div><div class="tape-run" aria-hidden="true">${row}</div></div>`
      : '<span class="tape-quiet">Nothing has happened in the last 30 days. Changes will show up here as they happen.</span>'}</div>
    <button class="tape-x" data-act="tape-off" title="Hide the ticker tape (turn it back on in Settings)" aria-label="Hide the ticker tape">${I.x || '×'}</button>`;
}
async function refreshTape() {
  clearTimeout(tapeTimer);
  if (!S.tape || !S.user) return drawTape([]);
  if (!document.hidden) {
    try { const r = await api.call('GET', '/api/tape'); S.tapeItems = r.items; drawTape(r.items); } catch (e) { /* keep the last news */ }
  }
  tapeTimer = setTimeout(refreshTape, TAPE_EVERY);
}
const tapeKey = () => `tl-tape-${S.user?.id || ''}`;   // per person, even on a shared computer
function setTape(on) {
  S.tape = on; store(tapeKey(), on ? undefined : '0');
  if (on) refreshTape(); else { clearTimeout(tapeTimer); drawTape([]); }
}
document.addEventListener('visibilitychange', () => { if (!document.hidden && S.tape && S.user && S.db) refreshTape(); });

// ---------- boot ----------
let watching = false;
async function start() {
  applyTheme();
  let who;
  try { who = await api.call('GET', '/api/auth/me'); }
  catch (e) {
    $('#app').innerHTML = `<div class="boot"><div><h2 style="font-family:var(--serif);font-weight:500">Can't load Ticker</h2>
      <p class="muted">${esc(e.message)}</p>
      <p class="muted">Make sure <code>start.cmd</code> is running and the SQL Server service is started.</p>
      <p class="muted">Retrying automatically every 5 seconds…</p></div></div>`;
    setTimeout(start, 5000);
    return;
  }
  S.signupOpen = !!who.signupOpen;
  if (!who.signedIn) return authScreen(who.setupNeeded ? 'setup' : 'login');
  S.user = who.user;
  if (S.user.mustChangePassword) return authScreen('change');
  try { S.db = await api.state(); }
  catch (e) { if (e.status !== 401) { toast('Error: ' + e.message, true); setTimeout(start, 5000); } return; }
  if (!location.hash || location.hash === '#') history.replaceState(null, '', '#/overview');
  render();
  S.tape = load(tapeKey(), '1') !== '0'; refreshTape();
  loadFocus(); drawFocus();
  await refreshHealth();
  if (!watching) { watching = true; watchHealth(); }
}
start();
