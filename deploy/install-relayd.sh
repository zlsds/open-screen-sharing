#!/usr/bin/env bash
#
# install-relayd.sh — Build, install, verify, or uninstall the OpenScreenSharing
# Plan A Mac relay daemon (oss-relayd).
#
# System LaunchDaemon (default, recommended):
#   Installs /Library/LaunchDaemons/com.oss.relay.plist so oss-relayd runs at
#   LoginWindow (before user login), survives screen lock / Fast User Switching,
#   and works on headless Macs alongside Apple's screensharingd.
#
# Optional Zero-Sudo User LaunchAgent note:
#   Because oss-relayd dials 127.0.0.1:5900 from your Mac's active en0 IPv4
#   (zero sudo, zero 127.0.0.2 loopback alias required), you can alternatively
#   run it as a non-root user LaunchAgent (`./deploy/install-relayd.sh install-user`)
#   if you only need relay access while logged in to your desktop session.
#   Note: a user LaunchAgent is NOT available at the macOS LoginWindow or after
#   logout — use the system LaunchDaemon (`install`) for full availability.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

LABEL="com.oss.relay"
BIN_DEST="/usr/local/libexec/oss-relayd"
SUPPORT_DIR="/Library/Application Support/OSSRelay"
PSK_FILE="${SUPPORT_DIR}/psk.key"
LOG_DIR="/var/log/oss-relay"
DAEMON_PLIST_SRC="${SCRIPT_DIR}/com.oss.relay.plist"
DAEMON_PLIST_DEST="/Library/LaunchDaemons/${LABEL}.plist"

USER_BIN_DEST="${HOME}/.local/bin/oss-relayd"
USER_SUPPORT_DIR="${HOME}/Library/Application Support/OSSRelay"
USER_PSK_FILE="${USER_SUPPORT_DIR}/psk.key"
USER_LOG_DIR="${HOME}/Library/Logs/OSSRelay"
USER_AGENT_DEST="${HOME}/Library/LaunchAgents/${LABEL}.plist"

usage() {
    cat <<EOF
Usage: $(basename "$0") <command>

Commands:
  install        Build and install system LaunchDaemon (requires sudo; available at LoginWindow & lock screen)
  uninstall      Stop and remove system LaunchDaemon (preserves PSK unless --purge is passed)
  status         Show system LaunchDaemon status and recent logs
  install-user   Build and install optional zero-sudo user LaunchAgent (logged-in session only)
  uninstall-user Stop and remove user LaunchAgent
  check          Run live zero-sudo self-check (go run ./cmd/oss-relayd --check)
EOF
}

build_binary() {
    local out_path="$1"
    local cgo_flag="1"
    if [ "$(uname -s)" != "Darwin" ]; then
        cgo_flag="0"
    fi
    echo "==> Building oss-relayd for $(uname -s | tr '[:upper:]' '[:lower:]')/$(uname -m) (CGO_ENABLED=${cgo_flag})..."
    (
        cd "${REPO_ROOT}"
        CGO_ENABLED="${cgo_flag}" go build -trimpath -o "${out_path}" ./cmd/oss-relayd
    )
}

cmd_install() {
    local tmp_bin
    tmp_bin="$(mktemp /tmp/oss-relayd.XXXXXX)"
    trap 'rm -f "${tmp_bin}"' EXIT

    build_binary "${tmp_bin}"

    echo "==> Running pre-install self-check (--check)..."
    "${tmp_bin}" --check || echo "Warning: --check did not pass (ensure macOS Screen Sharing is enabled in System Settings)."

    echo "==> Stopping any user LaunchAgent before system LaunchDaemon install..."
    local uid
    uid="$(id -u)"
    launchctl bootout "gui/${uid}/${LABEL}" 2>/dev/null || true
    launchctl disable "gui/${uid}/${LABEL}" 2>/dev/null || true
    rm -f "${USER_AGENT_DEST}"

    echo "==> Installing binary and directories (sudo required)..."
    sudo install -d -o root -g wheel -m 0755 /usr/local/libexec
    sudo install -o root -g wheel -m 0755 "${tmp_bin}" "${BIN_DEST}"
    sudo install -d -o root -g admin -m 0750 "${SUPPORT_DIR}"
    sudo install -d -o root -g wheel -m 0750 "${LOG_DIR}"

    if ! sudo test -f "${PSK_FILE}"; then
        if [ -f "${USER_PSK_FILE}" ]; then
            echo "==> Migrating existing user PSK into ${PSK_FILE} (mode 0640 root:admin)..."
            sudo install -o root -g admin -m 0640 "${USER_PSK_FILE}" "${PSK_FILE}"
        else
            echo "==> Generating 256-bit PSK at ${PSK_FILE} (mode 0640 root:admin)..."
            sudo "${BIN_DEST}" --gen-key --psk-file "${PSK_FILE}"
            sudo chown root:admin "${PSK_FILE}"
            sudo chmod 0640 "${PSK_FILE}"
        fi
    else
        echo "==> Preserving existing PSK at ${PSK_FILE} (ensuring mode 0640 root:admin for SSH auto-pairing)"
        sudo chown root:admin "${PSK_FILE}"
        sudo chmod 0640 "${PSK_FILE}"
    fi

    echo "==> Installing and linting ${DAEMON_PLIST_DEST}..."
    sudo install -o root -g wheel -m 0644 "${DAEMON_PLIST_SRC}" "${DAEMON_PLIST_DEST}"
    plutil -lint "${DAEMON_PLIST_DEST}"

    echo "==> Bootstrapping system LaunchDaemon (${LABEL})..."
    sudo launchctl bootout "system/${LABEL}" 2>/dev/null || true
    sudo launchctl bootstrap system "${DAEMON_PLIST_DEST}"
    sudo launchctl enable "system/${LABEL}"

    if [ -x /usr/libexec/ApplicationFirewall/socketfilterfw ]; then
        echo "==> Allowing oss-relayd through macOS Application Firewall..."
        sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "${BIN_DEST}" >/dev/null 2>&1 || true
        sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp "${BIN_DEST}" >/dev/null 2>&1 || true
    fi

    echo "==> Installed successfully!"
    sudo launchctl print "system/${LABEL}" | grep -E "state =|pid =|last exit" || true
}

