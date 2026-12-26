#!/usr/bin/env bash

set -euo pipefail

SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

mkdir -p "$TEST_ROOT/scripts" "$TEST_ROOT/app-gateway" "$TEST_ROOT/mock-bin"
MOCK_UFW_RULES="$TEST_ROOT/mock-ufw-rules"
MOCK_SUDO_LOG="$TEST_ROOT/mock-sudo.log"
MOCK_CURL_LOG="$TEST_ROOT/mock-curl.log"
export MOCK_UFW_RULES MOCK_SUDO_LOG MOCK_CURL_LOG
cp "$SOURCE_ROOT/scripts/app-gateway-ops.sh" "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/scripts/gateway-tty-askpass.sh" "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/scripts/edge-node-ops.sh" "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/scripts/edge-node-ui.sh" "$TEST_ROOT/scripts/"
cp "$SOURCE_ROOT/app-gateway/applications.conf" "$TEST_ROOT/app-gateway/"
cp "$SOURCE_ROOT/app-gateway/gateway.env.example" "$TEST_ROOT/app-gateway/"
printf 'UNRELATED_TEST_KEY=keep-this-value\n' > "$TEST_ROOT/.env"
printf 'UNRELATED_TEST_KEY=template-value\n' > "$TEST_ROOT/env_example.txt"
cat > "$TEST_ROOT/mock-bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ "${MOCK_DOCKER_MODE:-}" == "gateway-test" ]] || exit 1
case "$*" in
  info) exit 0 ;;
  "context show") printf 'default\n' ;;
  "context inspect default --format {{.Endpoints.docker.Host}}") printf 'unix:///var/run/docker.sock\n' ;;
  "compose version") printf 'Docker Compose version v2\n' ;;
  "inspect --format {{.State.Running}} bcl-app-gateway") printf 'true\n' ;;
  *) exit 1 ;;
esac
EOF
cat > "$TEST_ROOT/mock-bin/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-A" ]]; then
  shift
  printf 'askpass %s\n' "$*" >> "$MOCK_SUDO_LOG"
  printf 'helper %s\n' "${SUDO_ASKPASS:-unset}" >> "$MOCK_SUDO_LOG"
  if [[ "${MOCK_SUDO_DENIED:-}" == "1" ]]; then
    printf 'sudo authorization denied\n' >&2
    exit 1
  fi
  if [[ "${MOCK_SUDO_REQUIRE_TTY_HELPER:-}" == "1" ]]; then
    [[ "$("$SUDO_ASKPASS" 'Fixture prompt' </dev/null)" == fixture-response ]] || exit 1
  fi
fi
if [[ "${1:-}" == "-v" ]]; then
  printf 'authenticated\n' >> "$MOCK_SUDO_LOG"
  exit 0
fi
if [[ "${1:-}" == "ufw" ]]; then
  shift
  exec ufw "$@"
fi
exit 1
EOF
cat > "$TEST_ROOT/mock-bin/systemd-ask-password" <<'EOF'
#!/usr/bin/env bash
[[ -t 0 ]] || exit 1
printf 'fixture-response\n'
EOF
cat > "$TEST_ROOT/mock-bin/ip" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "-o -4 addr show" ]] || exit 1
printf '2: lan0 inet 10.130.10.101/24 brd 10.130.10.255 scope global lan0\n'
EOF
cat > "$TEST_ROOT/mock-bin/ufw" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  status)
    [[ "${2:-}" == "verbose" ]] || exit 1
    if [[ "${MOCK_UFW_INACTIVE:-}" == "1" ]]; then
      printf 'Status: inactive\n'
    else
      printf 'Status: active\nLogging: on (low)\nDefault: deny (incoming), allow (outgoing), deny (routed)\n'
    fi
    ;;
  show)
    [[ "${2:-}" == "added" ]] || exit 1
    printf "Added user rules (see 'ufw status' for running firewall):\n"
    [[ ! -f "$MOCK_UFW_RULES" ]] || cat "$MOCK_UFW_RULES"
    ;;
  allow)
    [[ "${2:-}" == "in" && "${3:-}" == "on" ]] || exit 1
    printf 'ufw %s\n' "$*" >> "$MOCK_UFW_RULES"
    printf 'Rule added\n'
    ;;
  *) exit 1 ;;
