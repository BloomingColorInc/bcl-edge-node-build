"use strict";

const byId = id => document.getElementById(id);
const themeKey = "gateway-dashboard-theme";
let current = null;
let logPage = 1;
let logAnchor = null;
let logFilters = {page_size: "25"};
let logRequest = null;
let storageRequest = null;
let healthPage = 1;
let healthAnchor = null;
let healthFilters = {page_size: "25"};
let healthRequest = null;
let alertPage = 1;
let alertAnchor = null;
let alertRequest = null;
let alertMutating = false;
let alertRowsKey = null;
let alertPagesKey = null;
let alertHistoryPage = 1;
let alertHistoryAnchor = null;
let alertHistoryFilters = {page_size: "25"};
let alertHistoryRequest = null;
let alertHistoryRowsKey = null;
let alertHistoryPagesKey = null;

const dashboardTabs = Array.from(byId("dashboard-tabs").querySelectorAll('[role="tab"]'));

function selectTab(tab, focus = false) {
  for (const item of dashboardTabs) {
    const selected = item === tab;
    item.setAttribute("aria-selected", String(selected));
    item.tabIndex = selected ? 0 : -1;
    byId(item.getAttribute("aria-controls")).hidden = !selected;
  }
  byId("dashboard-title").textContent = tab.dataset.heading;
  document.querySelector("main").scrollTop = 0;
  if (focus) tab.focus({preventScroll: true});
  if (current && tab.id === "overview-tab") {
    requestAnimationFrame(() => { if (current) drawCharts(current); });
  }
}

dashboardTabs.forEach((tab, index) => {
  tab.addEventListener("click", () => selectTab(tab));
  tab.addEventListener("keydown", event => {
    let destination;
    if (event.key === "ArrowRight") destination = (index + 1) % dashboardTabs.length;
    else if (event.key === "ArrowLeft") destination = (index + dashboardTabs.length - 1) % dashboardTabs.length;
    else if (event.key === "Home") destination = 0;
    else if (event.key === "End") destination = dashboardTabs.length - 1;
    else return;
    event.preventDefault();
    selectTab(dashboardTabs[destination], true);
  });
});

const alertTabs = Array.from(byId("alert-tabs").querySelectorAll('[role="tab"]'));

function selectAlertView(tab, focus = false) {
  for (const item of alertTabs) {
    const selected = item === tab;
    item.setAttribute("aria-selected", String(selected));
    item.tabIndex = selected ? 0 : -1;
    byId(item.getAttribute("aria-controls")).hidden = !selected;
  }
  if (focus) tab.focus({preventScroll: true});
  if (tab.id === "alerts-history-tab") refreshAlertHistory(alertHistoryPage, alertHistoryPage !== 1);
}

alertTabs.forEach((tab, index) => {
  tab.addEventListener("click", () => selectAlertView(tab));
  tab.addEventListener("keydown", event => {
    let destination;
    if (event.key === "ArrowRight") destination = (index + 1) % alertTabs.length;
    else if (event.key === "ArrowLeft") destination = (index + alertTabs.length - 1) % alertTabs.length;
    else if (event.key === "Home") destination = 0;
    else if (event.key === "End") destination = alertTabs.length - 1;
    else return;
    event.preventDefault();
    selectAlertView(alertTabs[destination], true);
  });
});

byId("alert-indicator").addEventListener("click", event => {
  event.preventDefault();
  selectTab(byId("alerts-tab"), true);
  selectAlertView(byId("alerts-active-tab"));
  refreshAlerts(1, false);
});
byId("alerts-latest").addEventListener("click", () => refreshAlerts(1, false));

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

