#!/bin/bash
# uninstall.sh — Completely remove u5gmax-bandfixer from the Cloud Gateway
# Based on u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.

set -euo pipefail

APP_NAME="u5gmax-bandfixer"
DATA_DIR="/data/u5gmax-bandfixer"
RUN_TMP_DIR="/run/${APP_NAME}"
CRON_FILE="/etc/cron.d/u5gmax-bandfixer"
CLI_DEST="/usr/local/sbin/u5gmax-bandfixer"
ON_BOOT_HOOK="/data/on_boot.d/99-u5gmax-bandfixer.sh"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
CONFIG="$DATA_DIR/config"

[ "$(id -u)" -eq 0 ] || { echo "Must be run as root." >&2; exit 1; }

cleanup_uninstaller() {
    if declare -F lib_cleanup_tmp >/dev/null 2>&1; then
        lib_cleanup_tmp
    fi
}
trap cleanup_uninstaller EXIT INT TERM

echo "=== ${APP_NAME} uninstaller ==="
echo ""

# Best-effort: remove SSH public key from U5G-Max before deleting local key
if [ -f "$DATA_DIR/lib.sh" ] && [ -f "$CONFIG" ] && [ -f "$SSH_KEY" ] && [ -f "$KNOWN_HOSTS" ]; then
    # shellcheck source=lib.sh
    source "$DATA_DIR/lib.sh"
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true

    U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
    if ! validate_ip "$U5G_IP" && [ -f "$LAST_IP_FILE" ]; then
        U5G_IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
    fi

    if validate_ip "$U5G_IP" && validate_ssh_user "${SSH_USER:-}"; then
        echo "Removing SSH key from U5G-Max ($U5G_IP)..."
        PUB_KEY=$(awk 'NF>=2 {print $1, $2; exit}' "${SSH_KEY}.pub" 2>/dev/null) || PUB_KEY=""
        if [ -n "$PUB_KEY" ]; then
            ensure_run_tmp_dir
            _un_out=$(mktemp "$RUN_TMP_DIR/.un-out-XXXXXX")
            _un_err=$(mktemp "$RUN_TMP_DIR/.un-err-XXXXXX")
            lib_register_tmp "$_un_out" "$_un_err"
            # shellcheck disable=SC2016
            _rm_cmd='
                KEY=$(cat)
                [ -n "$KEY" ] || exit 1
                for f in "$HOME/.ssh/authorized_keys" /etc/dropbear/authorized_keys; do
                    if [ -f "$f" ] && [ -w "$f" ]; then
                        tmp="${f}.tmp.$$"
                        if grep -vF -- "$KEY" "$f" > "$tmp"; then
                            :
                        else
                            rc=$?
                            if [ "$rc" -ne 1 ]; then
                                rm -f "$tmp"
                                exit "$rc"
                            fi
                        fi
                        chmod 600 "$tmp"
                        mv "$tmp" "$f"
                    fi
                done
            '
            if _ssh_bg "$_un_out" "$_un_err" \
                -i "$SSH_KEY" \
                -o IdentitiesOnly=yes \
                -o BatchMode=yes \
                -o ConnectTimeout=10 \
                -o StrictHostKeyChecking=yes \
                -o "UserKnownHostsFile=$KNOWN_HOSTS" \
                "${SSH_USER}@${U5G_IP}" "$_rm_cmd" <<< "$PUB_KEY"; then
                echo "SSH key removed from U5G-Max"
            else
                echo "Warning: could not remove key from U5G-Max (modem offline?)"
            fi
            rm -f "$_un_out" "$_un_err"
            lib_unregister_tmp "$_un_out" "$_un_err"
        fi
    fi
fi

if [ -f "$CRON_FILE" ]; then
    rm -f -- "$CRON_FILE"
    echo "Removed cron job: $CRON_FILE"
fi
if [ -f "$CLI_DEST" ]; then
    rm -f -- "$CLI_DEST"
    echo "Removed CLI binary: $CLI_DEST"
fi
if [ -f "$ON_BOOT_HOOK" ]; then
    rm -f -- "$ON_BOOT_HOOK"
    echo "Removed on-boot hook: $ON_BOOT_HOOK"
fi
if [ -n "${DATA_DIR:-}" ] && [ "$DATA_DIR" != "/" ] && [ -d "$DATA_DIR" ]; then
    rm -rf -- "${DATA_DIR:?}"
    echo "Removed data directory: $DATA_DIR"
fi
if [ -n "${APP_NAME:-}" ] && [[ "$APP_NAME" != */* ]] && [ "$APP_NAME" != "." ] && [ "$APP_NAME" != ".." ] && [ -d "/run/${APP_NAME}" ]; then
    rm -rf -- "/run/${APP_NAME:?}"
fi

echo ""
echo "Done. ${APP_NAME} has been completely removed."
echo "Note: Current modem band settings are not reverted — they will reset to defaults on the next modem reboot."
