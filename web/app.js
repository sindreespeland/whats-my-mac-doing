'use strict';

// Live view of the collector's stream. One EventSource, one frame a second; the graphs scroll
// smoothly between frames, everything else updates once per frame.

const HIST = 300;
const $ = (s) => document.querySelector(s);
const css = getComputedStyle(document.documentElement);
const COLORS = {
  cpu: css.getPropertyValue('--cpu').trim(),
  mem: css.getPropertyValue('--mem').trim(),
  gpu: css.getPropertyValue('--gpu').trim(),
  amber: css.getPropertyValue('--amber').trim(),
  steel: css.getPropertyValue('--steel').trim(),
  dim: css.getPropertyValue('--dim').trim(),
};

const state = {
  info: null,
  hist: null,
  meta: new Map(),        // pid -> [name, exe, user, cmd, mine]
  frame: null,
  view: 'groups',
  sort: 'cpu',
  filter: '',
  expanded: new Set(),
  ema: new Map(),         // smoothed sort keys, so rows don't jump around every second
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
function fmtPct(v) {
  if (v == null || v < 0) return 'n/a';
  if (v >= 100) return v.toFixed(0);
  return v.toFixed(1);
}
function gbNum(b) { return (b / GB).toFixed(1); }
function esc(s) { return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c])); }
function lastSegment(path) {
  if (!path || path === '~') return 'home folder';
  const parts = path.split('/').filter(Boolean);
  return parts[parts.length - 1] || path;
}
const pressureName = { 1: 'normal', 2: 'warning', 4: 'critical' };

// ---------- gauges ----------

const SVGNS = 'http://www.w3.org/2000/svg';
const gauges = {};
const R = 78, ARC_LEN = 2 * Math.PI * R * 0.75;

function polar(r, deg) {
  const a = (deg * Math.PI) / 180;
  return [100 + r * Math.cos(a), 100 + r * Math.sin(a)];
}

function buildGauge(el, key, label) {
  const [sx, sy] = polar(R, 135), [ex, ey] = polar(R, 45);
  const arcPath = `M${sx.toFixed(2)} ${sy.toFixed(2)} A${R} ${R} 0 1 1 ${ex.toFixed(2)} ${ey.toFixed(2)}`;
  let ticks = '';
  for (let i = 0; i <= 50; i++) {
    const frac = i / 50, deg = 135 + 270 * frac, major = i % 5 === 0;
    const [x1, y1] = polar(major ? 86 : 88.5, deg), [x2, y2] = polar(93, deg);
    const cls = [major ? 'major' : '', frac > 0.85 ? 'hot' : ''].join(' ').trim();
    ticks += `<line x1="${x1.toFixed(2)}" y1="${y1.toFixed(2)}" x2="${x2.toFixed(2)}" y2="${y2.toFixed(2)}" class="${cls}"/>`;
  }
  el.innerHTML = `
    <svg viewBox="0 0 200 200" aria-hidden="true">
      <circle class="g-spin" cx="100" cy="100" r="98" fill="none" stroke="var(--c)" stroke-opacity="0.35" stroke-width="0.8" stroke-dasharray="2 5 34 5 2 12"/>
      <circle class="g-spin rev" cx="100" cy="100" r="64" fill="none" stroke="var(--c)" stroke-opacity="0.28" stroke-width="0.7" stroke-dasharray="1 3"/>
      <g class="g-ticks">${ticks}</g>
      <path class="g-track" d="${arcPath}" fill="none" stroke-width="9"/>
      <path class="g-arc" d="${arcPath}" fill="none" stroke-width="9" stroke-dasharray="${ARC_LEN.toFixed(2)}" stroke-dashoffset="${ARC_LEN.toFixed(2)}"/>
    </svg>
    <div class="g-center">
      <div class="g-val"><span>--</span><small>%</small></div>
      <div class="g-lab">${esc(label)}</div>
    </div>`;
  gauges[key] = { el, arc: el.querySelector('.g-arc'), val: el.querySelector('.g-val span'), lab: el.querySelector('.g-lab') };
  el.setAttribute('role', 'meter');
  el.setAttribute('aria-valuemin', '0');
  el.setAttribute('aria-valuemax', '100');
  el.setAttribute('aria-label', label);
}

function setGauge(key, v, sub, level) {
  const g = gauges[key];
  if (!g) return;
  const clamped = Math.max(0, Math.min(100, v));
  g.arc.style.strokeDashoffset = (ARC_LEN * (1 - clamped / 100)).toFixed(2);
  g.val.textContent = v >= 99.5 ? '100' : v.toFixed(0);
  if (g.lab.textContent !== sub) g.lab.textContent = sub;
  g.el.classList.toggle('warn', level === 'warn');
  g.el.classList.toggle('crit', level === 'crit');
  g.el.setAttribute('aria-valuenow', clamped.toFixed(0));
}