function draw(id, history, series, format = rate) {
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
  const left = 80, right = 10, top = 12, bottom = 25;
  ctx.font = "12px Calibri, sans-serif";
  ctx.textAlign = "right";
  const colors = getComputedStyle(document.documentElement);
  ctx.fillStyle = colors.getPropertyValue("--muted").trim();
  ctx.strokeStyle = colors.getPropertyValue("--border").trim();
  for (let i = 0; i <= 4; i++) {
    const y = top + (height - top - bottom) * i / 4;
    ctx.beginPath(); ctx.moveTo(left, y); ctx.lineTo(width - right, y); ctx.stroke();
    ctx.fillText(format(max * (1 - i / 4)), left - 6, y + 4);
  }
  const firstTime = history[0]?.time;
  const lastTime = history.at(-1)?.time;
  ctx.setLineDash([]);
  ctx.textAlign = "left";
  if (Number.isFinite(firstTime)) ctx.fillText(new Date(firstTime * 1000).toLocaleTimeString(), left, height - 4);
  ctx.textAlign = "right";
  if (Number.isFinite(lastTime)) ctx.fillText(new Date(lastTime * 1000).toLocaleTimeString(), width - right, height - 4);
  for (const item of series) {
    ctx.beginPath(); ctx.strokeStyle = item.color; ctx.lineWidth = 2;
    ctx.setLineDash(item.dashed ? [6, 4] : []);
    let active = false;
    history.forEach((sample, index) => {
      const value = sample[item.key];
      if (!Number.isFinite(value)) { active = false; return; }
      const fraction = lastTime > firstTime ? (sample.time - firstTime) / (lastTime - firstTime)
        : index / Math.max(1, history.length - 1);
      const x = left + (width - left - right) * fraction;
      const y = top + (height - top - bottom) * (1 - value / max);
      if (active) ctx.lineTo(x, y); else ctx.moveTo(x, y);
      active = true;
    });
    ctx.stroke();
  }
  ctx.setLineDash([]);
}

function drawCharts(data) {
  if (byId("overview-panel").hidden) return;
  const colors = getComputedStyle(document.documentElement);
  const rx = colors.getPropertyValue("--chart-rx").trim();
  const tx = colors.getPropertyValue("--chart-tx").trim();
  const upload = colors.getPropertyValue("--chart-upload").trim();
  const download = colors.getPropertyValue("--chart-download").trim();
  const gateway = [{key: "gateway_upload_bytes_per_second", color: upload},
    {key: "gateway_download_bytes_per_second", color: download}];
  const overlay = byId("gateway-overlay").checked;
  draw("connections-chart", data.history, [{key: "connections", color: rx}], value => value.toFixed(0));
  draw("traffic-chart", data.history, [{key: "rx_bytes_per_second", color: rx}, {key: "tx_bytes_per_second", color: tx},
    ...(overlay ? gateway.map(item => ({...item, dashed: true})) : [])]);
  draw("gateway-chart", data.history, gateway);
  draw("netbird-chart", data.history, [{key: "netbird_rx_bytes_per_second", color: rx},
    {key: "netbird_tx_bytes_per_second", color: tx}]);
  byId("overlay-legend").hidden = !overlay;
}

byId("gateway-overlay").addEventListener("change", () => { if (current) drawCharts(current); });

function renderDeployment(data, sample, stale) {
  const info = byId("deployment-info");
  info.replaceChildren();
  const field = (label, value) => {
    const name = document.createElement("dt");
    const content = document.createElement("dd");
    name.textContent = label;
    content.textContent = value || "Unavailable";
    info.append(name, content);
  };
  const desired = data.desired_deployment || {};
  field("Dashboard listener target", data.listener);
  field("Desired enabled apps", desired.hostnames?.join(", "));
  field("Desired upstream", desired.upstream);
  field("Desired CPU / memory / PIDs", [desired.cpu_limit, desired.memory_limit, desired.pids_limit].map(value => value || "Unavailable").join(" / "));
  const running = stale ? null : sample.gateway_deployment;
  byId("deployment-status").textContent = running
    ? "Gateway-reported build and startup configuration (fresh audit snapshot). Desired settings are captured at dashboard deployment."
    : "Running gateway information unavailable; enable connection logging and rebuild/redeploy the gateway. Desired settings are not proof of the running configuration.";
  if (running) {
    field("Running Caddy version", running.caddy_version);
    field("Gateway build revision", running.build_revision);
    field("Pinned Layer 4 revision", running.l4_revision);
    field("Gateway uptime", Number.isFinite(sample.gateway_uptime_seconds) ? `${Math.floor(sample.gateway_uptime_seconds / 60)} minutes` : null);
    field("Gateway startup listener", running.listener);
    field("Gateway startup enabled apps", running.hostnames);
    field("Gateway startup upstream", running.upstream);
    field("Gateway startup CPU / memory / PIDs", [running.cpu_limit, running.memory_limit, running.pids_limit].map(value => value || "Unavailable").join(" / "));
    if (running.listener && running.listener !== data.listener) {
      byId("deployment-status").textContent += " Warning: reported listener differs from the dashboard target.";
    }
    if (desired.hostnames && running.hostnames && [...desired.hostnames].sort().join(",") !== running.hostnames.split(",").sort().join(",")) {
      byId("deployment-status").textContent += " Warning: desired and gateway startup enabled hostnames differ.";
    }
    if (["upstream", "cpu_limit", "memory_limit", "pids_limit"].some(key => desired[key] && running[key] && desired[key] !== running[key])) {
      byId("deployment-status").textContent += " Warning: desired upstream or resource settings differ from gateway startup values.";
    }
  }
}

