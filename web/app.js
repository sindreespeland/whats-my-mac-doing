'use strict';

// Live view of the collector's stream: one EventSource, one frame a second. The graphs scroll
// smoothly between frames; everything else updates once per frame. Details live in tooltips so
// the page itself stays quiet.

const HIST = 300;
const GROUP_LIMIT = 15;

// Wallpaper mode (/wall): the same page with no controls. It cycles through CPU, memory, GPU and
// chip heat every ten seconds, ranking the list by each in turn. The wallpaper app passes where
// the menu bar and Dock are (?t=&r=&b=&l= in points) so nothing hides behind them.
const WALL = location.pathname === '/wall';
const ROTATION = ['cpu', 'mem', 'gpu', 'heat'];
const CAPTION = { cpu: 'Most CPU', mem: 'Most memory', gpu: 'Most GPU', heat: 'Heating it most' };
if (WALL) {
  document.body.classList.add('wall');
  const q = new URLSearchParams(location.search);
  // The wallpaper app calls setInsets() when the Dock or menu bar changes size, without reloading.
  const applyInsets = (t, r, b, l) => {
    const root = document.documentElement.style;
    [['top', t], ['right', r], ['bottom', b], ['left', l]].forEach(([k, v]) => root.setProperty(`--inset-${k}`, `${Math.max(0, +v || 0)}px`));
  };
  window.setInsets = (t, r, b, l) => { applyInsets(t, r, b, l); if (state.model) render(); };
  applyInsets(q.get('t'), q.get('r'), q.get('b'), q.get('l'));
}
const $ = (s) => document.querySelector(s);
const css = getComputedStyle(document.documentElement);
const COLORS = Object.fromEntries(['cpu', 'mem', 'gpu', 'heat', 'amber', 'dim'].map((k) => [k, css.getPropertyValue(`--${k}`).trim()]));

const state = {
  info: null,
  hist: null,
  meta: new Map(),        // pid -> [name, exe, user, cmd, mine]
  view: 'groups',
  sort: 'cpu',
  filter: '',
  expanded: new Set(),
  ema: new Map(),         // smoothed CPU/GPU per group and process (about three seconds)
  lastArrival: 0,
  lastFrameAt: 0,
  rows: new Map(),        // key -> row element
  model: null,
};

// ---------- formatting ----------

const GB = 1024 ** 3, MB = 1024 ** 2;
function fmtBytes(b) {
  if (b == null || b < 0) return 'n/a';
  if (b >= 100 * GB) return (b / GB).toFixed(0) + ' GB';
  if (b >= GB) return (b / GB).toFixed(1) + ' GB';
  if (b >= 10 * MB) return (b / MB).toFixed(0) + ' MB';
  if (b >= MB) return (b / MB).toFixed(1) + ' MB';
  return (b / 1024).toFixed(0) + ' KB';
}
/** Percentages in the list: blank when idle, so the busy rows stand out. */
function fmtPct(v) {
  if (v == null || v < 0) return 'n/a';
  if (v < 0.05) return '';
  return v >= 10 ? v.toFixed(0) : v.toFixed(1);
}
/** Shares of the whole machine, so the rows add up to the gauges above them. */
const cpuShare = (v) => (v < 0 ? v : v / (state.info?.ncpu || 1));       // % of one core -> % of all cores
const pctText = (v) => { const t = fmtPct(v); return t && t !== 'n/a' ? `${t}%` : t; };
const memShare = (b) => {
  const total = state.info?.memTotal;
  if (!total || b <= 0) return '';
  const p = (b / total) * 100;
  return p < 0.5 ? '' : `${p.toFixed(0)}%`;
};
const cpuTip = (v) => (v >= 0 ? `${fmtPct(v) || '0'}% of one core` : '');

function esc(s) { return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c])); }
function lastSegment(path) {
  if (!path || path === '~') return 'home folder';
  const parts = path.split('/').filter(Boolean);
  return parts[parts.length - 1] || path;
}

// ---------- gauges ----------

const gauges = {};
const R = 78, ARC_LEN = 2 * Math.PI * R * 0.75;
const polar = (r, deg) => [100 + r * Math.cos((deg * Math.PI) / 180), 100 + r * Math.sin((deg * Math.PI) / 180)];

