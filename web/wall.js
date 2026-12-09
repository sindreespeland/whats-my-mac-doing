'use strict';

// The wallpaper page: the same live stream as the dashboard, drawn as one still scene.
// It redraws once a second when data arrives and never animates in between.

const HIST = 300;
const $ = (s) => document.querySelector(s);
const css = getComputedStyle(document.documentElement);
const C = Object.fromEntries(['cpu', 'mem', 'gpu', 'heat', 'amber', 'red', 'steel'].map((k) => [k, css.getPropertyValue(`--${k}`).trim()]));
const GB = 1024 ** 3;

const state = { info: null, hist: null, meta: new Map(), ema: new Map(), lastFrameAt: 0 };

// ---------- the instrument ----------

const RINGS = { cpu: 170, mem: 146, gpu: 122 };
const HEAT_R = 194;
const polar = (r, deg) => [200 + r * Math.cos((deg * Math.PI) / 180), 200 + r * Math.sin((deg * Math.PI) / 180)];
const arcPath = (r) => {
  const [sx, sy] = polar(r, 135), [ex, ey] = polar(r, 45);
  return `M${sx.toFixed(2)} ${sy.toFixed(2)} A${r} ${r} 0 1 1 ${ex.toFixed(2)} ${ey.toFixed(2)}`;
};
const arcLen = (r) => 2 * Math.PI * r * 0.75;
const arcs = {};

function buildRings() {
  let svg = '';
  // Temperature scale: ticks around the outside, 20–110 °C.
  for (let i = 0; i <= 90; i++) {
    const deg = 135 + (270 * i) / 90, major = i % 10 === 0;
    const [x1, y1] = polar(major ? 182 : 186, deg), [x2, y2] = polar(190, deg);
    svg += `<line class="tick${major ? ' major' : ''}" x1="${x1.toFixed(2)}" y1="${y1.toFixed(2)}" x2="${x2.toFixed(2)}" y2="${y2.toFixed(2)}" stroke-width="${major ? 1.2 : 0.7}"/>`;
  }
  const hl = arcLen(HEAT_R).toFixed(2);
  svg += `<path class="heat-arc" d="${arcPath(HEAT_R)}" stroke-width="2.4" stroke-dasharray="${hl}" stroke-dashoffset="${hl}"/>`;
  for (const [k, r] of Object.entries(RINGS)) {
    const len = arcLen(r).toFixed(2), d = arcPath(r);
    svg += `<path class="track" d="${d}" stroke="${C[k]}" stroke-width="13"/>`;
    svg += `<path class="glow ${k}" d="${d}" stroke="${C[k]}" stroke-width="22" stroke-dasharray="${len}" stroke-dashoffset="${len}"/>`;
    svg += `<path class="arc ${k}" d="${d}" stroke="${C[k]}" stroke-width="13" stroke-dasharray="${len}" stroke-dashoffset="${len}"/>`;
    const [lx, ly] = polar(r, 128);
    svg += `<text class="lbl" x="${lx.toFixed(1)}" y="${(ly + 3).toFixed(1)}" fill="${C[k]}" text-anchor="end">${k === 'mem' ? 'MEM' : k.toUpperCase()}</text>`;
  }
  $('#rings').innerHTML = svg;
  for (const k of Object.keys(RINGS)) arcs[k] = [...document.querySelectorAll(`#rings .${k}`)];
  arcs.heat = [document.querySelector('#rings .heat-arc')];
}

function setArc(key, pct, r) {
  const len = arcLen(r);
  const off = (len * (1 - Math.max(0, Math.min(100, pct)) / 100)).toFixed(2);
  for (const a of arcs[key]) a.style.strokeDashoffset = off;
}

/** Faint construction lines around the instrument, drawn once per screen size. */
function drawBackdrop() {
  const core = $('.core').getBoundingClientRect();
  const cx = core.left + core.width / 2, cy = core.top + core.height / 2, r0 = core.width / 2;
  const W = innerWidth, H = innerHeight;
  let s = '';
  for (const k of [1.18, 1.55, 2.1, 2.9, 4]) s += `<circle class="ring${k === 1.55 ? ' dash' : ''}" cx="${cx}" cy="${cy}" r="${r0 * k}"/>`;
  s += `<line class="axis" x1="0" y1="${cy}" x2="${W}" y2="${cy}"/><line class="axis" x1="${cx}" y1="0" x2="${cx}" y2="${H}"/>`;
  const step = r0 / 6;
  for (let x = cx + r0 * 1.18, i = 0; x < W; x += step, i++) s += `<line class="tick" x1="${x}" y1="${cy - (i % 5 ? 3 : 7)}" x2="${x}" y2="${cy + (i % 5 ? 3 : 7)}"/>`;
  for (let x = cx - r0 * 1.18, i = 0; x > 0; x -= step, i++) s += `<line class="tick" x1="${x}" y1="${cy - (i % 5 ? 3 : 7)}" x2="${x}" y2="${cy + (i % 5 ? 3 : 7)}"/>`;
  const bd = $('#backdrop');
  bd.setAttribute('viewBox', `0 0 ${W} ${H}`);
  bd.innerHTML = s;
}

