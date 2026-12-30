#!/bin/bash
# band-fix.sh — Enforce configured LTE/NR5G bands on UniFi U5G-Max from Cloud Gateway
# Based on u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.

set -euo pipefail
exec </dev/null

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

LOG_MAX_BYTES=524288  # 512 KB
EXIT_RETRY=2          # Transient failure (modem offline / still initializing — callers should retry)

log() {
    local msg line
    msg=$(strip_nonprintable "$*")
    line="$(printf '[%s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg")"
    printf '%s\n' "$line" >> "$LOG_FILE"
    [ -t 1 ] && printf '%s\n' "$line" || true
}

# Print routine step progress to interactive terminals without spamming band-fix.log every 2 min
log_step() {
    if [ -t 1 ]; then
        local msg
        msg=$(strip_nonprintable "$*")
        printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg"
    fi
}

die() {
    log "ERROR: $*"
    exit 1
}

retry_fail() {
    log "WARNING: $*"
    exit "$EXIT_RETRY"
}

rotate_log() {
    if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$LOG_MAX_BYTES" ]; then
        ensure_tmp_dir
        local _ltmp
        _ltmp=$(mktemp "$TMP_DIR/.logrot-XXXXXX")
        lib_register_tmp "$_ltmp"
        tail -n 500 "$LOG_FILE" > "$_ltmp" && mv "$_ltmp" "$LOG_FILE"
        lib_unregister_tmp "$_ltmp"
        log "Log rotated (kept last 500 lines)"
    fi
}

_update_known_hosts() {
    local _old="$1" _new="$2" _kh
    log "IP changed (${_old:-none} -> $_new) — updating known_hosts..."
    ensure_tmp_dir
    _kh=$(mktemp "$TMP_DIR/.kh-XXXXXX")
    lib_register_tmp "$_kh"
    if ! _keyscan_bg "$_new" "$_kh"; then
        rm -f "$_kh"
        lib_unregister_tmp "$_kh"
        return 1
    fi
    chmod 600 "$_kh"
    mv "$_kh" "$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    lib_unregister_tmp "$_kh"
    config_write_atomic "$LAST_IP_FILE" <<< "$_new"
    return 0
}

_refresh_credentials() {
    local _u="" _p="" _cu="" _cp=""
    _u=$(db_get_ssh_user 2>/dev/null) || true
    _p=$(db_get_ssh_pass 2>/dev/null) || true
    if [ -z "$_u" ] || [ -z "$_p" ]; then
        log "Could not read current SSH credentials from UniFi DB — keeping cached values"
        return 0
    fi
    if ! validate_ssh_user "$_u"; then
        log "UniFi DB returned invalid SSH username — keeping cached values"
        return 0
    fi
    _cu="$SSH_USER"
    _cp="${SSH_PASS:-}"
    if [ "$_u" = "$_cu" ] && [ "$_p" = "$_cp" ]; then
        return 0
    fi
    log "UniFi SSH credentials changed (user: $_cu -> $_u) — updating config"
    config_set_kv "SSH_USER" "$_u"
    config_set_kv "SSH_PASS" "$_p"
    SSH_USER="$_u"
    SSH_PASS="$_p"
}

_reinstall_key() {
    local _ip="$1"
    log "Attempting SSH key reinstall via UniFi controller credentials..."

    if ! command -v sshpass >/dev/null 2>&1; then
        log "sshpass not available — cannot self-heal"
        return 1
    fi

    # Safety check: verify target IP directly against local UniFi DB before sending password
    local _db_ip=""
    _db_ip=$(db_get_u5g_ip 2>/dev/null) || true
    if [ -z "$_db_ip" ] || ! validate_ip "$_db_ip"; then
        log "Aborting key reinstall: could not confirm modem IP against UniFi DB"
        return 1
    fi
    if [ "$_db_ip" != "$_ip" ]; then
        log "Modem IP in DB changed ($_ip -> $_db_ip) — switching target before key reinstall"
        _ip="$_db_ip"
        U5G_IP="$_db_ip"
    fi

    local _pass="${SSH_PASS:-}"
    if [ -z "$_pass" ]; then
        _pass=$(db_get_ssh_pass 2>/dev/null) || true
    fi
    if [ -z "$_pass" ]; then
        log "Could not retrieve controller SSH password — cannot self-heal"
        return 1
    fi

    log "Rescanning host key for $_ip..."
    ensure_tmp_dir
    local _kh
    _kh=$(mktemp "$TMP_DIR/.reinstall-kh-XXXXXX")
    lib_register_tmp "$_kh"
    if ! _keyscan_bg "$_ip" "$_kh"; then
        rm -f "$_kh"
        lib_unregister_tmp "$_kh"
        log "Host key scan failed — modem unreachable at $_ip"
        return 1
    fi
    chmod 600 "$_kh"
    mv "$_kh" "$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    lib_unregister_tmp "$_kh"
    config_write_atomic "$LAST_IP_FILE" <<< "$_ip"

    local _pk_err=""
    if ! modem_install_pubkey "$SSH_USER" "$_ip" "$_pass" _pk_err; then
        log "SSH public key reinstall failed${_pk_err:+ (err: $_pk_err)}"
        return 1
    fi

    log "SSH key reinstalled on $_ip"
    return 0
}