function certificateExpiry(item, available, now) {
  if (!available) return {text: "Unavailable", className: ""};
  if (item.certificate_error === "expired") {
    return {text: "Expired certificate in chain · verification failed", className: "bad"};
  }
  if (!Number.isFinite(item.certificate_expires) || item.certificate_expires <= 0) {
    return {text: "Unavailable", className: ""};
  }
  const date = new Date(item.certificate_expires * 1000).toLocaleDateString();
  const remaining = item.certificate_expires - now;
  if (remaining <= 0) return {text: `${date} · Expired`, className: "bad"};
  if (remaining <= 7 * 86400) return {text: `${date} · Expires within 7 days`, className: "bad"};
  if (remaining <= 30 * 86400) return {text: `${date} · Expires within 30 days`, className: "warning"};
  return {text: date, className: ""};
}

function renderHealth(checks, stale) {
  const body = byId("app-health-results");
  body.replaceChildren();
  checks = checks || {enabled: false, results: []};
  byId("app-health-status").textContent = checks.enabled
    ? `GET probes every ${checks.interval_seconds}s · ${checks.timeout_seconds}s deadline · probes contribute to gateway traffic and logs`
    : "Disabled. Enable per-app health checks using dashboard menu item 14.";
  const results = new Map((checks.results || []).map(item => [item.hostname, item]));
  const now = Date.now() / 1000;
  for (const hostname of checks.hostnames || []) {
    const item = results.get(hostname);
    const outdated = stale || !item || now - item.checked > checks.interval_seconds + 30;
    const certificate = certificateExpiry(item, checks.enabled && !outdated, now);
    const row = document.createElement("tr");
    const status = !checks.enabled ? "Disabled" : outdated ? "Unknown / stale" : item.reachable ? "Reachable" : "Failed";
    const values = [hostname + (item ? ` ${item.path}` : ""), status, outdated ? "—" : item.http_status ?? "—",
      outdated ? "—" : `${item.latency_ms} ms`, item ? new Date(item.checked * 1000).toLocaleString() : "Not checked",
      certificate.text,
      outdated ? "Waiting for a fresh check" : item.error || "Expected HTTP response; certificate verified"];
    values.forEach((value, index) => {
      const cell = document.createElement("td");
      cell.textContent = String(value);
      if (index === 1) cell.className = !checks.enabled || outdated ? "unknown" : item.reachable ? "good" : "bad";
      if (index === 5) cell.className = certificate.className;
      row.appendChild(cell);
    });
    body.appendChild(row);
  }
}

