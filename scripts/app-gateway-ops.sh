#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/edge-node-ui.sh"
APP_GATEWAY_DIR="$REPO_ROOT/app-gateway"
CONFIG_FILE="$APP_GATEWAY_DIR/gateway.env"
CATALOG_FILE="$APP_GATEWAY_DIR/applications.conf"
GENERATED_DIR="$APP_GATEWAY_DIR/generated"
GENERATED_CADDYFILE="$GENERATED_DIR/Caddyfile"
BACKUP_DIR="$APP_GATEWAY_DIR/backups"
DIAGNOSTICS_DIR="$REPO_ROOT/diagnostics"
COMPOSE_FILE="$REPO_ROOT/docker-compose.app-gateway.yml"
PROJECT_NAME="edge-app-gateway"
SERVICE_NAME="app-gateway"
CONTAINER_NAME="bcl-app-gateway"
IMAGE_NAME="bcl-app-gateway:local"
UPSTREAM_IP="100.115.206.224"
declare -A CFG=()
declare -A CATALOG=()
declare -A CATALOG_KIND=()
declare -A STATE=()
declare -a DOCKER_CMD=()
DOCKER_ENDPOINT=""
TEMP_CANDIDATE=""
trap '[[ -z "$TEMP_CANDIDATE" ]] || rm -f -- "$TEMP_CANDIDATE"' EXIT

say() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
Usage: bash scripts/app-gateway-ops.sh COMMAND [OPTIONS]

Configuration:
  init --site LOU|LOM                 Create a disabled site configuration
  catalog                             List the approved hostname catalog
  enabled                             List currently enabled hostnames
  enable HOSTNAME [--allow-test]      Enable an approved hostname
  disable HOSTNAME                    Disable a hostname
  enable-gateway                      Explicitly enable gateway deployment
  disable-gateway                     Stop the service and disable deployment
  set-port PORT                       Change the listener port
  enable-audit --uid UID --gid GID    Enable connection logging in configuration
  render                              Print the validated Caddyfile candidate
  validate                            Validate local settings and built image

Operations:
  status                              Show desired and running state
  quick-status                        Lightweight summary for quick health
  preflight                           Run read-only deployment checks
  allow-ports [--yes]                 Check/add TCP/443 and TCP/8443 on the listener interface
  baseline                            Save a protected infrastructure baseline
  verify [BASELINE.state]             Compare against a saved baseline
  build                               Build the pinned image (does not deploy)
  deploy                              Validate and start the isolated service
  apply                               Apply current configuration explicitly
  start                               Alias for deploy
  stop | restart | remove              Target only the gateway service/container
  logs [--follow]                      View bounded gateway logs
  audit-logs [--follow]                View collector errors and status
  test                                Test approved SNI and rejection behavior
  rollback [SNAPSHOT]                 Restore a saved gateway-only snapshot
  menu                                Interactive gateway menu

Mutating operations require confirmation on a TTY, or --yes when noninteractive.
Test hostnames additionally require --allow-test when enabling.
EOF
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

