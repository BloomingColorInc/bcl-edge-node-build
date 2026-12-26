#!/usr/bin/env python3
"""Dashboard metrics and alert acknowledgments served on a private Unix socket."""

import calendar
import errno
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import socket
import socketserver
import ssl
import sqlite3
import stat
import sys
import threading
import time
from collections import deque
from contextlib import closing
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parent
SOCKET_PATH = Path("/run/dashboard/metrics.sock")
INTERVAL = 5
HISTORY_LIMIT = 360
AUDIT_DIR = Path("/var/lib/gateway-audit")
AUDIT_ENABLED = os.environ.get("DASHBOARD_AUDIT_ENABLED") == "true"
AUDIT_SEGMENT = re.compile(r"events-\d{20}\.jsonl\Z")
AUDIT_PAGE_SIZE = 100
AUDIT_READ_LIMIT = 1024 * 1024
ASSETS = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/style.css": ("style.css", "text/css; charset=utf-8"),
    "/favicon.svg": ("favicon.svg", "image/svg+xml"),
    "/logo.svg": ("logo.svg", "image/svg+xml"),
    "/logo-light.svg": ("logo-light.svg", "image/svg+xml"),
}

HEALTH_INTERVAL = 60
HEALTH_TIMEOUT = 3
HEALTH_HISTORY_MONTHS = 13
HEALTH_HISTORY_LIMIT = 100
DEFAULT_HEALTH_STATUSES = tuple(range(200, 400)) + (401, 403)


def health_history_cutoff(now):
    current = datetime.fromtimestamp(now, timezone.utc)
    year, month = divmod(current.year * 12 + current.month - 1 - HEALTH_HISTORY_MONTHS, 12)
    month += 1
    day = min(current.day, calendar.monthrange(year, month)[1])
    return current.replace(year=year, month=month, day=day).timestamp()


def history_date_range(values):
    dates = []
    for key in ("start", "end"):
        try:
            value = float(values[key]) if values.get(key) else None
        except ValueError:
            raise ValueError("Invalid timestamp") from None
        if value is not None and (not math.isfinite(value) or not 0 <= value <= 253402300800):
            raise ValueError("Invalid timestamp")
        dates.append(value)
    if dates[0] is not None and dates[1] is not None and dates[0] > dates[1]:
        raise ValueError("Invalid time range")
    return dates


def validate_history_anchor(anchor):
    if anchor is not None and (not re.fullmatch(r"0|[1-9]\d{0,18}", anchor) or int(anchor) > 2**63 - 1):
        raise ValueError("Invalid history anchor")


def enabled_hostnames(value):
    names = value.split(",") if value else []
    if len(names) > 32 or len(set(names)) != len(names):
        raise ValueError("Gateway hostnames must be unique; at most 32 are supported")
    for name in names:
        if len(name) > 253 or "." not in name or any(
            not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
            for label in name.split(".")
        ):
            raise ValueError(f"Invalid gateway hostname: {name}")
    return names


