// MacStats dashboard: polls /api/stats every second and renders everything with plain SVG.
"use strict";

const $ = (id) => document.getElementById(id);
const HISTORY = 300;           // samples kept (5 min at 1 Hz)
const history = [];
let info = {};

// ------------------------------------------------------------------ format
const fmt = {
  pct: (v) => (v == null ? "–" : `${Math.round(v)}%`),
  temp: (v) => (v == null ? "–" : `${v.toFixed(0)}°C`),
  rpm: (v) => (v == null ? "–" : `${Math.round(v).toLocaleString()} rpm`),
  watts: (v) => (v == null ? "–" : `${v.toFixed(1)} W`),
  bytes(v, digits = 1) {
    if (v == null) return "–";
    const u = ["B", "KB", "MB", "GB", "TB"];
    let i = 0;
    while (Math.abs(v) >= 1000 && i < u.length - 1) { v /= 1000; i++; }
    return `${v.toFixed(i === 0 ? 0 : digits)} ${u[i]}`;
  },
  rate: (v) => (v == null ? "–" : `${fmt.bytes(v)}/s`),
  gib: (v) => (v == null ? "–" : `${(v / 2 ** 30).toFixed(1)} GB`),
  dur(sec) {
    const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
    return d ? `${d}d ${h}h` : h ? `${h}h ${m}m` : `${m}m`;
  },
  mins: (m) => (m == null ? null : `${Math.floor(m / 60)}:${String(m % 60).padStart(2, "0")}`),
  time: (t) => new Date(t).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" }),
};
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

// ------------------------------------------------------------------ tooltip
const tip = $("tooltip");
function showTip(html, x, y) {
  tip.innerHTML = html;
  tip.hidden = false;
  const r = tip.getBoundingClientRect();
  const left = x + 14 + r.width > innerWidth ? x - r.width - 14 : x + 14;
  tip.style.left = `${left}px`;
  tip.style.top = `${Math.max(4, y - r.height - 10)}px`;
}
const hideTip = () => (tip.hidden = true);

// ------------------------------------------------------------------ line chart
// One measure per chart (never two y-scales). series: [{key, label, color}]
function lineChart(el, { series, max, format, minMax = 1 }) {
  let W = 600, H = 170; const padL = 44, padR = 8, padT = 6, padB = 18;
  el.innerHTML = "";
  if (series.length > 1) {
    const lg = document.createElement("div");
    lg.className = "legend";
    lg.innerHTML = series.map((s) => `<span><i style="background:var(${s.color})"></i>${esc(s.label)}</span>`).join("");
    el.appendChild(lg);
  }
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  el.appendChild(svg);

  const state = { data: [], yMax: max || minMax };
  const x = (i, n) => padL + (W - padL - padR) * (n <= 1 ? 1 : (i + (HISTORY - n)) / (HISTORY - 1));
  const y = (v) => padT + (H - padT - padB) * (1 - Math.min(v, state.yMax) / state.yMax);

  function niceMax(v) {
    if (max) return max;
    v = Math.max(v, minMax);
    const p = 10 ** Math.floor(Math.log10(v));
    for (const m of [1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10]) if (m * p >= v * 1.05) return m * p;
    return 10 * p;
  }

  function draw(data) {
    state.data = data;
    W = Math.max(200, el.clientWidth); H = Math.max(100, el.clientHeight);
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    const n = data.length;
    let peak = 0;
    for (const d of data) for (const s of series) if (d[s.key] != null) peak = Math.max(peak, d[s.key]);
    state.yMax = niceMax(peak);

    let out = '<g class="axis">';
    for (let i = 0; i <= 2; i++) {
      const v = (state.yMax * i) / 2, yy = y(v);
      out += `<line x1="${padL}" x2="${W - padR}" y1="${yy}" y2="${yy}" vector-effect="non-scaling-stroke"/>`;
      out += `<text x="${padL - 6}" y="${yy + 3}" text-anchor="end">${esc(format(v, true))}</text>`;
    }
    out += `<text x="${padL}" y="${H - 3}">−5 min</text><text x="${W - padR}" y="${H - 3}" text-anchor="end">now</text></g>`;
    for (const s of series) {
      let d = "", pen = false;
      data.forEach((p, i) => {
        const v = p[s.key];
        if (v == null) { pen = false; return; }
        d += `${pen ? "L" : "M"}${x(i, n).toFixed(1)},${y(v).toFixed(1)}`;
        pen = true;
      });
      out += `<path d="${d}" fill="none" stroke="var(${s.color})" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" vector-effect="non-scaling-stroke"/>`;
    }
    out += `<g class="hover" visibility="hidden"><line class="xh" y1="${padT}" y2="${H - padB}" stroke="var(--text-secondary)" stroke-dasharray="3 3" vector-effect="non-scaling-stroke"/></g>`;
    out += `<rect x="${padL}" y="0" width="${W - padL - padR}" height="${H}" fill="transparent"/>`;
    svg.innerHTML = out;
    if (state.hoverX != null) hover(state.hoverX, state.hoverY);
  }

  function hover(cx, cy) {
    state.hoverX = cx; state.hoverY = cy;
    const n = state.data.length;
    if (!n) return;
    const r = svg.getBoundingClientRect();
    const vx = ((cx - r.left) / r.width) * W;
    let best = 0, bestD = Infinity;
    for (let i = 0; i < n; i++) { const dd = Math.abs(x(i, n) - vx); if (dd < bestD) { bestD = dd; best = i; } }
    const p = state.data[best];
    const g = svg.querySelector(".hover");
    const px = x(best, n);
    g.setAttribute("visibility", "visible");
    g.querySelector(".xh").setAttribute("x1", px);
    g.querySelector(".xh").setAttribute("x2", px);
    g.querySelectorAll("circle").forEach((c) => c.remove());
    let html = `<div class="t">${fmt.time(p.time)}</div>`;
    for (const s of series) {
      const v = p[s.key];
      html += `<div><i style="background:var(${s.color})"></i>${esc(s.label)} <b>${esc(format(v))}</b></div>`;
      if (v == null) continue;
      const c = document.createElementNS("http://www.w3.org/2000/svg", "circle");
      Object.entries({ cx: px, cy: y(v), r: 4, fill: `var(${s.color})`, stroke: "var(--surface-1)", "stroke-width": 2 })
        .forEach(([k, val]) => c.setAttribute(k, val));
      g.appendChild(c);
    }
    showTip(html, cx, cy);
  }

  svg.addEventListener("mousemove", (e) => hover(e.clientX, e.clientY));
  svg.addEventListener("mouseleave", () => {
    state.hoverX = null;
    svg.querySelector(".hover")?.setAttribute("visibility", "hidden");
    hideTip();
  });
  return { draw };
}