function renderHealthHistory(history) {
  const events = byId("health-history-events");
  events.replaceChildren();
  for (const event of history.events) {
    const row = document.createElement("tr");
    const state = history.states[event.hostname];
    const ongoing = event.status === "failed" && state?.status === "failed" && state.since === event.time;
    const seconds = ongoing ? state.checked - state.since : event.duration;
    const duration = Number.isFinite(seconds)
      ? `${Math.round(seconds)} seconds${ongoing ? " observed so far" : event.status === "unknown" ? " observed before gap" : " (estimate)"}` : "—";
    for (const value of [new Date(event.time * 1000).toLocaleString(), `${event.hostname} ${event.path}`,
      event.status, duration, event.detail || "—"]) {
      const cell = document.createElement("td");
      cell.textContent = value;
      row.appendChild(cell);
    }
    events.appendChild(row);
  }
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
  renderDeployment(data, sample, stale);
  renderHealth(data.health_checks, stale);
  const health = byId("health");
  health.textContent = stale || sample.listening === null ? "Unknown" : sample.listening ? "Listening" : "Not listening";
  health.className = `value ${stale || sample.listening === null ? "unknown" : sample.listening ? "good" : "bad"}`;
  byId("endpoint").textContent = data.listener;
  byId("connections").textContent = stale ? "—" : sample.connections ?? "—";
  byId("rx").textContent = stale ? "—" : rate(sample.rx_bytes_per_second);
  byId("tx").textContent = stale ? "—" : rate(sample.tx_bytes_per_second);
  byId("gateway-upload").textContent = stale ? "—" : rate(sample.gateway_upload_bytes_per_second);
  byId("gateway-download").textContent = stale ? "—" : rate(sample.gateway_download_bytes_per_second);
  for (const direction of ["upload", "download"]) {
    const total = sample[`gateway_${direction}_bytes`];
    byId(`gateway-${direction}-total`).textContent = stale ? "Total unavailable"
      : `Since gateway start: ${rate(total).replace("/s", "")}`;
  }
  byId("gateway-cpu").textContent = stale || !Number.isFinite(sample.gateway_cpu_percent)
    ? "—" : `${sample.gateway_cpu_percent.toFixed(1)}%`;
  byId("gateway-throttled").textContent = stale || !Number.isFinite(sample.gateway_throttled_seconds_per_second)
    ? "—" : `${sample.gateway_throttled_seconds_per_second.toFixed(3)} s/s`;
  byId("throttled-periods").textContent = `Throttled periods in snapshot interval: ${stale ? "—" : sample.gateway_throttled_periods ?? "—"}`;
  byId("gateway-status").textContent = [stale ? "Metrics stale" : sample.gateway_status,
    ...(sample.gateway_errors || [])].join(" · ");
  byId("netbird-status").textContent = [`All traffic on ${data.netbird_interface || "unconfigured tunnel interface"}`,
    `RX ${stale ? "—" : rate(sample.netbird_rx_bytes_per_second)}`,
    `TX ${stale ? "—" : rate(sample.netbird_tx_bytes_per_second)}`,
    ...(sample.netbird_errors || [])].join(" · ");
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
    for (const id of ["connections", "rx", "tx", "gateway-upload", "gateway-download",
      "gateway-cpu", "gateway-throttled"]) byId(id).textContent = "—";
    for (const id of ["gateway-upload-total", "gateway-download-total", "throttled-periods",
      "gateway-status", "netbird-status"]) byId(id).textContent = "Metrics unavailable";
    byId("deployment-info").replaceChildren();
    byId("deployment-status").textContent = "Deployment information unavailable";
    byId("app-health-results").replaceChildren();
    byId("app-health-status").textContent = "Health-check results unavailable";
  }
}

function renderPages(id, page, pages, refreshPage) {
  const nav = byId(id);
  nav.replaceChildren();
  if (pages <= 1) return;
  const button = (label, destination, current = false) => {
    const item = document.createElement("button");
    item.type = "button";
    item.textContent = label;
    item.disabled = destination < 1 || destination > pages;
    if (current) item.setAttribute("aria-current", "page");
    item.setAttribute("aria-label", current ? `Page ${destination}, current page` : label);
    item.addEventListener("click", () => refreshPage(destination));
    nav.appendChild(item);
  };
  button("First", 1);
  button("Previous", page - 1);
  const numbers = [...new Set([1, pages, ...Array.from({length: 5}, (_, i) => page - 2 + i)
    .filter(number => number >= 1 && number <= pages)])].sort((a, b) => a - b);
  numbers.forEach((number, index) => {
    if (index && number > numbers[index - 1] + 1) {
      const gap = document.createElement("span");
      gap.textContent = "…";
      gap.setAttribute("aria-hidden", "true");
      nav.appendChild(gap);
    }
    button(String(number), number, number === page);
  });
  button("Next", page + 1);
  button("Last", pages);
}

async function acknowledgeAlert(id, button) {
  if (alertMutating) return;
  alertMutating = true;
  if (alertRequest) alertRequest.abort();
  if (alertHistoryRequest) alertHistoryRequest.abort();
  button.disabled = true;
  byId("alerts-action-status").textContent = "Acknowledging alert…";
  try {
    const response = await fetch(`/api/alerts/${encodeURIComponent(id)}/acknowledge`, {
      method: "POST", cache: "no-store", mode: "same-origin", headers: {"X-Gateway-Action": "acknowledge"},
    });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    byId("alerts-action-status").textContent = "Alert acknowledged.";
  } catch (error) {
    byId("alerts-action-status").textContent = `Acknowledgment failed: ${error.message}. Check dashboard logs.`;
  } finally {
    alertMutating = false;
    button.disabled = false;
    refreshAlerts(alertPage, alertPage !== 1);
    if (!byId("alerts-history-panel").hidden) refreshAlertHistory(alertHistoryPage, alertHistoryPage !== 1);
  }
}

