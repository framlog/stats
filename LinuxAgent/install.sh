#!/usr/bin/env bash
set -euo pipefail

# Installs stats-agent on a Linux machine and optionally configures a systemd user service.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${HOME}/.local/share/stats-agent/app"
BIN_DIR="${HOME}/.local/bin"
CONFIG_DIR="${HOME}/.config/stats-agent"
SYSTEMD_DIR="${HOME}/.config/systemd/user"

HOST="0.0.0.0"
PORT="9108"
INTERVAL="1.0"
NAME="$(hostname)"
TOKEN=""
NO_SERVICE=0

usage() {
    cat <<EOF
Usage: install.sh [options]

Installs stats-agent into ~/.local and registers a systemd user service.

Options:
  --host ADDR        Bind address (default: 0.0.0.0; use 127.0.0.1 for SSH tunnel only)
  --port PORT        Listen port (default: 9108)
  --interval SEC     Sampling interval in seconds (default: 1.0)
  --name NAME        Display name reported to Stats (default: hostname)
  --token TOKEN      Bearer token (if omitted and host != 127.0.0.1, generates a random token)
  --no-token         Explicitly disable Bearer token authentication
  --no-service       Install files only without enabling systemd user service
  -h, --help         Show this help
EOF
}

DISABLE_TOKEN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --host) HOST="$2"; shift 2 ;;
        --port) PORT="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --token) TOKEN="$2"; shift 2 ;;
        --no-token) DISABLE_TOKEN=1; shift ;;
        --no-service) NO_SERVICE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ "$(uname -s)" != "Linux" ]]; then
    echo "This installer runs on Linux only." >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)'; then
    echo "python3 (3.12+) is required." >&2
    exit 1
fi

if [[ "$DISABLE_TOKEN" -eq 0 && -z "$TOKEN" && "$HOST" != "127.0.0.1" && "$HOST" != "::1" && "$HOST" != "localhost" ]]; then
    TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
    echo "Generated Bearer token for non-loopback bind."
fi

mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$CONFIG_DIR"
rm -rf "${INSTALL_DIR}/stats_agent"
cp -R "${SCRIPT_DIR}/stats_agent" "${INSTALL_DIR}/stats_agent"
cp "${SCRIPT_DIR}/stats-agent" "${INSTALL_DIR}/stats-agent"
chmod +x "${INSTALL_DIR}/stats-agent"
ln -sf "${INSTALL_DIR}/stats-agent" "${BIN_DIR}/stats-agent"

CONFIG_FILE="${CONFIG_DIR}/config.json"
TOKEN_FILE="${CONFIG_DIR}/token"

python3 - "$CONFIG_FILE" "$HOST" "$PORT" "$INTERVAL" "$NAME" "$TOKEN_FILE" "$TOKEN" <<'PY'
import json
import os
import sys

cfg_path, host, port, interval, name, token_file, token = sys.argv[1:]
cfg = {
    "host": host,
    "port": int(port),
    "interval": float(interval),
    "name": name,
}
if token:
    with open(token_file, "w", encoding="utf-8") as fh:
        fh.write(token + "\n")
    os.chmod(token_file, 0o600)
    cfg["token_file"] = token_file
elif os.path.exists(token_file):
    os.remove(token_file)

with open(cfg_path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
os.chmod(cfg_path, 0o600)
PY

echo "Installed binary: ${BIN_DIR}/stats-agent"
echo "Config file:      ${CONFIG_FILE}"

if [[ "$NO_SERVICE" -eq 0 ]] && command -v systemctl >/dev/null 2>&1; then
    mkdir -p "$SYSTEMD_DIR"
    cat > "${SYSTEMD_DIR}/stats-agent.service" <<EOF
[Unit]
Description=Stats Linux Monitoring Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_DIR}/stats-agent --config ${CONFIG_FILE}
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
EOF

    if systemctl --user daemon-reload >/dev/null 2>&1; then
        systemctl --user enable --now stats-agent.service
        echo "Enabled and started systemd user service: stats-agent.service"
        echo "Tip: run 'sudo loginctl enable-linger ${USER}' so it keeps running after SSH logout."
    else
        echo "Wrote ${SYSTEMD_DIR}/stats-agent.service (systemctl --user unavailable in this session)."
    fi
fi

echo ""
echo "Endpoint: http://${HOST}:${PORT}"
if [[ -n "$TOKEN" ]]; then
    echo "Token:    ${TOKEN}"
    echo "(Saved with mode 0600 at ${TOKEN_FILE})"
fi
