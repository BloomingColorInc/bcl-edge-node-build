import importlib.util
import json
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import xml.etree.ElementTree as ET
from contextlib import closing
from datetime import datetime, timezone
from html.parser import HTMLParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

PATH = Path(__file__).resolve().parents[1] / "app-gateway/dashboard/server.py"
spec = importlib.util.spec_from_file_location("gateway_dashboard", PATH)
dashboard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dashboard)
AUDIT_PATH = PATH.parent.parent / "audit/collector.py"
audit_spec = importlib.util.spec_from_file_location("gateway_audit_index", AUDIT_PATH)
audit = importlib.util.module_from_spec(audit_spec)
audit_spec.loader.exec_module(audit)

TCP = """  sl  local_address rem_address   st
  0: F9C809C0:01BB 00000000:0000 0A
  1: F9C809C0:01BB 0100007F:C001 01
  2: F9C809C0:01BB 0100007F:C002 06
  3: 0100007F:01BB 0100007F:C003 01
  4: F9C809C0:20FB 0100007F:C004 01
"""
DEV = """Inter-| Receive | Transmit
 face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed
    wt0: 1000 0 0 0 0 0 0 0 2000 0 0 0 0 0 0 0
"""


class MetricsTests(unittest.TestCase):
    def test_alert_lifecycle_acknowledgment_recovery_and_new_outage(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            history = dashboard.HealthHistory(path)
            now = time.time()

            def sample(offset, reachable):
                return {"hostname": "app.test.invalid", "path": "/ready", "checked": now + offset,
                        "reachable": reachable, "error": None if reachable else "HTTP 503"}

            history.update([sample(0, True)])
            history.update([sample(60, False)])
            self.assertEqual(history.alerts({})["unacknowledged"], 0)
            history.update([sample(120, False)])
            alert = history.alerts({})["alerts"][0]
            self.assertEqual((alert["started"], alert["status"], alert["detail"]), (now + 60, "active", "HTTP 503"))
            self.assertTrue(history.acknowledge(int(alert["id"])))
            first_ack = history.alerts({})["alerts"][0]["acknowledged"]
            self.assertTrue(history.acknowledge(int(alert["id"])))
            self.assertEqual(history.alerts({})["alerts"][0]["acknowledged"], first_ack)
            self.assertEqual(history.alerts({})["unacknowledged"], 0)
            history.update([sample(180, True)])
            self.assertEqual(history.alerts({})["alerts"], [])
            archived = history.alerts({"view": ["history"]})["alerts"]
            self.assertEqual((len(archived), archived[0]["status"], archived[0]["acknowledged"]),
                             (1, "recovered", first_ack))
            history.update([sample(240, False)])
            history.update([sample(300, False)])
            new = history.alerts({})["alerts"][0]
            self.assertNotEqual(new["id"], alert["id"])
            history.update([sample(360, True)])
            self.assertEqual(history.alerts({})["alerts"][0]["status"], "recovered")
            self.assertEqual(history.alerts({})["unacknowledged"], 1)
            self.assertTrue(history.acknowledge(int(new["id"])))
            self.assertEqual(dashboard.HealthHistory(path).alerts({})["alerts"], [])
            self.assertEqual(dashboard.HealthHistory(path).alerts({"view": ["history"]})["total"], 2)

    def test_alert_monitoring_interruption_and_existing_failed_state(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            now = time.time()
            history = dashboard.HealthHistory(path)
            sample = {"hostname": "app.test.invalid", "path": "/", "checked": now,
                      "reachable": False, "error": "connection failed"}
            history.update([sample])
            history.update([{**sample, "checked": now + 60}])
            reopened = dashboard.HealthHistory(path)
            alert = reopened.alerts({})["alerts"][0]
            self.assertEqual((alert["status"], alert["ended"]), ("unknown", now + 60))
            reopened.update([{**sample, "checked": now + 500}])
            reopened.update([{**sample, "checked": now + 560}])
            self.assertEqual([item["status"] for item in reopened.alerts({})["alerts"]], ["active", "unknown"])
            reopened.update([{**sample, "checked": now + 620, "path": "/new", "reachable": True}])
            self.assertEqual([item["status"] for item in reopened.alerts({})["alerts"]], ["unknown", "unknown"])
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("DROP TABLE alerts")
                db.execute("UPDATE state SET status='failed', since=?, checked=? WHERE hostname=?",
                           (now + 500, now + 560, sample["hostname"]))
            migrated = dashboard.HealthHistory(path).alerts({})
            self.assertEqual((migrated["unacknowledged"], migrated["alerts"][0]["status"]), (1, "unknown"))

    def test_alert_pagination_retention_and_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            history = dashboard.HealthHistory(path)
            now = time.time()
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.executemany("INSERT INTO alerts(hostname,path,started,status,ended,detail,acknowledged) VALUES(?,?,?,?,?,?,?)",
                               [("app.test", "/", now - index, "recovered", now - index, str(index), None)
                                for index in range(30)])
            first = history.alerts({})
            self.assertEqual((first["total"], first["unacknowledged"], first["pages"]), (30, 30, 2))
            second = history.alerts({"page": ["2"], "anchor": [first["anchor"]]})
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("INSERT INTO alerts(hostname,path,started,status,detail) VALUES(?,?,?,'active',?)",
                           ("new.test", "/", now, "new"))
            stable = history.alerts({"page": ["2"], "anchor": [first["anchor"]]})
            self.assertEqual(second["alerts"], stable["alerts"])
            self.assertEqual(stable["unacknowledged"], 31)
            self.assertEqual(stable["latest"]["hostname"], "new.test")
            with mock.patch.object(dashboard.time, "time", return_value=now + 450 * 86400):
                history.update([])
            self.assertEqual(history.alerts({})["unacknowledged"], 31)
            self.assertTrue(history.acknowledge(int(first["alerts"][0]["id"])))
            with mock.patch.object(dashboard.time, "time", return_value=now + 450 * 86400):
                history.update([])
            with closing(dashboard.sqlite3.connect(path)) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM alerts").fetchone()[0], 30)
            for query in ({"page": ["0"]}, {"page": ["1", "2"]}, {"anchor": [""]},
                          {"anchor": [str(2**63)]}, {"other": ["x"]}):
                with self.subTest(query=query), self.assertRaises(ValueError):
                    history.alerts(query)
            self.assertFalse(history.acknowledge(999))

    def test_alert_history_pages_filters_acknowledgment_and_retention(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            history = dashboard.HealthHistory(path)
            rows = [(f"app{index % 2}.test", "/", 1000 + index,
                     ("recovered", "unknown")[(index // 2) % 2], 1100 + index, str(index),
                     None if (index // 4) % 2 == 0 else 1200 + index) for index in range(140)]
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.executemany("INSERT INTO alerts(hostname,path,started,status,ended,detail,acknowledged) VALUES(?,?,?,?,?,?,?)", rows)
                db.execute("INSERT INTO alerts(hostname,path,started,status,detail) VALUES(?,?,?,'active',?)",
                           ("active.test", "/", 2000, "active"))
            first = history.alerts({"view": ["history"]})
            self.assertEqual((first["total"], first["page"], first["pages"]), (140, 1, 6))
            self.assertEqual(first["apps"], ["app0.test", "app1.test"])
            self.assertEqual([item["detail"] for item in first["alerts"][:3]], ["139", "138", "137"])
            second = history.alerts({"view": ["history"], "page": ["2"], "anchor": [first["anchor"]]})
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("INSERT INTO alerts(hostname,path,started,status,ended,detail) VALUES(?,?,?,'recovered',?,?)",
                           ("new.test", "/", 3000, 3001, "new"))
            stable = history.alerts({"view": ["history"], "page": ["2"], "anchor": [first["anchor"]]})
            self.assertEqual(second["alerts"], stable["alerts"])
            self.assertEqual(stable["apps"], first["apps"])
            self.assertEqual(history.alerts({"view": ["history"]})["total"], 141)
            filtered = history.alerts({"view": ["history"], "page_size": ["100"], "hostname": ["app1.test"],
                                       "status": ["unknown"], "acknowledgment": ["unacknowledged"],
                                       "start": ["1010"], "end": ["1070"]})
            expected = [row[5] for row in reversed(rows)
                        if row[0] == "app1.test" and row[3] == "unknown" and row[6] is None
                        and 1010 <= row[2] < 1070]
            self.assertEqual([item["detail"] for item in filtered["alerts"]], expected)
            item = filtered["alerts"][0]
            active = history.alerts({})
            active_ids = [entry["id"] for page in range(1, active["pages"] + 1)
                          for entry in history.alerts({"page": [str(page)]})["alerts"]]
            self.assertIn(item["id"], active_ids)
            self.assertTrue(history.acknowledge(int(item["id"])))
            selected = history.alerts({"view": ["history"], "acknowledgment": ["acknowledged"],
                                       "hostname": [item["hostname"]], "start": [str(item["started"])],
                                       "end": [str(item["started"] + 1)]})
            self.assertEqual([entry["id"] for entry in selected["alerts"]], [item["id"]])
            active = history.alerts({})
            active_ids = [entry["id"] for page in range(1, active["pages"] + 1)
                          for entry in history.alerts({"page": [str(page)]})["alerts"]]
            self.assertNotIn(item["id"], active_ids)
            self.assertEqual(history.alerts({"view": ["history"], "hostname": ["missing.test"]})["total"], 0)
            self.assertEqual(history.alerts({"view": ["history"], "page": ["999"], "page_size": ["100"]})["page"], 2)
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("DELETE FROM alerts WHERE started < 1130")
            expired = history.alerts({"view": ["history"], "page": ["6"], "anchor": [first["anchor"]]})
            self.assertEqual((expired["total"], expired["page"]), (10, 1))

    def test_alert_history_query_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            history = dashboard.HealthHistory(Path(directory) / "history.sqlite3")
            for query in (
                {"view": ["other"]}, {"view": ["history"], "view2": ["x"]},
                {"view": ["history"], "page_size": ["26"]}, {"view": ["history"], "status": ["active"]},
                {"view": ["history"], "acknowledgment": ["unknown"]},
                {"view": ["history"], "hostname": ["x" * 254]}, {"view": ["history"], "hostname": ["x\n"]},
                {"view": ["history"], "start": ["nan"]}, {"view": ["history"], "start": ["3"], "end": ["2"]},
                {"view": ["history"], "anchor": [""]}, {"view": ["history"], "page": ["1", "2"]},
                {"view": ["active"], "status": ["unknown"]},
            ):
                with self.subTest(query=query), self.assertRaises(ValueError):
                    history.alerts(query)

    def test_health_history_confirms_failures_recovers_and_survives_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            now = time.time()
            history = dashboard.HealthHistory(path)

            def sample(offset, reachable, hostname="app.test.invalid"):
                return {"hostname": hostname, "path": "/", "checked": now + offset,
                        "reachable": reachable, "error": None if reachable else "HTTP 503"}

            history.update([sample(0, True), sample(0, True, "other.test.invalid")])
            history.update([sample(60, False)])
            self.assertEqual(history.snapshot()["states"]["app.test.invalid"]["status"], "reachable")
            history.update([sample(120, True)])
            self.assertFalse(any(event["status"] == "failed" for event in history.snapshot()["events"]))
            history.update([sample(180, False)])
            history.update([sample(240, False)])
            snapshot = history.snapshot()
            self.assertEqual(snapshot["states"]["app.test.invalid"]["since"], now + 180)
            self.assertEqual(snapshot["states"]["other.test.invalid"]["status"], "reachable")
            history.update([sample(300, True)])
            recovery = history.snapshot()["events"][0]
            self.assertEqual((recovery["status"], recovery["duration"]), ("reachable", 120))
            history.update([sample(360, False)])
            history.update([sample(420, False)])
            reopened = dashboard.HealthHistory(path)
            snapshot = reopened.snapshot()
            self.assertEqual(snapshot["states"]["app.test.invalid"]["status"], "unknown")
            interruption = next(event for event in snapshot["events"] if event["hostname"] == "app.test.invalid")
            self.assertEqual((interruption["status"], interruption["duration"], interruption["time"]),
                             ("unknown", 60, now + 420))
            reopened.update([sample(900, True)])
            self.assertIsNone(reopened.snapshot()["events"][0]["duration"])

    def test_health_history_gaps_retention_and_storage_errors(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            now = time.time()
            history = dashboard.HealthHistory(path)

            def sample(when, reachable):
                return {"hostname": "app.test.invalid", "path": "/", "checked": when,
                        "reachable": reachable, "error": "failed"}

            history.update([sample(now, False)])
            history.update([sample(now + 60, False)])
            history.update([sample(now + 400, True)])
            events = history.snapshot()["events"]
            self.assertEqual([event["status"] for event in events[:3]], ["reachable", "unknown", "failed"])
            self.assertEqual(events[1]["duration"], 60)
            self.assertIsNone(events[0]["duration"])
            changed_path = {**sample(now + 460, False), "path": "/ready"}
            history.update([changed_path])
            self.assertEqual(history.snapshot()["states"]["app.test.invalid"]["status"], "unknown")
            history.update([{**sample(now + 520, False), "path": "/ready"}])
            self.assertEqual(history.snapshot()["states"]["app.test.invalid"]["status"], "failed")
            with mock.patch.object(dashboard.time, "time", return_value=now + 450 * 86400):
                history.update([])
            self.assertEqual(history.snapshot()["events"], [])
            missing = Path(directory) / "missing"
            with mock.patch("sys.stderr"):
                checks = dashboard.HealthChecks("127.0.0.1", 443, ["app.test.invalid"], enabled=True,
                                                 history_path=missing / "db")
            self.assertIn("unavailable", checks.snapshot()["history"]["error"])
            missing.mkdir()
            with mock.patch.object(checks, "probe", return_value=sample(now, True)):
                checks.check()
            self.assertTrue(checks.snapshot()["results"][0]["reachable"])
            self.assertIsNone(checks.snapshot()["history"]["error"])
            checks.enabled = False
            with (mock.patch.object(checks, "update_history") as maintenance,
                  mock.patch.object(dashboard.time, "sleep", side_effect=RuntimeError("stop")),
                  self.assertRaisesRegex(RuntimeError, "stop")):
                checks.run()
            maintenance.assert_called_once_with([])

    def test_health_history_snapshot_is_limited(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            history = dashboard.HealthHistory(path)
            now = time.time()
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.executemany("INSERT INTO events(hostname,path,time,status,detail) VALUES(?,?,?,?,?)",
                               [("app.test.invalid", "/", now + index, "reachable", "") for index in range(110)])
            events = history.snapshot()["events"]
            self.assertEqual(len(events), 100)
            self.assertEqual((events[0]["time"], events[-1]["time"]), (now + 109, now + 10))

    def test_health_history_calendar_retention_and_disabled_maintenance(self):
        for current, expected in (
            ("2025-03-31T12:34:56+00:00", "2024-02-29T12:34:56+00:00"),
            ("2024-03-31T12:34:56+00:00", "2023-02-28T12:34:56+00:00"),
            ("2025-01-15T12:34:56+00:00", "2023-12-15T12:34:56+00:00"),
        ):
            with self.subTest(current=current):
                timestamp = datetime.fromisoformat(current).timestamp()
                cutoff = datetime.fromisoformat(expected).timestamp()
                self.assertEqual(dashboard.health_history_cutoff(timestamp), cutoff)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            timestamp = datetime(2025, 3, 31, 12, 34, 56, tzinfo=timezone.utc).timestamp()
            cutoff = dashboard.health_history_cutoff(timestamp)
            with mock.patch.object(dashboard.time, "time", return_value=timestamp):
                checks = dashboard.HealthChecks("127.0.0.1", 443, [], history_path=path)
                with closing(dashboard.sqlite3.connect(path)) as db, db:
                    db.executemany("INSERT INTO events(hostname,path,time,status,detail) VALUES(?,?,?,?,?)",
                                   [("app.test", "/", cutoff + offset, "reachable", str(offset))
                                    for offset in (-1, 0, 1)])
                with (mock.patch.object(dashboard.time, "sleep", side_effect=RuntimeError("stop")),
                      self.assertRaisesRegex(RuntimeError, "stop")):
                    checks.run()
            self.assertEqual([event["detail"] for event in checks.history.snapshot()["events"]], ["1", "0"])

    def test_health_history_pages_filters_and_anchor(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            history = dashboard.HealthHistory(path)
            rows = [(f"app{index % 2}.test", "/", 1000 + index // 2,
                     ("failed", "reachable", "unknown")[index % 3], str(index)) for index in range(130)]
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.executemany("INSERT INTO events(hostname,path,time,status,detail) VALUES(?,?,?,?,?)", rows)
                db.execute("INSERT INTO state VALUES(?,?,?,?,?,?)", ("app1.test", "/", "failed", 1064, 1070, None))
            first = history.page({"page_size": ["25"]})
            self.assertEqual((first["total"], first["pages"], first["page"]), (130, 6, 1))
            self.assertEqual([event["detail"] for event in first["events"][:4]], ["129", "128", "127", "126"])
            self.assertEqual(first["apps"], ["app0.test", "app1.test"])
            self.assertEqual(first["states"]["app1.test"]["checked"], 1070)
            second = history.page({"page": ["2"], "anchor": [first["anchor"]]})
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("INSERT INTO events(hostname,path,time,status,detail) VALUES(?,?,?,?,?)",
                           ("new.test", "/", 9999, "failed", "new"))
            stable = history.page({"page": ["2"], "anchor": [first["anchor"]]})
            self.assertEqual(second, stable)
            self.assertEqual(history.page({})["total"], 131)
            filtered = history.page({"hostname": ["app1.test"], "status": ["failed"],
                                     "start": ["1010"], "end": ["1020"], "page_size": ["100"]})
            expected = [row[4] for row in reversed(rows)
                        if row[0] == "app1.test" and row[3] == "failed" and 1010 <= row[2] < 1020]
            self.assertEqual([event["detail"] for event in filtered["events"]], expected)
            self.assertEqual(history.page({"hostname": ["missing.test"]})["total"], 0)
            self.assertEqual(history.page({"page": ["999"], "page_size": ["100"]})["page"], 2)
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("DELETE FROM events WHERE time < 1060")
            expired = history.page({"page": ["6"], "anchor": [first["anchor"]]})
            self.assertEqual((expired["total"], expired["page"]), (10, 1))

    def test_health_history_migrates_existing_database_without_reusing_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.sqlite3"
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("""CREATE TABLE events (
                    id INTEGER PRIMARY KEY, hostname TEXT NOT NULL, path TEXT NOT NULL,
                    time REAL NOT NULL, status TEXT NOT NULL, duration REAL, detail TEXT NOT NULL)""")
                db.execute("CREATE INDEX events_time ON events(time DESC, id DESC)")
                db.execute("INSERT INTO events VALUES(42,?,?,?,?,?,?)",
                           ("app.test", "/", time.time(), "reachable", None, "preserved"))
                db.execute("INSERT INTO events VALUES(41,?,?,?,?,?,?)",
                           ("app.test", "/", time.time() - 100 * 86400, "failed", None, "older"))
            history = dashboard.HealthHistory(path)
            history.update([])
            old = history.page({})
            self.assertEqual((old["anchor"], old["events"][0]["detail"]), ("42", "preserved"))
            self.assertEqual([event["detail"] for event in old["events"]], ["preserved", "older"])
            with closing(dashboard.sqlite3.connect(path)) as db, db:
                db.execute("DELETE FROM events")
                db.execute("INSERT INTO events(hostname,path,time,status,detail) VALUES(?,?,?,?,?)",
                           ("app.test", "/", time.time(), "failed", "new"))
            self.assertEqual(history.page({"anchor": [old["anchor"]]})["total"], 0)
            self.assertEqual(history.page({})["anchor"], "43")
            self.assertEqual(dashboard.HealthHistory(path).page({})["events"][0]["detail"], "new")

    def test_health_history_query_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            history = dashboard.HealthHistory(Path(directory) / "history.sqlite3")
            for query in (
                {"page": ["0"]}, {"page": ["1", "2"]}, {"page_size": ["26"]}, {"status": ["bad"]},
                {"hostname": ["x" * 254]}, {"hostname": ["x\n"]}, {"start": ["nan"]},
                {"start": ["2"], "end": ["1"]}, {"anchor": [""]}, {"anchor": [str(2**63)]},
                {"unknown": ["x"]},
            ):
                with self.subTest(query=query), self.assertRaises(ValueError):
                    history.page(query)
            history.path.unlink()
            with self.assertRaises(dashboard.sqlite3.Error):
                history.page({})

    def test_existing_dashboard_does_not_interrupt_history(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "health-history.sqlite3"
            history = dashboard.HealthHistory(path)
            history.update([{"hostname": "app.test.invalid", "path": "/", "checked": time.time(),
                             "reachable": True, "error": None}])
            with socket.socket(socket.AF_UNIX) as active:
                active.bind(str(root / "metrics.sock"))
                active.listen()
                with (mock.patch.object(dashboard, "SOCKET_PATH", root / "metrics.sock"),
                      mock.patch.object(dashboard.os, "umask"),
                      mock.patch.dict(dashboard.os.environ, {
                          "GATEWAY_LISTEN_IP": "127.0.0.1", "GATEWAY_LISTEN_PORT": "8080",
                          "GATEWAY_INTERFACE": "lo",
                      }, clear=True),
                      self.assertRaisesRegex(RuntimeError, "already active")):
                    dashboard.main()
            self.assertEqual(history.snapshot()["states"]["app.test.invalid"]["status"], "reachable")

    def test_dashboard_tabs_have_accessible_panel_relationships(self):
        class Tabs(HTMLParser):
            def __init__(self):
                super().__init__()
                self.tabs = []
                self.panels = {}

            def handle_starttag(self, tag, attrs):
                attrs = dict(attrs)
                if attrs.get("role") == "tab":
                    self.tabs.append(attrs)
                elif attrs.get("role") == "tabpanel":
                    self.panels[attrs["id"]] = attrs

        markup = Tabs()
        markup.feed((PATH.parent / "index.html").read_text())
        self.assertEqual(len(markup.tabs), 7)
        for tab in markup.tabs:
            panel = markup.panels[tab["aria-controls"]]
            selected = tab["id"] in {"overview-tab", "alerts-active-tab"}
            self.assertEqual(panel["aria-labelledby"], tab["id"])
            self.assertEqual(tab["aria-selected"], "true" if selected else "false")
            self.assertEqual(tab["tabindex"], "0" if selected else "-1")
            self.assertEqual("hidden" in panel, not selected)
            self.assertEqual(panel["tabindex"], "0")

    def test_health_checks_policy_validation_and_disabled(self):
        hostname = "app.test.invalid"
        checks = dashboard.HealthChecks("127.0.0.1", 443, [hostname])
        with mock.patch.object(dashboard.socket, "create_connection") as connect:
            checks.check()
            connect.assert_not_called()
        for overrides in (
            '{"other.test.invalid": {}}', '{"app.test.invalid":{"path":"//other"}}',
            '{"app.test.invalid":{"path":"/\\r\\nHost: other"}}',
            '{"app.test.invalid":{"path":"/?token=secret"}}',
            '{"app.test.invalid":{"statuses":[true]}}',
            '{"app.test.invalid":{"statuses":[]}}',
        ):
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                dashboard.HealthChecks("127.0.0.1", 443, [hostname], overrides=overrides)
        for names in ("*.test.invalid", "app.test.invalid,app.test.invalid", "app.test.invalid,"):
            with self.subTest(names=names), self.assertRaises(ValueError):
                dashboard.enabled_hostnames(names)

    def test_health_check_identifies_expired_certificate_verification(self):
        checks = dashboard.HealthChecks("127.0.0.1", 443, ["app.test.invalid"], enabled=True)
        for code, expected in ((10, "expired"), (62, None)):
            error = ssl.SSLCertVerificationError(1, "certificate verification failed")
            error.verify_code = code
            with (self.subTest(verify_code=code),
                  mock.patch.object(dashboard.socket, "create_connection"),
                  mock.patch.object(checks.context, "wrap_socket", side_effect=error)):
                result = checks.probe(checks.probes[0])
                self.assertFalse(result["reachable"])
                self.assertEqual(result["certificate_error"], expected)
                self.assertIsNone(result["certificate_expires"])
                self.assertIn("certificate verification failed", result["error"])

    def test_health_check_reports_real_expired_tls_certificate(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cert, key, expired = root / "cert.pem", root / "key.pem", root / "expired.pem"
            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=app.test.invalid", "-addext", "subjectAltName=DNS:app.test.invalid",
                "-keyout", str(key), "-out", str(cert),
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run([
                "openssl", "x509", "-in", str(cert), "-signkey", str(key),
                "-days", "0", "-out", str(expired),
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(1.1)
            with ThreadingHTTPServer(("127.0.0.1", 0), BaseHTTPRequestHandler) as server:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(expired, key)
                server.socket = context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    checks = dashboard.HealthChecks("127.0.0.1", server.server_port, ["app.test.invalid"],
                                                     enabled=True, cafile=expired)
                    result = checks.probe(checks.probes[0])
                    self.assertFalse(result["reachable"])
                    self.assertEqual(result["certificate_error"], "expired")
                    self.assertIsNone(result["certificate_expires"])
                finally:
                    server.shutdown()
                    thread.join(timeout=3)

    def test_health_checks_verified_tls_statuses_sni_host_and_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cert, key = root / "cert.pem", root / "key.pem"
            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=app.test.invalid", "-addext", "subjectAltName=DNS:app.test.invalid",
                "-keyout", str(key), "-out", str(cert),
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            requests, names = [], []
            status, delay = 200, 0

            class ProbeHandler(BaseHTTPRequestHandler):
                def do_GET(self):
                    requests.append((self.path, self.headers["Host"]))
                    time.sleep(delay)
                    self.send_response(status)
                    self.send_header("Location", "https://redirect.test.invalid/")
                    self.send_header("Content-Length", "0")
                    self.end_headers()

                def log_message(self, *_):
                    pass

            with ThreadingHTTPServer(("127.0.0.1", 0), ProbeHandler) as server:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(cert, key)
                context.set_servername_callback(lambda sock, name, ctx: names.append(name))
                server.socket = context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    port = server.server_port
                    checks = dashboard.HealthChecks("127.0.0.1", port, ["app.test.invalid"], enabled=True, cafile=cert)
                    for status in (200, 302, 401, 403, 503):
                        before = len(requests)
                        checks.check()
                        result = checks.snapshot()["results"][0]
                        self.assertEqual(result["reachable"], status != 503)
                        self.assertEqual(result["http_status"], status)
                        self.assertIsNotNone(result["certificate_expires"])
                        self.assertEqual(requests[-1], ("/", f"app.test.invalid:{port}"))
                        self.assertEqual(names[-1], "app.test.invalid")
                        self.assertEqual(len(requests), before + 1, "Redirect must not be followed")
                    override = dashboard.HealthChecks("127.0.0.1", port, ["app.test.invalid"], enabled=True, cafile=cert,
                        overrides='{"app.test.invalid":{"path":"/ready","statuses":[503]}}')
                    override.check()
                    self.assertTrue(override.snapshot()["results"][0]["reachable"])
                    self.assertEqual(requests[-1][0], "/ready")
                    untrusted = dashboard.HealthChecks("127.0.0.1", port, ["app.test.invalid"], enabled=True)
                    untrusted.check()
                    self.assertFalse(untrusted.snapshot()["results"][0]["reachable"])
                    self.assertIn("CERTIFICATE_VERIFY_FAILED", untrusted.snapshot()["results"][0]["error"])
                    mismatch = dashboard.HealthChecks("127.0.0.1", port, ["wrong.test.invalid"], enabled=True, cafile=cert)
                    mismatch.check()
                    self.assertIn("CERTIFICATE_VERIFY_FAILED", mismatch.snapshot()["results"][0]["error"])
                    delay = 0.3
                    with mock.patch.object(dashboard, "HEALTH_TIMEOUT", 0.1):
                        checks.check()
                    self.assertFalse(checks.snapshot()["results"][0]["reachable"])
                    self.assertIsNotNone(checks.snapshot()["results"][0]["error"])
                finally:
                    server.shutdown()
                    thread.join(timeout=3)

    def test_deployment_freshness_and_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            now = time.time()
            deployment = {key: "" for key in ("caddy_version", "l4_revision", "build_revision", "hostnames",
                "listener", "upstream", "cpu_limit", "memory_limit", "pids_limit")}
            deployment.update(caddy_version="v2.11.9", hostnames="app.test.invalid", build_revision="abc-dirty")
            item = {"instance": "one", "time": now, "received": now, "uptime_seconds": 5, "upload_bytes": 0,
                    "download_bytes": 0, "active_connections": 0, "cpu": None, "deployment": deployment}
            status = {"updated": now, "producer_instance": "one", "gateway_metrics": item}
            (path / "status.json").write_text(json.dumps(status))
            self.assertEqual(dashboard.gateway_metrics(path, now)["deployment"], deployment)
            with self.assertRaisesRegex(ValueError, "stale"):
                dashboard.gateway_metrics(path, now + 21)
            (path / "status.json").write_text(json.dumps({**status, "gateway_metrics": {**item, "deployment": {"caddy_version": 1}}}))
            with self.assertRaisesRegex(ValueError, "deployment"):
                dashboard.gateway_metrics(path, now)

    def test_indexed_pages_filters_anchor_and_retention(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            segment = path / "events-00000000000000000001.jsonl"
            events = [{
                "time": 1000 + index, "type": "accepted",
                "remote": f"192.0.2.{index % 2}:443", "server_name": "App.Example",
            } for index in range(83)]
            segment.write_text("".join(json.dumps(event) + "\n" for event in events))
            audit.Indexer(path).build({}, once=True)
            first = dashboard.indexed_audit_page(path, {"page": ["1"], "page_size": ["25"]})
            self.assertEqual((first["total"], first["pages"], len(first["events"])), (83, 4, 25))
            self.assertEqual(first["events"][0]["time"], 1082)
            last = dashboard.indexed_audit_page(path, {
                "page": ["4"], "page_size": ["25"], "anchor": [first["anchor"]],
            })
            self.assertEqual((last["page"], len(last["events"]), last["events"][-1]["time"]), (4, 8, 1000))
            selected = dashboard.indexed_audit_page(path, {
                "page": ["1"], "endpoint": ["192.0.2.1"], "target": ["app.EXAMPLE"],
                "start": ["1010"], "end": ["1021"],
            })
            self.assertEqual([event["time"] for event in selected["events"]], [1019, 1017, 1015, 1013, 1011])
            with segment.open("a") as file:
                file.write(json.dumps({**events[0], "time": 2000}) + "\n")
            audit.Indexer(path).build({}, once=True)
            stable = dashboard.indexed_audit_page(path, {"page": ["1"], "anchor": [first["anchor"]]})
            self.assertEqual(stable["total"], 83)
            self.assertEqual(dashboard.indexed_audit_page(path, {"page": ["1"]})["total"], 84)
            segment.unlink()
            audit.Indexer(path).build({}, once=True)
            self.assertEqual(dashboard.indexed_audit_page(path, {"page": ["1"]})["total"], 0)

    def test_indexed_query_validation_and_unready_index(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            audit.Indexer(path).build({}, once=True)
            for query in (
                {"page": ["0"]}, {"page": ["1"], "page_size": ["26"]},
                {"page": ["1"], "start": ["nan"]}, {"page": ["1"], "start": ["2"], "end": ["1"]},
                {"page": ["1"], "anchor": ["../../test:1"]}, {"page": ["1", "2"]},
                {"page": ["1"], "unknown": ["x"]},
            ):
                with self.subTest(query=query), self.assertRaises(ValueError):
                    dashboard.indexed_audit_page(path, query)
            with closing(dashboard.sqlite3.connect(path / "index/events.sqlite3")) as db, db:
                db.execute("UPDATE state SET ready = 0")
            self.assertTrue(dashboard.indexed_audit_page(path, {"page": ["1"]})["indexing"])

    def test_site_code_in_snapshot(self):
        for code in ("LOM", "LOU", "OTHER"):
            with self.subTest(code=code):
                sampler = dashboard.Sampler("127.0.0.1", 8080, "lo", site_code=code)
                self.assertEqual(sampler.snapshot()["site_code"], code)
        self.assertIsNone(dashboard.Sampler("127.0.0.1", 8080, "lo").snapshot()["site_code"])
        with self.assertRaisesRegex(ValueError, "Invalid dashboard site code"):
            dashboard.Sampler("127.0.0.1", 8080, "lo", site_code="lom")

    def test_main_passes_site_environment_to_sampler(self):
        environment = {
            "GATEWAY_LISTEN_IP": "127.0.0.1", "GATEWAY_LISTEN_PORT": "8080",
            "GATEWAY_INTERFACE": "lo", "DASHBOARD_SITE_CODE": "LOM",
        }
        with (
            mock.patch.dict(dashboard.os.environ, environment, clear=True),
            mock.patch.object(dashboard, "Sampler") as sampler,
            mock.patch.object(dashboard, "HealthChecks"),
            mock.patch.object(dashboard, "prepare_socket"),
            mock.patch.object(dashboard.os, "umask"),
            mock.patch.object(dashboard, "Server"),
            mock.patch.object(dashboard.threading, "Thread"),
            mock.patch.object(dashboard.Handler, "sampler"),
        ):
            dashboard.main()
            sampler.assert_called_once_with("127.0.0.1", "8080", "lo", site_code="LOM", netbird_interface="wt0")

    def test_gateway_rates_duplicate_loss_reset_and_cpu(self):
        sampler = dashboard.Sampler("127.0.0.1", 443, "lo")
        item = {"instance": "one", "uptime_seconds": 5, "upload_bytes": 100, "download_bytes": 200,
                "active_connections": 1, "cpu": {"usage_usec": 1000000, "throttled_usec": 0, "nr_throttled": 0}}

        def sample(value):
            result = {"gateway_errors": []}
            with mock.patch.object(dashboard, "gateway_metrics", return_value=value):
                sampler.sample_gateway(result, 100)
            return result

        self.assertNotIn("gateway_upload_bytes_per_second", sample(item))
        duplicate = sample(item.copy())
        self.assertIn("new", duplicate["gateway_status"])
        self.assertIs(sampler.previous_gateway, item)
        # A lost datagram is recovered by cumulative totals over the producer's elapsed time.
        advanced = {**item, "uptime_seconds": 15, "upload_bytes": 1100, "download_bytes": 2200,
                    "cpu": {"usage_usec": 6000000, "throttled_usec": 2000000, "nr_throttled": 4}}
        result = sample(advanced)
        self.assertEqual(result["gateway_upload_bytes_per_second"], 100)
        self.assertEqual(result["gateway_download_bytes_per_second"], 200)
        self.assertEqual(result["gateway_cpu_percent"], 50)
        self.assertEqual(result["gateway_throttled_seconds_per_second"], 0.2)
        self.assertEqual(result["gateway_throttled_periods"], 4)
        reset = sample({**advanced, "uptime_seconds": 20, "upload_bytes": 0})
        self.assertNotIn("gateway_upload_bytes_per_second", reset)
        self.assertIn("reset", reset["gateway_errors"][0])
        restarted = sample({**item, "instance": "two"})
        self.assertIn("restarted", restarted["gateway_errors"][0])
        no_cpu = {**item, "instance": "two", "uptime_seconds": 10, "cpu": None, "cpu_error": "missing cpu.stat"}
        for _ in range(2):
            self.assertTrue(any("missing cpu.stat" in error for error in sample(no_cpu)["gateway_errors"]))
        with mock.patch.object(dashboard, "gateway_metrics", side_effect=ValueError("stale")):
            result = {"gateway_errors": []}
            sampler.sample_gateway(result, 100)
            self.assertIn("stale", result["gateway_errors"][0])
            self.assertIsNone(sampler.previous_gateway)

    def test_gateway_snapshot_validation_and_optional_netbird(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            now = time.time()
            item = {"instance": "one", "time": now, "received": now, "uptime_seconds": 5,
                    "upload_bytes": 0, "download_bytes": 0, "active_connections": 0, "cpu": None}
            status = {"updated": now, "producer_instance": "one", "gateway_metrics": item}
            (path / "status.json").write_text(json.dumps(status))
            self.assertEqual(dashboard.gateway_metrics(path, now), item)
            with self.assertRaisesRegex(ValueError, "stale"):
                dashboard.gateway_metrics(path, now + 21)
            for invalid in (True, -1, float("nan")):
                with self.subTest(invalid=invalid):
                    (path / "status.json").write_text(json.dumps({**status, "gateway_metrics": {**item, "upload_bytes": invalid}}))
                    with self.assertRaisesRegex(ValueError, "counter"):
                        dashboard.gateway_metrics(path, now)
            (path / "tcp").write_text(TCP)
            (path / "dev").write_text(DEV)
            sampler = dashboard.Sampler("192.9.200.249", 443, "wt0", path, netbird_interface="wt0")
            with mock.patch.object(dashboard.time, "monotonic", side_effect=[10, 15, 20]):
                sampler.sample()
                (path / "dev").write_text(DEV.replace("1000", "1500").replace("2000", "3000"))
                result = sampler.sample()
                self.assertEqual(result["netbird_rx_bytes_per_second"], result["rx_bytes_per_second"])
                self.assertEqual(result["netbird_tx_bytes_per_second"], 200)
                (path / "dev").unlink()
                self.assertTrue(sampler.sample()["netbird_errors"])

    def test_connection_log_pagination_and_health(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            now = time.time()
            status = {"updated": now, "producer_updated": now, "producer_dropped": 0, "collector_dropped": 0}
            (path / "status.json").write_text(json.dumps(status))
            for segment in range(2):
                filename = path / f"events-{segment:020d}.jsonl"
                filename.write_text("".join(json.dumps({"id": segment * 90 + index}) + "\n" for index in range(90)))
            first = dashboard.audit_snapshot(path, True)
            self.assertEqual(len(first["events"]), 100)
            self.assertEqual(first["warnings"], [])
            second = dashboard.audit_snapshot(path, True, first["next"])
            self.assertEqual(len(second["events"]), 80)
            self.assertIsNone(second["next"])
            ids = [event["id"] for event in first["events"] + second["events"]]
            self.assertEqual(ids, list(reversed(range(180))))
            status["producer_dropped"] = 2
            status["updated"] = now - 60
            (path / "status.json").write_text(json.dumps(status))
            unhealthy = dashboard.audit_snapshot(path, True)
            self.assertTrue(any("stale" in item for item in unhealthy["warnings"]))
            self.assertTrue(any("lost" in item for item in unhealthy["warnings"]))
            with self.assertRaises(ValueError):
                dashboard.audit_events(path, "../../status.json:1")
            self.assertFalse(dashboard.audit_snapshot(path, False)["enabled"])

    def test_connection_log_missing_and_expired_cursor_are_visible(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            missing = dashboard.audit_snapshot(path, True)
            self.assertTrue(missing["warnings"])
            expired = dashboard.audit_snapshot(path, True, "events-00000000000000000000.jsonl:1")
            self.assertTrue(any("expired" in item for item in expired["warnings"]))

    def test_connection_storage_availability_and_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            self.assertIn("not enabled", dashboard.audit_storage(path, False)["reason"])
            self.assertIn("unavailable", dashboard.audit_storage(path, True)["reason"])
            status = {"updated": time.time(), "producer_updated": time.time()}
            (path / "status.json").write_text(json.dumps(status))
            self.assertIn("does not report", dashboard.audit_storage(path, True)["reason"])
            status["storage"] = {"used_bytes": 25, "limit_bytes": 100}
            (path / "status.json").write_text(json.dumps(status))
            self.assertEqual(dashboard.audit_storage(path, True),
                             {"available": True, "used_bytes": 25, "limit_bytes": 100})
            for used, limit in ((True, 100), (-1, 100), (101, 100), (0, 0), (0, "100")):
                status["storage"] = {"used_bytes": used, "limit_bytes": limit}
                (path / "status.json").write_text(json.dumps(status))
                self.assertIn("invalid", dashboard.audit_storage(path, True)["reason"])
            status["storage"] = {"used_bytes": 25, "limit_bytes": 100}
            status["updated"] = time.time() - 21
            (path / "status.json").write_text(json.dumps(status))
            self.assertIn("stale", dashboard.audit_storage(path, True)["reason"])

    def test_connection_log_rejects_symlink_and_incomplete_record(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            segment = path / "events-00000000000000000000.jsonl"
            target = path / "target"
            target.write_text('{"id": 1}\n')
            segment.symlink_to(target)
            self.assertTrue(dashboard.audit_snapshot(path, True)["warnings"])
            segment.unlink()
            segment.write_text('{"id":')
            with self.assertRaisesRegex(ValueError, "Incomplete"):
                dashboard.audit_events(path)

    def test_exact_listener_and_established_connections(self):
        self.assertEqual(dashboard.parse_connections(TCP, "192.9.200.249", 443), (True, 1))
        self.assertEqual(dashboard.parse_connections(TCP, "192.9.200.248", 443), (False, 0))
        with self.assertRaises(ValueError):
            dashboard.parse_connections("header\nnot a socket", "127.0.0.1", 443)
        with self.assertRaises(ValueError):
            dashboard.parse_connections("", "127.0.0.1", 443)

    def test_interface_selection_and_missing_interface(self):
        self.assertEqual(dashboard.parse_interface(DEV, "wt0"), (1000, 2000))
        with self.assertRaisesRegex(ValueError, "not found"):
            dashboard.parse_interface(DEV, "eth0")
        with self.assertRaisesRegex(ValueError, "Malformed"):
            dashboard.parse_interface("header\nheader\nwt0: 1 2", "wt0")

    def test_rates_resets_errors_and_bounded_history(self):
        with tempfile.TemporaryDirectory() as directory:
            proc = Path(directory)
            (proc / "tcp").write_text(TCP)
            (proc / "dev").write_text(DEV)
            sampler = dashboard.Sampler("192.9.200.249", 443, "wt0", proc)
            with mock.patch.object(dashboard.time, "monotonic", side_effect=[10, 15, 20, 25]):
                self.assertIsNone(sampler.sample()["rx_bytes_per_second"])
                (proc / "dev").write_text(DEV.replace("1000", "1500").replace("2000", "3000"))
                sample = sampler.sample()
                self.assertEqual((sample["rx_bytes_per_second"], sample["tx_bytes_per_second"]), (100, 200))
                (proc / "dev").write_text(DEV)
                sample = sampler.sample()
                self.assertIsNone(sample["rx_bytes_per_second"])
                self.assertIn("reset", sample["errors"][0])
                (proc / "dev").unlink()
                (proc / "tcp").unlink()
                sample = sampler.sample()
                self.assertIsNone(sample["listening"])
                self.assertIsNone(sample["connections"])
                self.assertEqual(len(sample["errors"]), 2)
            for _ in range(dashboard.HISTORY_LIMIT + 10):
                sampler.sample()
            self.assertEqual(len(sampler.snapshot()["history"]), dashboard.HISTORY_LIMIT)

    def test_socket_is_private_and_http_routes_work(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "metrics.sock"
            sampler = dashboard.Sampler("127.0.0.1", 8080, "lo", site_code="LOU")
            sampler.health = dashboard.HealthChecks("127.0.0.1", 8080, [],
                                                    history_path=Path(directory) / "history.sqlite3")
            sampler.sample()
            dashboard.Handler.sampler = sampler
            with dashboard.Server(str(path), dashboard.Handler) as server:
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    def request(resource, method="GET", headers=""):
                        with socket.socket(socket.AF_UNIX) as client:
                            client.connect(str(path))
                            client.sendall(f"{method} {resource} HTTP/1.0\r\n{headers}\r\n".encode())
                            parts = []
                            while chunk := client.recv(65536):
                                parts.append(chunk)
                        return b"".join(parts).split(b"\r\n\r\n", 1)

                    with self.assertRaisesRegex(RuntimeError, "already active"):
                        dashboard.prepare_socket(path)
                    headers, body = request("/api/metrics")
                    self.assertIn(b"200 OK", headers)
                    self.assertEqual(json.loads(body)["listener"], "127.0.0.1:8080")
                    self.assertEqual(json.loads(body)["site_code"], "LOU")
                    headers, body = request("/api/health-history?page=1")
                    self.assertIn(b"200 OK", headers)
                    self.assertEqual(json.loads(body)["total"], 0)
                    headers, _ = request("/api/health-history?page_size=11")
                    self.assertIn(b"400", headers)
                    with mock.patch.object(sampler.health.history, "page", side_effect=dashboard.sqlite3.Error("failed")):
                        headers, _ = request("/api/health-history")
                        self.assertIn(b"503", headers)
                        headers, _ = request("/api/metrics")
                        self.assertIn(b"200 OK", headers)
                    now = time.time()
                    failure = {"hostname": "app.test.invalid", "path": "/", "checked": now,
                               "reachable": False, "error": "HTTP 503"}
                    sampler.health.history.update([failure])
                    sampler.health.history.update([{**failure, "checked": now + 60}])
                    headers, body = request("/api/alerts?page=1")
                    self.assertIn(b"200 OK", headers)
                    alert_id = json.loads(body)["alerts"][0]["id"]
                    self.assertEqual(json.loads(body)["unacknowledged"], 1)
                    endpoint = f"/api/alerts/{alert_id}/acknowledge"
                    same_origin = "Host: dashboard.test\r\nOrigin: https://dashboard.test\r\nX-Gateway-Action: acknowledge\r\n"
                    for invalid in ("", "Host: dashboard.test\r\nOrigin: https://attacker.test\r\nX-Gateway-Action: acknowledge\r\n",
                                    "Host: dashboard.test\r\nOrigin: https://dashboard.test\r\n"):
                        headers, _ = request(endpoint, "POST", invalid)
                        self.assertIn(b"403", headers)
                    headers, _ = request(endpoint, "POST", same_origin + "Content-Length: 1\r\n")
                    self.assertIn(b"400", headers)
                    self.assertEqual(sampler.health.history.alerts({})["unacknowledged"], 1)
                    with mock.patch.object(sampler.health.history, "acknowledge", side_effect=dashboard.sqlite3.Error("failed")):
                        headers, _ = request(endpoint, "POST", same_origin)
                        self.assertIn(b"503", headers)
                        self.assertEqual(sampler.health.history.alerts({})["unacknowledged"], 1)
                    headers, _ = request(endpoint, "POST", same_origin)
                    self.assertIn(b"204", headers)
                    self.assertEqual(sampler.health.history.alerts({})["unacknowledged"], 0)
                    sampler.health.history.update([{**failure, "checked": now + 120, "reachable": True, "error": None}])
                    headers, body = request("/api/alerts?view=history&status=recovered&acknowledgment=acknowledged")
                    self.assertIn(b"200 OK", headers)
                    self.assertEqual([item["id"] for item in json.loads(body)["alerts"]], [alert_id])
                    headers, _ = request("/api/alerts?view=history&status=active")
                    self.assertIn(b"400", headers)
                    headers, _ = request("/api/alerts/999/acknowledge", "POST", same_origin)
                    self.assertIn(b"404", headers)
                    headers, _ = request("/api/alerts?page=0")
                    self.assertIn(b"400", headers)
                    with mock.patch.object(sampler.health.history, "alerts", side_effect=dashboard.sqlite3.Error("failed")):
                        headers, _ = request("/api/alerts")
                        self.assertIn(b"503", headers)
                    headers, body = request("/api/connections")
                    self.assertIn(b"200 OK", headers)
                    self.assertFalse(json.loads(body)["enabled"])
                    headers, body = request("/api/connection-storage")
                    self.assertIn(b"200 OK", headers)
                    self.assertFalse(json.loads(body)["available"])
                    audit_dir = Path(directory) / "audit"
                    audit_dir.mkdir()
                    (audit_dir / "events-00000000000000000001.jsonl").write_text(json.dumps({
                        "time": 1000, "type": "accepted", "remote": "192.0.2.1:443", "server_name": "app.test",
                    }) + "\n")
                    audit.Indexer(audit_dir).build({}, once=True)
                    (audit_dir / "status.json").write_text(json.dumps({
                        "updated": time.time(), "storage": {"used_bytes": 123, "limit_bytes": 456},
                    }))
                    with mock.patch.object(dashboard, "AUDIT_DIR", audit_dir), mock.patch.object(dashboard, "AUDIT_ENABLED", True):
                        headers, body = request("/api/connection-storage")
                        self.assertIn(b"200 OK", headers)
                        self.assertEqual(json.loads(body),
                                         {"available": True, "used_bytes": 123, "limit_bytes": 456})
                        headers, body = request("/api/connections?page=1&target=app")
                        self.assertIn(b"200 OK", headers)
                        self.assertEqual(json.loads(body)["total"], 1)
                        with mock.patch.object(dashboard.Handler, "log_message") as log:
                            request("/api/connections?page=1&endpoint=private-filter")
                            self.assertNotIn("private-filter", str(log.call_args_list))
                        headers, _ = request("/api/connections?page=1&page_size=11")
                        self.assertIn(b"400", headers)
                    headers, body = request("/logo-light.svg")
                    self.assertIn(b"200 OK", headers)
                    self.assertIn(b"image/svg+xml", headers)
                    self.assertEqual(body, (PATH.parent / "logo-light.svg").read_bytes())

                    class IconLink(HTMLParser):
                        href = None

                        def handle_starttag(self, tag, attrs):
                            attrs = dict(attrs)
                            if tag == "link" and "icon" in attrs.get("rel", "").split():
                                self.href = attrs.get("href")

                    _, page = request("/")
                    parser = IconLink()
                    parser.feed(page.decode())
                    self.assertIsNotNone(parser.href, "Dashboard must declare a favicon")
                    headers, body = request(parser.href)
                    self.assertIn(b"200 OK", headers)
                    self.assertIn(b"image/svg+xml", headers)
                    icon = ET.fromstring(body)
                    self.assertEqual(icon.tag, "{http://www.w3.org/2000/svg}svg")
                    self.assertGreater(len(list(icon.iter())), 1)
                finally:
                    server.shutdown()
                    thread.join()
            dashboard.prepare_socket(path)
            self.assertFalse(path.exists())
            path.write_text("do not remove")
            with self.assertRaisesRegex(RuntimeError, "unexpected"):
                dashboard.prepare_socket(path)


if __name__ == "__main__":
    unittest.main()