esac
EOF
cat > "$TEST_ROOT/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
url=""
for arg in "$@"; do url="$arg"; done
printf '%s\n' "$url" >> "$MOCK_CURL_LOG"
printf '200'
EOF
cat > "$TEST_ROOT/mock-bin/openssl" <<'EOF'
#!/usr/bin/env bash
printf 'connect: Connection refused\n'
exit 1
EOF
cat > "$TEST_ROOT/mock-bin/timeout" <<'EOF'
#!/usr/bin/env bash
shift
[[ "${1:-}" == "bash" ]] && exit 0
exec "$@"
EOF
chmod +x "$TEST_ROOT/mock-bin/docker" "$TEST_ROOT/mock-bin/sudo" "$TEST_ROOT/mock-bin/ip" \
  "$TEST_ROOT/mock-bin/ufw" "$TEST_ROOT/mock-bin/curl" "$TEST_ROOT/mock-bin/openssl" \
  "$TEST_ROOT/mock-bin/timeout" "$TEST_ROOT/mock-bin/systemd-ask-password"
export PATH="$TEST_ROOT/mock-bin:/usr/bin:/bin"

gateway() { bash "$TEST_ROOT/scripts/app-gateway-ops.sh" "$@"; }
fail_test() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

[[ "$(bash -c 'source "$1"; ui_menu_item 1 Status' _ "$TEST_ROOT/scripts/edge-node-ui.sh")" == ' 1) Status' ]] \
  || fail_test "single-digit menu labels should be padded to the shared number width"
[[ "$(bash -c 'source "$1"; ui_menu_item 10 Status' _ "$TEST_ROOT/scripts/edge-node-ui.sh")" == '10) Status' ]] \
  || fail_test "double-digit menu labels should use the shared number width"

catalog="$(gateway catalog)"
[[ "$(grep -cE '^(production|test)[[:space:]]' <<< "$catalog")" -eq 6 ]] || fail_test "catalog should list six hostnames"
[[ "$(grep -c '^test[[:space:]]' <<< "$catalog")" -eq 3 ]] || fail_test "catalog should classify three test hostnames"

gateway init --site LOU
[[ "$(stat -c '%a' "$TEST_ROOT/app-gateway/gateway.env")" == 600 ]] || fail_test "gateway.env should be mode 600"
grep -Fxq 'APP_GATEWAY_ENABLED=false' "$TEST_ROOT/app-gateway/gateway.env" || fail_test "new config should be disabled"
grep -Fxq 'APP_GATEWAY_ENABLED_HOSTNAMES=' "$TEST_ROOT/app-gateway/gateway.env" || fail_test "new config should have no enabled apps"
validation_output="$(gateway validate)" || fail_test "disabled default config should validate"
grep -q 'PASS: gateway environment' <<< "$validation_output" || fail_test "disabled default config should validate"
if gateway enable-gateway --yes >/dev/null 2>&1; then fail_test "gateway cannot be enabled before an app is selected"; fi

cp "$TEST_ROOT/app-gateway/gateway.env" "$TEST_ROOT/config.before-reinit"
if gateway init --site LOM >/dev/null 2>&1; then fail_test "init must preserve existing site configuration"; fi
cmp -s "$TEST_ROOT/config.before-reinit" "$TEST_ROOT/app-gateway/gateway.env" || fail_test "failed init changed configuration"

if gateway enable robin-test.internal-apps.aws.internal.bloomingcolor.com --yes >/dev/null 2>&1; then
  fail_test "test application requires --allow-test"
fi
if gateway enable unknown.internal-apps.aws.internal.bloomingcolor.com --yes >/dev/null 2>&1; then
  fail_test "unlisted hostname must be rejected"
fi
if gateway enable robin.internal-apps.aws.internal.bloomingcolor.com >/dev/null 2>&1; then
  fail_test "noninteractive enable requires --yes"
fi

gateway enable robin.internal-apps.aws.internal.bloomingcolor.com --yes
gateway enable robin-test.internal-apps.aws.internal.bloomingcolor.com --allow-test --yes
gateway enable ai-gateway.internal-apps.aws.internal.bloomingcolor.com --yes
gateway enable-gateway --yes
gateway set-port 8443 --yes
validation_output="$(gateway validate)" || fail_test "valid enabled config should validate"
grep -q 'PASS: gateway environment' <<< "$validation_output" || fail_test "valid enabled config should validate"

