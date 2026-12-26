"""Tests for gateway connection log storage."""

import importlib.util
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import closing
from datetime import datetime, timezone
from unittest import mock

SOURCE = Path(__file__).resolve().parents[1] / "app-gateway/audit/collector.py"
spec = importlib.util.spec_from_file_location("gateway_audit", SOURCE)
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)


class CollectorTests(unittest.TestCase):
    def test_metrics_validation(self):
        metrics = {"upload_bytes": 123, "download_bytes": 456, "active_connections": 2,
                   "uptime_seconds": 5.5, "cpu": {"usage_usec": 300, "throttled_usec": 10, "nr_throttled": 1}}
        event = {"type": "heartbeat", "time": time.time(), "instance": "one", "dropped": 0, "metrics": metrics}
        self.assertEqual(collector.validate_event(json.dumps(event).encode())["metrics"], metrics)
        for key, value in (("upload_bytes", True), ("download_bytes", -1), ("uptime_seconds", float("nan")),
                           ("cpu", {"usage_usec": 0}), ("cpu_error", 1)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                collector.validate_event(json.dumps({**event, "metrics": {**metrics, key: value}}).encode())
        with self.assertRaises(ValueError):
            collector.validate_event(json.dumps({**event, "type": "accepted"}).encode())
        deployment = {key: "" for key in ("caddy_version", "l4_revision", "build_revision", "hostnames",
            "listener", "upstream", "cpu_limit", "memory_limit", "pids_limit")}
        collector.validate_deployment(deployment)
        with self.assertRaises(ValueError):
            collector.validate_deployment({**deployment, "listener": "bad\nvalue"})
        with self.assertRaises(ValueError):
            collector.validate_deployment({**deployment, "cpu_limit": 1})

    def test_index_backfill_batches_partial_record_and_expiry(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            segment = path / "events-00000000000000000001.jsonl"
            event = {"time": 1000, "type": "accepted", "remote": "client", "server_name": "app"}
            segment.write_text((json.dumps(event) + "\n") * 1001 + '{"time":')
            collector.Indexer(path, mock.Mock(current_path=segment)).build({}, once=True)
            database = path / "index/events.sqlite3"
            with closing(sqlite3.connect(database)) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM events").fetchone()[0], 1001)
            with self.assertRaisesRegex(ValueError, "Incomplete event"):
                collector.Indexer(path).build({}, once=True)
            with segment.open("a") as file:
                file.write('1001,"type":"rejected","remote":"other"}\n')
            collector.Indexer(path).build({}, once=True)
            with closing(sqlite3.connect(database)) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM events").fetchone()[0], 1002)
            segment.unlink()
            collector.Indexer(path).build({}, once=True)
            with closing(sqlite3.connect(database)) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM events").fetchone()[0], 0)

    def test_capacity_rotation_and_expiry(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            store = collector.Store(path, max_bytes=collector.STATUS_RESERVE + 300)
            now = time.time()
            for index in range(20):
                store.append({"event": "x" * 25, "index": index}, now)
                self.assertLessEqual(sum(p.stat().st_size for p in path.iterdir()), 300)
            self.assertGreater(store.trimmed, 0)
            store.close()
            retained = [json.loads(line)["index"] for segment in sorted(path.iterdir())
                        for line in segment.read_text().splitlines()]
            self.assertGreater(retained[0], 0)
            self.assertEqual(retained[-1], 19)
            self.assertEqual(store.total_size, sum(p.stat().st_size for p in path.iterdir()))
            store.maintain(now + 400 * 24 * 60 * 60)
            self.assertEqual(list(path.iterdir()), [])

    def test_calendar_retention_uses_last_segment_write(self):
        for current, expected in (
            ("2025-03-31T12:34:56+00:00", "2024-02-29T12:34:56+00:00"),
            ("2024-03-31T12:34:56+00:00", "2023-02-28T12:34:56+00:00"),
            ("2025-01-15T12:34:56+00:00", "2023-12-15T12:34:56+00:00"),
        ):
            with self.subTest(current=current):
                self.assertEqual(collector.retention_cutoff(datetime.fromisoformat(current).timestamp()),
                                 datetime.fromisoformat(expected).timestamp())
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            now = datetime(2025, 3, 31, 12, 34, 56, tzinfo=timezone.utc).timestamp()
            cutoff = collector.retention_cutoff(now)
            segments = []
            for index, last_write in enumerate((cutoff - 1, cutoff, cutoff + 1)):
                started = int((cutoff - 3600 + index) * 1e9)
                segment = path / f"events-{started:020d}.jsonl"
                segment.write_text(json.dumps({"time": last_write, "type": "accepted"}) + "\n")
                os.utime(segment, (last_write, last_write))
                segments.append(segment)
            collector.Indexer(path).build({}, once=True)
            collector.Store(path).maintain(now)
            self.assertFalse(segments[0].exists())
            self.assertTrue(segments[1].exists())
            self.assertTrue(segments[2].exists())
            collector.Indexer(path).build({}, once=True)
            with closing(sqlite3.connect(path / "index/events.sqlite3")) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM events").fetchone()[0], 2)

    def test_time_rotation_preserves_daily_segments(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            store = collector.Store(path)
            now = time.time()
            store.append({"event": "first"}, now)
            store.append({"event": "second"}, now + collector.SEGMENT_SECONDS - 1)
            self.assertEqual(len(store.segments()), 1)
            store.append({"event": "third"}, now + collector.SEGMENT_SECONDS + 1)
            store.close()
            self.assertEqual(len(store.segments()), 2)

    def test_collection_does_not_scan_segments_for_each_event(self):
        with tempfile.TemporaryDirectory() as temp:
            store = collector.Store(Path(temp))
            now = time.time()
            with mock.patch.object(store, "segments", wraps=store.segments) as segments:
                for index in range(50):
                    store.append({"index": index}, now)
                self.assertEqual(segments.call_count, 1)
            store.close()

    def test_segment_count_is_bounded_after_repeated_restarts(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(collector, "MAX_SEGMENTS", 3):
            path = Path(temp)
            for index in range(8):
                store = collector.Store(path)
                store.append({"index": index}, time.time())
                store.close()
            self.assertEqual(len(list(path.iterdir())), 3)

    def test_partial_write_is_rolled_back(self):
        with tempfile.TemporaryDirectory() as temp:
            store = collector.Store(Path(temp))
            store.append({"event": "first"}, time.time())
            path = store.current_path
            previous = path.read_bytes()
            original = store.current

            class ShortWrite:
                def write(self, data):
                    return original.write(data[:5])

                def fileno(self):
                    return original.fileno()

                def close(self):
                    original.close()

            store.current = ShortWrite()
            with self.assertRaisesRegex(OSError, "Incomplete"):
                store.append({"event": "second"}, time.time())
            self.assertEqual(path.read_bytes(), previous)
            store.append({"event": "third"}, time.time())
            store.close()
            self.assertEqual(len(list(Path(temp).iterdir())), 2)

    def test_storage_error_survives_heartbeat(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            script = (
                "import errno, importlib.util, pathlib\n"
                f"s = importlib.util.spec_from_file_location('audit', {str(SOURCE)!r})\n"
                "m = importlib.util.module_from_spec(s); s.loader.exec_module(m)\n"
                f"m.ROOT = pathlib.Path({str(root)!r})\n"
                "m.SOCKET_PATH = m.ROOT / 'ingest.sock'\n"
                "m.DATA_DIR = m.ROOT / 'data'\n"
                "m.STATUS_PATH = m.ROOT / 'status.json'\n"
                "def reject(*args): raise OSError(errno.ENOSPC, 'simulated disk full')\n"
                "m.Store.append = reject\n"
                "m.main()\n"
            )
            process = subprocess.Popen([sys.executable, "-c", script], stderr=subprocess.PIPE)
            try:
                socket_path = root / "ingest.sock"
                deadline = time.monotonic() + 5
                while not socket_path.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sender:
                    event = {
                        "type": "start", "time": time.time(), "instance": "1",
                        "dropped": 0, "id": "1", "remote": "remote", "local": "local",
                    }
                    sender.sendto(json.dumps(event).encode(), str(socket_path))
                    time.sleep(0.2)
                    heartbeat_sent = time.time()
                    sender.sendto(json.dumps({
                        "type": "heartbeat", "time": heartbeat_sent, "instance": "1", "dropped": 0,
                        "metrics": {"upload_bytes": 123, "download_bytes": 456, "active_connections": 1,
                                    "uptime_seconds": 5, "cpu": None},
                    }).encode(), str(socket_path))
                deadline = time.monotonic() + 8
                status_path = root / "status.json"
                status = {}
                while time.monotonic() < deadline:
                    if status_path.exists():
                        status = json.loads(status_path.read_text())
                        if status["collector_dropped"] and status["updated"] >= heartbeat_sent + 4:
                            break
                    time.sleep(0.1)
                self.assertGreaterEqual(status["updated"], heartbeat_sent + 4)
                self.assertEqual(status["collector_dropped"], 1)
                self.assertIn("simulated disk full", status["error"])
                self.assertEqual(status["storage"], {"used_bytes": 0,
                                 "limit_bytes": collector.MAX_BYTES - collector.STATUS_RESERVE})
                self.assertEqual(status["gateway_metrics"]["upload_bytes"], 123)
                self.assertEqual(status["gateway_metrics"]["instance"], "1")
            finally:
                process.terminate()
                process.communicate(timeout=5)


if __name__ == "__main__":
    unittest.main()
