#!/bin/bash
# on-boot.sh — Boot-time persistence & immediate band enforcement after gateway reboot
# Based on u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.

set -euo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-bandfixer"
SCRIPT_DEST="$DATA_DIR/band-fix.sh"
LOG_FILE="$DATA_DIR/band-fix.log"

log() {
    [ -d "$DATA_DIR" ] || mkdir -p "$DATA_DIR" 2>/dev/null || return 0
    printf '[%s] on-boot: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(printf '%s' "$*" | tr -d '\r\n' | tr -cd '[:print:]')" >> "$LOG_FILE"
}

[ -f "$DATA_DIR/lib.sh" ] || { log "lib.sh not found — skipping"; exit 0; }
[ -f "$SCRIPT_DEST" ]     || { log "band-fix.sh not found — skipping"; exit 0; }

# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"
ensure_run_tmp_dir

BOOT_LOCK_ACQUIRED=0
BOOT_LOCK_USE_FLOCK=0
LOCK_BASE="/run"
if [ ! -d "$LOCK_BASE" ] || [ ! -w "$LOCK_BASE" ]; then
    ensure_tmp_dir
    LOCK_BASE="$TMP_DIR"
fi
BOOT_LOCK_DIR="${LOCK_BASE}/${APP_NAME}-boot.lock"
BOOT_LOCK_FILE="${LOCK_BASE}/${APP_NAME}-boot.flock"

cleanup_boot() {
    lib_cleanup_tmp
    if [ "$BOOT_LOCK_USE_FLOCK" -eq 0 ] && [ "$BOOT_LOCK_ACQUIRED" -eq 1 ] && [ -n "${BOOT_LOCK_DIR:-}" ]; then
        rm -rf -- "${BOOT_LOCK_DIR:?}" 2>/dev/null || true
    fi
}
trap cleanup_boot EXIT INT TERM

if command -v flock >/dev/null 2>&1; then
    BOOT_LOCK_USE_FLOCK=1
    exec 8>"$BOOT_LOCK_FILE"
    if ! flock -n 8; then
        log "Another on-boot instance is already running — exiting"
        exit 0
    fi
    BOOT_LOCK_ACQUIRED=1
else
    if ! mkdir "$BOOT_LOCK_DIR" 2>/dev/null; then
        _bpid=""
        [ -f "$BOOT_LOCK_DIR/pid" ] && _bpid=$(cat "$BOOT_LOCK_DIR/pid" 2>/dev/null || true)
        if [[ "$_bpid" =~ ^[0-9]+$ ]] && [ "$_bpid" -gt 0 ] && kill -0 "$_bpid" 2>/dev/null; then
            log "Another on-boot instance is already running (pid $_bpid) — exiting"
            exit 0
        fi
        rm -rf -- "${BOOT_LOCK_DIR:?}" 2>/dev/null || true
        mkdir "$BOOT_LOCK_DIR" 2>/dev/null || exit 0
    fi
    BOOT_LOCK_ACQUIRED=1
    printf '%s\n' "$$" > "$BOOT_LOCK_DIR/pid"
fi