sed -i 's/^APP_GATEWAY_AUDIT_ENABLED=false$/APP_GATEWAY_AUDIT_ENABLED=true/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "audit requires non-root collector identity"; fi
sed -i 's/^APP_GATEWAY_AUDIT_UID=$/APP_GATEWAY_AUDIT_UID=1000/; s/^APP_GATEWAY_AUDIT_GID=$/APP_GATEWAY_AUDIT_GID=1000/' "$TEST_ROOT/app-gateway/gateway.env"
gateway validate >/dev/null || fail_test "audit-enabled configuration should validate"
audit_render="$(gateway render)"
grep -Fq 'gateway_audit start' <<< "$audit_render" || fail_test "audit route must record connection starts"
grep -Fq 'gateway_audit accepted' <<< "$audit_render" || fail_test "audit route must record accepted connections"
grep -Fq 'gateway_audit rejected' <<< "$audit_render" || fail_test "audit route must record rejected connections"
gateway set-port 8443 --yes >/dev/null
grep -Fxq 'APP_GATEWAY_AUDIT_ENABLED=true' "$TEST_ROOT/app-gateway/gateway.env" || fail_test "config updates must preserve audit settings"
sed -i 's/^APP_GATEWAY_AUDIT_ENABLED=true$/APP_GATEWAY_AUDIT_ENABLED=false/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway render | grep -q 'gateway_audit'; then fail_test "disabled audit must preserve the original route"; fi
if [[ "$(id -u)" != 0 && "$(id -g)" != 0 ]]; then
  cp "$TEST_ROOT/app-gateway/gateway.env" "$TEST_ROOT/config.before-audit"
  if gateway enable-audit --uid "$(id -u)" --gid "$(id -g)" >/dev/null 2>&1; then
    fail_test "audit configuration must require confirmation"
  fi
  cmp -s "$TEST_ROOT/config.before-audit" "$TEST_ROOT/app-gateway/gateway.env" || fail_test "unconfirmed audit changed configuration"
  if gateway enable-audit --uid 0 --gid "$(id -g)" --yes >/dev/null 2>&1; then
    fail_test "audit must reject root identity"
  fi
  mkdir -p "$TEST_ROOT/app-gateway/audit-private"
  chmod 755 "$TEST_ROOT/app-gateway/audit-private"
  if gateway enable-audit --uid "$(id -u)" --gid "$(id -g)" --yes >/dev/null 2>&1; then
    fail_test "audit must reject unsafe existing directories"
  fi
  cmp -s "$TEST_ROOT/config.before-audit" "$TEST_ROOT/app-gateway/gateway.env" || fail_test "unsafe audit directory changed configuration"
  rmdir "$TEST_ROOT/app-gateway/audit-private"
  gateway enable-audit --uid "$(id -u)" --gid "$(id -g)" --yes >/dev/null
  grep -Fxq 'APP_GATEWAY_AUDIT_ENABLED=true' "$TEST_ROOT/app-gateway/gateway.env" || fail_test "audit configuration not enabled"
  grep -Fxq "APP_GATEWAY_AUDIT_UID=$(id -u)" "$TEST_ROOT/app-gateway/gateway.env" || fail_test "audit UID not saved"
  grep -Fxq "APP_GATEWAY_AUDIT_GID=$(id -g)" "$TEST_ROOT/app-gateway/gateway.env" || fail_test "audit GID not saved"
  cp "$TEST_ROOT/config.before-audit" "$TEST_ROOT/app-gateway/gateway.env"
fi

jq -n '{
  admin:{disabled:true},
  apps:{layer4:{servers:{srv0:{listen:["tcp/127.0.0.1:8443"],routes:[{handle:[
    {handler:"gateway_audit",mode:"start"},
    {handler:"subroute",routes:[
      {match:[{tls:{sni:["allowed.test.invalid"]}}],handle:[
        {handler:"gateway_audit",mode:"accepted"},
        {handler:"proxy",upstreams:[{dial:["tcp/100.115.206.224:443"]}]}]},
      {handle:[{handler:"gateway_audit",mode:"rejected"},{handler:"close"}]}
    ]}
  ]}]}}}}
}' > "$TEST_ROOT/audit-adapted.json"
cat > "$TEST_ROOT/audit-validation.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1/scripts/app-gateway-ops.sh"
ADAPTED="$2"
CFG[APP_GATEWAY_AUDIT_ENABLED]=true
CFG[APP_GATEWAY_LISTEN_IP]=127.0.0.1
CFG[APP_GATEWAY_LISTEN_PORT]=8443
CFG[APP_GATEWAY_UPSTREAM_IP]=100.115.206.224
CFG[APP_GATEWAY_UPSTREAM_PORT]=443
CFG[APP_GATEWAY_ENABLED_HOSTNAMES]=allowed.test.invalid
image_exists() { :; }
fake_docker() {
  case "$*" in
    *list-modules*) printf '%s\n' layer4.handlers.proxy layer4.handlers.close layer4.handlers.gateway_audit layer4.matchers.tls tls.handshake_match.sni ;;
    *adapt*) cat "$ADAPTED" ;;
    *validate*) : ;;
    *) return 1 ;;
  esac
}
DOCKER_CMD=(fake_docker)
run_caddy_validation /dev/null
EOF
bash "$TEST_ROOT/audit-validation.sh" "$SOURCE_ROOT" "$TEST_ROOT/audit-adapted.json" >/dev/null \
  || fail_test "valid adapted audit route should pass structural validation"
