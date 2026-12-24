"""Opt-in Docker integration test; creates only a temporary loopback project."""

import base64
import http.client
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import ssl
import stat
import subprocess
import tempfile
import time
import unittest
import uuid
from contextlib import closing

ROOT = Path(__file__).resolve().parents[1]
AUDIT_SPEC = importlib.util.spec_from_file_location("gateway_audit_integration", ROOT / "app-gateway/audit/collector.py")
AUDIT = importlib.util.module_from_spec(AUDIT_SPEC)
AUDIT_SPEC.loader.exec_module(AUDIT)
CADDY = "caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
PASSWORD = "temporary-integration-test-password"


def command(*args, **kwargs):
    result = subprocess.run(args, text=True, capture_output=True, **kwargs)
    if result.returncode:
        raise RuntimeError(f"Command failed: {args[0]} {args[1]}\n{result.stdout}\n{result.stderr}")
    return result.stdout


class DashboardIntegration(unittest.TestCase):
    def test_https_authentication_and_isolation(self):
        with tempfile.TemporaryDirectory(prefix="bcl-dashboard-test-") as directory, socket.socket() as listener:
            root = Path(directory)
            shutil.copytree(ROOT / "app-gateway/dashboard", root / "app-gateway/dashboard")
            for name in ("Dockerfile.gateway-dashboard", "Dockerfile.gateway-dashboard.dockerignore",
                         "docker-compose.gateway-dashboard.yml", "docker-compose.gateway-dashboard-audit.yml"):
                shutil.copy(ROOT / name, root / name)
            image = "bcl-gateway-dashboard-test:" + uuid.uuid4().hex[:12]
            compose_file = root / "docker-compose.gateway-dashboard.yml"
            compose_file.write_text(compose_file.read_text().replace("bcl-gateway-dashboard-metrics:local", image))
            private = root / "app-gateway/dashboard-private"
            (private / "tls").mkdir(parents=True, mode=0o700)
            (private / "socket").mkdir(mode=0o700)
            audit = root / "app-gateway/audit-private/data"
            audit.mkdir(parents=True, mode=0o700)
            (audit / "status.json").write_text(json.dumps({
                "updated": time.time(), "producer_updated": time.time(),
                "producer_dropped": 0, "collector_dropped": 0, "error": None,
            }))
            (audit / "events-00000000000000000000.jsonl").write_text(json.dumps({
                "time": time.time(), "type": "rejected", "remote": "192.0.2.1:1234",
                "server_name": "unauthorized.test.invalid",
            }) + "\n")
            AUDIT.Indexer(audit).build({}, once=True)
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            gateway_port = listener.getsockname()[1]
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                web_port = reservation.getsockname()[1]

            env = root / "dashboard.env"
            env.write_text(
                f"DASHBOARD_UID={os.getuid()}\nDASHBOARD_GID={os.getgid()}\n"
                f"GATEWAY_LISTEN_IP=127.0.0.1\nGATEWAY_LISTEN_PORT={gateway_port}\nGATEWAY_INTERFACE=lo\n"
            )
            command("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=dashboard.test", "-addext", "subjectAltName=DNS:dashboard.test",
                    "-addext", "basicConstraints=critical,CA:FALSE",
                    "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
                    "-addext", "extendedKeyUsage=serverAuth",
                    "-keyout", str(private / "tls/key.pem"), "-out", str(private / "tls/cert.pem"))
            (private / "tls/key.pem").chmod(0o600)
            password_hash = command("docker", "run", "--rm", "-i", "--network", "none", CADDY,
                                    "caddy", "hash-password", "--bcrypt-cost", "10", input=PASSWORD + "\n").strip()
            example = (ROOT / "app-gateway/Caddyfile.dashboard.example").read_text()
            example = example.replace("gateway-monitor.example.internal:9443", f"dashboard.test:{web_port}")
            example = example.replace("192.0.2.10 100.64.0.10", "127.0.0.1 127.0.0.2")
            example = example.replace("REPLACE_WITH_CADDY_BCRYPT_HASH", password_hash)
            (private / "Caddyfile").write_text(example)
            compose = ("docker", "compose", "--env-file", str(env), "-f",
                       str(root / "docker-compose.gateway-dashboard.yml"), "-f",
                       str(root / "docker-compose.gateway-dashboard-audit.yml"),
                       "-p", "dashboard-test-" + uuid.uuid4().hex[:12])
            try:
                command(*compose, "up", "-d", "--build")
                context = ssl.create_default_context(cafile=str(private / "tls/cert.pem"))

                class LocalHTTPSConnection(http.client.HTTPSConnection):
                    def connect(self):
                        raw = socket.create_connection(("127.0.0.1", self.port), self.timeout)
                        self.sock = self._context.wrap_socket(raw, server_hostname=self.host)

                def request(path, auth=None, tls=context):
                    conn = LocalHTTPSConnection("dashboard.test", web_port, context=tls, timeout=3)
                    headers = {}
                    if auth:
                        headers["Authorization"] = "Basic " + base64.b64encode(auth.encode()).decode()
                    try:
                        conn.request("GET", path, headers=headers)
                        response = conn.getresponse()
                        return response.status, response.read()
                    finally:
                        conn.close()

                for attempt in range(40):
                    try:
                        status, _ = request("/")
                        if status == 401:
                            break
                    except (OSError, ssl.SSLError):
                        pass
                    time.sleep(0.25)
                else:
                    self.fail("HTTPS proxy did not become ready:\n" + command(*compose, "logs", "--no-color"))
                self.assertEqual(request("/")[0], 401)
                self.assertEqual(request("/api/metrics", "monitor:wrong")[0], 401)
                self.assertEqual(request("/api/connections")[0], 401)
                self.assertEqual(request("/logo-light.svg")[0], 401)
                for attempt in range(20):
                    status, page = request("/", "monitor:" + PASSWORD)
                    if status == 200:
                        break
                    time.sleep(0.25)
                else:
                    self.fail(f"Dashboard returned HTTP {status}:\n" + command(*compose, "logs", "--no-color"))
                self.assertIn(b"Gateway overview", page)
                status, logo = request("/logo-light.svg", "monitor:" + PASSWORD)
                self.assertEqual(status, 200)
                self.assertEqual(logo, (ROOT / "app-gateway/dashboard/logo-light.svg").read_bytes())
                status, body = request("/api/metrics", "monitor:" + PASSWORD)
                self.assertEqual(status, 200)
                data = json.loads(body)
                self.assertEqual(data["listener"], f"127.0.0.1:{gateway_port}")
                self.assertEqual(data["interface"], "lo")
                self.assertTrue(data["history"][-1]["listening"])
                status, body = request("/api/connections", "monitor:" + PASSWORD)
                self.assertEqual(status, 200)
                events = json.loads(body)
                self.assertTrue(events["enabled"])
                self.assertEqual(events["events"][0]["remote"], "192.0.2.1:1234")
                with closing(sqlite3.connect(audit / "index/events.sqlite3")) as writer, writer:
                    writer.execute("BEGIN IMMEDIATE")
                    writer.execute("UPDATE state SET ready = 1")
                    status, body = request("/api/connections?page=1&target=unauthorized", "monitor:" + PASSWORD)
                    self.assertEqual(status, 200)
                    self.assertEqual(json.loads(body)["total"], 1)
                command(*compose, "exec", "-T", "metrics", "python", "-c",
                        "import errno, os\n"
                        "try:\n"
                        " os.open('/var/lib/gateway-audit/read-only-probe', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)\n"
                        "except OSError as exc:\n"
                        " assert exc.errno == errno.EROFS, exc\n"
                        "else:\n"
                        " raise AssertionError('audit mount is writable')\n"
                        "assert not os.path.exists('/run/gateway-audit/ingest.sock')\n")
                with self.assertRaises(ssl.SSLCertVerificationError):
                    request("/", tls=ssl.create_default_context())
                with socket.create_connection(("127.0.0.2", web_port), timeout=3) as raw:
                    with context.wrap_socket(raw, server_hostname="dashboard.test") as second_address:
                        second_address.sendall(f"GET / HTTP/1.1\r\nHost: dashboard.test:{web_port}\r\nConnection: close\r\n\r\n".encode())
                        self.assertIn(b"401", second_address.recv(1024))
                with socket.socket() as other:
                    other.settimeout(1)
                    self.assertNotEqual(other.connect_ex(("127.0.0.3", web_port)), 0)
                self.assertEqual(stat.S_IMODE((private / "socket/metrics.sock").stat().st_mode), 0o700)
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                    udp.bind(("127.0.0.1", web_port))
                with socket.socket(socket.AF_UNIX) as backend:
                    backend.connect(str(private / "socket/metrics.sock"))
                    backend.sendall(b"GET /api/metrics HTTP/1.0\r\n\r\n")
                    self.assertIn(b"200 OK", backend.recv(1024))
            finally:
                command(*compose, "down", "--remove-orphans")
                subprocess.run(("docker", "image", "rm", image), text=True, capture_output=True)


if __name__ == "__main__":
    unittest.main()