const charts = {
  usage: lineChart($("chart-usage"), {
    series: [{ key: "cpu", label: "CPU", color: "--series-1" }, { key: "gpu", label: "GPU", color: "--series-2" }],
    max: 100, format: (v) => fmt.pct(v),
  }),
  temp: lineChart($("chart-temp"), {
    series: [{ key: "cpuTemp", label: "CPU", color: "--series-1" }, { key: "gpuTemp", label: "GPU", color: "--series-2" }],
    format: (v) => fmt.temp(v), minMax: 60,
  }),
  power: lineChart($("chart-power"), {
    series: [{ key: "power", label: "System", color: "--series-1" }],
    format: (v, axis) => (axis ? `${Math.round(v)} W` : fmt.watts(v)), minMax: 10,
  }),
  fan: lineChart($("chart-fan"), {
    series: [{ key: "fan", label: "Fan", color: "--series-1" }],
    format: (v, axis) => (v == null ? "–" : axis ? `${(v / 1000).toFixed(v % 1000 ? 1 : 0)}k` : fmt.rpm(v)), minMax: 2000,
  }),
  net: lineChart($("chart-net"), {
    series: [{ key: "netIn", label: "Download", color: "--series-1" }, { key: "netOut", label: "Upload", color: "--series-2" }],
    format: (v, axis) => (axis ? fmt.bytes(v, 0) : fmt.rate(v)), minMax: 100e3,
  }),
  disk: lineChart($("chart-disk"), {
    series: [{ key: "diskRead", label: "Read", color: "--series-1" }, { key: "diskWrite", label: "Write", color: "--series-2" }],
    format: (v, axis) => (axis ? fmt.bytes(v, 0) : fmt.rate(v)), minMax: 1e6,
  }),
};

