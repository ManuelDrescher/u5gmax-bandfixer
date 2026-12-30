#!/bin/bash
# lib.sh — Shared helpers for u5gmax-bandfixer (PostgreSQL)
# Includes helpers adapted from u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.

APP_NAME="u5gmax-bandfixer"
REPO_OWNER="ManuelDrescher"
REPO_NAME="u5gmax-bandfixer"
: "${REPO_BRANCH:=main}"
refresh_repo_urls() {
    if [[ ! "${REPO_BRANCH:-}" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$REPO_BRANCH" == *..* ]]; then
        REPO_BRANCH="main"
    fi
    # shellcheck disable=SC2034
    REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"
}
refresh_repo_urls

DATA_DIR="/data/u5gmax-bandfixer"
TMP_DIR="$DATA_DIR/tmp"
RUN_TMP_DIR="/run/${APP_NAME}"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
LOG_FILE="$DATA_DIR/band-fix.log"
# shellcheck disable=SC2034
LAST_IP_FILE="$DATA_DIR/last_ip.txt"
# shellcheck disable=SC2034
ICCID_CACHE_FILE="$DATA_DIR/iccid_cache.txt"
# shellcheck disable=SC2034
VERSION_FILE="$DATA_DIR/version"
CRON_FILE="/etc/cron.d/u5gmax-bandfixer"
# shellcheck disable=SC2034
CLI_DEST="/usr/local/sbin/u5gmax-bandfixer"
# shellcheck disable=SC2034
ON_BOOT_HOOK="/data/on_boot.d/99-u5gmax-bandfixer.sh"

# Default PostgreSQL settings (can be overridden in config)
: "${PG_HOST:=/run/postgresql}"
: "${PG_PORT:=5434}"
: "${PG_DB:=unifi-network}"

# Configured bands (populated by the Interactive Band Builder)
: "${CUSTOM_LTE:=}"
: "${CUSTOM_NR5G_SA:=}"
: "${CUSTOM_NR5G_NSA:=}"

# --- Centralized temporary-file cleanup registry ---
_LIB_TMP_FILES=()

lib_register_tmp() {
    _LIB_TMP_FILES+=("$@")
}

lib_unregister_tmp() {
    local _target _f _drop
    local -a _keep=()
    for _f in "${_LIB_TMP_FILES[@]}"; do
        _drop=0
        for _target in "$@"; do
            if [ "$_f" = "$_target" ]; then
                _drop=1
                break
            fi
        done
        [ "$_drop" -eq 0 ] && _keep+=("$_f")
    done
    _LIB_TMP_FILES=("${_keep[@]}")
}

lib_cleanup_tmp() {
    local _f
    for _f in "${_LIB_TMP_FILES[@]}"; do
        [ -n "$_f" ] && [ "$_f" != "/" ] && rm -rf -- "$_f" 2>/dev/null || true
    done
    _LIB_TMP_FILES=()
}

# --- Sanitization & quoting ---
strip_nonprintable() {
    printf '%s' "${1:-}" | tr -d '\r\n' | tr -cd '[:print:]'
}

shell_quote() {
    local val="${1:-}"
    local sq="'\\''"
    printf "'%s'" "${val//\'/$sq}"
}

# --- Validators (return 0 = valid, 1 = invalid) ---
validate_ip() {
    local ip="${1:-}"
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    local IFS='.' o1 o2 o3 o4
    read -r o1 o2 o3 o4 <<< "$ip"
    [ "$((10#$o1))" -le 255 ] && [ "$((10#$o2))" -le 255 ] && [ "$((10#$o3))" -le 255 ] && [ "$((10#$o4))" -le 255 ]
}

validate_ssh_user() {
    [[ "${1:-}" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]
}

validate_iccid() {
    [[ "${1:-}" =~ ^[0-9]{18,20}$ ]]
}

validate_version() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._/+-]{0,63}$ ]]
}

# Fetch latest GitHub release tag via HTTP 302 Location header (no API rate limit, 0-byte body).
fetch_latest_release_version() {
    command -v curl >/dev/null 2>&1 || return 1
    local _ct="${1:-5}" _mt="${2:-8}" _hdr _loc _tag
    [[ "$_ct" =~ ^[1-9][0-9]*$ ]] || _ct=5
    [[ "$_mt" =~ ^[1-9][0-9]*$ ]] || _mt=8
    _hdr=$(curl -fsSI --connect-timeout "$_ct" --max-time "$_mt" \
        "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null) || return 1
    _loc=$(printf '%s\n' "$_hdr" | tr -d '\r' | awk 'tolower($0) ~ /^location:/ && !found { sub(/^[^:]+:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; found=1 }') || return 1
    case "$_loc" in
        */releases/tag/*)
            _tag="${_loc##*/releases/tag/}"
            _tag="${_tag%%[?#]*}"
            ;;
        *)
            return 1
            ;;
    esac
    _tag="${_tag//%2[Bb]/+}"
    _tag="${_tag//%2[Ff]//}"
    _tag="${_tag#"${APP_NAME}-"}"
    [ "$REPO_NAME" != "$APP_NAME" ] && _tag="${_tag#"${REPO_NAME}-"}"
    _tag=$(strip_nonprintable "$_tag")
    if [[ "$_tag" =~ ^[0-9] ]]; then
        _tag="v${_tag}"
    fi
    validate_version "$_tag" || return 1
    printf '%s' "$_tag"
}