function buildGauge(el, key, label) {
  const [sx, sy] = polar(R, 135), [ex, ey] = polar(R, 45);
  const arc = `M${sx.toFixed(2)} ${sy.toFixed(2)} A${R} ${R} 0 1 1 ${ex.toFixed(2)} ${ey.toFixed(2)}`;
  let ticks = '';
  for (let i = 0; i <= 50; i++) {
    const frac = i / 50, deg = 135 + 270 * frac, major = i % 5 === 0;
    const [x1, y1] = polar(major ? 86 : 88.5, deg), [x2, y2] = polar(93, deg);
    ticks += `<line x1="${x1.toFixed(2)}" y1="${y1.toFixed(2)}" x2="${x2.toFixed(2)}" y2="${y2.toFixed(2)}" class="${major ? 'major' : ''} ${frac > 0.85 ? 'hot' : ''}"/>`;
  }
  el.innerHTML = `
    <svg class="g-ring" viewBox="0 0 200 200" aria-hidden="true"><circle cx="100" cy="100" r="98" fill="none" stroke="var(--c)" stroke-opacity="0.35" stroke-width="0.8" stroke-dasharray="2 5 34 5 2 12"/></svg>
    <svg class="g-ring rev" viewBox="0 0 200 200" aria-hidden="true"><circle cx="100" cy="100" r="64" fill="none" stroke="var(--c)" stroke-opacity="0.28" stroke-width="0.7" stroke-dasharray="1 3"/></svg>
    <svg viewBox="0 0 200 200" aria-hidden="true">
      <g class="g-ticks">${ticks}</g>
      <path class="g-track" d="${arc}" fill="none" stroke-width="9"/>
      <path class="g-glow" d="${arc}" fill="none" stroke-width="17" stroke-dasharray="${ARC_LEN.toFixed(2)}" stroke-dashoffset="${ARC_LEN.toFixed(2)}"/>
      <path class="g-arc" d="${arc}" fill="none" stroke-width="9" stroke-dasharray="${ARC_LEN.toFixed(2)}" stroke-dashoffset="${ARC_LEN.toFixed(2)}"/>
    </svg>
    <div class="g-center"><div class="g-val"><span>--</span><small>${key === 'heat' ? '°C' : '%'}</small></div><div class="g-lab">${esc(label)}</div></div>`;
  gauges[key] = { el, arcs: el.querySelectorAll('.g-arc, .g-glow'), val: el.querySelector('.g-val span') };
  el.setAttribute('role', 'meter');
  el.setAttribute('aria-valuemin', '0');
  el.setAttribute('aria-valuemax', '100');
  el.setAttribute('aria-label', label);
}

function setGauge(key, v, level, tip, text) {
  const g = gauges[key];
  const clamped = Math.max(0, Math.min(100, v));
  const off = (ARC_LEN * (1 - clamped / 100)).toFixed(2);
  g.arcs.forEach((a) => { a.style.strokeDashoffset = off; });
  g.val.textContent = text ?? (v >= 99.5 ? '100' : v.toFixed(0));
  g.el.classList.toggle('warn', level === 'warn');
  g.el.classList.toggle('crit', level === 'crit');
  g.el.setAttribute('aria-valuenow', clamped.toFixed(0));
  if (g.el.title !== tip) g.el.title = tip;
}

// ---------- history and graphs ----------

function pushCapped(a, v) { a.push(v); if (a.length > HIST) a.splice(0, a.length - HIST); }

function histFromHello(h, info) {
  const total = info.memTotal || 1;
  return {
    t: h.t.slice(-HIST),
    cpu: h.cpu.slice(-HIST),
    memUsedPct: h.memUsed.slice(-HIST).map((b) => (b / total) * 100),
    memCompPct: h.memCompressed.slice(-HIST).map((b) => (b / total) * 100),
    gpuUtil: h.gpuUtil.slice(-HIST),
    temp: (h.temp || []).slice(-HIST).map(tempPct),
  };
}

function pushFrame(f) {
  const h = state.hist, total = f.mem.total || 1;
  pushCapped(h.t, f.t);
  pushCapped(h.cpu, f.cpu.total);
  pushCapped(h.memUsedPct, (f.mem.used / total) * 100);
  pushCapped(h.memCompPct, (f.mem.compressed / total) * 100);
  pushCapped(h.gpuUtil, f.gpu.util);
  pushCapped(h.temp, f.heat && f.heat.ok ? tempPct(f.heat.hottest) : 0);
}

// Temperatures are drawn on a 20–110 °C scale: room temperature at the bottom, the point where
// chips like this start slowing themselves down near the top.
const T_MIN = 20, T_MAX = 110;
function tempPct(c) { return c > 0 ? ((c - T_MIN) / (T_MAX - T_MIN)) * 100 : 0; }

const graphs = {};
document.querySelectorAll('canvas.graph').forEach((c) => { graphs[c.dataset.graph] = { canvas: c, ctx: c.getContext('2d') }; });

/** Size the canvas to its box plus one sample step, so it can slide one step per second. */
function fitCanvas(c) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const boxW = c.parentElement.clientWidth, boxH = c.parentElement.clientHeight;
  const step = boxW / (HIST - 1);
  const cssW = boxW + step;
  const w = Math.round(cssW * dpr), h = Math.round(boxH * dpr);
  if (c.width !== w || c.height !== h) { c.width = w; c.height = h; c.style.width = `${cssW}px`; }
  return { dpr, step };
}

function hexA(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  return `rgba(${(n >> 16) & 255},${(n >> 8) & 255},${n & 255},${a})`;
}

