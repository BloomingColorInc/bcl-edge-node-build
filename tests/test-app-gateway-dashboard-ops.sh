#!/usr/bin/env bash
set -euo pipefail

SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/scripts" "$TEST_ROOT/app-gateway/dashboard" "$TEST_ROOT/app-gateway/dashboard-private/tls" \
  "$TEST_ROOT/app-gateway/dashboard-private/socket" "$TEST_ROOT/bin"
cp "$SOURCE_ROOT/scripts/"{app-gateway-dashboard-ops.sh,app-gateway-ops.sh,edge-node-ops.sh,edge-node-ui.sh} "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/scripts/dashboard-health-config.py" "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/app-gateway/dashboard/server.py" "$TEST_ROOT/app-gateway/dashboard/"
cp "$SOURCE_ROOT/scripts/trust-gateway-dashboard-ca.sh" "$TEST_ROOT/scripts/"
touch "$TEST_ROOT/scripts/bootstrap-edge-node.sh"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard.yml" "$TEST_ROOT/"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard-ca.yml" "$TEST_ROOT/"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard-audit.yml" "$TEST_ROOT/"
cp "$SOURCE_ROOT/docker-compose.gateway-dashboard-health-ca.yml" "$TEST_ROOT/"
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
  info) [[ "${MOCK_FORCE_SUDO:-0}" == 0 || "${MOCK_SUDO_ACTIVE:-0}" == 1 ]] ;;
  'context show') printf 'default\n' ;;
  'context inspect default --format {{.Endpoints.docker.Host}}') printf '%s\n' "${MOCK_ENDPOINT:-unix:///var/run/docker.sock}" ;;
  'compose version') exit 0 ;;
  ps*)
    if [[ "${MOCK_PS_FAIL:-0}" == 1 ]]; then
      printf '%s\n' 'Docker access denied' >&2
      exit 1
    fi
    if [[ "${MOCK_PS_EMPTY:-0}" == 0 ]]; then
      printf '%s\n' 'dashboard-web: Up 5 minutes' 'dashboard-metrics: Exited (1) 2 minutes ago'
    fi
    ;;
  run*hash-password*)
    if [[ "${DASHBOARD_TEST_REAL_CADDY:-0}" == 1 ]]; then exec "$REAL_DOCKER" "$@"; fi
    IFS= read -r ignored_password
    printf '%s\n' '$2a$10$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ;;
  run*validate*)
    [[ "${MOCK_CADDY_VALIDATE_FAIL:-0}" == 0 ]] || exit 1
    if [[ "${DASHBOARD_TEST_REAL_CADDY:-0}" == 1 ]]; then exec "$REAL_DOCKER" "$@"; fi
    if [[ -n "${MOCK_CA_SOURCE:-}" ]]; then
      previous=""
      for arg in "$@"; do
        if [[ "$previous" == -v && "$arg" == *:/data ]]; then
          target="${arg%:/data}/caddy/pki/authorities/local"
          mkdir -p "$target"
          cp "$MOCK_CA_SOURCE/root.crt" "$MOCK_CA_SOURCE/root.key" "$target/"
        fi
        previous="$arg"
      done
    fi
    exit 0
    ;;
  compose*)
    site=unset previous=""
    for arg in "$@"; do
      if [[ "$previous" == --env-file ]] && grep -q '^DASHBOARD_SITE_CODE=' "$arg"; then
        site="$(sed -n 's/^DASHBOARD_SITE_CODE=//p' "$arg")"
        printf 'site-file %s\n' "$arg" >> "$MOCK_LOG"
      fi
      previous="$arg"
    done
    printf 'env uid=%s listener=%s project=%s orphans=%s env_site=%s site=%s\n' "${DASHBOARD_UID-unset}" "${GATEWAY_LISTEN_IP-unset}" "${COMPOSE_PROJECT_NAME-unset}" "${COMPOSE_REMOVE_ORPHANS-unset}" "${DASHBOARD_SITE_CODE-unset}" "$site" >> "$MOCK_LOG"
    [[ "${MOCK_COMPOSE_FAIL:-0}" == 0 ]] || exit 1
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TEST_ROOT/bin/docker"
cat > "$TEST_ROOT/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == -A ]] || exit 1
printf 'sudo %s\n' "$*" >> "$MOCK_LOG"
shift
export MOCK_SUDO_ACTIVE=1
exec "$@"
EOF
chmod +x "$TEST_ROOT/bin/sudo"
export PATH="$TEST_ROOT/bin:/usr/bin:/bin"
dashboard() { bash "$TEST_ROOT/scripts/edge-node-ops.sh" app-gateway-dashboard "$@"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

dashboard status > "$TEST_ROOT/output"
grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/output" || fail "status project"
if grep -q 'Action:' "$TEST_ROOT/output"; then fail "direct status must not show a menu action header"; fi
grep -Fq -- '--project-name edge-app-gateway-dashboard' "$MOCK_LOG" || fail "project isolation"
grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard.yml ps --all" "$MOCK_LOG" || fail "status command"
[[ ! -e "$TEST_ROOT/.env" ]] || fail "direct dashboard dispatch must not create .env"

: > "$MOCK_LOG"
dashboard menu-status > "$TEST_ROOT/brief-output"
grep -Fq 'dashboard-web: Up 5 minutes' "$TEST_ROOT/brief-output" || fail "brief running container"
grep -Fq 'dashboard-metrics: Exited (1) 2 minutes ago' "$TEST_ROOT/brief-output" || fail "brief stopped container"
grep -Fq 'ps -a --filter label=com.docker.compose.project=edge-app-gateway-dashboard --format {{.Names}}: {{.Status}}' "$MOCK_LOG" || fail "brief project filter and format"
if grep -q '^sudo ' "$MOCK_LOG"; then fail "menu summary must not prompt for sudo"; fi
MOCK_PS_EMPTY=1 dashboard menu-status > "$TEST_ROOT/brief-output"
grep -Fq 'No dashboard containers found.' "$TEST_ROOT/brief-output" || fail "empty dashboard summary"
MOCK_PS_FAIL=1 dashboard menu-status > "$TEST_ROOT/brief-output"
grep -Fq 'Status unavailable: Docker access denied' "$TEST_ROOT/brief-output" || fail "dashboard summary must show Docker errors"
: > "$MOCK_LOG"
MOCK_ENDPOINT=tcp://example:2375 dashboard menu-status > "$TEST_ROOT/brief-output"
grep -Fq 'Status unavailable:' "$TEST_ROOT/brief-output" || fail "remote Docker summary must be unavailable"
if grep -q '^ps ' "$MOCK_LOG"; then fail "menu summary must not query a remote Docker daemon"; fi
: > "$MOCK_LOG"
DOCKER_CONTEXT=default DOCKER_HOST=unix:///tmp/docker.sock MOCK_ENDPOINT=tcp://example:2375 \
  dashboard menu-status > "$TEST_ROOT/brief-output"
grep -Fq 'Status unavailable:' "$TEST_ROOT/brief-output" || fail "remote context must not be masked by Docker host"
if grep -q '^ps ' "$MOCK_LOG"; then fail "menu summary must reject a remote Docker context"; fi

: > "$MOCK_LOG"
if dashboard deploy > /dev/null 2>&1; then fail "deploy must require confirmation"; fi
[[ ! -s "$MOCK_LOG" ]] || fail "unconfirmed deployment contacted Docker"
dashboard validate >/dev/null
grep -Fq 'config --quiet' "$MOCK_LOG" || fail "validation runs Compose config"

: > "$MOCK_LOG"
export DASHBOARD_UID=0 GATEWAY_LISTEN_IP=0.0.0.0 COMPOSE_PROJECT_NAME=wrong COMPOSE_REMOVE_ORPHANS=1
dashboard redeploy --yes > "$TEST_ROOT/deploy-brief-output"
grep -Fq 'env uid=unset listener=unset project=unset orphans=unset' "$MOCK_LOG" || fail "ambient overrides cleared"
grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "redeploy rebuilds and recreates"
grep -Fq 'dashboard-web: Up 5 minutes' "$TEST_ROOT/deploy-brief-output" || fail "deployment shows brief container state"
grep -Fq 'ps -a --filter label=com.docker.compose.project=edge-app-gateway-dashboard --format {{.Names}}: {{.Status}}' "$MOCK_LOG" || fail "deployment brief status must be project filtered"
if grep -Fq 'ps --all' "$MOCK_LOG"; then fail "deployment must not show wide Compose status"; fi
if grep -Fq 'docker-compose.app-gateway.yml' "$MOCK_LOG"; then fail "dashboard cannot target gateway project"; fi
unset DASHBOARD_UID GATEWAY_LISTEN_IP COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

if MOCK_PS_FAIL=1 dashboard redeploy --yes > /dev/null 2> "$TEST_ROOT/deploy-status-error"; then
  fail "deployment status query failure must be reported"
fi
grep -Fq 'deployment was requested, but container status could not be read' "$TEST_ROOT/deploy-status-error" || fail "status failure must distinguish deployment from status query"

: > "$MOCK_LOG"
dashboard redeploy --yes > /dev/null 2> "$TEST_ROOT/site-warning"
grep -q 'site=$' "$MOCK_LOG" || fail "missing site must not be passed through"
grep -Fq 'Site unavailable' "$TEST_ROOT/site-warning" || fail "missing site warning"
printf 'APP_GATEWAY_SITE_CODE=LOM\n' > "$TEST_ROOT/app-gateway/gateway.env"
: > "$MOCK_LOG"
DASHBOARD_SITE_CODE=LOU dashboard redeploy --yes > /dev/null
grep -Fq 'env_site=unset site=LOM' "$MOCK_LOG" || fail "gateway site must override ambient dashboard site"
site_file="$(sed -n 's/^site-file //p' "$MOCK_LOG" | tail -n 1)"
[[ -n "$site_file" && ! -e "$site_file" ]] || fail "temporary site file must be removed after success"
: > "$MOCK_LOG"
if MOCK_COMPOSE_FAIL=1 dashboard redeploy --yes > /dev/null 2>&1; then fail "Compose error must propagate"; fi
site_file="$(sed -n 's/^site-file //p' "$MOCK_LOG" | tail -n 1)"
[[ -n "$site_file" && ! -e "$site_file" ]] || fail "temporary site file must be removed after failure"
printf 'APP_GATEWAY_SITE_CODE=LOU\n' > "$TEST_ROOT/app-gateway/gateway.env"
: > "$MOCK_LOG"
MOCK_FORCE_SUDO=1 dashboard redeploy --yes > /dev/null
grep -Fq 'site=LOU' "$MOCK_LOG" || fail "gateway site must survive sudo"
printf 'APP_GATEWAY_SITE_CODE=LOM\nAPP_GATEWAY_SITE_CODE=LOU\n' > "$TEST_ROOT/app-gateway/gateway.env"
: > "$MOCK_LOG"
dashboard redeploy --yes > /dev/null 2> "$TEST_ROOT/site-warning"
grep -q 'site=$' "$MOCK_LOG" || fail "duplicate site must not be passed through"
grep -Fq 'Site unavailable' "$TEST_ROOT/site-warning" || fail "duplicate site warning"
printf 'APP_GATEWAY_SITE_CODE=lom\n' > "$TEST_ROOT/app-gateway/gateway.env"
: > "$MOCK_LOG"
dashboard redeploy --yes > /dev/null 2> "$TEST_ROOT/site-warning"
grep -q 'site=$' "$MOCK_LOG" || fail "invalid site must not be passed through"
grep -Fq 'Site unavailable' "$TEST_ROOT/site-warning" || fail "invalid site warning"
rm "$TEST_ROOT/app-gateway/gateway.env"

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
  grep -Fq 'dashboard-web: Up 5 minutes' "$TEST_ROOT/menu-output" || fail "dashboard menu shows brief status"
  : > "$MOCK_LOG"
  printf '3\nn\nn\nn\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/cancel-output" 2>&1
  grep -q 'Cancelled' "$TEST_ROOT/cancel-output" || fail "menu should report cancellation"
  if grep -Eq '^run |^compose .* (up|rm|start|stop|restart)' "$MOCK_LOG"; then fail "cancelled menu deployment mutated Docker"; fi
  printf 'q\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/edge-node-ops.sh' menu" /dev/null > "$TEST_ROOT/main-brief-output"
  if grep -Fq 'Gateway Dashboard Containers' "$TEST_ROOT/main-brief-output"; then fail "main menu must not show dashboard status"; fi
  printf '12\n1\n\nb\nq\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/edge-node-ops.sh' menu" /dev/null > "$TEST_ROOT/main-menu-output"
  grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/main-menu-output" || fail "main menu opens dashboard"
  printf '20\n1\n\nb\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-ops.sh' menu" /dev/null > "$TEST_ROOT/gateway-menu-output"
  grep -q 'Dashboard Compose project: edge-app-gateway-dashboard' "$TEST_ROOT/gateway-menu-output" || fail "gateway menu opens dashboard"
  cat > "$TEST_ROOT/bin/tput" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  clear) printf '__TEST_SCREEN_CLEAR__\n' ;;
  cols) printf '96\n' ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$TEST_ROOT/bin/tput"
  assert_action_screen() {
    awk -v header="$2" -v body="$3" -v trigger="${4:-Select action >}" '
      index($0, trigger) { selected=1; cleared=0; headed=0 }
      selected && /__TEST_SCREEN_CLEAR__/ { cleared=1 }
      selected && index($0, header) && cleared { headed=1 }
      selected && index($0, body) && headed { found=1 }
      END { exit !found }
    ' "$1" || fail "screen clear and action header must precede $3"
  }
  printf '1\n\nb\n' | TERM=xterm EDGE_NODE_OPS_DASHBOARD_CLEAR=1 timeout 30 \
    script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/dashboard-action-output"
  assert_action_screen "$TEST_ROOT/dashboard-action-output" "Action: Gateway Dashboard: Status" "Dashboard Compose project:"
  if printf '2\nINVALID\n' | TERM=xterm EDGE_NODE_OPS_DASHBOARD_CLEAR=1 timeout 30 \
    script -qec "bash '$TEST_ROOT/scripts/app-gateway-ops.sh' menu" /dev/null > "$TEST_ROOT/gateway-action-output" 2>&1; then
    fail "invalid gateway site should be rejected"
  fi
  assert_action_screen "$TEST_ROOT/gateway-action-output" "Action: Gateway: Initialize Site Configuration" "Site code (LOU/LOM)"
  printf '3\n3\nn\n\nb\nq\n' | TERM=xterm EDGE_NODE_OPS_DASHBOARD_CLEAR=1 timeout 30 \
    script -qec "bash '$TEST_ROOT/scripts/edge-node-ops.sh' menu" /dev/null > "$TEST_ROOT/portainer-action-output"
  assert_action_screen "$TEST_ROOT/portainer-action-output" "Action: Portainer: Stop" "Stop Portainer container"
  TERM=xterm EDGE_NODE_OPS_DASHBOARD_CLEAR=1 timeout 30 script -qec \
    "bash -c 'source \"$TEST_ROOT/scripts/edge-node-ui.sh\"; ui_action_header \"Test Action\"; ui_clear; printf \"ACTION_BODY\\n\"'" \
    /dev/null > "$TEST_ROOT/repeated-clear-output"
  [[ "$(grep -c 'Action: Test Action' "$TEST_ROOT/repeated-clear-output")" -eq 2 ]] || fail "action header must survive a subsequent clear"
  assert_action_screen "$TEST_ROOT/repeated-clear-output" "Action: Test Action" "ACTION_BODY" "__TEST_SCREEN_CLEAR__"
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
    if printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ntest-password-123\nn\ny\n' \
      | MOCK_CADDY_VALIDATE_FAIL=1 timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/invalid-output" 2>&1; then
      fail "wizard must reject failed Caddy validation"
    fi
    [[ ! -e "$TEST_ROOT/app-gateway/dashboard.env" && ! -e "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" ]] || fail "failed validation must not save configuration"
    if grep -Fq 'up -d --build' "$MOCK_LOG"; then fail "failed validation must not deploy"; fi
    : > "$MOCK_LOG"
    printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ntest-password-123\nn\ny\n' \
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
    printf 'n\nn\ny\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/redeploy-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/redeploy-output"; fail "wizard reuse"; }
    cmp -s "$TEST_ROOT/original-caddy" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "redeploy changed existing Caddyfile"
    cmp -s "$TEST_ROOT/original-cert" "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" || fail "redeploy rotated certificate"
    sed -i 's/^NETBIRD_INTERFACE=.*/NETBIRD_INTERFACE=custom0/' "$TEST_ROOT/app-gateway/dashboard.env"
    printf 'DASHBOARD_HEALTH_CHECKS_ENABLED=false\nDASHBOARD_HEALTH_CHECKS_JSON='\''{"app.test.invalid":{"path":"/health","statuses":[200]}}'\''\n' >> "$TEST_ROOT/app-gateway/dashboard.env"
    printf 'y\ny\n\n\n\n\n19444\n\n\n\nn\nn\nn\ny\n' \
      | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/edit-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/edit-output"; fail "wizard edit"; }
    grep -Fq 'https://dashboard.test:19444 {' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "edited dashboard port"
    grep -Fxq 'NETBIRD_INTERFACE=custom0' "$TEST_ROOT/app-gateway/dashboard.env" || fail "wizard edit lost tunnel interface"
    grep -Fxq 'DASHBOARD_HEALTH_CHECKS_ENABLED=false' "$TEST_ROOT/app-gateway/dashboard.env" || fail "wizard edit lost probe opt-in setting"
    grep -Fq '"path":"/health"' "$TEST_ROOT/app-gateway/dashboard.env" || fail "wizard edit lost per-app overrides"
    cmp -s "$TEST_ROOT/original-cert" "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" || fail "edit unexpectedly rotated certificate"
    grep -q 'Previous configuration backup' "$TEST_ROOT/edit-output" || fail "edit reports protected backup"
    printf 'APP_GATEWAY_ENABLED_HOSTNAMES=app.test.invalid\n' >> "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_LOG"
    printf 'y\n' | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-health-checks" /dev/null > "$TEST_ROOT/health-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/health-output"; fail "health-check opt-in"; }
    grep -Fxq 'DASHBOARD_HEALTH_CHECKS_ENABLED=true' "$TEST_ROOT/app-gateway/dashboard.env" || fail "probe flag not enabled"
    grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "probe opt-in must recreate dashboard"
    if grep -Fq 'docker-compose.app-gateway.yml' "$MOCK_LOG"; then fail "probe opt-in must not deploy gateway"; fi

    : > "$MOCK_LOG"
    printf '15\n1\n1\n/ask\n1\n2\n200,403\ns\ny\nn\n\nb\n' | timeout 45 script -qec \
      "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/health-config-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/health-config-output"; fail "health-check configuration menu"; }
    grep -Fq '1) app.test.invalid' "$TEST_ROOT/health-config-output" || fail "health settings must list enabled apps"
    grep -Fq '"path":"/ask","statuses":[200,403]' "$TEST_ROOT/app-gateway/dashboard.env" || fail "health override not saved"
    grep -Fxq 'DASHBOARD_HEALTH_CHECKS_ENABLED=true' "$TEST_ROOT/app-gateway/dashboard.env" || fail "health enablement changed"
    grep -Fq 'Dashboard not deployed' "$TEST_ROOT/health-config-output" || fail "declined deployment not reported"
    if grep -Fq 'up -d --build' "$MOCK_LOG"; then fail "declined health settings deployment must not run Compose up"; fi
    [[ "$(stat -c %a "$TEST_ROOT/app-gateway/dashboard.env")" == 600 ]] || fail "health settings file mode"

    : > "$MOCK_LOG"
    printf '1\n1\n/ready\ns\ny\ny\n' | timeout 45 script -qec \
      "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' configure-health-checks" /dev/null > "$TEST_ROOT/health-config-deploy" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/health-config-deploy"; fail "confirmed health-check deployment"; }
    grep -Fq '"path":"/ready","statuses":[200,403]' "$TEST_ROOT/app-gateway/dashboard.env" || fail "updated path not saved"
    grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "confirmed health settings deployment must recreate dashboard"
    if grep -Fq 'docker-compose.app-gateway.yml' "$MOCK_LOG"; then fail "health settings must not deploy gateway"; fi

    printf 'APP_GATEWAY_ENABLED_HOSTNAMES=\n' > "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_LOG"
    printf '1\n3\ns\ny\n' | timeout 45 script -qec \
      "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' configure-health-checks" /dev/null > "$TEST_ROOT/health-no-apps" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/health-no-apps"; fail "remove obsolete health override"; }
    grep -Fq 'Health checks are enabled but no gateway apps are configured' "$TEST_ROOT/health-no-apps" \
      || fail "empty enabled inventory must be reported before redeployment"
    if grep -Fq 'up -d --build' "$MOCK_LOG"; then fail "empty enabled inventory must not be deployed"; fi

    export MOCK_GATEWAY_LOG="$TEST_ROOT/gateway.log"
    cat > "$TEST_ROOT/scripts/app-gateway-ops.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
