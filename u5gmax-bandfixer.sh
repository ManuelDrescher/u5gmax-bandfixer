#!/bin/bash
# u5gmax-bandfixer — Interactive CLI for managing LTE/5G bands on UniFi U5G-Max
# Based on u5gmax-bandfix by royrijpma (https://github.com/royrijpma/u5gmax-bandfix)
# Licensed under the MIT License — see LICENSE for details.
# Installed to /usr/local/sbin/u5gmax-bandfixer

set -euo pipefail

[ "$(id -u)" -eq 0 ] || {
    printf '\033[0;31m✗ ERROR: Must be run as root.\033[0m\n' >&2
    exit 1
}

DATA_DIR="/data/u5gmax-bandfixer"
if [ ! -f "$DATA_DIR/lib.sh" ]; then
    printf '\033[0;31m✗ ERROR: %s/lib.sh not found. Run install.sh first.\033[0m\n' "$DATA_DIR" >&2
    exit 1
fi
# shellcheck source=lib.sh
source "$DATA_DIR/lib.sh"
trap 'lib_cleanup_tmp' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ensure_run_tmp_dir

BAND_FIX="$DATA_DIR/band-fix.sh"
INTERACTIVE=0

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'
C='\033[0;36m'; W='\033[1;37m'; DIM='\033[2m'; NC='\033[0m'; BOLD='\033[1m'

die()   { printf '%b✗ ERROR: %s%b\n' "$R" "$*" "$NC" >&2; exit 1; }
pause() { [ "${INTERACTIVE:-0}" -eq 1 ] || return 0; local _p; read_tty _p $'\nPress Enter to continue...' || true; }

load_config() {
    local _allow_empty="${1:-}"
    [ -f "$CONFIG" ] || die "Not installed ($CONFIG missing). Run install.sh first."
    # shellcheck source=/dev/null
    source "$CONFIG"
    refresh_repo_urls
    : "${SSH_USER:?CONFIG missing SSH_USER}"
    validate_ssh_user "$SSH_USER" || die "Invalid SSH_USER in config."
    if [ "$_allow_empty" = "--allow-unconfigured" ]; then
        resolve_band_config 2>/dev/null || true
    else
        resolve_band_config || die "No valid bands configured in $CONFIG. Run '${APP_NAME} bands' to configure."
    fi
}

if [ -f "$CONFIG" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG" 2>/dev/null || true
    refresh_repo_urls
    resolve_band_config 2>/dev/null || true
    ensure_db_ready 2>/dev/null || true
fi

CACHED_U5G_IP=""
CACHED_IP_TS=0

get_ip() {
    local _ip=""
    _ip=$(db_get_u5g_ip 2>/dev/null) || _ip=""
    if ! validate_ip "$_ip" && [ -f "$LAST_IP_FILE" ]; then
        _ip=$(strip_nonprintable "$(cat "$LAST_IP_FILE" 2>/dev/null || true)")
    fi
    validate_ip "$_ip" && printf '%s' "$_ip" || printf ''
}

refresh_cached_ip() {
    CACHED_U5G_IP=$(get_ip)
    CACHED_IP_TS=$(date +%s)
}

ensure_cached_ip() {
    local _now
    _now=$(date +%s)
    if [ -z "$CACHED_U5G_IP" ] || [ $(( _now - CACHED_IP_TS )) -ge 60 ]; then
        refresh_cached_ip
    fi
}

get_last_run() {
    if [ -f "$LOG_FILE" ]; then
        grep -E "^\[" "$LOG_FILE" | tail -1 | grep -oE '^\[[0-9 :-]+\]' | tr -d '[]' || echo "never"
    else
        echo "never"
    fi
}

get_last_result() {
    [ -f "$LOG_FILE" ] || { printf "—"; return; }
    local line
    line=$(grep -E "\] (OK:|VERIFIED:|ERROR:|WARNING:)" "$LOG_FILE" | tail -1 || true)
    [ -z "$line" ] && { printf "—"; return; }
    if [[ "$line" == *"OK:"* ]]; then
        printf '%b✓ Compliant%b' "$G" "$NC"
    elif [[ "$line" == *"VERIFIED:"* ]]; then
        printf '%b✓ Fixed & verified%b' "$G" "$NC"
    elif [[ "$line" == *"WARNING: SSH"* ]]; then
        printf '%b⚠ Modem offline / SSH error%b' "$Y" "$NC"
    elif [[ "$line" == *"WCDMA"* ]]; then
        printf '%b⚠ WCDMA recovery%b' "$Y" "$NC"
    elif [[ "$line" == *"ERROR:"* ]]; then
        printf '%b✗ Error — see logs%b' "$R" "$NC"
    else
        printf '%b⚠ Warning — see logs%b' "$Y" "$NC"
    fi
}

cron_status() {
    if [ -f "$CRON_FILE" ]; then
        local _sched
        _sched=$(grep -E "root ${DATA_DIR}/band-fix\.sh" "$CRON_FILE" | awk '{print $1}' | head -1 || true)
        case "$_sched" in
            '*/'[0-9]*)
                printf 'active (every %s min)' "${_sched#*/}" ;;
            [0-9]|[0-9][0-9])
                printf 'active (hourly at :%02d)' "$((10#$_sched))" ;;
            *)
                echo "active" ;;
        esac
    else
        echo "NOT INSTALLED"
    fi
}

# --- Live serving band, signal & serving cell summary ---
LIVE_REFRESH_INTERVAL=10
SIGNAL_SUMMARY="—"
SIGNAL_OK=0
CELL_LABELS=("Cell:")
CELL_VALUES=("—")
CELL_OK=0
LIVE_UPDATED_AT="—"
SIGNAL_TS=0
UPDATE_AVAILABLE=""