// ---------- history ----------

function emptyHist(ncpu) {
  return { t: [], cpu: [], sys: [], cores: Array.from({ length: ncpu }, () => []), memUsedPct: [], memCompPct: [], pressure: [], gpuUtil: [], gpuMemPct: [] };
}

function pushCapped(a, v) { a.push(v); if (a.length > HIST) a.splice(0, a.length - HIST); }

function histFromHello(h, info) {
  const out = emptyHist(info.ncpu);
  const total = info.memTotal || 1;
  out.t = h.t.slice(-HIST);
  out.cpu = h.cpu.slice(-HIST);
  out.sys = h.sys.slice(-HIST);
  out.cores = h.cores.map((c) => c.slice(-HIST));
  out.memUsedPct = h.memUsed.slice(-HIST).map((b) => (b / total) * 100);
  out.memCompPct = h.memCompressed.slice(-HIST).map((b) => (b / total) * 100);
  out.pressure = h.pressure.slice(-HIST);
  out.gpuUtil = h.gpuUtil.slice(-HIST);
  out.gpuMemPct = h.gpuMem.slice(-HIST).map((b) => (b / total) * 100);
  return out;
}

function pushFrame(f) {
  const h = state.hist, total = f.mem.total || 1;
  pushCapped(h.t, f.t);
  pushCapped(h.cpu, f.cpu.total);
  pushCapped(h.sys, f.cpu.sys);
  f.cpu.cores.forEach((v, i) => { if (h.cores[i]) pushCapped(h.cores[i], v); });
  pushCapped(h.memUsedPct, (f.mem.used / total) * 100);
  pushCapped(h.memCompPct, (f.mem.compressed / total) * 100);
  pushCapped(h.pressure, f.mem.pressure);
  pushCapped(h.gpuUtil, f.gpu.util);
  pushCapped(h.gpuMemPct, (f.gpu.memUsed / total) * 100);
}

// ---------- graphs ----------

const graphs = {};
function setupGraphs() {
  document.querySelectorAll('canvas.graph').forEach((c) => { graphs[c.dataset.graph] = { canvas: c, ctx: c.getContext('2d') }; });
}

function fitCanvas(c) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const w = Math.round(c.clientWidth * dpr), h = Math.round(c.clientHeight * dpr);
  if (c.width !== w || c.height !== h) { c.width = w; c.height = h; }
  return dpr;
}

function hexA(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  return `rgba(${(n >> 16) & 255},${(n >> 8) & 255},${n & 255},${a})`;
}

function drawGraph(key, series, frac) {
  const g = graphs[key];
  if (!g || !state.hist) return;
  const { canvas: c, ctx } = g;
  const dpr = fitCanvas(c);
  const w = c.width, h = c.height;
  if (!w || !h) return;
  const pad = 3 * dpr, top = 4 * dpr;
  const dx = w / (HIST - 1);
  const yOf = (v) => h - pad - (Math.max(0, Math.min(100, v)) / 100) * (h - pad - top);
  ctx.clearRect(0, 0, w, h);

  // Grid: quarter lines and one line per minute that scrolls with the data.
  ctx.lineWidth = 1;
  ctx.strokeStyle = 'rgba(95,227,255,0.07)';
  ctx.beginPath();
  for (const q of [25, 50, 75]) { const y = Math.round(yOf(q)) + 0.5; ctx.moveTo(0, y); ctx.lineTo(w, y); }
  const t = state.hist.t, n = t.length;
  for (let i = 0; i < n; i++) {
    if (Math.floor(t[i] / 60000) !== Math.floor((t[i - 1] ?? t[i]) / 60000)) {
      const x = Math.round(w - (n - 1 - i + frac) * dx) + 0.5;
      ctx.moveTo(x, top); ctx.lineTo(x, h);
    }
  }
  ctx.stroke();
  ctx.strokeStyle = 'rgba(95,227,255,0.16)';
  ctx.beginPath(); ctx.moveTo(0, h - 0.5); ctx.lineTo(w, h - 0.5); ctx.stroke();

  for (const s of series) {
    const d = s.data, m = d.length;
    if (m < 2) continue;
    const xs = (i) => w - (m - 1 - i + frac) * dx;
    ctx.beginPath();
    ctx.moveTo(xs(0), yOf(d[0]));
    for (let i = 1; i < m; i++) ctx.lineTo(xs(i), yOf(d[i]));
    ctx.lineTo(w, yOf(d[m - 1]));
    if (s.fill) {
      ctx.save();
      ctx.lineTo(w, h); ctx.lineTo(xs(0), h); ctx.closePath();
      const grad = ctx.createLinearGradient(0, top, 0, h);
      grad.addColorStop(0, hexA(s.color, s.fillAlpha ?? 0.3));
      grad.addColorStop(1, hexA(s.color, 0.02));
      ctx.fillStyle = grad;
      ctx.fill();
      ctx.restore();
      // Rebuild the line path (the fill closed it).
      ctx.beginPath();
      ctx.moveTo(xs(0), yOf(d[0]));
      for (let i = 1; i < m; i++) ctx.lineTo(xs(i), yOf(d[i]));
      ctx.lineTo(w, yOf(d[m - 1]));
    }
    ctx.setLineDash(s.dash ? s.dash.map((v) => v * dpr) : []);
    if (s.glow !== false) {
      ctx.strokeStyle = hexA(s.color, 0.22);
      ctx.lineWidth = 4 * dpr;
      ctx.stroke();
    }
    ctx.strokeStyle = s.alpha ? hexA(s.color, s.alpha) : s.color;
    ctx.lineWidth = (s.width ?? 1.4) * dpr;
    ctx.stroke();
    ctx.setLineDash([]);
  }

  // Now marker.
  ctx.fillStyle = hexA(COLORS.cpu, 0.5);
  ctx.fillRect(w - 1 * dpr, top, 1 * dpr, h - top);
  ctx.font = `${10 * dpr}px system-ui, -apple-system, sans-serif`;
  ctx.fillStyle = COLORS.dim;
  ctx.textBaseline = 'top';
  ctx.fillText('5 min', 3 * dpr, top);
}

