#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/edge-node-ui.sh"
CONFIG_FILE="$REPO_ROOT/app-gateway/dashboard.env"
PRIVATE_DIR="$REPO_ROOT/app-gateway/dashboard-private"
COMPOSE_FILE="$REPO_ROOT/docker-compose.gateway-dashboard.yml"
PROJECT_NAME="edge-app-gateway-dashboard"
CADDY_IMAGE="caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
WIZARD_STAGE=""
WIZARD_BACKUP=""
WIZARD_ENABLE_AUDIT=false
AUDIT_GATEWAY_DEPLOYED=false
SITE_ENV_FILE=""
declare -a DOCKER_CMD=()

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup_wizard() {
  if [[ -n "$SITE_ENV_FILE" ]]; then
    rm -f -- "$SITE_ENV_FILE"
  fi
  if [[ -n "$WIZARD_STAGE" && -d "$WIZARD_STAGE" ]]; then
    rm -rf -- "$WIZARD_STAGE"
  fi
}
trap cleanup_wizard EXIT

usage() {
  cat <<'EOF'
Usage: bash scripts/edge-node-ops.sh app-gateway-dashboard COMMAND [OPTIONS]

  status                 Show dashboard container state
  validate               Check dashboard files and Compose configuration
  deploy | redeploy      Build and recreate the dashboard containers
  enable-health-checks   Enable verified-TLS per-app checks and redeploy dashboard
  configure-health-checks  Select apps and edit health-check paths/statuses
  start                  Start existing dashboard containers (no build or recreation)
  stop                   Stop dashboard containers, preserving configuration
  restart                Restart existing dashboard containers
  logs [--follow]        View dashboard logs
  remove                 Remove dashboard containers, preserving files and images
  enable-logging         Update gateway, collector, and dashboard with logging
  enable-local-ca        Switch an existing dashboard to a persistent local CA
  show-local-ca          Show the public CA certificate and fingerprint
  trust-local-ca [FILE]   Trust a dashboard CA on this Ubuntu workstation
  menu                   Interactive dashboard menu

Interactive deployment offers a configuration wizard. --yes skips the wizard
and requires existing configuration; all mutations require confirmation.
EOF
}

confirm_action() {
  local prompt="$1"
  shift
  local option accepted=false answer
  for option in "$@"; do
    [[ "$option" == "--yes" ]] || die "Unknown option: $option"
    accepted=true
  done
  [[ "$accepted" == true ]] && return 0
  [[ -t 0 ]] || die "Noninteractive use requires --yes: $prompt"
  read -r -p "$prompt [y/N] " answer
  [[ "$answer" == y || "$answer" == Y ]] || die "Cancelled"
}