ipv4_valid() {
  local address="$1" octet
  local -a octets=()
  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$address"
  ((${#octets[@]} == 4)) || return 1
  for octet in "${octets[@]}"; do
    [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    ((10#$octet <= 255)) || return 1
  done
}

port_valid() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  ((10#$1 >= 1 && 10#$1 <= 65535))
}

hostname_valid() {
  [[ ${#1} -le 253 && "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]
}

load_catalog() {
  local line kind hostname extra line_number=0
  declare -gA CATALOG=()
  declare -gA CATALOG_KIND=()
  [[ -f "$CATALOG_FILE" ]] || die "Application catalog is missing: $CATALOG_FILE"

  while IFS= read -r line || [[ -n "$line" ]]; do
    ((line_number += 1))
    line="$(trim "$line")"
    [[ -z "$line" || "$line" == \#* ]] && continue
    read -r kind hostname extra <<< "$line"
    [[ -z "${extra:-}" && ( "$kind" == "production" || "$kind" == "test" ) ]] \
      || die "Malformed application catalog entry at line $line_number"
    hostname_valid "$hostname" || die "Invalid catalog hostname at line $line_number"
    [[ -z "${CATALOG[$hostname]+present}" ]] || die "Duplicate catalog hostname: $hostname"
    CATALOG[$hostname]=1
    CATALOG_KIND[$hostname]="$kind"
  done < "$CATALOG_FILE"

  ((${#CATALOG[@]} > 0)) || die "Application catalog contains no hostnames"
}

load_config() {
  local line key value line_number=0
  declare -gA CFG=()
  [[ -f "$CONFIG_FILE" ]] || die "Gateway is not configured; run: app-gateway init --site LOU|LOM"
  load_catalog

  while IFS= read -r line || [[ -n "$line" ]]; do
    ((line_number += 1))
    line="$(trim "$line")"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || die "Invalid gateway configuration line $line_number"
    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    case "$key" in
      APP_GATEWAY_ENABLED|APP_GATEWAY_SITE_CODE|APP_GATEWAY_LISTEN_IP|APP_GATEWAY_LISTEN_PORT|APP_GATEWAY_UPSTREAM_IP|APP_GATEWAY_UPSTREAM_PORT|APP_GATEWAY_ENABLED_HOSTNAMES|APP_GATEWAY_LOG_LEVEL|APP_GATEWAY_CPU_LIMIT|APP_GATEWAY_MEMORY_LIMIT|APP_GATEWAY_PIDS_LIMIT|APP_GATEWAY_AUDIT_ENABLED|APP_GATEWAY_AUDIT_UID|APP_GATEWAY_AUDIT_GID) ;;
      *) die "Unsupported configuration key at line $line_number: $key" ;;
    esac
    [[ "$value" =~ ^[A-Za-z0-9._,:/-]*$ ]] || die "Unsupported value syntax at line $line_number"
    [[ -z "${CFG[$key]+present}" ]] || die "Duplicate configuration key: $key"
    CFG[$key]="$value"
  done < "$CONFIG_FILE"

  local required
  for required in APP_GATEWAY_ENABLED APP_GATEWAY_SITE_CODE APP_GATEWAY_LISTEN_IP APP_GATEWAY_LISTEN_PORT \
    APP_GATEWAY_UPSTREAM_IP APP_GATEWAY_UPSTREAM_PORT APP_GATEWAY_ENABLED_HOSTNAMES APP_GATEWAY_LOG_LEVEL \
    APP_GATEWAY_CPU_LIMIT APP_GATEWAY_MEMORY_LIMIT APP_GATEWAY_PIDS_LIMIT; do
    [[ -n "${CFG[$required]+present}" ]] || die "Required configuration key is missing: $required"
  done
  [[ -v CFG[APP_GATEWAY_AUDIT_ENABLED] ]] || CFG[APP_GATEWAY_AUDIT_ENABLED]=false
  CFG[APP_GATEWAY_AUDIT_UID]="${CFG[APP_GATEWAY_AUDIT_UID]:-}"
  CFG[APP_GATEWAY_AUDIT_GID]="${CFG[APP_GATEWAY_AUDIT_GID]:-}"
}

validate_config() {
  load_config
  validate_config_values
}

validate_config_values() {
  local hostname
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" || "${CFG[APP_GATEWAY_ENABLED]}" == "false" ]] \
    || die "APP_GATEWAY_ENABLED must be true or false"
  [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == "true" || "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == "false" ]] \
    || die "APP_GATEWAY_AUDIT_ENABLED must be true or false"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == "true" ]]; then
    [[ "${CFG[APP_GATEWAY_AUDIT_UID]}" =~ ^[1-9][0-9]{0,8}$ && "${CFG[APP_GATEWAY_AUDIT_GID]}" =~ ^[1-9][0-9]{0,8}$ ]] \
      || die "Audit UID and GID must be non-root numeric IDs"
  fi
  [[ "${CFG[APP_GATEWAY_SITE_CODE]}" =~ ^[A-Z][A-Z0-9_-]{1,15}$ ]] \
    || die "APP_GATEWAY_SITE_CODE must be an uppercase site code"
  ipv4_valid "${CFG[APP_GATEWAY_LISTEN_IP]}" || die "Invalid listener IPv4 address"
  port_valid "${CFG[APP_GATEWAY_LISTEN_PORT]}" || die "Invalid listener port"
  [[ "${CFG[APP_GATEWAY_UPSTREAM_IP]}" == "$UPSTREAM_IP" ]] \
    || die "Upstream is fixed to the approved NetBird ingress $UPSTREAM_IP"
  [[ "${CFG[APP_GATEWAY_UPSTREAM_PORT]}" == "443" ]] \
    || die "Upstream port is fixed to TCP/443"
  [[ "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" != \
    "${CFG[APP_GATEWAY_UPSTREAM_IP]}:${CFG[APP_GATEWAY_UPSTREAM_PORT]}" ]] \
    || die "Listener and upstream endpoints must differ"
  case "${CFG[APP_GATEWAY_LOG_LEVEL]}" in DEBUG|INFO|WARN|ERROR) ;; *) die "Unsupported log level" ;; esac
  [[ "${CFG[APP_GATEWAY_CPU_LIMIT]}" =~ ^[0-9]+([.][0-9]+)?$ \
    && "${CFG[APP_GATEWAY_CPU_LIMIT]}" =~ [1-9] ]] || die "CPU limit must be greater than zero"
  [[ "${CFG[APP_GATEWAY_MEMORY_LIMIT]}" =~ ^[0-9]+[KMG]$ \
    && "${CFG[APP_GATEWAY_MEMORY_LIMIT]%?}" =~ [1-9] ]] || die "Memory limit must be greater than zero"
  [[ "${CFG[APP_GATEWAY_PIDS_LIMIT]}" =~ ^[0-9]+$ ]] \
    && ((10#${CFG[APP_GATEWAY_PIDS_LIMIT]} >= 16 && 10#${CFG[APP_GATEWAY_PIDS_LIMIT]} <= 4096)) \
    || die "PID limit must be between 16 and 4096"

  if [[ -z "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]]; then
    [[ "${CFG[APP_GATEWAY_ENABLED]}" == "false" ]] || die "Enable at least one approved hostname before enabling the gateway"
    return
  fi

  local -a hostnames=()
  IFS=',' read -r -a hostnames <<< "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}"
  declare -A seen=()
  for hostname in "${hostnames[@]}"; do
    hostname_valid "$hostname" || die "Invalid enabled hostname: $hostname"
    [[ "$hostname" != *"*"* ]] || die "Wildcard hostnames are not allowed"
    [[ -n "${CATALOG[$hostname]+present}" ]] || die "Hostname is not in the approved catalog: $hostname"
    [[ -z "${seen[$hostname]+present}" ]] || die "Duplicate enabled hostname: $hostname"
    seen[$hostname]=1
  done
}

config_template() {
  local site="$1" listener_ip="$2"
  cat <<EOF
APP_GATEWAY_ENABLED=false
APP_GATEWAY_SITE_CODE=$site
APP_GATEWAY_LISTEN_IP=$listener_ip
APP_GATEWAY_LISTEN_PORT=443
APP_GATEWAY_UPSTREAM_IP=$UPSTREAM_IP
APP_GATEWAY_UPSTREAM_PORT=443
APP_GATEWAY_ENABLED_HOSTNAMES=
APP_GATEWAY_LOG_LEVEL=INFO
APP_GATEWAY_CPU_LIMIT=1.0
APP_GATEWAY_MEMORY_LIMIT=256M
APP_GATEWAY_PIDS_LIMIT=128
APP_GATEWAY_AUDIT_ENABLED=false
APP_GATEWAY_AUDIT_UID=
APP_GATEWAY_AUDIT_GID=
EOF
}

cmd_init() {
  local site=""
  while (($#)); do
    case "$1" in
      --site) (($# >= 2)) || die "--site requires LOU or LOM"; site="$2"; shift 2 ;;
      *) die "Unknown init option: $1" ;;
    esac
  done
  [[ ! -e "$CONFIG_FILE" ]] || die "Configuration already exists; it was not changed: $CONFIG_FILE"
  local listener_ip
  case "$site" in
    LOU) listener_ip="10.130.10.101" ;;
    LOM) listener_ip="192.9.200.249" ;;
    *) die "Specify a supported site with --site LOU or --site LOM" ;;
  esac
  mkdir -p "$APP_GATEWAY_DIR"
  local temporary
  temporary="$(mktemp "$APP_GATEWAY_DIR/.gateway.env.XXXXXX")"
  config_template "$site" "$listener_ip" > "$temporary"
  chmod 600 "$temporary"
  if ! ln "$temporary" "$CONFIG_FILE"; then
    rm -f "$temporary"
    die "Could not create configuration without replacing an existing file"
  fi
  rm -f "$temporary"
  say "Created disabled gateway configuration for $site at $CONFIG_FILE"
  say "No image was built and no service was started."
}

list_catalog() {
  load_catalog
  printf '%-11s %s\n' "CLASS" "HOSTNAME"
  local hostname
  for hostname in "${!CATALOG[@]}"; do
    printf '%-11s %s\n' "${CATALOG_KIND[$hostname]}" "$hostname"
  done | sort -k1,1 -k2,2
}

list_enabled() {
  validate_config
  printf '%s\n' "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" | tr ',' '\n' | sed '/^$/d'
}

has_flag() {
  local flag="$1" arg
  shift
  for arg in "$@"; do [[ "$arg" == "$flag" ]] && return 0; done
  return 1
}

confirm_action() {
  local prompt="$1"
  shift
  local accepted=false option
  for option in "$@"; do
    [[ "$option" == "--yes" ]] || die "Unknown option: $option"
    accepted=true
  done
  [[ "$accepted" == "true" ]] && return 0
  [[ -t 0 ]] || die "Noninteractive use requires --yes: $prompt"
  local answer
  read -r -p "$prompt [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || die "Cancelled"
}

backup_config() {
  local stamp backup
  stamp="$(date '+%Y%m%d-%H%M%S')"
  umask 077
  mkdir -m 700 -p "$BACKUP_DIR"
  backup="$BACKUP_DIR/gateway.env.$stamp.$$"
  cp -p "$CONFIG_FILE" "$backup"
  chmod 600 "$backup"
  say "Saved configuration backup: $backup"
}

write_config() {
  local temporary key
  temporary="$(mktemp "$APP_GATEWAY_DIR/.gateway.env.XXXXXX")"
  for key in APP_GATEWAY_ENABLED APP_GATEWAY_SITE_CODE APP_GATEWAY_LISTEN_IP APP_GATEWAY_LISTEN_PORT \
    APP_GATEWAY_UPSTREAM_IP APP_GATEWAY_UPSTREAM_PORT APP_GATEWAY_ENABLED_HOSTNAMES APP_GATEWAY_LOG_LEVEL \
    APP_GATEWAY_CPU_LIMIT APP_GATEWAY_MEMORY_LIMIT APP_GATEWAY_PIDS_LIMIT \
    APP_GATEWAY_AUDIT_ENABLED APP_GATEWAY_AUDIT_UID APP_GATEWAY_AUDIT_GID; do
    printf '%s=%s\n' "$key" "${CFG[$key]}" >> "$temporary"
  done
  chmod 600 "$temporary"
  mv "$temporary" "$CONFIG_FILE"
}

update_config_value() {
  local key="$1" value="$2"
  CFG[$key]="$value"
  validate_config_values
  backup_config
  write_config
}

cmd_enable_audit() {
  local uid="" gid=""
  local -a options=()
  while (($#)); do
    case "$1" in
      --uid) (($# >= 2)) || die "--uid requires a numeric UID"; uid="$2"; shift 2 ;;
      --gid) (($# >= 2)) || die "--gid requires a numeric GID"; gid="$2"; shift 2 ;;
      --yes) options+=(--yes); shift ;;
      *) die "Unknown enable-audit option: $1" ;;
    esac
  done
  [[ "$uid" =~ ^[1-9][0-9]{0,8}$ && "$gid" =~ ^[1-9][0-9]{0,8}$ ]] \
    || die "Audit UID and GID must be non-root numeric IDs"
  [[ "$(id -u)" == "$uid" && "$(id -g)" == "$gid" ]] \
    || die "Run as the configured audit owner with the matching primary group"
  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == true ]] || die "Enable and configure the gateway before enabling connection logging"
  local path mode root="$APP_GATEWAY_DIR/audit-private"
  for path in "$root" "$root/socket" "$root/data"; do
    case "$path" in */socket) mode=710 ;; *) mode=700 ;; esac
    if [[ -e "$path" || -L "$path" ]]; then
      [[ -d "$path" && ! -L "$path" && "$(stat -c '%u:%g:%a' "$path")" == "$uid:$gid:$mode" ]] \
        || die "Unsafe audit directory ownership or permissions: $path"
    fi
  done
  confirm_action "Enable connection logging in gateway configuration for UID:GID $uid:$gid?" "${options[@]}"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true && "${CFG[APP_GATEWAY_AUDIT_UID]}" == "$uid" \
    && "${CFG[APP_GATEWAY_AUDIT_GID]}" == "$gid" ]]; then
    say "Connection logging is already enabled in gateway configuration."
    return
  fi
  CFG[APP_GATEWAY_AUDIT_ENABLED]=true
  CFG[APP_GATEWAY_AUDIT_UID]="$uid"
  CFG[APP_GATEWAY_AUDIT_GID]="$gid"
  validate_config_values
  backup_config
  write_config
  say "Connection logging is enabled in desired configuration; deploy explicitly to apply it."
}

cmd_enable_hostname() {
  local hostname="${1:-}"
  shift || true
  [[ -n "$hostname" ]] || die "Specify an approved hostname"
  local allow_test=false
  local accepted=false
  while (($#)); do
    case "$1" in
      --allow-test) allow_test=true ;;
      --yes) accepted=true ;;
      *) die "Unknown enable option: $1" ;;
    esac
    shift
  done
  validate_config
  [[ -n "${CATALOG[$hostname]+present}" ]] || die "Hostname is not in the approved catalog: $hostname"
  if [[ "${CATALOG_KIND[$hostname]}" == "test" && "$allow_test" != "true" ]]; then
    die "Test hostname requires explicit --allow-test: $hostname"
  fi
  local current="${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}"
  if [[ ",$current," == *",$hostname,"* ]]; then
    say "Hostname is already enabled: $hostname"
    return
  fi
  if [[ "$accepted" == "true" ]]; then
    confirm_action "Enable $hostname?" --yes
  else
    confirm_action "Enable $hostname?"
  fi
  [[ -z "$current" ]] && current="$hostname" || current="$current,$hostname"
  update_config_value APP_GATEWAY_ENABLED_HOSTNAMES "$current"
  say "Enabled $hostname in desired configuration; apply explicitly to change the running gateway."
}

cmd_disable_hostname() {
  local hostname="${1:-}"
  shift || true
  [[ -n "$hostname" ]] || die "Specify an enabled hostname"
  validate_config
  [[ -n "${CATALOG[$hostname]+present}" ]] || die "Hostname is not in the approved catalog: $hostname"
  local current="${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" updated="" item
  local -a hostnames=()
  IFS=',' read -r -a hostnames <<< "$current"
  local found=false
  for item in "${hostnames[@]}"; do
    [[ "$item" == "$hostname" ]] && { found=true; continue; }
    [[ -z "$updated" ]] && updated="$item" || updated="$updated,$item"
  done
  [[ "$found" == "true" ]] || { say "Hostname is not enabled: $hostname"; return; }
  confirm_action "Disable $hostname in desired configuration?" "$@"
  update_config_value APP_GATEWAY_ENABLED_HOSTNAMES "$updated"
  say "Disabled $hostname in desired configuration; apply explicitly to change the running gateway."
}

menu_change_hostname() {
  local action="$1" hostname answer number index=0
  local -a candidates=()
  validate_config
  while IFS= read -r hostname; do
    if [[ "$action" == enable && ",${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}," != *",$hostname,"* ]] ||
       [[ "$action" == disable && ",${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}," == *",$hostname,"* ]]; then
      candidates+=("$hostname")
    fi
  done < <(printf '%s\n' "${!CATALOG[@]}" | LC_ALL=C sort)
  if ((${#candidates[@]} == 0)); then
    say "No applications are available to $action."
    return
  fi
  say "Select an application to $action (desired gateway configuration):"
  for hostname in "${candidates[@]}"; do
    ((index += 1))
    printf ' %d) %s [%s]\n' "$index" "$hostname" "${CATALOG_KIND[$hostname]}"
  done
  while true; do
    read -r -p "Application number (0 to cancel) > " number || return
    [[ "$number" == 0 ]] && return
    if [[ "$number" =~ ^[1-9][0-9]{0,3}$ ]] && ((10#$number <= ${#candidates[@]})); then
      hostname="${candidates[$((10#$number - 1))]}"
      break
    fi
    warn "Enter a listed number or 0 to cancel."
  done
  if [[ "$action" == disable && "${CFG[APP_GATEWAY_ENABLED]}" == true &&
        "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" == "$hostname" ]]; then
    warn "The enabled gateway must retain at least one application. Disable the gateway first if needed."
    return
  fi
  if [[ "$action" == enable && "${CATALOG_KIND[$hostname]}" == test ]]; then
    printf 'This is a TEST application: %s\n' "$hostname"
  fi
  read -r -p "Save $action for $hostname? [y/N] " answer || return
  [[ "$answer" == y || "$answer" == Y ]] || { say "No changes saved."; return; }
  if [[ "$action" == enable ]]; then
    if [[ "${CATALOG_KIND[$hostname]}" == test ]]; then
      cmd_enable_hostname "$hostname" --allow-test --yes
    else
      cmd_enable_hostname "$hostname" --yes
    fi
  else
    cmd_disable_hostname "$hostname" --yes
  fi
  say "Dashboard app inventory changes only after dashboard redeployment; remove overrides for disabled apps first."
  if [[ "${CFG[APP_GATEWAY_ENABLED]}" != true ]]; then
    say "The gateway is disabled; enable it before deploying."
    return
  fi
  read -r -p "Deploy the saved gateway configuration now? Active gateway connections will be interrupted. [y/N] " answer || return
  if [[ "$answer" == y || "$answer" == Y ]]; then
    cmd_deploy --yes
  else
    say "Gateway not deployed; the saved configuration remains pending."
  fi
}

cmd_gateway_enable() {
  local -a args=("$@")
  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "false" ]] || { say "Gateway is already enabled in desired configuration."; return; }
  confirm_action "Enable gateway deployment for ${CFG[APP_GATEWAY_SITE_CODE]}?" "${args[@]}"
  update_config_value APP_GATEWAY_ENABLED true
  say "Gateway enabled in desired configuration; it has not been started."
}

cmd_gateway_disable() {
  local -a args=("$@")
  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" ]] || { say "Gateway is already disabled in desired configuration."; return; }
  CFG[APP_GATEWAY_ENABLED]=false
  validate_config_values
  CFG[APP_GATEWAY_ENABLED]=true
  confirm_action "Disable and stop the Internal Apps Gateway?" "${args[@]}"
  if command_exists docker; then
    prepare_docker
    if container_running; then run_compose stop "$SERVICE_NAME"; fi
  fi
  update_config_value APP_GATEWAY_ENABLED false
  say "Gateway disabled in desired configuration and stopped if it was running."
}

cmd_set_port() {
  local port="${1:-}"
  shift || true
  port_valid "$port" || die "Specify a TCP port from 1 through 65535"
  validate_config
  confirm_action "Set gateway listener port to $port?" "$@"
  update_config_value APP_GATEWAY_LISTEN_PORT "$port"
  say "Desired listener port updated; apply explicitly to change the running gateway."
}

render_caddyfile() {
  local hostname
  local -a hostnames=()
  IFS=',' read -r -a hostnames <<< "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}"
  printf '{\n  admin off\n  log {\n    output stdout\n    format json\n    level %s\n  }\n  layer4 {\n    tcp/%s:%s {\n' \
    "${CFG[APP_GATEWAY_LOG_LEVEL]}" "${CFG[APP_GATEWAY_LISTEN_IP]}" "${CFG[APP_GATEWAY_LISTEN_PORT]}"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then
    printf '      route {\n        gateway_audit start\n        subroute {\n'
  fi
  printf '      @approved tls sni'
  for hostname in "${hostnames[@]}"; do printf ' %s' "$hostname"; done
  printf '\n      route @approved {\n'
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then printf '        gateway_audit accepted\n'; fi
  printf '        proxy tcp/%s:%s\n      }\n      route {\n' "${CFG[APP_GATEWAY_UPSTREAM_IP]}" "${CFG[APP_GATEWAY_UPSTREAM_PORT]}"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then printf '        gateway_audit rejected\n'; fi
  printf '        close\n      }\n'
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then printf '        }\n      }\n'; fi
  printf '    }\n  }\n}\n'
}

new_candidate() {
  validate_config
  [[ -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] || die "Enable at least one hostname before rendering a deployable configuration"
  local candidate
  candidate="$(mktemp /tmp/app-gateway.Caddyfile.XXXXXX)"
  chmod 644 "$candidate"
  render_caddyfile > "$candidate"
  printf '%s' "$candidate"
}

try_prepare_docker() {
  local context
  command_exists docker || return 1
  if docker info >/dev/null 2>&1; then
    DOCKER_CMD=(docker)
  elif command_exists sudo; then
    DOCKER_CMD=(sudo docker)
    "${DOCKER_CMD[@]}" info >/dev/null 2>&1 || return 1
  else
    return 1
  fi
  context="$("${DOCKER_CMD[@]}" context show 2>/dev/null)" || return 1
  DOCKER_ENDPOINT="$("${DOCKER_CMD[@]}" context inspect "$context" --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" \
    || return 1
  [[ -z "${DOCKER_HOST:-}" || "${DOCKER_HOST}" == unix://* ]] || return 1
  [[ -z "${DOCKER_CONTEXT:-}" || "$context" == "$DOCKER_CONTEXT" ]] || return 1
  if [[ -n "${DOCKER_HOST:-}" ]]; then DOCKER_ENDPOINT="$DOCKER_HOST"; fi
  [[ "$DOCKER_ENDPOINT" == unix://* ]] || return 1
  return 0
}

prepare_docker() {
  command_exists docker || die "Docker CLI is not installed"
  try_prepare_docker || die "Docker daemon is unavailable or sudo access was denied"
  "${DOCKER_CMD[@]}" compose version >/dev/null 2>&1 || die "Docker Compose plugin is required"
}

run_compose() {
  local -a audit_file=()
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]:-false}" == true ]]; then
    audit_file=(--file "$REPO_ROOT/docker-compose.gateway-audit.yml")
  fi
  env \
    -u APP_GATEWAY_ENABLED -u APP_GATEWAY_SITE_CODE -u APP_GATEWAY_LISTEN_IP \
    -u APP_GATEWAY_LISTEN_PORT -u APP_GATEWAY_UPSTREAM_IP -u APP_GATEWAY_UPSTREAM_PORT \
    -u APP_GATEWAY_ENABLED_HOSTNAMES -u APP_GATEWAY_LOG_LEVEL -u APP_GATEWAY_CPU_LIMIT \
    -u APP_GATEWAY_MEMORY_LIMIT -u APP_GATEWAY_PIDS_LIMIT \
    -u APP_GATEWAY_AUDIT_ENABLED -u APP_GATEWAY_AUDIT_UID -u APP_GATEWAY_AUDIT_GID \
    -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_PROFILES -u COMPOSE_ENV_FILES \
    -u COMPOSE_PROJECT_DIRECTORY -u COMPOSE_REMOVE_ORPHANS \
    "${DOCKER_CMD[@]}" compose \
    --project-name "$PROJECT_NAME" \
    --project-directory "$REPO_ROOT" \
    --env-file "$CONFIG_FILE" \
    --file "$COMPOSE_FILE" "${audit_file[@]}" "$@"
}

image_exists() {
  "${DOCKER_CMD[@]}" image inspect "$IMAGE_NAME" >/dev/null 2>&1
}

run_caddy_validation() {
  local candidate="$1" modules adapted expected_names
  image_exists || { say "SKIP: Caddy runtime validation; build $IMAGE_NAME first."; return 0; }
  command_exists jq || die "jq is required to audit Caddy's adapted JSON configuration"
  expected_names="$(printf '%s\n' "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]//,/$'\n'}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  modules="$("${DOCKER_CMD[@]}" run --rm --read-only --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --security-opt no-new-privileges --volume "$candidate:/etc/caddy/Caddyfile:ro" \
    "$IMAGE_NAME" list-modules)" || die "Custom Caddy module listing failed"
  grep -Fxq 'layer4.handlers.proxy' <<< "$modules" || die "Built image lacks the Layer 4 proxy handler"
  grep -Fxq 'layer4.handlers.close' <<< "$modules" || die "Built image lacks the Layer 4 close handler"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then
    grep -Fxq 'layer4.handlers.gateway_audit' <<< "$modules" || die "Built image lacks the gateway audit handler"
  fi
  grep -Fxq 'layer4.matchers.tls' <<< "$modules" || die "Built image lacks the Layer 4 TLS matcher"
  grep -Fxq 'tls.handshake_match.sni' <<< "$modules" || die "Built image lacks the SNI matcher"
  adapted="$("${DOCKER_CMD[@]}" run --rm --read-only --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --security-opt no-new-privileges --volume "$candidate:/etc/caddy/Caddyfile:ro" \
    "$IMAGE_NAME" adapt --config /etc/caddy/Caddyfile --adapter caddyfile --pretty)" \
    || die "Caddy could not adapt the generated configuration"
  jq -e \
    --arg listen "tcp/${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" \
    --arg upstream "tcp/${CFG[APP_GATEWAY_UPSTREAM_IP]}:${CFG[APP_GATEWAY_UPSTREAM_PORT]}" \
    --argjson audit "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" \
    --argjson names "$expected_names" '
      ([.apps.layer4.servers[].routes] | .[0]) as $outer |
      (.admin.disabled == true) and
      (.apps | has("http") | not) and
      (.apps.layer4.servers | length == 1) and
      ([.apps.layer4.servers[] | .listen[]] == [$listen]) and
      (if $audit then
        $outer == [{"handle":[
          {"handler":"gateway_audit","mode":"start"},
          {"handler":"subroute","routes":[
            {"match":[{"tls":{"sni":$names}}],"handle":[
              {"handler":"gateway_audit","mode":"accepted"},{"handler":"proxy","upstreams":[{"dial":[$upstream]}]}]},
            {"handle":[{"handler":"gateway_audit","mode":"rejected"},{"handler":"close"}]}
          ]}
        ]}]
      else
        ([$outer[] | .match[]? | .tls.sni[]?] | sort == ($names | sort)) and
        ([$outer[] | .handle[]? | select(.handler == "proxy") | .upstreams[]?.dial[]?] == [$upstream]) and
        ([$outer[] | .handle[]? | select(.handler == "close")] | length == 1) and
        ([$outer[] | .handle[]? | .handler] | unique == ["close", "proxy"])
      end)
    ' <<< "$adapted" >/dev/null || die "Adapted Caddy configuration failed the listener/SNI/upstream/close audit"
  "${DOCKER_CMD[@]}" run --rm --read-only --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --security-opt no-new-privileges --volume "$candidate:/etc/caddy/Caddyfile:ro" \
    "$IMAGE_NAME" validate --config /etc/caddy/Caddyfile --adapter caddyfile \
    || die "Caddy configuration validation failed"
  say "PASS: Caddy module, adapted configuration, fixed upstream, and fail-closed route validated."
}

cmd_render() {
  validate_config
  [[ -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] || die "No application hostnames are enabled"
  render_caddyfile
}

cmd_validate() {
  validate_config
  say "PASS: gateway environment, listener, upstream, limits, and hostname allowlist are valid."
  if [[ -z "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]]; then
    say "SKIP: Caddy rendering and runtime validation; no hostnames are enabled."
    return 0
  fi
  local candidate
  candidate="$(new_candidate)"
  TEMP_CANDIDATE="$candidate"
  if ! try_prepare_docker; then
    say "SKIP: Caddy runtime validation; Docker daemon is unavailable."
    rm -f "$candidate"
    TEMP_CANDIDATE=""
    return 0
  fi
  run_caddy_validation "$candidate"
  rm -f "$candidate"
  TEMP_CANDIDATE=""
}

container_running() {
  [[ "$("${DOCKER_CMD[@]}" inspect --format '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" == "true" ]]
}

gateway_port_available() {
  local listeners line state recv send local_address peer rest gateway_is_running=false
  command_exists ss || return 2
  listeners="$(ss -H -lnt "sport = :${CFG[APP_GATEWAY_LISTEN_PORT]}" 2>/dev/null)" || return 2
  [[ -z "$listeners" ]] && return 0
  container_running && gateway_is_running=true
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    read -r state recv send local_address peer rest <<< "$line"
    case "$local_address" in
      "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}")
        [[ "$gateway_is_running" == "true" ]] \
          && gateway_owns_listener "${CFG[APP_GATEWAY_LISTEN_IP]}" "${CFG[APP_GATEWAY_LISTEN_PORT]}" || return 1
        ;;
      "0.0.0.0:${CFG[APP_GATEWAY_LISTEN_PORT]}"|"*:${CFG[APP_GATEWAY_LISTEN_PORT]}"|\
        "[::]:${CFG[APP_GATEWAY_LISTEN_PORT]}"|":::${CFG[APP_GATEWAY_LISTEN_PORT]}")
        return 1
        ;;
      *)
        return 1
        ;;
    esac
  done <<< "$listeners"
}

tcp_probe() {
  local host="$1" port="$2"
  command_exists timeout || return 127
  timeout 5 bash -c 'exec 3<>/dev/tcp/$1/$2' _ "$host" "$port" >/dev/null 2>&1
}

check_result() {
  local status="$1" detail="$2"
  printf '%-5s %s\n' "$status" "$detail"
}

ufw_status() {
  if ((EUID == 0)); then
    ufw status verbose
  elif command_exists sudo; then
    if [[ -t 0 && -z "${SUDO_ASKPASS:-}" ]] && command_exists systemd-ask-password; then
      SUDO_ASKPASS="$SCRIPT_DIR/gateway-tty-askpass.sh" sudo -A ufw status verbose
    else
      sudo -A ufw status verbose
    fi
  else
    printf '%s\n' "sudo is unavailable; UFW status requires root privileges." >&2
    return 1
  fi
}

preflight() {
  local failures=0 warnings=0 route="" threshold compose_config
  validate_config || return 1
  if ip -o -4 addr show | grep -Fq " ${CFG[APP_GATEWAY_LISTEN_IP]}/"; then
    check_result PASS "Listener address is assigned to this host."
  else
    check_result FAIL "Listener address ${CFG[APP_GATEWAY_LISTEN_IP]} is not assigned locally."
    ((failures += 1))
  fi
  if try_prepare_docker && "${DOCKER_CMD[@]}" compose version >/dev/null 2>&1; then
    check_result PASS "Local Docker daemon and Compose plugin are available ($DOCKER_ENDPOINT)."
    if compose_config="$(run_compose config --format json)" && command_exists jq \
      && jq -e '.services["app-gateway"] |
        .user == "0:0" and .network_mode == "host" and .read_only == true and
        .cap_drop == ["ALL"] and .cap_add == ["NET_BIND_SERVICE"] and
        (.security_opt | index("no-new-privileges:true") != null)' <<< "$compose_config" >/dev/null; then
      check_result PASS "Isolated gateway Compose configuration is valid."
    else
      check_result FAIL "Gateway Compose configuration or required security settings could not be validated (jq required)."
      ((failures += 1))
    fi
  else
    check_result FAIL "Docker daemon or Compose plugin is unavailable."
    ((failures += 1))
  fi
  if command_exists ss; then
    if gateway_port_available; then
      check_result PASS "Listener port ${CFG[APP_GATEWAY_LISTEN_PORT]} is available or belongs to the running gateway."
    else
      check_result FAIL "Listener port ${CFG[APP_GATEWAY_LISTEN_PORT]} is occupied or could not be inspected."
      ((failures += 1))
    fi
  else
    check_result FAIL "ss is unavailable; listener safety cannot be checked."
    ((failures += 1))
  fi
  if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
    threshold="$(</proc/sys/net/ipv4/ip_unprivileged_port_start)"
    if [[ "$threshold" =~ ^[0-9]+$ ]]; then
      if ((10#${CFG[APP_GATEWAY_LISTEN_PORT]} < threshold)); then
        check_result INFO "TCP/${CFG[APP_GATEWAY_LISTEN_PORT]} requires privileged-port binding (threshold $threshold)."
        check_result INFO "Compose uses UID 0 with only NET_BIND_SERVICE; actual capabilities and listener are checked on deployment."
      else
        check_result INFO "TCP/${CFG[APP_GATEWAY_LISTEN_PORT]} is not privileged at host threshold $threshold."
      fi
    else
      check_result WARN "Host privileged-port threshold is invalid; binding requirements are unknown."
      ((warnings += 1))
    fi
  else
    check_result WARN "Host privileged-port threshold is unavailable; binding requirements are unknown."
    ((warnings += 1))
  fi
  if command_exists systemctl && [[ "$(systemctl is-active netbird 2>/dev/null || true)" == "active" ]] \
    && command_exists netbird && netbird status --detail >/dev/null 2>&1; then
    check_result PASS "NetBird service and status command are available."
  else
    check_result FAIL "NetBird is not active or its read-only status check failed."
    ((failures += 1))
  fi
  if command_exists ip && route="$(ip route get "$UPSTREAM_IP" 2>/dev/null)" \
    && [[ "$route" =~ (^|[[:space:]])dev[[:space:]]+wt[[:alnum:]_.-]* ]]; then
    check_result PASS "AWS ingress route uses NetBird: $route"
  else
    check_result FAIL "Route to $UPSTREAM_IP did not resolve through a NetBird wt* interface."
    ((failures += 1))
  fi
  if tcp_probe "$UPSTREAM_IP" 443; then
    check_result PASS "AWS internal ingress TCP/443 is reachable."
  else
    check_result FAIL "AWS internal ingress TCP/443 is unreachable."
    ((failures += 1))
  fi
  if command_exists ufw; then
    if ! ufw_status | sed 's/^/INFO  /'; then
      check_result WARN "UFW status could not be read; check sudo authorization and askpass configuration."
      ((warnings += 1))
    fi
  else
    check_result WARN "UFW is unavailable; host firewall state needs manual review."
    ((warnings += 1))
  fi
  command_exists free && free -h | sed 's/^/INFO  /' || {
    check_result WARN "Memory utilization is unavailable."
    ((warnings += 1))
  }
  if command_exists nproc; then
    check_result INFO "Available CPU threads: $(nproc)"
  else
    check_result WARN "Available CPU count is unavailable."
    ((warnings += 1))
  fi
  command_exists uptime && uptime | sed 's/^/INFO  /' || {
    check_result WARN "System load averages are unavailable."
    ((warnings += 1))
  }
  command_exists df && df -h "$REPO_ROOT" | tail -n 1 | sed 's/^/INFO  /' || {
    check_result WARN "Disk utilization is unavailable."
    ((warnings += 1))
  }
  check_result "$([[ $failures -eq 0 ]] && echo PASS || echo FAIL)" \
    "Preflight completed with $failures failure(s) and $warnings warning(s)."
  ((failures == 0))
}

cmd_allow_gateway_ports() {
  local listener_ip interface addresses status added port rule option
  local -a ufw_cmd=() interfaces=() missing_ports=()
  local line address_family cidr

  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" && -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] \
    || die "Enable the gateway and at least one approved hostname before adding firewall rules"
  command_exists ip || die "ip is required to identify the listener interface"
  command_exists ufw || die "UFW is not installed"

  for option in "$@"; do
    [[ "$option" == "--yes" ]] || die "Unknown option: $option"
  done

  listener_ip="${CFG[APP_GATEWAY_LISTEN_IP]}"
  addresses="$(ip -o -4 addr show)" || die "Unable to inspect local IPv4 interfaces"
  while read -r _ interface address_family cidr _; do
    if [[ "$address_family" == "inet" && "${cidr%%/*}" == "$listener_ip" ]]; then
      interfaces+=("${interface%%@*}")
    fi
  done <<< "$addresses"
  ((${#interfaces[@]} == 1)) || die "Could not identify one interface owning listener IP $listener_ip"
  interface="${interfaces[0]}"
  [[ "$interface" != "lo" && "$interface" != wt* ]] \
    || die "Listener IP $listener_ip is not assigned to a LAN interface"

  if ((EUID == 0)); then
    ufw_cmd=(ufw)
  else
    command_exists sudo || die "sudo is required to manage UFW"
    sudo -v || die "Sudo authentication failed; no firewall rules were changed"
    ufw_cmd=(sudo ufw)
  fi

  status="$("${ufw_cmd[@]}" status verbose)" || die "Unable to read UFW status"
  printf '%s\n' "$status"
  grep -Fxq 'Status: active' <<< "$status" || die "UFW is not active; no firewall rules were changed"
  added="$("${ufw_cmd[@]}" show added)" || die "Unable to inspect configured UFW rules"

  for port in 443 8443; do
    rule="ufw allow in on $interface to $listener_ip port $port proto tcp"
    if grep -Fxq -- "$rule" <<< "$added"; then
      say "Present: TCP/$port on $interface to $listener_ip"
    else
      missing_ports+=("$port")
    fi
  done

  if ((${#missing_ports[@]} == 0)); then
    say "Both interface-scoped gateway firewall rules are already present."
    return 0
  fi

  confirm_action "Allow TCP/${missing_ports[*]} on $interface to $listener_ip?" "$@"
  for port in "${missing_ports[@]}"; do
    "${ufw_cmd[@]}" allow in on "$interface" to "$listener_ip" port "$port" proto tcp \
      || die "Failed to add the interface-scoped TCP/$port rule"
  done

  added="$("${ufw_cmd[@]}" show added)" || die "Unable to verify updated UFW rules"
  for port in "${missing_ports[@]}"; do
    rule="ufw allow in on $interface to $listener_ip port $port proto tcp"
    grep -Fxq -- "$rule" <<< "$added" || die "UFW did not record the TCP/$port rule"
    say "Verified: TCP/$port on $interface to $listener_ip"
  done
}

cmd_preflight() {
  preflight
}

gateway_snapshot() {
  local stamp snapshot snapshot_id image_id was_running=false image_tag
  umask 077
  mkdir -m 700 -p "$BACKUP_DIR"
  stamp="$(date '+%Y%m%d-%H%M%S')"
  snapshot="$(mktemp -d "$BACKUP_DIR/prechange-$stamp-XXXXXX")"
  snapshot_id="${snapshot##*-}"
  cp -p "$CONFIG_FILE" "$snapshot/gateway.env"
  if [[ -f "$GENERATED_CADDYFILE" ]]; then cp -p "$GENERATED_CADDYFILE" "$snapshot/Caddyfile"; fi
  if [[ -f "$GENERATED_DIR/active.sha256" ]]; then cp -p "$GENERATED_DIR/active.sha256" "$snapshot/active.sha256"; fi
  if container_running; then
    was_running=true
    image_id="$("${DOCKER_CMD[@]}" inspect --format '{{.Image}}' "$CONTAINER_NAME")"
  else
    image_id="$("${DOCKER_CMD[@]}" image inspect --format '{{.Id}}' "$IMAGE_NAME" 2>/dev/null || true)"
  fi
  printf '%s\n' "$was_running" > "$snapshot/was-running"
  if [[ -n "$image_id" ]]; then
    printf '%s\n' "$image_id" > "$snapshot/image-id"
    image_tag="bcl-app-gateway:rollback-$stamp-$snapshot_id"
    "${DOCKER_CMD[@]}" image tag "$image_id" "$image_tag" \
      || die "Could not preserve the previous gateway image"
    printf '%s\n' "$image_tag" > "$snapshot/image-tag"
  fi
  chmod 600 "$snapshot"/*
  say "Saved gateway-only rollback snapshot: $snapshot"
  SNAPSHOT_DIR="$snapshot"
}

restore_snapshot() {
  local snapshot="$1" image_id="" listener listener_ip listener_port
  if [[ -f "$snapshot/gateway.env" ]]; then
    cp "$snapshot/gateway.env" "$CONFIG_FILE.restore"
    chmod 600 "$CONFIG_FILE.restore"
    mv "$CONFIG_FILE.restore" "$CONFIG_FILE"
    validate_config
  fi
  mkdir -p "$GENERATED_DIR"
  if [[ -f "$snapshot/Caddyfile" ]]; then
    cp "$snapshot/Caddyfile" "$GENERATED_CADDYFILE.restore"
    chmod 644 "$GENERATED_CADDYFILE.restore"
    mv "$GENERATED_CADDYFILE.restore" "$GENERATED_CADDYFILE"
  else
    rm -f "$GENERATED_CADDYFILE"
  fi
  if [[ -f "$snapshot/active.sha256" ]]; then
    cp "$snapshot/active.sha256" "$GENERATED_DIR/active.sha256"
  else
    rm -f "$GENERATED_DIR/active.sha256"
  fi
  if [[ -f "$snapshot/image-id" ]]; then
    image_id="$(<"$snapshot/image-id")"
    "${DOCKER_CMD[@]}" image tag "$image_id" "$IMAGE_NAME" || die "Could not restore the previous image tag"
  fi
  if [[ "$(<"$snapshot/was-running")" == "true" ]]; then
    listener="$(awk '$1 ~ /^tcp\// && $2 == "{" { sub(/^tcp\//, "", $1); print $1 }' "$GENERATED_CADDYFILE")"
    listener_ip="${listener%:*}"
    listener_port="${listener##*:}"
    ipv4_valid "$listener_ip" && port_valid "$listener_port" \
      || die "Snapshot listener could not be determined; gateway was not restarted"
    if ! run_compose up -d --no-deps --no-build --force-recreate "$SERVICE_NAME" \
      || ! wait_gateway_ready "$listener_ip" "$listener_port"; then
      warn "Snapshot gateway failed readiness; recent gateway logs follow."
      run_compose logs --tail 50 "$SERVICE_NAME" >&2 || warn "Could not read gateway logs."
      run_compose stop "$SERVICE_NAME" || warn "Could not stop the failed gateway container; stop it manually."
      die "Snapshot was restored but the gateway did not become ready"
    fi
    say "Previous gateway configuration and image were restored and are ready at $listener."
  else
    run_compose stop "$SERVICE_NAME" || die "Could not stop the gateway after restoring the snapshot"
    say "Previous gateway configuration and image were restored; service remains stopped."
  fi
}

check_local_listener_address() {
  ip -o -4 addr show | grep -Fq " ${CFG[APP_GATEWAY_LISTEN_IP]}/" \
    || die "Listener address ${CFG[APP_GATEWAY_LISTEN_IP]} is not assigned to this host"
}

gateway_owns_listener() {
  local listener_ip="$1" listener_port="$2" endpoint ip1 ip2 ip3 ip4 port_hex
  IFS=. read -r ip1 ip2 ip3 ip4 <<< "$listener_ip"
  printf -v port_hex '%04X' "$listener_port"
  printf -v endpoint '%02X%02X%02X%02X:%s' "$ip4" "$ip3" "$ip2" "$ip1" "$port_hex"
  "${DOCKER_CMD[@]}" exec "$CONTAINER_NAME" /bin/sh -c '
    inodes=$(awk -v endpoint="$1" '"'"'$2 == endpoint && $4 == "0A" { print $10 }'"'"' /proc/1/net/tcp) || exit 1
    for fd in /proc/1/fd/*; do
      target=$(readlink "$fd") || continue
      for inode in $inodes; do
        [ "$target" = "socket:[$inode]" ] && exit 0
      done
    done
    exit 1
  ' _ "$endpoint"
}

gateway_runtime_ready() {
  local listener_ip="$1" listener_port="$2" status
  status="$("${DOCKER_CMD[@]}" exec "$CONTAINER_NAME" cat /proc/1/status)" || return 1
  awk '
    $1 == "Uid:" { uid = $2; euid = $3 }
    $1 == "CapInh:" { inh = $2 }
    $1 == "CapEff:" { eff = $2 }
    $1 == "CapPrm:" { prm = $2 }
    $1 == "CapBnd:" { bnd = $2 }
    $1 == "CapAmb:" { amb = $2 }
    $1 == "NoNewPrivs:" { nnp = $2 }
    END {
      exit !(uid == "0" && euid == "0" && eff == "0000000000000400" &&
        prm == eff && bnd == eff && inh == "0000000000000000" &&
        amb == inh && nnp == "1")
    }
  ' <<< "$status" || return 1
  gateway_owns_listener "$listener_ip" "$listener_port"
}

wait_gateway_ready() {
  local listener_ip="$1" listener_port="$2" attempt restarts
  for ((attempt = 0; attempt < 15; attempt++)); do
    restarts="$("${DOCKER_CMD[@]}" inspect --format '{{.RestartCount}}' "$CONTAINER_NAME" 2>/dev/null)" || return 1
    [[ "$restarts" == "0" ]] || return 1
    if container_running && gateway_runtime_ready "$listener_ip" "$listener_port"; then
      sleep 1
      [[ "$("${DOCKER_CMD[@]}" inspect --format '{{.RestartCount}}' "$CONTAINER_NAME" 2>/dev/null)" == "0" ]] \
        && container_running && gateway_runtime_ready "$listener_ip" "$listener_port" && return 0
    fi
    sleep 1
  done
  return 1
}

cmd_build() {
  local -a args=("$@")
  confirm_action "Build the pinned Caddy image locally? This can consume significant CPU, memory, bandwidth, and disk." "${args[@]}"
  prepare_docker
  validate_config
  gateway_snapshot
  local revision=unknown
  if git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    revision="$(git -C "$REPO_ROOT" rev-parse HEAD)" || die "Could not read gateway build revision"
    if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then revision+="-dirty"; fi
  else
    warn "Git revision unavailable; gateway build revision will be unknown"
  fi
  run_compose build --build-arg "GATEWAY_BUILD_REVISION=$revision" "$SERVICE_NAME"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then
    run_compose build audit-collector
  fi
  say "Image built locally. The running service was not started or restarted."
}

prepare_audit_directories() {
  local root="$APP_GATEWAY_DIR/audit-private" path mode
  for path in "$root" "$root/socket" "$root/data"; do
    case "$path" in */socket) mode=710 ;; *) mode=700 ;; esac
    if [[ ! -e "$path" && ! -L "$path" ]]; then
      [[ "$(id -u)" == "${CFG[APP_GATEWAY_AUDIT_UID]}" && "$(id -g)" == "${CFG[APP_GATEWAY_AUDIT_GID]}" ]] \
        || die "Create audit directories by running deploy as the configured audit UID and GID"
      mkdir -m "$mode" "$path"
    fi
    [[ -d "$path" && ! -L "$path" && "$(stat -c '%u:%g:%a' "$path")" == \
      "${CFG[APP_GATEWAY_AUDIT_UID]}:${CFG[APP_GATEWAY_AUDIT_GID]}:$mode" ]] \
      || die "Unsafe audit directory ownership or permissions: $path"
  done
}

cmd_deploy() {
  validate_config
  local -a args=("$@")
  confirm_action "Deploy the isolated gateway for ${CFG[APP_GATEWAY_SITE_CODE]} as UID 0 with only NET_BIND_SERVICE?" "${args[@]}"
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" ]] || die "Gateway is disabled; explicitly run enable-gateway first"
  [[ -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] || die "No application hostnames are enabled"
  prepare_docker
  image_exists || die "Gateway image is not built; run app-gateway build explicitly first"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then
    prepare_audit_directories
  fi
  preflight || die "Preflight failed; no gateway deployment was attempted"
  local candidate
  candidate="$(new_candidate)"
  TEMP_CANDIDATE="$candidate"
  run_caddy_validation "$candidate"
  check_local_listener_address
  gateway_port_available || die "Listener port is occupied or could not be inspected; no existing service was changed"
  gateway_snapshot
  mkdir -p "$GENERATED_DIR"
  mv "$candidate" "$GENERATED_CADDYFILE"
  TEMP_CANDIDATE=""
  chmod 644 "$GENERATED_CADDYFILE"
  rm -f "$GENERATED_DIR/active.sha256"
  if [[ "${CFG[APP_GATEWAY_AUDIT_ENABLED]}" == true ]]; then
    if ! run_compose up -d --no-deps --no-build audit-collector; then
      warn "Connection log collector could not start; gateway traffic will remain available but events may be lost."
    fi
  fi
  if ! run_compose up -d --no-deps --no-build --force-recreate "$SERVICE_NAME" \
    || ! wait_gateway_ready "${CFG[APP_GATEWAY_LISTEN_IP]}" "${CFG[APP_GATEWAY_LISTEN_PORT]}"; then
    warn "Gateway activation failed or did not become ready; recent gateway logs follow."
    run_compose logs --tail 50 "$SERVICE_NAME" >&2 || warn "Could not read gateway logs."
    if ! run_compose stop "$SERVICE_NAME"; then
      warn "Could not stop the failed gateway container; stop it manually."
    fi
    die "Gateway deployment failed. Gateway-only snapshot: $SNAPSHOT_DIR"
  fi
  sha256sum "$GENERATED_CADDYFILE" | cut -d ' ' -f 1 > "$GENERATED_DIR/active.sha256"
  chmod 600 "$GENERATED_DIR/active.sha256"
  say "Gateway is ready at ${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]} in Compose project $PROJECT_NAME."
}

cmd_restart() {
  local -a args=("$@")
  confirm_action "Restart only the Internal Apps Gateway?" "${args[@]}"
  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" ]] || die "Gateway is disabled in desired configuration"
  prepare_docker
  run_compose restart "$SERVICE_NAME"
}

cmd_stop() {
  local -a args=("$@")
  confirm_action "Stop only the Internal Apps Gateway?" "${args[@]}"
  prepare_docker
  run_compose stop "$SERVICE_NAME"
}

cmd_remove() {
  local -a args=("$@")
  confirm_action "Remove only the gateway container, preserving its image and configuration?" "${args[@]}"
  prepare_docker
  run_compose rm --force --stop "$SERVICE_NAME"
}

cmd_status() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    say "Internal Apps Gateway: Not configured"
    return
  fi
  validate_config
  say "Desired state: ${CFG[APP_GATEWAY_ENABLED]} (${CFG[APP_GATEWAY_SITE_CODE]})"
  say "Listener: ${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}"
  say "Fixed upstream: ${CFG[APP_GATEWAY_UPSTREAM_IP]}:${CFG[APP_GATEWAY_UPSTREAM_PORT]}"
  say "Enabled hostnames: ${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]:-(none)}"
  if command_exists systemctl; then
    say "NetBird service: $(systemctl is-active netbird 2>/dev/null || echo unknown)"
  fi
  if command_exists ip; then
    say "Upstream route: $(ip route get "$UPSTREAM_IP" 2>/dev/null || echo unavailable)"
  fi
  if tcp_probe "$UPSTREAM_IP" 443; then
    say "Upstream TCP/443: reachable"
  else
    say "Upstream TCP/443: unavailable"
  fi
  if ! command_exists docker; then
    say "Container state: unknown (Docker CLI unavailable)"
    return 0
  fi
  if ! try_prepare_docker; then
    say "Container state: unknown (Docker daemon unavailable)"
    return 0
  fi
  local status image image_id active_hash desired_hash candidate runtime_info restart_count process_status listener listener_ip listener_port
  status="$("${DOCKER_CMD[@]}" inspect --format '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || true)"
  [[ -n "$status" ]] || status="not created"
  say "Container state: $status"
  if [[ "$status" != "not created" ]]; then
    runtime_info="$("${DOCKER_CMD[@]}" inspect --format 'user={{.Config.User}} cap-add={{json .HostConfig.CapAdd}} cap-drop={{json .HostConfig.CapDrop}} security={{json .HostConfig.SecurityOpt}}' "$CONTAINER_NAME")" \
      || die "Could not inspect gateway runtime security configuration"
    restart_count="$("${DOCKER_CMD[@]}" inspect --format '{{.RestartCount}}' "$CONTAINER_NAME")" \
      || die "Could not inspect gateway restart count"
    say "Runtime configuration: $runtime_info"
    say "Restart count: $restart_count"
    if [[ "$status" == "running" ]]; then
      process_status="$("${DOCKER_CMD[@]}" exec "$CONTAINER_NAME" cat /proc/1/status)" \
        || die "Could not inspect Caddy process capabilities"
      printf '%s\n' "$process_status" | grep -E '^(Uid|CapInh|CapPrm|CapEff|CapBnd|CapAmb|NoNewPrivs):'
      if [[ -f "$GENERATED_CADDYFILE" ]]; then
        listener="$(awk '$1 ~ /^tcp\// && $2 == "{" { sub(/^tcp\//, "", $1); print $1 }' "$GENERATED_CADDYFILE")"
        listener_ip="${listener%:*}"
        listener_port="${listener##*:}"
        if ipv4_valid "$listener_ip" && port_valid "$listener_port" \
          && gateway_owns_listener "$listener_ip" "$listener_port"; then
          say "Active Caddy listener: $listener"
        else
          say "Active Caddy listener: not observed"
        fi
      fi
      if gateway_runtime_ready "${CFG[APP_GATEWAY_LISTEN_IP]}" "${CFG[APP_GATEWAY_LISTEN_PORT]}"; then
        say "Desired listener readiness: ready"
      else
        say "Desired listener readiness: not ready (listener may differ from desired configuration)"
      fi
    else
      say "Desired listener readiness: not ready"
      say "Recent gateway logs:"
      run_compose logs --tail 10 "$SERVICE_NAME" || warn "Could not read gateway logs."
    fi
  fi
  if [[ "$status" == "running" && -f "$GENERATED_CADDYFILE" \
    && -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]]; then
    active_hash="$(cat "$GENERATED_DIR/active.sha256" 2>/dev/null || true)"
    local generated_hash
    generated_hash="$(sha256sum "$GENERATED_CADDYFILE" | cut -d ' ' -f 1)"
    desired_hash=""
    candidate="$(new_candidate)"
    TEMP_CANDIDATE="$candidate"
    desired_hash="$(sha256sum "$candidate" | cut -d ' ' -f 1)"
    rm -f "$candidate"
    TEMP_CANDIDATE=""
    if [[ -n "$active_hash" && "$active_hash" == "$desired_hash" && "$active_hash" == "$generated_hash" ]]; then
      say "Active configuration: matches current desired configuration"
    else
      say "Active configuration: pending explicit apply"
    fi
    image="$("${DOCKER_CMD[@]}" inspect --format '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    say "Container image: ${image:-unknown}"
    say "Caddy version: $("${DOCKER_CMD[@]}" exec "$CONTAINER_NAME" caddy version 2>/dev/null || echo unknown)"
    image_id="$("${DOCKER_CMD[@]}" inspect --format '{{.Image}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    say "caddy-l4 revision: $("${DOCKER_CMD[@]}" image inspect --format '{{index .Config.Labels "com.bloomingcolor.caddy-l4.revision"}}' \
      "$image_id" 2>/dev/null || echo unknown)"
  elif [[ "$status" == "running" ]]; then
    say "Active configuration: pending explicit apply"
  elif [[ "${CFG[APP_GATEWAY_ENABLED]}" == "false" ]]; then
    say "Active configuration: gateway disabled in desired configuration"
  fi
}

cmd_quick_status() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    say "Internal Apps Gateway: Not configured"
    return
  fi
  if ! (validate_config >/dev/null 2>&1); then
    say "Internal Apps Gateway: Configuration invalid; run app-gateway validate for details"
    return
  fi
  load_config
  if [[ "${CFG[APP_GATEWAY_ENABLED]}" == "false" ]]; then
    say "Internal Apps Gateway: Disabled"
    return
  fi
  if ! command_exists docker; then
    say "Internal Apps Gateway: Enabled; container state unknown (Docker unavailable)"
    return
  fi
  if ! prepare_docker >/dev/null 2>&1; then
    say "Internal Apps Gateway: Enabled; container state unknown (Docker unavailable)"
    return
  fi
  local status
  status="$("${DOCKER_CMD[@]}" inspect --format '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || true)"
  say "Internal Apps Gateway: Enabled; container ${status:-not created}"
}

application_probe_path() {
  case "$1" in
    robin.internal-apps.aws.internal.bloomingcolor.com|\
      robin-test.internal-apps.aws.internal.bloomingcolor.com) printf '/ask' ;;
    *) printf '/' ;;
  esac
}

cmd_test() {
  validate_config
  [[ "${CFG[APP_GATEWAY_ENABLED]}" == "true" ]] || die "Gateway is disabled in desired configuration"
  [[ -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] || die "No application hostnames are enabled"
  prepare_docker
  container_running || die "Gateway container is not running"
  command_exists curl || die "curl is required for TLS validation"
  command_exists openssl || die "openssl is required for negative SNI tests"
  command_exists timeout || die "timeout is required for bounded negative tests"
  local hostname status output path
  local -a hostnames=()
  IFS=',' read -r -a hostnames <<< "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}"
  for hostname in "${hostnames[@]}"; do
    path="$(application_probe_path "$hostname")"
    if status="$(curl --silent --show-error --connect-timeout 5 --max-time 20 \
      --connect-to "$hostname:443:${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" \
      --output /dev/null --write-out '%{http_code}' "https://$hostname$path")"; then
      say "PASS: TLS certificate and hostname verified for $hostname$path (HTTP $status)."
    else
      die "TLS/application probe failed for $hostname"
    fi
  done
  local plaintext_output
  plaintext_output="$(timeout 5 bash -c \
    'exec 3<>/dev/tcp/$1/$2; printf "GET / HTTP/1.0\r\n\r\n" >&3; IFS= read -r -t 2 -u 3 line || true; printf "%s" "$line"' \
    _ "${CFG[APP_GATEWAY_LISTEN_IP]}" "${CFG[APP_GATEWAY_LISTEN_PORT]}" 2>/dev/null || true)"
  [[ -z "$plaintext_output" ]] || die "Plaintext HTTP received a response from the TLS-only listener"
  say "PASS: plaintext HTTP did not receive an application response."
  for hostname in unauthorized.example.invalid ""; do
    if [[ -n "$hostname" ]]; then
      output="$(timeout 8 openssl s_client -connect "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" \
        -servername "$hostname" -brief </dev/null 2>&1 || true)"
    else
      output="$(timeout 8 openssl s_client -connect "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" \
        -noservername -brief </dev/null 2>&1 || true)"
    fi
    if grep -qE 'CONNECTION ESTABLISHED|Protocol version:' <<< "$output"; then
      die "Unapproved or missing SNI received a certificate; fail-closed behavior is broken"
    fi
    say "PASS: ${hostname:-missing SNI} did not complete a TLS handshake."
  done
}

collect_state() {
  local upstream_route ids id output
  declare -gA STATE=()
  STATE[HOSTNAME]="$(hostname)"
  STATE[ADDRESSES]="$(ip -o addr show scope global | sort)"
  STATE[DEFAULT_ROUTES]="$(ip -4 route show default | sort)"
  STATE[RULES]="$(ip -4 rule show | sort)"
  if command_exists resolvectl; then
    STATE[DNS]="$(resolvectl dns; resolvectl domain)"
  else
    STATE[DNS]="$(cat /etc/resolv.conf)"
  fi
  STATE[NETBIRD_ACTIVE]="$(systemctl is-active netbird 2>/dev/null || true)"
  STATE[NETBIRD_STATUS]="$(netbird status --detail 2>&1 || true)"
  upstream_route="$(ip route get "$UPSTREAM_IP" 2>&1 || true)"
  STATE[UPSTREAM_ROUTE]="$upstream_route"
  STATE[LISTENERS]="$(ss -H -lnt 2>&1 | sort)"
  STATE[FIREWALL]="$(ufw status verbose 2>&1 || true)"
  STATE[NETWORKS]="$("${DOCKER_CMD[@]}" network ls --no-trunc --format '{{.ID}} {{.Name}}' 2>&1 | sort)"
  ids="$("${DOCKER_CMD[@]}" ps -aq --no-trunc 2>&1 || true)"
  STATE[CONTAINERS]=""
  if [[ -n "$ids" ]]; then
    local -a container_ids=()
    mapfile -t container_ids <<< "$ids"
    output="$("${DOCKER_CMD[@]}" inspect --format '{{.Id}}|{{.Name}}|{{.RestartCount}}|{{.State.StartedAt}}' "${container_ids[@]}" 2>&1)"
    STATE[CONTAINERS]="$(grep -v "|/${CONTAINER_NAME}|" <<< "$output" | sort || true)"
  fi
  STATE[RESOURCES]="$(free -b; df -Pk "$REPO_ROOT")"
}

encode_state() {
  local key
  for key in HOSTNAME ADDRESSES DEFAULT_ROUTES RULES DNS NETBIRD_ACTIVE UPSTREAM_ROUTE LISTENERS FIREWALL NETWORKS CONTAINERS RESOURCES; do
    printf '%s=' "$key"
    printf '%s' "${STATE[$key]}" | base64 -w 0
    printf '\n'
  done
}

write_baseline_log() {
  local logfile="$1" key
  {
    printf 'Internal Apps Gateway infrastructure baseline\nCaptured: %s\nHost: %s\n' "$(date -Is)" "$(hostname)"
    for key in ADDRESSES DEFAULT_ROUTES RULES DNS NETBIRD_ACTIVE NETBIRD_STATUS UPSTREAM_ROUTE LISTENERS FIREWALL NETWORKS CONTAINERS RESOURCES; do
      printf '\n--- %s ---\n%s\n' "$key" "${STATE[$key]}"
    done
  } > "$logfile"
  chmod 600 "$logfile"
}

cmd_baseline() {
  validate_config
  prepare_docker
  for tool in ip ss systemctl netbird ufw free df base64; do
    command_exists "$tool" || warn "Optional baseline utility unavailable: $tool"
  done
  command_exists ip && command_exists ss || die "ip and ss are required to capture a baseline"
  mkdir -p "$DIAGNOSTICS_DIR"
  umask 077
  local stamp base
  stamp="$(date '+%Y%m%d-%H%M%S')"
  base="$DIAGNOSTICS_DIR/app-gateway-baseline-$stamp"
  collect_state
  write_baseline_log "$base.log"
  encode_state > "$base.state"
  chmod 600 "$base.state"
  say "Baseline saved with mode 600: $base.log"
  say "Comparison state saved with mode 600: $base.state"
}

state_value() {
  local statefile="$1" key="$2" encoded
  encoded="$(grep -m1 "^${key}=" "$statefile" | cut -d '=' -f 2-)" || return 1
  printf '%s' "$encoded" | base64 -d
}

latest_baseline() {
  local candidate
  candidate="$(printf '%s\n' "$DIAGNOSTICS_DIR"/app-gateway-baseline-*.state | grep -v '\*' | sort -r | head -n 1)"
  [[ -n "$candidate" && -f "$candidate" ]] || return 1
  printf '%s' "$candidate"
}

cmd_verify() {
  local baseline="${1:-}"
  validate_config
  prepare_docker
  if [[ -z "$baseline" ]]; then baseline="$(latest_baseline)" || die "No saved baseline; run app-gateway baseline first"; fi
  [[ -f "$baseline" ]] || die "Baseline state file not found: $baseline"
  mkdir -p "$DIAGNOSTICS_DIR"
  umask 077
  local stamp logfile failed=0 key before after before_listeners after_listeners
  stamp="$(date '+%Y%m%d-%H%M%S')"
  logfile="$DIAGNOSTICS_DIR/app-gateway-verification-$stamp.log"
  collect_state
  encode_state > "$logfile.state"
  chmod 600 "$logfile.state"
  {
    printf 'Internal Apps Gateway continuity verification\nCaptured: %s\nBaseline: %s\n' "$(date -Is)" "$baseline"
    for key in HOSTNAME ADDRESSES DEFAULT_ROUTES RULES DNS NETBIRD_ACTIVE UPSTREAM_ROUTE FIREWALL NETWORKS CONTAINERS; do
      before="$(state_value "$baseline" "$key" 2>/dev/null || true)"
      after="${STATE[$key]}"
      if [[ "$before" == "$after" ]]; then
        printf 'PASS: %s unchanged\n' "$key"
      else
        printf 'FAIL: %s changed; review baseline and current state\n' "$key"
        ((failed += 1))
      fi
    done
    before_listeners="$(state_value "$baseline" LISTENERS 2>/dev/null || true)"
    after_listeners="$(printf '%s\n' "${STATE[LISTENERS]}" | grep -Fv "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" || true)"
    before_listeners="$(printf '%s\n' "$before_listeners" | grep -Fv "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}" || true)"
    if [[ "$before_listeners" == "$after_listeners" ]]; then
      printf 'PASS: no unexpected listening sockets were introduced\n'
    else
      printf 'FAIL: listening sockets changed beyond the configured gateway listener\n'
      ((failed += 1))
    fi
    if container_running && ss -H -lnt "sport = :${CFG[APP_GATEWAY_LISTEN_PORT]}" 2>/dev/null \
      | grep -Fq "${CFG[APP_GATEWAY_LISTEN_IP]}:${CFG[APP_GATEWAY_LISTEN_PORT]}"; then
      printf 'PASS: intended gateway listener is active\n'
    else
      printf 'FAIL: intended gateway listener is not active\n'
      ((failed += 1))
    fi
    printf 'WARN: compare the captured NetBird peer details manually; peer identifiers are recorded but are not parsed across CLI versions.\n'
    if [[ -n "${CFG[APP_GATEWAY_ENABLED_HOSTNAMES]}" ]] && command_exists curl; then
      printf 'INFO: Run app-gateway test for verified application TLS and SNI rejection.\n'
    fi
    printf '\nDetailed current state is in %s.state\n' "$logfile"
  } > "$logfile"
  cat "$logfile"
  chmod 600 "$logfile"
  ((failed == 0)) || return 1
}

cmd_rollback() {
  local snapshot="${1:-}"
  local -a args=()
  if [[ "$snapshot" == "--yes" ]]; then
    snapshot=""
    args=(--yes)
  else
    shift || true
    [[ "$#" -eq 0 ]] || { [[ "$1" == "--yes" ]] && args=(--yes) || die "Unknown rollback option: $1"; }
  fi
  if [[ -z "$snapshot" ]]; then
    snapshot="$(printf '%s\n' "$BACKUP_DIR"/prechange-* | grep -v '\*' | sort -r | head -n 1)"
  fi
  [[ -n "$snapshot" && -d "$snapshot" && "$snapshot" == "$BACKUP_DIR"/prechange-* ]] \
    || die "No valid gateway snapshot found"
  confirm_action "Restore gateway-only snapshot $snapshot?" "${args[@]}"
  prepare_docker
  restore_snapshot "$snapshot"
}

cmd_logs() {
  prepare_docker
  if [[ "${1:-}" == "--follow" ]]; then
    run_compose logs --tail 200 --follow "$SERVICE_NAME"
  else
    [[ $# -eq 0 ]] || die "Usage: logs [--follow]"
    run_compose logs --tail 200 "$SERVICE_NAME"
  fi
}

cmd_audit_logs() {
  local -a options=(--tail 200)
  if [[ $# -gt 0 ]]; then
    [[ $# -eq 1 && "$1" == "--follow" ]] || die "Usage: audit-logs [--follow]"
    options+=(--follow)
  fi
  validate_config
  [[ "${CFG[APP_GATEWAY_AUDIT_UID]}" =~ ^[1-9][0-9]{0,8}$ && "${CFG[APP_GATEWAY_AUDIT_GID]}" =~ ^[1-9][0-9]{0,8}$ ]] \
    || die "Audit UID and GID must be configured to inspect collector logs"
  prepare_docker
  CFG[APP_GATEWAY_AUDIT_ENABLED]=true
  run_compose logs "${options[@]}" audit-collector
}

menu() {
  [[ -t 0 ]] || die "Interactive menu requires a terminal"
  local choice site current_year
  local EDGE_NODE_ACTION_TITLE=""
  local -a action_lines=()
  action_lines+=("$(ui_menu_item 1 "Status")")
  action_lines+=("$(ui_menu_item 2 "Initialize site configuration")")
  action_lines+=("$(ui_menu_item 3 "Application catalog")")
  action_lines+=("$(ui_menu_item 4 "List enabled applications")")
  action_lines+=("$(ui_menu_item 5 "Enable application")")
  action_lines+=("$(ui_menu_item 6 "Disable application")")
  action_lines+=("$(ui_menu_item 7 "Validate configuration")")
  action_lines+=("$(ui_menu_item 8 "Preflight")")
  action_lines+=("$(ui_menu_item 9 "Capture infrastructure baseline")")
  action_lines+=("$(ui_menu_item 10 "Build pinned image")")
  action_lines+=("$(ui_menu_item 11 "Deploy/apply configuration")")
  action_lines+=("$(ui_menu_item 12 "Stop gateway")")
  action_lines+=("$(ui_menu_item 13 "Restart gateway")")
  action_lines+=("$(ui_menu_item 14 "View logs")")
  action_lines+=("$(ui_menu_item 15 "Test TLS/SNI behavior")")
  action_lines+=("$(ui_menu_item 16 "Verify infrastructure continuity")")
  action_lines+=("$(ui_menu_item 17 "Roll back gateway")")
  action_lines+=("$(ui_menu_item 18 "Remove gateway container")")
  action_lines+=("$(ui_menu_item 19 "Allow gateway ports (443/8443) on LAN")")
  action_lines+=("$(ui_menu_item 20 "Gateway monitoring dashboard")")
  action_lines+=("")
  action_lines+=("$(ui_menu_item e "Enable gateway in configuration")")
  action_lines+=("$(ui_menu_item d "Disable gateway in configuration")")
  while true; do
    EDGE_NODE_ACTION_TITLE=""
    ui_clear
    current_year="$(date +%Y)"
    ui_panel_with_corner "BloomingEdge Node Operations" \
      "Beta Version ${current_year} - Blooming Color, Inc" "bright_magenta" \
      "Operations Console • Internal Apps Gateway" \
      "Manage the isolated gateway (project: ${PROJECT_NAME}; config: $([[ -f "$CONFIG_FILE" ]] && echo initialized || echo not initialized))."
    ui_panel "Gateway Actions" "bright_magenta" "${action_lines[@]}"
    ui_panel "Navigation" "bright_magenta" \
      "b) Back to main menu    q) Quit"
    read -r -p "Select action > " choice
    case "$choice" in
      1) ui_action_header "Gateway: Status"; cmd_status ;;
      2) ui_action_header "Gateway: Initialize Site Configuration"; read -r -p "Site code (LOU/LOM) > " site; cmd_init --site "$site" ;;
      3) ui_action_header "Gateway: Application Catalog"; list_catalog ;;
      4) ui_action_header "Gateway: List Enabled Applications"; list_enabled ;;
      5)
        ui_action_header "Gateway: Enable Application"
        menu_change_hostname enable
        ;;
      6) ui_action_header "Gateway: Disable Application"; menu_change_hostname disable ;;
      7) ui_action_header "Gateway: Validate Configuration"; cmd_validate ;;
      8) ui_action_header "Gateway: Preflight"; cmd_preflight ;;
      9) ui_action_header "Gateway: Capture Infrastructure Baseline"; cmd_baseline ;;
      10) ui_action_header "Gateway: Build Pinned Image"; cmd_build ;;
      11) ui_action_header "Gateway: Deploy/Apply Configuration"; cmd_deploy ;;
      12) ui_action_header "Gateway: Stop"; cmd_stop ;;
      13) ui_action_header "Gateway: Restart"; cmd_restart ;;
      14) ui_action_header "Gateway: View Logs"; cmd_logs ;;
      15) ui_action_header "Gateway: Test TLS/SNI Behavior"; cmd_test ;;
      16) ui_action_header "Gateway: Verify Infrastructure Continuity"; cmd_verify ;;
      17) ui_action_header "Gateway: Roll Back"; cmd_rollback ;;
      18) ui_action_header "Gateway: Remove Container"; cmd_remove ;;
      19) ui_action_header "Gateway: Allow Ports on LAN"; cmd_allow_gateway_ports ;;
      20) bash "$SCRIPT_DIR/app-gateway-dashboard-ops.sh" menu || warn "Dashboard menu exited with an error." ;;
      e) ui_action_header "Gateway: Enable in Configuration"; cmd_gateway_enable ;;
      d) ui_action_header "Gateway: Disable in Configuration"; cmd_gateway_disable ;;
      b|B) return 0 ;;
      q|Q) exit 0 ;;
      *) warn "Unknown selection" ;;
    esac
    read -r -p "Press Enter to continue..." _
  done
}

