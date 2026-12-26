#!/usr/bin/env python3
"""Interactively manage dashboard health-check overrides."""

import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / "app-gateway/dashboard.env"
GATEWAY = ROOT / "app-gateway/gateway.env"
PRIVATE = ROOT / "app-gateway/dashboard-private"
KEY = "DASHBOARD_HEALTH_CHECKS_JSON"

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("gateway_dashboard", ROOT / "app-gateway/dashboard/server.py")
dashboard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dashboard)


def assignment(text, key):
    matches = []
    for index, line in enumerate(text.splitlines(keepends=True)):
        match = re.match(r"^\s*(export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*?)(?:\r?\n)?$", line)
        if match and match.group(2) == key:
            if match.group(1):
                raise ValueError(f"Unsupported export syntax for {key}")
            matches.append((index, match.group(3).strip()))
    if len(matches) > 1:
        raise ValueError(f"Duplicate {key} entries")
    return matches[0] if matches else (None, "")


def dotenv_json(raw):
    if not raw:
        return "{}"
    if raw.startswith("'"):
        chars = []
        index = 1
        while index < len(raw):
            if raw[index:index + 2] == "\\'":
                chars.append("'")
                index += 2
            elif raw[index] == "'":
                trailing = raw[index + 1:].strip()
                if trailing and not trailing.startswith("#"):
                    raise ValueError(f"Invalid quoted {KEY} value")
                return "".join(chars)
            else:
                chars.append(raw[index])
                index += 1
        raise ValueError(f"Unterminated quoted {KEY} value")
    if "$" in raw:
        raise ValueError(f"Interpolated {KEY} values are not supported; use a single-quoted literal")
    if raw.startswith('"'):
        if any(match.group(1) not in '"\\nrt' for match in re.finditer(r"\\(.)", raw)):
            raise ValueError(f"Unsupported double-quoted escape in {KEY}")
        try:
            value = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise ValueError(f"Invalid double-quoted {KEY} value") from exc
        if not isinstance(value, str):
            raise ValueError(f"Invalid double-quoted {KEY} value")
        return value
    return raw


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result


def validate(overrides, enabled):
    for hostname in overrides:
        dashboard.enabled_hostnames(hostname)
    names = list(dict.fromkeys([*enabled, *overrides]))
    dashboard.HealthChecks("127.0.0.1", 443, names, overrides=json.dumps(overrides))


def load():
    for path in (CONFIG, GATEWAY):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"Expected a regular, non-symlink file: {path}")
    info = PRIVATE.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError("Dashboard private directory must be owned by this user, mode 700, and not a symlink")
    if CONFIG.stat().st_uid != os.geteuid():
        raise ValueError("Dashboard configuration must be owned by this user")
    original = CONFIG.read_bytes()
    gateway_original = GATEWAY.read_bytes()
    text = original.decode("utf-8")
    gateway_text = gateway_original.decode("utf-8")
    gateway_index, hostnames = assignment(gateway_text, "APP_GATEWAY_ENABLED_HOSTNAMES")
    if gateway_index is None:
        raise ValueError("Gateway configuration is missing APP_GATEWAY_ENABLED_HOSTNAMES")
    enabled = dashboard.enabled_hostnames(hostnames)
    index, raw = assignment(text, KEY)
    overrides = json.loads(dotenv_json(raw), object_pairs_hook=unique_object)
    if not isinstance(overrides, dict):
        raise ValueError(f"{KEY} must contain a JSON object")
    validate(overrides, enabled)
    return original, gateway_original, text, index, enabled, overrides


def save(original, gateway_original, text, index, overrides):
    if CONFIG.read_bytes() != original or GATEWAY.read_bytes() != gateway_original:
        raise ValueError("Configuration changed while editing; no changes saved. Reopen the editor.")
    value = json.dumps(overrides, ensure_ascii=True, separators=(",", ":"))
    value = value.replace("'", "\\u0027").replace("$", "\\u0024")
    lines = text.splitlines(keepends=True)
    replacement = f"{KEY}='{value}'\n"
    if index is None:
        if lines and not lines[-1].endswith(("\n", "\r")):
            lines[-1] += "\n"
        lines.append(replacement)
    else:
        lines[index] = replacement
    backup_fd, backup_name = tempfile.mkstemp(prefix="dashboard.env.health-backup.", dir=PRIVATE)
    with os.fdopen(backup_fd, "wb") as file:
        file.write(original)
        file.flush()
        os.fsync(file.fileno())
    temporary_fd, temporary_name = tempfile.mkstemp(prefix=".dashboard.env.health.", dir=CONFIG.parent)
    try:
        with os.fdopen(temporary_fd, "w", encoding="utf-8") as file:
            file.writelines(lines)
            file.flush()
            os.fsync(file.fileno())
        if CONFIG.read_bytes() != original or GATEWAY.read_bytes() != gateway_original:
            raise ValueError("Configuration changed while editing; no changes saved. Reopen the editor.")
        os.replace(temporary_name, CONFIG)
    finally:
        if os.path.exists(temporary_name):
            os.unlink(temporary_name)
    print(f"Saved health-check settings. Previous configuration backup: {backup_name}")