function renderAlertRows(alerts, target, history = false) {
  const rows = document.createDocumentFragment();
  for (const alert of alerts) {
    const row = document.createElement("tr");
    const condition = {active: "Active: probe failed", recovered: "Recovered", unknown: "Unknown: monitoring interrupted"}[alert.status] || "Unknown";
    const acknowledged = alert.acknowledged === null ? "Not acknowledged"
      : `Acknowledged ${new Date(alert.acknowledged * 1000).toLocaleString()}`;
    const values = [new Date(alert.started * 1000).toLocaleString()];
    if (history) values.push(alert.ended === null ? "—" : new Date(alert.ended * 1000).toLocaleString());
    values.push(`${alert.hostname} ${alert.path}`, condition, alert.detail || "Probe failed", acknowledged);
    for (const value of values) {
      const cell = document.createElement("td");
      cell.textContent = value;
      row.appendChild(cell);
    }
    const action = document.createElement("td");
    action.className = "log-controls";
    if (alert.acknowledged === null) {
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = "Acknowledge";
      button.setAttribute("aria-label", `Acknowledge alert for ${alert.hostname} ${alert.path}, ${new Date(alert.started * 1000).toLocaleString()}`);
      button.addEventListener("click", () => acknowledgeAlert(alert.id, button));
      action.appendChild(button);
    } else {
      action.textContent = "—";
    }
    row.appendChild(action);
    rows.appendChild(row);
  }
  byId(target).replaceChildren(rows);
}

async function refreshAlerts(page = 1, useAnchor = true) {
  if (alertMutating) return;
  if (alertRequest) alertRequest.abort();
  const request = new AbortController();
  alertRequest = request;
  const params = new URLSearchParams({page: String(page)});
  if (useAnchor && alertAnchor !== null) params.set("anchor", alertAnchor);
  try {
    const response = await fetch(`/api/alerts?${params}`, {cache: "no-store", signal: request.signal});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (alertRequest !== request) return;
    const indicator = byId("alert-indicator");
    const latest = data.latest;
    const summary = latest
      ? `${data.unacknowledged} unacknowledged: ${latest.detail || "Probe failed"} · ${latest.hostname}${latest.path} (${latest.status})`
      : "No unacknowledged alerts";
    if (byId("alert-summary").textContent !== summary) byId("alert-summary").textContent = summary;
    indicator.title = `${summary} · View alerts`;
    indicator.dataset.state = latest ? "alert" : "normal";
    const rowsKey = JSON.stringify(data.alerts);
    if (rowsKey !== alertRowsKey) {
      renderAlertRows(data.alerts, "alerts-events");
      alertRowsKey = rowsKey;
    }
    alertPage = data.page;
    alertAnchor = data.anchor;
    const pagesKey = `${alertPage}/${data.pages}`;
    if (pagesKey !== alertPagesKey) {
      renderPages("alerts-pagination", alertPage, data.pages, refreshAlerts);
      alertPagesKey = pagesKey;
    }
    const first = data.total ? (alertPage - 1) * 25 + 1 : 0;
    const last = first ? first + data.alerts.length - 1 : 0;
    const status = data.total
      ? `Showing ${first}–${last} of ${data.total} alerts. Page ${alertPage} of ${data.pages}.`
      : "No active or unacknowledged alerts.";
    if (byId("alerts-status").textContent !== status) byId("alerts-status").textContent = status;
  } catch (error) {
    if (error.name === "AbortError") return;
    const indicator = byId("alert-indicator");
    byId("alert-summary").textContent = "Alerts unavailable";
    indicator.title = "Alerts unavailable · View alerts";
    indicator.dataset.state = "error";
    byId("alerts-events").replaceChildren();
    byId("alerts-pagination").replaceChildren();
    alertRowsKey = null;
    alertPagesKey = null;
    byId("alerts-status").textContent = `Alerts unavailable: ${error.message}. Check dashboard logs.`;
  } finally {
    if (alertRequest === request) alertRequest = null;
  }
}