class HealthHistory:
    def __init__(self, path):
        self.path = path
        with closing(sqlite3.connect(self.path)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("""CREATE TABLE IF NOT EXISTS state (
                hostname TEXT PRIMARY KEY, path TEXT NOT NULL, status TEXT NOT NULL,
                since REAL NOT NULL, checked REAL NOT NULL, pending REAL)""")
            schema = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='events'").fetchone()
            if schema and "AUTOINCREMENT" not in schema[0].upper():
                columns = [column[1] for column in db.execute("PRAGMA table_info(events)")]
                if columns != ["id", "hostname", "path", "time", "status", "duration", "detail"]:
                    raise sqlite3.DatabaseError("Unsupported health history schema")
                db.execute("""CREATE TABLE events_migration (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, hostname TEXT NOT NULL, path TEXT NOT NULL,
                    time REAL NOT NULL, status TEXT NOT NULL, duration REAL, detail TEXT NOT NULL)""")
                db.execute("INSERT INTO events_migration SELECT id,hostname,path,time,status,duration,detail FROM events")
                db.execute("DROP TABLE events")
                db.execute("ALTER TABLE events_migration RENAME TO events")
            elif not schema:
                db.execute("""CREATE TABLE events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, hostname TEXT NOT NULL, path TEXT NOT NULL,
                    time REAL NOT NULL, status TEXT NOT NULL, duration REAL, detail TEXT NOT NULL)""")
            db.execute("CREATE INDEX IF NOT EXISTS events_time ON events(time DESC, id DESC)")
            db.execute("CREATE INDEX IF NOT EXISTS events_hostname ON events(hostname)")
            alerts_exist = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='alerts'").fetchone()
            db.execute("""CREATE TABLE IF NOT EXISTS alerts (
                id INTEGER PRIMARY KEY AUTOINCREMENT, hostname TEXT NOT NULL, path TEXT NOT NULL,
                started REAL NOT NULL, status TEXT NOT NULL, ended REAL, detail TEXT NOT NULL,
                acknowledged REAL)""")
            db.execute("CREATE INDEX IF NOT EXISTS alerts_status ON alerts(status, acknowledged)")
            db.execute("CREATE INDEX IF NOT EXISTS alerts_acknowledged ON alerts(acknowledged, id DESC)")
            db.execute("CREATE INDEX IF NOT EXISTS alerts_hostname ON alerts(hostname)")
            if not alerts_exist:
                db.execute("""INSERT INTO alerts(hostname,path,started,status,detail)
                    SELECT s.hostname,s.path,s.since,'active',coalesce(
                        (SELECT e.detail FROM events e WHERE e.hostname=s.hostname AND e.path=s.path
                         AND e.status='failed' AND e.time=s.since ORDER BY e.id DESC LIMIT 1), 'Probe failed')
                    FROM state s WHERE s.status='failed'""")
            for hostname, path, status, since, checked in db.execute(
                "SELECT hostname, path, status, since, checked FROM state WHERE status != 'unknown'"
            ).fetchall():
                duration = max(0, checked - since) if status == "failed" else None
                db.execute("INSERT INTO events(hostname,path,time,status,duration,detail) VALUES(?,?,?,?,?,?)",
                           (hostname, path, checked, "unknown", duration, "Monitoring interrupted"))
                if status == "failed":
                    db.execute("UPDATE alerts SET status='unknown',ended=? WHERE hostname=? AND status='active'",
                               (checked, hostname))
            db.execute("UPDATE state SET status = 'unknown', since = checked, pending = NULL")

    def update(self, results):
        with closing(sqlite3.connect(self.path)) as db, db:
            for item in results:
                hostname, path, checked = item["hostname"], item["path"], item["checked"]
                state = db.execute("SELECT path,status,since,checked,pending FROM state WHERE hostname = ?",
                                   (hostname,)).fetchone()
                if state:
                    old_path, status, since, previous, pending = state
                    if old_path != path or checked < previous or checked - previous > HEALTH_INTERVAL + HEALTH_TIMEOUT + 30:
                        if status != "unknown":
                            duration = max(0, previous - since) if status == "failed" else None
                            db.execute("INSERT INTO events(hostname,path,time,status,duration,detail) VALUES(?,?,?,?,?,?)",
                                       (hostname, old_path, previous, "unknown", duration, "Monitoring gap or probe path changed"))
                            if status == "failed":
                                db.execute("UPDATE alerts SET status='unknown',ended=? WHERE hostname=? AND status='active'",
                                           (previous, hostname))
                        status, since, pending = "unknown", checked, None
                else:
                    status, since, pending = "unknown", checked, None
                next_status = status
                transition_time = checked
                duration = None
                detail = ""
                if item["reachable"]:
                    next_status, pending = "reachable", None
                    if status == "failed":
                        duration = max(0, checked - since)
                        detail = "Recovered"
                elif status != "failed":
                    if pending is None:
                        pending = checked
                    else:
                        next_status, transition_time, pending = "failed", pending, None
                        detail = (item.get("error") or "Probe failed")[:256]
                if next_status != status:
                    since = transition_time
                    db.execute("INSERT INTO events(hostname,path,time,status,duration,detail) VALUES(?,?,?,?,?,?)",
                               (hostname, path, transition_time, next_status, duration, detail))
                    if next_status == "failed":
                        db.execute("INSERT INTO alerts(hostname,path,started,status,detail) VALUES(?,?,?,'active',?)",
                                   (hostname, path, transition_time, detail))
                    elif status == "failed" and next_status == "reachable":
                        db.execute("UPDATE alerts SET status='recovered',ended=? WHERE hostname=? AND status='active'",
                                   (checked, hostname))
                db.execute("""INSERT INTO state(hostname,path,status,since,checked,pending) VALUES(?,?,?,?,?,?)
                    ON CONFLICT(hostname) DO UPDATE SET path=excluded.path,status=excluded.status,
                    since=excluded.since,checked=excluded.checked,pending=excluded.pending""",
                           (hostname, path, next_status, since, checked, pending))
            cutoff = health_history_cutoff(time.time())
            db.execute("DELETE FROM events WHERE time < ?", (cutoff,))
            db.execute("DELETE FROM state WHERE checked < ?", (cutoff,))
            db.execute("""DELETE FROM alerts WHERE acknowledged IS NOT NULL AND status != 'active'
                          AND max(ended, acknowledged) < ?""", (cutoff,))

    def alerts(self, query):
        allowed = {"view", "page", "anchor", "page_size", "hostname", "status", "acknowledgment", "start", "end"}
        if set(query) - allowed or any(len(values) != 1 for values in query.values()):
            raise ValueError("Invalid alerts query")
        values = {key: items[0] for key, items in query.items()}
        view = values.get("view", "active")
        if view not in {"active", "history"}:
            raise ValueError("Invalid alert view")
        if view == "active" and set(values) - {"view", "page", "anchor"}:
            raise ValueError("Filters apply only to alert history")
        page = values.get("page", "1")
        anchor = values.get("anchor")
        if not re.fullmatch(r"[1-9]\d{0,6}", page):
            raise ValueError("Invalid page")
        validate_history_anchor(anchor)
        if values.get("page_size", "25") not in {"25", "50", "100"}:
            raise ValueError("Invalid page size")
        size = int(values.get("page_size", "25"))
        hostname, status, acknowledgment = (values.get(key, "") for key in ("hostname", "status", "acknowledgment"))
        if len(hostname) > 253 or any(ord(char) < 32 for char in hostname):
            raise ValueError("Invalid hostname filter")
        if status not in {"", "recovered", "unknown"} or acknowledgment not in {"", "acknowledged", "unacknowledged"}:
            raise ValueError("Invalid alert filter")
        dates = history_date_range(values)
        uri = self.path.resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            unacknowledged = db.execute("SELECT count(*) FROM alerts WHERE acknowledged IS NULL").fetchone()[0]
            latest = db.execute("""SELECT hostname,path,status,detail FROM alerts WHERE acknowledged IS NULL
                                   ORDER BY id DESC LIMIT 1""").fetchone()
            if anchor is None:
                anchor = str(db.execute("SELECT coalesce(max(id), 0) FROM alerts").fetchone()[0])
            clauses = ["id <= ?", "(acknowledged IS NULL OR status='active')" if view == "active" else "status != 'active'"]
            params = [int(anchor)]
            for column, value in (("hostname", hostname), ("status", status)):
                if value:
                    clauses.append(f"{column} = ?")
                    params.append(value)
            if acknowledgment:
                clauses.append("acknowledged IS NOT NULL" if acknowledgment == "acknowledged" else "acknowledged IS NULL")
            for operator, value in zip((">=", "<"), dates):
                if value is not None:
                    clauses.append(f"started {operator} ?")
                    params.append(value)
            where = " WHERE " + " AND ".join(clauses)
            total = db.execute("SELECT count(*) FROM alerts" + where, params).fetchone()[0]
            pages = max(1, (total + size - 1) // size)
            page = min(int(page), pages)
            rows = db.execute("SELECT id,hostname,path,started,status,ended,detail,acknowledged FROM alerts" + where +
                              " ORDER BY id DESC LIMIT ? OFFSET ?", (*params, size, (page - 1) * size)).fetchall()
            apps = ([row[0] for row in db.execute("""SELECT DISTINCT hostname FROM alerts
                     WHERE id <= ? AND status != 'active' ORDER BY hostname""", (int(anchor),))]
                    if view == "history" else None)
        alerts = [dict(zip(("id", "hostname", "path", "started", "status", "ended", "detail", "acknowledged"), row))
                  for row in rows]
        for alert in alerts:
            alert["id"] = str(alert["id"])
        result = {"alerts": alerts, "total": total, "page": page, "pages": pages, "anchor": anchor,
                  "unacknowledged": unacknowledged,
                  "latest": dict(zip(("hostname", "path", "status", "detail"), latest)) if latest else None}
        if apps is not None:
            result["apps"] = apps
        return result

    def acknowledge(self, alert_id):
        uri = self.path.resolve().as_uri() + "?mode=rw"
        with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db, db:
            result = db.execute("UPDATE alerts SET acknowledged=coalesce(acknowledged, ?) WHERE id=?",
                                (time.time(), alert_id))
            return result.rowcount == 1

    def snapshot(self):
        with closing(sqlite3.connect(self.path)) as db:
            states = {hostname: {"status": status, "since": since, "checked": checked}
                      for hostname, status, since, checked in db.execute(
                          "SELECT hostname,status,since,checked FROM state")}
            events = [{"hostname": hostname, "path": path, "time": when, "status": status,
                       "duration": duration, "detail": detail}
                      for hostname, path, when, status, duration, detail in db.execute(
                          "SELECT hostname,path,time,status,duration,detail FROM events ORDER BY time DESC, id DESC LIMIT ?",
                          (HEALTH_HISTORY_LIMIT,))]
        return {"states": states, "events": events, "error": None}

    def page(self, query):
        allowed = {"page", "page_size", "hostname", "status", "start", "end", "anchor"}
        if set(query) - allowed or any(len(values) != 1 for values in query.values()):
            raise ValueError("Invalid health history query")
        values = {key: items[0] for key, items in query.items()}
        if not re.fullmatch(r"[1-9]\d{0,6}", values.get("page", "1")):
            raise ValueError("Invalid page")
        page = int(values.get("page", "1"))
        if values.get("page_size", "25") not in {"25", "50", "100"}:
            raise ValueError("Invalid page size")
        size = int(values.get("page_size", "25"))
        hostname = values.get("hostname", "")
        status = values.get("status", "")
        if len(hostname) > 253 or any(ord(char) < 32 for char in hostname):
            raise ValueError("Invalid hostname filter")
        if status not in {"", "failed", "reachable", "unknown"}:
            raise ValueError("Invalid change filter")
        dates = history_date_range(values)
        anchor = values.get("anchor")
        validate_history_anchor(anchor)
        uri = self.path.resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            if anchor is None:
                anchor = str(db.execute("SELECT coalesce(max(id), 0) FROM events").fetchone()[0])
            clauses, params = ["id <= ?"], [int(anchor)]
            for column, value in (("hostname", hostname), ("status", status)):
                if value:
                    clauses.append(f"{column} = ?")
                    params.append(value)
            for operator, value in zip((">=", "<"), dates):
                if value is not None:
                    clauses.append(f"time {operator} ?")
                    params.append(value)
            where = " WHERE " + " AND ".join(clauses)
            total = db.execute("SELECT count(*) FROM events" + where, params).fetchone()[0]
            pages = max(1, (total + size - 1) // size)
            page = min(page, pages)
            rows = db.execute(
                "SELECT hostname,path,time,status,duration,detail FROM events" + where +
                " ORDER BY time DESC,id DESC LIMIT ? OFFSET ?", (*params, size, (page - 1) * size)
            ).fetchall()
            apps = [row[0] for row in db.execute("SELECT DISTINCT hostname FROM events WHERE id <= ? ORDER BY hostname",
                                                 (int(anchor),))]
            names = list({row[0] for row in rows})
            states = {}
            if names:
                placeholders = ",".join("?" for _ in names)
                states = {name: {"status": state, "since": since, "checked": checked}
                          for name, state, since, checked in db.execute(
                              "SELECT hostname,status,since,checked FROM state WHERE hostname IN (" + placeholders + ")",
                              names)}
        events = [dict(zip(("hostname", "path", "time", "status", "duration", "detail"), row)) for row in rows]
        return {"events": events, "states": states, "apps": apps, "total": total,
                "page": page, "pages": pages, "anchor": anchor}


class HealthChecks:
    def __init__(self, address, port, hostnames, enabled=False, overrides="{}", cafile=None, history_path=None):
        self.address = str(ipaddress.IPv4Address(address))
        self.port = int(port)
        if not 1 <= self.port <= 65535:
            raise ValueError("Invalid health-check gateway port")
        self.enabled = enabled
        settings = json.loads(overrides)
        if not isinstance(settings, dict) or set(settings) - set(hostnames):
            raise ValueError("Health-check overrides must refer only to enabled gateway hostnames")
        self.probes = []
        for hostname in hostnames:
            config = settings.get(hostname, {})
            if not isinstance(config, dict) or set(config) - {"path", "statuses"}:
                raise ValueError(f"Invalid health-check settings for {hostname}")
            path = config.get("path", "/")
            statuses = config.get("statuses", DEFAULT_HEALTH_STATUSES)
            if (not isinstance(path, str) or not path.startswith("/") or path.startswith("//")
                    or len(path) > 1024 or any(ord(char) < 33 or ord(char) > 126 or char in "\\?#" for char in path)):
                raise ValueError(f"Invalid health-check path for {hostname}")
            if (not isinstance(statuses, (list, tuple)) or not statuses or len(statuses) > 400
                    or any(type(code) is not int or not 200 <= code <= 599 for code in statuses)):
                raise ValueError(f"Invalid expected HTTP statuses for {hostname}")
            self.probes.append((hostname, path, statuses))
        self.context = ssl.create_default_context(cafile=cafile) if enabled else None
        self.results = []
        self.lock = threading.Lock()
        self.history_path = history_path
        self.history = None
        self.history_data = {"states": {}, "events": [], "error": None}
        if self.history_path is not None:
            self.update_history([])

    def update_history(self, results):
        try:
            if self.history is None:
                self.history = HealthHistory(self.history_path)
            self.history.update(results)
            self.history_data = self.history.snapshot()
        except (OSError, sqlite3.Error) as exc:
            print(f"Health-check history unavailable: {exc}", file=sys.stderr, flush=True)
            self.history = None
            self.history_data = {"states": {}, "events": [], "error": "History storage unavailable; check dashboard logs."}

    def probe(self, config):
        hostname, path, statuses = config
        started = time.monotonic()
        deadline = started + HEALTH_TIMEOUT
        result = {"hostname": hostname, "path": path, "checked": time.time(), "reachable": False,
                  "http_status": None, "latency_ms": None, "certificate_expires": None,
                  "certificate_error": None, "error": None}

        def remaining():
            duration = deadline - time.monotonic()
            if duration <= 0:
                raise TimeoutError("Health-check deadline exceeded")
            return duration

        try:
            with socket.create_connection((self.address, self.port), timeout=remaining()) as raw:
                with self.context.wrap_socket(raw, server_hostname=hostname, do_handshake_on_connect=False) as conn:
                    conn.settimeout(remaining())
                    conn.do_handshake()
                    expiry = conn.getpeercert().get("notAfter")
                    if expiry is None:
                        raise ValueError("Verified certificate has no expiry timestamp")
                    result["certificate_expires"] = ssl.cert_time_to_seconds(expiry)
                    host = hostname if self.port == 443 else f"{hostname}:{self.port}"
                    request = f"GET {path} HTTP/1.1\r\nHost: {host}\r\nUser-Agent: BloomingEdge-Health/1\r\nConnection: close\r\n\r\n"
                    conn.settimeout(remaining())
                    conn.sendall(request.encode("ascii"))
                    headers = bytearray()
                    while b"\r\n\r\n" not in headers:
                        conn.settimeout(remaining())
                        part = conn.recv(min(4096, 16384 - len(headers)))
                        if not part:
                            raise ValueError("Incomplete HTTP response headers")
                        headers.extend(part)
                        if len(headers) >= 16384 and b"\r\n\r\n" not in headers:
                            raise ValueError("HTTP response headers exceed 16 KiB")
                    status_line = bytes(headers).split(b"\r\n", 1)[0]
                    match = re.fullmatch(rb"HTTP/1\.[01] ([1-5][0-9]{2})(?: [^\r\n]*)?", status_line)
                    if match is None:
                        raise ValueError("Invalid HTTP response status")
                    code = int(match[1])
                    result["http_status"] = code
                    result["reachable"] = code in statuses
                    if not result["reachable"]:
                        result["error"] = f"Unexpected HTTP status {code}"
        except ssl.SSLCertVerificationError as exc:
            if exc.verify_code == 10:  # OpenSSL: X509_V_ERR_CERT_HAS_EXPIRED
                result["certificate_error"] = "expired"
            result["error"] = str(exc)
        except (OSError, ValueError) as exc:
            result["error"] = str(exc)
        result["checked"] = time.time()
        result["latency_ms"] = round((time.monotonic() - started) * 1000, 1)
        return result

    def check(self):
        if not self.enabled:
            return
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(self.probe, self.probes))
        with self.lock:
            self.results = results
            if self.history_path is not None:
                self.update_history(results)

    def snapshot(self):
        with self.lock:
            results = [dict(item) for item in self.results]
            history = self.history_data
        return {"enabled": self.enabled, "interval_seconds": HEALTH_INTERVAL,
                "timeout_seconds": HEALTH_TIMEOUT, "hostnames": [item[0] for item in self.probes],
                "results": results, "history": history}

    def run(self):
        while True:
            if self.enabled:
                self.check()
            elif self.history_path is not None:
                with self.lock:
                    self.update_history([])
            time.sleep(HEALTH_INTERVAL)


def parse_connections(text, address, port):
    """Count IPv4 sockets matching the exact local endpoint."""
    encoded = ipaddress.IPv4Address(address).packed[::-1].hex().upper()
    endpoint = f"{encoded}:{port:04X}"
    listening = False
    established = 0
    lines = text.splitlines()
    if not lines or not {"local_address", "st"}.issubset(lines[0].split()):
        raise ValueError("Malformed IPv4 socket table header")
    for line in lines[1:]:
        fields = line.split()
        if len(fields) < 4:
            raise ValueError("Malformed IPv4 socket table")
        if fields[1].upper() == endpoint:
            listening |= fields[3] == "0A"
            established += fields[3] == "01"
    return listening, established


def parse_interface(text, interface):
    for line in text.splitlines()[2:]:
        name, separator, values = line.partition(":")
        if separator and name.strip() == interface:
            fields = values.split()
            if len(fields) < 16:
                raise ValueError("Malformed interface counters")
            return int(fields[0]), int(fields[8])
    raise ValueError(f"Interface {interface} not found")


class Sampler:
    def __init__(self, address, port, interface, proc=Path("/proc/net"), site_code="", netbird_interface=""):
        self.address = str(ipaddress.IPv4Address(address))
        self.port = int(port)
        if not 1 <= self.port <= 65535:
            raise ValueError("Gateway port must be between 1 and 65535")
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", interface):
            raise ValueError("Invalid interface name")
        if site_code and not re.fullmatch(r"[A-Z][A-Z0-9_-]{1,15}", site_code):
            raise ValueError("Invalid dashboard site code")
        self.interface = interface
        if netbird_interface and not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", netbird_interface):
            raise ValueError("Invalid NetBird interface name")
        self.netbird_interface = netbird_interface
        self.site_code = site_code
        self.proc = proc
        self.history = deque(maxlen=HISTORY_LIMIT)
        self.previous = None
        self.previous_netbird = None
        self.previous_gateway = None
        self.lock = threading.Lock()
        self.health = None
        self.desired_deployment = {}

    def sample(self):
        now = time.time()
        monotonic = time.monotonic()
        result = {
            "time": now, "listening": None, "connections": None,
            "rx_bytes_per_second": None, "tx_bytes_per_second": None, "errors": [],
            "gateway_upload_bytes_per_second": None, "gateway_download_bytes_per_second": None,
            "gateway_upload_bytes": None, "gateway_download_bytes": None,
            "gateway_active_connections": None, "gateway_cpu_percent": None,
            "gateway_throttled_seconds_per_second": None, "gateway_throttled_periods": None,
            "gateway_status": "Connection logging disabled; enable it for gateway metrics.",
            "gateway_deployment": None, "gateway_uptime_seconds": None,
            "gateway_errors": [], "netbird_errors": [],
            "netbird_rx_bytes_per_second": None, "netbird_tx_bytes_per_second": None,
        }
        try:
            result["listening"], result["connections"] = parse_connections(
                (self.proc / "tcp").read_text(), self.address, self.port
            )
        except (OSError, ValueError) as exc:
            result["errors"].append(f"IPv4 listener metrics unavailable: {exc}")
        try:
            rx, tx = parse_interface((self.proc / "dev").read_text(), self.interface)
            if self.previous is not None:
                previous_time, previous_rx, previous_tx = self.previous
                elapsed = monotonic - previous_time
                if elapsed > 0 and rx >= previous_rx and tx >= previous_tx:
                    result["rx_bytes_per_second"] = (rx - previous_rx) / elapsed
                    result["tx_bytes_per_second"] = (tx - previous_tx) / elapsed
                else:
                    result["errors"].append("Interface counters reset; waiting for another sample")
            self.previous = (monotonic, rx, tx)
        except (OSError, ValueError) as exc:
            self.previous = None
            result["errors"].append(f"Interface throughput unavailable: {exc}")
        if self.netbird_interface:
            try:
                rx, tx = parse_interface((self.proc / "dev").read_text(), self.netbird_interface)
                if self.previous_netbird is not None:
                    previous_time, previous_rx, previous_tx = self.previous_netbird
                    elapsed = monotonic - previous_time
                    if elapsed > 0 and rx >= previous_rx and tx >= previous_tx:
                        result["netbird_rx_bytes_per_second"] = (rx - previous_rx) / elapsed
                        result["netbird_tx_bytes_per_second"] = (tx - previous_tx) / elapsed
                    else:
                        result["netbird_errors"].append("NetBird interface counters reset; waiting for another sample")
                self.previous_netbird = (monotonic, rx, tx)
            except (OSError, ValueError) as exc:
                self.previous_netbird = None
                result["netbird_errors"].append(f"NetBird interface throughput unavailable: {exc}")
        if AUDIT_ENABLED:
            self.sample_gateway(result, now)
        with self.lock:
            self.history.append(result)
        return result

    def sample_gateway(self, result, now):
        try:
            item = gateway_metrics(AUDIT_DIR, now)
            result["gateway_uptime_seconds"] = item["uptime_seconds"]
            result["gateway_deployment"] = item.get("deployment")
            result["gateway_upload_bytes"] = item["upload_bytes"]
            result["gateway_download_bytes"] = item["download_bytes"]
            result["gateway_active_connections"] = item["active_connections"]
            if item.get("cpu") is None:
                result["gateway_errors"].append(f"Gateway CPU metrics unavailable: {item.get('cpu_error') or 'requires cgroup v2 CPU counters'}")
            previous = self.previous_gateway
            result["gateway_status"] = "Waiting for another gateway snapshot"
            if previous is not None and previous["instance"] == item["instance"]:
                elapsed = item["uptime_seconds"] - previous["uptime_seconds"]
                if elapsed == 0:
                    result["gateway_status"] = "Waiting for a new gateway snapshot"
                    return
                if elapsed > 0 and all(item[key] >= previous[key] for key in ("upload_bytes", "download_bytes")):
                    result["gateway_status"] = "Approved TLS streams · active connections included"
                    for direction in ("upload", "download"):
                        result[f"gateway_{direction}_bytes_per_second"] = (
                            item[f"{direction}_bytes"] - previous[f"{direction}_bytes"]
                        ) / elapsed
                    cpu, old_cpu = item.get("cpu"), previous.get("cpu")
                    if cpu is not None and old_cpu is not None:
                        if all(cpu[key] >= old_cpu[key] for key in ("usage_usec", "throttled_usec", "nr_throttled")):
                            result["gateway_cpu_percent"] = (cpu["usage_usec"] - old_cpu["usage_usec"]) / elapsed / 10000
                            result["gateway_throttled_seconds_per_second"] = (
                                cpu["throttled_usec"] - old_cpu["throttled_usec"]
                            ) / elapsed / 1e6
                            result["gateway_throttled_periods"] = cpu["nr_throttled"] - old_cpu["nr_throttled"]
                        else:
                            result["gateway_errors"].append("Gateway CPU counters reset")
                else:
                    result["gateway_errors"].append("Gateway counters reset; waiting for another snapshot")
            elif previous is not None:
                result["gateway_errors"].append("Gateway restarted; waiting for another snapshot")
            self.previous_gateway = item
        except (OSError, ValueError, UnicodeError) as exc:
            self.previous_gateway = None
            result["gateway_status"] = "Gateway metrics unavailable"
            result["gateway_errors"].append(f"Gateway throughput unavailable: {exc}")

    def snapshot(self):
        with self.lock:
            history = list(self.history)
        return {
            "listener": f"{self.address}:{self.port}",
            "interface": self.interface,
            "netbird_interface": self.netbird_interface or None,
            "gateway_metrics_enabled": AUDIT_ENABLED,
            "site_code": self.site_code or None,
            "interval_seconds": INTERVAL,
            "history": history,
            "health_checks": self.health.snapshot() if self.health is not None else {"enabled": False, "results": []},
            "desired_deployment": self.desired_deployment,
        }

    def run(self):
        while True:
            time.sleep(INTERVAL)
            self.sample()


def audit_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise ValueError("Audit file is not a regular file")
    return os.fdopen(fd, "rb")


def gateway_metrics(directory, now):
    with audit_file(directory / "status.json") as file:
        raw = file.read(65537)
    if len(raw) > 65536:
        raise ValueError("Gateway status is too large")
    status = json.loads(raw)
    if not isinstance(status, dict):
        raise ValueError("Invalid gateway status")
    item = status.get("gateway_metrics")
    if not isinstance(item, dict):
        raise ValueError("No gateway snapshots; rebuild the gateway with throughput instrumentation")
    for timestamp in (status.get("updated"), item.get("received"), item.get("time")):
        if type(timestamp) not in (float, int) or not 0 <= now - timestamp <= 20:
            raise ValueError("Gateway snapshot is stale or has an invalid timestamp")
    if not isinstance(item.get("instance"), str) or not item["instance"] or item["instance"] != status.get("producer_instance"):
        raise ValueError("Invalid gateway producer instance")
    for key in ("upload_bytes", "download_bytes", "active_connections"):
        if type(item.get(key)) is not int or not 0 <= item[key] <= 2**64 - 1:
            raise ValueError(f"Invalid gateway counter: {key}")
    uptime = item.get("uptime_seconds")
    if type(uptime) not in (float, int) or not 0 < uptime < math.inf:
        raise ValueError("Invalid gateway uptime")
    cpu = item.get("cpu")
    if cpu is not None:
        if not isinstance(cpu, dict) or any(
            type(cpu.get(key)) is not int or not 0 <= cpu[key] <= 2**64 - 1
            for key in ("usage_usec", "throttled_usec", "nr_throttled")
        ):
            raise ValueError("Invalid gateway CPU counters")
    deployment = item.get("deployment")
    if deployment is not None:
        fields = {"caddy_version", "l4_revision", "build_revision", "hostnames", "listener",
                  "upstream", "cpu_limit", "memory_limit", "pids_limit"}
        if not isinstance(deployment, dict) or set(deployment) != fields or any(
            not isinstance(value, str) or len(value) > (8192 if key == "hostnames" else 255)
            or any(ord(char) < 32 for char in value) for key, value in deployment.items()
        ):
            raise ValueError("Invalid gateway deployment metadata")
    return item


def audit_events(directory, before=None):
    cursor_name = None
    cursor_offset = None
    if before is not None:
        cursor_name, separator, offset = before.partition(":")
        if not separator or not AUDIT_SEGMENT.fullmatch(cursor_name) or not re.fullmatch(r"\d{1,12}", offset):
            raise ValueError("Invalid connection log cursor")
        cursor_offset = int(offset)
    segments = []
    with os.scandir(directory) as entries:
        for entry in entries:
            if AUDIT_SEGMENT.fullmatch(entry.name):
                segments.append(entry.name)
                if len(segments) > 10000:
                    raise OSError("Too many connection log segments")
    segments.sort(reverse=True)
    if cursor_name is not None:
        if cursor_name not in segments:
            raise OSError("Connection log cursor expired; return to the newest events")
        segments = segments[segments.index(cursor_name):]
    events = []
    budget = AUDIT_READ_LIMIT
    for name in segments:
        with audit_file(directory / name) as file:
            size = os.fstat(file.fileno()).st_size
            end = cursor_offset if name == cursor_name else size
            if end > size:
                raise ValueError("Invalid connection log cursor offset")
            while end > 0 and budget > 0:
                start = max(0, end - min(65536, budget))
                file.seek(start)
                data = file.read(end - start)
                if data and not data.endswith(b"\n"):
                    raise ValueError("Incomplete connection log event")
                budget -= len(data)
                if start:
                    newline = data.find(b"\n")
                    if newline < 0:
                        raise ValueError("Invalid connection log segment")
                    start += newline + 1
                    data = data[newline + 1:]
                rows = []
                position = start
                for line in data.splitlines(keepends=True):
                    if line.endswith(b"\n"):
                        if len(line) > 4096:
                            raise ValueError("Oversized connection log event")
                        rows.append((position, json.loads(line)))
                    position += len(line)
                for position, event in reversed(rows):
                    if not isinstance(event, dict):
                        raise ValueError("Invalid connection log event")
                    events.append(event)
                    if len(events) == AUDIT_PAGE_SIZE:
                        return events, f"{name}:{position}"
                end = start
            if end > 0:
                return events, f"{name}:{end}"
        cursor_offset = None
    return events, None


def audit_snapshot(directory, enabled, before=None, include_events=True):
    if not enabled:
        return {"enabled": False, "events": [], "next": None, "warnings": []}
    warnings = []
    status = None
    try:
        with audit_file(directory / "status.json") as file:
            raw = file.read(65537)
        if len(raw) > 65536:
            raise ValueError("Connection log status is too large")
        status = json.loads(raw)
        now = time.time()
        if not isinstance(status, dict) or not isinstance(status.get("updated"), (int, float)):
            raise ValueError("Invalid connection log status")
        if not 0 <= now - status["updated"] <= 20:
            warnings.append("Collector status is stale or has an invalid timestamp.")
        producer_updated = status.get("producer_updated")
        if not isinstance(producer_updated, (int, float)) or not 0 <= now - producer_updated <= 20:
            warnings.append("Gateway log producer is not reporting.")
        if status.get("producer_dropped") or status.get("collector_dropped"):
            warnings.append("Connection events were lost; counters reset on restart.")
        if status.get("error"):
            warnings.append("Connection log storage reported an error.")
        if status.get("index_error"):
            warnings.append(f"Connection log index unavailable: {status['index_error']}")
    except (OSError, ValueError, UnicodeError) as exc:
        warnings.append(f"Connection log status unavailable: {exc}")
    events, cursor = [], None
    if include_events:
        try:
            events, cursor = audit_events(directory, before)
        except OSError as exc:
            warnings.append(f"Connection log unavailable: {exc}")
    return {"enabled": True, "events": events, "next": cursor, "warnings": warnings, "status": status}


def audit_storage(directory, enabled):
    if not enabled:
        return {"available": False, "reason": "Connection logging is not enabled."}
    status = audit_snapshot(directory, enabled, include_events=False).get("status")
    if not isinstance(status, dict):
        return {"available": False, "reason": "Collector status is unavailable."}
    updated = status.get("updated")
    if type(updated) not in (int, float) or not 0 <= time.time() - updated <= 20:
        return {"available": False, "reason": "Collector status is stale or invalid."}
    storage = status.get("storage")
    if not isinstance(storage, dict):
        return {"available": False, "reason": "Collector does not report storage usage; rebuild and redeploy it."}
    used, limit = storage.get("used_bytes"), storage.get("limit_bytes")
    if type(used) is not int or type(limit) is not int or not 0 <= used <= limit or limit <= 0:
        return {"available": False, "reason": "Collector storage usage is invalid."}
    return {"available": True, "used_bytes": used, "limit_bytes": limit}


def indexed_audit_page(directory, query):
    allowed = {"page", "page_size", "endpoint", "target", "start", "end", "anchor"}
    if set(query) - allowed or any(len(values) != 1 for values in query.values()):
        raise ValueError("Invalid connection log query")
    values = {key: items[0] for key, items in query.items()}
    if not re.fullmatch(r"[1-9]\d{0,6}", values.get("page", "1")):
        raise ValueError("Invalid page")
    page = int(values.get("page", "1"))
    if values.get("page_size", "25") not in {"25", "50", "100"}:
        raise ValueError("Invalid page size")
    size = int(values.get("page_size", "25"))
    endpoint = values.get("endpoint", "").strip()
    target = values.get("target", "").strip()
    if len(endpoint) > 255 or len(target) > 253:
        raise ValueError("Invalid filter")
    dates = []
    for key in ("start", "end"):
        value = values.get(key, "")
        try:
            number = float(value) if value else None
        except ValueError:
            raise ValueError("Invalid timestamp") from None
        if number is not None and (not math.isfinite(number) or not 0 <= number <= 253402300800):
            raise ValueError("Invalid timestamp")
        dates.append(number)
    if dates[0] is not None and dates[1] is not None and dates[0] > dates[1]:
        raise ValueError("Invalid time range")
    anchor = values.get("anchor")
    if anchor:
        name, separator, offset = anchor.partition(":")
        if not separator or not AUDIT_SEGMENT.fullmatch(name) or not re.fullmatch(r"\d{1,12}", offset):
            raise ValueError("Invalid index anchor")
    elif anchor == "":
        raise ValueError("Invalid index anchor")
    uri = (directory / "index" / "events.sqlite3").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        ready = db.execute("SELECT ready FROM state WHERE id = 1").fetchone()
        if not ready or not ready[0]:
            return {"indexing": True, "events": [], "total": 0, "page": 1, "pages": 1, "anchor": None}
        if anchor is None:
            newest = db.execute("SELECT segment, offset FROM events ORDER BY segment DESC, offset DESC LIMIT 1").fetchone()
            anchor = f"{newest[0]}:{newest[1]}" if newest else None
        clauses, params = [], []
        if anchor:
            name, offset = anchor.split(":")
            clauses.append("(segment, offset) <= (?, ?)")
            params.extend((name, int(offset)))
        for column, value in (("remote", endpoint), ("server_name", target)):
            if value:
                clauses.append(f"instr(lower({column}), lower(?)) > 0")
                params.append(value)
        for op, value in zip((">=", "<"), dates):
            if value is not None:
                clauses.append(f"time {op} ?")
                params.append(value)
        where = " WHERE " + " AND ".join(clauses) if clauses else ""
        total = db.execute("SELECT count(*) FROM events" + where, params).fetchone()[0]
        pages = max(1, (total + size - 1) // size)
        page = min(page, pages)
        rows = db.execute(
            "SELECT time, type, remote, server_name FROM events" + where +
            " ORDER BY segment DESC, offset DESC LIMIT ? OFFSET ?", (*params, size, (page - 1) * size)
        ).fetchall()
    events = [dict(zip(("time", "type", "remote", "server_name"), row)) for row in rows]
    return {"indexing": False, "events": events, "total": total, "page": page, "pages": pages, "anchor": anchor}


class Handler(BaseHTTPRequestHandler):
    sampler = None

    def health_history(self):
        checks = self.sampler.health
        if checks is None:
            raise sqlite3.DatabaseError("Health history is not configured")
        with checks.lock:
            history = checks.history
        if history is None:
            raise sqlite3.DatabaseError("Health history is unavailable")
        return history

    def address_string(self):
        return "local-proxy"

    def log_request(self, code="-", size="-"):
        self.log_message('"%s %s %s" %s %s', self.command, urlsplit(self.path).path, self.request_version, str(code), str(size))

    def do_GET(self):
        url = urlsplit(self.path)
        if self.path == "/api/metrics":
            data = json.dumps(self.sampler.snapshot(), allow_nan=False).encode()
            content_type = "application/json"
        elif self.path == "/api/connection-storage":
            data = json.dumps(audit_storage(AUDIT_DIR, AUDIT_ENABLED), allow_nan=False).encode()
            content_type = "application/json"
        elif url.path in {"/api/health-history", "/api/alerts"}:
            try:
                history = self.health_history()
                query = parse_qs(url.query, keep_blank_values=True)
                result = history.page(query) if url.path == "/api/health-history" else history.alerts(query)
                data = json.dumps(result, allow_nan=False).encode()
            except (ValueError, UnicodeError):
                self.send_error(400, "Invalid dashboard query")
                return
            except (OSError, sqlite3.Error) as exc:
                self.log_error("Dashboard history query unavailable: %s", exc)
                self.send_error(503, "Dashboard history unavailable")
                return
            content_type = "application/json"
        elif url.path == "/api/connections":
            query = parse_qs(url.query, keep_blank_values=True)
            try:
                if "page" in query:
                    snapshot = audit_snapshot(AUDIT_DIR, AUDIT_ENABLED, include_events=False)
                    if AUDIT_ENABLED:
                        snapshot.update(indexed_audit_page(AUDIT_DIR, query))
                else:
                    if set(query) - {"before"} or any(len(values) != 1 for values in query.values()):
                        raise ValueError("Invalid connection log query")
                    snapshot = audit_snapshot(AUDIT_DIR, AUDIT_ENABLED, query.get("before", [None])[0])
                data = json.dumps(snapshot, allow_nan=False).encode()
            except (ValueError, UnicodeError):
                self.send_error(400, "Invalid connection log data or cursor")
                return
            except sqlite3.Error:
                self.send_error(503, "Connection log index unavailable")
                return
            content_type = "application/json"
        elif self.path in ASSETS:
            filename, content_type = ASSETS[self.path]
            try:
                data = (ROOT / filename).read_bytes()
            except OSError:
                self.send_error(500, "Dashboard asset unavailable")
                return
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", "default-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        match = re.fullmatch(r"/api/alerts/([1-9]\d{0,18})/acknowledge", self.path)
        if not match or int(match[1]) > 2**63 - 1:
            self.send_error(404)
            return
        hosts = self.headers.get_all("Host", [])
        origins = self.headers.get_all("Origin", [])
        actions = self.headers.get_all("X-Gateway-Action", [])
        if (len(hosts) != 1 or len(origins) != 1 or origins[0].lower() != f"https://{hosts[0]}".lower()
                or actions != ["acknowledge"]):
            self.send_error(403, "Same-origin acknowledgment required")
            return
        if (self.headers.get("Transfer-Encoding") is not None
                or self.headers.get("Content-Length", "0") != "0"):
            self.send_error(400, "Acknowledgment must not have a body")
            return
        try:
            if not self.health_history().acknowledge(int(match[1])):
                self.send_error(404, "Alert not found")
                return
        except (OSError, sqlite3.Error) as exc:
            self.log_error("Alert acknowledgment unavailable: %s", exc)
            self.send_error(503, "Alert acknowledgment unavailable")
            return
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def prepare_socket(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid():
        raise RuntimeError(f"Refusing to remove unexpected socket path: {path}")
    with socket.socket(socket.AF_UNIX) as probe:
        probe.settimeout(1)
        try:
            probe.connect(str(path))
        except OSError as exc:
            if exc.errno not in (errno.ECONNREFUSED, errno.ENOENT):
                raise
        else:
            raise RuntimeError(f"Dashboard socket is already active: {path}")
    path.unlink(missing_ok=True)


def main():
    os.umask(0o077)
    sampler = Sampler(
        os.environ["GATEWAY_LISTEN_IP"], os.environ["GATEWAY_LISTEN_PORT"], os.environ["GATEWAY_INTERFACE"],
        site_code=os.environ.get("DASHBOARD_SITE_CODE", ""),
        netbird_interface=os.environ.get("NETBIRD_INTERFACE", "wt0"),
    )
    health_enabled = os.environ.get("DASHBOARD_HEALTH_CHECKS_ENABLED", "false")
    if health_enabled not in ("true", "false"):
        raise ValueError("DASHBOARD_HEALTH_CHECKS_ENABLED must be true or false")
    hostnames = enabled_hostnames(os.environ.get("DASHBOARD_GATEWAY_HOSTNAMES", ""))
    if health_enabled == "true" and not hostnames:
        raise ValueError("Health checks require enabled gateway hostnames")
    sampler.health = HealthChecks(
        os.environ["GATEWAY_LISTEN_IP"], os.environ["GATEWAY_LISTEN_PORT"], hostnames, enabled=health_enabled == "true",
        overrides=os.environ.get("DASHBOARD_HEALTH_CHECKS_JSON") or "{}",
        cafile=os.environ.get("DASHBOARD_HEALTH_CA_FILE") or None,
    )
    sampler.desired_deployment = {
        "hostnames": hostnames,
        "upstream": os.environ.get("DASHBOARD_GATEWAY_UPSTREAM") or None,
        "cpu_limit": os.environ.get("DASHBOARD_GATEWAY_CPU_LIMIT") or None,
        "memory_limit": os.environ.get("DASHBOARD_GATEWAY_MEMORY_LIMIT") or None,
        "pids_limit": os.environ.get("DASHBOARD_GATEWAY_PIDS_LIMIT") or None,
    }
    prepare_socket(SOCKET_PATH)
    Handler.sampler = sampler
    with Server(str(SOCKET_PATH), Handler) as server:
        sampler.health.history_path = SOCKET_PATH.parent / "health-history.sqlite3"
        sampler.health.update_history([])
        sampler.sample()
        threading.Thread(target=sampler.run, daemon=True).start()
        threading.Thread(target=sampler.health.run, daemon=True).start()
        server.serve_forever()


if __name__ == "__main__":
    main()
