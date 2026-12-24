import importlib.util
import json
import socket
import tempfile
import threading
import time
import unittest
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path
from unittest import mock

PATH = Path(__file__).resolve().parents[1] / "app-gateway/dashboard/server.py"
spec = importlib.util.spec_from_file_location("gateway_dashboard", PATH)
dashboard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dashboard)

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
            mock.patch.object(dashboard, "prepare_socket"),
            mock.patch.object(dashboard.os, "umask"),
            mock.patch.object(dashboard, "Server"),
            mock.patch.object(dashboard.threading, "Thread"),
            mock.patch.object(dashboard.Handler, "sampler"),
        ):
            dashboard.main()
            sampler.assert_called_once_with("127.0.0.1", "8080", "lo", site_code="LOM")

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
            sampler.sample()
            dashboard.Handler.sampler = sampler
            with dashboard.Server(str(path), dashboard.Handler) as server:
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    def request(resource):
                        with socket.socket(socket.AF_UNIX) as client:
                            client.connect(str(path))
                            client.sendall(f"GET {resource} HTTP/1.0\r\n\r\n".encode())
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
                    headers, body = request("/api/connections")
                    self.assertIn(b"200 OK", headers)
                    self.assertFalse(json.loads(body)["enabled"])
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
