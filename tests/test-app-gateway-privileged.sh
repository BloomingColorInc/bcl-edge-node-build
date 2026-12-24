#!/usr/bin/env bash
set -euo pipefail

[[ "${1:-}" == "--yes" && $# -eq 1 ]] || {
  echo "Usage: APP_GATEWAY_TEST_IMAGE=<test-image> bash tests/test-app-gateway-privileged.sh --yes" >&2
  echo "Starts temporary containers in an isolated network namespace; never binds a host port." >&2
  exit 2
}
IMAGE="${APP_GATEWAY_TEST_IMAGE:?Set APP_GATEWAY_TEST_IMAGE to a separately built gateway test image}"
SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
for tool in docker openssl curl jq; do
  command -v "$tool" >/dev/null || { echo "Missing test dependency: $tool" >&2; exit 1; }
done
docker image inspect "$IMAGE" >/dev/null || { echo "Test image is unavailable: $IMAGE" >&2; exit 1; }

compose_config="$(env -i PATH="$PATH" HOME="$HOME" docker compose --project-name gateway-test-config \
  --project-directory "$SOURCE_ROOT" --env-file "$SOURCE_ROOT/app-gateway/gateway.env.example" \
  --file "$SOURCE_ROOT/docker-compose.app-gateway.yml" config --format json)"
jq -e '.services["app-gateway"] |
  .user == "0:0" and .network_mode == "host" and .read_only == true and
  .cap_drop == ["ALL"] and .cap_add == ["NET_BIND_SERVICE"] and
  (.security_opt | index("no-new-privileges:true") != null)' <<< "$compose_config" >/dev/null \
  || { echo "Compose security settings do not match the test runtime" >&2; exit 1; }
existing_ids="$(docker ps -aq --no-trunc)"
existing_containers=()
if [[ -n "$existing_ids" ]]; then
  mapfile -t existing_containers <<< "$existing_ids"
fi
existing_before=""
if ((${#existing_containers[@]})); then
  existing_before="$(docker inspect --format '{{.Id}}|{{.RestartCount}}|{{.State.StartedAt}}' "${existing_containers[@]}" | sort)"
fi

WORK_DIR="$(mktemp -d)"
UPSTREAM=""
GATEWAY=""
cleanup() {
  if [[ -n "$GATEWAY" ]]; then docker rm -f "$GATEWAY" >/dev/null || echo "Failed to remove gateway test container $GATEWAY" >&2; fi
  if [[ -n "$UPSTREAM" ]]; then docker rm -f "$UPSTREAM" >/dev/null || echo "Failed to remove upstream test container $UPSTREAM" >&2; fi
  rm -f "$WORK_DIR/server.key" "$WORK_DIR/server.crt" "$WORK_DIR/upstream.caddy" \
    "$WORK_DIR/gateway.caddy" "$WORK_DIR/invalid.caddy" "$WORK_DIR/peer.crt" "$WORK_DIR/generated.caddy" \
    "$WORK_DIR/repo/scripts/app-gateway-ops.sh" "$WORK_DIR/repo/scripts/edge-node-ui.sh" \
    "$WORK_DIR/repo/app-gateway/applications.conf" "$WORK_DIR/repo/app-gateway/gateway.env"
  for directory in "$WORK_DIR/repo/scripts" "$WORK_DIR/repo/app-gateway" "$WORK_DIR/repo"; do
    if [[ -d "$directory" ]]; then rmdir "$directory" || echo "Failed to remove test directory $directory" >&2; fi
  done
  rmdir "$WORK_DIR"
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$WORK_DIR/server.key" \
  -out "$WORK_DIR/server.crt" -subj '/CN=allowed.test.invalid' \
  -addext 'subjectAltName=DNS:allowed.test.invalid,DNS:unauthorized.test.invalid' \
  -addext 'basicConstraints=critical,CA:TRUE' >/dev/null 2>&1
chmod 644 "$WORK_DIR/server.key"
cat > "$WORK_DIR/upstream.caddy" <<'EOF'
{
  admin off
  auto_https off
}
https://allowed.test.invalid:19443, https://unauthorized.test.invalid:19443 {
  bind 127.0.0.1
  tls /test/server.crt /test/server.key
  @protected path /protected
  header @protected WWW-Authenticate "Basic realm=\"gateway-test\""
  respond @protected "authentication required" 401
  respond "isolated-gateway-upstream-ok" 200
}
EOF
cat > "$WORK_DIR/invalid.caddy" <<'EOF'
{
  admin off
  layer4 {
    tcp/127.0.0.1:65536 {
      route {
        close
      }
    }
  }
}
EOF

modules="$(docker run --rm --pull never --network none "$IMAGE" list-modules)"
grep -Fxq 'layer4.handlers.proxy' <<< "$modules"
grep -Fxq 'layer4.handlers.close' <<< "$modules"
grep -Fxq 'layer4.matchers.tls' <<< "$modules"
grep -Fxq 'tls.handshake_match.sni' <<< "$modules"
mkdir -p "$WORK_DIR/repo/scripts" "$WORK_DIR/repo/app-gateway"
cp "$SOURCE_ROOT/scripts/app-gateway-ops.sh" "$SOURCE_ROOT/scripts/edge-node-ui.sh" "$WORK_DIR/repo/scripts/"
cp "$SOURCE_ROOT/app-gateway/applications.conf" "$WORK_DIR/repo/app-gateway/"
sed -e 's/^APP_GATEWAY_SITE_CODE=.*/APP_GATEWAY_SITE_CODE=LOU/' \
  -e 's/^APP_GATEWAY_LISTEN_IP=.*/APP_GATEWAY_LISTEN_IP=10.130.10.101/' \
  -e 's/^APP_GATEWAY_ENABLED_HOSTNAMES=.*/APP_GATEWAY_ENABLED_HOSTNAMES=robin.internal-apps.aws.internal.bloomingcolor.com/' \
  "$SOURCE_ROOT/app-gateway/gateway.env.example" > "$WORK_DIR/repo/app-gateway/gateway.env"
bash "$WORK_DIR/repo/scripts/app-gateway-ops.sh" render > "$WORK_DIR/generated.caddy"
adapted="$(docker run --rm --pull never --network none \
  --mount "type=bind,src=$WORK_DIR/generated.caddy,dst=/etc/caddy/Caddyfile,readonly" \
  "$IMAGE" adapt --config /etc/caddy/Caddyfile --adapter caddyfile)"
jq -e '(.admin.disabled == true) and (.apps | has("http") | not) and
  ([.apps.layer4.servers[] | .listen[]] == ["tcp/10.130.10.101:443"]) and
  ([.apps.layer4.servers[] | .routes[] | .match[]? | .tls.sni[]?] ==
    ["robin.internal-apps.aws.internal.bloomingcolor.com"]) and
  ([.apps.layer4.servers[] | .routes[] | .handle[]? | select(.handler == "proxy") | .upstreams[]?.dial[]?] ==
    ["tcp/100.115.206.224:443"]) and
  ([.apps.layer4.servers[] | .routes[] | .handle[]? | select(.handler == "close")] | length == 1)' \
  <<< "$adapted" >/dev/null || { echo "Generated Caddyfile failed its SNI and upstream audit" >&2; exit 1; }
docker run --rm --pull never --network none \
  --mount "type=bind,src=$WORK_DIR/generated.caddy,dst=/etc/caddy/Caddyfile,readonly" \
  "$IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
echo "PASS: generated Caddyfile adapts and validates with the fixed upstream and SNI allowlist."
if invalid_output="$(docker run --rm --pull never --network none \
  --mount "type=bind,src=$WORK_DIR/invalid.caddy,dst=/etc/caddy/Caddyfile,readonly" \
  "$IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1)"; then
  echo "Invalid listener unexpectedly validated" >&2
  exit 1
fi
grep -Eiq '65536|invalid port|out of range' <<< "$invalid_output" \
  || { printf 'Invalid listener failed for an unexpected reason:\n%s\n' "$invalid_output" >&2; exit 1; }

UPSTREAM="$(docker run -d --pull never --network none --sysctl net.ipv4.ip_unprivileged_port_start=1024 \
  --user 0:0 --read-only --security-opt no-new-privileges --cap-drop ALL \
  --tmpfs /tmp:rw,noexec,nosuid,size=16m -e XDG_CONFIG_HOME=/tmp/config -e XDG_DATA_HOME=/tmp/data \
  --mount "type=bind,src=$WORK_DIR/upstream.caddy,dst=/etc/caddy/Caddyfile,readonly" \
  --mount "type=bind,src=$WORK_DIR/server.crt,dst=/test/server.crt,readonly" \
  --mount "type=bind,src=$WORK_DIR/server.key,dst=/test/server.key,readonly" \
  "$IMAGE")"
if ! threshold="$(docker exec "$UPSTREAM" cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"; then
  docker logs "$UPSTREAM" >&2
  echo "Isolated TLS upstream failed to start" >&2
  exit 1
fi
[[ "$threshold" == "1024" ]] || { echo "Test namespace does not enforce privileged ports" >&2; exit 1; }

for port in 8443 443; do
  cat > "$WORK_DIR/gateway.caddy" <<EOF
{
  admin off
  layer4 {
    tcp/127.0.0.1:$port {
      @approved tls sni allowed.test.invalid
      route @approved {
        proxy tcp/127.0.0.1:19443
      }
      route {
        close
      }
    }
  }
}
EOF
  if [[ "$port" == 443 ]]; then
    if output="$(docker run --rm --pull never --network "container:$UPSTREAM" --user 100:101 \
      --read-only --security-opt no-new-privileges --cap-drop ALL --cap-add NET_BIND_SERVICE \
      --tmpfs /tmp:rw,noexec,nosuid,size=16m -e XDG_CONFIG_HOME=/tmp/config -e XDG_DATA_HOME=/tmp/data \
      --mount "type=bind,src=$WORK_DIR/gateway.caddy,dst=/etc/caddy/Caddyfile,readonly" "$IMAGE" 2>&1)"; then
      echo "Non-root gateway unexpectedly bound privileged TCP/443" >&2
      exit 1
    fi
    grep -Fq 'bind: permission denied' <<< "$output" \
      || { printf 'Non-root reproduction failed for a different reason:\n%s\n' "$output" >&2; exit 1; }
    echo "PASS: non-root Caddy reproduces the privileged-port failure."
  fi
  docker run --rm --pull never --network "container:$UPSTREAM" --user 0:0 --read-only \
    --security-opt no-new-privileges --cap-drop ALL --cap-add NET_BIND_SERVICE \
    --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --mount "type=bind,src=$WORK_DIR/gateway.caddy,dst=/etc/caddy/Caddyfile,readonly" \
    "$IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
  GATEWAY="$(docker run -d --pull never --network "container:$UPSTREAM" --user 0:0 \
    --read-only --security-opt no-new-privileges --cap-drop ALL --cap-add NET_BIND_SERVICE \
    --tmpfs /tmp:rw,noexec,nosuid,size=16m -e XDG_CONFIG_HOME=/tmp/config -e XDG_DATA_HOME=/tmp/data \
    --mount "type=bind,src=$WORK_DIR/gateway.caddy,dst=/etc/caddy/Caddyfile,readonly" \
    --mount "type=bind,src=$WORK_DIR/server.crt,dst=/test/server.crt,readonly" "$IMAGE")"
  ready=false
  for _ in {1..20}; do
    if docker exec "$GATEWAY" curl --noproxy '*' --silent --show-error --fail \
      --connect-timeout 1 --max-time 2 --cacert /test/server.crt \
      --resolve "allowed.test.invalid:$port:127.0.0.1" "https://allowed.test.invalid:$port/" 2>/dev/null \
      | grep -Fxq 'isolated-gateway-upstream-ok'; then
      ready=true
      break
    fi
    sleep 1
  done
  if [[ "$ready" != true ]]; then
    docker logs "$GATEWAY" >&2
    docker logs "$UPSTREAM" >&2
    echo "Gateway did not serve approved TLS traffic on TCP/$port" >&2
    exit 1
  fi
  bash -c 'source "$1/scripts/app-gateway-ops.sh"; DOCKER_CMD=(docker); CONTAINER_NAME="$2"; gateway_runtime_ready 127.0.0.1 "$3"' \
    _ "$SOURCE_ROOT" "$GATEWAY" "$port" \
    || { echo "Deployment readiness check did not identify Caddy listener on TCP/$port" >&2; exit 1; }
  if bash -c 'source "$1/scripts/app-gateway-ops.sh"; DOCKER_CMD=(docker); CONTAINER_NAME="$2"; gateway_owns_listener 127.0.0.1 19443' \
    _ "$SOURCE_ROOT" "$GATEWAY"; then
    echo "Gateway incorrectly claimed the upstream's listener" >&2
    exit 1
  fi
  status="$(docker exec "$GATEWAY" cat /proc/1/status)"
  awk '$1=="Uid:" {u=$2} $1=="CapEff:" {e=$2} $1=="CapPrm:" {p=$2}
       $1=="CapBnd:" {b=$2} $1=="NoNewPrivs:" {n=$2}
       END {exit !(u=="0" && e=="0000000000000400" && p==e && b==e && n=="1")}' <<< "$status" \
    || { echo "Unexpected runtime UID, capabilities, or no-new-privileges state" >&2; exit 1; }
  if netadmin_output="$(docker exec "$GATEWAY" ip link set lo down 2>&1)"; then
    echo "Gateway unexpectedly administered the test network interface" >&2
    exit 1
  fi
  grep -qi 'operation not permitted' <<< "$netadmin_output" \
    || { printf 'Network administration test failed unexpectedly: %s\n' "$netadmin_output" >&2; exit 1; }
  auth_headers="$(docker exec "$GATEWAY" curl --noproxy '*' --silent --show-error --dump-header - --output /dev/null \
    --cacert /test/server.crt --resolve "allowed.test.invalid:$port:127.0.0.1" \
    "https://allowed.test.invalid:$port/protected")"
  grep -Eq '^HTTP/[^ ]+ 401' <<< "$auth_headers" \
    && grep -iq '^www-authenticate: Basic realm="gateway-test"' <<< "$auth_headers" \
    || { echo "Upstream authentication challenge was not passed through" >&2; exit 1; }
  docker exec "$GATEWAY" curl --noproxy '*' --silent --show-error --fail \
    --cacert /test/server.crt --resolve 'unauthorized.test.invalid:19443:127.0.0.1' \
    'https://unauthorized.test.invalid:19443/' >/dev/null \
    || { echo "Unauthorized test name is not accepted by upstream; SNI rejection test would be inconclusive" >&2; exit 1; }
  if docker exec "$GATEWAY" curl --noproxy '*' --silent --show-error --connect-timeout 2 --max-time 4 \
    --cacert /test/server.crt --resolve "unauthorized.test.invalid:$port:127.0.0.1" \
    "https://unauthorized.test.invalid:$port/" >/dev/null 2>&1; then
    echo "Unauthorized SNI unexpectedly succeeded" >&2
    exit 1
  fi
  docker exec "$GATEWAY" curl --noproxy '*' --silent --show-error --output /dev/null \
    --write-out '%{certs}' --cacert /test/server.crt \
    --resolve "allowed.test.invalid:$port:127.0.0.1" "https://allowed.test.invalid:$port/" > "$WORK_DIR/peer.crt"
  [[ "$(openssl x509 -in "$WORK_DIR/peer.crt" -noout -fingerprint -sha256)" == \
     "$(openssl x509 -in "$WORK_DIR/server.crt" -noout -fingerprint -sha256)" ]] \
    || { echo "TLS peer certificate differs from upstream" >&2; exit 1; }
  printf 'PASS: TCP/%s, minimal effective capability, approved SNI, rejection, and upstream certificate.\n' "$port"
  docker rm -f "$GATEWAY" >/dev/null
  GATEWAY=""
done
if ((${#existing_containers[@]})); then
  existing_after="$(docker inspect --format '{{.Id}}|{{.RestartCount}}|{{.State.StartedAt}}' "${existing_containers[@]}" | sort)"
  [[ "$existing_before" == "$existing_after" ]] \
    || { echo "A pre-existing container changed during the test; investigate concurrent activity" >&2; exit 1; }
fi
echo "PASS: pre-existing containers retained their IDs, restart counts, and start times."