function drawAll() {
  const h = state.hist;
  if (!h) return;
  const frac = Math.min(1, Math.max(0, (performance.now() - state.lastArrival) / 1000));
  drawGraph('cpu', [
    { data: h.cpu, color: COLORS.cpu, fill: true },
    { data: h.sys, color: COLORS.cpu, alpha: 0.55, width: 1, dash: [3, 3], glow: false },
  ], frac);
  drawGraph('mem', [
    { data: h.memUsedPct, color: COLORS.mem, fill: true, fillAlpha: 0.22 },
    { data: h.memCompPct, color: COLORS.mem, fill: true, fillAlpha: 0.35, alpha: 0.6, width: 1, glow: false },
    { data: h.pressure, color: COLORS.amber, width: 1.2, dash: [4, 3], alpha: 0.9, glow: false },
  ], frac);
  drawGraph('gpu', [
    { data: h.gpuUtil, color: COLORS.gpu, fill: true },
    { data: h.gpuMemPct, color: COLORS.gpu, alpha: 0.5, width: 1, dash: [2, 3], glow: false },
  ], frac);
}

let lastDraw = 0;
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
function loop(ts) {
  // About 30 frames a second is smooth enough and keeps the page's own cost low.
  if (ts - lastDraw > 32) { lastDraw = ts; drawAll(); }
  if (!reduceMotion.matches) requestAnimationFrame(loop);
}

// ---------- cores ----------

const coreTiles = [];
function buildCores(info) {
  const box = $('#clusters');
  box.innerHTML = '';
  coreTiles.length = 0;
  for (const cl of info.clusters) {
    const sec = document.createElement('div');
    sec.className = 'cluster';
    const label = cl.name.match(/cores?$/i) ? cl.name : `${cl.name} cores`;
    sec.innerHTML = `<h3>${esc(label)}<b>${cl.cores.length}</b> <span class="cl-avg"></span></h3><div class="core-grid"></div>`;
    const grid = sec.querySelector('.core-grid');
    for (const idx of cl.cores) {
      const tile = document.createElement('div');
      tile.className = 'core';
      tile.innerHTML = `<canvas></canvas><em>${idx}</em><span>0</span>`;
      grid.appendChild(tile);
      coreTiles[idx] = { canvas: tile.querySelector('canvas'), val: tile.querySelector('span'), tile };
    }
    cl.avgEl = sec.querySelector('.cl-avg');
    box.appendChild(sec);
  }
}

function drawCores() {
  const h = state.hist, info = state.info;
  if (!h || !info) return;
  for (let i = 0; i < coreTiles.length; i++) {
    const tile = coreTiles[i];
    if (!tile) continue;
    const d = h.cores[i] || [];
    const v = d.length ? d[d.length - 1] : 0;
    tile.val.textContent = v.toFixed(0);
    const c = tile.canvas, ctx = c.getContext('2d');
    const dpr = fitCanvas(c);
    const w = c.width, hh = c.height;
    ctx.clearRect(0, 0, w, hh);
    const pts = d.slice(-60);
    const dx = w / 59;
    const color = v > 90 ? COLORS.amber : COLORS.cpu;
    ctx.beginPath();
    pts.forEach((p, k) => {
      const x = w - (pts.length - 1 - k) * dx, y = hh - 1 - (p / 100) * (hh - 14 * dpr);
      k ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
    });
    ctx.lineTo(w, hh); ctx.lineTo(w - (pts.length - 1) * dx, hh); ctx.closePath();
    ctx.fillStyle = hexA(color, 0.28);
    ctx.fill();
    // Current level as a bright bar along the bottom.
    ctx.fillStyle = color;
    ctx.fillRect(0, hh - 2 * dpr, (w * v) / 100, 2 * dpr);
  }
  for (const cl of info.clusters) {
    const avg = cl.cores.reduce((s, i) => s + ((h.cores[i] || []).at(-1) || 0), 0) / cl.cores.length;
    cl.avgEl.textContent = `average ${avg.toFixed(0)}%`;
  }
}

