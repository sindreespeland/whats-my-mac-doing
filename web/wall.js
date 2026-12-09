'use strict';
// The live wallpaper ("Moons"). The wallpaper app opens /wall?t=&r=&b=&l= with the menu bar and
// Dock sizes in points, and calls setInsets() when they change, so nothing hides behind them.

const HIST = 300, STEP_MS = 10000;
const $ = (s) => document.querySelector(s);
const q = new URLSearchParams(location.search);
function setInsets(t, r, b, l) {
  [['top', t], ['right', r], ['bottom', b], ['left', l]].forEach(([k, v]) =>
    document.documentElement.style.setProperty(`--inset-${k}`, `${Math.max(0, +v || 0)}px`));
}
window.setInsets = setInsets;
setInsets(q.get('t'), q.get('r'), q.get('b'), q.get('l'));

const css = getComputedStyle(document.documentElement);
const C = Object.fromEntries(['cpu', 'mem', 'gpu', 'heat', 'amber'].map((k) => [k, css.getPropertyValue(`--${k}`).trim()]));
const KEYS = ['cpu', 'mem', 'gpu', 'heat'];
const LABEL = { cpu: 'CPU', mem: 'MEMORY', gpu: 'GPU', heat: 'CHIP' };
const CAP = { cpu: 'MOST CPU', mem: 'MOST MEMORY', gpu: 'MOST GPU', heat: 'HEATING IT MOST' };
const state = { info: null, meta: new Map(), ema: new Map(), hist: { cpu: [], mem: [], gpu: [], heat: [] }, f: null, focus: 0, lastFrameAt: 0 };

const polar = (cx, r, deg) => [cx + r * Math.cos((deg * Math.PI) / 180), cx + r * Math.sin((deg * Math.PI) / 180)];
const arc = (cx, r) => { const [sx, sy] = polar(cx, r, 135), [ex, ey] = polar(cx, r, 45); return `M${sx} ${sy} A${r} ${r} 0 1 1 ${ex} ${ey}`; };
const len = (r) => 2 * Math.PI * r * 0.75;
const tempPct = (t) => ((t - 20) / 90) * 100;

// ---------- Moons ----------
function buildMoons() {
  $('#moon-row').innerHTML = KEYS.map((k) => {
    const L = len(44).toFixed(1);
    return `<div class="moon" data-k="${k}" style="--c: var(--${k})"><svg viewBox="0 0 100 100">` +
      `<path class="track" d="${arc(50, 44)}" stroke="${C[k]}" stroke-width="2.5"/>` +
      `<path class="halo" d="${arc(50, 44)}" stroke="${C[k]}" stroke-width="9" stroke-dasharray="${L}" stroke-dashoffset="${L}"/>` +
      `<path class="arc" d="${arc(50, 44)}" stroke="${C[k]}" stroke-width="2.5" stroke-dasharray="${L}" stroke-dashoffset="${L}"/>` +
      `</svg><div class="mv"><b><span class="num">--</span><small>${k === 'heat' ? '°' : '%'}</small></b><span>${LABEL[k]}</span></div></div>`;
  }).join('');
}

function setArc(g, pct, r) {
  const L = len(r), off = (L * (1 - Math.max(0, Math.min(100, pct)) / 100)).toFixed(1);
  g.querySelectorAll('.arc, .halo').forEach((a) => { a.style.strokeDashoffset = off; });
}

// ---------- ranking ----------
function ranked(f, key) {
  const ncpu = state.info.ncpu, total = f.mem.total;
  const gs = f.groups.map(([id, kind, label, detail]) => ({ id, kind, label, detail, cpu: 0, mem: 0, gpu: 0, members: [] }));
  for (const [pid, cpu, mem, gpu, gi] of f.procs || []) {
    const g = gs[gi]; if (!g) continue;
    const p = { name: state.meta.get(pid)?.[0] || `pid ${pid}`, cpu: Math.max(0, cpu), mem: Math.max(0, mem), gpu };
    g.members.push(p); g.cpu += p.cpu; g.mem += p.mem; g.gpu += gpu;
  }
  const out = [];
  for (const g of gs) {
    if (!g.members.length) continue;
    const share = { cpu: g.cpu / ncpu, mem: (g.mem / total) * 100, gpu: g.gpu };
    share.heat = share.cpu + share.gpu;
    const k = `${g.id}:${key}`, prev = state.ema.get(k);
    const v = prev == null ? share[key] : prev * 0.6 + share[key] * 0.4;
    state.ema.set(k, v);
    const metric = key === 'heat' ? (g.gpu > g.cpu / ncpu ? 'gpu' : 'cpu') : key;
    const named = ['app', 'docker', 'system', 'monitor'].includes(g.kind);
    const top = g.members.reduce((a, b) => (b[metric] > a[metric] ? b : a), g.members[0]);
    let name = !named && g.members.length > 1 && top[metric] >= 0.7 * g[metric] ? top.name
      : g.kind === 'claude' ? `Claude · ${g.detail.split('/').filter(Boolean).pop() || 'home'}`
      : g.kind === 'docker' ? 'Docker' : g.kind === 'monitor' ? 'This monitor' : g.label;
    out.push({ name, v, mem: g.mem });
  }
  return out.sort((a, b) => b.v - a.v);
}

