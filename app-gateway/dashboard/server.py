#!/usr/bin/env python3
"""Read-only listener and network-interface metrics served on a Unix socket."""

import errno
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import socket
import socketserver
import sqlite3
import stat
import threading
import time
from collections import deque
from contextlib import closing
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

    def address_string(self):
        return "local-proxy"

    def log_request(self, code="-", size="-"):
        self.log_message('"%s %s %s" %s %s', self.command, urlsplit(self.path).path, self.request_version, str(code), str(size))

    def do_GET(self):
        url = urlsplit(self.path)
        if self.path == "/api/metrics":
            data = json.dumps(self.sampler.snapshot(), allow_nan=False).encode()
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
    sampler = Sampler(
        os.environ["GATEWAY_LISTEN_IP"], os.environ["GATEWAY_LISTEN_PORT"], os.environ["GATEWAY_INTERFACE"],
        site_code=os.environ.get("DASHBOARD_SITE_CODE", ""),
        netbird_interface=os.environ.get("NETBIRD_INTERFACE", "wt0"),
    )
    prepare_socket(SOCKET_PATH)
    os.umask(0o077)
    Handler.sampler = sampler
    with Server(str(SOCKET_PATH), Handler) as server:
        sampler.sample()
        threading.Thread(target=sampler.run, daemon=True).start()
        server.serve_forever()


if __name__ == "__main__":
    main()
