#!/usr/bin/env python3
"""Receive gateway connection events and keep a bounded local log."""

import errno
import json
import os
from pathlib import Path
import re
import socket
import stat
import sys
import time

ROOT = Path("/run/gateway-audit")
SOCKET_PATH = ROOT / "ingest.sock"
DATA_DIR = Path("/var/lib/gateway-audit")
STATUS_PATH = DATA_DIR / "status.json"
RETENTION_SECONDS = 7 * 24 * 60 * 60
MAX_BYTES = 8 * 1024 * 1024 * 1024
SEGMENT_BYTES = 16 * 1024 * 1024
SEGMENT_SECONDS = 60 * 60
MAX_SEGMENTS = 8192
STATUS_RESERVE = 65536
MAX_DATAGRAM = 4096
SEGMENT_NAME = re.compile(r"events-(\d{20})\.jsonl\Z")


class Store:
    def __init__(self, path, max_bytes=MAX_BYTES, retention=RETENTION_SECONDS):
        self.path = path
        self.max_bytes = max_bytes
        self.retention = retention
        self.current = None
        self.current_path = None
        self.current_started = None
        self.current_size = 0
        self.total_size = 0
        self.last_check = 0
        self.trimmed = 0
        self.path.mkdir(mode=0o700, exist_ok=True)

    def segments(self):
        result = []
        for path in self.path.iterdir():
            if path.name in {"status.json", "status.tmp"}:
                continue
            match = SEGMENT_NAME.fullmatch(path.name)
            if not match:
                raise ValueError(f"Unexpected file in audit data directory: {path.name}")
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode):
                raise ValueError(f"Unexpected audit data file type: {path.name}")
            result.append((int(match.group(1)), path, info.st_size))
        return sorted(result)

    def close(self):
        if self.current is not None:
            self.current.close()
            self.current = None
            self.current_path = None
            self.current_started = None
            self.current_size = 0

    def maintain(self, now, incoming=0):
        if self.current is not None and (
            now - self.current_started >= SEGMENT_SECONDS
            or self.current_size + incoming > SEGMENT_BYTES
        ):
            self.close()
        capacity = self.max_bytes - STATUS_RESERVE
        if self.current is not None and now - self.last_check < 5 and self.total_size + incoming <= capacity:
            return
        segments = self.segments()
        total = sum(size for _, _, size in segments)
        count = len(segments)
        if incoming > capacity:
            raise ValueError("Audit event exceeds available log capacity")
        for started_ns, path, size in segments:
            expired = started_ns / 1e9 <= now - self.retention
            reserve_segment = self.current is None and incoming > 0
            if not expired and total + incoming <= capacity and count + reserve_segment <= MAX_SEGMENTS:
                continue
            if self.current is not None and path == self.current_path:
                self.close()
            path.unlink()
            total -= size
            count -= 1
            self.trimmed += 1
        if total + incoming > capacity:
            raise OSError("Audit log capacity exceeded")
        self.total_size = total
        self.last_check = now

    def append(self, item, now):
        data = (json.dumps(item, separators=(",", ":"), allow_nan=False) + "\n").encode()
        if len(data) > MAX_DATAGRAM:
            raise ValueError("Audit event is too large")
        self.maintain(now, len(data))
        if self.current is None:
            timestamp = time.time_ns()
            while True:
                path = self.path / f"events-{timestamp:020d}.jsonl"
                try:
                    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW, 0o600)
                    break
                except FileExistsError:
                    timestamp += 1
            self.current = os.fdopen(fd, "ab", buffering=0)
            self.current_path = path
            self.current_started = timestamp / 1e9
        try:
            written = self.current.write(data)
            if written != len(data):
                raise OSError("Incomplete audit event write")
        except OSError:
            try:
                os.ftruncate(self.current.fileno(), self.current_size)
            finally:
                self.close()
            raise
        self.current_size += written
        self.total_size += written


def validate_event(data):
    if len(data) > MAX_DATAGRAM:
        raise ValueError("Oversized audit datagram")
    item = json.loads(data)
    if not isinstance(item, dict) or item.get("type") not in {"start", "accepted", "rejected", "incomplete", "heartbeat"}:
        raise ValueError("Invalid audit event")
    if not isinstance(item.get("time"), (float, int)) or not isinstance(item.get("instance"), str):
        raise ValueError("Invalid audit event metadata")
    if not isinstance(item.get("dropped"), int) or item["dropped"] < 0:
        raise ValueError("Invalid audit drop counter")
    if item["type"] != "heartbeat":
        for field in ("id", "remote", "local"):
            if not isinstance(item.get(field), str) or not item[field] or len(item[field]) > 255:
                raise ValueError(f"Invalid audit {field}")
        if "server_name" in item and (not isinstance(item["server_name"], str) or len(item["server_name"]) > 253):
            raise ValueError("Invalid audit server name")
    return item


def prepare_socket(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid():
        raise RuntimeError(f"Refusing unexpected audit socket: {path}")
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(str(path))
        except OSError as exc:
            if exc.errno not in (errno.ECONNREFUSED, errno.ENOENT):
                raise
        else:
            raise RuntimeError(f"Audit socket is already active: {path}")
    path.unlink(missing_ok=True)


def write_status(path, status):
    temporary = path.with_name("status.tmp")
    data = json.dumps(status, allow_nan=False).encode()
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as file:
        file.write(data)
    os.replace(temporary, path)


def main():
    os.umask(0o077)
    store = Store(DATA_DIR)
    prepare_socket(SOCKET_PATH)
    status = {
        "updated": 0, "producer_updated": None, "producer_instance": None,
        "producer_dropped": 0, "collector_dropped": 0, "trimmed_segments": 0,
        "error": None,
    }
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as server:
        server.bind(str(SOCKET_PATH))
        os.chmod(SOCKET_PATH, 0o620)
        server.settimeout(1)
        last_status = 0
        while True:
            now = time.time()
            try:
                data = server.recv(MAX_DATAGRAM + 1)
            except socket.timeout:
                data = None
            if data is not None:
                try:
                    item = validate_event(data)
                    status["producer_updated"] = now
                    status["producer_instance"] = item["instance"]
                    status["producer_dropped"] = item["dropped"]
                    if item["type"] != "heartbeat":
                        store.append(item, now)
                        status["error"] = None
                except (OSError, ValueError, UnicodeError, json.JSONDecodeError) as exc:
                    status["collector_dropped"] += 1
                    status["error"] = str(exc)
                    print(f"Gateway audit collector: {exc}", file=sys.stderr, flush=True)
            if now - last_status >= 5:
                try:
                    store.maintain(now)
                    status["trimmed_segments"] = store.trimmed
                    status["updated"] = now
                    write_status(STATUS_PATH, status)
                except (OSError, ValueError) as exc:
                    print(f"Gateway audit status unavailable: {exc}", file=sys.stderr, flush=True)
                last_status = now


if __name__ == "__main__":
    main()