jq '.apps.layer4.servers.srv0.routes[0].handle[1].routes[1].handle[1].handler="proxy"' \
  "$TEST_ROOT/audit-adapted.json" > "$TEST_ROOT/audit-tampered.json"
if bash "$TEST_ROOT/audit-validation.sh" "$SOURCE_ROOT" "$TEST_ROOT/audit-tampered.json" >/dev/null 2>&1; then
  fail_test "modified fallback route must fail audit validation"
fi
bash -c '
  source "$1/scripts/app-gateway-ops.sh"
  validate_config() {
    CFG[APP_GATEWAY_AUDIT_ENABLED]=false
    CFG[APP_GATEWAY_AUDIT_UID]=1000
    CFG[APP_GATEWAY_AUDIT_GID]=1000
  }
  prepare_docker() { :; }
  run_compose() { [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true && "$*" == "logs --tail 200 --follow audit-collector" ]]; }
  cmd_audit_logs --follow
' _ "$SOURCE_ROOT" || fail_test "audit-logs must target only the collector even after logging is disabled"

if ((EUID != 0)); then
  ufw_output="$(bash -c 'source "$1/scripts/app-gateway-ops.sh"; ufw_status' _ "$SOURCE_ROOT")" \
    || fail_test "preflight UFW status should use sudo askpass"
  grep -Fxq 'Status: active' <<< "$ufw_output" || fail_test "preflight should show the UFW status"
  grep -Fxq 'askpass ufw status verbose' "$MOCK_SUDO_LOG" \
    || fail_test "preflight must elevate only the read-only UFW status command"
  env -u SUDO_ASKPASS MOCK_SUDO_REQUIRE_TTY_HELPER=1 /usr/bin/timeout 10 script -qec \
    "bash -c 'source \"\$1/scripts/app-gateway-ops.sh\"; ufw_status' _ '$TEST_ROOT'" /dev/null \
    > "$TEST_ROOT/ufw-tty-output" 2>&1 || fail_test "terminal UFW check must use the tty askpass helper"
  grep -Fxq "helper $TEST_ROOT/scripts/gateway-tty-askpass.sh" "$MOCK_SUDO_LOG" \
    || fail_test "terminal UFW check must select the bundled helper"
  SUDO_ASKPASS=/custom/askpass bash -c 'source "$1/scripts/app-gateway-ops.sh"; ufw_status' _ "$SOURCE_ROOT" >/dev/null \
    || fail_test "configured askpass helper should be accepted"
  grep -Fxq 'helper /custom/askpass' "$MOCK_SUDO_LOG" \
    || fail_test "preflight must preserve a configured askpass helper"
  if MOCK_SUDO_DENIED=1 bash -c 'source "$1/scripts/app-gateway-ops.sh"; ufw_status' _ "$SOURCE_ROOT" \
    >"$TEST_ROOT/ufw-denied-output" 2>&1; then
    fail_test "denied UFW status authorization must not report success"
  fi
  grep -Fq 'sudo authorization denied' "$TEST_ROOT/ufw-denied-output" \
    || fail_test "UFW authorization errors must be visible"
  cat > "$TEST_ROOT/mock-preflight.sh" <<'EOF'
#!/usr/bin/env bash
source "$1/scripts/app-gateway-ops.sh"
validate_config() {
  CFG[APP_GATEWAY_LISTEN_IP]=10.130.10.101
  CFG[APP_GATEWAY_LISTEN_PORT]=443
}
try_prepare_docker() { return 1; }
gateway_port_available() { return 0; }
tcp_probe() { return 0; }
ip() {
  if [[ "$*" == "-o -4 addr show" ]]; then
    printf '2: lan0 inet 10.130.10.101/24\n'
  else
    printf '100.115.206.224 dev wt0\n'
  fi
}
systemctl() { printf 'active\n'; }
netbird() { return 0; }
cmd_preflight || :
EOF
  preflight_output="$(bash "$TEST_ROOT/mock-preflight.sh" "$SOURCE_ROOT")"
  grep -Fq 'INFO  Status: active' <<< "$preflight_output" \
    || fail_test "preflight should display elevated UFW status"
  ! grep -Fq 'UFW status could not be read' <<< "$preflight_output" \
    || fail_test "successful elevated UFW status must not warn"
  preflight_output="$(MOCK_SUDO_DENIED=1 bash "$TEST_ROOT/mock-preflight.sh" "$SOURCE_ROOT" 2>&1)"
  grep -Fq 'sudo authorization denied' <<< "$preflight_output" \
    || fail_test "preflight must display UFW authorization failures"
  grep -Fq 'WARN  UFW status could not be read' <<< "$preflight_output" \
    || fail_test "preflight must warn when UFW status cannot be read"
  [[ ! -e "$MOCK_UFW_RULES" ]] || fail_test "preflight must not change firewall rules"
