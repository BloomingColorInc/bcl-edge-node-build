#!/usr/bin/env python3
"""Receive gateway connection events and keep a bounded local log."""

import calendar
import errno
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
import stat
import sys
import threading
import time
from contextlib import closing
from datetime import datetime, timezone

ROOT = Path("/run/gateway-audit")
SOCKET_PATH = ROOT / "ingest.sock"
DATA_DIR = Path("/var/lib/gateway-audit")
STATUS_PATH = DATA_DIR / "status.json"
RETENTION_MONTHS = 13
MAX_BYTES = 8 * 1024 * 1024 * 1024
SEGMENT_BYTES = 16 * 1024 * 1024
SEGMENT_SECONDS = 24 * 60 * 60
MAX_SEGMENTS = 8192
STATUS_RESERVE = 65536
MAX_DATAGRAM = 4096
SEGMENT_NAME = re.compile(r"events-(\d{20})\.jsonl\Z")


def retention_cutoff(now):
    current = datetime.fromtimestamp(now, timezone.utc)
    year, month = divmod(current.year * 12 + current.month - 1 - RETENTION_MONTHS, 12)
    month += 1
    day = min(current.day, calendar.monthrange(year, month)[1])
    return current.replace(year=year, month=month, day=day).timestamp()


class Store:
    def __init__(self, path, max_bytes=MAX_BYTES):
        self.path = path
        self.max_bytes = max_bytes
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
            if path.name in {"status.json", "status.tmp", "index"}:
                continue
            match = SEGMENT_NAME.fullmatch(path.name)
            if not match:
                raise ValueError(f"Unexpected file in audit data directory: {path.name}")
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode):
                raise ValueError(f"Unexpected audit data file type: {path.name}")
            result.append((int(match.group(1)), path, info.st_size, info.st_mtime))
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
        total = sum(size for _, _, size, _ in segments)
        count = len(segments)
        if incoming > capacity:
            raise ValueError("Audit event exceeds available log capacity")
        cutoff = retention_cutoff(now)
        for _, path, size, last_write in segments:
            expired = last_write < cutoff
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