main() {
  local command="${1:-help}"
  shift || true
  case "$command" in
    init) cmd_init "$@" ;;
    catalog) list_catalog ;;
    enabled) list_enabled ;;
    enable) cmd_enable_hostname "$@" ;;
    disable) cmd_disable_hostname "$@" ;;
    enable-gateway) cmd_gateway_enable "$@" ;;
    disable-gateway) cmd_gateway_disable "$@" ;;
    set-port) cmd_set_port "$@" ;;
    enable-audit) cmd_enable_audit "$@" ;;
    allow-ports) cmd_allow_gateway_ports "$@" ;;
    render) cmd_render ;;
    validate) cmd_validate ;;
    status) cmd_status ;;
    quick-status) cmd_quick_status ;;
    preflight) cmd_preflight ;;
    baseline) cmd_baseline ;;
    verify) cmd_verify "$@" ;;
    build) cmd_build "$@" ;;
    deploy|apply|start) cmd_deploy "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_restart "$@" ;;
    remove) cmd_remove "$@" ;;
    logs) cmd_logs "$@" ;;
    audit-logs) cmd_audit_logs "$@" ;;
    test) cmd_test ;;
    rollback) cmd_rollback "$@" ;;
    menu) menu ;;
    help|-h|--help) usage ;;
    *) usage >&2; die "Unknown command: $command" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