# Return 0 if version $1 is strictly newer than $2 (SemVer-aware, pure Bash).
version_is_newer() {
    local _a="${1:-}" _b="${2:-}"
    [ -n "$_a" ] && [ -n "$_b" ] || return 1
    _a="${_a#[Vv]}"; _b="${_b#[Vv]}"
    _a="${_a%%+*}";  _b="${_b%%+*}"
    local _a_pre="" _b_pre="" _a_base="$_a" _b_base="$_b"
    if [[ "$_a" == *-* ]]; then _a_base="${_a%%-*}"; _a_pre="${_a#*-}"; fi
    if [[ "$_b" == *-* ]]; then _b_base="${_b%%-*}"; _b_pre="${_b#*-}"; fi
    local LC_ALL=C
    [[ "$_a_base" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
    [[ "$_b_base" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
    local -a _aa=() _ba=()
    IFS='.' read -ra _aa <<< "$_a_base"
    IFS='.' read -ra _ba <<< "$_b_base"
    local _max="${#_aa[@]}" _i _av _bv
    [ "${#_ba[@]}" -gt "$_max" ] && _max="${#_ba[@]}"
    for (( _i = 0; _i < _max; _i++ )); do
        _av=$((10#${_aa[_i]:-0}))
        _bv=$((10#${_ba[_i]:-0}))
        if [ "$_av" -gt "$_bv" ]; then
            return 0
        elif [ "$_av" -lt "$_bv" ]; then
            return 1
        fi
    done
    # Equal numeric core: stable release > prerelease
    if [ -z "$_a_pre" ] && [ -n "$_b_pre" ]; then
        return 0
    elif [ -n "$_a_pre" ] && [ -z "$_b_pre" ]; then
        return 1
    elif [ -n "$_a_pre" ] && [ -n "$_b_pre" ]; then
        [[ "$_a_pre" > "$_b_pre" ]] && return 0
    fi
    return 1
}

record_installed_version() {
    local _ver=""
    if [ "${REPO_BRANCH:-main}" != "main" ]; then
        _ver="${REPO_BRANCH}"
    else
        _ver=$(fetch_latest_release_version 2>/dev/null) || _ver=""
    fi
    if [ -n "$_ver" ] && validate_version "$_ver"; then
        config_write_atomic "$VERSION_FILE" <<< "$_ver" || return 1
        return 0
    fi
    rm -f -- "$VERSION_FILE" 2>/dev/null || true
    return 1
}

get_installed_version() {
    local _ver=""
    if [ -f "$VERSION_FILE" ]; then
        IFS= read -r -n 128 _ver < "$VERSION_FILE" 2>/dev/null || true
        _ver="${_ver%$'\r'}"
    fi
    if [ -n "$_ver" ] && validate_version "$_ver"; then
        printf '%s' "$_ver"
    fi
}

# Normalize, deduplicate, and sort a comma-separated list of band numbers (e.g. "3, 1, 3" -> "1,3").
normalize_band_list() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '[:space:]')
    [ -z "$raw" ] && return 0
    [[ "$raw" =~ ^[0-9]{1,3}(,[0-9]{1,3})*$ ]] || return 1
    local -a _arr=() _norm=()
    local _tok _num _out
    IFS=',' read -ra _arr <<< "$raw"
    for _tok in "${_arr[@]}"; do
        _num=$((10#$_tok))
        [ "$_num" -ge 1 ] && [ "$_num" -le 255 ] || return 1
        _norm+=("$_num")
    done
    _out=$(printf '%s\n' "${_norm[@]}" | sort -nu | paste -sd, -)
    printf '%s' "$_out"
}

ensure_tmp_dir() {
    mkdir -p "$TMP_DIR"
    chmod 700 "$TMP_DIR"
}

# RAM-backed scratch directory for ephemeral I/O temp files (avoids flash wear on /data; falls back to TMP_DIR)
ensure_run_tmp_dir() {
    local _rdir="/run/${APP_NAME}"
    if [ -d "/run" ] && [ -w "/run" ] && [ ! -L "$_rdir" ] && mkdir -p "$_rdir" 2>/dev/null && chmod 700 "$_rdir" 2>/dev/null; then
        RUN_TMP_DIR="$_rdir"
    else
        ensure_tmp_dir
        RUN_TMP_DIR="$TMP_DIR"
    fi
}

write_cron_atomic() {
    local target="$1"
    local _dir tmpf
    _dir=$(dirname "$target")
    if [ -d "$_dir" ] && [ -w "$_dir" ]; then
        tmpf=$(mktemp "${_dir}/.u5gmax-cron-XXXXXX")
    else
        ensure_tmp_dir
        tmpf=$(mktemp "$TMP_DIR/.cron-XXXXXX")
    fi
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        trap 'rm -f -- "${tmpf:-}" 2>/dev/null || true' EXIT INT TERM
    else
        lib_register_tmp "$tmpf"
    fi
    cat > "$tmpf"
    chmod 644 "$tmpf"
    mv "$tmpf" "$target"
    chmod 644 "$target"
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        tmpf=""
    else
        lib_unregister_tmp "$tmpf"
    fi
}

write_main_cron() {
    write_cron_atomic "$CRON_FILE" << EOF
# ${APP_NAME}: LTE/5G band enforcement for UniFi U5G-Max
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
@reboot root ${DATA_DIR}/on-boot.sh >> ${LOG_FILE} 2>&1
*/2 * * * * root ${DATA_DIR}/band-fix.sh >> ${LOG_FILE} 2>&1
EOF
}

cron_needs_migration() {
    [ -f "$CRON_FILE" ] && grep -qE "^(\*/5|5) \* \* \* \* root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" 2>/dev/null
}

# Install optional persistent boot hook if /data/on_boot.d (udm-boot / unifios-utilities) exists
ensure_on_boot_hook() {
    local _hook_dir
    _hook_dir=$(dirname "$ON_BOOT_HOOK")
    [ -d "$_hook_dir" ] && [ -w "$_hook_dir" ] || return 0
    local _htmp
    _htmp=$(mktemp "${_hook_dir}/.u5gmax-hook-XXXXXX")
    lib_register_tmp "$_htmp"
    cat > "$_htmp" << EOF
#!/bin/bash
# Persistent boot hook for ${APP_NAME} (non-blocking)
[ -x "${DATA_DIR}/on-boot.sh" ] && nohup "${DATA_DIR}/on-boot.sh" >> "${LOG_FILE}" 2>&1 </dev/null &
EOF
    chmod 755 "$_htmp"
    mv "$_htmp" "$ON_BOOT_HOOK"
    chmod 755 "$ON_BOOT_HOOK"
    lib_unregister_tmp "$_htmp"
}

# --- Verified script download (HTTP fail check + bash syntax check + atomic replace) ---
download_verified_script() {
    local _url="$1" _dest="$2" _mode="${3:-755}" _tmp
    ensure_tmp_dir
    _tmp=$(mktemp "$TMP_DIR/.dl-XXXXXX")
    lib_register_tmp "$_tmp"
    if ! curl -fsSL --connect-timeout 15 --max-time 60 "$_url" -o "$_tmp"; then
        rm -f "$_tmp"
        lib_unregister_tmp "$_tmp"
        return 1
    fi
    if [ ! -s "$_tmp" ] || ! bash -n "$_tmp" 2>/dev/null; then
        rm -f "$_tmp"
        lib_unregister_tmp "$_tmp"
        return 1
    fi
    chmod "$_mode" "$_tmp"
    mv "$_tmp" "$_dest"
    chmod "$_mode" "$_dest"
    lib_unregister_tmp "$_tmp"
    return 0
}

# --- Atomic, permission-preserving config writers (always chmod 600) ---
config_write_atomic() {
    local target="$1"
    ensure_tmp_dir || return 1
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX") || return 1
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        _CWA_TMP="$tmpf"
        trap 'rm -f -- "${_CWA_TMP:-}" 2>/dev/null || true' EXIT
        trap 'rm -f -- "${_CWA_TMP:-}" 2>/dev/null || true; exit 130' INT
        trap 'rm -f -- "${_CWA_TMP:-}" 2>/dev/null || true; exit 143' TERM
    else
        lib_register_tmp "$tmpf"
    fi
    if ! chmod 600 "$tmpf" \
       || ! cat > "$tmpf" \
       || ! chmod 600 "$tmpf" \
       || ! mv "$tmpf" "$target" \
       || ! chmod 600 "$target"; then
        rm -f -- "$tmpf" 2>/dev/null || true
        if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
            _CWA_TMP=""
        else
            lib_unregister_tmp "$tmpf"
        fi
        return 1
    fi
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        _CWA_TMP=""
    else
        lib_unregister_tmp "$tmpf"
    fi
}

config_set_kv() {
    local key="$1" val="$2"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [[ "$val" != *$'\n'* && "$val" != *$'\r'* ]] || return 1
    ensure_tmp_dir
    local tmpf
    tmpf=$(mktemp "$TMP_DIR/.cfg-XXXXXX")
    lib_register_tmp "$tmpf"
    chmod 600 "$tmpf"
    if [ -f "$CONFIG" ]; then
        grep -v "^${key}=" "$CONFIG" > "$tmpf" || true
    fi
    printf '%s=%s\n' "$key" "$(shell_quote "$val")" >> "$tmpf"
    chmod 600 "$tmpf"
    mv "$tmpf" "$CONFIG"
    chmod 600 "$CONFIG"
    lib_unregister_tmp "$tmpf"
}

# --- Cron-safe timeout wrapper (uses timeout if available, clean FD-safe fallback) ---
_run_bg_timeout() {
    local _secs="$1" _out="$2" _err="$3"; shift 3
    local _rc=0
    : > "$_out"
    : > "$_err"
    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL "$_secs" "$@" < /dev/null > "$_out" 2> "$_err" || _rc=$?
    else
        "$@" < /dev/null > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep "$_secs" &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi
    return "$_rc"
}

# Run SSH with guaranteed 20s timeout; drains caller stdin before executing.
_ssh_bg() {
    local _out="$1" _err="$2"; shift 2
    ensure_run_tmp_dir
    local _rc=0 _in
    _in=$(mktemp "$RUN_TMP_DIR/.ssh-in-XXXXXX")
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        trap 'rm -f -- "${_in:-}" 2>/dev/null || true' EXIT INT TERM
    else
        lib_register_tmp "$_in"
    fi
    chmod 600 "$_in"
    cat > "$_in"
    : > "$_out"
    : > "$_err"
    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL 20 ssh "$@" < "$_in" > "$_out" 2> "$_err" || _rc=$?
    else
        ssh "$@" < "$_in" > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep 20 &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi
    rm -f "$_in"
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        _in=""
    else
        lib_unregister_tmp "$_in"
    fi
    return "$_rc"
}

json_result_ok() {
    printf '%s' "${1:-}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    sys.exit(0 if isinstance(d, dict) and isinstance(d.get("result"), dict) and not d.get("error") else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null
}

# Run ssh-keyscan with guaranteed 15s timeout.
_keyscan_bg() {
    local _ip="$1" _out="$2"
    ensure_run_tmp_dir
    local _err _rc=0
    _err=$(mktemp "$RUN_TMP_DIR/.ks-err-XXXXXX")
    lib_register_tmp "$_err"
    _run_bg_timeout 15 "$_out" "$_err" ssh-keyscan -T 10 -- "$_ip" || _rc=$?
    rm -f "$_err"
    lib_unregister_tmp "$_err"
    [ "$_rc" -eq 0 ] && [ -s "$_out" ]
}

# --- Install SSH public key on U5G-Max (supports both Dropbear uid=0 & OpenSSH) ---
modem_install_pubkey() {
    local _user="$1" _ip="$2" _pass="$3"
    local _err_var="${4:-}"
    if [ ! -f "${SSH_KEY}.pub" ]; then
        [ -f "$SSH_KEY" ] || return 1
        ssh-keygen -y -f "$SSH_KEY" > "${SSH_KEY}.pub" 2>/dev/null || return 1
        chmod 644 "${SSH_KEY}.pub"
    fi
    ensure_run_tmp_dir

    local _pf _out _err _rc=0
    _pf=$(mktemp "$RUN_TMP_DIR/.sshpass-XXXXXX")
    _out=$(mktemp "$RUN_TMP_DIR/.pk-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.pk-err-XXXXXX")
    lib_register_tmp "$_pf" "$_out" "$_err"
    chmod 600 "$_pf" "$_out" "$_err"
    printf '%s' "$_pass" > "$_pf"

    # shellcheck disable=SC2016
    local _remote_cmd='
        PUBKEY=$(cat)
        [ -n "$PUBKEY" ] || exit 1
        mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
        touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys"
        grep -qxF -- "$PUBKEY" "$HOME/.ssh/authorized_keys" || printf "%s\n" "$PUBKEY" >> "$HOME/.ssh/authorized_keys"
        if [ -d /etc/dropbear ] && [ -w /etc/dropbear ]; then
            touch /etc/dropbear/authorized_keys && chmod 600 /etc/dropbear/authorized_keys
            grep -qxF -- "$PUBKEY" /etc/dropbear/authorized_keys || printf "%s\n" "$PUBKEY" >> /etc/dropbear/authorized_keys
        fi
    '

    if command -v timeout >/dev/null 2>&1; then
        timeout -s KILL 25 sshpass -f "$_pf" ssh \
            -o IdentitiesOnly=yes \
            -o PubkeyAuthentication=no \
            -o StrictHostKeyChecking=yes \
            -o "UserKnownHostsFile=$KNOWN_HOSTS" \
            -o ConnectTimeout=10 \
            "${_user}@${_ip}" "$_remote_cmd" < "${SSH_KEY}.pub" > "$_out" 2> "$_err" || _rc=$?
    else
        sshpass -f "$_pf" ssh \
            -o IdentitiesOnly=yes \
            -o PubkeyAuthentication=no \
            -o StrictHostKeyChecking=yes \
            -o "UserKnownHostsFile=$KNOWN_HOSTS" \
            -o ConnectTimeout=10 \
            "${_user}@${_ip}" "$_remote_cmd" < "${SSH_KEY}.pub" > "$_out" 2> "$_err" &
        local _pid=$!
        (
            exec < /dev/null > /dev/null 2>&1
            _spid=""
            trap '[ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 0' TERM INT
            sleep 25 &
            _spid=$!
            wait "$_spid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
        ) &
        local _kpid=$!
        { wait "$_pid" 2>/dev/null; } || _rc=$?
        kill "$_kpid" 2>/dev/null || true
        wait "$_kpid" 2>/dev/null || true
    fi

    if [ -n "$_err_var" ]; then
        local _emsg=""
        [ -s "$_err" ] && _emsg=$(strip_nonprintable "$(tail -n 1 "$_err")")
        printf -v "$_err_var" '%s' "$_emsg"
    fi

    rm -f "$_pf" "$_out" "$_err"
    lib_unregister_tmp "$_pf" "$_out" "$_err"
    return "$_rc"
}

# --- UniFi Network PostgreSQL database helpers ---
_psql_exec() {
    local _sql="$1"
    command -v psql >/dev/null 2>&1 || return 1
    ensure_run_tmp_dir
    local _out _err _rc=0
    _out=$(mktemp "$RUN_TMP_DIR/.pg-out-XXXXXX")
    _err=$(mktemp "$RUN_TMP_DIR/.pg-err-XXXXXX")
    lib_register_tmp "$_out" "$_err"
    if command -v runuser >/dev/null 2>&1; then
        _run_bg_timeout 25 "$_out" "$_err" \
            runuser -u postgres -- env PGCONNECT_TIMEOUT=10 PGOPTIONS='-c statement_timeout=15000' \
            psql -X -q -t -A -h "$PG_HOST" -p "$PG_PORT" -d "$PG_DB" -c "$_sql" || _rc=$?
    else
        _run_bg_timeout 25 "$_out" "$_err" \
            su -s /bin/sh postgres -c \
            "PGCONNECT_TIMEOUT=10 PGOPTIONS='-c statement_timeout=15000' psql -X -q -t -A -h $(shell_quote "$PG_HOST") -p $(shell_quote "$PG_PORT") -d $(shell_quote "$PG_DB") -c $(shell_quote "$_sql")" || _rc=$?
    fi
    if [ "$_rc" -eq 0 ]; then
        tr -d '\r\n' < "$_out"
    fi
    rm -f "$_out" "$_err"
    lib_unregister_tmp "$_out" "$_err"
    return "$_rc"
}

_PG_READY=0
ensure_db_ready() {
    if [ "$_PG_READY" -eq 1 ]; then
        return 0
    fi
    local _probe=""
    _probe=$(_psql_exec "SELECT 1;" 2>/dev/null) || true
    if [ "$_probe" = "1" ]; then
        _PG_READY=1
        return 0
    fi
    return 1
}

db_label() {
    if ensure_db_ready 2>/dev/null; then
        printf 'PostgreSQL (%s:%s/%s)' "$PG_HOST" "$PG_PORT" "$PG_DB"
    else
        printf 'unreachable'
    fi
}

db_get_u5g_ip() {
    local _res=""
    _res=$(_psql_exec "SELECT COALESCE(NULLIF(ip, ''), inform_ip, '') FROM config.device WHERE model LIKE 'UMBBE%' AND adopted = true ORDER BY last_seen DESC NULLS LAST LIMIT 1;") || return 1
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_u5g_model() {
    local _res=""
    _res=$(_psql_exec "SELECT COALESCE(model, '') FROM config.device WHERE model LIKE 'UMBBE%' AND adopted = true ORDER BY last_seen DESC NULLS LAST LIMIT 1;") || return 1
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_mgmt_field() {
    local _field="$1" _res=""
    printf '%s' "$_field" | grep -qE '^[a-zA-Z0-9_]+$' || return 1
    _res=$(_psql_exec "SELECT COALESCE((SELECT s.dynamic_part->>'${_field}' FROM config.setting s JOIN config.device d ON d.site_id = s.site_id WHERE s.key = 'mgmt' AND d.model LIKE 'UMBBE%' AND d.adopted = true ORDER BY d.last_seen DESC NULLS LAST LIMIT 1), (SELECT dynamic_part->>'${_field}' FROM config.setting WHERE key = 'mgmt' LIMIT 1), '');") || return 1
    [ "$_res" = "null" ] && _res=""
    printf '%s' "$_res"
}

db_get_ssh_user()    { db_get_mgmt_field "x_ssh_username"; }
db_get_ssh_pass()    { db_get_mgmt_field "x_ssh_password"; }
db_get_ssh_enabled() { db_get_mgmt_field "x_ssh_enabled"; }

# Format a normalized numeric band list with a prefix (e.g. "1,3,20" + "B" -> "B1, B3, B20").
format_band_list() {
    local _list="${1:-}" _prefix="${2:-}" _sep="${3:-, }"
    [ -n "$_list" ] || return 0
    local -a _arr=()
    local _tok _out=""
    IFS=',' read -ra _arr <<< "$_list"
    for _tok in "${_arr[@]}"; do
        [ -n "$_tok" ] || continue
        _out="${_out:+$_out$_sep}${_prefix}${_tok}"
    done
    printf '%s' "$_out"
}

# --- Band configuration resolution (single source of truth) ---
# shellcheck disable=SC2034
resolve_band_config() {
    local _cl _csa _cnsa _fmt_lte _fmt_sa _fmt_nsa
    _cl=$(normalize_band_list "${CUSTOM_LTE:-}" 2>/dev/null) || _cl=""
    _csa=$(normalize_band_list "${CUSTOM_NR5G_SA:-}" 2>/dev/null) || _csa=""
    _cnsa=$(normalize_band_list "${CUSTOM_NR5G_NSA:-}" 2>/dev/null) || _cnsa=""
    if [ -z "$_cl" ]; then
        BAND_SUMMARY=""
        REQUIRED_MODE=""
        LTE_REQUIRED=""
        NR5G_SA_REQUIRED=""
        NR5G_NSA_REQUIRED=""
        return 1
    fi
    LTE_REQUIRED="$_cl"
    NR5G_SA_REQUIRED="$_csa"
    NR5G_NSA_REQUIRED="$_cnsa"
    _fmt_lte=$(format_band_list "$LTE_REQUIRED" "B" ",")
    _fmt_sa=$(format_band_list "$NR5G_SA_REQUIRED" "n" ",")
    _fmt_nsa=$(format_band_list "$NR5G_NSA_REQUIRED" "n" ",")
    if [ -z "$NR5G_SA_REQUIRED" ] && [ -z "$NR5G_NSA_REQUIRED" ]; then
        REQUIRED_MODE="lte"
        BAND_SUMMARY="LTE: ${_fmt_lte} | 5G: off"
    else
        REQUIRED_MODE="5gnr,lte"
        if [ "$NR5G_SA_REQUIRED" = "$NR5G_NSA_REQUIRED" ]; then
            BAND_SUMMARY="LTE: ${_fmt_lte} | 5G: ${_fmt_nsa}"
        else
            BAND_SUMMARY="LTE: ${_fmt_lte} | SA: ${_fmt_sa:-none} | NSA: ${_fmt_nsa:-none}"
        fi
    fi
    return 0
}

# --- Interactive TTY reader (works safely with curl | bash; returns non-zero on EOF) ---
read_tty() {
    local _var="$1" _prompt="${2:-}"
    if [ -n "$_prompt" ]; then
        printf '%s' "$_prompt" >&2
    fi
    if ( : < /dev/tty ) 2>/dev/null; then
        IFS= read -r "${_var?}" < /dev/tty
    else
        IFS= read -r "${_var?}"
    fi
}

# --- Interactive Band Builder ---
# Allows toggling common LTE & 5G NR bands, adding/toggling custom bands via '+'
# or direct B<num>/n<num> input, and optionally splitting 5G SA / 5G NSA lists.
# Sets CUSTOM_LTE, CUSTOM_NR5G_SA, CUSTOM_NR5G_NSA and resolves band config on confirm.
# Returns 0 on confirm, 1 on cancel/EOF (leaving existing config vars untouched).
prompt_band_builder() {
    local _C='\033[0;36m' _G='\033[0;32m' _Y='\033[1;33m' _R='\033[0;31m'
    local _W='\033[1;37m' _DIM='\033[2m' _BOLD='\033[1m' _NC='\033[0m'

    local _lte_bands="1,3,7,8,20,28,32"
    local _sa_bands="1,78"
    local _nsa_bands="1,78"
    local _nr_bands="1,78"
    local _nr_split=0

    # Pre-seed from existing selection if available
    local _seed_lte
    _seed_lte=$(normalize_band_list "${CUSTOM_LTE:-}" 2>/dev/null) || _seed_lte=""
    if [ -n "$_seed_lte" ]; then
        _lte_bands="$_seed_lte"
        _sa_bands=$(normalize_band_list "${CUSTOM_NR5G_SA:-}" 2>/dev/null) || _sa_bands=""
        _nsa_bands=$(normalize_band_list "${CUSTOM_NR5G_NSA:-}" 2>/dev/null) || _nsa_bands=""
        if [ "$_sa_bands" != "$_nsa_bands" ]; then
            _nr_split=1
            local _union_raw=""
            [ -n "$_sa_bands" ] && _union_raw="$_sa_bands"
            [ -n "$_nsa_bands" ] && _union_raw="${_union_raw:+$_union_raw,}$_nsa_bands"
            _nr_bands=$(normalize_band_list "$_union_raw" 2>/dev/null) || _nr_bands=""
        else
            _nr_split=0
            _nr_bands="$_sa_bands"
        fi
    fi

    _bb_box_center() {
        local _text="${1:-}" _width=74 _len _left _right
        _len=${#_text}
        if [ "$_len" -ge "$_width" ]; then
            printf '║%s║\n' "${_text:0:_width}" >&2
            return 0
        fi
        _left=$(( (_width - _len) / 2 ))
        _right=$(( _width - _len - _left ))
        printf '║%*s%s%*s║\n' "$_left" "" "$_text" "$_right" "" >&2
    }

    _bb_csv_has() {
        local _csv=",${1:-}," _val="${2:-}"
        [[ "$_csv" == *",${_val},"* ]]
    }

    _bb_csv_add() {
        local _csv="${1:-}" _val="${2:-}"
        if [ -z "$_csv" ]; then
            normalize_band_list "$_val" 2>/dev/null || true
        else
            normalize_band_list "${_csv},${_val}" 2>/dev/null || true
        fi
    }

    _bb_csv_remove() {
        local _csv="${1:-}" _val="${2:-}" _res="" _t
        local -a _arr=()
        IFS=',' read -ra _arr <<< "$_csv"
        for _t in "${_arr[@]}"; do
            [ -n "$_t" ] || continue
            [ "$_t" = "$_val" ] && continue
            _res="${_res:+$_res,}$_t"
        done
        printf '%s' "$_res"
    }

    _bb_csv_toggle() {
        local _csv="${1:-}" _val="${2:-}"
        if _bb_csv_has "$_csv" "$_val"; then
            _bb_csv_remove "$_csv" "$_val"
        else
            _bb_csv_add "$_csv" "$_val"
        fi
    }

    _bb_csv_count() {
        local _csv="${1:-}"
        [ -n "$_csv" ] || { printf '0'; return 0; }
        local -a _arr=()
        IFS=',' read -ra _arr <<< "$_csv"
        printf '%d' "${#_arr[@]}"
    }

    # Interactive band picker for LTE or 5G NR (unified, SA, or NSA).
    # Args: <kind:lte|nr> <title> <subtitle> <next_label> <back_label> <require_nonempty:0|1> <empty_hint> <cur_csv> <out_var>
    # Returns: 0=next/confirm, 2=cancel, 3=back
    _bb_pick_bands() {
        local _kind="$1" _title="$2" _subtitle="$3" _next_lbl="$4" _back_lbl="$5"
        local _req_nonempty="$6" _empty_hint="$7" _active="$8" _out_var="$9"

        local _prefix _example _band_label _clear_lbl
        local -a _preset_nums=() _preset_freqs=() _preset_descs=()
        if [ "$_kind" = "lte" ]; then
            _prefix="B"
            _example="B38"
            _band_label="LTE"
            _clear_lbl="Clear"
            _preset_nums=(1 3 7 8 20 28 32)
            _preset_freqs=("2100 MHz" "1800 MHz" "2600 MHz" " 900 MHz" " 800 MHz" " 700 MHz" "1500 MHz")
            _preset_descs=(
                "Mid-band capacity, legacy 4G-only sites"
                "Primary mid-band (20+10 MHz)"
                "High-band capacity"
                "Low-band coverage & CA"
                "Low-band coverage & NSA anchor"
                "Low-band coverage & indoor penetration"
                "Supplemental Downlink (SDL)"
            )
        else
            _prefix="n"
            _example="n41"
            _band_label="5G NR"
            if [ "$_empty_hint" = "4G/LTE-only mode" ]; then
                _clear_lbl="Clear (4G-only)"
            else
                _clear_lbl="Clear"
            fi
            _preset_nums=(1 3 7 8 20 28 78)
            _preset_freqs=("2100 MHz" "1800 MHz" "2600 MHz" " 900 MHz" " 800 MHz" " 700 MHz" "3600 MHz")
            _preset_descs=(
                "Mid-band 5G NR"
                "Mid-band 5G NR / DSS"
                "High-band 5G NR capacity"
                "Low-band coverage"
                "Low-band coverage"
                "Low-band, long range & strong uplink"
                "High-band C-Band, fastest if available"
            )
        fi

        local _preset_csv
        _preset_csv=$(IFS=','; printf '%s' "${_preset_nums[*]}")

        # Collect any initial non-preset bands so they stay visible in the Custom section
        local _custom_csv="" _tok
        if [ -n "$_active" ]; then
            local -a _init_arr=()
            IFS=',' read -ra _init_arr <<< "$_active"
            for _tok in "${_init_arr[@]}"; do
                [ -n "$_tok" ] || continue
                if ! _bb_csv_has "$_preset_csv" "$_tok"; then
                    _custom_csv=$(_bb_csv_add "$_custom_csv" "$_tok")
                fi
            done
        fi

        local _msg="" _msg_color=""
        while true; do
            local -a _custom_arr=()
            if [ -n "$_custom_csv" ]; then
                IFS=',' read -ra _custom_arr <<< "$_custom_csv"
            fi
            local _total_items=$(( ${#_preset_nums[@]} + ${#_custom_arr[@]} ))

            [ -t 2 ] && clear >&2 2>/dev/null || true
            printf '%b' "$_C" >&2
            printf '╔══════════════════════════════════════════════════════════════════════════╗\n' >&2
            _bb_box_center "$_title"
            printf '╠══════════════════════════════════════════════════════════════════════════╣\n' >&2
            printf '%b' "$_NC" >&2
            printf '  %s\n\n' "$_subtitle" >&2

            printf '  %bCommon %s Bands:%b\n' "$_BOLD" "$_band_label" "$_NC" >&2
            local _i _num _bname
            for _i in "${!_preset_nums[@]}"; do
                _num="${_preset_nums[$_i]}"
                _bname="${_prefix}${_num}"
                if _bb_csv_has "$_active" "$_num"; then
                    printf '    %b[✓]%b %2d) %b%-4s%b  %s   %s\n' \
                        "$_G" "$_NC" "$((_i + 1))" "$_W" "$_bname" "$_NC" "${_preset_freqs[$_i]}" "${_preset_descs[$_i]}" >&2
                else
                    printf '    %b[ ]%b %2d) %b%-4s  %s   %s%b\n' \
                        "$_DIM" "$_NC" "$((_i + 1))" "$_DIM" "$_bname" "${_preset_freqs[$_i]}" "${_preset_descs[$_i]}" "$_NC" >&2
                fi
            done

            printf '\n  %bCustom %s Bands:%b\n' "$_BOLD" "$_band_label" "$_NC" >&2
            if [ "${#_custom_arr[@]}" -eq 0 ]; then
                printf '    %b(none — press '\''+'\'' to add, or enter e.g. %s)%b\n' "$_DIM" "$_example" "$_NC" >&2
            else
                local _idx
                for _i in "${!_custom_arr[@]}"; do
                    _num="${_custom_arr[$_i]}"
                    _idx=$(( ${#_preset_nums[@]} + _i + 1 ))
                    _bname="${_prefix}${_num}"
                    if _bb_csv_has "$_active" "$_num"; then
                        printf '    %b[✓]%b %2d) %b%-4s%b  Custom band\n' \
                            "$_G" "$_NC" "$_idx" "$_W" "$_bname" "$_NC" >&2
                    else
                        printf '    %b[ ]%b %2d) %b%-4s  Custom band%b\n' \
                            "$_DIM" "$_NC" "$_idx" "$_DIM" "$_bname" "$_NC" >&2
                    fi
                done
            fi

            if [ -n "$_msg" ]; then
                printf '\n  %b%s%b\n' "$_msg_color" "$_msg" "$_NC" >&2
            else
                printf '\n' >&2
            fi

            local _cnt _fmt_active _active_lbl
            _cnt=$(_bb_csv_count "$_active")
            _active_lbl="LTE"
            [ "$_kind" = "nr" ] && _active_lbl="5G"
            if [ -n "$_active" ]; then
                _fmt_active=$(format_band_list "$_active" "$_prefix" ", ")
                printf '  %bActive %s (%d):%b %b%s%b\n' "$_W" "$_active_lbl" "$_cnt" "$_NC" "$_C" "$_fmt_active" "$_NC" >&2
            else
                printf '  %bActive %s (0):%b %b(none — %s)%b\n' "$_W" "$_active_lbl" "$_NC" "$_Y" "$_empty_hint" "$_NC" >&2
            fi

            printf '%b' "$_C" >&2
            printf '╠══════════════════════════════════════════════════════════════════════════╣\n' >&2
            printf '%b' "$_NC" >&2
            printf '  %b[1-%d]%b Toggle   %b[+]%b Add custom band   %b[a]%b All   %b[x]%b %s\n' \
                "$_W" "$_total_items" "$_NC" "$_W" "$_NC" "$_W" "$_NC" "$_W" "$_NC" "$_clear_lbl" >&2
            if [ -n "$_back_lbl" ]; then
                printf '  %b[Enter]%b %s   %b[<]%b %s   %b[q]%b Cancel\n' \
                    "$_W" "$_NC" "$_next_lbl" "$_W" "$_NC" "$_back_lbl" "$_W" "$_NC" >&2
            else
                printf '  %b[Enter]%b %s   %b[q]%b Cancel\n' \
                    "$_W" "$_NC" "$_next_lbl" "$_W" "$_NC" >&2
            fi
            printf '%b' "$_C" >&2
            printf '╚══════════════════════════════════════════════════════════════════════════╝\n' >&2
            printf '%b' "$_NC" >&2

            local _prompt
            if [ -n "$_back_lbl" ]; then
                _prompt="  Action [1-${_total_items}, ${_prefix}<num>, +, a, x, Enter, <, q]: "
            else
                _prompt="  Action [1-${_total_items}, ${_prefix}<num>, +, a, x, Enter, q]: "
            fi

            local _in=""
            printf '\n' >&2
            if ! read_tty _in "$_prompt"; then
                printf '\n' >&2
                return 2
            fi

            _msg=""
            _msg_color=""

            local _trimmed
            _trimmed=$(printf '%s' "$_in" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            if [ -z "$_trimmed" ]; then
                if [ "$_req_nonempty" -eq 1 ] && [ -z "$_active" ]; then
                    _msg="✗ Select at least one LTE band (required for 5G NSA & SA fallback)."
                    _msg_color="$_R"
                    continue
                fi
                printf -v "$_out_var" '%s' "$_active"
                return 0
            fi

            local _lower_whole
            _lower_whole=$(printf '%s' "$_trimmed" | tr '[:upper:]' '[:lower:]')
            case "$_lower_whole" in
                q|quit|cancel)
                    return 2
                    ;;
                "<"|back)
                    if [ -n "$_back_lbl" ]; then
                        printf -v "$_out_var" '%s' "$_active"
                        return 3
                    fi
                    ;;
            esac

            # Guided custom band addition when user enters '+' (or '+ 38,40')
            local _add_input="" _do_add=0
            if [ "$_trimmed" = "+" ] || [ "$_lower_whole" = "add" ] || [ "$_lower_whole" = "c" ]; then
                _do_add=1
                local _ex_nums="38 or B38, B40"
                [ "$_kind" = "nr" ] && _ex_nums="41 or n41, n77"
                if ! read_tty _add_input "  Add custom ${_band_label} band(s) (e.g. ${_ex_nums} — Enter to cancel): "; then
                    printf '\n' >&2
                    return 2
                fi
            elif [[ "$_trimmed" == +* ]]; then
                _do_add=1
                _add_input="${_trimmed#+}"
            fi

            if [ "$_do_add" -eq 1 ]; then
                local _add_norm
                _add_norm=$(printf '%s' "$_add_input" | tr '[:upper:]' '[:lower:]' | tr ',' ' ')
                if [ -z "$(printf '%s' "$_add_norm" | tr -d '[:space:]')" ]; then
                    continue
                fi
                local -a _add_tokens=()
                local _at _anum _added_custom="" _enabled_preset="" _bad_add=""
                IFS=$' \t' read -ra _add_tokens <<< "$_add_norm"
                for _at in "${_add_tokens[@]}"; do
                    [ -n "$_at" ] || continue
                    # Strip optional B/n prefix matching the current radio type
                    if [ "$_kind" = "lte" ]; then
                        _anum="${_at#b}"
                    else
                        _anum="${_at#n}"
                    fi
                    if [[ "$_anum" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$_anum))" -ge 1 ] && [ "$((10#$_anum))" -le 255 ]; then
                        _anum=$((10#$_anum))
                        _active=$(_bb_csv_add "$_active" "$_anum")
                        if _bb_csv_has "$_preset_csv" "$_anum"; then
                            _enabled_preset=$(_bb_csv_add "$_enabled_preset" "$_anum")
                        else
                            _custom_csv=$(_bb_csv_add "$_custom_csv" "$_anum")
                            _added_custom=$(_bb_csv_add "$_added_custom" "$_anum")
                        fi
                    else
                        _bad_add="${_bad_add:+$_bad_add, }$_at"
                    fi
                done
                local -a _parts=()
                if [ -n "$_added_custom" ]; then
                    _parts+=("Added: $(format_band_list "$_added_custom" "$_prefix" ", ")")
                fi
                if [ -n "$_enabled_preset" ]; then
                    _parts+=("Enabled preset: $(format_band_list "$_enabled_preset" "$_prefix" ", ")")
                fi
                if [ -n "$_bad_add" ]; then
                    _parts+=("Ignored invalid (allowed 1-255): $_bad_add")
                    _msg_color="$_Y"
                else
                    _msg_color="$_G"
                fi
                if [ "${#_parts[@]}" -gt 0 ]; then
                    local _joined="" _p
                    for _p in "${_parts[@]}"; do
                        _joined="${_joined:+$_joined · }$_p"
                    done
                    if [ -n "$_bad_add" ]; then
                        _msg="⚠ $_joined"
                    else
                        _msg="✓ $_joined"
                    fi
                fi
                continue
            fi

            # Standard multi-token toggle / command parsing
            local _norm_in
            _norm_in=$(printf '%s' "$_trimmed" | tr '[:upper:]' '[:lower:]' | tr ',' ' ')
            if [ -z "$(printf '%s' "$_norm_in" | tr -d '[:space:]')" ]; then
                continue
            fi
            local -a _items=()
            local _item _warn_msgs="" _info_added=""
            IFS=$' \t' read -ra _items <<< "$_norm_in"
            for _item in "${_items[@]}"; do
                [ -n "$_item" ] || continue
                if [[ "$_item" =~ ^[0-9]{1,3}$ ]]; then
                    local _nidx=$((10#$_item))
                    if [ "$_nidx" -ge 1 ] && [ "$_nidx" -le "${#_preset_nums[@]}" ]; then
                        local _pnum="${_preset_nums[$((_nidx - 1))]}"
                        _active=$(_bb_csv_toggle "$_active" "$_pnum")
                    elif [ "$_nidx" -gt "${#_preset_nums[@]}" ] && [ "$_nidx" -le "$_total_items" ]; then
                        local _cnum="${_custom_arr[$((_nidx - ${#_preset_nums[@]} - 1))]}"
                        _active=$(_bb_csv_toggle "$_active" "$_cnum")
                    elif [ "$_nidx" -ge 1 ] && [ "$_nidx" -le 255 ]; then
                        _warn_msgs="${_warn_msgs:+$_warn_msgs · }Use '+' or '${_prefix}${_nidx}' to add band ${_prefix}${_nidx}"
                    else
                        _warn_msgs="${_warn_msgs:+$_warn_msgs · }Invalid choice: $_item"
                    fi
                    continue
                fi

                case "$_item" in
                    a|all)
                        _active="$_preset_csv"
                        if [ -n "$_custom_csv" ]; then
                            _active=$(_bb_csv_add "$_active" "$_custom_csv")
                        fi
                        ;;
                    x|clear|none)
                        _active=""
                        ;;
                    *)
                        local _matched_band=0 _bnum=""
                        if [ "$_kind" = "lte" ] && [[ "$_item" == b[0-9]* ]]; then
                            _bnum="${_item#b}"
                            _matched_band=1
                        elif [ "$_kind" = "nr" ] && [[ "$_item" == n[0-9]* ]]; then
                            _bnum="${_item#n}"
                            _matched_band=1
                        fi
                        if [ "$_matched_band" -eq 1 ]; then
                            if [[ "$_bnum" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$_bnum))" -ge 1 ] && [ "$((10#$_bnum))" -le 255 ]; then
                                _bnum=$((10#$_bnum))
                                if _bb_csv_has "$_preset_csv" "$_bnum"; then
                                    _active=$(_bb_csv_toggle "$_active" "$_bnum")
                                elif _bb_csv_has "$_custom_csv" "$_bnum"; then
                                    _active=$(_bb_csv_toggle "$_active" "$_bnum")
                                else
                                    _custom_csv=$(_bb_csv_add "$_custom_csv" "$_bnum")
                                    _active=$(_bb_csv_add "$_active" "$_bnum")
                                    _info_added=$(_bb_csv_add "$_info_added" "$_bnum")
                                fi
                            else
                                _warn_msgs="${_warn_msgs:+$_warn_msgs · }Invalid band: $_item (allowed 1-255)"
                            fi
                        else
                            _warn_msgs="${_warn_msgs:+$_warn_msgs · }Unknown option: $_item"
                        fi
                        ;;
                esac
            done

            if [ -n "$_warn_msgs" ]; then
                _msg="⚠ $_warn_msgs"
                _msg_color="$_Y"
            elif [ -n "$_info_added" ]; then
                _msg="✓ Added: $(format_band_list "$_info_added" "$_prefix" ", ")"
                _msg_color="$_G"
            fi
        done
    }

    local _step="lte" _sa_back="lte" _rev_msg=""
    while true; do
        case "$_step" in
            lte)
                local _rc=0
                local _lte_title="Interactive Band Builder - Step 1/2: LTE"
                local _lte_next="Next (5G NR)"
                if [ "$_nr_split" -eq 1 ]; then
                    _lte_title="Interactive Band Builder - Step 1/3: LTE"
                    _lte_next="Next (5G SA)"
                fi
                _bb_pick_bands \
                    "lte" \
                    "$_lte_title" \
                    "Select 4G/LTE bands (at least 1 required for 5G NSA & SA fallback):" \
                    "$_lte_next" \
                    "" \
                    1 \
                    "select at least one LTE band" \
                    "$_lte_bands" \
                    _lte_bands || _rc=$?
                if [ "$_rc" -ne 0 ]; then
                    return 1
                fi
                if [ "$_nr_split" -eq 1 ]; then
                    _sa_back="lte"
                    _step="sa"
                else
                    _step="nr"
                fi
                ;;
            nr)
                local _rc=0
                _bb_pick_bands \
                    "nr" \
                    "Interactive Band Builder - Step 2/2: 5G NR" \
                    "Select allowed 5G NR bands (leave empty for 4G/LTE-only mode):" \
                    "Review" \
                    "Back to LTE" \
                    0 \
                    "4G/LTE-only mode" \
                    "$_nr_bands" \
                    _nr_bands || _rc=$?
                if [ "$_rc" -eq 3 ]; then
                    _step="lte"
                    continue
                elif [ "$_rc" -ne 0 ]; then
                    return 1
                fi
                _sa_bands="$_nr_bands"
                _nsa_bands="$_nr_bands"
                _nr_split=0
                _rev_msg=""
                _step="review"
                ;;
            sa)
                local _rc=0
                local _sa_back_lbl="Back to LTE"
                [ "$_sa_back" = "review" ] && _sa_back_lbl="Back to Review"
                _bb_pick_bands \
                    "nr" \
                    "Interactive Band Builder - Step 2/3: 5G SA" \
                    "Select allowed 5G SA (Standalone) bands (leave empty for none):" \
                    "Next (5G NSA)" \
                    "$_sa_back_lbl" \
                    0 \
                    "5G SA disabled" \
                    "$_sa_bands" \
                    _sa_bands || _rc=$?
                if [ "$_rc" -eq 3 ]; then
                    if [ "$_sa_back" = "review" ]; then
                        if [ "$_sa_bands" = "$_nsa_bands" ]; then
                            _nr_split=0
                            _nr_bands="$_sa_bands"
                        else
                            _nr_split=1
                        fi
                        _rev_msg=""
                    fi
                    _step="$_sa_back"
                    continue
                elif [ "$_rc" -ne 0 ]; then
                    return 1
                fi
                _step="nsa"
                ;;
            nsa)
                local _rc=0
                _bb_pick_bands \
                    "nr" \
                    "Interactive Band Builder - Step 3/3: 5G NSA" \
                    "Select allowed 5G NSA (Non-Standalone) bands (leave empty for none):" \
                    "Review" \
                    "Back to 5G SA" \
                    0 \
                    "5G NSA disabled" \
                    "$_nsa_bands" \
                    _nsa_bands || _rc=$?
                if [ "$_rc" -eq 3 ]; then
                    _step="sa"
                    continue
                elif [ "$_rc" -ne 0 ]; then
                    return 1
                fi
                if [ "$_sa_bands" = "$_nsa_bands" ]; then
                    _nr_split=0
                    _nr_bands="$_sa_bands"
                else
                    _nr_split=1
                fi
                _rev_msg=""
                _step="review"
                ;;
            review)
                if [ "$_sa_bands" = "$_nsa_bands" ]; then
                    _nr_split=0
                    _nr_bands="$_sa_bands"
                else
                    _nr_split=1
                fi
                local _rmode _rmode_note _disp_lte _disp_sa _disp_nsa _sa_col _nsa_col
                if [ -z "$_sa_bands" ] && [ -z "$_nsa_bands" ]; then
                    _rmode="lte"
                    _rmode_note="4G/LTE-only mode"
                else
                    _rmode="5gnr,lte"
                    _rmode_note="3G/WCDMA disabled"
                fi
                _disp_lte=$(format_band_list "$_lte_bands" "B" ", ")
                _disp_sa=$(format_band_list "$_sa_bands" "n" ", ")
                _disp_nsa=$(format_band_list "$_nsa_bands" "n" ", ")
                _sa_col="$_DIM"
                _nsa_col="$_DIM"
                [ -n "$_disp_sa" ] && _sa_col="$_C"
                [ -n "$_disp_nsa" ] && _nsa_col="$_C"

                [ -t 2 ] && clear >&2 2>/dev/null || true
                printf '%b' "$_C" >&2
                printf '╔══════════════════════════════════════════════════════════════════════════╗\n' >&2
                _bb_box_center "Interactive Band Builder - Review & Confirm"
                printf '╠══════════════════════════════════════════════════════════════════════════╣\n' >&2
                printf '%b' "$_NC" >&2
                printf '  %bRadio mode:%b     %s %b(%s)%b\n' "$_W" "$_NC" "$_rmode" "$_DIM" "$_rmode_note" "$_NC" >&2
                printf '  %b4G/LTE bands:%b   %b%s%b\n' "$_W" "$_NC" "$_C" "$_disp_lte" "$_NC" >&2
                printf '  %b5G SA bands:%b    %b%s%b\n' "$_W" "$_NC" "$_sa_col" "${_disp_sa:-(none)}" "$_NC" >&2
                if [ "$_sa_bands" = "$_nsa_bands" ] && [ -n "$_nsa_bands" ]; then
                    printf '  %b5G NSA bands:%b   %b%s%b  %b(same as SA)%b\n' "$_W" "$_NC" "$_C" "$_disp_nsa" "$_NC" "$_DIM" "$_NC" >&2
                else
                    printf '  %b5G NSA bands:%b   %b%s%b\n' "$_W" "$_NC" "$_nsa_col" "${_disp_nsa:-(none)}" "$_NC" >&2
                fi
                if [ -n "$_rev_msg" ]; then
                    printf '\n  %b%s%b\n' "$_Y" "$_rev_msg" "$_NC" >&2
                fi
                printf '%b' "$_C" >&2
                printf '╠══════════════════════════════════════════════════════════════════════════╣\n' >&2
                printf '%b' "$_NC" >&2
                printf '  %b[Enter / y]%b Save configuration\n' "$_G" "$_NC" >&2
                if [ "$_nr_split" -eq 0 ]; then
                    printf '  %b[s]%b Configure 5G SA & NSA separately\n' "$_W" "$_NC" >&2
                    printf '  %b[1]%b Edit LTE bands   %b[2]%b Edit 5G bands   %b[q]%b Cancel\n' \
                        "$_W" "$_NC" "$_W" "$_NC" "$_W" "$_NC" >&2
                else
                    printf '  %b[1]%b Edit LTE   %b[2]%b Edit 5G SA   %b[3]%b Edit 5G NSA   %b[q]%b Cancel\n' \
                        "$_W" "$_NC" "$_W" "$_NC" "$_W" "$_NC" "$_W" "$_NC" >&2
                fi
                printf '%b' "$_C" >&2
                printf '╚══════════════════════════════════════════════════════════════════════════╝\n' >&2
                printf '%b' "$_NC" >&2

                local _rev_prompt _rev_in=""
                if [ "$_nr_split" -eq 0 ]; then
                    _rev_prompt="  Confirm [Enter/y, s, 1, 2, q]: "
                else
                    _rev_prompt="  Confirm [Enter/y, 1, 2, 3, q]: "
                fi
                printf '\n' >&2
                if ! read_tty _rev_in "$_rev_prompt"; then
                    printf '\n' >&2
                    return 1
                fi
                _rev_msg=""
                _rev_in=$(printf '%s' "$_rev_in" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
                case "$_rev_in" in
                    ""|y|yes)
                        CUSTOM_LTE="$_lte_bands"
                        CUSTOM_NR5G_SA="$_sa_bands"
                        CUSTOM_NR5G_NSA="$_nsa_bands"
                        resolve_band_config || return 1
                        return 0
                        ;;
                    1)
                        _step="lte"
                        ;;
                    2)
                        if [ "$_nr_split" -eq 0 ]; then
                            _step="nr"
                        else
                            _sa_back="review"
                            _step="sa"
                        fi
                        ;;
                    3)
                        if [ "$_nr_split" -eq 1 ]; then
                            _step="nsa"
                        else
                            _rev_msg="⚠ Unknown option: $_rev_in"
                        fi
                        ;;
                    s)
                        _sa_back="review"
                        _nr_split=1
                        _step="sa"
                        ;;
                    q|quit|cancel|n|no)
                        return 1
                        ;;
                    *)
                        _rev_msg="⚠ Unknown option: $_rev_in"
                        ;;
                esac
                ;;
        esac
    done
}