fi

if gateway allow-ports >/dev/null 2>&1; then
  fail_test "noninteractive firewall changes must require --yes"
fi
gateway allow-ports --yes >/dev/null || fail_test "approved interface-scoped firewall rules should be added"
grep -Fxq 'ufw allow in on lan0 to 10.130.10.101 port 443 proto tcp' "$MOCK_UFW_RULES" \
  || fail_test "TCP/443 should be scoped to the listener IP and interface"
grep -Fxq 'ufw allow in on lan0 to 10.130.10.101 port 8443 proto tcp' "$MOCK_UFW_RULES" \
  || fail_test "TCP/8443 should be scoped to the listener IP and interface"
if ((EUID != 0)); then
  grep -Fxq 'authenticated' "$MOCK_SUDO_LOG" || fail_test "firewall action should authenticate through sudo"
fi
gateway allow-ports --yes >/dev/null || fail_test "existing interface-scoped firewall rules should be accepted"
[[ "$(grep -Fc 'ufw allow in on lan0 to 10.130.10.101 port 443 proto tcp' "$MOCK_UFW_RULES")" -eq 1 ]] \
  || fail_test "rechecking firewall rules should not duplicate TCP/443"
[[ "$(grep -Fc 'ufw allow in on lan0 to 10.130.10.101 port 8443 proto tcp' "$MOCK_UFW_RULES")" -eq 1 ]] \
  || fail_test "rechecking firewall rules should not duplicate TCP/8443"
if MOCK_UFW_INACTIVE=1 gateway allow-ports --yes >/dev/null 2>&1; then
  fail_test "inactive UFW must not be modified"
fi
[[ "$(wc -l < "$MOCK_UFW_RULES")" -eq 2 ]] || fail_test "inactive UFW must leave configured rules unchanged"

cat > "$TEST_ROOT/mock-deploy.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1/scripts/app-gateway-ops.sh"
TEST_DATA="$2"
TEST_OUTCOME="$3"
GENERATED_DIR="$TEST_DATA/generated"
GENERATED_CADDYFILE="$GENERATED_DIR/Caddyfile"
validate_config() {
  CFG[APP_GATEWAY_SITE_CODE]=LOU
  CFG[APP_GATEWAY_ENABLED]=true
  CFG[APP_GATEWAY_AUDIT_ENABLED]=false
  CFG[APP_GATEWAY_ENABLED_HOSTNAMES]=robin.internal-apps.aws.internal.bloomingcolor.com
  CFG[APP_GATEWAY_LISTEN_IP]=127.0.0.1
  CFG[APP_GATEWAY_LISTEN_PORT]=443
}
confirm_action() { :; }
prepare_docker() { :; }
image_exists() { :; }
preflight() { :; }
new_candidate() {
  local candidate
  candidate="$(mktemp "$TEST_DATA/candidate.XXXXXX")"
  printf 'candidate configuration\n' > "$candidate"
  printf '%s' "$candidate"
}
run_caddy_validation() { :; }
check_local_listener_address() { :; }
gateway_port_available() { :; }
gateway_snapshot() { SNAPSHOT_DIR="$TEST_DATA/snapshot"; }
wait_gateway_ready() { [[ "$TEST_OUTCOME" == success ]]; }
run_compose() { printf '%s\n' "$*" >> "$TEST_DATA/compose.log"; }
cmd_deploy --yes
EOF
mkdir -p "$TEST_ROOT/deploy-failure/generated" "$TEST_ROOT/deploy-success"
printf 'old hash\n' > "$TEST_ROOT/deploy-failure/generated/active.sha256"
if bash "$TEST_ROOT/mock-deploy.sh" "$SOURCE_ROOT" "$TEST_ROOT/deploy-failure" failure \
  >"$TEST_ROOT/deploy-failure/output" 2>&1; then
  fail_test "deployment must fail when the listener never becomes ready"