check_update_available() {
    UPDATE_AVAILABLE=""
    [ "${REPO_BRANCH:-main}" = "main" ] || return 0
    local _cur="" _latest=""
    _cur=$(get_installed_version 2>/dev/null) || _cur=""
    [ -n "$_cur" ] || return 0
    _latest=$(fetch_latest_release_version 2 3 2>/dev/null) || _latest=""
    if [ -n "$_latest" ] && version_is_newer "$_latest" "$_cur"; then
        UPDATE_AVAILABLE="$_latest"
    fi
    return 0
}

parse_live_modem_status() {
    python3 -c '
import json, re, sys

raw = sys.stdin.read()

def clean(s):
    return "".join(ch for ch in str(s) if 32 <= ord(ch) <= 126 or ord(ch) in (0x00b7, 0x2014))

def parse_int(val):
    if val is None or isinstance(val, bool):
        return None
    s = str(val).strip().strip("\x27\"")
    if not s:
        return None
    try:
        n = int(s, 16) if s.lower().startswith("0x") else int(s, 10)
    except ValueError:
        return None
    return n if n >= 0 else None

def split_sections(text):
    res = {"radio": "", "sys": "", "lte": "", "nr": "", "loc": ""}
    key_map = {
        "===U5G_QMI_SYS===": "sys",
        "===U5G_QMI_LTE===": "lte",
        "===U5G_QMI_NR===": "nr",
        "===U5G_QMI_LOC===": "loc",
    }
    cur = "radio"
    buf = []
    for line in text.splitlines():
        s = line.strip()
        if s in key_map:
            res[cur] = "\n".join(buf)
            cur = key_map[s]
            buf = []
        else:
            buf.append(line)
    res[cur] = "\n".join(buf)
    return res

sec = split_sections(raw)

# 1. Parse uiwwand-ctl get-radio-status JSON
radio = {}
rtxt = sec["radio"].strip()
if rtxt:
    try:
        j = json.loads(rtxt)
        if isinstance(j, dict) and isinstance(j.get("result"), dict):
            radio = j["result"]
    except Exception:
        # Fallback if any stray line precedes JSON
        m = re.search(r"\{.*\}", rtxt, re.S)
        if m:
            try:
                j = json.loads(m.group(0))
                if isinstance(j, dict) and isinstance(j.get("result"), dict):
                    radio = j["result"]
            except Exception:
                radio = {}

# Build signal/band summary
mode = radio.get("mode", "?") if radio else "?"
is_sa_radio = bool(radio.get("5g-sa-mode")) if radio else False
nr_bands, lte_bands = [], []
ca_nr = radio.get("ca-nr") if isinstance(radio.get("ca-nr"), list) else []
ca_lte = radio.get("ca-lte") if isinstance(radio.get("ca-lte"), list) else []
for c in ca_nr:
    if isinstance(c, dict) and "band" in c:
        b = "n" + str(c["band"])
        if b not in nr_bands:
            nr_bands.append(b)
for c in ca_lte:
    if isinstance(c, dict) and "band" in c:
        b = "B" + str(c["band"])
        if b not in lte_bands:
            lte_bands.append(b)

pct = radio.get("signal-percent") if radio else None
desc = ((radio.get("signal") or "") if radio else "").split(" signal")[0]
mode_lbl = "5G SA" if (is_sa_radio and mode == "5G") else mode
sig_parts = []
if nr_bands:
    sig_parts.append(mode_lbl + " " + "+".join(nr_bands))
if lte_bands:
    sig_parts.append("LTE " + "+".join(lte_bands))
if not sig_parts and mode and mode != "?":
    sig_parts.append(mode_lbl)
if not sig_parts and pct is None:
    signal_line = "unavailable"
else:
    pct_str = ""
    if pct is not None:
        pct_str = f"{pct}% ({desc})" if desc else f"{pct}%"
    if sig_parts and pct_str:
        signal_line = ", ".join(sig_parts) + " · " + pct_str
    elif sig_parts:
        signal_line = ", ".join(sig_parts)
    else:
        signal_line = pct_str

# 2. Parse qmicli --nas-get-system-info
lte_status = ""
lte_eci = None
lte_tac = None
sa_status = ""
sa_nci = None
sa_tac = None

cur_svc = None
for line in sec["sys"].splitlines():
    stripped = line.strip()
    if stripped == "LTE service:":
        cur_svc = "lte"
        continue
    elif stripped == "5G SA service:":
        cur_svc = "sa"
        continue
    elif stripped.endswith(":") and not line.startswith("\t\t") and not line.startswith("        "):
        cur_svc = None
        continue
    if cur_svc == "lte":
        m = re.match(r"Status:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            lte_status = m.group(1).lower()
        m = re.match(r"Cell ID:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            lte_eci = parse_int(m.group(1))
        m = re.match(r"Tracking Area Code:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            lte_tac = parse_int(m.group(1))
    elif cur_svc == "sa":
        m = re.match(r"Status:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            sa_status = m.group(1).lower()
        m = re.match(r"Cell ID:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            sa_nci = parse_int(m.group(1))
        m = re.match(r"Tracking Area Code:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            sa_tac = parse_int(m.group(1))

# 3. Parse qmicli --nas-swi-get-lte-ca-cell-info
lte_pci = None
lte_earfcn = None
lte_band = None
for line in sec["lte"].splitlines():
    stripped = line.strip()
    if stripped.startswith("PCell:"):
        m = re.search(r"\bpci=(\d+)", stripped)
        if m:
            lte_pci = parse_int(m.group(1))
        m = re.search(r"\bdl_earfcn=(\d+)", stripped)
        if m:
            lte_earfcn = parse_int(m.group(1))
        m = re.search(r"\bband=(\d+)", stripped)
        if m:
            lte_band = parse_int(m.group(1))
        break

# 4. Parse qmicli --nas-swi-get-nr5g-cell-info
nr_serving_cnt = None
nr_pci = None
nr_band = None
nr_arfcn = None
for line in sec["nr"].splitlines():
    stripped = line.strip()
    m = re.match(r"Serving cells:\s*(\d+)", stripped)
    if m:
        nr_serving_cnt = parse_int(m.group(1))
        continue
    if stripped.startswith("[0]"):
        if nr_serving_cnt is None or nr_serving_cnt > 0:
            m = re.search(r"\bcell_id=(\d+)", stripped)
            if m:
                nr_pci = parse_int(m.group(1))
            m = re.search(r"\bband_num=(\d+)", stripped)
            if m:
                nr_band = parse_int(m.group(1))
            m = re.search(r"\bdl_arfcn=(\d+)", stripped)
            if m:
                nr_arfcn = parse_int(m.group(1))
        break

# 5. Parse qmicli --nas-get-cell-location-info (fallbacks for LTE ECI, TAC, PCI & 5G ARFCN)
in_intra_lte = False
for line in sec["loc"].splitlines():
    stripped = line.strip()
    if not stripped:
        continue
    if stripped.rstrip(":") == "Intrafrequency LTE Info":
        in_intra_lte = True
        continue
    elif not line.startswith(("\t\t", "        ")) and not stripped.startswith("[") and ": \x27" not in stripped:
        in_intra_lte = False
    if in_intra_lte:
        if lte_eci is None:
            m = re.match(r"Global Cell ID:\s*\x27([^\x27]+)\x27", stripped)
            if m:
                lte_eci = parse_int(m.group(1))
        if lte_tac is None:
            m = re.match(r"Tracking Area Code:\s*\x27([^\x27]+)\x27", stripped)
            if m:
                lte_tac = parse_int(m.group(1))
        if lte_pci is None:
            m = re.match(r"Serving Cell ID:\s*\x27([^\x27]+)\x27", stripped)
            if m:
                lte_pci = parse_int(m.group(1))
    if nr_arfcn is None:
        m = re.match(r"5GNR ARFCN:\s*\x27([^\x27]+)\x27", stripped)
        if m:
            nr_arfcn = parse_int(m.group(1))

# 6. Fallbacks from uiwwand-ctl get-radio-status
radio_cid = parse_int(radio.get("cell-id")) if radio else None
radio_pci = parse_int(radio.get("pci")) if radio else None
if ca_nr and isinstance(ca_nr[0], dict):
    if nr_band is None:
        nr_band = parse_int(ca_nr[0].get("band"))
    if nr_arfcn is None:
        nr_arfcn = parse_int(ca_nr[0].get("dl-arfcn"))

is_5g_sa = is_sa_radio or (sa_status == "available" and lte_status != "available")
has_nr_active = (nr_pci is not None) or (nr_band is not None) or bool(ca_nr)

cell_rows = []

if is_5g_sa:
    nci = sa_nci if sa_nci is not None else radio_cid
    pci = nr_pci if nr_pci is not None else radio_pci
    parts = []
    if nci is not None:
        parts.append("NCI " + str(nci))
    if pci is not None:
        parts.append("NR-PCI " + str(pci))
    if sa_tac is not None:
        parts.append("TAC " + str(sa_tac))
    if nr_band is not None:
        parts.append("n" + str(nr_band))
    if nr_arfcn is not None:
        parts.append("ARFCN " + str(nr_arfcn))
    if parts:
        cell_rows.append(("Cell (5G SA):", " · ".join(parts)))
else:
    # LTE serving cell (4G-only or 5G NSA anchor)
    eci = lte_eci if lte_eci is not None else (radio_cid if (lte_status == "available" or bool(ca_lte) or mode in ("LTE", "4G", "5G")) else None)
    lpci = lte_pci
    if lpci is None and not has_nr_active and radio_pci is not None and radio_pci <= 503:
        lpci = radio_pci
    lte_parts = []
    if eci is not None:
        enb = eci >> 8
        sec_id = eci & 0xFF
        lte_parts.append(f"eNB {enb}-{sec_id}")
    if lpci is not None:
        lte_parts.append(f"PCI {lpci}")
    if lte_tac is not None:
        lte_parts.append(f"TAC {lte_tac}")
    if lte_parts:
        val = " · ".join(lte_parts)
        if eci is not None:
            val += f" (ECI {eci})"
        cell_rows.append(("Cell (LTE):", val))

    # 5G NSA leg (if active)
    if has_nr_active:
        npci = nr_pci
        if npci is None and radio_pci is not None and (lpci is None or radio_pci != lpci):
            npci = radio_pci
        nr_parts = []
        if npci is not None:
            nr_parts.append(f"NR-PCI {npci}")
        if nr_band is not None:
            nr_parts.append(f"n{nr_band}")
        if nr_arfcn is not None:
            nr_parts.append(f"ARFCN {nr_arfcn}")
        if nr_parts:
            cell_rows.append(("Cell (5G):", " · ".join(nr_parts) + " (NSA)"))

if not cell_rows:
    # Generic fallback (e.g. WCDMA / unknown RAT)
    fb_parts = []
    if radio_cid is not None:
        fb_parts.append(f"Cell ID {radio_cid}")
    if radio_pci is not None:
        fb_parts.append(f"PCI {radio_pci}")
    if fb_parts:
        cell_rows.append(("Cell:", " · ".join(fb_parts)))
    else:
        cell_rows.append(("Cell:", "unavailable"))

print("SIGNAL\t" + clean(signal_line))
for lbl, val in cell_rows:
    print("CELL\t" + clean(lbl) + "\t" + clean(val))
' 2>/dev/null
}

_mark_live_updated() {
    SIGNAL_TS=$(date +%s)
    LIVE_UPDATED_AT=$(date '+%H:%M:%S')
}

refresh_signal_summary() {
    local ip raw _u="" _parsed="" _kind _a _b
    SIGNAL_OK=0
    CELL_OK=0
    CELL_LABELS=("Cell:")
    CELL_VALUES=("unavailable")

    if [ -f "$CONFIG" ]; then
        _u=$(
            # shellcheck source=/dev/null
            . "$CONFIG" 2>/dev/null || true
            printf '%s' "${SSH_USER:-}"
        )
        if validate_ssh_user "$_u"; then
            SSH_USER="$_u"
        else
            SSH_USER=""
        fi
    fi
    ensure_cached_ip
    ip="$CACHED_U5G_IP"
    if [ -z "$ip" ]; then
        SIGNAL_SUMMARY="${R}modem offline${NC}"
        CELL_VALUES=("${R}modem offline${NC}")
        _mark_live_updated
        return 0
    fi
    if ! validate_ssh_user "${SSH_USER:-}" || [ ! -f "$SSH_KEY" ] || [ ! -f "$KNOWN_HOSTS" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        CELL_VALUES=("${Y}unavailable${NC}")
        _mark_live_updated
        return 0
    fi
    ensure_run_tmp_dir
    local _sout _serr _ssh_rc=0
    _sout=$(mktemp "$RUN_TMP_DIR/.sig-out-XXXXXX")
    _serr=$(mktemp "$RUN_TMP_DIR/.sig-err-XXXXXX")
    lib_register_tmp "$_sout" "$_serr"
    _ssh_bg "$_sout" "$_serr" \
        -i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" \
        "${SSH_USER}@${ip}" sh -s <<'REMOTE_EOF' || _ssh_rc=$?
printf '{"method":"get-radio-status"}\n' | uiwwand-ctl 2>/dev/null || true
QDEV=""
for _d in /dev/wwan0qmi0 /dev/cdc-wdm0; do
    [ -e "$_d" ] && { QDEV="$_d"; break; }
done
if [ -n "$QDEV" ] && command -v qmicli >/dev/null 2>&1; then
    printf '\n===U5G_QMI_SYS===\n'
    qmicli -p -d "$QDEV" --nas-get-system-info 2>/dev/null || true
    printf '\n===U5G_QMI_LTE===\n'
    qmicli -p -d "$QDEV" --nas-swi-get-lte-ca-cell-info 2>/dev/null || true
    printf '\n===U5G_QMI_NR===\n'
    qmicli -p -d "$QDEV" --nas-swi-get-nr5g-cell-info 2>/dev/null || true
    printf '\n===U5G_QMI_LOC===\n'
    qmicli -p -d "$QDEV" --nas-get-cell-location-info 2>/dev/null || true
fi
REMOTE_EOF
    raw=$(cat "$_sout" 2>/dev/null || true)
    rm -f "$_sout" "$_serr"
    lib_unregister_tmp "$_sout" "$_serr"
    if [ "$_ssh_rc" -ne 0 ] || [ -z "$raw" ]; then
        CACHED_U5G_IP=""
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        CELL_VALUES=("${Y}unavailable${NC}")
        _mark_live_updated
        return 0
    fi
    _parsed=$(printf '%s' "$raw" | parse_live_modem_status) || _parsed=""
    if [ -z "$_parsed" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        CELL_VALUES=("${Y}unavailable${NC}")
        _mark_live_updated
        return 0
    fi

    SIGNAL_SUMMARY=""
    CELL_LABELS=()
    CELL_VALUES=()
    while IFS=$'\t' read -r _kind _a _b; do
        case "$_kind" in
            SIGNAL)
                SIGNAL_SUMMARY="$_a"
                ;;
            CELL)
                CELL_LABELS+=("$_a")
                CELL_VALUES+=("$_b")
                ;;
        esac
    done <<< "$_parsed"

    if [ -z "$SIGNAL_SUMMARY" ] || [ "$SIGNAL_SUMMARY" = "unavailable" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
    else
        SIGNAL_OK=1
    fi
    if [ "${#CELL_LABELS[@]}" -eq 0 ]; then
        CELL_LABELS=("Cell:")
        CELL_VALUES=("${Y}unavailable${NC}")
    elif [ "${#CELL_VALUES[@]}" -eq 1 ] && [ "${CELL_VALUES[0]}" = "unavailable" ]; then
        CELL_VALUES=("${Y}unavailable${NC}")
    else
        CELL_OK=1
    fi
    _mark_live_updated
    return 0
}

maybe_refresh_signal() {
    local _now
    _now=$(date +%s)
    if [ $(( _now - SIGNAL_TS )) -ge "$LIVE_REFRESH_INTERVAL" ]; then
        refresh_signal_summary
    fi
    return 0
}

# Read a single menu keypress with timeout (0=key read, 1=EOF/error, 2=timeout, 3=ignored escape)
read_tty_key_timeout() {
    local _var="$1" _timeout="$2" _prompt="${3:-}"
    local _rc=0 _ch="" _junk=""
    if [ -n "$_prompt" ]; then
        printf '%s' "$_prompt" >&2
    fi
    if ( : < /dev/tty ) 2>/dev/null; then
        IFS= read -r -s -n 1 -t "$_timeout" _ch < /dev/tty || _rc=$?
    else
        IFS= read -r -s -n 1 -t "$_timeout" _ch || _rc=$?
    fi
    if [ "$_rc" -gt 128 ]; then
        printf -v "$_var" ''
        return 2
    fi
    if [ "$_rc" -ne 0 ]; then
        printf -v "$_var" ''
        return 1
    fi
    if [ "$_ch" = $'\x1b' ]; then
        if ( : < /dev/tty ) 2>/dev/null; then
            while IFS= read -r -s -n 1 -t 0.05 _junk; do :; done < /dev/tty
        else
            while IFS= read -r -s -n 1 -t 0.05 _junk; do :; done
        fi
        printf -v "$_var" ''
        return 3
    fi
    printf -v "$_var" '%s' "$_ch"
    return 0
}

_print_box_center() {
    local _text="${1:-}" _width=74 _len _left _right
    _len=${#_text}
    if [ "$_len" -ge "$_width" ]; then
        printf '║%s║\n' "${_text:0:_width}"
        return 0
    fi
    _left=$(( (_width - _len) / 2 ))
    _right=$(( _width - _len - _left ))
    printf '║%*s%s%*s║\n' "$_left" "" "$_text" "$_right" ""
}

print_header() {
    local u5g_ip cron last_run result db_lbl _i _ver _title
    ensure_cached_ip
    u5g_ip="$CACHED_U5G_IP"
    [ -n "$u5g_ip" ] || u5g_ip="${R}offline${NC}"
    cron=$(cron_status)
    last_run=$(get_last_run)
    result=$(get_last_result)
    db_lbl=$(db_label)
    _ver=$(get_installed_version 2>/dev/null) || _ver=""
    if [ -n "$_ver" ]; then
        if [[ "$_ver" =~ ^[Vv][0-9] ]]; then
            _title="${APP_NAME} ${_ver}"
        else
            _title="${APP_NAME} (${_ver})"
        fi
    else
        _title="$APP_NAME"
    fi

    [ -t 1 ] && clear 2>/dev/null || true
    printf '%b' "$C"
    printf '╔══════════════════════════════════════════════════════════════════════════╗\n'
    _print_box_center "$_title"
    printf '║                    LTE/5G Band Fixer — UniFi U5G-Max                     ║\n'
    printf '╠══════════════════════════════════════════════════════════════════════════╣\n'
    printf '%b' "$NC"
    printf '  %bBands:%b        %s\n' "$W" "$NC" "${BAND_SUMMARY:-(not configured)}"
    printf '  %bDatabase:%b     %s\n' "$W" "$NC" "$db_lbl"
    printf '  %bU5G-Max IP:%b   %b\n' "$W" "$NC" "$u5g_ip"
    printf '  %bCron:%b         %s\n' "$W" "$NC" "$cron"
    printf '  %bLast run:%b     %s\n' "$W" "$NC" "$last_run"
    printf '  %bResult:%b       %s\n' "$W" "$NC" "$result"
    if [ "$SIGNAL_OK" -eq 1 ]; then
        printf '  %bSignal/Band:%b  %s\n' "$W" "$NC" "$SIGNAL_SUMMARY"
    else
        printf '  %bSignal/Band:%b  %b\n' "$W" "$NC" "$SIGNAL_SUMMARY"
    fi
    for _i in "${!CELL_LABELS[@]}"; do
        if [ "$CELL_OK" -eq 1 ]; then
            printf '  %b%-14s%b%b%s%b\n' "$W" "${CELL_LABELS[$_i]}" "$NC" "$C" "${CELL_VALUES[$_i]}" "$NC"
        else
            printf '  %b%-14s%b%b\n' "$W" "${CELL_LABELS[$_i]}" "$NC" "${CELL_VALUES[$_i]}"
        fi
    done
    printf '  %bUpdated:%b      %b%s (auto every %ss · press r to refresh)%b\n' \
        "$W" "$NC" "$DIM" "$LIVE_UPDATED_AT" "$LIVE_REFRESH_INTERVAL" "$NC"
    printf '%b' "$C"
    printf '╠══════════════════════════════════════════════════════════════════════════╣\n'
    printf '%b' "$NC"
}

print_menu() {
    printf '  %b1)%b Force band check & fix now\n' "$W" "$NC"
    printf '  %b2)%b Show current band status\n' "$W" "$NC"
    printf '  %b3)%b Configure bands (Interactive Band Builder)\n' "$W" "$NC"
    printf '  %b4)%b Show logs\n' "$W" "$NC"
    printf '  %b5)%b Reinstall SSH key on U5G-Max\n' "$W" "$NC"
    printf '  %b6)%b System diagnostics (DB, SSH, permissions)\n' "$W" "$NC"
    if [ -n "$UPDATE_AVAILABLE" ]; then
        printf '  %b7)%b Update scripts from GitHub  %b[%s available!]%b\n' "$W" "$NC" "$Y" "$UPDATE_AVAILABLE" "$NC"
    else
        printf '  %b7)%b Update scripts from GitHub\n' "$W" "$NC"
    fi
    printf '  %b8)%b Uninstall\n' "$W" "$NC"
    printf '  %b0)%b Exit\n' "$W" "$NC"
    printf '%b' "$C"
    printf '╚══════════════════════════════════════════════════════════════════════════╝\n'
    printf '%b' "$NC"
}

# --- Actions ---
action_force_check() {
    printf '\n%bRunning band check...%b\n\n' "$Y" "$NC"
    [ -f "$BAND_FIX" ] || die "band-fix.sh not found at $BAND_FIX"
    local _rc=0
    bash "$BAND_FIX" || _rc=$?
    if [ "$_rc" -eq 0 ]; then
        printf '\n%b✓ Done.%b\n' "$G" "$NC"
    elif [ "$_rc" -eq 2 ]; then
        printf '\n%b⚠ Modem offline or still initializing — retry shortly (see logs).%b\n' "$Y" "$NC"
    else
        printf '\n%b✗ Check failed — see logs.%b\n' "$R" "$NC"
    fi
    pause
}

action_band_status() {
    load_config
    local u5g_ip iccid current
    u5g_ip=$(get_ip)
    [ -n "$u5g_ip" ] || { printf '\n%bU5G-Max not found in UniFi database.%b\n' "$R" "$NC"; pause; return; }

    local -a ssh_opts=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS")

    printf '\n%bQuerying U5G-Max (%s)...%b\n' "$Y" "$u5g_ip" "$NC"
    if ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
        local _heal=""
        read_tty _heal "SSH connection failed — run self-heal via band-fix.sh? [Y/n]: " || { pause; return; }
        case "${_heal:-Y}" in
            [Yy]|"") bash "$BAND_FIX" || true ;;
            *) pause; return ;;
        esac
        load_config
        u5g_ip=$(get_ip)
        if [ -z "$u5g_ip" ] || ! ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "exit 0" < /dev/null 2>/dev/null; then
            printf '%bSSH still unreachable.%b\n' "$R" "$NC"
            pause; return
        fi
    fi

    iccid=$(printf '{"method":"get-sim-state"}\n' \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "uiwwand-ctl" 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || iccid=""
    iccid=$(strip_nonprintable "$iccid")
    if [ -z "$iccid" ] && [ -f "$ICCID_CACHE_FILE" ]; then
        iccid=$(strip_nonprintable "$(cat "$ICCID_CACHE_FILE" 2>/dev/null || true)")
    fi
    validate_iccid "$iccid" || { printf '%bCould not read ICCID.%b\n' "$R" "$NC"; pause; return; }

    current=$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}\n' "$iccid" \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${u5g_ip}" "uiwwand-ctl" 2>/dev/null) || \
        { printf '%bCould not read band config from modem.%b\n' "$R" "$NC"; pause; return; }

    printf '\n%bBands:%b   %s\n' "$W" "$NC" "$BAND_SUMMARY"
    printf '%bICCID:%b   %s\n\n' "$W" "$NC" "$iccid"

    local _pyrc=0
    printf '%s' "$current" | python3 -c '
import json, sys

def _bands(s):
    return {int(b) for b in s.split(",") if b.strip().isdigit()}

req_mode = sys.argv[1]
REQUIRED = {
    "lte_band": _bands(sys.argv[2]),
}
if req_mode == "5gnr,lte":
    REQUIRED["nr5g_sa_band"]  = _bands(sys.argv[3])
    REQUIRED["nr5g_nsa_band"] = _bands(sys.argv[4])

GREEN, RED, BOLD, NC = "\033[0;32m", "\033[0;31m", "\033[1m", "\033[0m"
ok = True
try:
    data = json.loads(sys.stdin.read())
    result = data.get("result", {})
    mode = result.get("mode", "")
    if mode == req_mode:
        note = "3G/WCDMA disabled" if req_mode == "5gnr,lte" else "4G/LTE-only mode"
        print(f"  {BOLD}Radio mode   :{NC} {mode}  → {GREEN}✓ ok ({note}){NC}\n")
    else:
        empty = "(empty)"
        print(f"  {BOLD}Radio mode   :{NC} {mode or empty}  → {RED}✗ expected {req_mode}{NC}\n")
        ok = False
    labels = {
        "lte_band":      "LTE bands     ",
        "nr5g_sa_band":  "NR5G SA bands ",
        "nr5g_nsa_band": "NR5G NSA bands",
    }
    for key, req in REQUIRED.items():
        val = result.get(key, "")
        actual = _bands(val) if val else set()
        extra = sorted(actual - req)
        missing = sorted(req - actual)
        if actual == req:
            status = f"{GREEN}✓ compliant{NC}"
        else:
            parts = []
            if extra:   parts.append(f"extra={extra}")
            if missing: parts.append(f"missing={missing}")
            status = f"{RED}✗ Non-compliant — " + ", ".join(parts) + f"{NC}"
            ok = False
        empty = "(empty)"
        print(f"  {BOLD}{labels[key]}:{NC} {val or empty}")
        print(f"                  → {status}\n")
except Exception as e:
    print(f"Parse error: {e}")
    ok = False
sys.exit(0 if ok else 1)
' "$REQUIRED_MODE" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED" || _pyrc=$?

    if [ "$_pyrc" -ne 0 ]; then
        local _confirm=""
        read_tty _confirm "  Non-compliant bands detected. Apply band fix now? [Y/n]: " || { pause; return; }
        case "${_confirm:-Y}" in
            [Yy]|"") bash "$BAND_FIX" && printf '\n%b✓ Fix applied.%b\n' "$G" "$NC" || printf '\n%b✗ Fix failed — see logs.%b\n' "$R" "$NC" ;;
            *) printf "Skipped.\n" ;;
        esac
    fi
    pause
}

_write_bands_to_config() {
    ensure_tmp_dir
    local _tmp
    _tmp=$(mktemp "$TMP_DIR/.bands-XXXXXX")
    lib_register_tmp "$_tmp"
    chmod 600 "$_tmp"
    grep -vE '^(PROFILE|PROFILE_NAME|BAND_SUMMARY|REQUIRED_MODE|LTE_REQUIRED|NR5G_SA_REQUIRED|NR5G_NSA_REQUIRED|CUSTOM_LTE|CUSTOM_NR5G_SA|CUSTOM_NR5G_NSA)=' "$CONFIG" > "$_tmp" || true
    {
        printf 'CUSTOM_LTE=%s\n' "$(shell_quote "$CUSTOM_LTE")"
        printf 'CUSTOM_NR5G_SA=%s\n' "$(shell_quote "$CUSTOM_NR5G_SA")"
        printf 'CUSTOM_NR5G_NSA=%s\n' "$(shell_quote "$CUSTOM_NR5G_NSA")"
    } >> "$_tmp"
    chmod 600 "$_tmp"
    mv "$_tmp" "$CONFIG"
    chmod 600 "$CONFIG"
    lib_unregister_tmp "$_tmp"
}

action_configure_bands() {
    load_config --allow-unconfigured
    printf '\n  Current: %b%s%b\n' "$W" "${BAND_SUMMARY:-(not configured)}" "$NC"
    prompt_band_builder || { [ "${INTERACTIVE:-0}" -eq 1 ] && return 0 || return 1; }

    _write_bands_to_config

    local _fmt_lte _fmt_sa _fmt_nsa
    _fmt_lte=$(format_band_list "$LTE_REQUIRED" "B")
    _fmt_sa=$(format_band_list "$NR5G_SA_REQUIRED" "n")
    _fmt_nsa=$(format_band_list "$NR5G_NSA_REQUIRED" "n")

    printf '\n%b✓ Band configuration updated: %s%b\n' "$G" "$BAND_SUMMARY" "$NC"
    printf '  Radio mode:     %b%s%b\n' "$W" "$REQUIRED_MODE" "$NC"
    printf '  LTE bands:      %b%s%b\n' "$W" "$_fmt_lte" "$NC"
    printf '  NR5G SA bands:  %b%s%b\n' "$W" "${_fmt_sa:-(none)}" "$NC"
    printf '  NR5G NSA bands: %b%s%b\n' "$W" "${_fmt_nsa:-(none)}" "$NC"
    local _run=""
    read_tty _run "  Apply band fix now? [Y/n]: " || return 0
    case "${_run:-Y}" in
        [Yy]|[Yy][Ee][Ss]|"") action_force_check ;;
        *) ;;
    esac
}

action_show_logs() {
    printf '\n%bLast 50 lines of %s:%b\n\n' "$Y" "$LOG_FILE" "$NC"
    if [ -f "$LOG_FILE" ]; then
        tail -n 50 "$LOG_FILE"
        printf "\n"
        local _follow=""
        read_tty _follow "Follow log live? [y/N]: " || return
        if [[ "$_follow" =~ ^[Yy]$ ]]; then
            printf '%bPress Ctrl+C to stop.%b\n\n' "$Y" "$NC"
            trap ':' INT
            (
                trap - INT
                tail -f "$LOG_FILE"
            ) || true
            trap 'exit 130' INT
        fi
    else
        printf "(no log file yet)\n"
        pause
    fi
}

action_reinstall_key() {
    load_config
    local u5g_ip ssh_user ssh_pass
    u5g_ip=$(db_get_u5g_ip 2>/dev/null) || u5g_ip=""
    validate_ip "$u5g_ip" || { printf '\n%bU5G-Max not found in UniFi DB.%b\n' "$R" "$NC"; pause; return; }

    printf '\n%bReinstalling SSH key on U5G-Max (%s)...%b\n' "$Y" "$u5g_ip" "$NC"
    ssh_user=$(db_get_ssh_user 2>/dev/null) || ssh_user=""
    ssh_pass=$(db_get_ssh_pass 2>/dev/null) || ssh_pass=""
    [ -n "$ssh_user" ] && validate_ssh_user "$ssh_user" && SSH_USER="$ssh_user" && config_set_kv "SSH_USER" "$SSH_USER"
    [ -n "$ssh_pass" ] && SSH_PASS="$ssh_pass" && config_set_kv "SSH_PASS" "$SSH_PASS"
    [ -n "${SSH_PASS:-}" ] || { printf '%bCould not read SSH password from UniFi DB.%b\n' "$R" "$NC"; pause; return; }

    ensure_tmp_dir
    local _kh _pk_err=""
    _kh=$(mktemp "$TMP_DIR/.cli-kh-XXXXXX")
    lib_register_tmp "$_kh"
    if ! _keyscan_bg "$u5g_ip" "$_kh"; then
        rm -f "$_kh"
        lib_unregister_tmp "$_kh"
        printf '%bHost key scan failed (modem offline?).%b\n' "$R" "$NC"
        pause; return
    fi
    chmod 600 "$_kh"
    mv "$_kh" "$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    lib_unregister_tmp "$_kh"

    if modem_install_pubkey "$SSH_USER" "$u5g_ip" "$SSH_PASS" _pk_err; then
        printf '%b✓ SSH key reinstalled successfully.%b\n' "$G" "$NC"
        config_write_atomic "$LAST_IP_FILE" <<< "$u5g_ip"
    else
        printf '%b✗ Failed%s — check connectivity and SSH credentials.%b\n' \
            "$R" "${_pk_err:+ ($_pk_err)}" "$NC"
    fi
    pause
}

action_diagnostics() {
    printf '\n%b=== System Diagnostics ===%b\n\n' "$Y" "$NC"
    _PG_READY=0
    ensure_db_ready 2>/dev/null || true
    local _db _ip _model _user _en _cfg_perm _ver
    _db=$(db_label)
    _ver=$(get_installed_version 2>/dev/null) || _ver=""
    printf "  Version:        %s\n" "${_ver:-(unknown)}"
    printf "  Repository:     %s\n" "$REPO_RAW_BASE"
    printf "  Active bands:   %s\n" "${BAND_SUMMARY:-(not configured)}"
    printf "  Database:       %s\n" "$_db"
    _model=$(db_get_u5g_model 2>/dev/null) || _model="(not found)"
    _ip=$(db_get_u5g_ip 2>/dev/null) || _ip="(not found)"
    _user=$(db_get_ssh_user 2>/dev/null) || _user="(not found)"
    _en=$(db_get_ssh_enabled 2>/dev/null) || _en="(unknown)"
    printf "  Modem model:    %s\n" "${_model:-?}"
    printf "  Modem IP (DB):  %s\n" "${_ip:-?}"
    printf "  Device SSH:     enabled=%s, user=%s\n" "${_en:-?}" "${_user:-?}"
    if [ -f "$CONFIG" ]; then
        _cfg_perm=$(stat -c '%a' "$CONFIG" 2>/dev/null || echo "?")
        printf "  Config mode:    %s (expected: 600)\n" "$_cfg_perm"
    fi
    if validate_ip "$_ip" && [ -f "$SSH_KEY" ] && [ -f "$KNOWN_HOSTS" ] && validate_ssh_user "${SSH_USER:-}"; then
        if ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes \
               -o "UserKnownHostsFile=$KNOWN_HOSTS" "${SSH_USER}@${_ip}" "exit 0" < /dev/null 2>/dev/null; then
            printf '  SSH test:       %b✓ OK%b\n' "$G" "$NC"
        else
            printf '  SSH test:       %b✗ failed%b\n' "$R" "$NC"
        fi
    fi
    pause
}

action_update() {
    printf '\n%bUpdating scripts from %s ...%b\n\n' "$Y" "$REPO_RAW_BASE" "$NC"
    if ! command -v curl >/dev/null 2>&1; then
        printf '%bcurl not available.%b\n' "$R" "$NC"; pause; return
    fi

    ensure_tmp_dir
    local _stage
    _stage=$(mktemp -d "$TMP_DIR/.upd-XXXXXX")
    lib_register_tmp "$_stage"

    local _ok=0 _fail=0 _f
    local -a _files=(lib.sh band-fix.sh on-boot.sh uninstall.sh u5gmax-bandfixer.sh)
    for _f in "${_files[@]}"; do
        if download_verified_script "${REPO_RAW_BASE}/${_f}" "${_stage}/${_f}" 755; then
            printf '  %b✓%b %s (verified)\n' "$G" "$NC" "$_f"
            _ok=$((_ok + 1))
        else
            printf '  %b✗%b %s (download or syntax check failed)\n' "$R" "$NC" "$_f"
            _fail=$((_fail + 1))
        fi
    done

    if [ "$_fail" -eq 0 ]; then
        for _f in "${_files[@]}"; do
            mv "${_stage}/${_f}" "${DATA_DIR}/${_f}"
            chmod 755 "${DATA_DIR}/${_f}"
        done
        local _cli_dir _cli_tmp
        _cli_dir=$(dirname "$CLI_DEST")
        mkdir -p "$_cli_dir"
        _cli_tmp=$(mktemp "${_cli_dir}/.u5gmax-cli-XXXXXX")
        lib_register_tmp "$_cli_tmp"
        cp "${DATA_DIR}/u5gmax-bandfixer.sh" "$_cli_tmp"
        chmod 755 "$_cli_tmp"
        mv "$_cli_tmp" "$CLI_DEST"
        chmod 755 "$CLI_DEST"
        lib_unregister_tmp "$_cli_tmp"
        rm -rf -- "${_stage:?}"
        lib_unregister_tmp "$_stage"

        printf '  %b✓%b %s\n' "$G" "$NC" "$CLI_DEST"
        # Record installed release version / branch using newly installed lib.sh
        local _new_ver=""
        _new_ver=$(
            # shellcheck source=/dev/null
            source "${DATA_DIR}/lib.sh"
            if record_installed_version >/dev/null 2>&1; then
                get_installed_version 2>/dev/null || true
            fi
        ) || _new_ver=""
        # Load newly installed lib.sh in a subshell so cron migration uses the updated schedule
        if (
            # shellcheck source=/dev/null
            source "${DATA_DIR}/lib.sh"
            cron_needs_migration && write_main_cron
        ); then
            printf '  %b✓%b %s (migrated to every 2 min)\n' "$G" "$NC" "$CRON_FILE"
        fi
        printf '\n%b✓ All %d scripts updated successfully%s.%b\n' "$G" "$_ok" "${_new_ver:+ ($_new_ver)}" "$NC"
        exit 0
    else
        rm -rf -- "${_stage:?}"
        lib_unregister_tmp "$_stage"
        printf '\n%b⚠ %d downloaded, %d failed — existing files were kept intact.%b\n' "$Y" "$_ok" "$_fail" "$NC"
        pause
    fi
}

action_uninstall() {
    printf '\n%b%bWARNING: This will completely remove %s.%b\n' "$R" "$BOLD" "$APP_NAME" "$NC"
    printf "The U5G-Max will revert to default bands on its next reboot.\n\n"
    local _confirm=""
    read_tty _confirm "Type 'yes' to confirm: " || { printf "Cancelled.\n"; pause; return; }
    [ "$_confirm" = "yes" ] || { printf "Cancelled.\n"; pause; return; }

    local _uninst="$DATA_DIR/uninstall.sh"
    if [ -f "$_uninst" ]; then
        bash "$_uninst"
        exit 0
    else
        printf '%buninstall.sh not found at %s%b\n' "$R" "$_uninst" "$NC"
        pause
    fi
}

# --- Non-interactive subcommands ---
if [ $# -gt 0 ]; then
    case "$1" in
        check)           action_force_check ;;
        status)          action_band_status ;;
        bands|profile)   action_configure_bands ;;
        logs)            action_show_logs ;;
        reinstall-key)   action_reinstall_key ;;
        diag)            action_diagnostics ;;
        update)          action_update ;;
        uninstall)       action_uninstall ;;
        *)
            printf "Usage: %s [check|status|bands|logs|reinstall-key|diag|update|uninstall]\n" "$APP_NAME"
            printf "       %s  (interactive menu)\n" "$APP_NAME"
            exit 1
            ;;
    esac
    exit 0