// ---------- graphs ----------

function hexA(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  return `rgba(${(n >> 16) & 255},${(n >> 8) & 255},${n & 255},${a})`;
}

function spark(key, data, color) {
  const c = document.querySelector(`canvas[data-g="${key}"]`);
  const dpr = Math.min(devicePixelRatio || 1, 2);
  const w = Math.round(c.clientWidth * dpr), h = Math.round(c.clientHeight * dpr);
  if (c.width !== w || c.height !== h) { c.width = w; c.height = h; }
  const ctx = c.getContext('2d');
  ctx.clearRect(0, 0, w, h);
  ctx.strokeStyle = 'rgba(95,227,255,0.12)';
  ctx.lineWidth = 1;
  ctx.beginPath(); ctx.moveTo(0, h - 0.5); ctx.lineTo(w, h - 0.5); ctx.stroke();
  const m = data.length;
  if (m < 2) return;
  const dx = w / (HIST - 1), y = (v) => h - 2 * dpr - (Math.max(0, Math.min(100, v)) / 100) * (h - 4 * dpr);
  const trace = () => { ctx.beginPath(); data.forEach((v, i) => { const x = w - (m - 1 - i) * dx; i ? ctx.lineTo(x, y(v)) : ctx.moveTo(x, y(v)); }); };
  trace(); ctx.lineTo(w, h); ctx.lineTo(w - (m - 1) * dx, h); ctx.closePath();
  const g = ctx.createLinearGradient(0, 0, 0, h);
  g.addColorStop(0, hexA(color, 0.28)); g.addColorStop(1, hexA(color, 0.0));
  ctx.fillStyle = g; ctx.fill();
  trace(); ctx.strokeStyle = hexA(color, 0.25); ctx.lineWidth = 4 * dpr; ctx.stroke();
  ctx.strokeStyle = color; ctx.lineWidth = 1.3 * dpr; ctx.stroke();
}

function push(a, v) { a.push(v); if (a.length > HIST) a.splice(0, a.length - HIST); }

// ---------- busiest ----------

function groups(f) {
  const gs = f.groups.map(([id, kind, label, detail]) => ({ id, kind, label, detail, cpu: 0, mem: 0, gpu: 0, members: [] }));
  for (const [pid, cpu, mem, gpu, gi] of f.procs) {
    const g = gs[gi];
    if (!g) continue;
    const name = state.meta.get(pid)?.[0] || `pid ${pid}`;
    const p = { name, cpu: Math.max(0, cpu), mem: Math.max(0, mem), gpu };
    g.members.push(p);
    g.cpu += p.cpu; g.mem += p.mem; g.gpu += gpu;
  }
  return gs.filter((g) => g.members.length);
}

function title(g, key) {
  // Name the process itself when one member does most of the work ("llama serve", not "npm run dev").
  // Apps and Docker keep their own name: "Google Chrome", not "Google Chrome Helper (GPU)".
  const named = ['app', 'docker', 'system', 'monitor'].includes(g.kind);
  const top = g.members.reduce((a, b) => (b[key] > a[key] ? b : a), g.members[0]);
  if (!named && g.members.length > 1 && top[key] >= 0.7 * g[key]) return top.name;
  if (g.kind === 'claude') return `Claude · ${(g.detail.split('/').filter(Boolean).pop()) || 'home'}`;
  if (g.kind === 'docker') return 'Docker';
  if (g.kind === 'monitor') return 'This monitor';
  return g.label;
}