// ------------------------------------------------------------------ tiles
const TILES = [
  { id: "cpu", label: "CPU", key: "cpu", max: 100, value: (s) => [Math.round(s.cpu.usage), "%"], note: (s) => `load ${s.cpu.loadAvg?.[0] ?? "–"}` },
  { id: "gpu", label: "GPU", key: "gpu", max: 100, value: (s) => [s.gpu.usage ?? "–", "%"], note: (s) => s.gpu.cores ? `${s.gpu.cores}-core` : "" },
  { id: "mem", label: "Memory", key: "mem", max: 100, value: (s) => [Math.round((s.memory.used / s.memory.total) * 100), "%"], note: (s) => `${fmt.gib(s.memory.used)} of ${fmt.gib(s.memory.total)}` },
  { id: "ctemp", label: "CPU temp", key: "cpuTemp", value: (s) => [s.thermals?.groups?.cpu?.max?.toFixed(0) ?? "–", "°C"], note: (s) => s.thermals?.groups?.cpu ? `avg ${s.thermals.groups.cpu.avg.toFixed(0)}°C` : "no sensor" },
  { id: "gtemp", label: "GPU temp", key: "gpuTemp", value: (s) => [s.thermals?.groups?.gpu?.max?.toFixed(0) ?? "–", "°C"], note: (s) => s.thermals?.groups?.gpu ? `avg ${s.thermals.groups.gpu.avg.toFixed(0)}°C` : "no sensor" },
  { id: "fan", label: "Fans", key: "fan", value: (s) => s.fans?.length ? [Math.round(Math.max(...s.fans.map((f) => f.rpm || 0))).toLocaleString(), "rpm"] : ["–", ""], note: (s) => !s.fans?.length ? "fanless" : s.fans.every((f) => !f.rpm) ? "idle (off)" : `${s.fans.length} fans` },
  { id: "power", label: "Power", key: "power", value: (s) => [s.power?.system?.toFixed(1) ?? "–", "W"], note: () => "whole system" },
];

function initTiles() {
  $("tiles").innerHTML = TILES.map((t) => `
    <div class="tile" id="tile-${t.id}">
      <div class="label">${t.label}</div>
      <div class="value">–</div>
      <div class="note"></div>
      <svg viewBox="0 0 100 28" preserveAspectRatio="none"><path fill="none" stroke="var(--series-1)" stroke-width="2" vector-effect="non-scaling-stroke"/></svg>
    </div>`).join("");
}

function sparkPath(key, max) {
  const pts = history.slice(-60).map((h) => h[key]);
  const vals = pts.filter((v) => v != null);
  if (vals.length < 2) return "";
  const lo = max ? 0 : Math.min(...vals) * 0.95, hi = max || Math.max(...vals, lo + 1) * 1.05;
  let d = "", pen = false;
  pts.forEach((v, i) => {
    if (v == null) { pen = false; return; }
    const x = (i / 59) * 100 + (60 - pts.length) * (100 / 59);
    const y = 26 - ((v - lo) / (hi - lo)) * 24;
    d += `${pen ? "L" : "M"}${x.toFixed(1)},${y.toFixed(1)}`;
    pen = true;
  });
  return d;
}

function renderTiles(s) {
  for (const t of TILES) {
    const el = $(`tile-${t.id}`);
    let v = ["–", ""], note = "";
    try { v = t.value(s); note = t.note(s); } catch { /* sensor missing */ }
    el.querySelector(".value").innerHTML = `${esc(v[0])}<small>${esc(v[1])}</small>`;
    el.querySelector(".note").textContent = note;
    el.querySelector("path").setAttribute("d", sparkPath(t.key, t.max));
  }
}

// ------------------------------------------------------------------ details
const STATUS = {
  nominal: ["good", "Thermals nominal"], fair: ["warning", "Thermals fair"],
  serious: ["serious", "Thermals serious"], critical: ["critical", "Thermals critical"],
  normal: ["good", "normal"], warning: ["warning", "warning"],
};
const badge = (state) => {
  const [c, label] = STATUS[state] || ["warning", state];
  const icon = c === "good" ? "✓" : "!";
  return `<span class="sw" style="background:var(--${c})"></span>${icon} ${esc(label)}`;
};