async function refreshLog(page = 1, useAnchor = true) {
  if (logRequest) logRequest.abort();
  const request = new AbortController();
  logRequest = request;
  const params = new URLSearchParams({...logFilters, page: String(page)});
  if (useAnchor && logAnchor) params.set("anchor", logAnchor);
  try {
    const response = await fetch(`/api/connections?${params}`, {cache: "no-store", signal: request.signal});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (logRequest !== request) return;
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
    logPage = data.page || 1;
    logAnchor = data.anchor || null;
    renderPages("log-pagination", logPage, data.pages || 1, refreshLog);
    const first = data.total ? (logPage - 1) * Number(logFilters.page_size) + 1 : 0;
    const last = first ? first + data.events.length - 1 : 0;
    byId("log-status").textContent = !data.enabled
      ? "Connection logging is not enabled for this dashboard."
      : data.indexing ? `Building connection log index; existing events will appear when indexing completes. ${data.warnings.join(" ")}`
      : `Showing ${first}–${last} of ${data.total} events. Page ${logPage} of ${data.pages}. ${data.warnings.join(" ")}`;
  } catch (error) {
    if (error.name === "AbortError") return;
    byId("log-events").replaceChildren();
    byId("log-pagination").replaceChildren();
    byId("log-status").textContent = `Connection log unavailable: ${error.message}. Check dashboard and collector logs.`;
  } finally {
    if (logRequest === request) logRequest = null;
  }
}

function formatStorage(bytes) {
  const units = ["B", "KiB", "MiB", "GiB", "TiB"];
  let unit = 0;
  while (bytes >= 1024 && unit < units.length - 1) { bytes /= 1024; unit++; }
  return `${bytes.toFixed(unit ? 1 : 0)} ${units[unit]}`;
}

async function refreshStorage() {
  if (storageRequest) storageRequest.abort();
  const request = new AbortController();
  storageRequest = request;
  const gauge = byId("storage-gauge");
  const status = byId("storage-status");
  try {
    const response = await fetch("/api/connection-storage", {cache: "no-store", signal: request.signal});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (storageRequest !== request) return;
    if (data.available === false) {
      if (typeof data.reason !== "string" || !data.reason) throw new Error("Invalid storage data");
      gauge.hidden = true;
      const message = `Event storage unavailable: ${data.reason}`;
      if (status.textContent !== message) status.textContent = message;
      return;
    }
    if (data.available !== true || !Number.isSafeInteger(data.used_bytes) ||
        !Number.isSafeInteger(data.limit_bytes) || data.used_bytes < 0 ||
        data.limit_bytes <= 0 || data.used_bytes > data.limit_bytes) {
      throw new Error("Invalid storage data");
    }
    const percent = data.used_bytes / data.limit_bytes * 100;
    const summary = `${formatStorage(data.used_bytes)} of ${formatStorage(data.limit_bytes)} (${percent.toFixed(1)}%)`;
    gauge.max = data.limit_bytes;
    gauge.value = data.used_bytes;
    gauge.setAttribute("aria-valuetext", summary);
    gauge.hidden = false;
    if (status.textContent !== summary) status.textContent = summary;
  } catch (error) {
    if (storageRequest !== request || error.name === "AbortError") return;
    gauge.hidden = true;
    const message = `Event storage unavailable: ${error.message}. Check dashboard and collector logs.`;
    if (status.textContent !== message) status.textContent = message;
  } finally {
    if (storageRequest === request) storageRequest = null;
  }
}

function updateApplicationOptions(id, hostnames) {
  const select = byId(id);
  const selected = select.value;
  const apps = [...new Set([...hostnames, ...(selected ? [selected] : [])])].sort();
  const existing = Array.from(select.options).slice(1).map(option => option.value);
  if (apps.length !== existing.length || apps.some((hostname, index) => hostname !== existing[index])) {
    const all = document.createElement("option");
    all.value = "";
    all.textContent = "All applications";
    select.replaceChildren(all, ...apps.map(hostname => {
      const option = document.createElement("option");
      option.value = hostname;
      option.textContent = hostname;
      return option;
    }));
    select.value = selected;
  }
}

