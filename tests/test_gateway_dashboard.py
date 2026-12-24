import importlib.util
import json
import socket
import tempfile
import threading
import unittest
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
            sampler = dashboard.Sampler("127.0.0.1", 8080, "lo")
            sampler.sample()
            dashboard.Handler.sampler = sampler
            with dashboard.Server(str(path), dashboard.Handler) as server:
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    with self.assertRaisesRegex(RuntimeError, "already active"):
                        dashboard.prepare_socket(path)
                    with socket.socket(socket.AF_UNIX) as client:
                        client.connect(str(path))
                        client.sendall(b"GET /api/metrics HTTP/1.0\r\n\r\n")
                        parts = []
                        while chunk := client.recv(65536):
                            parts.append(chunk)
                    headers, body = b"".join(parts).split(b"\r\n\r\n", 1)
                    self.assertIn(b"200 OK", headers)
                    self.assertEqual(json.loads(body)["listener"], "127.0.0.1:8080")
                    with socket.socket(socket.AF_UNIX) as client:
                        client.connect(str(path))
                        client.sendall(b"GET /logo-light.svg HTTP/1.0\r\n\r\n")
                        parts = []
                        while chunk := client.recv(65536):
                            parts.append(chunk)
                    headers, body = b"".join(parts).split(b"\r\n\r\n", 1)
                    self.assertIn(b"200 OK", headers)
                    self.assertIn(b"image/svg+xml", headers)
                    self.assertEqual(body, (PATH.parent / "logo-light.svg").read_bytes())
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