function updateBusy(f) {
  if (!f.procs) return;
  const ncpu = state.info.ncpu, total = f.mem.total;
  const next = new Map();
  const items = [];
  for (const g of groups(f)) {
    // Each group's biggest share of any one resource, smoothed over about five seconds.
    const shares = { cpu: g.cpu / ncpu, mem: (g.mem / total) * 100, gpu: g.gpu };
    for (const k of Object.keys(shares)) {
      const key = `${g.id}:${k}`, prev = state.ema.get(key);
      shares[k] = prev == null ? shares[k] : prev * 0.8 + shares[k] * 0.2;
      next.set(key, shares[k]);
    }
    const k = Object.keys(shares).reduce((a, b) => (shares[b] > shares[a] ? b : a));
    items.push({ name: title(g, k), k, v: shares[k] });
  }
  state.ema = next;
  items.sort((a, b) => b.v - a.v);
  const top = items.filter((x) => x.v >= 1).slice(0, 5);
  const label = { cpu: 'CPU', mem: 'Memory', gpu: 'GPU' };
  const html = top.length
    ? top.map((x) => `<li style="--c: var(--${x.k})"><span class="name">${esc(x.name)}</span><span class="what">${label[x.k]}<b>${x.v >= 10 ? x.v.toFixed(0) : x.v.toFixed(1)}%</b></span><span class="bar"><i style="transform: scaleX(${Math.min(1, x.v / 100).toFixed(3)})"></i></span></li>`).join('')
    : '<li class="empty">Nothing is working hard</li>';
  const ol = $('#busy');
  if (ol._html !== html) { ol.innerHTML = html; ol._html = html; }
}

function esc(s) { return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c])); }

// ---------- frames ----------

function onHello(e) {
  const d = JSON.parse(e.data);
  state.info = d.info;
  const h = d.history, total = d.info.memTotal || 1;
  state.hist = {
    t: h.t.slice(-HIST), cpu: h.cpu.slice(-HIST), gpu: h.gpuUtil.slice(-HIST),
    mem: h.memUsed.slice(-HIST).map((b) => (b / total) * 100),
  };
  state.meta = new Map(Object.entries(d.meta).map(([k, v]) => [Number(k), v]));
  $('#host').textContent = d.info.host || '';
}

function onFrame(e) {
  const f = JSON.parse(e.data);
  if (!state.info) return;
  if (f.meta) for (const [k, v] of Object.entries(f.meta)) state.meta.set(Number(k), v);
  const h = state.hist;
  if (h.t.at(-1) !== f.t) {
    push(h.t, f.t); push(h.cpu, f.cpu.total); push(h.gpu, f.gpu.util); push(h.mem, (f.mem.used / f.mem.total) * 100);
  }
  state.lastFrameAt = Date.now();
  document.body.classList.remove('offline');

  const memPct = (f.mem.used / f.mem.total) * 100;
  setArc('cpu', f.cpu.total, RINGS.cpu);
  setArc('mem', memPct, RINGS.mem);
  setArc('gpu', f.gpu.util, RINGS.gpu);
  $('#v-cpu').textContent = f.cpu.total.toFixed(0);
  $('#v-mem').textContent = memPct.toFixed(0);
  $('#v-gpu').textContent = f.gpu.util.toFixed(0);
  $('#v-mem').closest('.read').classList.toggle('warn', f.mem.level >= 2);
  spark('cpu', h.cpu, C.cpu);
  spark('mem', h.mem, C.mem);
  spark('gpu', h.gpu, C.gpu);

  const heat = f.heat;
  const v = $('#verdict');
  if (heat && heat.ok) {
    const t = heat.hottest;
    $('#temp').textContent = t.toFixed(0);
    setArc('heat', ((t - 20) / 90) * 100, HEAT_R);
    let text = 'Normal', cls = '';
    if (heat.state >= 2) { text = 'Hot, slowing down'; cls = 'crit'; }
    else if (heat.state === 1) { text = 'Warm, cooling harder'; cls = 'warn'; }
    else if (t >= 95) { text = 'Hot, within limits'; cls = 'warn'; }
    v.textContent = text;
    v.className = `verdict ${cls}`;
    arcs.heat[0].style.stroke = cls === 'crit' ? C.red : cls === 'warn' ? C.amber : '';
  } else {
    $('#temp').textContent = '--';
    v.textContent = 'No temperature reading';
    v.className = 'verdict off';
  }
  updateBusy(f);
}

let es;
function connect() {
  es = new EventSource('/events');
  es.addEventListener('hello', onHello);
  es.addEventListener('frame', onFrame);
}

setInterval(() => {
  if (state.lastFrameAt && Date.now() - state.lastFrameAt > 5000) {
    document.body.classList.add('offline');
    const v = $('#verdict');
    v.textContent = 'Collector not running';
    v.className = 'verdict off';
  }
}, 2000);

// Pick up design changes by itself: reload when the page's files change on disk.
let version = null;
setInterval(async () => {
  try {
    const r = await fetch('/api/version', { cache: 'no-store' });
    const v = await r.text();
    if (version && v !== version) location.reload();
    version = v;
  } catch { /* collector restarting; try again next time */ }
}, 15000);

buildRings();
drawBackdrop();
addEventListener('resize', drawBackdrop);
connect();
