// KickScan UI (Vanilla JS, keine Build-Abhängigkeit)
"use strict";
const $ = (s, r) => (r || document).querySelector(s);
const TOKEN = new URLSearchParams(location.search).get("token")
  || localStorage.getItem("kickscan_token") || "";
if (TOKEN) localStorage.setItem("kickscan_token", TOKEN);
const auth = TOKEN ? `?token=${encodeURIComponent(TOKEN)}` : "";
async function api(path, opts) {
  const sep = path.includes("?") ? "&" : "?";
  const res = await fetch(path + (TOKEN ? `${sep}token=${encodeURIComponent(TOKEN)}` : ""), opts);
  if (!res.ok) throw new Error((await res.text()).slice(0, 400));
  return res.json();
}
const fmtTime = s => `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, "0")}`;
let current = null, tracks = [], playing = null;

async function loadHealth() {
  try {
    const h = await api("/api/health");
    $("#health").textContent =
      `Detektor: ${h.detector} · Delay: ${h.delay_sec}s · Löschung: ${h.retention_days}d`;
  } catch (e) { $("#health").textContent = "Server nicht erreichbar: " + e.message; }
}

async function loadMatches() {
  const list = await api("/api/matches");
  const box = $("#matches");
  box.innerHTML = list.length ? "" : "Noch keine Spiele.";
  for (const m of list) {
    const div = document.createElement("div");
    div.className = "match" + (current && current.id === m.id ? " sel" : "");
    div.innerHTML = `<b>${escapeHtml(m.name)}</b><div class="status">#${m.id} · ${m.preset} · ${m.source_type} · ${escapeHtml(m.status)}</div>`;
    div.onclick = () => openMatch(m.id);
    if (m.live) {
      const b = document.createElement("button");
      b.textContent = "⏹ Live stoppen";
      b.onclick = async ev => { ev.stopPropagation(); await api(`/api/live/${m.id}/stop`, {method: "POST"}); loadMatches(); openMatch(m.id); };
      div.appendChild(b);
    }
    const del = document.createElement("button");
    del.textContent = "Löschen";
    del.onclick = async ev => { ev.stopPropagation(); if (confirm("Spiel inkl. aller Daten löschen?")) { await api(`/api/matches/${m.id}`, {method: "DELETE"}); loadMatches(); $("#detailCard").hidden = true; } };
    div.appendChild(del);
    box.appendChild(div);
  }
}
function escapeHtml(s) { const d = document.createElement("div"); d.textContent = String(s ?? ""); return d.innerHTML; }

async function openMatch(id) {
  current = await api(`/api/matches/${id}`);
  $("#detailCard").hidden = false;
  $("#detailTitle").textContent = "Spiel: " + current.name;
  const meta = current.meta || {};
  $("#detailMeta").textContent =
    `Status: ${current.status} · Detektor: ${meta.detector || "?"} · ` +
    `Kalibriert: ${meta.calibrated ? "ja" : "nein (Pixel-Werte)"} · ` +
    (meta.warnings || []).join(" ");
  $("#csvLink").href = `/api/matches/${id}/export.csv${auth}`;
  let tr = [];
  try { tr = await api(`/api/matches/${id}/tracks?step=2`); } catch (e) { /* noch keine */ }
  tracks = tr;
  renderStats(current.stats); renderPitch(); renderGps(current.gps || []);
  $("#scrub").max = tracks.length ? tracks[tracks.length - 1].t : 0;
  $("#calFrame").src = `/api/matches/${id}/frame${auth}&t=5`;
  loadMatches();
}

function renderStats(stats) {
  const box = $("#teamStats"); box.innerHTML = "";
  const tbody = $("#playerTable tbody"); tbody.innerHTML = "";
  $("#events").innerHTML = "";
  if (!stats) return;
  const poss = stats.possession_pct || {};
  const mk = (label, val) => `<div class="stat">${label}<b>${val}</b></div>`;
  box.innerHTML =
    mk("Ballbesitz A", (poss["0"] ?? "–") + " %") +
    mk("Ballbesitz B", (poss["1"] ?? "–") + " %") +
    mk("Distanz Team A", (stats.team_totals?.["0"]?.distance_m ?? "–") + " m") +
    mk("Distanz Team B", (stats.team_totals?.["1"]?.distance_m ?? "–") + " m") +
    mk("Events (exp.)", (stats.events || []).length);
  const players = Object.values(stats.players || {}).sort((a, b) => b.distance_m - a.distance_m);
  for (const p of players) {
    const tr = document.createElement("tr");
    tr.innerHTML = `<td>P${p.id}</td><td>${p.team === 0 ? "A" : p.team === 1 ? "B" : "?"}</td>` +
      `<td>${p.distance_m}</td><td>${p.avg_speed ?? "–"}</td><td>${p.top_speed ?? "–"}</td>` +
      `<td>${p.sprint_samples}</td><td>${p.minutes_tracked}</td>`;
    tbody.appendChild(tr);
  }
  const ev = (stats.events || []).slice(0, 30).map(e =>
    `${fmtTime(e.t)} · ${e.type} · Team ${e.to_team ?? e.team ?? "?"}`).join("<br>");
  $("#events").innerHTML = ev || "Keine Events erkannt (Ball-Tracking experimentell).";
  drawHeatmap(stats.heatmap);
}