_uiwwand_call() {
    local _payload="$1" _out _err _rc=0
    ensure_run_tmp_dir
    _out=$(mktemp "$RUN_TMP_DIR/.ctl-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.ctl-err-XXXXXX")
    lib_register_tmp "$_out" "$_err"
    _ssh_bg "$_out" "$_err" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "uiwwand-ctl" <<< "$_payload" || _rc=$?
    _UIWWAND_OUT=$(cat "$_out" 2>/dev/null || true)
    _UIWWAND_ERR=$(strip_nonprintable "$(tail -n 1 "$_err" 2>/dev/null || true)")
    rm -f "$_out" "$_err"
    lib_unregister_tmp "$_out" "$_err"
    return "$_rc"
}

check_compliance() {
    local json="$1"
    printf '%s' "$json" | python3 -c '
import json, sys

def parse_bands(s):
    return {int(b.strip()) for b in s.split(",") if b.strip().isdigit()}

raw = sys.stdin.read()
try:
    current = json.loads(raw)
    result = current.get("result", {})
    req_mode = sys.argv[1]
    required = {
        "lte_band": parse_bands(sys.argv[2]),
    }
    if req_mode == "5gnr,lte":
        required["nr5g_sa_band"]  = parse_bands(sys.argv[3])
        required["nr5g_nsa_band"] = parse_bands(sys.argv[4])

    mismatches = []
    actual_mode = result.get("mode", "")
    if actual_mode != req_mode:
        mismatches.append("  mode: is " + repr(actual_mode) + ", must be " + req_mode)
    for key, req_bands in required.items():
        actual_str = result.get(key, "")
        actual_bands = parse_bands(actual_str) if actual_str else set()
        if actual_bands != req_bands:
            extra   = sorted(actual_bands - req_bands)
            missing = sorted(req_bands - actual_bands)
            parts = []
            if extra:   parts.append(f"extra={extra}")
            if missing: parts.append(f"missing={missing}")
            mismatches.append(f"  {key}: " + ", ".join(parts))
    for m in mismatches:
        print(m)
    sys.exit(0)
except Exception as e:
    print(f"Parse error: {e} — raw input: {raw[:200]}", file=sys.stderr)
    sys.exit(1)
' "$REQUIRED_MODE" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED"
}

# --- Initialization ---
ensure_run_tmp_dir

LOCK_ACQUIRED=0
LOCK_USE_FLOCK=0
LOCK_BASE="/run"
if [ ! -d "$LOCK_BASE" ] || [ ! -w "$LOCK_BASE" ]; then
    ensure_tmp_dir
    LOCK_BASE="$TMP_DIR"
fi
LOCK_DIR="${LOCK_BASE}/${APP_NAME}.lock"
LOCK_FILE="${LOCK_BASE}/${APP_NAME}.flock"