def edit_app(hostname, overrides, enabled):
    current = dict(overrides.get(hostname, {}))
    print(f"\n{hostname}")
    print("1) Set probe path   2) Set expected HTTP statuses   3) Reset app overrides   0) Back")
    action = input("Select action > ").strip()
    if action == "0":
        return
    if action == "3":
        overrides.pop(hostname, None)
        return
    if hostname not in enabled:
        print("This app is not enabled; reset its overrides before saving.")
        return
    if action == "1":
        value = input(f"GET path [{current.get('path', '/')}]; Enter keeps current > ")
        if not value:
            return
        if value == "/":
            current.pop("path", None)
        else:
            current["path"] = value
    elif action == "2":
        value = input("Expected HTTP codes, comma-separated; 'default' resets, Enter keeps > ").strip()
        if not value:
            return
        if value.lower() == "default":
            current.pop("statuses", None)
        elif re.fullmatch(r"[0-9]{3}(?:\s*,\s*[0-9]{3})*", value):
            current["statuses"] = [int(code.strip()) for code in value.split(",")]
        else:
            print("Invalid statuses. Enter exact HTTP codes, such as 200,204, or 'default'.")
            return
    else:
        print("Invalid action; no changes made.")
        return
    candidate = dict(overrides)
    if current:
        candidate[hostname] = current
    else:
        candidate.pop(hostname, None)
    try:
        validate(candidate, enabled)
    except ValueError as exc:
        print(f"Invalid settings: {exc}")
        return
    overrides.clear()
    overrides.update(candidate)


def main():
    if not sys.stdin.isatty():
        raise ValueError("Health-check configuration requires an interactive terminal")
    original, gateway_original, text, index, enabled, overrides = load()
    initial = json.dumps(overrides, sort_keys=True)
    print("Editing desired gateway hostnames; changes do not enable probes or deploy services.")
    print("Select apps by number. Probe paths must be safe GET paths; no query or fragment.")
    print("Default reachable statuses: 2xx, 3xx, 401 and 403; redirects are not followed.")
    while True:
        orphans = sorted(set(overrides) - set(enabled))
        names = enabled + orphans
        if not names and json.dumps(overrides, sort_keys=True) == initial:
            print("No enabled applications or existing overrides.")
            return 2
        print("\nApplications:")
        for number, hostname in enumerate(names, 1):
            item = overrides.get(hostname, {})
            statuses = ",".join(map(str, item["statuses"])) if "statuses" in item else "default"
            label = " [not enabled; reset required]" if hostname in orphans else ""
            print(f" {number}) {hostname}{label}  path={item.get('path', '/')}  statuses={statuses}")
        choice = input("Application number, s to save, or q to cancel > ").strip().lower()
        if choice in ("q", "0"):
            print("No changes saved.")
            return 2
        if choice == "s":
            if json.dumps(overrides, sort_keys=True) == initial:
                print("No changes to save.")
                return 2
            if orphans:
                print("Reset overrides for applications that are no longer enabled before saving.")
                continue
            if input("Save the displayed health-check settings? [y/N] ").strip().lower() != "y":
                print("No changes saved.")
                return 2
            validate(overrides, enabled)
            save(original, gateway_original, text, index, overrides)
            return 0
        if re.fullmatch(r"[1-9][0-9]{0,3}", choice) and int(choice) <= len(names):
            edit_app(names[int(choice) - 1], overrides, enabled)
        else:
            print("Enter a listed number, s, or q.")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, UnicodeError, ValueError, EOFError) as exc:
        print(f"ERROR: Health-check settings were not saved: {exc}", file=sys.stderr)
        sys.exit(1)