printf '%s\n' "$*" >> "$MOCK_GATEWAY_LOG"
[[ "${MOCK_GATEWAY_FAIL:-}" != "$1" ]] || exit 1
case "$1" in
  enable-audit)
    printf 'APP_GATEWAY_ENABLED=true\nAPP_GATEWAY_AUDIT_ENABLED=true\nAPP_GATEWAY_AUDIT_UID=%s\nAPP_GATEWAY_AUDIT_GID=%s\n' \
      "$3" "$5" > "$root/app-gateway/gateway.env"
    ;;
  deploy)
    mkdir -p "$root/app-gateway/audit-private/data"
    chmod 700 "$root/app-gateway/audit-private/data"
    ;;
esac
EOF
    printf 'APP_GATEWAY_ENABLED=true\nAPP_GATEWAY_AUDIT_ENABLED=false\n' > "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    printf '10\nn\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/audit-cancel-output" 2>&1
    grep -q 'Cancelled' "$TEST_ROOT/audit-cancel-output" || fail "logging menu cancellation"
    [[ ! -s "$MOCK_GATEWAY_LOG" ]] || fail "cancelled logging setup ran gateway commands"
    if grep -Eq '^run |^compose |^sudo ' "$MOCK_LOG"; then fail "cancelled logging setup ran Docker actions"; fi
    grep -Fxq 'APP_GATEWAY_AUDIT_ENABLED=false' "$TEST_ROOT/app-gateway/gateway.env" || fail "cancelled logging setup changed config"

    : > "$MOCK_LOG"
    if printf 'y\n' | MOCK_GATEWAY_FAIL=preflight timeout 30 script -qec \
      "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-logging" /dev/null > "$TEST_ROOT/audit-failure-output" 2>&1; then
      fail "failed gateway preflight must stop logging setup"
    fi
    grep -q 'dashboard was not redeployed' "$TEST_ROOT/audit-failure-output" || fail "logging failure must report partial state"
    [[ ! -s "$MOCK_LOG" ]] || fail "failed preflight must not deploy dashboard"
    grep -Fxq 'APP_GATEWAY_AUDIT_ENABLED=false' "$TEST_ROOT/app-gateway/gateway.env" || fail "failed preflight changed config"

    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    if printf 'y\n' | MOCK_GATEWAY_FAIL=build timeout 30 script -qec \
      "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-logging" /dev/null > "$TEST_ROOT/audit-build-failure-output" 2>&1; then
      fail "failed gateway build must stop logging setup"
    fi
    grep -q 'Gateway configuration or images may have changed' "$TEST_ROOT/audit-build-failure-output" || fail "partial setup must be reported"
    grep -Fxq 'APP_GATEWAY_AUDIT_ENABLED=true' "$TEST_ROOT/app-gateway/gateway.env" || fail "test should exercise a saved logging configuration"
    [[ ! -s "$MOCK_LOG" ]] || fail "failed gateway build must not deploy dashboard"

    printf 'APP_GATEWAY_ENABLED=true\nAPP_GATEWAY_AUDIT_ENABLED=false\n' > "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    printf '10\ny\n\nb\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/audit-menu-output" 2>&1
    grep -Fxq "enable-audit --uid $(id -u) --gid $(id -g) --yes" "$MOCK_GATEWAY_LOG" || fail "menu audit identity"
    grep -Fxq 'build --yes' "$MOCK_GATEWAY_LOG" || fail "menu audit build"
    grep -Fxq 'deploy --yes' "$MOCK_GATEWAY_LOG" || fail "menu gateway deploy"
    grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-audit.yml" "$MOCK_LOG" || fail "menu audit dashboard overlay"
    grep -Fq 'up -d --build --force-recreate' "$MOCK_LOG" || fail "menu dashboard redeploy"
    grep -q 'gateway can run even if the collector fails' "$TEST_ROOT/audit-menu-output" || fail "collector failure warning"

    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    printf 'n\ny\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/audit-existing-output" 2>&1 \
      || fail "redeploy with logging already enabled"
    [[ ! -s "$MOCK_GATEWAY_LOG" ]] || fail "existing logging should not restart gateway during dashboard-only redeploy"
    grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-audit.yml" "$MOCK_LOG" || fail "existing logging overlay"

    printf 'APP_GATEWAY_ENABLED=true\nAPP_GATEWAY_AUDIT_ENABLED=false\n' > "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    printf 'n\ny\ny\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/audit-wizard-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/audit-wizard-output"; fail "wizard logging opt-in"; }
    grep -Fxq "enable-audit --uid $(id -u) --gid $(id -g) --yes" "$MOCK_GATEWAY_LOG" || fail "wizard audit identity"
    grep -Fxq 'deploy --yes' "$MOCK_GATEWAY_LOG" || fail "wizard gateway deploy"
    grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-audit.yml" "$MOCK_LOG" || fail "wizard audit dashboard overlay"

    rm -f "$TEST_ROOT/app-gateway/dashboard.env" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" \
      "$TEST_ROOT/app-gateway/dashboard-private/tls/cert.pem" "$TEST_ROOT/app-gateway/dashboard-private/tls/key.pem"
    printf 'APP_GATEWAY_ENABLED=true\nAPP_GATEWAY_AUDIT_ENABLED=false\n' > "$TEST_ROOT/app-gateway/gateway.env"
    : > "$MOCK_GATEWAY_LOG"; : > "$MOCK_LOG"
    printf '127.0.0.1\n443\nlo\ndashboard.test\n19443\n127.0.0.1\n127.0.0.2\nmonitor\ntest-password-123\ntest-password-123\ny\ny\n' \
      | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' deploy" /dev/null > "$TEST_ROOT/audit-first-wizard-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/audit-first-wizard-output"; fail "first wizard logging opt-in"; }
    grep -Fxq "enable-audit --uid $(id -u) --gid $(id -g) --yes" "$MOCK_GATEWAY_LOG" || fail "first wizard audit identity"
    grep -Fxq 'deploy --yes' "$MOCK_GATEWAY_LOG" || fail "first wizard gateway deploy"
    grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-audit.yml" "$MOCK_LOG" || fail "first wizard audit dashboard overlay"
  fi