function drawGraph(key, series) {
  const { canvas: c, ctx } = graphs[key];
  const { dpr, step } = fitCanvas(c);
  const w = c.width, h = c.height;
  if (!w || !h) return;
  const top = 4 * dpr, pad = 2 * dpr, dx = step * dpr;
  const yOf = (v) => h - pad - (Math.max(0, Math.min(100, v)) / 100) * (h - pad - top);
  ctx.clearRect(0, 0, w, h);

  // Grid: quarter lines, and a line per minute that moves with the data.
  ctx.lineWidth = 1;
  ctx.strokeStyle = 'rgba(95,227,255,0.06)';
  ctx.beginPath();
  for (const q of [25, 50, 75]) { const y = Math.round(yOf(q)) + 0.5; ctx.moveTo(0, y); ctx.lineTo(w, y); }
  const t = state.hist.t, n = t.length;
  for (let i = 1; i < n; i++) {
    if (Math.floor(t[i] / 60000) !== Math.floor(t[i - 1] / 60000)) {
      const x = Math.round(w - (n - 1 - i) * dx) + 0.5;
      ctx.moveTo(x, top); ctx.lineTo(x, h);
    }
  }
  ctx.stroke();
  ctx.strokeStyle = 'rgba(95,227,255,0.16)';
  ctx.beginPath(); ctx.moveTo(0, h - 0.5); ctx.lineTo(w, h - 0.5); ctx.stroke();

  for (const s of series) {
    const d = s.data, m = d.length;
    if (m < 2) continue;
    const xs = (i) => w - (m - 1 - i) * dx;
    const trace = () => {
      ctx.beginPath();
      ctx.moveTo(xs(0), yOf(d[0]));
      for (let i = 1; i < m; i++) ctx.lineTo(xs(i), yOf(d[i]));
    };
    trace();
    ctx.lineTo(w, h); ctx.lineTo(xs(0), h); ctx.closePath();
    const grad = ctx.createLinearGradient(0, top, 0, h);
    grad.addColorStop(0, hexA(s.color, s.fillAlpha ?? 0.3));
    grad.addColorStop(1, hexA(s.color, 0.02));
    ctx.fillStyle = grad;
    ctx.fill();
    if (s.line === false) continue;
    trace();
    ctx.strokeStyle = hexA(s.color, 0.22);
    ctx.lineWidth = 4 * dpr;
    ctx.stroke();
    ctx.strokeStyle = s.color;
    ctx.lineWidth = 1.4 * dpr;
    ctx.stroke();
  }

  // The newest point is drawn one step past the box's right edge; shift it into view. The graph
  // moves about two pixels a second, so redrawing once a second looks smooth, and nothing has to
  // animate continuously (which would keep the browser drawing frames and warm the Mac).
  c.style.transform = `translateX(${-step}px)`;
}

function drawAll() {
  const h = state.hist;
  if (!h || document.hidden) return;
  drawGraph('cpu', [{ data: h.cpu, color: COLORS.cpu }]);
  drawGraph('mem', [
    { data: h.memUsedPct, color: COLORS.mem, fillAlpha: 0.22 },
    { data: h.memCompPct, color: COLORS.mem, fillAlpha: 0.3, line: false },
  ]);
  drawGraph('gpu', [{ data: h.gpuUtil, color: COLORS.gpu }]);
  drawGraph('heat', [{ data: h.temp, color: COLORS.heat, fillAlpha: 0.18 }]);
}

// ---------- cores ----------

const coreBars = [];
function buildCores(info) {
  const box = $('#cores');
  box.innerHTML = '';
  coreBars.length = 0;
  for (const cl of info.clusters) {
    const sec = document.createElement('div');
    sec.className = 'cluster';
    sec.style.setProperty('--n', cl.cores.length);
    for (const idx of cl.cores) {
      const core = document.createElement('div');
      core.className = 'core';
      core.innerHTML = '<i></i>';
      sec.appendChild(core);
      coreBars[idx] = { el: core, fill: core.firstChild, kind: cl.name.toLowerCase() };
    }
    box.appendChild(sec);
  }
}

function updateCores(cores) {
  cores.forEach((v, i) => {
    const b = coreBars[i];
    if (!b) return;
    b.fill.style.transform = `scaleY(${(Math.max(0, Math.min(100, v)) / 100).toFixed(3)})`;
    b.el.classList.toggle('hot', v > 90);
    b.el.title = `Core ${i} (${b.kind}): ${v.toFixed(0)}%`;
  });
}

// ---------- totals ----------

function setLine(el, html) { if (el._html !== html) { el.innerHTML = html; el._html = html; } }