fi
grep -Fxq 'stop app-gateway' "$TEST_ROOT/deploy-failure/compose.log" \
  || fail_test "failed deployment must stop the gateway restart loop"
grep -q 'Gateway deployment failed' "$TEST_ROOT/deploy-failure/output" \
  || fail_test "failed deployment must report its failure"
! grep -q 'Gateway is ready' "$TEST_ROOT/deploy-failure/output" \
  || fail_test "failed deployment must not report readiness"
[[ ! -e "$TEST_ROOT/deploy-failure/generated/active.sha256" ]] \
  || fail_test "failed deployment must not retain an old active hash"
bash "$TEST_ROOT/mock-deploy.sh" "$SOURCE_ROOT" "$TEST_ROOT/deploy-success" success \
  >"$TEST_ROOT/deploy-success/output" 2>&1 || fail_test "ready deployment should succeed"
grep -q 'Gateway is ready' "$TEST_ROOT/deploy-success/output" || fail_test "ready deployment should report readiness"
[[ -s "$TEST_ROOT/deploy-success/generated/active.sha256" ]] || fail_test "ready deployment should save its active hash"

bash -c '
  source "$1/scripts/app-gateway-ops.sh"
  CFG[APP_GATEWAY_LISTEN_IP]=127.0.0.1
  CFG[APP_GATEWAY_LISTEN_PORT]=443
  DOCKER_CMD=(mock_docker)
  mock_docker() { printf "1\n"; }
  if wait_gateway_ready 127.0.0.1 443; then exit 1; fi
  ss() { printf "LISTEN 0 128 127.0.0.1:443 0.0.0.0:*\n"; }
  container_running() { return 0; }
  gateway_owns_listener() { return 1; }
  if gateway_port_available; then exit 1; fi
' _ "$SOURCE_ROOT" || fail_test "restart loops and listeners owned by other processes must be rejected"

cat > "$TEST_ROOT/mock-rollback.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1/scripts/app-gateway-ops.sh"
TEST_DATA="$2"
TEST_OUTCOME="$3"
CONFIG_FILE="$TEST_DATA/gateway.env"
GENERATED_DIR="$TEST_DATA/generated"
GENERATED_CADDYFILE="$GENERATED_DIR/Caddyfile"
validate_config() { CFG[APP_GATEWAY_AUDIT_ENABLED]=false; }
run_compose() { printf '%s\n' "$*" >> "$TEST_DATA/compose.log"; }
wait_gateway_ready() { [[ "$1:$2" == "127.0.0.1:8443" && "$TEST_OUTCOME" == success ]]; }
restore_snapshot "$TEST_DATA/snapshot"
EOF
for outcome in success failure; do
  mkdir -p "$TEST_ROOT/rollback-$outcome/snapshot"
  printf 'true\n' > "$TEST_ROOT/rollback-$outcome/snapshot/was-running"
  printf 'APP_GATEWAY_LISTEN_PORT=443\n' > "$TEST_ROOT/rollback-$outcome/snapshot/gateway.env"
  printf 'tcp/127.0.0.1:8443 {\n}\n' > "$TEST_ROOT/rollback-$outcome/snapshot/Caddyfile"
done
bash "$TEST_ROOT/mock-rollback.sh" "$SOURCE_ROOT" "$TEST_ROOT/rollback-success" success \
  >/dev/null 2>&1 || fail_test "rollback should verify the saved active listener, not the desired port"
if bash "$TEST_ROOT/mock-rollback.sh" "$SOURCE_ROOT" "$TEST_ROOT/rollback-failure" failure \
  >/dev/null 2>&1; then
  fail_test "rollback must fail when the restored listener is not ready"
fi
grep -Fxq 'stop app-gateway' "$TEST_ROOT/rollback-failure/compose.log" \
  || fail_test "failed rollback must stop the gateway restart loop"

DOCKER_HOST= DOCKER_CONTEXT= MOCK_DOCKER_MODE=gateway-test gateway test >/dev/null \
  || fail_test "gateway TLS probes should succeed with mocked services"
grep -Fxq 'https://robin.internal-apps.aws.internal.bloomingcolor.com/ask' "$MOCK_CURL_LOG" \
  || fail_test "Robin production probe should use /ask"
grep -Fxq 'https://robin-test.internal-apps.aws.internal.bloomingcolor.com/ask' "$MOCK_CURL_LOG" \
  || fail_test "Robin test probe should use /ask"
grep -Fxq 'https://ai-gateway.internal-apps.aws.internal.bloomingcolor.com/' "$MOCK_CURL_LOG" \
  || fail_test "non-Robin app probes should keep the root path"