async function refreshAlertHistory(page = 1, useAnchor = true) {
  if (alertMutating) return;
  if (alertHistoryRequest) alertHistoryRequest.abort();
  const request = new AbortController();
  alertHistoryRequest = request;
  const params = new URLSearchParams({...alertHistoryFilters, view: "history", page: String(page)});
  if (useAnchor && alertHistoryAnchor !== null) params.set("anchor", alertHistoryAnchor);
  try {
    const response = await fetch(`/api/alerts?${params}`, {cache: "no-store", signal: request.signal});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (alertHistoryRequest !== request) return;
    updateApplicationOptions("alerts-history-app", data.apps);
    const rowsKey = JSON.stringify(data.alerts);
    if (rowsKey !== alertHistoryRowsKey) {
      renderAlertRows(data.alerts, "alerts-history-events", true);
      alertHistoryRowsKey = rowsKey;
    }
    alertHistoryPage = data.page;
    alertHistoryAnchor = data.anchor;
    const pagesKey = `${alertHistoryPage}/${data.pages}`;
    if (pagesKey !== alertHistoryPagesKey) {
      renderPages("alerts-history-pagination", alertHistoryPage, data.pages, refreshAlertHistory);
      alertHistoryPagesKey = pagesKey;
    }
    const first = data.total ? (alertHistoryPage - 1) * Number(alertHistoryFilters.page_size) + 1 : 0;
    const last = first ? first + data.alerts.length - 1 : 0;
    const status = data.total
      ? `Showing ${first}–${last} of ${data.total} alerts. Page ${alertHistoryPage} of ${data.pages}.`
      : "No matching alert history.";
    if (byId("alerts-history-status").textContent !== status) byId("alerts-history-status").textContent = status;
  } catch (error) {
    if (error.name === "AbortError") return;
    byId("alerts-history-events").replaceChildren();
    byId("alerts-history-pagination").replaceChildren();
    alertHistoryRowsKey = null;
    alertHistoryPagesKey = null;
    byId("alerts-history-status").textContent = `Alert history unavailable: ${error.message}. Check dashboard logs.`;
  } finally {
    if (alertHistoryRequest === request) alertHistoryRequest = null;
  }
}

function applyAlertHistoryFilters() {
  const start = byId("alerts-history-start").value;
  const end = byId("alerts-history-end").value;
  byId("alerts-history-end").setCustomValidity(start && end && new Date(start) > new Date(end)
    ? "Through time must not be before from time." : "");
  if (!byId("alerts-history-filters").reportValidity()) return;
  alertHistoryFilters = {
    page_size: byId("alerts-history-size").value,
    hostname: byId("alerts-history-app").value,
    status: byId("alerts-history-condition").value,
    acknowledgment: byId("alerts-history-ack").value,
    start: start ? String(new Date(start).getTime() / 1000) : "",
    end: end ? String(new Date(end).getTime() / 1000 + 1) : "",
  };
  alertHistoryAnchor = null;
  alertHistoryPage = 1;
  refreshAlertHistory(1, false);
}

byId("alerts-history-filters").addEventListener("submit", event => { event.preventDefault(); applyAlertHistoryFilters(); });
byId("alerts-history-size").addEventListener("change", applyAlertHistoryFilters);
byId("alerts-history-reset").addEventListener("click", () => {
  byId("alerts-history-filters").reset();
  byId("alerts-history-end").setCustomValidity("");
  applyAlertHistoryFilters();
});
byId("alerts-history-start").addEventListener("input", () => byId("alerts-history-end").setCustomValidity(""));
byId("alerts-history-end").addEventListener("input", () => byId("alerts-history-end").setCustomValidity(""));
byId("alerts-history-latest").addEventListener("click", () => {
  alertHistoryPage = 1;
  alertHistoryAnchor = null;
  refreshAlertHistory(1, false);
});