cmd_uninstall() {
    local purge="${1:-}"
    echo "==> Stopping and removing system LaunchDaemon (${LABEL})..."
    sudo launchctl bootout "system/${LABEL}" 2>/dev/null || true
    sudo launchctl disable "system/${LABEL}" 2>/dev/null || true
    if [ -x /usr/libexec/ApplicationFirewall/socketfilterfw ]; then
        sudo /usr/libexec/ApplicationFirewall/socketfilterfw --remove "${BIN_DEST}" >/dev/null 2>&1 || true
    fi
    sudo rm -f "${DAEMON_PLIST_DEST}" "${BIN_DEST}"
    if [ "${purge}" = "--purge" ]; then
        sudo rm -rf "${SUPPORT_DIR}" "${LOG_DIR}"
        echo "==> Purged ${SUPPORT_DIR} and ${LOG_DIR}."
    else
        echo "==> Kept ${SUPPORT_DIR} and ${LOG_DIR} (pass --purge to delete PSK and logs)."
    fi
}

cmd_status() {
    sudo launchctl print "system/${LABEL}" | grep -E "state =|pid =|last exit|runs =" || true
    if sudo test -f "${LOG_DIR}/stdout.log"; then
        echo "--- recent stdout.log ---"
        sudo tail -n 20 "${LOG_DIR}/stdout.log"
    fi
}

cmd_install_user() {
    mkdir -p "$(dirname "${USER_BIN_DEST}")" "${USER_SUPPORT_DIR}" "${USER_LOG_DIR}" "$(dirname "${USER_AGENT_DEST}")"
    chmod 0700 "${USER_SUPPORT_DIR}"

    build_binary "${USER_BIN_DEST}"
    chmod 0755 "${USER_BIN_DEST}"

    if [ ! -f "${USER_PSK_FILE}" ]; then
        echo "==> Generating 256-bit user PSK at ${USER_PSK_FILE}..."
        "${USER_BIN_DEST}" --gen-key --psk-file "${USER_PSK_FILE}"
        chmod 0600 "${USER_PSK_FILE}"
    else
        echo "==> Preserving existing user PSK at ${USER_PSK_FILE}"
    fi

    cat > "${USER_AGENT_DEST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${USER_BIN_DEST}</string>
        <string>--rfb-listen</string>
        <string>:5901</string>
        <string>--rfb-upstream</string>
        <string>127.0.0.1:5900</string>
        <string>--control-listen</string>
        <string>:5902</string>
        <string>--video-listen</string>
        <string>:5903</string>
        <string>--audio-listen</string>
        <string>:5904</string>
        <string>--psk-file</string>
        <string>${USER_PSK_FILE}</string>
        <string>--mode</string>
        <string>phase2</string>
        <string>--max-payload</string>
        <string>1360</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${USER_LOG_DIR}/stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${USER_LOG_DIR}/stderr.log</string>
</dict>
</plist>
EOF
    plutil -lint "${USER_AGENT_DEST}"

    local uid
    uid="$(id -u)"
    launchctl bootout "gui/${uid}/${LABEL}" 2>/dev/null || true
    launchctl bootstrap "gui/${uid}" "${USER_AGENT_DEST}"
    launchctl enable "gui/${uid}/${LABEL}"

    echo "==> Zero-sudo user LaunchAgent installed! (Note: active only while logged in; use 'install' for LoginWindow support.)"
}

cmd_uninstall_user() {
    local uid
    uid="$(id -u)"
    launchctl bootout "gui/${uid}/${LABEL}" 2>/dev/null || true
    launchctl disable "gui/${uid}/${LABEL}" 2>/dev/null || true
    rm -f "${USER_AGENT_DEST}" "${USER_BIN_DEST}"
    echo "==> Removed user LaunchAgent (preserved ${USER_PSK_FILE})."
}

case "${1:-}" in
    install)        cmd_install ;;
    uninstall)      cmd_uninstall "${2:-}" ;;
    status)         cmd_status ;;
    install-user)   cmd_install_user ;;
    uninstall-user) cmd_uninstall_user ;;
    check)          (cd "${REPO_ROOT}" && go run ./cmd/oss-relayd --check) ;;
    *)              usage; exit 1 ;;
esac
