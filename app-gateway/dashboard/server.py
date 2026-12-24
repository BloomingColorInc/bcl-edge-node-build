#!/usr/bin/env python3
"""Read-only listener and network-interface metrics served on a Unix socket."""

import errno
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import socketserver
import stat
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler

ROOT = Path(__file__).resolve().parent
SOCKET_PATH = Path("/run/dashboard/metrics.sock")
INTERVAL = 5
HISTORY_LIMIT = 360
ASSETS = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/style.css": ("style.css", "text/css; charset=utf-8"),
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
    def __init__(self, address, port, interface, proc=Path("/proc/net")):
        self.address = str(ipaddress.IPv4Address(address))
        self.port = int(port)
        if not 1 <= self.port <= 65535:
            raise ValueError("Gateway port must be between 1 and 65535")
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", interface):
            raise ValueError("Invalid interface name")
        self.interface = interface
        self.proc = proc
        self.history = deque(maxlen=HISTORY_LIMIT)
        self.previous = None
        self.lock = threading.Lock()

    def sample(self):
        now = time.time()
        monotonic = time.monotonic()
        result = {
            "time": now, "listening": None, "connections": None,
            "rx_bytes_per_second": None, "tx_bytes_per_second": None, "errors": [],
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
        with self.lock:
            self.history.append(result)
        return result

    def snapshot(self):
        with self.lock:
            history = list(self.history)
        return {
            "listener": f"{self.address}:{self.port}",
            "interface": self.interface,
            "interval_seconds": INTERVAL,
            "history": history,
        }

    def run(self):
        while True:
            time.sleep(INTERVAL)
            self.sample()


class Handler(BaseHTTPRequestHandler):
    sampler = None

    def address_string(self):
        return "local-proxy"

    def do_GET(self):
        if self.path == "/api/metrics":
            data = json.dumps(self.sampler.snapshot(), allow_nan=False).encode()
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
    sampler = Sampler(os.environ["GATEWAY_LISTEN_IP"], os.environ["GATEWAY_LISTEN_PORT"], os.environ["GATEWAY_INTERFACE"])
    prepare_socket(SOCKET_PATH)
    os.umask(0o077)
    Handler.sampler = sampler
    with Server(str(SOCKET_PATH), Handler) as server:
        sampler.sample()
        threading.Thread(target=sampler.run, daemon=True).start()
        server.serve_forever()


if __name__ == "__main__":
    main()