function renderCores(cpu) {
  const cores = cpu.cores || [];
  const el = $("cores");
  if (el.children.length !== cores.length) {
    el.innerHTML = cores.map((c) => `<div class="core ${c.type}"><div class="col"><span></span></div><div>${c.type}${c.id}</div></div>`).join("");
    if (!$("core-legend")) {
      el.insertAdjacentHTML("afterend", `<div class="core-legend" id="core-legend">
        <span><i style="background:var(--series-1)"></i>Performance (${info.pCores ?? "?"})</span>
        <span><i style="background:var(--core-e)"></i>Efficiency (${info.eCores ?? "?"})</span></div>`);
    }
  }
  cores.forEach((c, i) => {
    const node = el.children[i];
    node.querySelector("span").style.height = `${Math.max(2, c.usage)}%`;
    node.title = `Core ${c.id} (${c.type === "P" ? "performance" : "efficiency"}): ${Math.round(c.usage)}%`;
  });
  $("core-summary").textContent = `user ${fmt.pct(cpu.user)} · system ${fmt.pct(cpu.system)} · load ${cpu.loadAvg.join(" / ")}`;
}

function stackBar(parts, total) {
  return `<div class="bar" style="height:14px">${parts.map((p) =>
    `<span style="width:${(p.v / total) * 100}%;background:var(${p.color})" title="${esc(p.label)}: ${esc(fmt.gib(p.v))}"></span>`).join("")}</div>
    <div class="stack-legend">${parts.map((p) =>
      `<i style="background:var(${p.color})"></i><span class="l">${esc(p.label)}</span><span class="v">${fmt.gib(p.v)}</span>`).join("")}</div>`;
}

function renderMemory(m) {
  $("mem-summary").innerHTML = `pressure ${badge(m.pressure)}`;
  $("memory").innerHTML = stackBar([
    { label: "App memory", v: m.app, color: "--series-1" },
    { label: "Wired", v: m.wired, color: "--series-2" },
    { label: "Compressed", v: m.compressed, color: "--core-e" },
  ], m.total) + `<dl class="kv" style="margin-top:12px">
    <dt>Used</dt><dd>${fmt.gib(m.used)} of ${fmt.gib(m.total)}</dd>
    <dt>Cached files</dt><dd>${fmt.gib(m.cached)}</dd>
    <dt>Swap used</dt><dd>${fmt.gib(m.swapUsed)} of ${fmt.gib(m.swapTotal)}</dd></dl>`;
}

function kv(rows) {
  return rows.filter((r) => r[1] != null && r[1] !== "").map(([k, v]) => `<dt>${esc(k)}</dt><dd>${v}</dd>`).join("");
}

function renderBattery(s) {
  const b = s.battery || {}, p = s.power || {};
  const temp = s.thermals?.groups?.battery?.max ?? b.temperature;
  if (!b.present) {
    $("battery").innerHTML = kv([["Battery", "none (desktop Mac)"], ["System power", fmt.watts(p.system)]]);
    return;
  }
  const state = b.charging ? "Charging" : b.externalConnected ? "Plugged in, not charging" : "On battery";
  const eta = b.charging ? fmt.mins(b.minutesToFull) : fmt.mins(b.minutesToEmpty);
  $("battery").innerHTML = `<dt>Charge</dt><dd>${b.percent}%</dd>
    <dd style="grid-column:1/-1"><div class="bar"><span style="width:${b.percent}%;background:var(--${b.percent <= 10 ? "critical" : b.percent <= 20 ? "warning" : "good"})"></span></div></dd>` +
    kv([
      ["Status", esc(state)],
      [b.charging ? "Time to full" : "Time remaining", eta && eta !== "0:00" ? eta : null],
      ["Battery flow", b.watts != null ? `${b.watts > 0 ? "+" : ""}${b.watts.toFixed(1)} W` : null],
      ["System power", fmt.watts(p.system)],
      ["Charger", b.adapterWatts ? `${b.adapterWatts} W` : null],
      ["Health", b.health != null ? `${b.health.toFixed(0)}%` : null],
      ["Cycle count", b.cycleCount],
      ["Temperature", temp != null ? fmt.temp(temp) : null],
    ]);
}

function renderThermals(s) {
  const g = s.thermals?.groups || {};
  const names = { cpu: "CPU", gpu: "GPU", ssd: "SSD", battery: "Battery", wireless: "Wi-Fi" };
  const rows = Object.keys(names).filter((k) => g[k]).map((k) =>
    [`${names[k]} (${g[k].count} sensors)`, `${fmt.temp(g[k].max)} <span class="muted">avg ${fmt.temp(g[k].avg)}</span>`]);
  (s.fans || []).forEach((f) => rows.push([`Fan ${f.id + 1}`,
    `${f.rpm ? fmt.rpm(f.rpm) : "off"} <span class="muted">${Math.round(f.min).toLocaleString()}–${Math.round(f.max).toLocaleString()}</span>`]));
  rows.push(["macOS thermal state", esc(s.thermalState)]);
  $("thermals").innerHTML = kv(rows);
}