class Indexer:
    """Maintain a recoverable, read-only dashboard index of retained segments."""

    def __init__(self, path, store=None):
        self.path = path
        self.store = store
        self.directory = path / "index"

    def run(self, status):
        while True:
            try:
                self.build(status)
            except (OSError, ValueError, UnicodeError, sqlite3.Error) as exc:
                status["index_error"] = str(exc)
                print(f"Gateway audit index: {exc}", file=sys.stderr, flush=True)
                time.sleep(5)

    def build(self, status, once=False):
        self.directory.mkdir(mode=0o700, exist_ok=True)
        if not stat.S_ISDIR(self.directory.lstat().st_mode):
            raise ValueError("Audit index path is not a directory")
        database = self.directory / "events.sqlite3"
        with closing(sqlite3.connect(database, timeout=5)) as db:
            db.execute("PRAGMA journal_mode=DELETE")
            db.execute("PRAGMA temp_store=MEMORY")
            db.execute("PRAGMA secure_delete=ON")
            # Leave 1 GiB of the 4 GiB index budget for the rollback journal.
            page_size = db.execute("PRAGMA page_size").fetchone()[0]
            db.execute(f"PRAGMA max_page_count={3 * 1024 * 1024 * 1024 // page_size}")
            db.executescript("""
                CREATE TABLE IF NOT EXISTS segments (name TEXT PRIMARY KEY, offset INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS events (
                    segment TEXT NOT NULL, offset INTEGER NOT NULL, time REAL NOT NULL,
                    type TEXT NOT NULL, remote TEXT NOT NULL, server_name TEXT NOT NULL,
                    PRIMARY KEY (segment, offset)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS events_time ON events(time);
                CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY CHECK(id = 1), ready INTEGER NOT NULL);
                INSERT OR IGNORE INTO state VALUES (1, 0);
            """)
            db.execute("UPDATE state SET ready = 0 WHERE id = 1")
            db.commit()
            status["index_error"] = None
            while True:
                with os.scandir(self.path) as entries:
                    names = sorted(entry.name for entry in entries if SEGMENT_NAME.fullmatch(entry.name))
                if len(names) > MAX_SEGMENTS:
                    raise ValueError("Too many audit segments to index")
                retained = set(names)
                for (name,) in db.execute("SELECT name FROM segments").fetchall():
                    if name not in retained:
                        while True:
                            with db:
                                deleted = db.execute(
                                    "DELETE FROM events WHERE segment = ? AND offset IN "
                                    "(SELECT offset FROM events WHERE segment = ? LIMIT 1000)", (name, name)
                                ).rowcount
                            if not deleted:
                                break
                        with db:
                            db.execute("DELETE FROM segments WHERE name = ?", (name,))
                for name in names:
                    row = db.execute("SELECT offset FROM segments WHERE name = ?", (name,)).fetchone()
                    offset = row[0] if row else 0
                    try:
                        fd = os.open(self.path / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    except FileNotFoundError:
                        continue
                    with os.fdopen(fd, "rb") as file:
                        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                            raise ValueError("Audit segment is not a regular file")
                        if offset > os.fstat(file.fileno()).st_size:
                            raise ValueError("Indexed audit segment was truncated")
                        file.seek(offset)
                        while True:
                            rows = []
                            start = file.tell()
                            while len(rows) < 1000 and file.tell() - start < 1024 * 1024:
                                position = file.tell()
                                line = file.readline(MAX_DATAGRAM + 1)
                                if len(line) > MAX_DATAGRAM:
                                    raise ValueError("Oversized audit event")
                                if not line or not line.endswith(b"\n"):
                                    if line and (self.store is None or self.store.current_path != self.path / name):
                                        raise ValueError("Incomplete event in closed audit segment")
                                    file.seek(position)
                                    break
                                event = json.loads(line)
                                if (not isinstance(event, dict) or
                                    not isinstance(event.get("time"), (int, float)) or
                                    not all(isinstance(event.get(key, ""), str)
                                            for key in ("type", "remote", "server_name"))):
                                    raise ValueError("Invalid audit event for index")
                                rows.append((name, position, event["time"], event.get("type", ""),
                                             event.get("remote", ""), event.get("server_name", "")))
                            end = file.tell()
                            if end == start:
                                break
                            with db:
                                db.executemany("INSERT OR REPLACE INTO events VALUES (?, ?, ?, ?, ?, ?)", rows)
                                db.execute("INSERT OR REPLACE INTO segments VALUES (?, ?)", (name, end))
                            if not once:
                                time.sleep(0.01)
                            if len(rows) < 1000 and end - start < 1024 * 1024:
                                break
                with os.scandir(self.path) as entries:
                    current = {entry.name for entry in entries if SEGMENT_NAME.fullmatch(entry.name)}
                if current != retained:
                    continue
                with db:
                    db.execute("UPDATE state SET ready = 1 WHERE id = 1")
                status["index_error"] = None
                if once:
                    return
                time.sleep(2)


def validate_event(data):
    if len(data) > MAX_DATAGRAM:
        raise ValueError("Oversized audit datagram")
    item = json.loads(data)
    if not isinstance(item, dict) or item.get("type") not in {"start", "accepted", "rejected", "incomplete", "heartbeat"}:
        raise ValueError("Invalid audit event")
    if (type(item.get("time")) not in (float, int) or not 0 < item["time"] < float("inf")
            or not isinstance(item.get("instance"), str) or not 0 < len(item["instance"]) <= 255):
        raise ValueError("Invalid audit event metadata")
    if not isinstance(item.get("dropped"), int) or item["dropped"] < 0:
        raise ValueError("Invalid audit drop counter")
    if "metrics" in item:
        if item["type"] != "heartbeat":
            raise ValueError("Metrics require a heartbeat")
        validate_metrics(item["metrics"])
    if item["type"] != "heartbeat":
        for field in ("id", "remote", "local"):
            if not isinstance(item.get(field), str) or not item[field] or len(item[field]) > 255:
                raise ValueError(f"Invalid audit {field}")
        if "server_name" in item and (not isinstance(item["server_name"], str) or len(item["server_name"]) > 253):
            raise ValueError("Invalid audit server name")
    return item


def validate_metrics(item):
    if not isinstance(item, dict):
        raise ValueError("Invalid gateway metrics")
    for field in ("upload_bytes", "download_bytes", "active_connections"):
        if type(item.get(field)) is not int or not 0 <= item[field] <= 2**64 - 1:
            raise ValueError(f"Invalid gateway counter: {field}")
    uptime = item.get("uptime_seconds")
    if type(uptime) not in (float, int) or not 0 < uptime < float("inf"):
        raise ValueError("Invalid gateway uptime")
    cpu = item.get("cpu")
    if cpu is not None:
        if not isinstance(cpu, dict):
            raise ValueError("Invalid gateway CPU metrics")
        for field in ("usage_usec", "throttled_usec", "nr_throttled"):
            if type(cpu.get(field)) is not int or not 0 <= cpu[field] <= 2**64 - 1:
                raise ValueError(f"Invalid gateway CPU counter: {field}")
    if "cpu_error" in item and (not isinstance(item["cpu_error"], str) or len(item["cpu_error"]) > 1024):
        raise ValueError("Invalid gateway CPU error")
    if "deployment" in item:
        validate_deployment(item["deployment"])


def validate_deployment(item):
    fields = {"caddy_version", "l4_revision", "build_revision", "hostnames", "listener",
              "upstream", "cpu_limit", "memory_limit", "pids_limit"}
    if not isinstance(item, dict) or set(item) != fields:
        raise ValueError("Invalid gateway deployment metadata")
    for key, value in item.items():
        limit = 8192 if key == "hostnames" else 255
        if not isinstance(value, str) or len(value) > limit or any(ord(char) < 32 for char in value):
            raise ValueError(f"Invalid gateway deployment field: {key}")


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
        "error": None, "index_error": None,
    }
    threading.Thread(target=Indexer(DATA_DIR, store).run, args=(status,), daemon=True).start()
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
                    if status["producer_instance"] != item["instance"]:
                        status.pop("gateway_metrics", None)
                    status["producer_updated"] = now
                    status["producer_instance"] = item["instance"]
                    status["producer_dropped"] = item["dropped"]
                    if "metrics" in item:
                        status["gateway_metrics"] = {
                            **item["metrics"], "instance": item["instance"],
                            "time": item["time"], "received": now,
                        }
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
                    status["storage"] = {"used_bytes": store.total_size,
                                         "limit_bytes": store.max_bytes - STATUS_RESERVE}
                    status["updated"] = now
                    write_status(STATUS_PATH, status)
                except (OSError, ValueError) as exc:
                    print(f"Gateway audit status unavailable: {exc}", file=sys.stderr, flush=True)
                last_status = now


if __name__ == "__main__":
    main()