// ---------- totals ----------

function readouts(el, items) {
  const html = items.map(([k, v, cls, title]) =>
    k === null ? `<div class="note">${esc(v)}</div>`
      : `<div class="${cls || ''}"${title ? ` title="${esc(title)}"` : ''}><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('');
  if (el._html !== html) { el.innerHTML = html; el._html = html; }
}

function topOf(metric) {
  const m = state.model;
  if (!m) return null;
  let best = null;
  for (const g of m.groups) if (!best || g[metric] > best[metric]) best = g;
  return best && best[metric] > 0 ? best : null;
}

function updateTotals(f) {
  const info = state.info;
  const cpuLevel = f.cpu.total > 97 ? 'crit' : f.cpu.total > 85 ? 'warn' : null;
  const coresBusy = (f.cpu.total / 100) * info.ncpu;
  setGauge('cpu', f.cpu.total, `${coresBusy.toFixed(1)} of ${info.ncpu} cores`, cpuLevel);
  const tc = topOf('cpu');
  readouts($('#cpu-read'), [
    ['User', `${f.cpu.user.toFixed(1)}%`],
    ['System', `${f.cpu.sys.toFixed(1)}%`],
    ...(tc ? [['Top', `${tc.title} ${fmtPct(tc.cpu)}%`, tc.cpu >= 90 ? 'warn' : '', 'Largest group by CPU (100% is one core)']] : []),
  ]);

  const m = f.mem;
  const usedPct = (m.used / m.total) * 100;
  const pLevel = m.level >= 4 ? 'crit' : m.level >= 2 ? 'warn' : null;
  setGauge('mem', usedPct, `${gbNum(m.used)} of ${(m.total / GB).toFixed(0)} GB`, pLevel);
  $('#mem-note').textContent = `pressure ${pressureName[m.level] || m.level}`;
  $('#mem-note').style.color = pLevel ? (pLevel === 'crit' ? 'var(--red)' : 'var(--amber)') : '';
  const tm = topOf('mem');
  readouts($('#mem-read'), [
    ['Apps', fmtBytes(m.app), '', 'Memory used by apps (anonymous memory)'],
    ['Wired', fmtBytes(m.wired), '', 'Memory that cannot be compressed or paged out, including GPU allocations'],
    ['Compressed', fmtBytes(m.compressed)],
    ['Cached files', fmtBytes(m.cached), '', 'Reclaimable file cache'],
    ['Swap', `${fmtBytes(m.swapUsed)} of ${fmtBytes(m.swapTotal)}`, m.swapTotal && m.swapUsed / m.swapTotal > 0.75 ? 'warn' : ''],
    ['Pressure', `${m.pressure.toFixed(0)}%`, pLevel || '', 'How hard macOS is working to find free memory (dashed amber line)'],
    ...(tm ? [['Top', `${tm.title} ${fmtBytes(tm.mem)}`]] : []),
  ]);
  const seg = [['app', m.app], ['wired', m.wired], ['comp', m.compressed], ['cached', m.cached]];
  const bar = $('#membar');
  if (!bar.children.length) bar.innerHTML = seg.map(([k]) => `<span class="${k}"></span>`).join('');
  seg.forEach(([, v], i) => { bar.children[i].style.flexBasis = `${(v / m.total) * 100}%`; });
  bar.title = 'Apps, wired, compressed and cached memory, left to right';

  const g = f.gpu;
  if (g.ok) {
    setGauge('gpu', g.util, `${fmtBytes(g.memUsed)} in use`, g.util > 90 ? 'warn' : null);
    const tg = topOf('gpu');
    readouts($('#gpu-read'), [
      ['Renderer', `${g.renderer.toFixed(0)}%`],
      ['Tiler', `${g.tiler.toFixed(0)}%`],
      ['GPU memory', `${fmtBytes(g.memUsed)} of ${fmtBytes(g.memAlloc)} allocated`, '', 'Shared system memory the GPU is using (dotted line, as a share of all RAM)'],
      ...(tg ? [['Top', `${tg.title} ${fmtPct(tg.gpu)}%`]] : []),
      [null, 'macOS reports GPU memory only as a total, not per process.'],
    ]);
  } else {
    setGauge('gpu', 0, 'not available', null);
    readouts($('#gpu-read'), [[null, 'The GPU statistics could not be read from the I/O registry.']]);
  }
  $('#clock').textContent = new Date(f.t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' });
}

// ---------- process model ----------

function groupPresentation(g, byId) {
  const parent = g.parent && byId.get(g.parent);
  const parentProject = parent ? lastSegment(parent.detail) : '';
  switch (g.kind) {
    case 'claude':
      return { tag: 'Claude Code', title: lastSegment(g.detail), detail: g.detail || '' };
    case 'task':
      return { tag: 'Run by Claude', title: g.label, detail: parentProject ? `from the session in ${parentProject}${g.detail ? `, in ${g.detail}` : ''}` : g.detail };
    case 'docker':
      return { tag: 'Docker', title: 'Docker Desktop', detail: g.detail };
    case 'app':
      return { tag: 'App', title: g.label, detail: g.detail };
    case 'system':
      return { tag: 'macOS', title: g.label, detail: g.detail };
    case 'monitor':
      return { tag: 'This monitor', title: 'jarvis-monitor', detail: 'samples once a second while a page is open' };
    default:
      return { tag: 'Command', title: g.label, detail: parentProject ? `started by the Claude session in ${parentProject}, in ${g.detail}` : g.detail };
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
    const p = { pid, cpu, mem, gpu, rss: rss ?? -1, name: m ? m[0] : `pid ${pid}`, exe: m ? m[1] : '', user: m ? m[2] : '', cmd: m ? m[3] : '', mine: m ? m[4] === 1 : false, group: g };
    procs.push(p);
    if (!g) continue;
    g.members.push(p);
    if (cpu >= 0) g.cpu += cpu; else g.cpuNA++;
    if (mem >= 0) g.mem += mem; else { g.memNA++; if (rss > 0) g.rss += rss; }
    g.gpu += gpu;
  }
  const live = groups.filter((g) => g.members.length);
  for (const g of live) Object.assign(g, groupPresentation(g, byId));
  return { groups: live, procs };
}

function smooth(key, v) {
  const prev = state.ema.get(key);
  const next = prev == null ? v : prev * 0.55 + v * 0.45;
  state.ema.set(key, next);
  return next;
}

function sortValue(x, key) {
  const v = x[key];
  return v < 0 ? -1 : v;
}

// Ties (most things sit at 0% GPU) fall back to the other measures, then the name.
const TIEBREAK = { cpu: ['mem', 'gpu'], mem: ['cpu', 'gpu'], gpu: ['cpu', 'mem'] };
function compare(a, b, key, nameKey) {
  const d = b._sort - a._sort;
  if (Math.abs(d) > 0.05) return d;
  for (const k of TIEBREAK[key]) { const e = sortValue(b, k) - sortValue(a, k); if (e) return e; }
  return a[nameKey].localeCompare(b[nameKey]);
}

function matches(p, q) {
  return p.name.toLowerCase().includes(q) || p.cmd.toLowerCase().includes(q) || String(p.pid) === q || p.exe.toLowerCase().includes(q);
}

// ---------- rendering the list ----------

const CHEV = '<svg class="chev" viewBox="0 0 10 10" aria-hidden="true"><path d="M3 1.5 L7 5 L3 8.5" fill="none" stroke="currentColor" stroke-width="1.4"/></svg>';

function makeRow(key, type) {
  const el = document.createElement('div');
  el.className = `row ${type}`;
  el.setAttribute('role', 'row');
  const expandable = type === 'group';
  el.innerHTML = `
    <${expandable ? 'button type="button"' : 'div'} class="nm" role="cell">
      ${expandable ? CHEV : ''}
      <span class="nm-text">
        <span class="nm-top"><span class="tag"></span><span class="nm-label"></span><span class="count"></span></span>
        <span class="nm-detail"></span>
      </span>
    </${expandable ? 'button' : 'div'}>
    <span class="num cpu" role="cell"><span class="v"></span><i class="meter"></i></span>
    <span class="num mem" role="cell"><span class="v"></span><i class="meter"></i></span>
    <span class="num gpu" role="cell"><span class="v"></span><i class="meter"></i></span>`;
  const q = (s) => el.querySelector(s);
  el._r = {
    nm: q('.nm'), tag: q('.tag'), label: q('.nm-label'), count: q('.count'), detail: q('.nm-detail'),
    cpu: q('.num.cpu'), mem: q('.num.mem'), gpu: q('.num.gpu'),
  };
  el._r.cpuV = el._r.cpu.querySelector('.v'); el._r.memV = el._r.mem.querySelector('.v'); el._r.gpuV = el._r.gpu.querySelector('.v');
  el._r.cpuB = el._r.cpu.querySelector('.meter'); el._r.memB = el._r.mem.querySelector('.meter'); el._r.gpuB = el._r.gpu.querySelector('.meter');
  el.dataset.key = key;
  return el;
}

function setText(node, text) { if (node.textContent !== text) node.textContent = text; }
function setAttr(node, name, val) { if (val == null || val === '') { if (node.hasAttribute(name)) node.removeAttribute(name); } else if (node.getAttribute(name) !== val) node.setAttribute(name, val); }

function fillNum(cell, vNode, bar, text, cls, frac, title) {
  setText(vNode, text);
  const want = `num ${cell.classList[1]}${cls ? ' ' + cls : ''}`;
  if (cell.className !== want) cell.className = want;
  bar.style.width = `${Math.max(0, Math.min(1, frac)) * 100}%`;
  setAttr(cell, 'title', title);
}

function pctCell(v, na) {
  if (v < 0 || na) return { text: 'n/a', cls: 'na' };
  return { text: fmtPct(v), cls: v === 0 ? 'zero' : '' };
}

function render() {
  const model = state.model;
  const box = $('#rows');
  if (!model) {
    if (!box.querySelector('.empty')) box.innerHTML = '<div class="empty">Waiting for the first process sample</div>';
    state.rows.clear();
    return;
  }
  const q = state.filter.trim().toLowerCase();
  const key = state.sort;
  const descs = [];
  let maxes = { cpu: 1, mem: 1, gpu: 1 };

  if (state.view === 'groups') {
    let groups = model.groups;
    const memberHits = new Map();
    if (q) {
      groups = groups.filter((g) => {
        const own = g.title.toLowerCase().includes(q) || (g.detail || '').toLowerCase().includes(q) || g.tag.toLowerCase().includes(q);
        const hits = g.members.filter((p) => matches(p, q));
        if (hits.length) memberHits.set(g.id, new Set(hits.map((p) => p.pid)));
        return own || hits.length;
      });
    }
    for (const g of groups) g._sort = smooth(`g:${g.id}:${key}`, sortValue(g, key));
    groups.sort((a, b) => compare(a, b, key, 'title'));
    for (const g of groups) { maxes.cpu = Math.max(maxes.cpu, g.cpu); maxes.mem = Math.max(maxes.mem, g.mem); maxes.gpu = Math.max(maxes.gpu, g.gpu); }
    // Show the groups that matter; the long tail of idle helpers is one click away.
    const groupLimit = q || state.expanded.has('*all') ? groups.length : 30;
    const hiddenGroups = groups.length - Math.min(groups.length, groupLimit);
    for (const g of groups.slice(0, groupLimit)) {
      descs.push({ key: `g:${g.id}`, type: 'group', g });
      const open = g.members.length > 1 && (state.expanded.has(g.id) || (q && memberHits.has(g.id) && !g.title.toLowerCase().includes(q)));
      g._open = open;
      if (open) {
        const ms = g.members.slice();
        for (const p of ms) p._sort = smooth(`p:${p.pid}:${key}`, sortValue(p, key));
        ms.sort((a, b) => compare(a, b, key, 'name'));
        const limit = state.expanded.has(`${g.id}:all`) ? ms.length : 40;
        for (const p of ms.slice(0, limit)) descs.push({ key: `m:${g.id}:${p.pid}`, type: 'member', p });
        if (ms.length > limit) descs.push({ key: `more:${g.id}`, type: 'more', g, hidden: ms.length - limit });
      }
    }
    if (hiddenGroups > 0) descs.push({ key: 'more:*', type: 'more', g: { id: '*' }, hidden: hiddenGroups, what: 'groups' });
    setText($('#count-label'), `${groups.length} groups, ${model.procs.length} processes`);
  } else {
    let procs = q ? model.procs.filter((p) => matches(p, q) || (p.group && p.group.title.toLowerCase().includes(q))) : model.procs;
    for (const p of procs) p._sort = smooth(`p:${p.pid}:${key}`, sortValue(p, key));
    procs = procs.slice().sort((a, b) => compare(a, b, key, 'name'));
    const shown = q ? procs : procs.slice(0, 200);
    for (const p of shown) { maxes.cpu = Math.max(maxes.cpu, p.cpu); maxes.mem = Math.max(maxes.mem, p.mem); maxes.gpu = Math.max(maxes.gpu, p.gpu); }
    for (const p of shown) descs.push({ key: `p:${p.pid}`, type: 'proc', p });
    setText($('#count-label'), shown.length < procs.length ? `Top ${shown.length} of ${procs.length} processes` : `${procs.length} processes`);
  }

  // Keyed reconciliation: reuse row elements so expansion state, hover and transitions survive.
  const seen = new Set();
  let i = 0;
  const empty = box.querySelector('.empty');
  if (empty) empty.remove();
  for (const d of descs) {
    seen.add(d.key);
    let el = state.rows.get(d.key);
    if (!el) {
      el = d.type === 'more' ? makeMore(d.key) : makeRow(d.key, d.type === 'group' ? 'group' : 'member');
      state.rows.set(d.key, el);
    }
    if (d.type === 'group') fillGroup(el, d.g, maxes);
    else if (d.type === 'more') { setText(el.querySelector('button'), `Show ${d.hidden} more ${d.what || 'processes'}`); el.dataset.group = d.g.id; }
    else fillProc(el, d.p, maxes, d.type === 'proc');
    if (box.children[i] !== el) box.insertBefore(el, box.children[i] || null);
    i++;
  }
  for (const [k, el] of state.rows) if (!seen.has(k)) { el.remove(); state.rows.delete(k); }
  if (!descs.length) box.insertAdjacentHTML('beforeend', `<div class="empty">Nothing matches “${esc(state.filter)}”</div>`);
}

function makeMore(key) {
  const el = document.createElement('div');
  el.className = 'row member more';
  el.innerHTML = '<button type="button" class="nm more-btn"></button>';
  el.dataset.key = key;
  return el;
}

function fillGroup(el, g, maxes) {
  const r = el._r;
  setText(r.tag, g.tag);
  r.tag.className = `tag ${g.kind}`;
  setText(r.label, g.title);
  setText(r.count, g.members.length > 1 ? `${g.members.length}` : `pid ${g.members[0].pid}`);
  setAttr(r.count, 'title', g.members.length > 1 ? `${g.members.length} processes` : null);
  setText(r.detail, g.detail || '');
  setAttr(r.detail, 'title', g.detail || null);
  const expandable = g.members.length > 1;
  setAttr(r.nm, 'aria-expanded', expandable ? String(!!g._open) : null);
  r.nm.disabled = !expandable;
  r.nm.style.cursor = expandable ? '' : 'default';
  const chev = r.nm.querySelector('.chev');
  if (chev) chev.style.visibility = expandable ? '' : 'hidden';
  r.nm.dataset.group = g.id;
  el.classList.toggle('self', g.kind === 'monitor');

  const allCpuNA = g.cpuNA === g.members.length;
  const c = pctCell(g.cpu, allCpuNA);
  fillNum(r.cpu, r.cpuV, r.cpuB, c.text, c.cls + (g.cpu >= 90 ? ' hot' : '') + (g.cpuNA && !allCpuNA ? ' partial' : ''), g.cpu / maxes.cpu,
    g.cpuNA ? `${g.cpuNA} of ${g.members.length} processes have no CPU reading yet (kernel_task is never readable)` : '100% is one full core');

  const allMemNA = g.memNA === g.members.length;
  const memTitle = g.memNA
    ? `${g.memNA} of ${g.members.length} processes are owned by other users; their memory footprint needs admin rights. Their resident size adds up to ${fmtBytes(g.rss)}.`
    : 'Physical footprint (Activity Monitor\'s Memory)';
  fillNum(r.mem, r.memV, r.memB, allMemNA ? 'n/a' : fmtBytes(g.mem), allMemNA ? 'na' : (g.memNA ? 'partial' : ''), g.mem / maxes.mem, memTitle);

  const gp = pctCell(g.gpu);
  fillNum(r.gpu, r.gpuV, r.gpuB, gp.text, gp.cls + (g.gpu >= 50 ? ' hot' : ''), g.gpu / maxes.gpu, 'Share of GPU time');
}

function fillProc(el, p, maxes, flat) {
  const r = el._r;
  const isSelf = state.info && p.pid === state.info.pid;
  setText(r.tag, isSelf ? 'This monitor' : (!p.mine ? p.user : ''));
  r.tag.className = isSelf ? 'tag monitor' : 'tag';
  r.tag.style.display = r.tag.textContent ? '' : 'none';
  setText(r.label, p.name);
  setText(r.count, `pid ${p.pid}`);
  r.count.className = 'pid';
  const detail = flat ? (p.group ? p.group.title : '') : (p.name !== p.exe && p.exe ? p.exe : '');
  setText(r.detail, detail);
  r.detail.style.display = detail ? '' : 'none';
  setAttr(r.nm, 'title', p.cmd || p.name);
  el.classList.toggle('self', !!isSelf);

  const c = pctCell(p.cpu);
  fillNum(r.cpu, r.cpuV, r.cpuB, c.text, c.cls + (p.cpu >= 90 ? ' hot' : ''), p.cpu / maxes.cpu,
    p.cpu < 0 ? (p.pid === 0 ? 'The kernel\'s CPU time is not readable without admin rights' : 'Not measured yet') : '100% is one full core');
  const memNA = p.mem < 0;
  fillNum(r.mem, r.memV, r.memB, memNA ? 'n/a' : fmtBytes(p.mem), memNA ? 'na' : '', memNA ? 0 : p.mem / maxes.mem,
    memNA ? `Owned by ${p.user}: footprint needs admin rights.${p.rss > 0 ? ` Resident size ${fmtBytes(p.rss)}.` : ''}` : 'Physical footprint');
  const gp = pctCell(p.gpu);
  fillNum(r.gpu, r.gpuV, r.gpuB, gp.text, gp.cls + (p.gpu >= 50 ? ' hot' : ''), p.gpu / maxes.gpu, '');
}

function updateFoot(f) {
  const info = state.info;
  const self = state.model && state.model.procs.find((p) => p.pid === info.pid);
  const selfText = self ? `This monitor is using <b>${fmtPct(self.cpu)}%</b> of one core and <b>${fmtBytes(self.mem)}</b>.` : '';
  const foot = `CPU: 100% is one full core; this Mac has ${info.ncpu}. Memory is the physical footprint, as in Activity Monitor; a <b>+</b> marks totals that leave out processes owned by other users, which need admin rights to read. ${selfText}`;
  const el = $('#foot');
  if (el._html !== foot) { el.innerHTML = foot; el._html = foot; }
}

// ---------- stream ----------

let es = null, watchdog = 0;

function setLink(st, text) {
  const l = $('#link');
  l.dataset.state = st;
  setText(l.querySelector('span'), text);
}

function onHello(e) {
  const d = JSON.parse(e.data);
  state.info = d.info;
  state.hist = histFromHello(d.history, d.info);
  state.meta = new Map(Object.entries(d.meta).map(([k, v]) => [Number(k), v]));
  const info = d.info;
  $('#host').textContent = info.host || 'This Mac';
  const clusterText = info.clusters.map((c) => `${c.cores.length} ${c.name.toLowerCase()}`).join(' + ');
  $('#chip').textContent = `${info.model}, ${info.ncpu} cores (${clusterText}), ${(info.memTotal / GB).toFixed(0)} GB, ${info.gpuCores}-core GPU`;
  $('#cpu-note').textContent = `${info.ncpu} cores`;
  $('#gpu-note').textContent = info.gpuCores ? `${info.gpuCores} cores` : '';
  buildCores(info);
  drawCores();
}

function onFrame(e) {
  const f = JSON.parse(e.data);
  if (!state.info) return;
  if (f.meta) for (const [k, v] of Object.entries(f.meta)) state.meta.set(Number(k), v);
  // The frame sent right after hello repeats the last history point; skip it.
  if (state.hist.t.at(-1) !== f.t) pushFrame(f);
  state.frame = f;
  state.lastArrival = performance.now();
  state.lastFrameAt = Date.now();
  state.model = buildModel(f) || state.model;
  updateTotals(f);
  drawCores();
  render();
  updateFoot(f);
  if (reduceMotion.matches) drawAll();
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

function startWatchdog() {
  clearInterval(watchdog);
  watchdog = setInterval(() => {
    const age = Date.now() - state.lastFrameAt;
    if (state.lastFrameAt && age > 4000) { setLink('lost', 'No data'); $('#offline').hidden = false; }
    if (age > 8000 && (!es || es.readyState === EventSource.CLOSED)) connect();
  }, 1000);
}

// ---------- controls ----------

function setupControls() {
  document.querySelectorAll('[data-view]').forEach((b) => b.addEventListener('click', () => {
    state.view = b.dataset.view;
    document.querySelectorAll('[data-view]').forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
    render();
  }));
  const sorts = document.querySelectorAll('[data-sort]');
  const markSort = () => sorts.forEach((b) => setAttr(b, 'aria-sort', b.dataset.sort === state.sort ? 'descending' : null));
  sorts.forEach((b) => b.addEventListener('click', () => {
    state.sort = b.dataset.sort;
    state.ema.clear();   // re-rank immediately on a new sort key
    markSort();
    render();
  }));
  markSort();
  $('#filter').addEventListener('input', (e) => { state.filter = e.target.value; render(); });
  $('#rows').addEventListener('click', (e) => {
    const more = e.target.closest('.more');
    if (more) { state.expanded.add(`${more.dataset.group}:all`); render(); return; }
    const btn = e.target.closest('button.nm');
    if (!btn || !btn.dataset.group) return;
    const id = btn.dataset.group;
    if (state.expanded.has(id)) state.expanded.delete(id); else state.expanded.add(id);
    render();
  });
  window.addEventListener('keydown', (e) => {
    if (e.key === '/' && document.activeElement !== $('#filter')) { e.preventDefault(); $('#filter').focus(); }
    if (e.key === 'Escape' && document.activeElement === $('#filter')) { $('#filter').value = ''; state.filter = ''; render(); $('#filter').blur(); }
  });
}

buildGauge($('[data-gauge="cpu"]'), 'cpu', 'CPU');
buildGauge($('[data-gauge="mem"]'), 'mem', 'Memory');
buildGauge($('[data-gauge="gpu"]'), 'gpu', 'GPU');
setupGraphs();
setupControls();
connect();
startWatchdog();
requestAnimationFrame(loop);
reduceMotion.addEventListener?.('change', () => { if (!reduceMotion.matches) requestAnimationFrame(loop); });