function renderStorage(d) {
  if (!d.total) { $("storage").innerHTML = '<p class="muted">Unavailable</p>'; return; }
  $("disk-name").textContent = d.name;
  const pct = (d.used / d.total) * 100;
  $("storage").innerHTML = `<div class="bar" style="height:14px"><span style="width:${pct}%;background:var(--series-1)"></span></div>
    <dl class="kv" style="margin-top:12px">${kv([
      ["Used", `${fmt.bytes(d.used)} (${pct.toFixed(0)}%)`],
      ["Available", fmt.bytes(d.free)],
      ["Capacity", fmt.bytes(d.total)],
      ["Read", fmt.rate(d.readRate)],
      ["Write", fmt.rate(d.writeRate)],
    ])}</dl>`;
}

function renderProcs(procs) {
  const ncpu = (info.pCores || 0) + (info.eCores || 0) || 1;
  $("procs").innerHTML = procs.slice(0, 10).map((p) => `<tr>
    <td class="name" title="${esc(p.name)}">${esc(p.name)}</td>
    <td class="num"><div class="cpu-cell"><div class="bar"><span style="width:${Math.min(100, p.cpu / ncpu)}%"></span></div>${p.cpu.toFixed(1)}</div></td>
    <td class="num">${fmt.bytes(p.rss)}</td><td class="num muted">${p.pid}</td></tr>`).join("");
}

// ------------------------------------------------------------------ loop
let lastTime = 0;
function render(snap) {
  info = snap.info || info;
  const s = snap.sample;
  if (info.chip) {
    $("hostname").textContent = info.hostname || "This Mac";
    document.title = `MacStats · ${info.hostname || "Mac"}`;
    const up = s ? fmt.dur(s.time / 1000 - info.bootTime) : "";
    $("sysline").textContent = `${info.chip} · ${info.pCores}P + ${info.eCores}E cores · ${info.model} · macOS ${info.osVersion.replace(/^Version /, "")} · up ${up}`;
  }
  if (!s) return;
  if (s.time !== lastTime) {
    lastTime = s.time;
    const t = s.thermals?.groups || {};
    const mem = s.memory;
    history.push({
      time: s.time, cpu: s.cpu.usage, gpu: s.gpu.usage, mem: (mem.used / mem.total) * 100,
      cpuTemp: t.cpu?.max, gpuTemp: t.gpu?.max,
      fan: s.fans?.length ? Math.max(...s.fans.map((f) => f.rpm || 0)) : null,
      power: s.power?.system, netIn: s.network.inRate, netOut: s.network.outRate,
      diskRead: s.disk.readRate, diskWrite: s.disk.writeRate,
    });
    if (history.length > HISTORY) history.shift();
  }
  $("thermal-state").innerHTML = badge(s.thermalState);
  renderTiles(s);
  for (const c of Object.values(charts)) c.draw(history);
  renderCores(s.cpu);
  renderMemory(s.memory);
  renderBattery(s);
  renderThermals(s);
  renderStorage(s.disk);
  renderProcs(snap.processes || []);
}

async function tick() {
  try {
    const r = await fetch("/api/stats", { cache: "no-store" });
    const snap = await r.json();
    render(snap);
    const stale = !snap.sample || Date.now() - snap.sample.time > 5000 || snap.error;
    $("live").classList.toggle("stale", !!stale);
    $("live-text").textContent = snap.error ? "Probe error" : stale ? "Stale" : "Live";
  } catch {
    $("live").classList.add("stale");
    $("live-text").textContent = "Server offline";
  }
}

async function start() {
  initTiles();
  try {
    const h = await (await fetch("/api/history")).json();
    history.push(...h);
    lastTime = h.at(-1)?.time || 0;
  } catch { /* server not up yet */ }
  tick();
  setInterval(tick, 1000);
}

$("theme-btn").addEventListener("click", () => {
  const root = document.documentElement;
  const dark = root.dataset.theme ? root.dataset.theme === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
  root.dataset.theme = dark ? "light" : "dark";
  localStorage.setItem("macstats-theme", root.dataset.theme);
});
const savedTheme = localStorage.getItem("macstats-theme");
if (savedTheme) document.documentElement.dataset.theme = savedTheme;

start();