function pitchDims() {
  const preset = current?.preset || "11er";
  return {"11er": [105, 68], "9er": [75, 50], "7er": [60, 40], "5er": [40, 25]}[preset] || [105, 68];
}

function renderPitch(frame = null) {
  const svg = $("#pitch"); const [L, W] = pitchDims();
  svg.setAttribute("viewBox", `0 0 ${L} ${W}`);
  svg.setAttribute("preserveAspectRatio", "none");
  let inner = `<rect x="0" y="0" width="${L}" height="${W}" fill="#1d5c35"/>
    <rect x="${L * 0.02}" y="${W * 0.03}" width="${L * 0.96}" height="${W * 0.94}" fill="none" stroke="#fff" stroke-width="${L * 0.004}"/>
    <line x1="${L / 2}" y1="${W * 0.03}" x2="${L / 2}" y2="${W * 0.97}" stroke="#fff" stroke-width="${L * 0.004}"/>
    <circle cx="${L / 2}" cy="${W / 2}" r="${W * 0.12}" fill="none" stroke="#fff" stroke-width="${L * 0.004}"/>
    <rect x="${L * 0.02}" y="${W * 0.25}" width="${L * 0.14}" height="${W * 0.5}" fill="none" stroke="#fff" stroke-width="${L * 0.004}"/>
    <rect x="${L * 0.84}" y="${W * 0.25}" width="${L * 0.14}" height="${W * 0.5}" fill="none" stroke="#fff" stroke-width="${L * 0.004}"/>`;
  const fr = frame || tracks[Math.min(tracks.length - 1, Math.floor(+$("#scrub").value / Math.max(1, (tracks[1]?.t || 1))))] || tracks[tracks.length - 1];
  if (fr) {
    const colors = {0: "#4da3ff", 1: "#ff5d5d", "-1": "#c9a7ff"};
    for (const p of fr.players) {
      inner += `<circle cx="${p.x}" cy="${p.y}" r="${W * 0.022}" fill="${colors[p.team] || "#fff"}" stroke="#fff" stroke-width="${L * 0.002}"/>`;
    }
    if (fr.ball) inner += `<circle cx="${fr.ball.x}" cy="${fr.ball.y}" r="${W * 0.012}" fill="#fff" stroke="#111"/>`;
    $("#scrubTime").textContent = fmtTime(fr.t);
  }
  svg.innerHTML = inner;
}

function drawHeatmap(heat) {
  const c = $("#heatCanvas"); if (!c || !heat) return;
  const ctx = c.getContext("2d"); ctx.clearRect(0, 0, c.width, c.height);
  const [L, W] = pitchDims();
  const max = heat.max || 1;
  for (let r = 0; r < heat.rows; r++) for (let col = 0; col < heat.cols; col++) {
    const v = heat.grid[r][col] / max; if (!v) continue;
    ctx.fillStyle = `rgba(255,${Math.round(220 - 160 * v)},60,${0.75 * v})`;
    ctx.fillRect(col * c.width / heat.cols, r * c.height / heat.rows,
                 c.width / heat.cols, c.height / heat.rows);
  }
}

$("#heatToggle").onchange = e => { $("#heatCanvas").hidden = !e.target.checked; };

$("#playBtn").onclick = () => {
  if (playing) { clearInterval(playing); playing = null; $("#playBtn").textContent = "▶ Replay"; return; }
  $("#playBtn").textContent = "⏸ Pause";
  const scrub = $("#scrub");
  playing = setInterval(() => {
    scrub.value = +scrub.value + 0.5;
    if (+scrub.value >= +scrub.max) { clearInterval(playing); playing = null; $("#playBtn").textContent = "▶ Replay"; }
    renderPitch();
  }, 120);
};
$("#scrub").oninput = () => renderPitch();