fi
if command -v script >/dev/null 2>&1 && [[ "$(id -u)" != 0 && "$(id -g)" != 0 ]]; then
  mkdir -p "$TEST_ROOT/ca-source"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Test dashboard CA' \
    -addext 'basicConstraints=critical,CA:TRUE' -keyout "$TEST_ROOT/ca-source/root.key" \
    -out "$TEST_ROOT/ca-source/root.crt" >/dev/null 2>&1
  chmod 600 "$TEST_ROOT/ca-source/root.key"
  export MOCK_CA_SOURCE="$TEST_ROOT/ca-source"
  cp "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" "$TEST_ROOT/pre-ca-caddy"
  cp "$TEST_ROOT/app-gateway/dashboard.env" "$TEST_ROOT/pre-ca-env"
  : > "$MOCK_LOG"
  if printf 'n\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-local-ca" /dev/null > "$TEST_ROOT/ca-cancel" 2>&1; then
    fail "CA migration cancellation must fail"
  fi
  cmp -s "$TEST_ROOT/pre-ca-caddy" "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "cancel changed Caddyfile"
  [[ ! -s "$MOCK_LOG" ]] || fail "cancel contacted Docker"
  if printf 'y\n' | MOCK_CADDY_VALIDATE_FAIL=1 timeout 30 script -qec \
    "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-local-ca" /dev/null > "$TEST_ROOT/ca-fail" 2>&1; then
    fail "CA migration must fail when validation fails"
  fi
  cmp -s "$TEST_ROOT/pre-ca-env" "$TEST_ROOT/app-gateway/dashboard.env" || fail "failed validation changed configuration"
  [[ ! -e "$TEST_ROOT/app-gateway/dashboard-private/caddy-data" ]] || fail "failed validation saved CA"
  : > "$MOCK_LOG"
  printf 'y\n' | timeout 30 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' enable-local-ca" /dev/null > "$TEST_ROOT/ca-output" 2>&1 \
    || { tail -n 25 "$TEST_ROOT/ca-output"; fail "CA migration"; }
  grep -Fxq 'DASHBOARD_TLS_MODE=internal' "$TEST_ROOT/app-gateway/dashboard.env" || fail "internal CA mode"
  grep -Fq 'tls internal' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "internal TLS directive"
  grep -Fq 'skip_install_trust' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "automatic host trust must be disabled"
  grep -Fq 'cert /data/caddy/pki/authorities/local/root.crt' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "CA must be pinned"
  grep -Fq -- "--file $TEST_ROOT/docker-compose.gateway-dashboard-ca.yml up -d --no-deps --force-recreate web" "$MOCK_LOG" || fail "only web should be recreated"
  dashboard show-local-ca > "$TEST_ROOT/ca-show"
  grep -Fq 'sha256 Fingerprint=' "$TEST_ROOT/ca-show" || fail "CA fingerprint displayed"
  : > "$MOCK_LOG"
  mv "$TEST_ROOT/app-gateway/dashboard-private/caddy-data/caddy/pki/authorities/local/root.key" "$TEST_ROOT/ca-key"
  if dashboard restart --yes >/dev/null 2>&1; then fail "missing CA key must prevent restart"; fi
  [[ ! -s "$MOCK_LOG" ]] || fail "missing CA must not contact Docker"
  mv "$TEST_ROOT/ca-key" "$TEST_ROOT/app-gateway/dashboard-private/caddy-data/caddy/pki/authorities/local/root.key"
  cp "$TEST_ROOT/app-gateway/dashboard-private/ca-fingerprint" "$TEST_ROOT/ca-fingerprint"
  printf 'y\ny\n\n\n\n\n19445\n\n\n\nn\ny\n' \
    | timeout 45 script -qec "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' redeploy" /dev/null > "$TEST_ROOT/ca-edit-output" 2>&1 \
    || { tail -n 25 "$TEST_ROOT/ca-edit-output"; fail "edit with local CA"; }
  grep -Fq 'https://dashboard.test:19445 {' "$TEST_ROOT/app-gateway/dashboard-private/Caddyfile" || fail "edit with local CA preserves wizard functionality"
  cmp -s "$TEST_ROOT/ca-fingerprint" "$TEST_ROOT/app-gateway/dashboard-private/ca-fingerprint" || fail "edit rotated CA"
  printf 'wrong fingerprint\n' > "$TEST_ROOT/app-gateway/dashboard-private/ca-fingerprint"
  if dashboard redeploy --yes >/dev/null 2>&1; then fail "changed CA fingerprint must prevent redeploy"; fi
  printf 'DASHBOARD_TLS_MODE=internal\n' >> "$TEST_ROOT/app-gateway/dashboard.env"
  if dashboard start --yes >/dev/null 2>&1; then fail "duplicate CA mode must prevent start"; fi
  dashboard stop --yes >/dev/null || fail "invalid CA mode must not prevent stopping the dashboard"