async function refreshHealthHistory(page = 1, useAnchor = true) {
  if (healthRequest) healthRequest.abort();
  const request = new AbortController();
  healthRequest = request;
  const params = new URLSearchParams({...healthFilters, page: String(page)});
  if (useAnchor && healthAnchor !== null) params.set("anchor", healthAnchor);
  try {
    const response = await fetch(`/api/health-history?${params}`, {cache: "no-store", signal: request.signal});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (healthRequest !== request) return;
    updateApplicationOptions("health-history-app", data.apps);
    renderHealthHistory(data);
    healthPage = data.page;
    healthAnchor = data.anchor;
    renderPages("health-history-pagination", healthPage, data.pages, refreshHealthHistory);
    const first = data.total ? (healthPage - 1) * Number(healthFilters.page_size) + 1 : 0;
    const last = first ? first + data.events.length - 1 : 0;
    byId("health-history-status").textContent =
      `Showing ${first}–${last} of ${data.total} changes. Page ${healthPage} of ${data.pages}.`;
  } catch (error) {
    if (error.name === "AbortError") return;
    byId("health-history-events").replaceChildren();
    byId("health-history-pagination").replaceChildren();
    byId("health-history-status").textContent = `Health history unavailable: ${error.message}. Check dashboard logs.`;
  } finally {
    if (healthRequest === request) healthRequest = null;
  }
}

function applyHealthFilters() {
  const start = byId("health-history-start").value;
  const end = byId("health-history-end").value;
  byId("health-history-end").setCustomValidity(start && end && new Date(start) > new Date(end)
    ? "Through time must not be before from time." : "");
  if (!byId("health-history-filters").reportValidity()) return;
  healthFilters = {
    page_size: byId("health-history-size").value,
    hostname: byId("health-history-app").value,
    status: byId("health-history-type").value,
    start: start ? String(new Date(start).getTime() / 1000) : "",
    end: end ? String(new Date(end).getTime() / 1000 + 1) : "",
  };
  healthAnchor = null;
  healthPage = 1;
  refreshHealthHistory(1, false);
}

byId("health-history-filters").addEventListener("submit", event => { event.preventDefault(); applyHealthFilters(); });
byId("health-history-size").addEventListener("change", applyHealthFilters);
byId("health-history-reset").addEventListener("click", () => {
  byId("health-history-filters").reset();
  byId("health-history-end").setCustomValidity("");
  applyHealthFilters();
});
byId("health-history-end").addEventListener("input", () => byId("health-history-end").setCustomValidity(""));
byId("health-history-start").addEventListener("input", () => byId("health-history-end").setCustomValidity(""));
byId("health-history-latest").addEventListener("click", () => {
  healthPage = 1;
  healthAnchor = null;
  refreshHealthHistory(1, false);
});

function applyLogFilters() {
  const start = byId("log-start").value;
  const end = byId("log-end").value;
  byId("log-end").setCustomValidity(start && end && new Date(start) > new Date(end)
    ? "Through time must not be before from time." : "");
  if (!byId("log-filters").reportValidity()) return;
  logFilters = {
    page_size: byId("log-size").value,
    endpoint: byId("log-endpoint").value.trim(),
    target: byId("log-target").value.trim(),
    start: start ? String(new Date(start).getTime() / 1000) : "",
    end: end ? String(new Date(end).getTime() / 1000 + 1) : "",
  };
  logAnchor = null;
  logPage = 1;
  refreshLog(1, false);
}

byId("log-filters").addEventListener("submit", event => { event.preventDefault(); applyLogFilters(); });
byId("log-size").addEventListener("change", applyLogFilters);
byId("log-reset").addEventListener("click", () => {
  byId("log-filters").reset();
  byId("log-end").setCustomValidity("");
  applyLogFilters();
});
byId("log-end").addEventListener("input", () => byId("log-end").setCustomValidity(""));
byId("log-start").addEventListener("input", () => byId("log-end").setCustomValidity(""));
byId("log-latest").addEventListener("click", () => { logPage = 1; logAnchor = null; refreshLog(1, false); });
window.addEventListener("resize", () => { if (current) drawCharts(current); });
refresh();
refreshLog();
refreshStorage();
refreshHealthHistory();
refreshAlerts();
setInterval(refresh, 5000);
setInterval(() => { if (logPage === 1 && !logRequest) refreshLog(1, false); }, 5000);
setInterval(refreshStorage, 5000);
setInterval(() => { if (healthPage === 1 && !healthRequest) refreshHealthHistory(1, false); }, 60000);
setInterval(() => { if (!alertRequest && !alertMutating) refreshAlerts(alertPage, alertPage !== 1); }, 15000);
setInterval(() => {
  if (!alertHistoryRequest && !alertMutating && !byId("alerts-panel").hidden && !byId("alerts-history-panel").hidden) {
    refreshAlertHistory(alertHistoryPage, alertHistoryPage !== 1);
  }
}, 15000);
