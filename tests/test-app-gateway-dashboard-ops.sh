#!/usr/bin/env bash
set -euo pipefail

SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/scripts" "$TEST_ROOT/app-gateway/dashboard-private/tls" \
  "$TEST_ROOT/app-gateway/dashboard-private/socket" "$TEST_ROOT/bin"
cp "$SOURCE_ROOT/scripts/"{app-gateway-dashboard-ops.sh,app-gateway-ops.sh,edge-node-ops.sh,edge-node-ui.sh} "$TEST_ROOT/scripts/"
touch "$TEST_ROOT/scripts/bootstrap-edge-node.sh"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard.yml" "$TEST_ROOT/"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard-audit.yml" "$TEST_ROOT/"
cp "$SOURCE_ROOT/app-gateway/dashboard.env.example" "$TEST_ROOT/app-gateway/dashboard.env"
printf 'test configuration\n' > "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile"
touch "$TEST_ROOT/app-gateway/dashboard-private/tls/"{cert.pem,key.pem}
export MOCK_LOG="$TEST_ROOT/docker.log"
export REAL_DOCKER="$(command -v docker || true)"
export REAL_OPENSSL="$(command -v openssl)"
cat > "$TEST_ROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  info) exit 0 ;;
  'context show') printf 'default\n' ;;
  'context inspect default --format {{.Endpoints.docker.Host}}') printf '%s\n' "${MOCK_ENDPOINT:-unix:///var/run/docker.sock}" ;;
  'compose version') exit 0 ;;
  run*hash-password*)
    if [[ "${DASHBOARD_TEST_REAL_CADDY:-0}" == 1 ]]; then exec "$REAL_DOCKER" "$@"; fi
    IFS= read -r ignored_password
    printf '%s\n' '$2a$10$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ;;
  run*validate*)
    [[ "${MOCK_CADDY_VALIDATE_FAIL:-0}" == 0 ]] || exit 1
    if [[ "${DASHBOARD_TEST_REAL_CADDY:-0}" == 1 ]]; then exec "$REAL_DOCKER" "$@"; fi
    exit 0
    ;;
  compose*)
    printf 'env uid=%s listener=%s project=%s orphans=%s\n' "${DASHBOARD_UID-unset}" "${GATEWAY_LISTEN_IP-unset}" "${COMPOSE_PROJECT_NAME-unset}" "${COMPOSE_REMOVE_ORPHANS-unset}" >> "$MOCK_LOG"
    [[ "${MOCK_COMPOSE_FAIL:-0}" == 0 ]] || exit 1
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TEST_ROOT/bin/docker"
export PATH="$TEST_ROOT/bin:/usr/bin:/bin"
dashboard() { bash "$TEST_ROOT/scripts/edge-node-ops.sh" app-gateway-dashboard "$@"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

dashboard status > "$TEST_ROOT/output"
grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/output" || fail "status project"
grep -Fq -- '--project-name edge-app-gateway-dashboard' "$MOCK_LOG" || fail "project isolation"
grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard.yml ps --all" "$MOCK_LOG" || fail "status command"
[[ ! -e "$TEST_ROOT/.env" ]] || fail "direct dashboard dispatch must not create .env"

: > "$MOCK_LOG"
if dashboard deploy > /dev/null 2>&1; then fail "deploy must require confirmation"; fi
[[ ! -s "$MOCK_LOG" ]] || fail "unconfirmed deployment contacted Docker"
dashboard validate >/dev/null
grep -Fq 'config --quiet' "$MOCK_LOG" || fail "validation runs Compose config"

: > "$MOCK_LOG"
export DASHBOARD_UID=0 GATEWAY_LISTEN_IP=0.0.0.0 COMPOSE_PROJECT_NAME=wrong COMPOSE_REMOVE_ORPHANS=1
dashboard redeploy --yes > /dev/null
grep -Fq 'env uid=unset listener=unset project=unset orphans=unset' "$MOCK_LOG" || fail "ambient overrides cleared"
grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "redeploy rebuilds and recreates"
if grep -Fq 'docker-compose.app-gateway.yml' "$MOCK_LOG"; then fail "dashboard cannot target gateway project"; fi
unset DASHBOARD_UID GATEWAY_LISTEN_IP COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

for action in start stop restart; do
  : > "$MOCK_LOG"
  dashboard "$action" --yes >/dev/null
  grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard.yml $action" "$MOCK_LOG" || fail "$action command"
done
: > "$MOCK_LOG"
dashboard remove --yes >/dev/null
grep -Fq 'rm --force --stop' "$MOCK_LOG" || fail "remove targets containers only"
: > "$MOCK_LOG"
dashboard logs --follow >/dev/null
grep -Fq 'logs --tail 200 --follow' "$MOCK_LOG" || fail "log options"
if dashboard status --unexpected >/dev/null 2>&1; then fail "status rejects options"; fi
if dashboard stop --wrong >/dev/null 2>&1; then fail "mutation rejects invalid option"; fi
if MOCK_ENDPOINT=tcp://example:2375 dashboard status >/dev/null 2>&1; then fail "remote Docker endpoint accepted"; fi
if MOCK_COMPOSE_FAIL=1 dashboard deploy --yes >/dev/null 2>&1; then fail "Compose error must propagate"; fi
if [[ "$(id -u)" != 0 && "$(id -g)" != 0 ]]; then
  cp "$TEST_ROOT/app-gateway/dashboard.env" "$TEST_ROOT/dashboard-before-audit.env"
  sed -i "s/^DASHBOARD_UID=.*/DASHBOARD_UID=$(id -u)/; s/^DASHBOARD_GID=.*/DASHBOARD_GID=$(id -g)/" "$TEST_ROOT/app-gateway/dashboard.env"
  printf ' APP_GATEWAY_AUDIT_ENABLED = true\nAPP_GATEWAY_AUDIT_UID=%s\nAPP_GATEWAY_AUDIT_GID=%s\n' \
    "$(id -u)" "$(id -g)" > "$TEST_ROOT/app-gateway/gateway.env"
  if dashboard validate >/dev/null 2>&1; then fail "missing audit data directory must fail validation"; fi
  mkdir -p "$TEST_ROOT/app-gateway/audit-private/data"
  chmod 700 "$TEST_ROOT/app-gateway/audit-private/data"
  : > "$MOCK_LOG"
  dashboard validate >/dev/null || fail "matching audit identity should validate"
  grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-audit.yml" "$MOCK_LOG" || fail "dashboard audit overlay"
  printf 'APP_GATEWAY_AUDIT_ENABLED=false\n' >> "$TEST_ROOT/app-gateway/gateway.env"
  if dashboard validate >/dev/null 2>&1; then fail "duplicate audit setting must fail validation"; fi
  dashboard stop --yes >/dev/null || fail "invalid gateway configuration must not block dashboard stop"
  sed -i '$d' "$TEST_ROOT/app-gateway/gateway.env"
  sed -i 's/^APP_GATEWAY_AUDIT_UID=.*/APP_GATEWAY_AUDIT_UID=999999/' "$TEST_ROOT/app-gateway/gateway.env"
  if dashboard validate >/dev/null 2>&1; then fail "mismatched audit identity must fail validation"; fi
  rm "$TEST_ROOT/app-gateway/gateway.env"
  cp "$TEST_ROOT/dashboard-before-audit.env" "$TEST_ROOT/app-gateway/dashboard.env"
fi
printf 'REPLACE_WITH_CADDY_BCRYPT_HASH\n' > "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile"
: > "$MOCK_LOG"
if dashboard deploy --yes >/dev/null 2>&1; then fail "placeholder deployment must fail"; fi
[[ ! -s "$MOCK_LOG" ]] || fail "invalid config contacted Docker"

if command -v script >/dev/null 2>&1; then
  export TERM=dumb NO_COLOR=1 EDGE_NODE_OPS_DASHBOARD_CLEAR=0
  printf '1\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/menu-output"
  grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/menu-output" || fail "menu dispatches status"
  : > "$MOCK_LOG"
  printf '3\nn\nn\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/cancel-output" 2>&1
  grep -q 'Cancelled' "$TEST_ROOT/cancel-output" || fail "menu should report cancellation"
  [[ ! -s "$MOCK_LOG" ]] || fail "cancelled menu deployment contacted Docker"
  printf '12\n1\n\nb\nq\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/edge-node-ops.sh' menu" /dev/null > "$TEST_ROOT/main-menu-output"
  grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/main-menu-output" || fail "main menu opens dashboard"
  printf '20\n1\n\nb\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-ops.sh' menu" /dev/null > "$TEST_ROOT/gateway-menu-output"
  grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/gateway-menu-output" || fail "gateway menu opens dashboard"
  if [[ "$(id -u)" != 0 && "$(id -g)" != 0 ]]; then
    rm -f "$TEST_ROOT/app-gateway/dashboard.env" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" \
      "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" "$TEST_ROOT/app-gateway/dashboard-private/tls/key.pem"
    chmod 700 "$TEST_ROOT/app-gateway/dashboard-private" "$TEST_ROOT/app-gateway/dashboard-private/tls" "$TEST_ROOT/app-gateway/dashboard-private/socket"
    cat > "$TEST_ROOT/bin/ip" <<'EOF'
#!/usr/bin/env bash
printf '1: lo inet 127.0.0.1/8\n1: lo inet 127.0.0.2/8\n'
EOF
    cat > "$TEST_ROOT/bin/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == req ]]; then
  for arg in "$@"; do
    [[ "$arg" != -quiet ]] || { printf 'req: Unknown option or message digest: quiet\n' >&2; exit 1; }
  done
fi
exec "$REAL_OPENSSL" "$@"
EOF
    chmod +x "$TEST_ROOT/bin/ip" "$TEST_ROOT/bin/openssl"
    : > "$MOCK_LOG"
    if printf '127.0.0.1\n19443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\n' \
      | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/conflict-output" 2>&1; then
      fail "wizard must reject a gateway listener conflict"
    fi
    grep -q 'conflicts with the configured gateway listener' "$TEST_ROOT/conflict-output" || fail "conflict error"
    [[ ! -s "$MOCK_LOG" && ! -e "$TEST_ROOT/app-gateway/dashboard.env" ]] || fail "conflict must not contact Docker or write config"
    if printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ndifferent-password\n' \
      | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/mismatch-output" 2>&1; then
      fail "wizard must reject mismatched passwords"
    fi
    grep -q 'Passwords do not match' "$TEST_ROOT/mismatch-output" || fail "password mismatch error"
    [[ ! -s "$MOCK_LOG" && ! -e "$TEST_ROOT/app-gateway/dashboard.env" ]] || fail "mismatch must not contact Docker or write config"
    if printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ntest-password-123\ny\n' \
      | MOCK_CADDY_VALIDATE_FAIL=1 timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/invalid-output" 2>&1; then
      fail "wizard must reject failed Caddy validation"
    fi
    [[ ! -e "$TEST_ROOT/app-gateway/dashboard.env" && ! -e "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" ]] || fail "failed validation must not save configuration"
    if grep -Fq 'up -d --build' "$MOCK_LOG"; then fail "failed validation must not deploy"; fi
    : > "$MOCK_LOG"
    printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ntest-password-123\ny\n' \
      | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/wizard-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/wizard-output"; fail "first deployment wizard"; }
    grep -Fq 'https://dashboard.test:19443 {' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "wizard site"
    grep -Fq 'bind 127.0.0.1 127.0.0.2' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "wizard bindings"
    grep -Fxq 'GATEWAY_INTERFACE=lo' "$TEST_ROOT/app-gateway/dashboard.env" || fail "wizard metrics configuration"
    grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "wizard deployment"
    if grep -Fq 'test-password-123' "$MOCK_LOG" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" "$TEST_ROOT/app-gateway/dashboard.env"; then
      fail "plaintext password exposed in configuration or command arguments"
    fi
    [[ "$(stat -c %a "$TEST_ROOT/app-gateway/dashboard-private/tls/key.pem")" == 600 ]] || fail "private key mode"
    openssl x509 -in "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" -noout -checkhost dashboard.test | grep -q 'does match certificate' || fail "certificate hostname"
    cp "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" "$TEST_ROOT/original-caddy"
    cp "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" "$TEST_ROOT/original-cert"
    printf 'n\ny\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/redeploy-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/redeploy-output"; fail "wizard reuse"; }
    cmp -s "$TEST_ROOT/original-caddy" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "redeploy changed existing Caddyfile"
    cmp -s "$TEST_ROOT/original-cert" "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" || fail "redeploy rotated certificate"
    printf 'y\ny\n\n\n\n\n19444\n\n\n\nn\nn\ny\n' \
      | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/edit-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/edit-output"; fail "wizard edit"; }
    grep -Fq 'https://dashboard.test:19444 {' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "edited dashboard port"
    cmp -s "$TEST_ROOT/original-cert" "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" || fail "edit unexpectedly rotated certificate"
    grep -q 'Previous configuration backup' "$TEST_ROOT/edit-output" || fail "edit reports protected backup"
  fi
fi
printf 'PASS: dashboard CLI and isolated Compose operations\n'