prepare_docker() {
  local context endpoint
  command -v docker >/dev/null 2>&1 || die "Docker CLI is not installed"
  if docker info >/dev/null 2>&1; then
    DOCKER_CMD=(docker)
  elif command -v sudo >/dev/null 2>&1; then
    DOCKER_CMD=(sudo -A docker)
    "${DOCKER_CMD[@]}" info >/dev/null 2>&1 || die "Docker daemon unavailable or sudo authorization denied"
  else
    die "Docker daemon is unavailable"
  fi
  context="$("${DOCKER_CMD[@]}" context show)" || die "Cannot determine Docker context"
  endpoint="$("${DOCKER_CMD[@]}" context inspect "$context" --format '{{.Endpoints.docker.Host}}')" \
    || die "Cannot determine Docker endpoint"
  [[ -z "${DOCKER_HOST:-}" || "$DOCKER_HOST" == unix://* ]] || die "Dashboard requires a local Docker endpoint"
  [[ -z "${DOCKER_CONTEXT:-}" || "$context" == "$DOCKER_CONTEXT" ]] || die "Docker context mismatch"
  [[ -z "${DOCKER_HOST:-}" ]] || endpoint="$DOCKER_HOST"
  [[ "$endpoint" == unix://* ]] || die "Dashboard requires a local Docker endpoint"
  "${DOCKER_CMD[@]}" compose version >/dev/null 2>&1 || die "Docker Compose plugin is required"
}

run_compose() {
  local -a audit_file=() ca_file=() site_file=() health_ca_file=()
  local site_code="" result=0
  case "${1:-}" in
    up|config)
      if local_ca_enabled; then
        ca_file=(--file "$REPO_ROOT/docker-compose.gateway-dashboard-ca.yml")
      fi
      if gateway_audit_enabled; then
        audit_file=(--file "$REPO_ROOT/docker-compose.gateway-dashboard-audit.yml")
      fi
      local health_ca
      health_ca="$(config_value "$CONFIG_FILE" DASHBOARD_HEALTH_CA_BUNDLE)"
      if [[ -n "$health_ca" ]]; then
        [[ "$health_ca" == /* && -f "$health_ca" && -r "$health_ca" && ! -L "$health_ca" ]] \
          || die "Application CA bundle must be an absolute, readable regular file, not a symlink"
        health_ca_file=(--file "$REPO_ROOT/docker-compose.gateway-dashboard-health-ca.yml")
      fi
      site_code="$(config_value "$REPO_ROOT/app-gateway/gateway.env" APP_GATEWAY_SITE_CODE)"
      if [[ ! "$site_code" =~ ^[A-Z][A-Z0-9_-]{1,15}$ ]]; then
        printf '%s\n' "WARNING: Gateway site code is missing, invalid, or duplicated; the dashboard will show Site unavailable." >&2
        site_code=""
      fi
      SITE_ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/gateway-dashboard-site.XXXXXXXX")" || die "Could not create temporary site configuration"
      printf 'DASHBOARD_SITE_CODE=%s\n' "$site_code" > "$SITE_ENV_FILE" || die "Could not write temporary site configuration"
      local gateway_env="$REPO_ROOT/app-gateway/gateway.env" field value
      for field in HOSTNAMES UPSTREAM CPU_LIMIT MEMORY_LIMIT PIDS_LIMIT; do
        case "$field" in
          HOSTNAMES) value="$(config_value "$gateway_env" APP_GATEWAY_ENABLED_HOSTNAMES)" ;;
          UPSTREAM)
            value="$(config_value "$gateway_env" APP_GATEWAY_UPSTREAM_IP)"
            [[ -z "$value" ]] || value+=":$(config_value "$gateway_env" APP_GATEWAY_UPSTREAM_PORT)"
            ;;
          *) value="$(config_value "$gateway_env" "APP_GATEWAY_$field")" ;;
        esac
        [[ "$value" =~ ^[A-Za-z0-9.,:_-]*$ ]] || die "Invalid gateway deployment field: $field"
        printf 'DASHBOARD_GATEWAY_%s=%s\n' "$field" "$value" >> "$SITE_ENV_FILE" || die "Could not write gateway deployment information"
      done
      site_file=(--env-file "$SITE_ENV_FILE")
      ;;
  esac
  env -u DASHBOARD_UID -u DASHBOARD_GID -u DASHBOARD_TLS_MODE -u GATEWAY_LISTEN_IP -u GATEWAY_LISTEN_PORT -u DASHBOARD_SITE_CODE \
    -u DASHBOARD_GATEWAY_HOSTNAMES -u DASHBOARD_GATEWAY_UPSTREAM -u DASHBOARD_GATEWAY_CPU_LIMIT \
    -u DASHBOARD_GATEWAY_MEMORY_LIMIT -u DASHBOARD_GATEWAY_PIDS_LIMIT -u DASHBOARD_HEALTH_CHECKS_ENABLED \
    -u DASHBOARD_HEALTH_CHECKS_JSON -u DASHBOARD_HEALTH_CA_BUNDLE \
    -u GATEWAY_INTERFACE -u NETBIRD_INTERFACE -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_PROFILES \
    -u COMPOSE_ENV_FILES -u COMPOSE_PROJECT_DIRECTORY -u COMPOSE_REMOVE_ORPHANS \
    "${DOCKER_CMD[@]}" compose --project-name "$PROJECT_NAME" --project-directory "$REPO_ROOT" \
    --env-file "$CONFIG_FILE" "${site_file[@]}" --file "$COMPOSE_FILE" "${audit_file[@]}" "${ca_file[@]}" "${health_ca_file[@]}" "$@" || result=$?
  if [[ -n "$SITE_ENV_FILE" ]]; then
    rm -f -- "$SITE_ENV_FILE" || die "Could not remove temporary site configuration"
    SITE_ENV_FILE=""
  fi
  return "$result"
}

require_config() {
  [[ -f "$CONFIG_FILE" ]] || die "Dashboard is not configured; follow RUNBOOKS.md: Optional gateway monitoring dashboard"
  [[ -f "$COMPOSE_FILE" ]] || die "Missing dashboard Compose file: $COMPOSE_FILE"
}

check_files() {
  local file
  require_config
  for file in "$PRIVATE_DIR/Caddyfile"; do
    [[ -f "$file" && -r "$file" ]] || die "Dashboard file missing or unreadable: $file"
  done
  if local_ca_enabled; then
    check_local_ca
  else
    for file in "$PRIVATE_DIR/tls/cert.pem" "$PRIVATE_DIR/tls/key.pem"; do
      [[ -f "$file" && -r "$file" ]] || die "Dashboard file missing or unreadable: $file"
    done
  fi
  [[ -d "$PRIVATE_DIR/socket" ]] || die "Dashboard socket directory is missing: $PRIVATE_DIR/socket"
  local gateway_env="$REPO_ROOT/app-gateway/gateway.env" audit_data="$REPO_ROOT/app-gateway/audit-private/data"
  local uid gid
  if [[ "${1:-}" != skip-audit ]] && gateway_audit_enabled; then
    uid="$(config_value "$CONFIG_FILE" DASHBOARD_UID)"; gid="$(config_value "$CONFIG_FILE" DASHBOARD_GID)"
    [[ "$uid" =~ ^[1-9][0-9]{0,8}$ && "$gid" =~ ^[1-9][0-9]{0,8}$ ]] \
      || die "Dashboard UID and GID must be non-root numeric IDs"
    [[ "$uid" == "$(config_value "$gateway_env" APP_GATEWAY_AUDIT_UID)" && \
       "$gid" == "$(config_value "$gateway_env" APP_GATEWAY_AUDIT_GID)" ]] \
      || die "Dashboard and audit collector must use the same non-root UID and GID"
    [[ -d "$audit_data" && ! -L "$audit_data" && "$(stat -c '%u:%g:%a' "$audit_data")" == "$uid:$gid:700" ]] \
      || die "Audit data directory is missing or unsafe; deploy the audit-enabled gateway first"
  fi
  if grep -Eq 'REPLACE_WITH_CADDY_BCRYPT_HASH|gateway-monitor\.example\.internal|192\.0\.2\.10|100\.64\.0\.10' "$PRIVATE_DIR/Caddyfile"; then
    die "Dashboard Caddyfile still contains example placeholders"
  fi
}

config_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v key="$key" '
    /^[[:space:]]*#/ { next }
    NF >= 2 {
      name=$1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      if (name == key) {
        value=substr($0, index($0, "=")+1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        count++
      }
    }
    END { if (count == 1) print value }' "$file"
}

local_ca_enabled() {
  local mode
  mode="$(config_value "$CONFIG_FILE" DASHBOARD_TLS_MODE)"
  case "$mode" in
    internal) return 0 ;;
    "")
      if [[ -f "$CONFIG_FILE" ]] && [[ "$(grep -Ec '^[[:space:]]*DASHBOARD_TLS_MODE[[:space:]]*=' "$CONFIG_FILE" || true)" != 0 ]]; then
        die "Empty or duplicate DASHBOARD_TLS_MODE in dashboard configuration"
      fi
      return 1 ;;
    *) die "Invalid DASHBOARD_TLS_MODE in dashboard configuration" ;;
  esac
}

check_local_ca() {
  local root="$PRIVATE_DIR/caddy-data/caddy/pki/authorities/local"
  local fingerprint uid
  command -v openssl >/dev/null 2>&1 || die "OpenSSL is required to verify the dashboard CA"
  uid="$(config_value "$CONFIG_FILE" DASHBOARD_UID)"
  [[ -d "$PRIVATE_DIR/caddy-data" && ! -L "$PRIVATE_DIR/caddy-data" \
     && "$(stat -c '%u:%a' "$PRIVATE_DIR/caddy-data")" == "$uid:700" ]] \
    || die "Dashboard CA storage must be owned by the dashboard owner and mode 700"
  [[ -f "$root/root.crt" && -r "$root/root.crt" && -f "$root/root.key" && -r "$root/root.key" \
     && -f "$PRIVATE_DIR/ca-fingerprint" ]] || die "Dashboard CA state is missing; restore its protected backup before starting"
  [[ ! -L "$root/root.key" && "$(stat -c '%u:%a' "$root/root.key")" == "$uid:600" ]] \
    || die "Dashboard CA private key must be owned by the dashboard owner and mode 600"
  fingerprint="$(openssl x509 -in "$root/root.crt" -noout -fingerprint -sha256)" \
    || die "Cannot read dashboard CA certificate"
  [[ "$fingerprint" == "$(cat "$PRIVATE_DIR/ca-fingerprint")" ]] \
    || die "Dashboard CA fingerprint changed; restore its protected backup before starting"
  cmp -s <(openssl x509 -in "$root/root.crt" -pubkey -noout) \
    <(openssl pkey -in "$root/root.key" -pubout) \
    || die "Dashboard CA certificate and private key do not match"
}

gateway_audit_enabled() {
  local file="$REPO_ROOT/app-gateway/gateway.env" value
  [[ -f "$file" ]] || return 1
  value="$(awk -F= '
    /^[[:space:]]*#/ { next }
    NF >= 2 {
      name=$1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      if (name == "APP_GATEWAY_AUDIT_ENABLED") {
        value=substr($0, index($0, "=")+1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        count++
      }
    }
    END { if (count > 1) print "duplicate"; else if (count == 1) print "1:" value; else print "0" }' "$file")"
  case "$value" in
    1:true) return 0 ;;
    1:false|0) return 1 ;;
    *) die "Invalid or duplicate APP_GATEWAY_AUDIT_ENABLED in gateway configuration" ;;
  esac
}

prompt_value() {
  local label="$1" default="$2"
  if [[ -n "$default" ]]; then
    read -r -p "$label [$default]: " REPLY
    REPLY="${REPLY:-$default}"
  else
    read -r -p "$label: " REPLY
  fi
}

prompt_yes() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y ]]
}

valid_ipv4() {
  local address="$1" part
  local -a parts=()
  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a parts <<< "$address"
  for part in "${parts[@]}"; do
    [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] && ((10#$part <= 255)) || return 1
  done
  [[ "$address" != 0.0.0.0 && "$address" != 255.255.255.255 ]]
}

valid_hostname() {
  local hostname="$1" label
  local -a labels=()
  [[ ${#hostname} -le 253 && "$hostname" =~ ^[a-zA-Z0-9.-]+$ && "$hostname" == *.* ]] || return 1
  IFS=. read -r -a labels <<< "$hostname"
  [[ "$hostname" != .* && "$hostname" != *. && "$hostname" != *..* ]] || return 1
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
  done
}

valid_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 >= "$2" && 10#$1 <= 65535))
}

assigned_address() {
  ip -o -4 addr show | awk -v address="$1" '{split($4, a, "/"); if (a[1] == address) found=1} END {exit !found}'
}

prepare_audit_request() {
  local uid="$1" gid="$2" gateway_env="$REPO_ROOT/app-gateway/gateway.env"
  [[ "$uid" =~ ^[1-9][0-9]{0,8}$ && "$gid" =~ ^[1-9][0-9]{0,8}$ ]] \
    || die "Dashboard UID and GID must be non-root numeric IDs"
  [[ "$(id -u)" == "$uid" && "$(id -g)" == "$gid" ]] \
    || die "Run as the configured dashboard owner with the matching primary group"
  [[ -f "$gateway_env" ]] || die "Configure the application gateway before enabling connection logging"
  [[ "$(config_value "$gateway_env" APP_GATEWAY_ENABLED)" == true ]] \
    || die "Enable and configure the application gateway before enabling connection logging"
}

offer_audit() {
  local uid="$1" gid="$2" gateway_env="$REPO_ROOT/app-gateway/gateway.env"
  if gateway_audit_enabled; then
    [[ "$uid" == "$(config_value "$gateway_env" APP_GATEWAY_AUDIT_UID)" && \
       "$gid" == "$(config_value "$gateway_env" APP_GATEWAY_AUDIT_GID)" ]] \
      || die "Dashboard and audit collector must use the same non-root UID and GID"
    printf '%s\n' "Connection logging is already enabled in gateway configuration; it will remain enabled."
  elif prompt_yes "Enable gateway connection logging as part of this deployment?"; then
    prepare_audit_request "$uid" "$gid"
    WIZARD_ENABLE_AUDIT=true
    printf '%s\n' "Logging records client addresses, SNI hostnames, and route decisions; events are best effort."
    printf '%s\n' "Building the gateway and collector can consume significant CPU, memory, bandwidth, and disk."
    printf '%s\n' "Gateway deployment will interrupt active connections."
  fi
}

run_audit_gateway_step() {
  if ! bash "$SCRIPT_DIR/app-gateway-ops.sh" "$@"; then
    [[ -z "$WIZARD_BACKUP" ]] || printf 'ERROR: Dashboard settings were saved; previous files are in %s\n' "$WIZARD_BACKUP" >&2
    die "Connection logging setup stopped at '$*'. Gateway configuration or images may have changed; review the printed backup and gateway status before retrying. The dashboard was not redeployed."
  fi
}

deploy_audit_gateway() {
  local uid="$1" gid="$2"
  run_audit_gateway_step preflight
  run_audit_gateway_step enable-audit --uid "$uid" --gid "$gid" --yes
  run_audit_gateway_step build --yes
  run_audit_gateway_step validate
  run_audit_gateway_step preflight
  run_audit_gateway_step deploy --yes
  AUDIT_GATEWAY_DEPLOYED=true
  printf '%s\n' "Gateway deployment completed; the dashboard must now be redeployed to display events."
}

wizard() {
  local old_site="" old_host="" old_port="" old_bind="" old_lan="" old_netbird=""
  local old_user="" old_hash="" gateway_ip gateway_port interface hostname port lan netbird username
  local password="" password_confirm="" password_hash="" rotate_password=true rotate_cert=true answer
  local gateway_env="$REPO_ROOT/app-gateway/gateway.env" caddyfile="$PRIVATE_DIR/Caddyfile" backup=""
  local uid gid local_ca=false tunnel_interface=wt0
  if local_ca_enabled; then
    check_local_ca
    local_ca=true
  fi

  printf '%s\n' "Dashboard deployment wizard: configuration and credentials stay local."
  printf '%s\n' "The dashboard is separate from the gateway; firewall, DNS, NetBird, and client trust are not changed."
  if [[ -f "$CONFIG_FILE" && -f "$caddyfile" ]]; then
    printf 'Existing metrics configuration:\n'
    for answer in GATEWAY_LISTEN_IP GATEWAY_LISTEN_PORT GATEWAY_INTERFACE DASHBOARD_UID DASHBOARD_GID; do
      printf '  %s=%s\n' "$answer" "$(config_value "$CONFIG_FILE" "$answer")"
    done
    printf 'Existing dashboard site/bind directives:\n'
    awk '/^[[:space:]]*https:\/\// || /^[[:space:]]*bind[[:space:]]/ {print "  " $0}' "$caddyfile"
    if ! prompt_yes "Change dashboard settings or credentials?"; then
      printf '%s\n' "Keeping all existing configuration and credentials."
      uid="$(config_value "$CONFIG_FILE" DASHBOARD_UID)"; gid="$(config_value "$CONFIG_FILE" DASHBOARD_GID)"
      offer_audit "$uid" "$gid"
      if [[ "$WIZARD_ENABLE_AUDIT" == true ]]; then
        confirm_action "Build and deploy the gateway, collector, and dashboard? This interrupts gateway connections and resets dashboard history."
      else
        confirm_action "Build and recreate only the dashboard containers? This resets dashboard history."
      fi
      return 0
    fi
    printf '%s\n' "Changing settings replaces the Caddyfile; custom directives will not be preserved."
    prompt_yes "Continue with replacement configuration?" || die "Cancelled"
  elif [[ -e "$CONFIG_FILE" || -e "$caddyfile" || -e "$PRIVATE_DIR/tls/cert.pem" || -e "$PRIVATE_DIR/tls/key.pem" ]]; then
    printf '%s\n' "Partial dashboard configuration exists; the wizard may replace existing files."
    prompt_yes "Continue with replacement configuration?" || die "Cancelled"
  fi

  (( EUID != 0 )) || die "Run the configuration wizard as the dedicated non-root dashboard owner"
  command -v ip >/dev/null 2>&1 || die "ip is required to verify assigned addresses"
  command -v openssl >/dev/null 2>&1 || die "OpenSSL is required for certificate checks and generation"
  uid="$(id -u)"; gid="$(id -g)"
  [[ "$gid" != 0 ]] || die "Run the wizard with a non-root primary group"
  printf 'Dashboard containers will run as the current account: UID %s, GID %s.\n' "$uid" "$gid"
  gateway_ip="$(config_value "$CONFIG_FILE" GATEWAY_LISTEN_IP)"
  [[ -n "$gateway_ip" ]] || gateway_ip="$(config_value "$gateway_env" APP_GATEWAY_LISTEN_IP)"
  gateway_port="$(config_value "$CONFIG_FILE" GATEWAY_LISTEN_PORT)"
  [[ -n "$gateway_port" ]] || gateway_port="$(config_value "$gateway_env" APP_GATEWAY_LISTEN_PORT)"
  interface="$(config_value "$CONFIG_FILE" GATEWAY_INTERFACE)"
  [[ -n "$interface" ]] || interface=wt0
  if [[ -f "$CONFIG_FILE" && "$(grep -Ec '^[[:space:]]*NETBIRD_INTERFACE[[:space:]]*=' "$CONFIG_FILE" || true)" != 0 ]]; then
    tunnel_interface="$(config_value "$CONFIG_FILE" NETBIRD_INTERFACE)"
    [[ "$tunnel_interface" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || die "Invalid, empty, or duplicate NETBIRD_INTERFACE"
  fi
  old_site="$(awk '/^[[:space:]]*https:\/\// {gsub(/^[[:space:]]*https:\/\//, ""); split($1,a,":"); if (a[2] ~ /^[0-9]+$/) {h=a[1]; p=a[2]; n++}} END {if(n==1) print h, p}' "$caddyfile" 2>/dev/null || true)"
  read -r old_host old_port <<< "$old_site"
  old_bind="$(awk '$1 == "bind" && NF == 3 {a=$2; b=$3; n++} END {if(n==1) print a,b}' "$caddyfile" 2>/dev/null || true)"
  read -r old_lan old_netbird <<< "$old_bind"
  if [[ -f "$caddyfile" ]]; then
    old_user="$(awk '$1=="basic_auth" && $2=="{" {inside=1; next} inside && $1=="}" {inside=0} inside && NF==2 && $1 !~ /^#/ {u=$1; n++} END {if(n==1) print u}' "$caddyfile")"
    old_hash="$(awk '$1=="basic_auth" && $2=="{" {inside=1; next} inside && $1=="}" {inside=0} inside && NF==2 && $1 !~ /^#/ {h=$2; n++} END {if(n==1) print h}' "$caddyfile")"
    [[ "$old_hash" =~ ^\$2[aby]\$[0-9][0-9]\$[./A-Za-z0-9]{53}$ ]] || old_hash=""
  fi
  prompt_value "Running gateway listener IPv4" "$gateway_ip"; gateway_ip="$REPLY"
  valid_ipv4 "$gateway_ip" && assigned_address "$gateway_ip" || die "Gateway listener must be an assigned host IPv4 address"
  prompt_value "Running gateway listener port" "${gateway_port:-443}"; gateway_port="$REPLY"
  valid_port "$gateway_port" 1 || die "Invalid gateway listener port"
  prompt_value "Host interface for throughput" "$interface"; interface="$REPLY"
  [[ "$interface" =~ ^[A-Za-z0-9_.-]{1,15}$ && -d "/sys/class/net/$interface" ]] || die "Interface does not exist or is invalid"
  prompt_value "Dashboard DNS hostname (distinct from application hostnames)" "$old_host"; hostname="$REPLY"
  valid_hostname "$hostname" || die "Invalid dashboard DNS hostname"
  if [[ -f "$REPO_ROOT/app-gateway/applications.conf" ]] && \
    awk -v hostname="$hostname" 'tolower($2)==tolower(hostname) {found=1} END {exit !found}' "$REPO_ROOT/app-gateway/applications.conf"; then
    die "Dashboard hostname must differ from the application gateway hostnames"
  fi
  prompt_value "Dashboard HTTPS TCP port" "${old_port:-9443}"; port="$REPLY"
  valid_port "$port" 1024 || die "Dashboard port must be between 1024 and 65535"
  printf '%s\n' "Available host IPv4 addresses:"
  ip -o -4 addr show
  prompt_value "Dashboard LAN bind IPv4" "$old_lan"; lan="$REPLY"
  valid_ipv4 "$lan" && assigned_address "$lan" || die "LAN address must be an assigned host IPv4 address"
  prompt_value "Dashboard NetBird bind IPv4" "$old_netbird"; netbird="$REPLY"
  valid_ipv4 "$netbird" && assigned_address "$netbird" || die "NetBird address must be an assigned host IPv4 address"
  [[ "$lan" != "$netbird" ]] || die "LAN and NetBird bind addresses must differ"
  if [[ "$port" == "$gateway_port" && ( "$lan" == "$gateway_ip" || "$netbird" == "$gateway_ip" ) ]]; then
    die "Dashboard listener conflicts with the configured gateway listener"
  fi
  prompt_value "Dashboard local username" "${old_user:-monitor}"; username="$REPLY"
  [[ "$username" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "Username may contain only letters, digits, dot, underscore, and hyphen"

  if [[ -n "$old_hash" ]] && ! prompt_yes "Replace the existing dashboard password?"; then
    password_hash="$old_hash"
    rotate_password=false
  else
    read -r -s -p "New dashboard password (12–72 bytes): " password; printf '\n'
    read -r -s -p "Confirm dashboard password: " password_confirm; printf '\n'
    [[ "$password" == "$password_confirm" ]] || die "Passwords do not match"
    LC_ALL=C
    ((${#password} >= 12 && ${#password} <= 72)) || die "Password must be 12–72 bytes"
    unset password_confirm
  fi
  if [[ "$local_ca" == true ]]; then
    rotate_cert=false
    printf '%s\n' "Dashboard certificate: Caddy will renew it using the existing local CA."
  elif [[ -r "$PRIVATE_DIR/tls/cert.pem" && -r "$PRIVATE_DIR/tls/key.pem" ]] \
    && openssl x509 -in "$PRIVATE_DIR/tls/cert.pem" -noout -checkhost "$hostname" 2>/dev/null | grep -q '^Hostname .* does match certificate'; then
    if ! prompt_yes "Replace the existing matching dashboard certificate?"; then rotate_cert=false; fi
  fi
  [[ "$rotate_cert" == false ]] || printf '%s\n' "A new self-signed certificate will need to be trusted on every authorized client."
  printf 'Review: https://%s:%s/ on %s and %s; monitor %s:%s and interface %s; user %s (UID:GID %s:%s).\n' \
    "$hostname" "$port" "$lan" "$netbird" "$gateway_ip" "$gateway_port" "$interface" "$username" "$uid" "$gid"
  if [[ "$rotate_password" == true ]]; then
    printf '%s\n' "Dashboard password: replace."
  else
    printf '%s\n' "Dashboard password: keep existing hash."
  fi
  if [[ "$local_ca" == true ]]; then
    printf '%s\n' "Dashboard certificate: retain the existing local CA."
  elif [[ "$rotate_cert" == true ]]; then
    printf '%s\n' "Dashboard certificate: generate a new self-signed certificate."
  else
    printf '%s\n' "Dashboard certificate: keep existing certificate."
  fi
  offer_audit "$uid" "$gid"
  if [[ "$WIZARD_ENABLE_AUDIT" == true ]]; then
    confirm_action "Save these settings and build/deploy the gateway, collector, and dashboard? This interrupts gateway connections."
  else
    confirm_action "Save these settings and build/recreate only the dashboard containers?"
  fi

  prepare_docker
  umask 077
  if [[ -e "$PRIVATE_DIR" ]]; then
    [[ -d "$PRIVATE_DIR" && ! -L "$PRIVATE_DIR" && "$(stat -c %u "$PRIVATE_DIR")" == "$uid" ]] \
      || die "Dashboard private directory must be owned by the current account and not be a symlink"
    [[ "$(stat -c %a "$PRIVATE_DIR")" == 700 ]] || die "Dashboard private directory must have mode 700"
  else
    install -d -m 700 "$PRIVATE_DIR"
  fi
  WIZARD_STAGE="$(mktemp -d "$PRIVATE_DIR/.wizard.XXXXXXXX")"
  mkdir -m 700 "$WIZARD_STAGE/tls"
  if [[ "$rotate_password" == true ]]; then
    password_hash="$(printf '%s\n' "$password" | "${DOCKER_CMD[@]}" run --rm -i --network none --entrypoint caddy "$CADDY_IMAGE" hash-password --bcrypt-cost 10)" \
      || die "Could not generate password hash"
    unset password
    [[ "$password_hash" =~ ^\$2[aby]\$[0-9][0-9]\$[./A-Za-z0-9]{53}$ ]] || die "Caddy returned an invalid password hash"
  fi
  if [[ "$local_ca" == true ]]; then
    :
  elif [[ "$rotate_cert" == true ]]; then
    openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 365 \
      -keyout "$WIZARD_STAGE/tls/key.pem" -out "$WIZARD_STAGE/tls/cert.pem" \
      -subj '/CN=Gateway dashboard' -addext "subjectAltName=DNS:$hostname" \
      -addext 'basicConstraints=critical,CA:FALSE' \
      -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
      -addext 'extendedKeyUsage=serverAuth' >/dev/null || die "Certificate generation failed"
  else
    cp -- "$PRIVATE_DIR/tls/cert.pem" "$PRIVATE_DIR/tls/key.pem" "$WIZARD_STAGE/tls/"
  fi
  [[ "$local_ca" == true ]] || chmod 600 "$WIZARD_STAGE/tls/key.pem"
  printf 'DASHBOARD_UID=%s\nDASHBOARD_GID=%s\nGATEWAY_LISTEN_IP=%s\nGATEWAY_LISTEN_PORT=%s\nGATEWAY_INTERFACE=%s\n' \
    "$uid" "$gid" "$gateway_ip" "$gateway_port" "$interface" > "$WIZARD_STAGE/dashboard.env"
  printf 'NETBIRD_INTERFACE=%s\n' "$tunnel_interface" >> "$WIZARD_STAGE/dashboard.env"
  if [[ -f "$CONFIG_FILE" ]]; then
    awk -F= '$1 ~ /^DASHBOARD_HEALTH_(CHECKS_ENABLED|CHECKS_JSON|CA_BUNDLE)$/ {print}' "$CONFIG_FILE" >> "$WIZARD_STAGE/dashboard.env"
  fi
  [[ "$local_ca" == false ]] || printf 'DASHBOARD_TLS_MODE=internal\n' >> "$WIZARD_STAGE/dashboard.env"
  {
    printf '{\n\tadmin off\n'
    if [[ "$local_ca" == true ]]; then
      printf '\tskip_install_trust\n\tpki {\n\t\tca local {\n\t\t\troot {\n\t\t\t\tcert /data/caddy/pki/authorities/local/root.crt\n\t\t\t\tkey /data/caddy/pki/authorities/local/root.key\n\t\t\t}\n\t\t}\n\t}\n'
    fi
    printf '\tauto_https disable_redirects\n\tservers {\n\t\tprotocols h1 h2\n\t}\n}\n\n'
    printf 'https://%s:%s {\n\tbind %s %s\n' "$hostname" "$port" "$lan" "$netbird"
    if [[ "$local_ca" == true ]]; then
      printf '\ttls internal\n'
    else
      printf '\ttls /etc/dashboard/tls/cert.pem /etc/dashboard/tls/key.pem\n'
    fi
    printf '\tbasic_auth {\n\t\t%s %s\n\t}\n' "$username" "$password_hash"
    printf '\theader {\n\t\tStrict-Transport-Security "max-age=31536000"\n\t\tX-Content-Type-Options nosniff\n\t\tX-Frame-Options DENY\n\t\tReferrer-Policy no-referrer\n\t}\n'
    printf '\treverse_proxy unix//run/dashboard/metrics.sock\n}\n'
  } > "$WIZARD_STAGE/Caddyfile"
  unset password_hash old_hash
  local -a ca_mount=()
  if [[ "$local_ca" == true ]]; then
    ca_mount=(-e XDG_DATA_HOME=/data -e XDG_CONFIG_HOME=/tmp/caddy-config -v "$PRIVATE_DIR/caddy-data:/data")
  fi
  "${DOCKER_CMD[@]}" run --rm --network none --user "$uid:$gid" "${ca_mount[@]}" \
    -v "$WIZARD_STAGE/Caddyfile:/etc/caddy/Caddyfile:ro" \
    -v "$WIZARD_STAGE/tls:/etc/dashboard/tls:ro" \
    --entrypoint caddy "$CADDY_IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile \
    || die "Dashboard Caddyfile or certificate validation failed; existing configuration was not changed"

  for answer in "$PRIVATE_DIR/tls" "$PRIVATE_DIR/socket"; do
    if [[ -e "$answer" ]]; then
      [[ -d "$answer" && ! -L "$answer" && "$(stat -c %u "$answer")" == "$uid" && "$(stat -c %a "$answer")" == 700 ]] \
        || die "Dashboard directory must be owned by the current account, mode 700, and not a symlink: $answer"
    else
      mkdir -m 700 "$answer"
    fi
  done
  backup="$(mktemp -d "$PRIVATE_DIR/backup.XXXXXXXX")"
  WIZARD_BACKUP="$backup"
  [[ ! -f "$CONFIG_FILE" ]] || cp -- "$CONFIG_FILE" "$backup/dashboard.env"
  [[ ! -f "$caddyfile" ]] || cp -- "$caddyfile" "$backup/Caddyfile"
  [[ ! -f "$PRIVATE_DIR/tls/cert.pem" ]] || cp -- "$PRIVATE_DIR/tls/cert.pem" "$backup/cert.pem"
  [[ ! -f "$PRIVATE_DIR/tls/key.pem" ]] || cp -- "$PRIVATE_DIR/tls/key.pem" "$backup/key.pem"
  printf 'Previous configuration backup (if any): %s\n' "$backup"
  mv -f -- "$WIZARD_STAGE/dashboard.env" "$CONFIG_FILE"
  mv -f -- "$WIZARD_STAGE/Caddyfile" "$caddyfile"
  if [[ "$local_ca" == false ]]; then
    mv -f -- "$WIZARD_STAGE/tls/cert.pem" "$PRIVATE_DIR/tls/cert.pem"
    mv -f -- "$WIZARD_STAGE/tls/key.pem" "$PRIVATE_DIR/tls/key.pem"
    printf 'Certificate for authorized clients: %s/tls/cert.pem\n' "$PRIVATE_DIR"
    openssl x509 -in "$PRIVATE_DIR/tls/cert.pem" -noout -fingerprint -sha256
  else
    cmd_show_local_ca
  fi
}

cmd_validate() {
  [[ $# -eq 0 ]] || die "Usage: validate"
  check_files
  prepare_docker
  run_compose config --quiet
  printf '%s\n' "PASS: Dashboard files and Compose configuration are present and syntactically valid."
  printf '%s\n' "Review the Caddyfile, certificate, ownership, bind addresses, and firewall before deployment."
}

cmd_status() {
  [[ $# -eq 0 ]] || die "Usage: status"
  require_config
  prepare_docker
  printf 'Dashboard Compose project: %s\n' "$PROJECT_NAME"
  run_compose ps --all
  printf '%s\n' "Container state does not verify HTTPS, authentication, or gateway application health."
}

show_menu_status() {
  local context endpoint output
  local -a lines=()
  if ! command -v docker >/dev/null 2>&1; then
    ui_panel_compact "Gateway Dashboard Containers" "magenta" "Status unavailable: Docker CLI is not installed."
    return
  fi
  if [[ -n "${DOCKER_HOST:-}" && "$DOCKER_HOST" != unix://* ]]; then
    ui_panel_compact "Gateway Dashboard Containers" "magenta" "Status unavailable: Docker endpoint is not local."
    return
  fi
  if ! context="$(docker context show 2>&1)" || \
     ! endpoint="$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}' 2>&1)"; then
    ui_panel_compact "Gateway Dashboard Containers" "magenta" "Status unavailable: Docker context could not be inspected."
    return
  fi
  if [[ -n "${DOCKER_CONTEXT:-}" && ( "$context" != "$DOCKER_CONTEXT" || "$endpoint" != unix://* ) ]] || \
     [[ "${DOCKER_HOST:-$endpoint}" != unix://* ]]; then
    ui_panel_compact "Gateway Dashboard Containers" "magenta" "Status unavailable: Docker endpoint is not local or context mismatched."
    return
  fi
  if ! output="$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT_NAME" \
    --format '{{.Names}}: {{.Status}}' 2>&1)"; then
    output="${output%%$'\n'*}"
    [[ -n "$output" ]] || output="Docker query failed."
    ui_panel_compact "Gateway Dashboard Containers" "magenta" \
      "Status unavailable: $output" "Select dashboard Status for a privileged check."
    return
  fi
  if [[ -n "$output" ]]; then
    mapfile -t lines <<< "$output"
  else
    lines=("No dashboard containers found.")
  fi
  ui_panel_compact "Gateway Dashboard Containers" "magenta" "${lines[@]}"
}

cmd_deploy() {
  WIZARD_ENABLE_AUDIT=false
  if [[ -t 0 && $# -eq 0 ]]; then
    wizard
  else
    confirm_action "Build and recreate only the dashboard containers? This consumes resources and resets dashboard history." "$@"
  fi
  if [[ "$WIZARD_ENABLE_AUDIT" == true ]]; then
    check_files skip-audit
    deploy_audit_gateway "$(config_value "$CONFIG_FILE" DASHBOARD_UID)" "$(config_value "$CONFIG_FILE" DASHBOARD_GID)"
  fi
  check_files
  prepare_docker
  run_compose config --quiet
  if ! run_compose up -d --build --force-recreate; then
    [[ -z "$WIZARD_BACKUP" ]] || printf 'ERROR: New dashboard configuration remains in place; previous files are in %s\n' "$WIZARD_BACKUP" >&2
    [[ "$AUDIT_GATEWAY_DEPLOYED" != true ]] || printf '%s\n' "ERROR: The gateway was already redeployed with logging enabled." >&2
    die "Dashboard deployment failed; inspect dashboard status and logs before retrying"
  fi
  printf '%s\n' "Dashboard deployment requested. Check status and verify HTTPS and login from authorized clients."
  local container_status
  container_status="$("${DOCKER_CMD[@]}" ps -a --filter "label=com.docker.compose.project=$PROJECT_NAME" \
    --format '{{.Names}}: {{.Status}}')" || die "Dashboard deployment was requested, but container status could not be read"
  printf '%s\n' "${container_status:-No dashboard containers found.}"
  if [[ "$AUDIT_GATEWAY_DEPLOYED" == true ]]; then
    printf '%s\n' "Logging is best effort; the gateway can run even if the collector fails. Generate test connections and check the dashboard logging status."
  fi
}

cmd_enable_logging() {
  [[ $# -eq 0 ]] || die "Usage: enable-logging"
  [[ -t 0 ]] || die "Connection logging setup requires an interactive terminal"
  check_files skip-audit
  local uid gid
  uid="$(config_value "$CONFIG_FILE" DASHBOARD_UID)"; gid="$(config_value "$CONFIG_FILE" DASHBOARD_GID)"
  prepare_audit_request "$uid" "$gid"
  printf '%s\n' "Logging records client addresses, SNI hostnames, and route decisions; events are best effort."
  printf '%s\n' "Building can consume significant CPU, memory, bandwidth, and disk."
  printf '%s\n' "This rebuilds and redeploys the gateway, collector, and dashboard, even when logging is already enabled."
  printf '%s\n' "Connection logging will be enabled. Gateway connections will be interrupted."
  confirm_action "Update the gateway, collector, and dashboard with connection logging?"
  deploy_audit_gateway "$uid" "$gid"
  cmd_deploy --yes
}

cmd_enable_health_checks() {
  [[ $# -eq 0 && -t 0 ]] || die "Health-check setup requires an interactive terminal"
  check_files
  [[ "$(id -u)" == "$(config_value "$CONFIG_FILE" DASHBOARD_UID)" && EUID -ne 0 ]] \
    || die "Run as the configured non-root dashboard owner"
  [[ -n "$(config_value "$REPO_ROOT/app-gateway/gateway.env" APP_GATEWAY_ENABLED_HOSTNAMES)" ]] \
    || die "Health checks require configured enabled application hostnames"
  printf '%s\n' "Checks send verified HTTPS GET requests through the gateway every 60 seconds; the default path is /."
  printf '%s\n' "Default reachable statuses: 2xx, 3xx, 401, 403. Per-app overrides apply; redirects are not followed."
  printf '%s\n' "Probes add traffic and audit events. This redeploys only the dashboard and preserves credentials."
  confirm_action "Enable application health checks and redeploy the dashboard?"
  local backup temporary
  backup="$(mktemp "$PRIVATE_DIR/dashboard.env.backup.XXXXXXXX")" || die "Could not create configuration backup"
  cp -- "$CONFIG_FILE" "$backup" || die "Could not back up dashboard configuration"
  temporary="$(mktemp "$PRIVATE_DIR/dashboard.env.health.XXXXXXXX")" || die "Could not create configuration staging file"
  awk -F= '$1 !~ /^[[:space:]]*DASHBOARD_HEALTH_CHECKS_ENABLED[[:space:]]*$/ {print}' "$CONFIG_FILE" > "$temporary"
  printf 'DASHBOARD_HEALTH_CHECKS_ENABLED=true\n' >> "$temporary"
  mv -- "$temporary" "$CONFIG_FILE" || die "Could not save health-check configuration"
  printf 'Previous configuration backup: %s\n' "$backup"
  cmd_deploy --yes
}

cmd_configure_health_checks() {
  [[ $# -eq 0 && -t 0 ]] || die "Health-check configuration requires an interactive terminal"
  require_config
  [[ "$(id -u)" == "$(config_value "$CONFIG_FILE" DASHBOARD_UID)" && EUID -ne 0 ]] \
    || die "Run as the configured non-root dashboard owner"
  command -v python3 >/dev/null 2>&1 || die "Python 3 is required to manage health-check settings"
  [[ -f "$SCRIPT_DIR/dashboard-health-config.py" && -f "$REPO_ROOT/app-gateway/dashboard/server.py" ]] \
    || die "Health-check configuration helper or dashboard code is missing"
  local result
  if python3 "$SCRIPT_DIR/dashboard-health-config.py"; then
    printf '%s\n' "Existing probe enablement is unchanged. Redeployment resets in-memory dashboard metrics."
    if [[ "$(config_value "$CONFIG_FILE" DASHBOARD_HEALTH_CHECKS_ENABLED)" == true &&
          -z "$(config_value "$REPO_ROOT/app-gateway/gateway.env" APP_GATEWAY_ENABLED_HOSTNAMES)" ]]; then
      printf '%s\n' "WARNING: Health checks are enabled but no gateway apps are configured; enable an app or disable checks before redeploying." >&2
      return
    fi
    if prompt_yes "Rebuild and recreate only the dashboard now?"; then
      cmd_deploy --yes
    else
      printf '%s\n' "Dashboard not deployed; the saved health-check settings remain pending."
    fi
  else
    result=$?
    [[ "$result" == 2 ]] || die "Health-check configuration did not complete"
  fi
}

cmd_show_local_ca() {
  [[ $# -eq 0 ]] || die "Usage: show-local-ca"
  require_config
  local_ca_enabled || die "Dashboard is not using a local CA"
  check_local_ca
  printf 'Public dashboard CA certificate: %s/caddy-data/caddy/pki/authorities/local/root.crt\n' "$PRIVATE_DIR"
  openssl x509 -in "$PRIVATE_DIR/caddy-data/caddy/pki/authorities/local/root.crt" -noout -fingerprint -sha256 -enddate
  printf '%s\n' "Transfer only root.crt to each client; verify the fingerprint through an independent channel."
}

cmd_trust_local_ca() {
  [[ $# -le 1 ]] || die "Usage: trust-local-ca [FILE]"
  [[ -t 0 ]] || die "CA trust installation requires an interactive terminal"
  local certificate="${1:-}"
  if [[ -z "$certificate" ]]; then
    read -r -p "Path to the dashboard public root certificate: " certificate
  fi
  [[ -n "$certificate" ]] || die "No certificate was provided"
  bash "$SCRIPT_DIR/trust-gateway-dashboard-ca.sh" "$certificate"
}

cmd_enable_local_ca() {
  [[ $# -eq 0 ]] || die "Usage: enable-local-ca"
  [[ -t 0 ]] || die "Local CA setup requires an interactive terminal"
  check_files
  local_ca_enabled && die "Dashboard already uses a local CA; use show-local-ca to view it"
  local uid gid root backup
  uid="$(config_value "$CONFIG_FILE" DASHBOARD_UID)"
  gid="$(config_value "$CONFIG_FILE" DASHBOARD_GID)"
  [[ "$uid" =~ ^[1-9][0-9]*$ && "$gid" =~ ^[1-9][0-9]*$ && "$(id -u)" == "$uid" && "$(id -g)" == "$gid" ]] \
    || die "Run as the configured non-root dashboard owner with its matching primary group"
  [[ -d "$PRIVATE_DIR" && ! -L "$PRIVATE_DIR" && "$(stat -c '%u:%a' "$PRIVATE_DIR")" == "$uid:700" ]] \
    || die "Dashboard private directory must be owned by the dashboard owner and mode 700"
  [[ ! -e "$PRIVATE_DIR/caddy-data" && ! -e "$PRIVATE_DIR/ca-fingerprint" ]] \
    || die "Local CA files already exist; inspect and resolve them before proceeding"
  awk '
    NR == 1 && $0 !~ /^[[:space:]]*{[[:space:]]*$/ { bad=1 }
    /^[[:space:]]*tls[[:space:]]+\/etc\/dashboard\/tls\/cert.pem[[:space:]]+\/etc\/dashboard\/tls\/key.pem[[:space:]]*$/ { n++ }
    /^[[:space:]]*skip_install_trust([[:space:]]|$)/ { bad=1 }
    END { exit (bad || n != 1) }
  ' "$PRIVATE_DIR/Caddyfile" || die "Caddyfile is not compatible with automatic migration; review custom TLS configuration"
  printf '%s\n' "This creates a persistent private CA and recreates only the dashboard web container."
  printf '%s\n' "Clients must trust the new CA. Back up its private state; it can issue trusted certificates."
  confirm_action "Switch the dashboard to its local CA?"
  prepare_docker
  command -v openssl >/dev/null 2>&1 || die "OpenSSL is required"
  umask 077
  WIZARD_STAGE="$(mktemp -d "$PRIVATE_DIR/.wizard.XXXXXXXX")"
  mkdir -m 700 "$WIZARD_STAGE/caddy-data"
  awk '
    NR == 1 { print; print "\tskip_install_trust"; next }
    /^[[:space:]]*tls[[:space:]]+\/etc\/dashboard\/tls\/cert.pem[[:space:]]+\/etc\/dashboard\/tls\/key.pem[[:space:]]*$/ {
      print "\ttls internal"; next
    }
    { print }
  ' "$PRIVATE_DIR/Caddyfile" > "$WIZARD_STAGE/Caddyfile"
  cp -- "$CONFIG_FILE" "$WIZARD_STAGE/dashboard.env"
  printf '\nDASHBOARD_TLS_MODE=internal\n' >> "$WIZARD_STAGE/dashboard.env"
  "${DOCKER_CMD[@]}" run --rm --network none --read-only --tmpfs /tmp --user "$uid:$gid" \
    -e XDG_DATA_HOME=/data -e XDG_CONFIG_HOME=/tmp/caddy-config \
    -v "$WIZARD_STAGE/Caddyfile:/etc/caddy/Caddyfile:ro" \
    -v "$WIZARD_STAGE/caddy-data:/data" \
    --entrypoint caddy "$CADDY_IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile \
    || die "Local CA configuration validation failed; existing dashboard was not changed"
  root="$WIZARD_STAGE/caddy-data/caddy/pki/authorities/local"
  [[ -s "$root/root.crt" && -s "$root/root.key" ]] || die "Caddy did not initialize the local CA; existing dashboard was not changed"
  openssl x509 -in "$root/root.crt" -noout -fingerprint -sha256 > "$WIZARD_STAGE/ca-fingerprint" \
    || die "Cannot read the new local CA certificate"
  cmp -s <(openssl x509 -in "$root/root.crt" -pubkey -noout) <(openssl pkey -in "$root/root.key" -pubout) \
    || die "The generated CA certificate and key do not match"
  chmod 600 "$root/root.key"
  awk '
    NR == 1 {
      print
      print "\tpki {\n\t\tca local {\n\t\t\troot {\n\t\t\t\tcert /data/caddy/pki/authorities/local/root.crt\n\t\t\t\tkey /data/caddy/pki/authorities/local/root.key\n\t\t\t}\n\t\t}\n\t}"
      next
    }
    { print }
  ' "$WIZARD_STAGE/Caddyfile" > "$WIZARD_STAGE/Caddyfile.pinned"
  mv -- "$WIZARD_STAGE/Caddyfile.pinned" "$WIZARD_STAGE/Caddyfile"
  "${DOCKER_CMD[@]}" run --rm --network none --read-only --tmpfs /tmp --user "$uid:$gid" \
    -e XDG_DATA_HOME=/data -e XDG_CONFIG_HOME=/tmp/caddy-config \
    -v "$WIZARD_STAGE/Caddyfile:/etc/caddy/Caddyfile:ro" \
    -v "$WIZARD_STAGE/caddy-data:/data" \
    --entrypoint caddy "$CADDY_IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile \
    || die "Pinned CA configuration validation failed; existing dashboard was not changed"
  backup="$(mktemp -d "$PRIVATE_DIR/backup.XXXXXXXX")"
  cp -p -- "$CONFIG_FILE" "$backup/dashboard.env"
  cp -p -- "$PRIVATE_DIR/Caddyfile" "$backup/Caddyfile"
  WIZARD_BACKUP="$backup"
  printf 'Previous configuration backup: %s\n' "$backup"
  if ! { mv -T -- "$WIZARD_STAGE/caddy-data" "$PRIVATE_DIR/caddy-data" &&
         mv -- "$WIZARD_STAGE/ca-fingerprint" "$PRIVATE_DIR/ca-fingerprint" &&
         mv -f -- "$WIZARD_STAGE/Caddyfile" "$PRIVATE_DIR/Caddyfile" &&
         mv -f -- "$WIZARD_STAGE/dashboard.env" "$CONFIG_FILE"; }; then
    die "Dashboard CA files may be partially saved; previous configuration is in $backup. Inspect and restore before retrying"
  fi
  check_files
  if ! run_compose up -d --no-deps --force-recreate web; then
    die "Dashboard CA configuration was saved but web recreation failed. Previous configuration is in $backup; inspect status and restore it if needed"
  fi
  cmd_show_local_ca
  printf '%s\n' "Verify dashboard HTTPS and login from each authorized client after installing trust."
}

cmd_mutate() {
  local action="$1"
  shift
  case "$action" in
    start) confirm_action "Start existing dashboard containers without applying configuration changes?" "$@" ;;
    stop) confirm_action "Stop only the dashboard containers?" "$@" ;;
    restart) confirm_action "Restart existing dashboard containers without applying configuration changes?" "$@" ;;
    remove) confirm_action "Remove only dashboard containers, preserving configuration and images?" "$@" ;;
    *) die "Unknown dashboard action: $action" ;;
  esac
  require_config
  if [[ "$action" == start || "$action" == restart ]] && local_ca_enabled; then
    check_local_ca
  fi
  prepare_docker
  case "$action" in
    remove) run_compose rm --force --stop ;;
    *) run_compose "$action" ;;
  esac
}

cmd_logs() {
  local -a options=(--tail 200)
  if [[ $# -gt 0 ]]; then
    [[ $# -eq 1 && "$1" == "--follow" ]] || die "Usage: logs [--follow]"
    options+=(--follow)
  fi
  require_config
  prepare_docker
  run_compose logs "${options[@]}"
}

menu() {
  [[ -t 0 ]] || die "Interactive menu requires a terminal"
  local choice action_label EDGE_NODE_ACTION_TITLE=""
  local -a command=()
  while true; do
    EDGE_NODE_ACTION_TITLE=""
    ui_clear
    ui_panel_with_corner "BloomingEdge Node Operations" \
      "Beta Version $(date +%Y) - Blooming Color, Inc" "bright_magenta" \
      "Operations Console • Gateway Dashboard" \
      "Monitoring and alert acknowledgments; separate project: $PROJECT_NAME."
    show_menu_status
    ui_panel "Dashboard Actions" "bright_magenta" \
      "$(ui_menu_item 1 "Status")" \
      "$(ui_menu_item 2 "Validate configuration")" \
      "$(ui_menu_item 3 "Deploy/redeploy dashboard")" \
      "$(ui_menu_item 4 "Start existing dashboard")" \
      "$(ui_menu_item 5 "Stop dashboard")" \
      "$(ui_menu_item 6 "Restart dashboard")" \
      "$(ui_menu_item 7 "View logs")" \
      "$(ui_menu_item 8 "Follow logs")" \
      "$(ui_menu_item 9 "Remove dashboard containers")" \
      "$(ui_menu_item 10 "Update gateway + dashboard")" \
      "$(ui_menu_item 11 "Enable local dashboard CA")" \
      "$(ui_menu_item 12 "Show dashboard CA certificate")" \
      "$(ui_menu_item 13 "Trust a dashboard CA on this workstation")"
    ui_panel "Application Health" "bright_magenta" \
      "$(ui_menu_item 14 "Enable per-app health checks")" \
      "$(ui_menu_item 15 "Configure app health checks")"
    ui_panel "Navigation" "bright_magenta" "b) Back    q) Close dashboard menu"
    read -r -p "Select action > " choice
    case "$choice" in
      1) command=(status); action_label="Status" ;;
      2) command=(validate); action_label="Validate Configuration" ;;
      3) command=(deploy); action_label="Deploy/Redeploy" ;;
      4) command=(start); action_label="Start" ;;
      5) command=(stop); action_label="Stop" ;;
      6) command=(restart); action_label="Restart" ;;
      7) command=(logs); action_label="View Logs" ;;
      8) command=(logs --follow); action_label="Follow Logs" ;;
      9) command=(remove); action_label="Remove Containers" ;;
      10) command=(enable-logging); action_label="Update Gateway + Dashboard" ;;
      11) command=(enable-local-ca); action_label="Enable Local Dashboard CA" ;;
      12) command=(show-local-ca); action_label="Show Dashboard CA Certificate" ;;
      13) command=(trust-local-ca); action_label="Trust Dashboard CA on This Workstation" ;;
      14) command=(enable-health-checks); action_label="Enable Per-App Health Checks" ;;
      15) command=(configure-health-checks); action_label="Configure App Health Checks" ;;
      b|B) return 0 ;;
      q|Q) exit 0 ;;
      *) printf 'WARN: Unknown selection\n' >&2; command=() ;;
    esac
    if ((${#command[@]})); then
      ui_action_header "Gateway Dashboard: $action_label"
      bash "$SCRIPT_DIR/app-gateway-dashboard-ops.sh" "${command[@]}" || printf 'WARN: Dashboard action did not complete.\n' >&2
    fi
    read -r -p "Press Enter to continue..." _
  done
}

main() {
  local command="${1:-help}"
  shift || true
  case "$command" in
    status) cmd_status "$@" ;;
    menu-status) [[ $# -eq 0 ]] || die "Usage: menu-status"; show_menu_status ;;
    validate) cmd_validate "$@" ;;
    deploy|redeploy|apply) cmd_deploy "$@" ;;
    start|stop|restart|remove) cmd_mutate "$command" "$@" ;;
    logs) cmd_logs "$@" ;;
    enable-logging) cmd_enable_logging "$@" ;;
    enable-health-checks) cmd_enable_health_checks "$@" ;;
    configure-health-checks) cmd_configure_health_checks "$@" ;;
    enable-local-ca) cmd_enable_local_ca "$@" ;;
    show-local-ca) cmd_show_local_ca "$@" ;;
    trust-local-ca) cmd_trust_local_ca "$@" ;;
    menu) menu "$@" ;;
    help|-h|--help) usage ;;
    *) usage >&2; die "Unknown command: $command" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