fi
if command -v script >/dev/null 2>&1 && [[ "$(id -u)" != 0 && "$(id -g)" != 0 ]] && command -v certutil >/dev/null 2>&1; then
  mkdir -p "$TEST_ROOT/client-bin" "$TEST_ROOT/client/snap/chromium/7" "$TEST_ROOT/client/snap/chromium/common"
  ln -s 7 "$TEST_ROOT/client/snap/chromium/current"
  cat > "$TEST_ROOT/client-bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CLIENT_SUDO_LOG"
EOF
  cat > "$TEST_ROOT/client-bin/update-ca-certificates" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$TEST_ROOT/client-bin/sudo" "$TEST_ROOT/client-bin/update-ca-certificates"
  export CLIENT_SUDO_LOG="$TEST_ROOT/client-sudo.log"
  export PATH="$TEST_ROOT/client-bin:$PATH"
  export HOME="$TEST_ROOT/client"
  fingerprint="$(openssl x509 -in "$MOCK_CA_SOURCE/root.crt" -noout -fingerprint -sha256 | cut -d= -f2)"
  : > "$CLIENT_SUDO_LOG"
  if printf '00\n' | timeout 30 script -qec "bash '$SOURCE_ROOT/scripts/trust-gateway-dashboard-ca.sh' '$MOCK_CA_SOURCE/root.crt'" /dev/null > "$TEST_ROOT/trust-fail" 2>&1; then
    fail "incorrect fingerprint must fail"
  fi
  [[ ! -s "$CLIENT_SUDO_LOG" ]] || fail "fingerprint mismatch modified system trust"
  printf '13\n%s\n00\n\nb\n' "$MOCK_CA_SOURCE/root.crt" | timeout 30 script -qec \
    "bash '$TEST_ROOT/scripts/app-gateway-dashboard-ops.sh' menu" /dev/null > "$TEST_ROOT/trust-menu" 2>&1
  grep -Fq 'Fingerprint does not match' "$TEST_ROOT/trust-menu" || fail "dashboard menu must invoke client trust"
  [[ ! -s "$CLIENT_SUDO_LOG" ]] || fail "rejected menu trust modified system trust"
  for attempt in 1 2; do
    printf '%s\ny\n' "$fingerprint" | timeout 30 script -qec \
      "bash '$SOURCE_ROOT/scripts/trust-gateway-dashboard-ca.sh' '$MOCK_CA_SOURCE/root.crt'" /dev/null > "$TEST_ROOT/trust-output" 2>&1 \
      || { tail -n 25 "$TEST_ROOT/trust-output"; fail "client trust installation"; }
  done
  [[ "$(grep -c 'Installed CA in' "$TEST_ROOT/trust-output")" == 3 ]] || fail "Chromium databases must be deduplicated"
  [[ -f "$HOME/.pki/nssdb/cert9.db" && -f "$HOME/snap/chromium/7/.pki/nssdb/cert9.db" \
     && -f "$HOME/snap/chromium/common/.pki/nssdb/cert9.db" ]] || fail "client NSS databases"
elif ! command -v certutil >/dev/null 2>&1; then
  printf '%s\n' "SKIP: client NSS trust tests require certutil"
fi
printf 'PASS: dashboard CLI and isolated Compose operations\n'
