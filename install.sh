#!/bin/bash
# u5gmax-bandfixer installer
# Based on u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.
# Run directly from your UniFi Cloud Gateway shell:
#   curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5gmax-bandfixer/main/install.sh | bash
# Or locally from a cloned repository:
#   bash install.sh

set -euo pipefail

_KH_TMP=""
_STAGE_DIR=""
cleanup_installer() {
    [ -n "${_KH_TMP:-}" ] && rm -f -- "$_KH_TMP" 2>/dev/null || true
    [ -n "${_STAGE_DIR:-}" ] && rm -rf -- "${_STAGE_DIR:?}" 2>/dev/null || true
    if declare -F lib_cleanup_tmp >/dev/null 2>&1; then
        lib_cleanup_tmp
    fi
}
trap cleanup_installer EXIT INT TERM

# Wrap the entire script in main() so bash reads the full stream before executing
# when invoked via `curl ... | bash`.
main() {
    local REPO_OWNER="ManuelDrescher"
    local REPO_NAME="u5gmax-bandfixer"
    local REPO_BRANCH="${REPO_BRANCH:-main}"
    if [[ ! "$REPO_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$REPO_BRANCH" == *..* ]]; then
        REPO_BRANCH="main"
    fi
    local REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"
    local DATA_DIR="/data/u5gmax-bandfixer"
    local RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BOLD='\033[1m' NC='\033[0m'

    msg()  { printf '%b%s%b\n' "$BOLD" "$*" "$NC"; }
    ok()   { printf '%b✓ %s%b\n' "$GREEN" "$*" "$NC"; }
    warn() { printf '%b⚠ %s%b\n' "$YELLOW" "$*" "$NC"; }
    die()  { printf '%b✗ ERROR: %s%b\n' "$RED" "$*" "$NC" >&2; exit 1; }

    msg ""
    msg "=== u5gmax-bandfixer installer ==="
    msg ""

    # --- Prerequisite checks ---
    [ "$(id -u)" -eq 0 ] || die "Must be run as root."
    command -v ssh         >/dev/null 2>&1 || die "ssh not found."
    command -v ssh-keygen  >/dev/null 2>&1 || die "ssh-keygen not found."
    command -v ssh-keyscan >/dev/null 2>&1 || die "ssh-keyscan not found."
    command -v python3     >/dev/null 2>&1 || die "python3 not found."

    mkdir -p "$DATA_DIR"
    touch "$DATA_DIR/.write_test" 2>/dev/null || die "Cannot write to $DATA_DIR (check /data mount)."
    rm -f "$DATA_DIR/.write_test"

    # --- Locate source: local checkout or remote GitHub download (curl | bash) ---
    local INSTALLER_DIR="" USE_LOCAL=0
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        INSTALLER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
        if [ -n "$INSTALLER_DIR" ] && [ -f "$INSTALLER_DIR/lib.sh" ]; then
            USE_LOCAL=1
        fi
    fi

    if [ "$USE_LOCAL" -eq 1 ]; then
        ok "Install source: local ($INSTALLER_DIR)"
        # shellcheck source=lib.sh
        source "$INSTALLER_DIR/lib.sh"
        refresh_repo_urls
    else
        command -v curl >/dev/null 2>&1 || die "curl not found (required for remote installation)."
        msg "Downloading lib.sh from GitHub (${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH})..."
        _STAGE_DIR=$(mktemp -d /tmp/.u5gmax-stage-XXXXXX)
        chmod 700 "$_STAGE_DIR"
        if ! curl -fsSL --connect-timeout 15 --max-time 60 "${REPO_RAW_BASE}/lib.sh" -o "${_STAGE_DIR}/lib.sh"; then
            die "Failed to download lib.sh (${REPO_RAW_BASE}/lib.sh). Ensure the repository is public and pushed to branch '${REPO_BRANCH}'."
        fi
        if [ ! -s "${_STAGE_DIR}/lib.sh" ] || ! bash -n "${_STAGE_DIR}/lib.sh" 2>/dev/null; then
            die "Downloaded lib.sh is empty or failed syntax validation."
        fi
        # shellcheck source=lib.sh
        source "${_STAGE_DIR}/lib.sh"
        refresh_repo_urls
        ok "Install source: GitHub (${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH})"
    fi

    ensure_tmp_dir
    ensure_run_tmp_dir

    # --- Verify UniFi PostgreSQL database ---
    msg "Checking UniFi PostgreSQL database..."
    if ! command -v psql >/dev/null 2>&1; then
        die "psql not found — UniFi Network with PostgreSQL is required."
    fi
    if ! ensure_db_ready 2>/dev/null; then
        die "PostgreSQL ($PG_HOST:$PG_PORT/$PG_DB) is not reachable."
    fi
    ok "Database connected: $(db_label)"
    msg ""

    # --- Configure bands via Interactive Band Builder (reads safely from /dev/tty) ---
    if [ -f "$CONFIG" ]; then
        CUSTOM_LTE=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${CUSTOM_LTE:-}"
        )
        CUSTOM_NR5G_SA=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${CUSTOM_NR5G_SA:-}"
        )
        CUSTOM_NR5G_NSA=$(
            # shellcheck source=/dev/null
            source "$CONFIG" 2>/dev/null || true
            printf '%s' "${CUSTOM_NR5G_NSA:-}"
        )
    fi
    msg "Configure your LTE / 5G bands using the Interactive Band Builder:"
    prompt_band_builder || die "Band selection cancelled."

    ok "Bands: $BAND_SUMMARY (Mode: $REQUIRED_MODE | LTE: $LTE_REQUIRED | 5G SA: ${NR5G_SA_REQUIRED:-none} | 5G NSA: ${NR5G_NSA_REQUIRED:-none})"
    msg ""

    # --- Ensure sshpass is available ---
    if ! command -v sshpass >/dev/null 2>&1; then
        warn "sshpass not found — attempting install via apt-get..."
        apt-get update -qq < /dev/null 2>/dev/null || true
        apt-get install -y -qq sshpass < /dev/null 2>/dev/null || \
            die "Failed to install sshpass. Run manually: apt-get update && apt-get install -y sshpass"
    fi
    ok "sshpass available"

    # --- Read device SSH credentials from UniFi DB ---
    msg "Reading device SSH credentials from UniFi (PostgreSQL)..."
    local SSH_ENABLED SSH_USER SSH_PASS
    SSH_ENABLED=$(db_get_ssh_enabled 2>/dev/null) || SSH_ENABLED=""
    if [ "$SSH_ENABLED" = "false" ]; then
        warn "x_ssh_enabled is 'false' in UniFi — enable Device SSH under Settings -> Updates -> Application \"Network\" -> Device Updates -> Device SSH Authentication if login fails."
    fi

    SSH_USER=$(db_get_ssh_user 2>/dev/null) || SSH_USER=""
    SSH_PASS=$(db_get_ssh_pass 2>/dev/null) || SSH_PASS=""

    [ -n "$SSH_USER" ] || die "Could not read SSH username from UniFi DB. Is Device SSH enabled?"
    [ -n "$SSH_PASS" ] || die "Could not read SSH password from UniFi DB."
    validate_ssh_user "$SSH_USER" || die "Invalid SSH username from DB: '$(strip_nonprintable "$SSH_USER")'"
    ok "SSH user: $SSH_USER"

    # --- Detect U5G-Max ---
    msg "Querying UniFi DB for U5G-Max..."
    local U5G_IP MODEM_MODEL
    U5G_IP=$(db_get_u5g_ip 2>/dev/null) || U5G_IP=""
    MODEM_MODEL=$(db_get_u5g_model 2>/dev/null) || MODEM_MODEL="UMBBE*"
    [ -n "$U5G_IP" ] || die "No adopted U5G-Max (UMBBE*) found in UniFi DB."
    validate_ip "$U5G_IP" || die "Invalid IP address from DB: '$(strip_nonprintable "$U5G_IP")'"
    ok "U5G-Max found: ${MODEM_MODEL:-UMBBE*} @ $U5G_IP"

    # --- Generate / verify SSH key pair ---
    msg "Checking SSH key..."
    if [ -f "$SSH_KEY" ]; then
        warn "SSH key already exists at $SSH_KEY — keeping existing key"
        if [ ! -f "${SSH_KEY}.pub" ]; then
            ssh-keygen -y -f "$SSH_KEY" > "${SSH_KEY}.pub"
            ok "Regenerated missing public key: ${SSH_KEY}.pub"
        fi
    else
        ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -q -C "${APP_NAME}@$(hostname)" < /dev/null
        ok "SSH key generated: $SSH_KEY"
    fi
    chmod 600 "$SSH_KEY"
    chmod 644 "${SSH_KEY}.pub"

    # --- Scan modem host key atomically ---
    msg "Scanning U5G-Max SSH host key ($U5G_IP)..."
    _KH_TMP=$(mktemp "$TMP_DIR/.kh-XXXXXX")
    if ! _keyscan_bg "$U5G_IP" "$_KH_TMP"; then
        die "Host key scan failed for $U5G_IP — is the modem reachable via SSH?"
    fi
    chmod 600 "$_KH_TMP"
    mv "$_KH_TMP" "$KNOWN_HOSTS"
    _KH_TMP=""
    chmod 600 "$KNOWN_HOSTS"
    ok "Host key stored: $KNOWN_HOSTS"

    local -a SSH_STRICT_OPTS=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

    # --- Install public key on U5G-Max (Dropbear /etc/dropbear/authorized_keys + ~/.ssh/authorized_keys) ---
    msg "Installing SSH public key on U5G-Max (${SSH_USER}@${U5G_IP})..."
    if ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null 2>/dev/null; then
        warn "SSH key already installed on U5G-Max — skipping"
    else
        local _pk_err=""
        if ! modem_install_pubkey "$SSH_USER" "$U5G_IP" "$SSH_PASS" _pk_err; then
            die "Failed to install SSH public key on U5G-Max${_pk_err:+ ($_pk_err)} — check Device SSH credentials and connectivity to $U5G_IP."
        fi

        ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "exit 0" < /dev/null || \
            die "Key-based SSH login failed after installing public key."
        ok "SSH key installed successfully"
    fi

    # --- Read SIM ICCID ---
    msg "Reading SIM ICCID from U5G-Max..."
    local ICCID
    ICCID=$(printf '{"method":"get-sim-state"}\n' \
        | ssh "${SSH_STRICT_OPTS[@]}" "${SSH_USER}@${U5G_IP}" "uiwwand-ctl" 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || ICCID=""
    ICCID=$(strip_nonprintable "$ICCID")

    [ -n "$ICCID" ] || die "Could not read ICCID — is the SIM initialized? Retry in 2 minutes."
    validate_iccid "$ICCID" || die "Unexpected ICCID format: '$ICCID'"
    ok "ICCID: $ICCID"

    # --- Write config atomically (single-quoted, chmod 600) ---
    msg "Writing configuration..."
    config_write_atomic "$CONFIG" < <(
        printf '# %s config — generated by install.sh (%s)\n' "$APP_NAME" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        printf 'REPO_BRANCH=%s\n' "$(shell_quote "$REPO_BRANCH")"
        printf 'PG_HOST=%s\n' "$(shell_quote "$PG_HOST")"
        printf 'PG_PORT=%s\n' "$(shell_quote "$PG_PORT")"
        printf 'PG_DB=%s\n' "$(shell_quote "$PG_DB")"
        printf 'SSH_USER=%s\n' "$(shell_quote "$SSH_USER")"
        printf 'SSH_PASS=%s\n' "$(shell_quote "$SSH_PASS")"
        printf 'MODEM_MODEL=%s\n' "$(shell_quote "${MODEM_MODEL:-UMBBE*}")"
        printf 'CUSTOM_LTE=%s\n' "$(shell_quote "$CUSTOM_LTE")"
        printf 'CUSTOM_NR5G_SA=%s\n' "$(shell_quote "$CUSTOM_NR5G_SA")"
        printf 'CUSTOM_NR5G_NSA=%s\n' "$(shell_quote "$CUSTOM_NR5G_NSA")"
    )

    config_write_atomic "$ICCID_CACHE_FILE" <<< "$ICCID"
    config_write_atomic "$LAST_IP_FILE" <<< "$U5G_IP"
    ok "Config written (mode 600): $CONFIG"

    # --- Install scripts to /data/ and CLI to /usr/local/sbin/ (staged atomically) ---
    msg "Installing scripts..."
    local _f _cp_tmp _pkg_stage _cli_dir
    local -a _scripts=(lib.sh band-fix.sh on-boot.sh uninstall.sh u5gmax-bandfixer.sh)
    _pkg_stage=$(mktemp -d "$TMP_DIR/.pkg-XXXXXX")
    lib_register_tmp "$_pkg_stage"

    for _f in "${_scripts[@]}"; do
        if [ "$USE_LOCAL" -eq 1 ]; then
            [ -f "$INSTALLER_DIR/$_f" ] || die "Missing local source file: $INSTALLER_DIR/$_f"
            bash -n "$INSTALLER_DIR/$_f" 2>/dev/null || die "Syntax error in $INSTALLER_DIR/$_f"
            cp "$INSTALLER_DIR/$_f" "${_pkg_stage}/${_f}"
            chmod 755 "${_pkg_stage}/${_f}"
        else
            if [ "$_f" = "lib.sh" ] && [ -f "${_STAGE_DIR}/lib.sh" ]; then
                cp "${_STAGE_DIR}/lib.sh" "${_pkg_stage}/lib.sh"
                chmod 755 "${_pkg_stage}/lib.sh"
            else
                download_verified_script "${REPO_RAW_BASE}/${_f}" "${_pkg_stage}/${_f}" 755 || \
                    die "Download or syntax verification failed: ${REPO_RAW_BASE}/${_f}"
            fi
        fi
    done

    for _f in "${_scripts[@]}"; do
        if [ "$USE_LOCAL" -eq 1 ] && [ "$INSTALLER_DIR/$_f" -ef "$DATA_DIR/$_f" ]; then
            chmod 755 "$DATA_DIR/$_f"
        else
            mv "${_pkg_stage}/${_f}" "$DATA_DIR/$_f"
            chmod 755 "$DATA_DIR/$_f"
        fi
    done
    rm -rf -- "${_pkg_stage:?}"
    lib_unregister_tmp "$_pkg_stage"

    _cli_dir=$(dirname "$CLI_DEST")
    mkdir -p "$_cli_dir"
    _cp_tmp=$(mktemp "${_cli_dir}/.u5gmax-cli-XXXXXX")
    lib_register_tmp "$_cp_tmp"
    cp "$DATA_DIR/u5gmax-bandfixer.sh" "$_cp_tmp"
    chmod 755 "$_cp_tmp"
    mv "$_cp_tmp" "$CLI_DEST"
    chmod 755 "$CLI_DEST"
    lib_unregister_tmp "$_cp_tmp"
    record_installed_version || true
    ok "Scripts installed to $DATA_DIR and $CLI_DEST"

    # --- Install cron job (+ optional /data/on_boot.d hook) ---
    msg "Installing cron job..."
    write_main_cron
    ensure_on_boot_hook
    ok "Cron job installed: $CRON_FILE (on-boot + every 2 min)"

    # --- Apply initial band fix ---
    msg ""
    msg "Running initial band fix..."
    local _bf_rc=0
    "$DATA_DIR/band-fix.sh" || _bf_rc=$?
    if [ "$_bf_rc" -eq 2 ]; then
        warn "Initial band fix deferred (modem offline or initializing — cron will retry automatically every 2 min)."
    elif [ "$_bf_rc" -ne 0 ]; then
        die "Initial band fix failed (exit $_bf_rc) — check $LOG_FILE."
    fi

    local _inst_ver=""
    _inst_ver=$(get_installed_version 2>/dev/null) || _inst_ver=""
    printf '\n'
    ok "${APP_NAME}${_inst_ver:+ (${_inst_ver})} installed successfully!"
    printf '\n'
    printf '  Database:    %s\n' "$(db_label)"
    printf '  Bands:       %s\n' "$BAND_SUMMARY"
    printf '  U5G-Max:     %s (%s)\n' "$U5G_IP" "${MODEM_MODEL:-UMBBE*}"
    printf '  ICCID:       %s\n' "$ICCID"
    printf '  Config:      %s (chmod 600)\n' "$CONFIG"
    printf '  Log file:    %s\n' "$LOG_FILE"
    printf '\n'
    printf '  Open menu:   %s\n' "$APP_NAME"
    printf '  Watch logs:  tail -f %s\n' "$LOG_FILE"
    printf '  Uninstall:   bash %s/uninstall.sh\n\n' "$DATA_DIR"
}

main "$@"
