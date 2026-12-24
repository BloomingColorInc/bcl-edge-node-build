"use strict";

const byId = id => document.getElementById(id);
const themeKey = "gateway-dashboard-theme";
let current = null;
let logCursor = null;
let showingLatest = true;
let logBusy = false;

function setTheme(theme) {
  document.documentElement.dataset.theme = theme;
  byId("brand-logo").src = theme === "light" ? "/logo-light.svg" : "/logo.svg";
  const toggle = byId("theme-toggle");
  toggle.setAttribute("aria-pressed", String(theme === "light"));
  toggle.textContent = `Light mode: ${theme === "light" ? "On" : "Off"}`;
  if (current) drawCharts(current);
}

let savedTheme;
try {
  savedTheme = localStorage.getItem(themeKey);
} catch (error) {
  console.warn("Dashboard theme preference could not be read:", error);
}
setTheme(savedTheme === "light" ? "light" : "dark");
byId("theme-toggle").addEventListener("click", () => {
  const theme = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
  setTheme(theme);
  try {
    localStorage.setItem(themeKey, theme);
  } catch (error) {
    console.warn("Dashboard theme preference could not be saved:", error);
  }
});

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
  const colors = getComputedStyle(document.documentElement);
  ctx.fillStyle = colors.getPropertyValue("--muted").trim();
  ctx.strokeStyle = colors.getPropertyValue("--border").trim();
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

function drawCharts(data) {
  const colors = getComputedStyle(document.documentElement);
  const rx = colors.getPropertyValue("--chart-rx").trim();
  const tx = colors.getPropertyValue("--chart-tx").trim();
  draw("connections-chart", data.history, [{key: "connections", color: rx}]);
  draw("traffic-chart", data.history, [{key: "rx_bytes_per_second", color: rx}, {key: "tx_bytes_per_second", color: tx}]);
}

function render(data) {
  current = data;
  const sample = data.history.at(-1);
  if (!sample) throw new Error("No samples available");
  const siteCode = data.site_code;
  const siteNames = {LOM: "Lombard", LOU: "Louisville"};
  byId("site-label").textContent = typeof siteCode === "string" && /^[A-Z][A-Z0-9_-]{1,15}$/.test(siteCode)
    ? `${siteNames[siteCode] || "Site"} · ${siteCode}` : "Site unavailable";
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
  drawCharts(data);
}

async function refresh() {
  byId("footer-year").textContent = new Date().getFullYear();
  try {
    const response = await fetch("/api/metrics", {cache: "no-store"});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    render(await response.json());
  } catch (error) {
    byId("error").hidden = false;
    byId("error").textContent = `Dashboard metrics unavailable: ${error.message}`;
    byId("health").textContent = "Unknown";
    byId("health").className = "value unknown";
    byId("site-label").textContent = "Site unavailable";
    byId("updated").textContent = "Update failed";
    for (const id of ["connections", "rx", "tx"]) byId(id).textContent = "—";
  }
}

async function refreshLog(before = null) {
  if (logBusy) return;
  logBusy = true;
  try {
    const url = before ? `/api/connections?before=${encodeURIComponent(before)}` : "/api/connections";
    const response = await fetch(url, {cache: "no-store"});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    const rows = document.createDocumentFragment();
    for (const event of data.events) {
      const row = document.createElement("tr");
      const timestamp = Number.isFinite(event.time) ? new Date(event.time * 1000).toLocaleString() : "Unknown";
      for (const value of [timestamp, event.type, event.remote, event.server_name]) {
        const cell = document.createElement("td");
        cell.textContent = value || "—";
        row.appendChild(cell);
      }
      rows.appendChild(row);
    }
    byId("log-events").replaceChildren(rows);
    logCursor = data.next;
    byId("log-older").disabled = !logCursor;
    byId("log-status").textContent = !data.enabled
      ? "Connection logging is not enabled for this dashboard."
      : data.warnings.length ? data.warnings.join(" ") : `${data.events.length} ${data.events.length === 1 ? "event" : "events"} shown.`;
  } catch (error) {
    byId("log-status").textContent = `Connection log unavailable: ${error.message}`;
    byId("log-older").disabled = true;
  } finally {
    logBusy = false;
  }
}

byId("log-latest").addEventListener("click", () => { showingLatest = true; refreshLog(); });
byId("log-older").addEventListener("click", () => {
  if (logCursor) { showingLatest = false; refreshLog(logCursor); }
});
window.addEventListener("resize", () => { if (current) drawCharts(current); });
refresh();
refreshLog();
setInterval(refresh, 5000);
setInterval(() => { if (showingLatest) refreshLog(); }, 5000);