rendered="$(gateway render)"
grep -Fq 'tcp/10.130.10.101:8443' <<< "$rendered" || fail_test "listener binding should be site-specific"
grep -Fq 'robin.internal-apps.aws.internal.bloomingcolor.com' <<< "$rendered" || fail_test "production SNI should be rendered"
grep -Fq 'robin-test.internal-apps.aws.internal.bloomingcolor.com' <<< "$rendered" || fail_test "explicit test SNI should be rendered"
grep -Fq 'proxy tcp/100.115.206.224:443' <<< "$rendered" || fail_test "upstream should be fixed"
grep -Fq '        close' <<< "$rendered" || fail_test "unmatched connections should be closed"
! grep -Eq '(^|[[:space:]])(http|tls)[[:space:]]*\{' <<< "$rendered" || fail_test "Caddyfile must not configure HTTP or TLS termination"

cp "$TEST_ROOT/app-gateway/gateway.env" "$TEST_ROOT/config.valid"
sed -i 's/^APP_GATEWAY_LISTEN_PORT=.*/APP_GATEWAY_LISTEN_PORT=65536/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "out-of-range port must fail validation"; fi
cp "$TEST_ROOT/config.valid" "$TEST_ROOT/app-gateway/gateway.env"
sed -i 's/^APP_GATEWAY_ENABLED_HOSTNAMES=.*/APP_GATEWAY_ENABLED_HOSTNAMES=robin.internal-apps.aws.internal.bloomingcolor.com,robin.internal-apps.aws.internal.bloomingcolor.com/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "duplicate enabled hostnames must fail validation"; fi
cp "$TEST_ROOT/config.valid" "$TEST_ROOT/app-gateway/gateway.env"
sed -i 's/^APP_GATEWAY_LISTEN_PORT=.*/APP_GATEWAY_LISTEN_PORT=443;touch/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "configuration directive injection must fail validation"; fi
cp "$TEST_ROOT/config.valid" "$TEST_ROOT/app-gateway/gateway.env"
sed -i 's/^APP_GATEWAY_CPU_LIMIT=.*/APP_GATEWAY_CPU_LIMIT=0.0/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "zero CPU limit must fail validation"; fi
cp "$TEST_ROOT/config.valid" "$TEST_ROOT/app-gateway/gateway.env"
sed -i 's/^APP_GATEWAY_MEMORY_LIMIT=.*/APP_GATEWAY_MEMORY_LIMIT=0M/' "$TEST_ROOT/app-gateway/gateway.env"
if gateway validate >/dev/null 2>&1; then fail_test "zero memory limit must fail validation"; fi
cp "$TEST_ROOT/config.valid" "$TEST_ROOT/app-gateway/gateway.env"

mkdir -p "$TEST_ROOT/lom/scripts" "$TEST_ROOT/lom/app-gateway"
cp "$SOURCE_ROOT/scripts/app-gateway-ops.sh" "$TEST_ROOT/lom/scripts/"
cp "$SOURCE_ROOT/scripts/edge-node-ui.sh" "$TEST_ROOT/lom/scripts/"
cp "$SOURCE_ROOT/app-gateway/applications.conf" "$TEST_ROOT/lom/app-gateway/"
bash "$TEST_ROOT/lom/scripts/app-gateway-ops.sh" init --site LOM >/dev/null
grep -Fxq 'APP_GATEWAY_LISTEN_IP=192.9.200.249' "$TEST_ROOT/lom/app-gateway/gateway.env" \
  || fail_test "Lombard initialization should use its site listener"
bash "$TEST_ROOT/lom/scripts/app-gateway-ops.sh" validate >/dev/null \
  || fail_test "Lombard default config should validate"

before_env="$(sha256sum "$TEST_ROOT/.env" | cut -d ' ' -f 1)"
bash "$TEST_ROOT/scripts/edge-node-ops.sh" app-gateway catalog >/dev/null
after_env="$(sha256sum "$TEST_ROOT/.env" | cut -d ' ' -f 1)"
[[ "$before_env" == "$after_env" ]] || fail_test "gateway command dispatch must not rewrite the main .env"

