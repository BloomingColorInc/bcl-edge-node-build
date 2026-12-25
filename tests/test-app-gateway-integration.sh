#!/usr/bin/env bash

set -euo pipefail

[[ "${1:-}" == "--yes" && $# -eq 1 ]] || {
  printf 'Usage: bash tests/test-app-gateway-integration.sh --yes\n' >&2
  printf 'This test starts a temporary loopback TLS upstream and isolated Docker Compose project.\n' >&2
  exit 2
}

command -v docker >/dev/null 2>&1 || { echo "Docker is required" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "OpenSSL is required" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required" >&2; exit 1; }
command -v ss >/dev/null 2>&1 || { echo "ss is required" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker daemon is unavailable" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "Docker Compose plugin is required" >&2; exit 1; }
docker_context="$(docker context show)"
docker_endpoint="$(docker context inspect "$docker_context" --format '{{.Endpoints.docker.Host}}')"
[[ -z "${DOCKER_HOST:-}" || "${DOCKER_HOST}" == unix://* ]] \
  || { echo "Integration tests require a local Docker endpoint" >&2; exit 1; }
[[ -z "${DOCKER_CONTEXT:-}" || "$docker_context" == "$DOCKER_CONTEXT" ]] \
  || { echo "Selected Docker context is not local" >&2; exit 1; }
[[ "${DOCKER_HOST:-$docker_endpoint}" == unix://* ]] \
  || { echo "Integration tests require a local Docker endpoint" >&2; exit 1; }

IMAGE="${APP_GATEWAY_TEST_IMAGE:-bcl-app-gateway:local}"
AUDIT_IMAGE="${APP_GATEWAY_AUDIT_TEST_IMAGE:-}"
SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$IMAGE" =~ ^[A-Za-z0-9._:/-]+$ ]] || { echo "Unsafe image reference" >&2; exit 1; }
[[ -z "$AUDIT_IMAGE" || "$AUDIT_IMAGE" =~ ^[A-Za-z0-9._:/-]+$ ]] || { echo "Unsafe collector image reference" >&2; exit 1; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "Test image is not built locally; run the explicit app-gateway build command first." >&2
  exit 1
}
if [[ -n "$AUDIT_IMAGE" ]]; then
  docker image inspect "$AUDIT_IMAGE" >/dev/null 2>&1 || { echo "Collector test image is not built locally." >&2; exit 1; }
fi

UPSTREAM_PORT=18443
LISTEN_PORT=18444
PROJECT="app-gateway-integration-$$"
TEST_CONTAINER="app-gateway-integration-$$"
WORK_DIR="$(mktemp -d)"
chmod 700 "$WORK_DIR"
UPSTREAM_PID=""
AUDIT_PID=""
COMPOSE_STARTED=false
COLLECTOR_STARTED=false
COMPOSE=(docker compose --project-name "$PROJECT" --project-directory "$WORK_DIR" --file "$WORK_DIR/compose.yml")

cleanup() {
  if [[ "$COMPOSE_STARTED" == "true" ]]; then
    "${COMPOSE[@]}" stop gateway >/dev/null 2>&1 || true
    "${COMPOSE[@]}" rm --force --stop gateway >/dev/null 2>&1 || true
  fi
  if [[ "$COLLECTOR_STARTED" == "true" ]]; then
    "${COMPOSE[@]}" stop collector >/dev/null 2>&1 || true
    "${COMPOSE[@]}" rm --force --stop collector >/dev/null 2>&1 || true
  fi
  if [[ -n "$UPSTREAM_PID" ]]; then
    kill "$UPSTREAM_PID" 2>/dev/null || true
    wait "$UPSTREAM_PID" 2>/dev/null || true
  fi
  if [[ -n "$AUDIT_PID" ]]; then
    kill "$AUDIT_PID" 2>/dev/null || true
    wait "$AUDIT_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

port_available() {
  local listeners
  listeners="$(ss -H -lnt "sport = :$1" 2>/dev/null)" || return 2
  [[ -z "$listeners" ]]
}

port_available "$UPSTREAM_PORT" || { echo "Loopback test port $UPSTREAM_PORT is occupied" >&2; exit 1; }
port_available "$LISTEN_PORT" || { echo "Loopback test port $LISTEN_PORT is occupied" >&2; exit 1; }

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$WORK_DIR/test.key" -out "$WORK_DIR/test.crt" \
  -subj '/CN=allowed.test.invalid' \
  -addext 'subjectAltName=DNS:allowed.test.invalid' \
  -addext 'basicConstraints=critical,CA:TRUE' \
  -addext 'keyUsage=digitalSignature,keyEncipherment,keyCertSign' >/dev/null 2>&1
chmod 600 "$WORK_DIR/test.key"

start_upstream() {
  python3 - "$UPSTREAM_PORT" "$WORK_DIR/test.crt" "$WORK_DIR/test.key" <<'PY' >"$WORK_DIR/upstream.log" 2>&1 &
import http.server
import ssl
import sys

port, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"x" * 262144 if self.path == "/throughput-test" else b"gateway-integration-upstream-ok\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
  UPSTREAM_PID=$!
}

start_upstream
cat > "$WORK_DIR/Caddyfile" <<EOF
{
  admin off
  layer4 {
    tcp/127.0.0.1:$LISTEN_PORT {
      @approved tls sni allowed.test.invalid
      route @approved {
        proxy tcp/127.0.0.1:$UPSTREAM_PORT
      }
      route {
        close
      }
    }
  }
}
EOF
chmod 644 "$WORK_DIR/Caddyfile"
cat > "$WORK_DIR/compose.yml" <<EOF
services:
  gateway:
    image: $IMAGE
    container_name: $TEST_CONTAINER
    network_mode: host
    restart: "no"
    read_only: true
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    tmpfs:
      - /tmp:rw,noexec,nosuid,size=16m
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
EOF

capture_other_containers() {
  local ids
  ids="$(docker ps -aq --no-trunc)"
  [[ -n "$ids" ]] || return 0
  local -a container_ids=()
  mapfile -t container_ids <<< "$ids"
  docker inspect --format '{{.Id}}|{{.Name}}|{{.RestartCount}}|{{.State.StartedAt}}' "${container_ids[@]}" \
    | grep -v "|/$TEST_CONTAINER|" | sort || true
}

containers_before="$(capture_other_containers)"
modules="$("${COMPOSE[@]}" run --rm --no-deps gateway list-modules)"
grep -Fxq 'layer4.handlers.proxy' <<< "$modules"
adapted="$("${COMPOSE[@]}" run --rm --no-deps gateway adapt --config /etc/caddy/Caddyfile --adapter caddyfile --pretty)"
jq -e \
  --arg listen "tcp/127.0.0.1:$LISTEN_PORT" \
  --arg upstream "tcp/127.0.0.1:$UPSTREAM_PORT" '
    (.apps | has("http") | not) and
    (.apps.layer4.servers | length == 1) and
    ([.apps.layer4.servers[] | .listen[]] == [$listen]) and
    ([.apps.layer4.servers[] | .routes[] | .match[]? | .tls.sni[]?] == ["allowed.test.invalid"]) and
    ([.apps.layer4.servers[] | .routes[] | .handle[]? | select(.handler == "proxy") | .upstreams[]?.dial[]?] == [$upstream]) and
    ([.apps.layer4.servers[] | .routes[] | .handle[]? | select(.handler == "close")] | length == 1)
  ' <<< "$adapted" >/dev/null
"${COMPOSE[@]}" run --rm --no-deps gateway validate --config /etc/caddy/Caddyfile --adapter caddyfile
COMPOSE_STARTED=true
"${COMPOSE[@]}" up -d --no-deps gateway

probe_url="https://allowed.test.invalid:$LISTEN_PORT/"
probe_resolve="allowed.test.invalid:$LISTEN_PORT:127.0.0.1"
ready=false
for _ in $(seq 1 20); do
  if curl --silent --show-error --fail --cacert "$WORK_DIR/test.crt" \
    --connect-timeout 1 --max-time 3 --resolve "$probe_resolve" "$probe_url" \
    | grep -Fq 'gateway-integration-upstream-ok'; then
    ready=true
    break
  fi
  sleep 0.5
done
[[ "$ready" == "true" ]] || { echo "Approved SNI did not reach the TLS upstream" >&2; exit 1; }
printf 'PASS: original upstream TLS certificate and hostname verified through the gateway.\n'

for sni in unauthorized.test.invalid ""; do
  if [[ -n "$sni" ]]; then
    output="$(timeout 6 openssl s_client -connect "127.0.0.1:$LISTEN_PORT" -servername "$sni" -brief </dev/null 2>&1 || true)"
  else
    output="$(timeout 6 openssl s_client -connect "127.0.0.1:$LISTEN_PORT" -noservername -brief </dev/null 2>&1 || true)"
  fi
  if grep -qE 'CONNECTION ESTABLISHED|Protocol version:' <<< "$output"; then
    echo "Unapproved or missing SNI completed a TLS handshake" >&2
    exit 1
  fi
  printf 'PASS: %s was rejected before TLS termination.\n' "${sni:-missing SNI}"
done

plaintext_output="$(timeout 5 bash -c \
  'exec 3<>/dev/tcp/$1/$2; printf "GET / HTTP/1.0\r\n\r\n" >&3; IFS= read -r -t 2 -u 3 line || true; printf "%s" "$line"' \
  _ 127.0.0.1 "$LISTEN_PORT" 2>/dev/null || true)"
[[ -z "$plaintext_output" ]] || { echo "Plaintext request received a response" >&2; exit 1; }
printf 'PASS: plaintext HTTP was not forwarded as an application response.\n'

kill "$UPSTREAM_PID"
wait "$UPSTREAM_PID" 2>/dev/null || true
UPSTREAM_PID=""
if curl --silent --show-error --connect-timeout 2 --max-time 4 \
  --cacert "$WORK_DIR/test.crt" --resolve "$probe_resolve" "$probe_url" >/dev/null 2>&1; then
  echo "Gateway unexpectedly succeeded while its upstream was stopped" >&2
  exit 1
fi
printf 'PASS: upstream outage failed closed without restarting the gateway.\n'

start_upstream
ready=false
for _ in $(seq 1 20); do
  if curl --silent --show-error --fail --cacert "$WORK_DIR/test.crt" \
    --connect-timeout 1 --max-time 3 --resolve "$probe_resolve" "$probe_url" \
    | grep -Fq 'gateway-integration-upstream-ok'; then
    ready=true
    break
  fi
  sleep 0.5
done
[[ "$ready" == "true" ]] || { echo "Gateway did not recover after upstream returned" >&2; exit 1; }
printf 'PASS: approved SNI recovered after upstream availability returned.\n'

"${COMPOSE[@]}" stop gateway >/dev/null
"${COMPOSE[@]}" rm --force --stop gateway >/dev/null
COMPOSE_STARTED=false

mkdir -m 710 "$WORK_DIR/audit-socket"
mkdir -m 700 "$WORK_DIR/audit-data"
start_collector() {
  if [[ -n "$AUDIT_IMAGE" ]]; then
    COLLECTOR_STARTED=true
    "${COMPOSE[@]}" up -d --no-deps --no-build collector
  else
    python3 - "$SOURCE_ROOT/app-gateway/audit/collector.py" "$WORK_DIR" <<'PY' >"$WORK_DIR/collector.log" 2>&1 &
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location("gateway_audit", sys.argv[1])
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)
root = Path(sys.argv[2])
collector.SOCKET_PATH = root / "audit-socket/ingest.sock"
collector.DATA_DIR = root / "audit-data"
collector.STATUS_PATH = collector.DATA_DIR / "status.json"
collector.main()
PY
    AUDIT_PID=$!
  fi
  for _ in $(seq 1 50); do
    [[ -S "$WORK_DIR/audit-socket/ingest.sock" ]] && return 0
    if [[ -n "$AUDIT_PID" ]]; then kill -0 "$AUDIT_PID" 2>/dev/null || break; fi
    sleep 0.1
  done
  echo "Audit collector did not start" >&2
  return 1
}
stop_collector() {
  if [[ -n "$AUDIT_IMAGE" ]]; then
    "${COMPOSE[@]}" stop collector >/dev/null
  else
    kill "$AUDIT_PID"
    wait "$AUDIT_PID" 2>/dev/null || true
    AUDIT_PID=""
  fi
}
cat > "$WORK_DIR/Caddyfile" <<EOF
{
  admin off
  layer4 {
    tcp/127.0.0.1:$LISTEN_PORT {
      route {
        gateway_audit start
        subroute {
          @approved tls sni allowed.test.invalid
          route @approved {
            gateway_audit accepted
            proxy tcp/127.0.0.1:$UPSTREAM_PORT
          }
          route {
            gateway_audit rejected
            close
          }
        }
      }
    }
  }
}
EOF
cat > "$WORK_DIR/compose.yml" <<EOF
services:
  gateway:
    image: $IMAGE
    container_name: $TEST_CONTAINER
    user: "0:0"
    group_add: ["$(id -g)"]
    network_mode: host
    restart: "no"
    read_only: true
    security_opt: [no-new-privileges:true]
    cap_drop: [ALL]
    tmpfs:
      - /tmp:rw,noexec,nosuid,size=16m
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./audit-socket:/run/gateway-audit:ro
EOF
if [[ -n "$AUDIT_IMAGE" ]]; then
  cat >> "$WORK_DIR/compose.yml" <<EOF
  collector:
    image: $AUDIT_IMAGE
    user: "$(id -u):$(id -g)"
    network_mode: none
    read_only: true
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    restart: "no"
    volumes:
      - ./audit-socket:/run/gateway-audit
      - ./audit-data:/var/lib/gateway-audit
EOF
fi
start_collector
COMPOSE_STARTED=true
"${COMPOSE[@]}" up -d --no-deps gateway
ready=false
for _ in $(seq 1 20); do
  if curl --silent --show-error --fail --cacert "$WORK_DIR/test.crt" \
    --connect-timeout 1 --max-time 3 --resolve "$probe_resolve" "$probe_url" \
    | grep -Fq 'gateway-integration-upstream-ok'; then
    ready=true
    break
  fi
  sleep 0.5
done
[[ "$ready" == true ]] || { echo "Audit-enabled gateway failed TLS passthrough" >&2; exit 1; }
output="$(timeout 6 openssl s_client -connect "127.0.0.1:$LISTEN_PORT" -servername unauthorized.test.invalid \
  -brief </dev/null 2>&1 || true)"
if grep -qE 'CONNECTION ESTABLISHED|Protocol version:' <<< "$output"; then
  echo "Audit-enabled gateway allowed unapproved SNI" >&2
  exit 1
fi
timeout 6 openssl s_client -connect "127.0.0.1:$LISTEN_PORT" -noservername \
  -brief </dev/null >/dev/null 2>&1 || true
seq 1 20 | xargs -P 5 -I '{}' curl --silent --show-error --fail --cacert "$WORK_DIR/test.crt" \
  --connect-timeout 2 --max-time 5 --resolve "$probe_resolve" --output /dev/null "$probe_url"
sleep 1
python3 - "$WORK_DIR/audit-data" <<'PY'
import json
from pathlib import Path
import sys

events = [json.loads(line) for path in Path(sys.argv[1]).glob("events-*.jsonl") for line in path.read_text().splitlines()]
assert any(e["type"] == "accepted" and e.get("server_name") == "allowed.test.invalid" for e in events), events
assert any(e["type"] == "rejected" and e.get("server_name") == "unauthorized.test.invalid" for e in events), events
assert any(e["type"] == "incomplete" and not e.get("server_name") for e in events), events
assert sum(e["type"] == "accepted" for e in events) >= 21, events
PY
python3 - "$WORK_DIR/audit-data/status.json" "$WORK_DIR/test.crt" "$LISTEN_PORT" <<'PY'
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import time

path, cert, port = Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])

def snapshot(after):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if path.exists():
            item = json.loads(path.read_text()).get("gateway_metrics")
            if item and item["time"] >= after and item["active_connections"] == 0:
                return item
        time.sleep(0.1)
    raise AssertionError("Fresh quiescent gateway snapshot not received")

before = snapshot(time.time())
# A rejected ClientHello must not affect the approved-stream counters.
subprocess.run(["openssl", "s_client", "-connect", f"127.0.0.1:{port}",
                "-servername", "unauthorized.test.invalid", "-brief"],
               input=b"", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=6)
incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
tls = ssl.create_default_context(cafile=cert).wrap_bio(
    incoming, outgoing, server_side=False, server_hostname="allowed.test.invalid")
upload, download = 0, 0
response = bytearray()
with socket.create_connection(("127.0.0.1", port), timeout=5) as conn:
    def flush():
        global upload
        data = outgoing.read()
        if data:
            conn.sendall(data)
            upload += len(data)

    def receive():
        global download
        data = conn.recv(65536)
        download += len(data)
        if data:
            incoming.write(data)
        return bool(data)

    while True:
        try:
            tls.do_handshake()
            flush()
            break
        except ssl.SSLWantReadError:
            flush()
            assert receive(), "EOF during TLS handshake"
    tls.write(b"GET /throughput-test HTTP/1.0\r\nHost: allowed.test.invalid\r\n\r\n")
    flush()
    while True:
        try:
            data = tls.read(65536)
            if not data:
                break
            response.extend(data)
        except ssl.SSLWantReadError:
            flush()
            if not receive():
                break
        except ssl.SSLZeroReturnError:
            break
assert bytes(response).split(b"\r\n\r\n", 1)[1] == b"x" * 262144
after = snapshot(time.time())
assert after["instance"] == before["instance"]
assert after["upload_bytes"] - before["upload_bytes"] == upload, (before, after, upload)
assert after["download_bytes"] - before["download_bytes"] == download, (before, after, download)
print(f"PASS: exact encrypted gateway counters ({upload} upload, {download} download), rejected traffic excluded.")
PY
python3 - "$SOURCE_ROOT/app-gateway/dashboard/server.py" "$WORK_DIR/test.crt" "$LISTEN_PORT" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("dashboard_health", sys.argv[1])
dashboard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dashboard)
checks = dashboard.HealthChecks("127.0.0.1", int(sys.argv[3]), ["allowed.test.invalid"],
                               enabled=True, cafile=sys.argv[2])
checks.check()
result = checks.snapshot()["results"][0]
assert result["reachable"] and result["http_status"] == 200, result
assert result["certificate_expires"] is not None, result
print("PASS: per-app health probe reached the TLS upstream through the gateway with verified SNI.")
PY
stop_collector
curl --silent --show-error --fail --cacert "$WORK_DIR/test.crt" \
  --connect-timeout 1 --max-time 3 --resolve "$probe_resolve" "$probe_url" \
  | grep -Fq 'gateway-integration-upstream-ok' || { echo "Collector outage interrupted gateway traffic" >&2; exit 1; }
found=false
for _ in $(seq 1 20); do
  if "${COMPOSE[@]}" logs --tail 100 gateway 2>&1 | grep -q 'gateway connection logging unavailable'; then
    found=true
    break
  fi
  sleep 0.2
done
[[ "$found" == true ]] || { echo "Collector outage was not reported by the gateway" >&2; exit 1; }
start_collector
found=false
for _ in $(seq 1 20); do
  if python3 - "$WORK_DIR/audit-data/status.json" <<'PY' 2>/dev/null
import json
import sys
with open(sys.argv[1]) as file:
    assert json.load(file)["producer_dropped"] > 0
PY
  then
    found=true
    break
  fi
  sleep 0.5
done
[[ "$found" == true ]] || { echo "Collector recovery did not report dropped events" >&2; exit 1; }
printf 'PASS: audit events, socket permissions, collector outage, and recovery.\n'
"${COMPOSE[@]}" stop gateway >/dev/null
"${COMPOSE[@]}" rm --force --stop gateway >/dev/null
COMPOSE_STARTED=false
stop_collector
if [[ "$COLLECTOR_STARTED" == true ]]; then
  "${COMPOSE[@]}" rm --force --stop collector >/dev/null
  COLLECTOR_STARTED=false
fi
containers_after="$(capture_other_containers)"
[[ "$containers_before" == "$containers_after" ]] \
  || { echo "Unrelated Docker container IDs, restart counts, or start times changed" >&2; exit 1; }
printf 'PASS: unrelated Docker containers retained IDs, restart counts, and start times.\n'