function renderGps(list) {
  const box = $("#gpsList"); box.innerHTML = "";
  for (const g of list) {
    const s = g.stats || {};
    const div = document.createElement("div"); div.className = "gpsItem";
    div.innerHTML = `<b>${escapeHtml(g.label)}</b> · Distanz ${s.distance_m ?? "?"} m · ` +
      `Top ${s.top_speed_kmh ?? "?"} km/h · Ø ${s.avg_speed_kmh ?? "?"} km/h · ` +
      `Sprints ${s.sprint_samples ?? "?"} · ${s.points ?? "?"} Punkte` +
      (s.calibrated_pitch ? " · Pitch-Koordinaten" : " · lokal (ohne Ecken)");
    box.appendChild(div);
  }
  if (!list.length) box.innerHTML = '<span class="hint">Noch keine GPS-Daten. Handy z. B. mit GPSLogger (F-Droid) vor dem Spiel starten.</span>';
}

// Uploads
async function submitForm(formId, url, build) {
  const form = $(formId); const btn = form.querySelector("button[type=submit]");
  btn.disabled = true;
  try { const r = await build(new FormData(form)); if (r?.id) await openMatch(r.id); loadMatches(); }
  catch (e) { alert(e.message); }
  btn.disabled = false;
}
$("#uploadForm").onsubmit = e => { e.preventDefault(); submitForm("#uploadForm", "/api/matches/upload", async fd => api("/api/matches/upload", {method: "POST", body: fd})); };
$("#gpsForm").onsubmit = e => {
  e.preventDefault();
  submitForm("#gpsForm", "", async fd => {
    const cornersRaw = fd.get("corners"); fd.delete("corners");
    if (cornersRaw) fd.set("corners", JSON.stringify(cornersRaw.split(";").map(s => s.split(",").map(Number))));
    fd.set("preset", current?.preset || "11er");
    return api(`/api/matches/${current.id}/gps`, {method: "POST", body: fd});
  }).then(() => openMatch(current.id));
};
$("#importForm").onsubmit = e => { e.preventDefault(); submitForm("#importForm", "", async fd => api("/api/import/tracks", {method: "POST", body: fd})); };
$("#liveForm").onsubmit = e => {
  e.preventDefault();
  submitForm("#liveForm", "", async fd => {
    const body = Object.fromEntries(fd.entries()); body.delay_sec = +body.delay_sec;
    return api("/api/live/start", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body)});
  });
};

// Kalibrierung: 4 Punkte auf dem Standbild
let calPoints = [];
function drawCal() {
  const img = $("#calFrame"), c = $("#calCanvas");
  c.width = img.naturalWidth || 800; c.height = img.naturalHeight || 450;
  const ctx = c.getContext("2d"); ctx.clearRect(0, 0, c.width, c.height);
  const names = ["TL", "TR", "BR", "BL"];
  ctx.font = "bold 20px sans-serif";
  calPoints.forEach((p, i) => {
    ctx.fillStyle = "#ffd23f"; ctx.beginPath(); ctx.arc(p[0], p[1], 9, 0, 7); ctx.fill();
    ctx.fillStyle = "#000"; ctx.fillText(names[i], p[0] + 12, p[1] - 8);
  });
  if (calPoints.length > 1) {
    ctx.strokeStyle = "#ffd23f"; ctx.lineWidth = 3; ctx.beginPath();
    calPoints.forEach((p, i) => i ? ctx.lineTo(p[0], p[1]) : ctx.moveTo(p[0], p[1]));
    ctx.stroke();
  }
  $("#calInfo").textContent = calPoints.length >= 4
    ? "4 Punkte gesetzt — jetzt speichern." : `${calPoints.length}/4 Punkte (TL, TR, BR, BL)`;
}
$("#calCanvas").onclick = e => {
  if (calPoints.length >= 4) return;
  const r = e.target.getBoundingClientRect();
  const x = (e.clientX - r.left) * e.target.width / r.width;
  const y = (e.clientY - r.top) * e.target.height / r.height;
  calPoints.push([Math.round(x), Math.round(y)]); drawCal();
};
$("#calFrame").onload = drawCal;
$("#calReset").onclick = () => { calPoints = []; drawCal(); };
$("#calSave").onclick = async () => {
  if (!current || calPoints.length < 4) return alert("Erst 4 Punkte setzen.");
  const r = await api(`/api/matches/${current.id}/calibrate`, {
    method: "POST", headers: {"Content-Type": "application/json"},
    body: JSON.stringify({points: calPoints, preset: current.preset})});
  alert(r.meta.calibrated ? "Kalibriert ✓ — Stats neu berechnet." : "Hinweis: " + (r.meta.warnings || []).join(" "));
  openMatch(current.id);
};

loadHealth(); loadMatches();
setInterval(() => { loadMatches(); if (current) openMatch(current.id).catch(() => {}); }, 15000);