if command -v script >/dev/null 2>&1; then
  menu_output="$(printf 'b\n' | TERM=dumb NO_COLOR=1 script -qec \
    "bash \"$TEST_ROOT/scripts/app-gateway-ops.sh\" menu" /dev/null)"
  grep -q 'BloomingEdge Node Operations' <<< "$menu_output" || fail_test "gateway menu should use the shared panel header"
  grep -q 'Gateway Actions' <<< "$menu_output" || fail_test "gateway menu should show an actions panel"
  grep -q '  1) Status' <<< "$menu_output" || fail_test "single-digit gateway choices should have a leading space"
  grep -q '  9) Capture' <<< "$menu_output" || fail_test "single-digit gateway choices should remain aligned"
  grep -q 'Navigation' <<< "$menu_output" || fail_test "gateway menu should show a navigation panel"
  row_one="$(grep -F '1) Status' <<< "$menu_output")"
  row_ten="$(grep -F '10) Build pinned image' <<< "$menu_output")"
  prefix_one="${row_one%%Status*}"
  prefix_ten="${row_ten%%Build pinned image*}"
  [[ "${#prefix_one}" -eq "${#prefix_ten}" ]] \
    || fail_test "single- and double-digit gateway labels should align in one column"
  row_twenty_line="$(grep -nF '20) Gateway monitoring dashboard' <<< "$menu_output" | cut -d: -f 1)"
  row_enable_line="$(grep -nF 'e) Enable gateway in configuration' <<< "$menu_output" | cut -d: -f 1)"
  ((row_enable_line == row_twenty_line + 2)) \
    || fail_test "gateway controls should be separated from numbered actions by a blank row"
  cp "$TEST_ROOT/lom/app-gateway/gateway.env" "$TEST_ROOT/lom-before-menu"
  printf '5\n99\n1\nn\n\nb\n' | TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-cancel" 2>&1 \
    || fail_test "gateway selection cancellation"
  grep -Fq 'Enter a listed number or 0 to cancel' "$TEST_ROOT/gateway-select-cancel" || fail_test "invalid selection should be rejected"
  grep -Fq 'This is a TEST application' "$TEST_ROOT/gateway-select-cancel" || fail_test "test app should be clearly identified"
  cmp -s "$TEST_ROOT/lom-before-menu" "$TEST_ROOT/lom/app-gateway/gateway.env" || fail_test "declined selection changed config"
  printf '5\n1\ny\n\nb\n' | TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-enable" 2>&1 \
    || fail_test "gateway test app selection"
  grep -Fxq 'APP_GATEWAY_ENABLED_HOSTNAMES=ai-gateway-test.internal-apps.aws.internal.bloomingcolor.com' \
    "$TEST_ROOT/lom/app-gateway/gateway.env" || fail_test "selected test app not enabled"
  bash "$TEST_ROOT/lom/scripts/app-gateway-ops.sh" enable-gateway --yes >/dev/null
  printf '6\n1\n\nb\n' | TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-last" 2>&1 \
    || fail_test "last app protection"
  grep -Fq 'must retain at least one application' "$TEST_ROOT/gateway-select-last" || fail_test "last app must remain enabled"
  printf '5\n1\ny\nn\n\nb\n' | TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-pending" 2>&1 \
    || fail_test "gateway production app selection"
  grep -Fq 'Gateway not deployed' "$TEST_ROOT/gateway-select-pending" || fail_test "declined deployment not reported"
  grep -Fq 'ai-gateway.internal-apps.aws.internal.bloomingcolor.com' "$TEST_ROOT/lom/app-gateway/gateway.env" \
    || fail_test "selected production app not enabled"
  printf '6\n1\ny\nn\n\nb\n' | TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-disable" 2>&1 \
    || fail_test "gateway app disable selection"
  grep -Fxq 'APP_GATEWAY_ENABLED_HOSTNAMES=ai-gateway.internal-apps.aws.internal.bloomingcolor.com' \
    "$TEST_ROOT/lom/app-gateway/gateway.env" || fail_test "selected app not disabled"
  if printf '5\n1\ny\ny\n' | MOCK_DOCKER_MODE=gateway-test TERM=dumb NO_COLOR=1 timeout 30 script -qec \
    "bash \"$TEST_ROOT/lom/scripts/app-gateway-ops.sh\" menu" /dev/null > "$TEST_ROOT/gateway-select-deploy-fail" 2>&1; then
    fail_test "gateway deployment without an image must fail"
  fi
  grep -Fq 'Gateway image is not built' "$TEST_ROOT/gateway-select-deploy-fail" || fail_test "confirmed deployment must run existing checks"
  grep -Fq 'ai-gateway-test.internal-apps.aws.internal.bloomingcolor.com' "$TEST_ROOT/lom/app-gateway/gateway.env" \
    || fail_test "deployment failure must retain the saved selection"
fi

printf 'PASS: app-gateway unit and CLI regression tests\n'