cleanup() {
    lib_cleanup_tmp
    if [ "$LOCK_USE_FLOCK" -eq 0 ] && [ "$LOCK_ACQUIRED" -eq 1 ] && [ -n "${LOCK_DIR:-}" ]; then
        rm -rf -- "${LOCK_DIR:?}" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

for _req_cmd in ssh ssh-keygen ssh-keyscan python3; do
    command -v "$_req_cmd" >/dev/null 2>&1 || die "Required command not found: $_req_cmd"
done

if command -v flock >/dev/null 2>&1; then
    LOCK_USE_FLOCK=1
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        log "Another instance is running — exiting"
        exit "$EXIT_RETRY"
    fi
    LOCK_ACQUIRED=1
else
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        _lock_pid=""
        if [ -f "$LOCK_DIR/pid" ]; then
            _lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
        fi
        if [ -z "$_lock_pid" ]; then
            sleep 1
            if [ -f "$LOCK_DIR/pid" ]; then
                _lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
            fi
        fi
        if [[ "$_lock_pid" =~ ^[0-9]+$ ]] && [ "$_lock_pid" -gt 0 ] && kill -0 "$_lock_pid" 2>/dev/null; then
            log "Another instance is running (pid $_lock_pid) — exiting"
            exit "$EXIT_RETRY"
        fi
        log "Removing stale lock ($LOCK_DIR)"
        rm -rf -- "${LOCK_DIR:?}" 2>/dev/null || true
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            log "Another instance is running — exiting"
            exit "$EXIT_RETRY"
        fi
    fi
    LOCK_ACQUIRED=1
    printf '%s\n' "$$" > "$LOCK_DIR/pid"
fi

rotate_log

# --- Load configuration ---
[ -f "$CONFIG" ] || die "Config not found: $CONFIG (run install.sh first)"
# shellcheck source=/dev/null
source "$CONFIG"
refresh_repo_urls
: "${SSH_USER:?CONFIG missing SSH_USER}"
validate_ssh_user "$SSH_USER" || die "Invalid SSH_USER in config"
resolve_band_config || die "No valid bands configured in $CONFIG (run '${APP_NAME} bands' or install.sh)"

# Migrate legacy cron schedules (hourly :05 or */5) to every 2 minutes after in-place script updates
if cron_needs_migration; then
    write_main_cron
    log "INFO: Migrated cron schedule to every 2 minutes (*/2)"
fi

# --- Resolve current U5G-Max IP (cache-first) ---
LAST_IP=""
[ -f "$LAST_IP_FILE" ] && LAST_IP=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")

U5G_IP=""
if validate_ip "$LAST_IP"; then
    U5G_IP="$LAST_IP"
    log_step "U5G-Max IP (cached): $U5G_IP"
else
    log "No cached IP — querying UniFi DB..."
    U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
    [ -n "$U5G_IP" ] || retry_fail "U5G-Max (UMBBE*) not found in UniFi DB and no cached IP — will retry"
    validate_ip "$U5G_IP" || retry_fail "Invalid IP address from UniFi DB: '$(strip_nonprintable "$U5G_IP")' — will retry"
    _update_known_hosts "" "$U5G_IP" || retry_fail "Could not scan SSH host key for $U5G_IP — will retry"
fi

SSH_OPTS=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

# --- Verify SSH connectivity & self-heal if needed ---
log_step "Checking SSH connectivity..."
_chk_out=$(mktemp "$RUN_TMP_DIR/.chk-out-XXXXXX")
_chk_err=$(mktemp "$RUN_TMP_DIR/.chk-err-XXXXXX")
lib_register_tmp "$_chk_out" "$_chk_err"

if ! _ssh_bg "$_chk_out" "$_chk_err" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null; then
    _ssh_emsg=$(strip_nonprintable "$(tail -n 1 "$_chk_err" 2>/dev/null || true)")
    log "SSH failed at $U5G_IP${_ssh_emsg:+ ($_ssh_emsg)} — polling UniFi DB for updated IP..."
    _fresh="" _poll=1 _ssh_target_changed=0
    while [ "$_poll" -le 5 ]; do
        _fresh=$(db_get_u5g_ip 2>/dev/null) || _fresh=""
        if validate_ip "$_fresh"; then
            break
        fi
        log "UniFi DB IP query returned empty (attempt $_poll/5) — retrying in 5s..."
        sleep 5
        _poll=$((_poll + 1))
    done

    if validate_ip "$_fresh" && [ "$_fresh" != "$U5G_IP" ]; then
        _ssh_target_changed=1
        if _update_known_hosts "$U5G_IP" "$_fresh"; then
            U5G_IP="$_fresh"
        else
            log "WARNING: Host key scan failed for new IP $_fresh"
            U5G_IP="$_fresh"
        fi
    fi

    _prev_user="$SSH_USER"
    _refresh_credentials
    if [ "$SSH_USER" != "$_prev_user" ]; then
        _ssh_target_changed=1
    fi

    _ssh_ready=0
    if [ "$_ssh_target_changed" -eq 1 ]; then
        _ssh_bg "$_chk_out" "$_chk_err" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null && _ssh_ready=1 || true
    fi

    if [ "$_ssh_ready" -eq 0 ]; then
        if _reinstall_key "$U5G_IP"; then
            if ! _ssh_bg "$_chk_out" "$_chk_err" "${SSH_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null; then
                _ssh_emsg=$(strip_nonprintable "$(tail -n 1 "$_chk_err" 2>/dev/null || true)")
                rm -f "$_chk_out" "$_chk_err"
                lib_unregister_tmp "$_chk_out" "$_chk_err"
                log "WARNING: SSH to U5G-Max failed even after key reinstall${_ssh_emsg:+ ($_ssh_emsg)}"
                exit "$EXIT_RETRY"
            fi
        else
            rm -f "$_chk_out" "$_chk_err"
            lib_unregister_tmp "$_chk_out" "$_chk_err"
            log "WARNING: SSH to U5G-Max failed — device offline or unreachable"
            exit "$EXIT_RETRY"
        fi
    fi
else
    _db_ip=$(db_get_u5g_ip 2>/dev/null) || _db_ip=""
    if validate_ip "$_db_ip" && [ "$_db_ip" != "$U5G_IP" ]; then
        log "INFO: IP changed ($U5G_IP -> $_db_ip) — switching to new IP"
        if _update_known_hosts "$U5G_IP" "$_db_ip"; then
            U5G_IP="$_db_ip"
        else
            log "WARNING: Could not scan host key for $_db_ip — continuing with $U5G_IP"
        fi
    fi
fi
rm -f "$_chk_out" "$_chk_err"
lib_unregister_tmp "$_chk_out" "$_chk_err"

# --- Read live ICCID from modem (survives SIM swaps) ---
log_step "Reading ICCID from modem..."
_UIWWAND_OUT=""; _UIWWAND_ERR=""
_uiwwand_call '{"method":"get-sim-state"}' || true
ICCID=$(printf '%s' "$_UIWWAND_OUT" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || ICCID=""
ICCID=$(strip_nonprintable "$ICCID")

if [ -z "$ICCID" ]; then
    if [ -f "$ICCID_CACHE_FILE" ]; then
        ICCID=$(strip_nonprintable "$(cat "$ICCID_CACHE_FILE" 2>/dev/null || true)")
    elif [ -n "${ICCID_CACHE:-}" ]; then
        ICCID=$(strip_nonprintable "$ICCID_CACHE")
    fi
    [ -n "$ICCID" ] || retry_fail "Could not read ICCID from modem and no cache available — will retry"
    log "WARNING: Using cached ICCID (modem may still be initializing)"
fi

validate_iccid "$ICCID" || retry_fail "Invalid ICCID: '$ICCID' — will retry"
log_step "ICCID: $ICCID"

_cached_iccid=""
[ -f "$ICCID_CACHE_FILE" ] && _cached_iccid=$(strip_nonprintable "$(cat "$ICCID_CACHE_FILE" 2>/dev/null || true)")
if [ "$_cached_iccid" != "$ICCID" ]; then
    config_write_atomic "$ICCID_CACHE_FILE" <<< "$ICCID"
fi

# --- Fetch current band configuration ---
log_step "Fetching current band config..."
_uiwwand_call "$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}' "$ICCID")" || \
    retry_fail "get-radio-pref failed${_UIWWAND_ERR:+ ($_UIWWAND_ERR)} — will retry"
CURRENT="$_UIWWAND_OUT"

if [ -z "$CURRENT" ]; then
    log "WARNING: uiwwand-ctl returned empty response — modem still initializing, will retry"
    exit "$EXIT_RETRY"
fi
log_step "Current: $CURRENT"

# --- WCDMA / 3G fallback detection & recovery ---
_uiwwand_call '{"method":"get-radio-status"}' || true
RAT_MODE=$(printf '%s' "$_UIWWAND_OUT" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('result',{}).get('rat-mode-active',''))" 2>/dev/null) || RAT_MODE=""
RAT_MODE=$(strip_nonprintable "$RAT_MODE")

if [ "$RAT_MODE" = "WCDMA" ]; then
    log "WARNING: WCDMA detected — modem stuck on 3G, forcing reregistration to $REQUIRED_MODE"
    _uiwwand_call "$(printf '{"method":"set-radio-pref","params":{"iccid":"%s","mode":"%s"}}' "$ICCID" "$REQUIRED_MODE")" || true
    if json_result_ok "$_UIWWAND_OUT"; then
        log "SUCCESS: RAT mode reconfiguration triggered"
    else
        log "WARNING: Unexpected RAT recovery response: $_UIWWAND_OUT"
    fi
    log "Waiting up to 60s for modem to reregister..."
    _wwait=0
    while [ "$_wwait" -lt 60 ]; do
        sleep 10
        _wwait=$((_wwait + 10))
        _uiwwand_call '{"method":"get-radio-status"}' || true
        RAT_MODE=$(printf '%s' "$_UIWWAND_OUT" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('result',{}).get('rat-mode-active',''))" 2>/dev/null) || RAT_MODE=""
        RAT_MODE=$(strip_nonprintable "$RAT_MODE")
        if [ -n "$RAT_MODE" ] && [ "$RAT_MODE" != "WCDMA" ]; then
            log "Modem reregistered on $RAT_MODE after ${_wwait}s"
            break
        fi
    done
    if [ "$RAT_MODE" = "WCDMA" ]; then
        log "WCDMA persists after reregistration — skipping band fix this run"
        exit "$EXIT_RETRY"
    fi

    _uiwwand_call "$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}' "$ICCID")" || \
        retry_fail "get-radio-pref failed after WCDMA recovery${_UIWWAND_ERR:+ ($_UIWWAND_ERR)} — will retry"
    CURRENT="$_UIWWAND_OUT"
    if [ -z "$CURRENT" ]; then
        log "WARNING: uiwwand-ctl returned empty after WCDMA recovery — will retry"
        exit "$EXIT_RETRY"
    fi
    log "Current: $CURRENT"
fi

# --- Compliance check ---
if ! json_result_ok "$CURRENT"; then
    log "WARNING: Unexpected get-radio-pref response (will retry): $CURRENT"
    exit "$EXIT_RETRY"
fi
MISMATCHES=$(check_compliance "$CURRENT") || retry_fail "Could not parse get-radio-pref JSON response — will retry"
if [ -z "$MISMATCHES" ]; then
    log "OK: Band configuration matches (${BAND_SUMMARY}) — nothing to do ($U5G_IP)"
    exit 0
fi

log "Non-compliant configuration detected ($U5G_IP, ICCID $ICCID):"
log "Current: $CURRENT"
while IFS= read -r line; do
    log "$line"
done <<< "$MISMATCHES"

# --- Apply band fix ---
if [ "$REQUIRED_MODE" = "5gnr,lte" ]; then
    log "Applying band configuration (${BAND_SUMMARY}; mode=$REQUIRED_MODE, LTE=$LTE_REQUIRED, SA=$NR5G_SA_REQUIRED, NSA=$NR5G_NSA_REQUIRED)..."
    PAYLOAD=$(printf \
        '{"method":"set-radio-pref","params":{"iccid":"%s","mode":"5gnr,lte","lte_band":"%s","nr5g_sa_band":"%s","nr5g_nsa_band":"%s"}}' \
        "$ICCID" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED")
else
    log "Applying band configuration (${BAND_SUMMARY}; mode=$REQUIRED_MODE, LTE=$LTE_REQUIRED)..."
    PAYLOAD=$(printf \
        '{"method":"set-radio-pref","params":{"iccid":"%s","mode":"lte","lte_band":"%s"}}' \
        "$ICCID" "$LTE_REQUIRED")
fi

_uiwwand_call "$PAYLOAD" || retry_fail "set-radio-pref command failed${_UIWWAND_ERR:+ ($_UIWWAND_ERR)} — will retry"
if json_result_ok "$_UIWWAND_OUT"; then
    log "SUCCESS: Band configuration applied"
else
    retry_fail "Unexpected response from set-radio-pref (will retry): $_UIWWAND_OUT"
fi

# --- Verify (brief pause + 1 retry for asynchronous modem commit) ---
log "Verifying..."
sleep 2
_verified=0
REMAINING=""
for _vtry in 1 2; do
    _uiwwand_call "$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}' "$ICCID")" || \
        retry_fail "verify get-radio-pref failed${_UIWWAND_ERR:+ ($_UIWWAND_ERR)} — will retry"
    if json_result_ok "$_UIWWAND_OUT"; then
        REMAINING=$(check_compliance "$_UIWWAND_OUT") || retry_fail "Could not parse verify JSON response — will retry"
        if [ -z "$REMAINING" ]; then
            _verified=1
            break
        fi
    else
        REMAINING="unexpected response: $_UIWWAND_OUT"
    fi
    [ "$_vtry" -eq 1 ] && sleep 3
done
[ "$_verified" -eq 1 ] || retry_fail "Fix applied but config still non-compliant (will retry): $REMAINING"

log "VERIFIED: Band configuration confirmed (${BAND_SUMMARY})"
log "Done."
