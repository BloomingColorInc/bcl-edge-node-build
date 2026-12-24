"use strict";

const byId = id => document.getElementById(id);
let current = null;

function rate(value) {
  if (value === null || !Number.isFinite(value)) return "—";
  const units = ["B/s", "KiB/s", "MiB/s", "GiB/s"];
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
  return `${value.toFixed(unit ? 1 : 0)} ${units[unit]}`;
}

function draw(id, history, series) {
  const canvas = byId(id);
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  const ratio = window.devicePixelRatio || 1;
  canvas.width = width * ratio;
  canvas.height = height * ratio;
  const ctx = canvas.getContext("2d");
  ctx.scale(ratio, ratio);
  const values = history.flatMap(sample => series.map(item => sample[item.key])).filter(Number.isFinite);
  const max = Math.max(1, ...values);
  const left = 55, right = 10, top = 12, bottom = 25;
  ctx.font = "12px Calibri, sans-serif";
  ctx.textAlign = "right";
  ctx.fillStyle = "#d3cbd0";
  ctx.strokeStyle = "#51454c";
  for (let i = 0; i <= 4; i++) {
    const y = top + (height - top - bottom) * i / 4;
    ctx.beginPath(); ctx.moveTo(left, y); ctx.lineTo(width - right, y); ctx.stroke();
    ctx.fillText(series.length === 1 ? (max * (1 - i / 4)).toFixed(0) : rate(max * (1 - i / 4)), left - 6, y + 4);
  }
  for (const item of series) {
    ctx.beginPath(); ctx.strokeStyle = item.color; ctx.lineWidth = 2;
    let active = false;
    history.forEach((sample, index) => {
      const value = sample[item.key];
      if (!Number.isFinite(value)) { active = false; return; }
      const x = left + (width - left - right) * index / Math.max(1, history.length - 1);
      const y = top + (height - top - bottom) * (1 - value / max);
      if (active) ctx.lineTo(x, y); else ctx.moveTo(x, y);
      active = true;
    });
    ctx.stroke();
  }
}

function render(data) {
  current = data;
  const sample = data.history.at(-1);
  if (!sample) throw new Error("No samples available");
  const stale = Date.now() / 1000 - sample.time > data.interval_seconds * 3;
  const health = byId("health");
  health.textContent = stale || sample.listening === null ? "Unknown" : sample.listening ? "Listening" : "Not listening";
  health.className = `value ${stale || sample.listening === null ? "unknown" : sample.listening ? "good" : "bad"}`;
  byId("endpoint").textContent = data.listener;
  byId("connections").textContent = stale ? "—" : sample.connections ?? "—";
  byId("rx").textContent = stale ? "—" : rate(sample.rx_bytes_per_second);
  byId("tx").textContent = stale ? "—" : rate(sample.tx_bytes_per_second);
  byId("interface-label").textContent = `All traffic on ${data.interface} · not gateway-only`;
  byId("updated").textContent = `Last sample: ${new Date(sample.time * 1000).toLocaleTimeString()}${stale ? " (stale)" : ""}`;
  const errors = [...sample.errors];
  if (stale) errors.push("Metrics are stale; inspect the dashboard backend.");
  byId("error").hidden = !errors.length;
  byId("error").textContent = errors.join(" · ");
  draw("connections-chart", data.history, [{key: "connections", color: "#f97fb5"}]);
  draw("traffic-chart", data.history, [{key: "rx_bytes_per_second", color: "#f97fb5"}, {key: "tx_bytes_per_second", color: "#7ee2a0"}]);
}

async function refresh() {
  try {
    const response = await fetch("/api/metrics", {cache: "no-store"});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    render(await response.json());
  } catch (error) {
    byId("error").hidden = false;
    byId("error").textContent = `Dashboard metrics unavailable: ${error.message}`;
    byId("health").textContent = "Unknown";
    byId("health").className = "value unknown";
    byId("updated").textContent = "Update failed";
    for (const id of ["connections", "rx", "tx"]) byId(id).textContent = "—";
  }
}

window.addEventListener("resize", () => { if (current) render(current); });
refresh();
setInterval(refresh, 5000);
