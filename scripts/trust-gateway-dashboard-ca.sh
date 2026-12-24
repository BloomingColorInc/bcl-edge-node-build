#!/usr/bin/env bash
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ $# -eq 1 ]] || die "Usage: bash scripts/trust-gateway-dashboard-ca.sh /path/to/root.crt"
[[ -t 0 ]] || die "CA trust installation requires an interactive terminal"
[[ "$EUID" != 0 ]] || die "Run as the workstation user, not root"
[[ -r "$1" && -f "$1" ]] || die "Cannot read the CA certificate"
for command in openssl certutil sudo update-ca-certificates realpath; do
  command -v "$command" >/dev/null 2>&1 || die "Missing $command; install the required workstation tools first"
done

cert="$(mktemp "${TMPDIR:-/tmp}/gateway-dashboard-ca.XXXXXXXX")"
trap 'rm -f -- "$cert"' EXIT
openssl x509 -in "$1" -out "$cert" || die "Invalid CA certificate"
openssl x509 -in "$cert" -noout -ext basicConstraints | grep -q 'CA:TRUE' || die "Certificate is not a CA"
openssl verify -check_ss_sig -CAfile "$cert" "$cert" >/dev/null || die "CA certificate is not a valid self-signed root"
fingerprint="$(openssl x509 -in "$cert" -noout -fingerprint -sha256)"
actual="${fingerprint#*=}"
actual="${actual//:/}"
printf '%s\n' "$fingerprint"
printf '%s\n' "Obtain the expected SHA-256 fingerprint independently from the gateway operator."
read -r -p "Enter the expected SHA-256 fingerprint: " expected
expected="${expected//:/}"
expected="${expected^^}"
[[ "$expected" =~ ^[0-9A-F]{64}$ && "$expected" == "$actual" ]] || die "Fingerprint does not match; no trust was installed"
printf '%s\n' "This CA can issue certificates trusted by this workstation, not just for the dashboard."
read -r -p "Install this CA in the system and Chromium trust stores? [y/N] " answer
[[ "$answer" == y || "$answer" == Y ]] || die "Cancelled; no trust was installed"

name="gateway-dashboard-${actual}"
sudo -A install -m 0644 "$cert" "/usr/local/share/ca-certificates/$name.crt" || die "System CA installation failed"
sudo -A update-ca-certificates || die "System CA update failed; the certificate file may already be installed"

declare -A seen=()
databases=("$HOME/.pki/nssdb")
if [[ -d "$HOME/snap/chromium" ]]; then
  for directory in "$HOME/snap/chromium/"*/; do
    [[ -d "$directory" ]] || continue
    databases+=("$directory.pki/nssdb")
  done
fi
for database in "${databases[@]}"; do
  mkdir -p -- "$database"
  database="$(realpath "$database")"
  [[ -z "${seen[$database]:-}" ]] || continue
  seen["$database"]=1
  if [[ ! -f "$database/cert9.db" ]]; then
    certutil -f /dev/null -d "sql:$database" -N --empty-password \
      || die "Cannot initialize NSS database $database; system trust was already modified"
  fi
  if certutil -f /dev/null -d "sql:$database" -L -n "$name" >/dev/null 2>&1; then
    certutil -f /dev/null -d "sql:$database" -M -n "$name" -t 'CT,,' \
      || die "Cannot update NSS trust in $database; system trust was already modified"
  else
    certutil -f /dev/null -d "sql:$database" -A -n "$name" -t 'CT,,' -i "$cert" \
      || die "Cannot import into NSS database $database; system trust was already modified"
  fi
  printf 'Installed CA in %s\n' "$database"
done
printf '%s\n' "Restart Chromium completely, then verify HTTPS using the dashboard hostname."