fi

# --- Interactive main loop ---
INTERACTIVE=1
CHOICE=""
check_update_available
refresh_cached_ip
refresh_signal_summary
while true; do
    maybe_refresh_signal
    print_header
    print_menu
    _key_rc=0
    read_tty_key_timeout CHOICE "$LIVE_REFRESH_INTERVAL" $'\n  Choose [0-8, r]: ' || _key_rc=$?
    if [ "$_key_rc" -eq 1 ]; then
        printf '\n'
        exit 0
    fi
    if [ "$_key_rc" -eq 2 ]; then
        refresh_signal_summary
        continue
    fi
    if [ "$_key_rc" -eq 3 ]; then
        continue
    fi
    printf '%s\n' "$CHOICE"

    case "$CHOICE" in
        ""|r|R)
            printf '  %bRefreshing...%b\n' "$DIM" "$NC"
            refresh_cached_ip
            refresh_signal_summary
            ;;
        1) action_force_check; refresh_cached_ip; refresh_signal_summary ;;
        2) action_band_status; refresh_signal_summary ;;
        3) action_configure_bands; refresh_signal_summary ;;
        4) action_show_logs; refresh_signal_summary ;;
        5) action_reinstall_key; refresh_cached_ip; refresh_signal_summary ;;
        6) action_diagnostics; refresh_cached_ip; refresh_signal_summary ;;
        7) action_update; refresh_signal_summary ;;
        8) action_uninstall ;;
        0) [ -t 1 ] && clear 2>/dev/null || true; exit 0 ;;
        *) printf '\n%bInvalid choice.%b\n' "$R" "$NC"; sleep 1 ;;
    esac
done