if [ -f "$CONFIG" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true
    refresh_repo_urls
    resolve_band_config 2>/dev/null || true
fi

# Restore main cron job if wiped by a UniFi OS firmware update (or migrate legacy schedule)
if [ ! -f "$CRON_FILE" ]; then
    log "Cron job missing — restoring..."
    write_main_cron
    log "Cron job restored"
elif cron_needs_migration; then
    write_main_cron
    log "Cron job migrated to every 2 min (*/2)"
fi

# Maintain optional persistent boot hook if /data/on_boot.d exists
ensure_on_boot_hook

# Restore CLI binary from /data/ (or GitHub fallback with syntax validation)
CLI_SRC="$DATA_DIR/u5gmax-bandfixer.sh"
if [ ! -f "$CLI_DEST" ]; then
    _cli_dir=$(dirname "$CLI_DEST")
    mkdir -p "$_cli_dir"
    if [ -f "$CLI_SRC" ]; then
        _cli_tmp=$(mktemp "${_cli_dir}/.u5gmax-cli-XXXXXX")
        lib_register_tmp "$_cli_tmp"
        cp "$CLI_SRC" "$_cli_tmp"
        chmod 755 "$_cli_tmp"
        mv "$_cli_tmp" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        lib_unregister_tmp "$_cli_tmp"
        log "CLI command restored from $CLI_SRC"
    elif command -v curl >/dev/null 2>&1; then
        if download_verified_script "${REPO_RAW_BASE}/u5gmax-bandfixer.sh" "$CLI_DEST" 755; then
            log "CLI command restored from GitHub (${REPO_OWNER}/${REPO_NAME})"
        else
            log "CLI restore from GitHub failed"
        fi
    fi
fi

_sshpass_tried=0
_ensure_sshpass_once() {
    [ "$_sshpass_tried" -eq 0 ] || return 0
    command -v sshpass >/dev/null 2>&1 && return 0
    _sshpass_tried=1
    command -v apt-get >/dev/null 2>&1 || return 0
    log "sshpass missing (firmware update?) — attempting reinstall..."
    local _aout _aerr
    ensure_run_tmp_dir
    _aout=$(mktemp "$RUN_TMP_DIR/.apt-out-XXXXXX")
    _aerr=$(mktemp "$RUN_TMP_DIR/.apt-err-XXXXXX")
    lib_register_tmp "$_aout" "$_aerr"
    _run_bg_timeout 60 "$_aout" "$_aerr" env DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
    if _run_bg_timeout 90 "$_aout" "$_aerr" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sshpass; then
        log "sshpass reinstalled successfully"
    else
        log "WARNING: sshpass reinstall failed — SSH self-heal may require manual 'apt-get install -y sshpass'"
    fi
    rm -f "$_aout" "$_aerr"
    lib_unregister_tmp "$_aout" "$_aerr"
}

# Poll until U5G-Max is reachable and band-fix succeeds (max 10 minutes)
log "Waiting for U5G-Max (UMBBE*) to become reachable..."
SECONDS=0
_max_wait=600
_last_log=-30

while [ "$SECONDS" -lt "$_max_wait" ]; do
    IP=""
    _ip_src=""
    IP=$(db_get_u5g_ip 2>/dev/null) || IP=""
    validate_ip "$IP" && _ip_src="UniFi DB"
    if ! validate_ip "$IP" && [ -f "$LAST_IP_FILE" ]; then
        IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
        validate_ip "$IP" && _ip_src="cached last_ip"
    fi

    if validate_ip "$IP"; then
        _ks=$(mktemp "$RUN_TMP_DIR/.boot-ks-XXXXXX")
        lib_register_tmp "$_ks"
        if _keyscan_bg "$IP" "$_ks"; then
            rm -f "$_ks"
            lib_unregister_tmp "$_ks"
            _ensure_sshpass_once
            log "U5G-Max reachable at $IP (source: ${_ip_src:-unknown}) after ${SECONDS}s — running band-fix..."
            _bf_rc=0
            "$SCRIPT_DEST" >> "$LOG_FILE" 2>&1 || _bf_rc=$?
            if [ "$_bf_rc" -eq 0 ]; then
                log "Boot fix applied successfully (total ${SECONDS}s)"
                exit 0
            elif [ "$_bf_rc" -eq 1 ]; then
                log "ERROR: band-fix exited with fatal error (exit 1) — aborting boot poll (check logs)"
                exit 1
            fi
            log "band-fix not ready yet (exit $_bf_rc, ${SECONDS}s elapsed) — retrying in 15s..."
            sleep 15
            continue
        fi
        rm -f "$_ks"
        lib_unregister_tmp "$_ks"
        if [ $((SECONDS - _last_log)) -ge 30 ]; then
            log "U5G-Max ($IP) SSH not reachable yet (${SECONDS}s/${_max_wait}s) — retrying in 10s..."
            _last_log=$SECONDS
        fi
        sleep 10
    else
        if [ $((SECONDS - _last_log)) -ge 30 ]; then
            log "UniFi DB / U5G-Max IP not ready yet (${SECONDS}s/${_max_wait}s) — retrying in 5s..."
            _last_log=$SECONDS
        fi
        sleep 5
    fi
done

log "U5G-Max did not become ready within 10 minutes — band-fix will run via 2-min cron"