function fmtV(key, x) {
  if (key === 'mem') return x.mem >= 1024 ** 3 ? `${(x.mem / 1024 ** 3).toFixed(1)} GB` : `${Math.round(x.mem / 1024 ** 2)} MB`;
  return `${x.v >= 10 ? x.v.toFixed(0) : x.v.toFixed(1)}%`;
}

function listHTML(key, n) {
  const items = ranked(state.f, key).filter((x) => x.v >= 0.1).slice(0, n);
  return items.map((x) => `<li><span class="n">${esc(x.name)}</span><span class="v">${fmtV(key, x)}</span></li>`).join('');
}
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

function values(f) {
  return { cpu: f.cpu.total, mem: (f.mem.used / f.mem.total) * 100, gpu: f.gpu.util, heat: f.heat?.ok ? f.heat.hottest : 0 };
}

// ---------- draw ----------
function draw() {
  const f = state.f; if (!f || !state.info) return;
  const key = KEYS[state.focus], v = values(f);
  document.documentElement.style.setProperty('--c', `var(--${key})`);
  for (const k of KEYS) {
    const m = document.querySelector(`.moon[data-k="${k}"]`);
    setArc(m, k === 'heat' ? tempPct(v.heat) : v[k], 44);
    m.classList.toggle('on', k === key);
    m.querySelector('.num').textContent = v[k].toFixed(0);
  }
  $('#moon-cap').textContent = CAP[key];
  $('#m-top').innerHTML = listHTML(key, 5);
  spark($('#moon-graph'), key === 'heat' ? state.hist.heat.map(tempPct) : state.hist[key], C[key]);
}

function spark(c, data, color) {
  const dpr = Math.min(devicePixelRatio || 1, 2), w = Math.round(c.clientWidth * dpr), h = Math.round(c.clientHeight * dpr);
  if (c.width !== w || c.height !== h) { c.width = w; c.height = h; }
  const ctx = c.getContext('2d'); ctx.clearRect(0, 0, w, h);
  const m = data.length; if (m < 2) return;
  const dx = w / (HIST - 1), y = (v) => h - 2 * dpr - (Math.max(0, Math.min(100, v)) / 100) * (h - 4 * dpr);
  ctx.beginPath(); data.forEach((v, i) => { const x = w - (m - 1 - i) * dx; i ? ctx.lineTo(x, y(v)) : ctx.moveTo(x, y(v)); });
  const g = ctx.createLinearGradient(0, 0, w, 0); g.addColorStop(0, 'rgba(0,0,0,0)'); g.addColorStop(0.25, color); g.addColorStop(1, color);
  ctx.strokeStyle = g; ctx.lineWidth = 1.4 * dpr; ctx.stroke();
}

// ---------- stream ----------
const es = new EventSource('/events');
es.addEventListener('hello', (e) => {
  const d = JSON.parse(e.data); state.info = d.info;
  state.meta = new Map(Object.entries(d.meta).map(([k, v]) => [Number(k), v]));
  const h = d.history, total = d.info.memTotal;
  state.hist = { cpu: h.cpu.slice(-HIST), gpu: h.gpuUtil.slice(-HIST), mem: h.memUsed.slice(-HIST).map((b) => (b / total) * 100), heat: (h.temp || []).slice(-HIST) };
});
es.addEventListener('frame', (e) => {
  const f = JSON.parse(e.data); if (!state.info) return;
  if (f.meta) for (const [k, v] of Object.entries(f.meta)) state.meta.set(Number(k), v);
  const v = values(f);
  for (const k of KEYS) { state.hist[k].push(v[k]); if (state.hist[k].length > HIST) state.hist[k].shift(); }
  state.f = f; state.lastFrameAt = Date.now(); document.body.classList.remove('offline'); draw();
});
setInterval(() => { if (!document.hidden) { state.focus = (state.focus + 1) % KEYS.length; draw(); } }, STEP_MS);

// No data for a while: dim and say so. EventSource reconnects by itself.
setInterval(() => {
  if (state.lastFrameAt && Date.now() - state.lastFrameAt > 5000) {
    document.body.classList.add('offline');
    $('#moon-cap').textContent = 'COLLECTOR NOT RUNNING';
  }
}, 2000);

// Pick up design changes by itself: reload when the page's files change on disk.
let version = null;
setInterval(async () => {
  try {
    const v = await (await fetch('/api/version', { cache: 'no-store' })).text();
    if (version && v !== version) location.reload();
    version = v;
  } catch { /* collector restarting */ }
}, 15000);

buildMoons();