function updateTotals(f) {
  const info = state.info;
  const busy = (f.cpu.total / 100) * info.ncpu;
  setGauge('cpu', f.cpu.total, f.cpu.total > 97 ? 'crit' : f.cpu.total > 85 ? 'warn' : null,
    `${busy.toFixed(1)} of ${info.ncpu} cores busy (user ${f.cpu.user.toFixed(0)}%, system ${f.cpu.sys.toFixed(0)}%)`);
  updateCores(f.cpu.cores);

  const m = f.mem;
  const level = m.level >= 4 ? 'crit' : m.level >= 2 ? 'warn' : null;
  setGauge('mem', (m.used / m.total) * 100, level,
    `Apps ${fmtBytes(m.app)}, wired ${fmtBytes(m.wired)}, compressed ${fmtBytes(m.compressed)}, cached files ${fmtBytes(m.cached)}. Pressure ${m.pressure.toFixed(0)}%.`);
  const pressure = level ? `<span class="${level}">Pressure ${level === 'crit' ? 'critical' : 'high'}</span>` : '';
  setLine($('#mem-line'),
    `<span><em>Used</em>${(m.used / GB).toFixed(1)} of ${(m.total / GB).toFixed(0)} GB</span>` +
    `<span><em>Compressed</em>${fmtBytes(m.compressed)}</span>` +
    `<span class="${m.swapTotal && m.swapUsed / m.swapTotal > 0.75 ? 'warn' : ''}"><em>Swap</em>${fmtBytes(m.swapUsed)}</span>${pressure}`);

  const g = f.gpu;
  setGauge('gpu', g.ok ? g.util : 0, g.ok && g.util > 90 ? 'warn' : null,
    g.ok ? `Renderer ${g.renderer.toFixed(0)}%, tiler ${g.tiler.toFixed(0)}%` : 'GPU statistics are not available');
  setLine($('#gpu-line'), g.ok
    ? `<span title="GPU memory in use. macOS reports it only as a total, not per process."><em>Memory</em>${fmtBytes(g.memUsed)}</span>`
    : '');
  updateHeat(f);
  $('#clock').textContent = new Date(f.t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
}

// ---------- heat ----------

// What is doing the work right now, smoothed over about ten seconds so it doesn't flicker.
const load = new Map();
function mainLoad() {
  const m = state.model;
  if (!m) return [];
  const seen = new Set();
  for (const g of m.groups) {
    seen.add(g.id);
    const prev = load.get(g.id) || { cpu: g.cpu, gpu: g.gpu };
    load.set(g.id, { cpu: prev.cpu * 0.9 + Math.max(0, g.cpu) * 0.1, gpu: prev.gpu * 0.9 + g.gpu * 0.1, g });
  }
  for (const k of load.keys()) if (!seen.has(k)) load.delete(k);
  const all = [...load.values()];
  const byGpu = all.filter((x) => x.gpu >= 20).sort((a, b) => b.gpu - a.gpu).slice(0, 1);
  const byCpu = all.filter((x) => x.cpu >= 50 && !byGpu.includes(x)).sort((a, b) => b.cpu - a.cpu).slice(0, 2);
  // Name the process itself when one member does most of a group's work ("llama serve", not "npm run dev").
  const label = (x, key) => {
    const top = x.g.members.reduce((a, b) => (b[key] > a[key] ? b : a), x.g.members[0]);
    return x.g.members.length > 1 && top[key] >= 0.7 * x.g[key] ? top.name : [x.g.prefix, x.g.title].filter(Boolean).join(' ');
  };
  return [...byGpu.map((x) => label(x, 'gpu')), ...byCpu.map((x) => label(x, 'cpu'))];
}

function updateHeat(f) {
  const h = f.heat;
  if (!h || !h.ok) {
    setGauge('heat', 0, null, 'Temperature sensors are not readable', '--');
    setLine($('#heat-line'), '<span>No temperature reading</span>');
    return;
  }
  const t = h.hottest;
  let verdict, cls;
  if (h.state >= 2) { verdict = 'Hot, slowing down to cool'; cls = 'crit'; }
  else if (h.state === 1) { verdict = 'Warm, cooling harder'; cls = 'warn'; }
  else if (t >= 95) { verdict = 'Hot, within limits'; cls = 'warn'; }
  else { verdict = 'Normal'; cls = 'ok'; }
  const stateName = ['nominal (no slowdown)', 'fair (cooling harder)', 'serious (slowing down)', 'critical'][h.state] || h.state;
  setGauge('heat', tempPct(t), cls === 'ok' ? null : cls,
    `Hottest of ${h.sensors} chip sensors ${t.toFixed(0)} °C, average ${h.average.toFixed(0)} °C` +
    (h.gpuWatts >= 0 ? `. GPU drawing ${h.gpuWatts.toFixed(1)} W.` : '.'), t.toFixed(0));
  const who = mainLoad();
  setLine($('#heat-line'),
    `<span class="${cls}" title="macOS thermal state: ${esc(stateName)}">${verdict}</span>` +
    (who.length ? `<span title="Busiest on the GPU and CPU over the last few seconds"><em>Load</em>${esc(who.join(', '))}</span>` : '') +
    (h.gpuWatts >= 0 ? `<span title="Power the GPU is drawing"><em>GPU</em>${h.gpuWatts.toFixed(0)} W</span>` : ''));
}

// ---------- process model ----------

function present(g, byId) {
  const parent = g.parent && byId.get(g.parent);
  const from = parent ? `Started by the Claude session in ${lastSegment(parent.detail)}` : '';
  switch (g.kind) {
    case 'claude': return { prefix: 'Claude', cls: 'claude', title: lastSegment(g.detail), tip: `Claude Code session in ${g.detail}` };
    case 'monitor': return { prefix: 'This monitor', cls: 'self', title: '', tip: 'whats-my-mac-doing' };
    case 'docker': return { title: 'Docker', tip: g.detail };
    default: return { title: g.label, tip: [from, g.detail].filter(Boolean).join('\n') };
  }
}

function buildModel(f) {
  if (!f.procs) return null;
  const groups = f.groups.map(([id, kind, label, detail, parent, root]) => ({
    id, kind, label, detail, parent, root, cpu: 0, cpuNA: 0, mem: 0, memNA: 0, rss: 0, gpu: 0, members: [],
  }));
  const byId = new Map(groups.map((g) => [g.id, g]));
  const procs = [];
  for (const [pid, cpu, mem, gpu, gi, rss] of f.procs) {
    const m = state.meta.get(pid);
    const g = groups[gi];
    const p = { pid, cpu, mem, gpu, rss: rss ?? -1, name: m ? m[0] : `pid ${pid}`, user: m ? m[2] : '', cmd: m ? m[3] : '', group: g };
    procs.push(p);
    if (!g) continue;
    g.members.push(p);
    if (cpu >= 0) g.cpu += cpu; else g.cpuNA++;
    if (mem >= 0) g.mem += mem; else { g.memNA++; if (rss > 0) g.rss += rss; }
    g.gpu += gpu;
  }
  const live = groups.filter((g) => g.members.length);
  for (const g of live) Object.assign(g, present(g, byId));

  // CPU and GPU swing a lot from one second to the next. Show and rank by a value smoothed over
  // about three seconds, so the list reads steadily and what you see is always in order.
  const next = new Map();
  const smooth = (key, v) => {
    if (v < 0) return v;
    const prev = state.ema.get(key);
    const out = prev == null ? v : prev * 0.55 + v * 0.45;
    next.set(key, out);
    return out;
  };
  for (const g of live) { g.cpu = smooth(`g:${g.id}:cpu`, g.cpu); g.gpu = smooth(`g:${g.id}:gpu`, g.gpu); }
  for (const p of procs) { p.cpu = smooth(`p:${p.pid}:cpu`, p.cpu); p.gpu = smooth(`p:${p.pid}:gpu`, p.gpu); }
  state.ema = next;
  return { groups: live, procs };
}

const sortValue = (x, key) => {
  if (key === 'heat') return Math.max(0, x.cpu) / (state.info?.ncpu || 1) + Math.max(0, x.gpu);
  return x[key] < 0 ? -1 : x[key];
};
// Ties (most things sit at 0% GPU) fall back to the other measures, then the name.
const TIEBREAK = { cpu: ['mem', 'gpu'], mem: ['cpu', 'gpu'], gpu: ['cpu', 'mem'], heat: ['gpu', 'cpu'] };
function compare(a, b, key, nameKey) {
  const d = b._sort - a._sort;
  if (Math.abs(d) > 0.05) return d;
  for (const k of TIEBREAK[key]) { const e = sortValue(b, k) - sortValue(a, k); if (e) return e; }
  return (a[nameKey] || '').localeCompare(b[nameKey] || '');
}
const matches = (p, q) => p.name.toLowerCase().includes(q) || p.cmd.toLowerCase().includes(q) || String(p.pid) === q;
const groupText = (g) => `${g.prefix || ''} ${g.title} ${g.tip}`.toLowerCase();

// ---------- the list ----------

const CHEV = '<svg class="chev" viewBox="0 0 10 10" aria-hidden="true"><path d="M3 1.5 L7 5 L3 8.5" fill="none" stroke="currentColor" stroke-width="1.4"/></svg>';

function makeRow(type) {
  const el = document.createElement('div');
  el.className = `row ${type}`;
  el.setAttribute('role', 'row');
  const open = type === 'group' ? '<button type="button" class="nm" role="cell">' + CHEV : '<div class="nm" role="cell">';
  const close = type === 'group' ? '</button>' : '</div>';
  el.innerHTML = `${open}<span class="nm-label"></span><span class="count"></span>${close}
    <span class="num" role="cell" data-k="cpu"></span>
    <span class="num" role="cell" data-k="mem"></span>
    <span class="num" role="cell" data-k="gpu"></span>`;
  const [cpu, mem, gpu] = el.querySelectorAll('.num');
  el._r = { nm: el.querySelector('.nm'), label: el.querySelector('.nm-label'), count: el.querySelector('.count'), cpu, mem, gpu };
  return el;
}

function makeMore() {
  const el = document.createElement('div');
  el.className = 'row member';
  el.innerHTML = '<button type="button" class="nm more-btn"></button>';
  return el;
}

function setText(node, text) { if (node.textContent !== text) node.textContent = text; }
function setTitle(node, text) {
  if ((node.getAttribute('title') || '') === (text || '')) return;
  if (text) node.setAttribute('title', text); else node.removeAttribute('title');
}

/** One number cell. Only the column being sorted gets the glowing meter. */
function fillNum(cell, text, cls, frac, tip, sub = '') {
  const want = `num${cls ? ' ' + cls : ''}`;
  if (cell.className !== want) cell.className = want;
  if (!cell._text) {
    cell._sub = document.createElement('small');
    cell._text = document.createTextNode('');
    cell.prepend(cell._sub, cell._text);
  }
  if (cell._sub.textContent !== sub) cell._sub.textContent = sub;
  if (cell._text.data !== text) cell._text.data = text;
  const sorted = (cell.dataset.k === state.sort || (state.sort === 'heat' && cell.dataset.k !== 'mem')) && frac > 0.05;
  if (sorted) {
    if (!cell._meter) { cell._meter = document.createElement('i'); cell._meter.className = 'meter'; }
    if (cell._meter.parentNode !== cell) cell.appendChild(cell._meter);
    cell._meter.style.transform = `scaleX(${Math.min(1, frac).toFixed(3)})`;
  } else if (cell._meter?.parentNode) {
    cell._meter.remove();
  }
  setTitle(cell, tip);
}

function fillGroup(el, g, maxes) {
  const r = el._r;
  const html = (g.prefix ? `<b class="${g.cls}">${esc(g.prefix)}</b>` : '') + esc(g.title);
  if (r.label._html !== html) { r.label.innerHTML = html; r.label._html = html; }
  const many = g.members.length > 1;
  setText(r.count, many ? String(g.members.length) : '');
  setTitle(r.nm, g.tip + (many ? `\n${g.members.length} processes` : `\npid ${g.members[0].pid}`));
  r.nm.disabled = !many;
  r.nm.setAttribute('aria-expanded', String(!!g._open));
  r.nm.querySelector('.chev').style.visibility = many ? '' : 'hidden';
  r.nm.dataset.group = g.id;

  const cpuNA = g.cpuNA === g.members.length;
  fillNum(r.cpu, cpuNA ? 'n/a' : pctText(cpuShare(g.cpu)), cpuNA ? 'na' : g.cpu >= 90 ? 'hot' : '', g.cpu / maxes.cpu,
    [cpuTip(g.cpu), g.cpuNA ? `${g.cpuNA} process${g.cpuNA > 1 ? 'es' : ''} not measured (kernel_task needs admin rights)` : ''].filter(Boolean).join('. '));
  const memNA = g.memNA === g.members.length;
  fillNum(r.mem, memNA ? 'n/a' : fmtBytes(g.mem), memNA ? 'na' : '', g.mem / maxes.mem,
    g.memNA ? `Leaves out ${g.memNA} process${g.memNA > 1 ? 'es' : ''} owned by other users (resident size ${fmtBytes(g.rss)}); reading them needs admin rights` : '',
    memNA ? '' : memShare(g.mem));
  fillNum(r.gpu, pctText(g.gpu), g.gpu >= 50 ? 'hot' : '', g.gpu / maxes.gpu, '');
}

function fillProc(el, p, maxes, flat) {
  const r = el._r;
  const self = state.info && p.pid === state.info.pid;
  const html = (self ? '<b class="self">This monitor</b>' : '') + esc(p.name);
  if (r.label._html !== html) { r.label.innerHTML = html; r.label._html = html; }
  setText(r.count, '');
  const where = flat && p.group ? `\nIn ${[p.group.prefix, p.group.title].filter(Boolean).join(' ')}` : '';
  setTitle(r.nm, `${p.cmd || p.name}\npid ${p.pid}${p.user ? `, ${p.user}` : ''}${where}`);
  fillNum(r.cpu, pctText(cpuShare(p.cpu)), p.cpu < 0 ? 'na' : p.cpu >= 90 ? 'hot' : '', p.cpu / maxes.cpu,
    p.cpu < 0 ? 'Not readable without admin rights' : cpuTip(p.cpu));
  const memNA = p.mem < 0;
  fillNum(r.mem, memNA ? 'n/a' : fmtBytes(p.mem), memNA ? 'na' : '', memNA ? 0 : p.mem / maxes.mem,
    memNA ? `Owned by ${p.user}; needs admin rights${p.rss > 0 ? ` (resident size ${fmtBytes(p.rss)})` : ''}` : '',
    memNA ? '' : memShare(p.mem));
  fillNum(r.gpu, pctText(p.gpu), p.gpu >= 50 ? 'hot' : '', p.gpu / maxes.gpu, '');
}

/** How many rows fit in the list without scrolling (wallpaper mode). */
function wallRows() {
  const box = $('#rows');
  const row = box.querySelector('.row')?.getBoundingClientRect().height || 40;
  return Math.max(3, Math.floor(box.clientHeight / row));
}

function render() {
  const model = state.model;
  const box = $('#rows');
  if (!model) {
    if (!box.querySelector('.empty')) box.innerHTML = '<div class="empty">Waiting for the first sample</div>';
    state.rows.clear();
    return;
  }
  const q = state.filter.trim().toLowerCase();
  const key = state.sort;
  const descs = [];
  const maxes = { cpu: 1, mem: 1, gpu: 1 };
  const grow = (x) => { maxes.cpu = Math.max(maxes.cpu, x.cpu); maxes.mem = Math.max(maxes.mem, x.mem); maxes.gpu = Math.max(maxes.gpu, x.gpu); };

  if (state.view === 'groups') {
    let groups = model.groups;
    const hits = new Set();
    if (q) {
      groups = groups.filter((g) => {
        const own = groupText(g).includes(q);
        const memberHit = g.members.some((p) => matches(p, q));
        if (memberHit && !own) hits.add(g.id);
        return own || memberHit;
      });
    }
    for (const g of groups) g._sort = sortValue(g, key);
    groups.sort((a, b) => compare(a, b, key, 'title'));
    const showAll = !WALL && (q || state.expanded.has('*all'));
    const shown = showAll ? groups : groups.slice(0, WALL ? wallRows() : GROUP_LIMIT);
    shown.forEach(grow);
    for (const g of shown) {
      descs.push({ key: `g:${g.id}`, type: 'group', g });
      g._open = !WALL && g.members.length > 1 && (state.expanded.has(g.id) || hits.has(g.id));
      if (!g._open) continue;
      const ms = g.members.slice();
      for (const p of ms) p._sort = sortValue(p, key);
      ms.sort((a, b) => compare(a, b, key, 'name'));
      const limit = state.expanded.has(`${g.id}:all`) ? ms.length : 25;
      for (const p of ms.slice(0, limit)) descs.push({ key: `m:${g.id}:${p.pid}`, type: 'member', p });
      if (ms.length > limit) descs.push({ key: `more:${g.id}`, type: 'more', id: `${g.id}:all`, text: `Show all ${ms.length}` });
    }
    if (!WALL && !q && groups.length > GROUP_LIMIT) {
      descs.push({ key: 'more:*', type: 'more', id: '*all', text: showAll ? 'Show fewer' : `Show all ${groups.length}` });
    }
  } else {
    let procs = q ? model.procs.filter((p) => matches(p, q)) : model.procs;
    for (const p of procs) p._sort = sortValue(p, key);
    procs = procs.slice().sort((a, b) => compare(a, b, key, 'name'));
    const all = q || state.expanded.has('*allp');
    const shown = all ? procs : procs.slice(0, 40);
    shown.forEach(grow);
    for (const p of shown) descs.push({ key: `p:${p.pid}`, type: 'proc', p });
    if (!q && procs.length > 40) descs.push({ key: 'more:p', type: 'more', id: '*allp', text: all ? 'Show fewer' : `Show all ${procs.length}` });
  }

  // Keyed reconciliation: reuse row elements so expansion, hover and transitions survive.
  const seen = new Set();
  box.querySelector('.empty')?.remove();
  descs.forEach((d, i) => {
    seen.add(d.key);
    let el = state.rows.get(d.key);
    if (!el) {
      el = d.type === 'more' ? makeMore() : makeRow(d.type === 'group' ? 'group' : 'member');
      state.rows.set(d.key, el);
    }
    if (d.type === 'group') fillGroup(el, d.g, maxes);
    else if (d.type === 'more') { setText(el.firstChild, d.text); el.dataset.more = d.id; }
    else fillProc(el, d.p, maxes, d.type === 'proc');
    if (box.children[i] !== el) box.insertBefore(el, box.children[i] || null);
  });
  for (const [k, el] of state.rows) if (!seen.has(k)) { el.remove(); state.rows.delete(k); }
  if (!descs.length) box.insertAdjacentHTML('beforeend', `<div class="empty">Nothing matches “${esc(state.filter)}”</div>`);
}

// ---------- stream ----------

let es = null;

function setLink(st, text) {
  const l = $('#link');
  l.dataset.state = st;
  l.title = text;
}

function onHello(e) {
  const d = JSON.parse(e.data);
  const info = (state.info = d.info);
  state.hist = histFromHello(d.history, info);
  state.meta = new Map(Object.entries(d.meta).map(([k, v]) => [Number(k), v]));
  $('#host').textContent = info.host || 'This Mac';
  const clusters = info.clusters.map((c) => `${c.cores.length} ${c.name.toLowerCase()}`).join(' + ');
  $('#host').title = `${info.model}, ${info.ncpu} cores (${clusters}), ${(info.memTotal / GB).toFixed(0)} GB, ${info.gpuCores}-core GPU`;
  buildCores(info);
}

function onFrame(e) {
  const f = JSON.parse(e.data);
  if (!state.info) return;
  if (f.meta) for (const [k, v] of Object.entries(f.meta)) state.meta.set(Number(k), v);
  // The frame sent right after hello repeats the last history point; skip it.
  if (state.hist.t.at(-1) !== f.t) pushFrame(f);
  state.lastArrival = performance.now();
  state.lastFrameAt = Date.now();
  state.model = buildModel(f) || state.model;
  updateTotals(f);
  render();
  drawAll();
  setLink('live', 'Live');
  $('#offline').hidden = true;
  if (f.procs && state.meta.size > f.procs.length * 1.5) {
    const alive = new Set(f.procs.map((p) => p[0]));
    for (const k of state.meta.keys()) if (!alive.has(k)) state.meta.delete(k);
  }
}

function connect() {
  if (es) es.close();
  es = new EventSource('/events');
  es.addEventListener('hello', onHello);
  es.addEventListener('frame', onFrame);
  es.onerror = () => setLink('lost', 'Reconnecting');
}

setInterval(() => {
  const age = Date.now() - state.lastFrameAt;
  if (state.lastFrameAt && age > 4000) { setLink('lost', 'No data'); $('#offline').hidden = false; }
  if (age > 8000 && (!es || es.readyState === EventSource.CLOSED)) connect();
}, 1000);

// ---------- controls ----------

document.querySelectorAll('[data-view]').forEach((b) => b.addEventListener('click', () => {
  state.view = b.dataset.view;
  document.querySelectorAll('[data-view]').forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
  render();
}));
const sortButtons = document.querySelectorAll('[data-sort]');
const pickPanels = document.querySelectorAll('[data-pick]');
function markSort() {
  sortButtons.forEach((b) => (b.dataset.sort === state.sort ? b.setAttribute('aria-sort', 'descending') : b.removeAttribute('aria-sort')));
  pickPanels.forEach((p) => p.setAttribute('aria-pressed', String(p.dataset.pick === state.sort)));
  $('.procs').dataset.sort = state.sort;
  if (WALL) {
    $('#cap').textContent = CAPTION[state.sort];
    document.querySelectorAll('.dots i').forEach((d) => d.classList.toggle('on', d.dataset.step === state.sort));
  }
}
/** Rank the list by one measure, most to least. */
function setSort(key) {
  state.sort = key;
  markSort();
  render();
}
sortButtons.forEach((b) => b.addEventListener('click', () => setSort(b.dataset.sort)));
pickPanels.forEach((p) => {
  const pick = () => {
    setSort(p.dataset.pick);
    // In a narrow window the list sits below the panels: bring it into view.
    const list = $('.procs');
    if (list.getBoundingClientRect().top > innerHeight * 0.6) list.scrollIntoView({ behavior: 'smooth', block: 'start' });
  };
  p.addEventListener('click', pick);
  p.addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); pick(); } });
});
markSort();
if (WALL) {
  let step = 0;
  setInterval(() => {
    if (document.hidden) return;
    step = (step + 1) % ROTATION.length;
    setSort(ROTATION[step]);
  }, 10000);
  // Pick up design changes by itself: reload when the page's files change on disk.
  let version = null;
  setInterval(async () => {
    try {
      const v = await (await fetch('/api/version', { cache: 'no-store' })).text();
      if (version && v !== version) location.reload();
      version = v;
    } catch { /* collector restarting */ }
  }, 15000);
}
$('#filter').addEventListener('input', (e) => { state.filter = e.target.value; render(); });
$('#rows').addEventListener('click', (e) => {
  const btn = e.target.closest('button');
  if (!btn) return;
  const id = btn.parentElement.dataset.more || btn.dataset.group;
  if (!id) return;
  if (state.expanded.has(id)) state.expanded.delete(id); else state.expanded.add(id);
  render();
});
window.addEventListener('keydown', (e) => {
  const input = $('#filter');
  if (e.key === '/' && document.activeElement !== input) { e.preventDefault(); input.focus(); }
  if (e.key === 'Escape' && document.activeElement === input) { input.value = ''; state.filter = ''; render(); input.blur(); }
});

buildGauge($('[data-gauge="cpu"]'), 'cpu', 'CPU');
buildGauge($('[data-gauge="mem"]'), 'mem', 'Memory');
buildGauge($('[data-gauge="gpu"]'), 'gpu', 'GPU');
buildGauge($('[data-gauge="heat"]'), 'heat', 'Chip');
connect();
window.addEventListener('resize', drawAll);
