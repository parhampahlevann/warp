#!/usr/bin/env bash
# =============================================================================
#  aestun.sh — one file: installer + manager + live monitor + zapret + build + port-forward.
#
#    sudo ./aestun.sh                 # management menu (default)
#    sudo ./aestun.sh install         # interactive installer (run on each server)
#    sudo ./aestun.sh upgrade         # upgrade binary, config tuning & units
#    ./aestun.sh build [amd64|arm64]  # cross-compile a static binary (dev machine)
#    ./aestun.sh zap-rule {add|del|rearm}   # NFQUEUE helper, invoked by systemd
#    ./aestun.sh fwd-rule {pre|add|del}     # DNAT/SNAT/MSS helper, invoked by systemd
# =============================================================================
set -uo pipefail

SCRIPT_SRC="${BASH_SOURCE[0]:-$0}"
if [[ -f "$SCRIPT_SRC" && "$SCRIPT_SRC" != /dev/fd/* && "$SCRIPT_SRC" != /proc/* ]]; then
  LIB_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
  SELF="${LIB_DIR}/$(basename "$SCRIPT_SRC")"
else
  LIB_DIR="/opt/aestun"
  mkdir -p "$LIB_DIR" 2>/dev/null || LIB_DIR="/tmp/aestun"
  SELF=""
fi
MGR_DST="/usr/local/sbin/aestun-mgr"

# ----------------------------------------------------------------- paths / consts
BIN_DST="/usr/local/bin/aestun"
CONF_DIR="/etc/aestun"
CONF="${CONF_DIR}/config.json"
SERVICE="/etc/systemd/system/aestun.service"
STATS="/run/aestun/stats.json"
DPI_LOG="/var/log/aestun/dpi.jsonl"
SYSCTL_TUN_FILE="/etc/sysctl.d/98-aestun-tunnel.conf"
SYSCTL_BBR_FILE="/etc/sysctl.d/99-waterwall.conf"
BBR_MODCONF="/etc/modules-load.d/waterwall-bbr.conf"
ZAPRET_DIR="/opt/zapret"
ZAP_BIN="${ZAPRET_DIR}/nfq/nfqws"
ZAP_SERVICE="/etc/systemd/system/aestun-zapret.service"
ZAP_RULES="/etc/aestun/zapret-rules.sh"
FWD_SERVICE="/etc/systemd/system/aestun-fwd.service"
WATCHDOG_SERVICE="/etc/systemd/system/aestun-watchdog.service"
WATCHDOG_TIMER="/etc/systemd/system/aestun-watchdog.timer"
WATCHDOG_STATE="/run/aestun/watchdog.last"
WATCHDOG_FAILS="/run/aestun/watchdog.fails"
CLOCK_SYNC_STATE="/run/aestun/clocksync.last"
CLOCK_SYNC_INTERVAL=600
CORE_REPO_ZIP="https://github.com/3aeidkhalili/AES-256-GCM-anti-DPI/archive/refs/heads/main.zip"

# ---------------------------------------------------------------- defaults (PSK & port)
DEFAULT_PSK="gDfGvhlFAwaNB72O8/CrtbG6g6JnQjmJCIeSFtPRxMg="
DEFAULT_PORT="${AESTUN_PORT:-51456}"

# ------------------------------------------------------------------------- colors
if [[ -t 1 ]]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; C=$'\e[36m'; W=$'\e[97m'; D=$'\e[2m'; BOLD=$'\e[1m'; N=$'\e[0m'
else
  R=""; G=""; Y=""; B=""; C=""; W=""; D=""; BOLD=""; N=""
fi

msg()   { printf '%s\n' "${G}[OK]${N} $*"; }
warn()  { printf '%s\n' "${Y}[!]${N} $*"; }
err()   { printf '%s\n' "${R}[X]${N} $*" >&2; }
hdr()   { printf '\n%s\n' "${BOLD}${C}:: $* ::${N}"; }

read_tty() {
  local __var="$1"; shift
  if [[ -t 0 ]]; then
    read "$@" "$__var"
  elif [[ -r /dev/tty ]]; then
    read "$@" "$__var" < /dev/tty
  else
    read "$@" "$__var"
  fi
}

pause()   { printf '\n%s' "${D}Press Enter to continue...${N}"; local _; read_tty _ -r || true; }
confirm() { local a; printf '%s [y/N]: ' "$1"; read_tty a -r || return 1; [[ "$a" =~ ^[yY]$ ]]; }

need_root() { if [[ $EUID -ne 0 ]]; then err "Please run as root (sudo)."; exit 1; fi; }

# iptables wrappers with xtables lock wait (-w 5) to prevent race drops at boot/restart
ipt4() { command -v iptables >/dev/null 2>&1 && iptables -w 5 "$@"; }
ipt6() { command -v ip6tables >/dev/null 2>&1 && ip6tables -w 5 "$@"; }

sync_mgr_bin() {
  if [[ -n "$SELF" && -f "$SELF" && -s "$SELF" ]]; then
    local s_real m_real
    s_real="$(realpath "$SELF" 2>/dev/null || echo "$SELF")"
    m_real="$(realpath "$MGR_DST" 2>/dev/null || echo "$MGR_DST")"
    if [[ "$s_real" != "$m_real" ]]; then
      install -m 0755 "$SELF" "$MGR_DST" 2>/dev/null || true
    fi
  elif [[ -f "${LIB_DIR}/aestun.sh" && -s "${LIB_DIR}/aestun.sh" ]]; then
    install -m 0755 "${LIB_DIR}/aestun.sh" "$MGR_DST" 2>/dev/null || true
  elif [[ ! -x "$MGR_DST" ]]; then
    warn "Running from pipe/fd and ${MGR_DST} is missing — save aestun.sh to ${MGR_DST} (chmod +x) for systemd hooks & watchdog."
  fi
}

svc_active() {
  local s
  s="$(systemctl is-active "$1" 2>/dev/null | head -1)"
  printf '%s' "${s:-inactive}"
}

ask() {
  local p="$1" d="${2-}" a
  if [[ -n "$d" ]]; then
    printf '%s%s%s [%s%s%s]: ' "$W" "$p" "$N" "$C" "$d" "$N" >&2
  else
    printf '%s%s%s: ' "$W" "$p" "$N" >&2
  fi
  if ! read_tty a -r; then printf '%s' "$d"; return 1; fi
  printf '%s' "${a:-$d}"
}

ask_req() {
  local v
  while true; do
    if ! v="$(ask "$1" "${2-}")"; then
      err "No input (EOF/non-interactive stdin)."
      return 1
    fi
    [[ -n "$v" ]] && { printf '%s' "$v"; return 0; }
    err "Value required."
  done
}

ask_yn() {
  local p="$1" d="${2:-Y}" a hint
  [[ "$d" == Y ]] && hint="Y/n" || hint="y/N"
  printf '%s%s%s [%s]: ' "$W" "$p" "$N" "$hint" >&2
  if ! read_tty a -r; then return 1; fi
  a="${a:-$d}"
  [[ "$a" =~ ^[yY]$ ]]
}

ask_choice() {
  local prompt="$1" d="$2"; shift 2
  local -a opts=("$@")
  printf '%s%s%s\n' "$W" "$prompt" "$N" >&2
  local i=1 o
  for o in "${opts[@]}"; do
    if [[ "$o" == "$d" ]]; then
      printf '  %s%d%s) %-20s %s(default)%s\n' "$C" "$i" "$N" "$o" "$D" "$N" >&2
    else
      printf '  %s%d%s) %s\n' "$C" "$i" "$N" "$o" >&2
    fi
    i=$(( i + 1 ))
  done
  local a
  printf '%sSelect%s: ' "$W" "$N" >&2
  if ! read_tty a -r; then printf '%s' "$d"; return 1; fi
  if [[ -z "$a" ]]; then printf '%s' "$d"; return 0; fi
  if [[ "$a" =~ ^[0-9]+$ ]] && (( a >= 1 && a <= ${#opts[@]} )); then
    printf '%s' "${opts[$((a-1))]}"; return 0
  fi
  for o in "${opts[@]}"; do
    [[ "$o" == "$a" ]] && { printf '%s' "$o"; return 0; }
  done
  printf '%s\n' "${Y}  (invalid choice — using default: ${d})${N}" >&2
  printf '%s' "$d"
  return 0
}

is_port() { [[ "${1:-}" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }
looks_like_bare_port() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

# --------------------------------------------------------- IPv4 / IPv6 helpers
strip_brackets() {
  local s="${1:-}"
  s="${s#\[}"
  s="${s%\]}"
  printf '%s' "$s"
}

is_ipv4() {
  local ip="${1:-}" IFS=.
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a o
  read -ra o <<< "$ip"
  (( 10#${o[0]} <= 255 && 10#${o[1]} <= 255 && 10#${o[2]} <= 255 && 10#${o[3]} <= 255 ))
}

is_ipv6() {
  local s
  s="$(strip_brackets "${1:-}")"
  [[ "$s" == *:* ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$s" <<'PY' 2>/dev/null
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
    sys.exit(0 if ip.version == 6 else 1)
except Exception:
    sys.exit(1)
PY
    return $?
  fi
  [[ "$s" =~ ^[0-9a-fA-F:]+$ ]]
}

normalize_host_input() {
  local raw="${1:-}"
  raw="$(printf '%s' "$raw" | tr -d '[:space:]')"
  if [[ "$raw" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ "$raw" =~ ^\[([^\]]+)\]$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if is_ipv6 "$raw"; then
    printf '%s' "$raw"
    return 0
  fi
  if [[ "$raw" == *:* && "${raw#*:}" != *:* ]]; then
    printf '%s' "${raw%:*}"
    return 0
  fi
  printf '%s' "$raw"
}

format_peer_endpoint() {
  local h p
  h="$(strip_brackets "$1")"
  p="$2"
  if is_ipv6 "$h"; then
    printf '[%s]:%s' "$h" "$p"
  else
    printf '%s:%s' "$h" "$p"
  fi
}

peer_extract_host() {
  local peer="${1:-}"
  if [[ "$peer" =~ ^\[([^\]]+)\]:[0-9]+$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$(strip_brackets "${peer%:*}")"
  fi
}

peer_extract_port() {
  local peer="${1:-}"
  printf '%s' "${peer##*:}"
}

resolve_host_ips() {
  local host="${1:-}" v4="" v6=""
  if [[ -n "$host" ]]; then
    if is_ipv4 "$host"; then
      v4="$host"
    elif is_ipv6 "$host"; then
      v6="$host"
    elif command -v getent >/dev/null 2>&1; then
      v4="$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1; exit}')"
      v6="$(getent ahostsv6 "$host" 2>/dev/null | awk '{print $1; exit}')"
    fi
  fi
  printf '%s|%s' "$v4" "$v6"
}

detect_public_ips() {
  local v4="" v6=""
  v4="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  v6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  [[ -n "$v4" ]] && printf '  This server IPv4 : %s%s%s\n' "$G" "$v4" "$N"
  [[ -n "$v6" ]] && printf '  This server IPv6 : %s%s%s\n' "$G" "$v6" "$N"
}

ask_int() {
  local p="$1" d="$2" v
  v="$(ask "$p" "$d")" || v="$d"
  if is_uint "$v"; then
    printf '%s' "$v"
  else
    printf '%s\n' "${Y}  (not a number — using ${d})${N}" >&2
    printf '%s' "$d"
  fi
}

# ------------------------------------------------------------------- architecture & RAM helpers
arch_tag() {
  case "$(uname -m)" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *)             echo unknown ;;
  esac
}

ram_mb() {
  awk '/^MemTotal:/ {printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null || echo 1024
}

recommended_sock_buf() {
  local r; r="$(ram_mb)"
  if (( r >= 4096 )); then
    echo 33554432   # 32 MB per socket
  elif (( r >= 2048 )); then
    echo 25165824   # 24 MB per socket
  else
    echo 16777216   # 16 MB per socket
  fi
}

# ----------------------------------------------------------------- read JSON safely
json_get() {
  local f="$1" k="$2"
  [[ -f "$f" ]] || { echo ""; return; }
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg k "$k" '.[$k] | select(. != null)' "$f" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$f" "$k" <<'PY' 2>/dev/null
import json,sys
try:
    with open(sys.argv[1]) as fp:
        d=json.load(fp)
    v=d.get(sys.argv[2],None)
    if isinstance(v, bool):
        print("true" if v else "false")
    elif v is not None:
        print(v)
except Exception:
    pass
PY
  else
    grep -oE "\"$k\"[[:space:]]*:[[:space:]]*(\"[^\"]*\"|[0-9.]+|true|false)" "$f" \
      | head -1 | sed -E "s/^\"$k\"[[:space:]]*:[[:space:]]*//; s/^\"//; s/\"\$//"
  fi
}

human() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B KB MB GB TB PB",u," "); i=1;
    while(b>=1024 && i<6){b/=1024;i++}
    printf (i==1?"%d %s":"%.2f %s"), b, u[i]
  }'
}

fmt_dur() {
  local s=${1:-0} d h m
  is_uint "$s" || s=0
  d=$(( s/86400 )); s=$(( s%86400 )); h=$(( s/3600 )); s=$(( s%3600 )); m=$(( s/60 ))
  local out=""
  (( d>0 )) && out+="${d}d "
  (( h>0 )) && out+="${h}h "
  out+="${m}m"
  echo "$out"
}

# --------------------------------------------------------------------- dependencies & clock sync
ensure_deps() {
  local miss=()
  command -v ip >/dev/null 2>&1 || miss+=(iproute2)
  command -v ss >/dev/null 2>&1 || miss+=(iproute2)
  command -v tc >/dev/null 2>&1 || miss+=(iproute2)
  command -v ping >/dev/null 2>&1 || miss+=(iputils-ping)
  command -v iptables >/dev/null 2>&1 || miss+=(iptables)
  command -v python3 >/dev/null 2>&1 || miss+=(python3)
  command -v jq >/dev/null 2>&1 || miss+=(jq)
  command -v conntrack >/dev/null 2>&1 || miss+=(conntrack)
  command -v curl >/dev/null 2>&1 || miss+=(curl)
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || miss+=(ca-certificates)
  if ((${#miss[@]})); then
    warn "Installing prerequisites: ${miss[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y "${miss[@]}" >/dev/null 2>&1 || warn "Some packages could not be auto-installed: ${miss[*]}"
  fi
}

ensure_tun_device() {
  modprobe tun 2>/dev/null || true
  if [[ ! -c /dev/net/tun ]]; then
    mkdir -p /dev/net 2>/dev/null || true
    mknod /dev/net/tun c 10 200 2>/dev/null || true
    chmod 0666 /dev/net/tun 2>/dev/null || true
  fi
  if [[ ! -c /dev/net/tun ]]; then
    err "/dev/net/tun is unavailable — enable TUN/TAP on this VPS."
    return 1
  fi
  return 0
}

sync_clock_http() {
  timedatectl set-ntp true >/dev/null 2>&1 || true
  command -v curl >/dev/null 2>&1 || return 0
  local hdr_date="" url
  for url in "http://1.1.1.1" "https://cloudflare.com" "http://connectivitycheck.gstatic.com/generate_204"; do
    hdr_date="$(curl -fsSI --connect-timeout 1 --max-time 2 "$url" 2>/dev/null \
      | awk 'BEGIN{IGNORECASE=1} /^Date:/ {sub(/^Date:[[:space:]]*/, ""); sub(/\r$/, ""); print; exit}')"
    [[ -n "$hdr_date" ]] && break
  done
  if [[ -n "$hdr_date" ]]; then
    local remote_ts local_ts diff
    remote_ts="$(date -u -d "$hdr_date" +%s 2>/dev/null || echo 0)"
    local_ts="$(date -u +%s)"
    if is_uint "$remote_ts" && (( remote_ts > 1700000000 )); then
      diff=$(( remote_ts - local_ts ))
      (( diff < 0 )) && diff=$(( -diff ))
      if (( diff >= 2 )); then
        date -u -s "$hdr_date" >/dev/null 2>&1 || true
      fi
    fi
  fi
}

check_build_deps() {
  if [[ ! -d "${LIB_DIR}/vendor" ]]; then
    warn "vendor/ is absent — Go build will fetch modules from proxy."
  fi
}

fetch_core() {
  hdr "Fetching tunnel core from upstream"
  export DEBIAN_FRONTEND=noninteractive
  command -v unzip >/dev/null 2>&1 || { apt-get update -y >/dev/null 2>&1 || true; apt-get install -y unzip >/dev/null 2>&1 || true; }
  command -v unzip >/dev/null 2>&1 || { err "unzip is required and could not be installed."; return 1; }
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y curl >/dev/null 2>&1 || true
  fi
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || {
    err "Neither curl nor wget is available."; return 1; }

  local tmp; tmp="$(mktemp -d)"
  local zipf="${tmp}/core.zip"

  msg "Downloading: ${CORE_REPO_ZIP}"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$CORE_REPO_ZIP" -o "$zipf"
  else
    wget -q "$CORE_REPO_ZIP" -O "$zipf"
  fi
  [[ -s "$zipf" ]] || { err "Download failed or produced an empty file."; rm -rf "$tmp"; return 1; }

  unzip -q "$zipf" -d "$tmp/x" || { err "unzip failed on the downloaded archive."; rm -rf "$tmp"; return 1; }

  local src; src="$(find "$tmp/x" -mindepth 1 -maxdepth 1 -type d | head -1)"
  [[ -n "$src" ]] || { err "Unexpected archive layout."; rm -rf "$tmp"; return 1; }

  mkdir -p "$LIB_DIR"
  local f base copied=0
  for f in "$src"/*; do
    base="$(basename "$f")"
    [[ "$base" == "aestun.sh" ]] && continue
    if [[ -e "$f" ]]; then
      cp -rf "$f" "${LIB_DIR}/${base}"
      copied=$(( copied + 1 ))
    fi
  done
  rm -rf "$tmp"

  if (( copied > 0 )); then
    chmod +x "${LIB_DIR}/aestun-linux-amd64" "${LIB_DIR}/aestun-linux-arm64" 2>/dev/null || true
    msg "Core fetched into ${LIB_DIR} (${copied} item(s))."
    return 0
  fi
  err "Nothing usable found in the downloaded archive."
  return 1
}

# ---------------------------------------------------------------------- install bin
ensure_binary() {
  local tag; tag="$(arch_tag)"
  if [[ "$tag" == "unknown" ]]; then
    err "Unsupported CPU architecture: $(uname -m). Only amd64/arm64 are supported."
    return 1
  fi
  local pre="${LIB_DIR}/aestun-linux-${tag}"
  if [[ -f "$pre" ]]; then
    install -m 0755 "$pre" "$BIN_DST"
    msg "Installed prebuilt binary: $BIN_DST (${tag})"
    return 0
  fi
  if command -v go >/dev/null 2>&1 && [[ -f "${LIB_DIR}/main.go" ]]; then
    warn "No prebuilt binary found; building from source with Go..."
    check_build_deps
    ( cd "$LIB_DIR" && CGO_ENABLED=0 GOOS=linux GOARCH="$tag" go build -trimpath -ldflags "-s -w" -o "$BIN_DST" . )
    [[ -f "$BIN_DST" ]] && { msg "Built and installed."; return 0; }
  fi
  warn "No local binary or source found in ${LIB_DIR} — fetching automatically."
  fetch_core || return 1
  if [[ -f "$pre" ]]; then
    install -m 0755 "$pre" "$BIN_DST"
    msg "Installed prebuilt binary: $BIN_DST (${tag})"
    return 0
  fi
  if command -v go >/dev/null 2>&1 && [[ -f "${LIB_DIR}/main.go" ]]; then
    check_build_deps
    ( cd "$LIB_DIR" && CGO_ENABLED=0 GOOS=linux GOARCH="$tag" go build -trimpath -ldflags "-s -w" -o "$BIN_DST" . )
    [[ -f "$BIN_DST" ]] && { msg "Built and installed."; return 0; }
  fi
  err "No suitable binary (aestun-linux-${tag}) found and Go is unavailable."
  return 1
}

auto_bootstrap() {
  local tag; tag="$(arch_tag)"
  [[ "$tag" == "unknown" ]] && return 0
  [[ -f "${LIB_DIR}/aestun-linux-${tag}" || -f "${LIB_DIR}/main.go" || -x "$BIN_DST" ]] && return 0
  hdr "First run — fetching the tunnel core (one-time)"
  fetch_core || warn "Auto-fetch failed; you can retry with: $0 fetch-core"
}

# ------------------------------------------------------------------ systemd service
write_service() {
  cat > "$SERVICE" <<EOF
[Unit]
Description=aestun - AES-256-GCM obfuscated server-to-server tunnel
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
Nice=-10
IOSchedulingClass=best-effort
IOSchedulingPriority=0
ExecStartPre=-${MGR_DST} fwd-rule pre
ExecStart=${BIN_DST} -config ${CONF}
ExecStartPost=-${MGR_DST} fwd-rule add
ExecStopPost=-${MGR_DST} fwd-rule del
Restart=always
RestartSec=2
LimitNOFILE=1048576
LimitNPROC=infinity
TasksMax=infinity
MemoryMax=infinity
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_ADMIN
RuntimeDirectory=aestun
LogsDirectory=aestun

[Install]
WantedBy=multi-user.target
EOF
}

# ------------------------------------------------------------------- write config
write_config() {
  mkdir -p "$CONF_DIR"
  local clean_local="${CFG_LOCAL_IP%/*}"
  local clean_peer="${CFG_PEER_IP%/*}"
  local def_buf; def_buf="$(recommended_sock_buf)"
  cat > "$CONF" <<EOF
{
  "role": "${CFG_ROLE}",
  "key": "${CFG_KEY}",
  "cipher": "${CFG_CIPHER:-aes-gcm}",
  "listen": ":${CFG_LISTEN_PORT}",
  "peer": "${CFG_PEER}",
  "transport": "${CFG_TRANSPORT:-udp}",
  "obfs": "${CFG_OBFS:-quic}",
  "sni": "${CFG_SNI:-www.play.google.com}",
  "tun_name": "${CFG_TUN:-tun0}",
  "local_ip": "${clean_local}",
  "peer_ip": "${clean_peer}",
  "mtu": ${CFG_MTU:-1320},
  "txqueuelen": ${CFG_TXQ:-10000},
  "rcvbuf": ${CFG_BUF:-$def_buf},
  "sndbuf": ${CFG_BUF:-$def_buf},
  "pad_max": ${CFG_PAD:-0},
  "rekey_interval": ${CFG_REKEY:-3600},
  "keepalive": ${CFG_KA:-6},
  "manage_ip": true,
  "stats_path": "${STATS}",
  "dpi_log": {
    "enabled": ${CFG_DPI:-false},
    "path": "${DPI_LOG}",
    "probe": ${CFG_DPI_PROBE:-false}
  },
  "desync": { "enabled": ${CFG_DESYNC:-false}, "repeats": ${CFG_DESYNC_REP:-4}, "autottl": true, "delta": -1, "badsum": ${CFG_DESYNC_BADSUM:-false} },
  "junk":   { "enabled": ${CFG_JUNK:-false}, "count": ${CFG_JUNK_COUNT:-4}, "min_ms": 5, "max_ms": 25 },
  "hop":    { "enabled": ${CFG_HOP:-false}, "ports": [${CFG_HOP_PORTS:-443, 8443, 2053, 2083, 2087, 2096}], "interval": ${CFG_HOP_INT:-180} },
  "split":  { "enabled": ${CFG_SPLIT:-false}, "frag_pos": 24 },
  "forwards": ${CFG_FWD_JSON:-[]}
}
EOF
  chmod 600 "$CONF"
  msg "Config written: $CONF"
}

open_firewall() {
  local port="$1" proto="${2:-udp}"
  is_port "$port" || return 0
  ipt4 -C INPUT -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null \
    || ipt4 -I INPUT 1 -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null || true
  ipt6 -C INPUT -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null \
    || ipt6 -I INPUT 1 -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null || true
}

close_firewall() {
  local port="$1" proto="${2:-udp}"
  is_port "$port" || return 0
  command -v ufw >/dev/null 2>&1 && ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
  while ipt4 -D INPUT -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null; do :; done
  while ipt4 -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; do :; done
  while ipt6 -D INPUT -p "$proto" --dport "$port" -m comment --comment aestun-fw -j ACCEPT 2>/dev/null; do :; done
  while ipt6 -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; do :; done
}

port_is_bound() {
  local port="$1" proto="${2:-udp}"
  command -v ss >/dev/null 2>&1 || return 1
  if [[ "$proto" == "udp" ]]; then
    ss -H -lun "sport = :${port}" 2>/dev/null | grep -q .
  else
    ss -H -ltn "sport = :${port}" 2>/dev/null | grep -q .
  fi
}

fw_rule_present() {
  local port="$1" proto="${2:-udp}"
  command -v iptables >/dev/null 2>&1 || return 1
  ipt4 -S INPUT 2>/dev/null | grep -qE -- "-p ${proto}.*--dport ${port}.*-j ACCEPT"
}

flush_peer_conntrack() {
  command -v conntrack >/dev/null 2>&1 || return 0
  [[ -f "$CONF" ]] || return 0
  local peer peer_host resolved peer_v4 peer_v6
  peer="$(json_get "$CONF" peer)"
  peer_host="$(peer_extract_host "$peer")"
  resolved="$(resolve_host_ips "$peer_host")"
  peer_v4="${resolved%%|*}"
  peer_v6="${resolved#*|}"
  if [[ -n "$peer_v4" ]]; then
    conntrack -D -s "$peer_v4" >/dev/null 2>&1 || true
    conntrack -D -d "$peer_v4" >/dev/null 2>&1 || true
  fi
  if [[ -n "$peer_v6" ]]; then
    conntrack -D -f ipv6 -s "$peer_v6" >/dev/null 2>&1 || true
    conntrack -D -f ipv6 -d "$peer_v6" >/dev/null 2>&1 || true
  fi
}

# Clean restart: flush stale peer NAT/conntrack BEFORE starting aestun so the new handshake is never killed
restart_tunnel_clean() {
  flush_peer_conntrack
  systemctl restart aestun
}

# =============================================================================
#  Network optimization & BBR tuning (IPv4 + IPv6)
# =============================================================================
remove_bandwidth_limits() {
  local tun="${1:-tun0}" def_dev=""
  command -v tc >/dev/null 2>&1 || return 0
  modprobe sch_fq 2>/dev/null || true

  if ip link show "$tun" >/dev/null 2>&1; then
    tc qdisc del dev "$tun" root 2>/dev/null || true
    tc qdisc replace dev "$tun" root fq 2>/dev/null || true
  fi

  def_dev="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  if [[ -n "$def_dev" ]] && tc qdisc show dev "$def_dev" 2>/dev/null | grep -qE 'qdisc (tbf|htb|cbq|netem)'; then
    tc qdisc replace dev "$def_dev" root fq 2>/dev/null || true
  fi
}

apply_network_opt() {
  local fwd="${1:-1}"
  local tun="tun0"
  [[ -f "$CONF" ]] && tun="$(json_get "$CONF" tun_name)"
  tun="${tun:-tun0}"

  # Clean legacy fragmented sysctl files
  rm -f /etc/sysctl.d/99-aestun.conf /etc/sysctl.d/98-aestun-bufmin.conf /etc/sysctl.d/97-aestun-rpfilter.conf /etc/modules-load.d/aestun-bbr.conf

  # Load required kernel modules
  modprobe sch_fq 2>/dev/null || true
  modprobe nf_conntrack 2>/dev/null || true
  modprobe tun 2>/dev/null || true
  modprobe xt_TCPMSS 2>/dev/null || true
  modprobe ip6table_nat 2>/dev/null || true

  # Load BBR now and on every boot (without the module the sysctl is silently ignored)
  modprobe tcp_bbr 2>/dev/null || true
  echo tcp_bbr > "$BBR_MODCONF"

  local r_mb ct_max
  r_mb="$(ram_mb)"
  if (( r_mb >= 2048 )); then
    ct_max=524288
  else
    ct_max=262144
  fi

  # 1. Tunnel routing, dual-stack IP forwarding & conntrack (loaded before 99-waterwall.conf)
  cat > "$SYSCTL_TUN_FILE" <<EOF
# Managed by aestun — tunnel forwarding, rp_filter & conntrack stability
net.ipv4.ip_forward = ${fwd}
net.ipv6.conf.all.forwarding = ${fwd}
net.ipv6.conf.default.forwarding = ${fwd}
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.bindv6only = 0
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.icmp_echo_ignore_all = 0
net.netfilter.nf_conntrack_max = ${ct_max}
net.netfilter.nf_conntrack_checksum = 0
net.netfilter.nf_conntrack_tcp_be_liberal = 1
net.netfilter.nf_conntrack_udp_timeout = 60
net.netfilter.nf_conntrack_udp_timeout_stream = 180
EOF

  # 2. User-requested BBR & speed tuning (highest priority)
  cat > "$SYSCTL_BBR_FILE" <<'EOF'
# ---- WaterWall speed tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# big buffers for high-latency Iran <-> Kharej links
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 67108864
net.ipv4.tcp_wmem = 4096 1048576 67108864
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 65536
# fixes stalls caused by broken PMTU / MTU black holes on the route
net.ipv4.tcp_mtu_probing = 1
# do not drop speed after short idle periods
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
# many concurrent connections
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
fs.file-max = 2097152
EOF

  sysctl -e -p "$SYSCTL_TUN_FILE" >/dev/null 2>&1 || true
  sysctl -e -p "$SYSCTL_BBR_FILE" >/dev/null 2>&1 || true

  local f
  for f in /proc/sys/net/ipv4/conf/*/rp_filter; do
    [[ -w "$f" ]] && echo 0 > "$f" 2>/dev/null || true
  done

  remove_bandwidth_limits "$tun"

  local active; active="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '-')"
  if [[ "$active" == "bbr" ]]; then
    msg "Network optimization applied (cc=bbr, qdisc=fq, buf=64MB, ct_max=${ct_max}, ip_forward=${fwd})."
  else
    warn "Optimization applied, congestion control is '${active}' (kernel may not support tcp_bbr)."
  fi
}

remove_network_opt() {
  rm -f "$SYSCTL_TUN_FILE" "$SYSCTL_BBR_FILE" "$BBR_MODCONF" \
        /etc/sysctl.d/99-aestun.conf /etc/sysctl.d/98-aestun-bufmin.conf \
        /etc/sysctl.d/97-aestun-rpfilter.conf /etc/modules-load.d/aestun-bbr.conf
  sysctl --system >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
  sysctl -w net.core.default_qdisc=pfifo_fast >/dev/null 2>&1 || true
  msg "Network optimization removed and runtime values reset to defaults (cubic/pfifo_fast)."
}

# Idempotently ensure tun0 interface, IPv4/IPv6 addresses, routes, MTU, txqueuelen, and uncapped qdisc
ensure_tun_network() {
  local wait_flag="${1:-wait}"
  [[ -f "$CONF" ]] || return 0
  local tun role local_ip peer_ip lip_ip pip_ip tun_net mtu txq i lip_ip6 pip_ip6 cur_mtu cur_txq
  tun="$(json_get "$CONF" tun_name)"; tun="${tun:-tun0}"
  role="$(json_get "$CONF" role)"
  local_ip="$(json_get "$CONF" local_ip)"
  peer_ip="$(json_get "$CONF" peer_ip)"
  lip_ip="${local_ip%/*}"
  pip_ip="${peer_ip%/*}"
  mtu="$(json_get "$CONF" mtu)"; mtu="${mtu:-1320}"
  txq="$(json_get "$CONF" txqueuelen)"; txq="${txq:-10000}"

  if [[ "$role" == "b" ]]; then
    [[ -z "$lip_ip" ]] && lip_ip="10.8.0.2"
    [[ -z "$pip_ip" ]] && pip_ip="10.8.0.1"
    lip_ip6="fd00:aest:1::2"
    pip_ip6="fd00:aest:1::1"
  else
    [[ -z "$lip_ip" ]] && lip_ip="10.8.0.1"
    [[ -z "$pip_ip" ]] && pip_ip="10.8.0.2"
    lip_ip6="fd00:aest:1::1"
    pip_ip6="fd00:aest:1::2"
  fi
  tun_net="${lip_ip%.*}.0/24"

  if [[ "$wait_flag" == "wait" ]]; then
    for i in {1..25}; do
      ip link show "$tun" >/dev/null 2>&1 && break
      sleep 0.2
    done
    # Give aestun manage_ip a brief moment to assign its own IP before fallback
    for i in {1..8}; do
      ip -4 addr show dev "$tun" 2>/dev/null | grep -Fq "inet ${lip_ip}" && break
      sleep 0.2
    done
  fi

  ip link show "$tun" >/dev/null 2>&1 || return 0

  sysctl -w "net.ipv6.conf.${tun}.disable_ipv6=0" >/dev/null 2>&1 || true
  [[ -w "/proc/sys/net/ipv4/conf/${tun}/rp_filter" ]] && echo 0 > "/proc/sys/net/ipv4/conf/${tun}/rp_filter" 2>/dev/null || true

  cur_mtu="$(cat "/sys/class/net/${tun}/mtu" 2>/dev/null || echo 0)"
  cur_txq="$(cat "/sys/class/net/${tun}/tx_queue_len" 2>/dev/null || echo 0)"
  if [[ "$cur_mtu" != "$mtu" || "$cur_txq" != "$txq" ]] || ! ip link show "$tun" 2>/dev/null | grep -qE 'state (UP|UNKNOWN)'; then
    ip link set dev "$tun" up mtu "$mtu" txqueuelen "$txq" 2>/dev/null || true
  fi

  if [[ -n "$lip_ip" && -n "$pip_ip" ]]; then
    if ! ip -4 addr show dev "$tun" 2>/dev/null | grep -Fq "inet ${lip_ip}"; then
      ip -4 addr replace "${lip_ip}/24" dev "$tun" 2>/dev/null || true
    fi
    if ! ip -4 route show "${pip_ip}/32" dev "$tun" 2>/dev/null | grep -q .; then
      ip -4 route replace "${pip_ip}/32" dev "$tun" scope link src "${lip_ip}" 2>/dev/null || true
    fi
    if ! ip -4 route show "$tun_net" dev "$tun" 2>/dev/null | grep -q .; then
      ip -4 route replace "$tun_net" dev "$tun" scope link src "${lip_ip}" 2>/dev/null || true
    fi
  fi

  if ! ip -6 addr show dev "$tun" 2>/dev/null | grep -Fq "inet6 ${lip_ip6}/"; then
    ip -6 addr replace "${lip_ip6}/64" dev "$tun" 2>/dev/null || true
  fi
  if ! ip -6 route show "${pip_ip6}/128" dev "$tun" 2>/dev/null | grep -q .; then
    ip -6 route replace "${pip_ip6}/128" dev "$tun" 2>/dev/null || true
  fi

  if command -v tc >/dev/null 2>&1; then
    if ! tc qdisc show dev "$tun" 2>/dev/null | grep -q 'qdisc fq '; then
      tc qdisc replace dev "$tun" root fq 2>/dev/null || true
    fi
  fi
}

show_network_opt() {
  hdr "Current network settings"
  local keys=(
    net.ipv4.tcp_congestion_control
    net.core.default_qdisc
    net.core.rmem_max
    net.core.wmem_max
    net.ipv4.tcp_rmem
    net.ipv4.tcp_wmem
    net.ipv4.udp_rmem_min
    net.ipv4.udp_wmem_min
    net.ipv4.tcp_mtu_probing
    net.ipv4.tcp_fastopen
    net.ipv4.tcp_slow_start_after_idle
    net.ipv4.tcp_notsent_lowat
    net.ipv4.ip_local_port_range
    net.ipv4.ip_forward
    net.ipv6.conf.all.forwarding
    net.ipv4.conf.all.rp_filter
    net.netfilter.nf_conntrack_max
    fs.file-max
  )
  local k v
  for k in "${keys[@]}"; do
    v="$(sysctl -n "$k" 2>/dev/null || echo '-')"
    printf '  %-38s = %s%s%s\n' "$k" "$W" "$v" "$N"
  done
  printf '  available congestion controls        = %s\n' "$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo '-')"
  if [[ -f "$SYSCTL_BBR_FILE" ]]; then
    msg "BBR tuning file present: $SYSCTL_BBR_FILE"
  else
    warn "BBR tuning not installed."
  fi
}

# =============================================================================
#  Port forwarding & tunnel firewall rules (IPv4 & IPv6)
# =============================================================================
fwd_list_from_conf() {
  [[ -f "$CONF" ]] || return 0
  python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    with open(sys.argv[1]) as fp:
        c=json.load(fp)
    for f in c.get("forwards",[]) or []:
        p=f.get("port","")
        tp=f.get("target_port",p)
        pr=f.get("proto","tcp")
        if p:
            print(f"{p} {tp} {pr}")
except Exception:
    pass
PY
}

ipt_flush_comment() {
  local tag="$1" ipt table chain rest chains
  local -a rule_args
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    for table in nat filter mangle; do
      case "$table" in
        filter) chains="INPUT OUTPUT FORWARD" ;;
        nat)    chains="PREROUTING INPUT OUTPUT POSTROUTING" ;;
        mangle) chains="PREROUTING INPUT FORWARD OUTPUT POSTROUTING" ;;
      esac
      for chain in $chains; do
        while IFS= read -r rest; do
          [[ -n "$rest" ]] || continue
          rest="${rest//\"/}"
          rule_args=()
          read -ra rule_args <<< "$rest"
          "$ipt" -w 5 -t "$table" -D "$chain" "${rule_args[@]}" 2>/dev/null || true
        done < <("$ipt" -w 5 -t "$table" -S "$chain" 2>/dev/null \
                   | sed -n "s/^-A ${chain} //p" \
                   | grep -E -- "--comment \"?${tag}\"?" || true)
      done
    done
  done
}

fwd_flush_all() {
  ipt_flush_comment "aestun-fwd"
}

# Lightweight ExecStartPre helper: ensures TUN device & carrier ports are ready before start
fwd_pre() {
  [[ -f "$CONF" ]] || return 0
  ensure_tun_device || true
  local listen lport
  listen="$(json_get "$CONF" listen)"; lport="${listen##*:}"
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true
  if is_port "$lport"; then
    open_firewall "$lport" udp
    open_firewall "$lport" tcp
  fi
}

fwd_apply() {
  local flush_ct="${1:-no}"
  [[ -f "$CONF" ]] || return 0
  command -v iptables >/dev/null 2>&1 || ensure_deps

  local role local_ip peer_ip lip_ip pip_ip tun_net lip_ip6 pip_ip6 tun listen lport transport peer peer_host resolved peer_v4="" peer_v6="" mtu mss4 mss6
  role="$(json_get "$CONF" role)"
  local_ip="$(json_get "$CONF" local_ip)"
  peer_ip="$(json_get "$CONF" peer_ip)"
  lip_ip="${local_ip%/*}"
  pip_ip="${peer_ip%/*}"
  if [[ "$role" == "b" ]]; then
    [[ -z "$lip_ip" ]] && lip_ip="10.8.0.2"
    [[ -z "$pip_ip" ]] && pip_ip="10.8.0.1"
    lip_ip6="fd00:aest:1::2"
    pip_ip6="fd00:aest:1::1"
  else
    [[ -z "$lip_ip" ]] && lip_ip="10.8.0.1"
    [[ -z "$pip_ip" ]] && pip_ip="10.8.0.2"
    lip_ip6="fd00:aest:1::1"
    pip_ip6="fd00:aest:1::2"
  fi
  tun_net="${lip_ip%.*}.0/24"
  tun="$(json_get "$CONF" tun_name)"; tun="${tun:-tun0}"
  mtu="$(json_get "$CONF" mtu)"; mtu="${mtu:-1320}"
  is_uint "$mtu" || mtu=1320

  # Safe MSS ceilings to avoid fragmentation/blackholes on PPPoE & Iran <-> Kharej paths
  mss4=$(( mtu - 40 ))
  (( mss4 > 1240 )) && mss4=1240
  (( mss4 < 1160 )) && mss4=1160
  mss6=$(( mtu - 60 ))
  (( mss6 > 1200 )) && mss6=1200
  (( mss6 < 1140 )) && mss6=1140

  listen="$(json_get "$CONF" listen)"; lport="${listen##*:}"
  transport="$(json_get "$CONF" transport)"; transport="${transport:-udp}"
  peer="$(json_get "$CONF" peer)"
  peer_host="$(peer_extract_host "$peer")"

  resolved="$(resolve_host_ips "$peer_host")"
  peer_v4="${resolved%%|*}"
  peer_v6="${resolved#*|}"

  ensure_tun_network wait
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true

  fwd_flush_all

  # 1. Fast-path established/related traffic + allow tunnel interface, subnets, ICMP (IPv4 & IPv6)
  ipt4 -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I FORWARD 2 -i "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I FORWARD 2 -o "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I INPUT 1 -i "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I OUTPUT 1 -o "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I INPUT 1 -s "$tun_net" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -I OUTPUT 1 -d "$tun_net" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  ipt4 -t nat -I POSTROUTING 1 -s "$tun_net" -o "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true

  if command -v ip6tables >/dev/null 2>&1; then
    ipt6 -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I FORWARD 2 -i "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I FORWARD 2 -o "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I INPUT 1 -i "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I OUTPUT 1 -o "$tun" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I INPUT 1 -s fd00:aest:1::/64 -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I OUTPUT 1 -d fd00:aest:1::/64 -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I INPUT 1 -p ipv6-icmp -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I OUTPUT 1 -p ipv6-icmp -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  fi

  # 2. Deterministic TCP MSS clamping on both directions (prevents fragmentation stalls)
  ipt4 -t mangle -I FORWARD 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
    -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss4" 2>/dev/null || true
  ipt4 -t mangle -I FORWARD 1 -i "$tun" -p tcp --tcp-flags SYN,RST SYN \
    -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss4" 2>/dev/null || true
  ipt4 -t mangle -I POSTROUTING 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
    -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss4" 2>/dev/null || true
  if command -v ip6tables >/dev/null 2>&1; then
    ipt6 -t mangle -I FORWARD 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss6" 2>/dev/null || true
    ipt6 -t mangle -I FORWARD 1 -i "$tun" -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss6" 2>/dev/null || true
    ipt6 -t mangle -I POSTROUTING 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment aestun-fwd -j TCPMSS --set-mss "$mss6" 2>/dev/null || true
  fi

  # 3. Allow all carrier packets from/to the peer server IP (IPv4 & IPv6)
  if [[ -n "$peer_v4" ]]; then
    ipt4 -I INPUT 1 -s "$peer_v4" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt4 -I OUTPUT 1 -d "$peer_v4" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  fi
  if [[ -n "$peer_v6" ]] && command -v ip6tables >/dev/null 2>&1; then
    ipt6 -I INPUT 1 -s "$peer_v6" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt6 -I OUTPUT 1 -d "$peer_v6" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
  fi

  # 4. Open main carrier listen port & hop ports (strictly scoped REDIRECT to peer IP only)
  if is_port "$lport"; then
    ipt4 -I INPUT 1 -p udp --dport "$lport" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    ipt4 -I INPUT 1 -p tcp --dport "$lport" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    if command -v ip6tables >/dev/null 2>&1; then
      ipt6 -I INPUT 1 -p udp --dport "$lport" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
      ipt6 -I INPUT 1 -p tcp --dport "$lport" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
    fi
  fi

  if [[ -f "$CONF" ]] && command -v python3 >/dev/null 2>&1; then
    local hop_ports p
    hop_ports="$(python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    c=json.load(open(sys.argv[1]))
    h=c.get("hop",{})
    if isinstance(h,dict) and h.get("enabled"):
        print(" ".join(str(x) for x in h.get("ports",[]) if str(x).isdigit()))
except Exception:
    pass
PY
)"
    for p in $hop_ports; do
      is_port "$p" || continue
      ipt4 -I INPUT 1 -p udp --dport "$p" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
      ipt4 -I INPUT 1 -p tcp --dport "$p" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
      if command -v ip6tables >/dev/null 2>&1; then
        ipt6 -I INPUT 1 -p udp --dport "$p" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
        ipt6 -I INPUT 1 -p tcp --dport "$p" -m comment --comment aestun-fwd -j ACCEPT 2>/dev/null || true
      fi
      if is_port "$lport" && [[ "$p" != "$lport" ]]; then
        if [[ -n "$peer_v4" ]]; then
          ipt4 -t nat -I PREROUTING 1 ! -i "$tun" -s "$peer_v4" -p udp --dport "$p" \
            -m comment --comment aestun-fwd -j REDIRECT --to-ports "$lport" 2>/dev/null || true
          ipt4 -t nat -I PREROUTING 1 ! -i "$tun" -s "$peer_v4" -p tcp --dport "$p" \
            -m comment --comment aestun-fwd -j REDIRECT --to-ports "$lport" 2>/dev/null || true
        fi
        if [[ -n "$peer_v6" ]] && command -v ip6tables >/dev/null 2>&1; then
          ipt6 -t nat -I PREROUTING 1 ! -i "$tun" -s "$peer_v6" -p udp --dport "$p" \
            -m comment --comment aestun-fwd -j REDIRECT --to-ports "$lport" 2>/dev/null || true
          ipt6 -t nat -I PREROUTING 1 ! -i "$tun" -s "$peer_v6" -p tcp --dport "$p" \
            -m comment --comment aestun-fwd -j REDIRECT --to-ports "$lport" 2>/dev/null || true
        fi
      fi
    done
  fi

  [[ -n "$pip_ip" ]] || { warn "fwd_apply: peer_ip missing from config, skipping DNAT."; return 1; }

  # 5. Apply user port forwards scoped strictly to LOCAL destination IPs (prevents hijacking routed/Docker traffic)
  local rows; rows="$(fwd_list_from_conf)"
  local port tport proto n=0
  while read -r port tport proto; do
    [[ -z "$port" ]] && continue
    tport="${tport:-$port}"
    proto="${proto:-tcp}"
    local protos=("$proto")
    [[ "$proto" == "both" ]] && protos=(tcp udp)
    local pr
    for pr in "${protos[@]}"; do
      [[ "$port" == "$lport" && "$pr" == "$transport" ]] && continue
      if [[ -n "$peer_v4" ]]; then
        ipt4 -t nat -A PREROUTING ! -i "$tun" ! -s "$peer_v4" ! -d "$tun_net" -m addrtype --dst-type LOCAL \
          -p "$pr" --dport "$port" \
          -m comment --comment aestun-fwd \
          -j DNAT --to-destination "${pip_ip}:${tport}" 2>/dev/null || true
      else
        ipt4 -t nat -A PREROUTING ! -i "$tun" ! -d "$tun_net" -m addrtype --dst-type LOCAL \
          -p "$pr" --dport "$port" \
          -m comment --comment aestun-fwd \
          -j DNAT --to-destination "${pip_ip}:${tport}" 2>/dev/null || true
      fi
      ipt4 -t nat -A POSTROUTING -o "$tun" -p "$pr" --dport "$tport" -d "$pip_ip" \
        -m comment --comment aestun-fwd \
        -j SNAT --to-source "$lip_ip" 2>/dev/null || true

      if command -v ip6tables >/dev/null 2>&1 && [[ -n "$pip_ip6" ]]; then
        if [[ -n "$peer_v6" ]]; then
          ipt6 -t nat -A PREROUTING ! -i "$tun" ! -s "$peer_v6" ! -d fd00:aest:1::/64 -m addrtype --dst-type LOCAL \
            -p "$pr" --dport "$port" \
            -m comment --comment aestun-fwd \
            -j DNAT --to-destination "[${pip_ip6}]:${tport}" 2>/dev/null || true
        else
          ipt6 -t nat -A PREROUTING ! -i "$tun" ! -d fd00:aest:1::/64 -m addrtype --dst-type LOCAL \
            -p "$pr" --dport "$port" \
            -m comment --comment aestun-fwd \
            -j DNAT --to-destination "[${pip_ip6}]:${tport}" 2>/dev/null || true
        fi
        ipt6 -t nat -A POSTROUTING -o "$tun" -p "$pr" --dport "$tport" -d "$pip_ip6" \
          -m comment --comment aestun-fwd \
          -j SNAT --to-source "$lip_ip6" 2>/dev/null || true
      fi
      n=$(( n + 1 ))
    done
  done <<< "$rows"

  if [[ "$flush_ct" == "flush-ct" ]]; then
    flush_peer_conntrack
  fi

  if (( n > 0 )); then
    msg "Applied ${n} port-forward rule(s) over ${tun} -> ${pip_ip} (SNAT + MSS=${mss4})."
  fi
  return 0
}

fwd_rule() {
  case "${1:-}" in
    pre) fwd_pre ;;
    add) fwd_apply "${2:-no}" ;;
    del) fwd_flush_all; return 0 ;;
    *) echo "usage: $0 fwd-rule {pre|add|del}" >&2; return 1 ;;
  esac
}

fwd_add() {
  local port="$1" tport="$2" proto="$3"
  python3 - "$CONF" "$port" "$tport" "$proto" <<'PY'
import json,sys
p,port,tport,proto=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),sys.argv[4]
with open(p) as fp:
    c=json.load(fp)
protos = ["tcp","udp"] if proto == "both" else [proto]
fw=[f for f in (c.get("forwards",[]) or []) if not (f.get("port")==port and f.get("proto") in protos)]
for pr in protos:
    fw.append({"port":port,"target_port":tport,"proto":pr})
c["forwards"]=fw
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
}

fwd_remove() {
  local port="$1" proto="$2"
  python3 - "$CONF" "$port" "$proto" <<'PY'
import json,sys
p,port,proto=sys.argv[1],int(sys.argv[2]),sys.argv[3]
with open(p) as fp:
    c=json.load(fp)
protos = ["tcp","udp"] if proto == "both" else [proto]
c["forwards"]=[f for f in (c.get("forwards",[]) or []) if not (f.get("port")==port and f.get("proto") in protos)]
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
}

fwd_wizard_collect() {
  local items=() existing_csv="" prompt csv port
  if [[ -f "$CONF" ]]; then
    existing_csv="$(fwd_list_from_conf | awk '!seen[$1]++ {printf "%s%s", sep, $1; sep=","}')"
  fi
  printf '\n%sPort forwarding%s — ports entered here are exposed on THIS (Iran) server and\n' "$BOLD" "$N"
  printf 'transparently forwarded (TCP + UDP) through the tunnel to the foreign server.\n'

  if [[ -n "$existing_csv" ]]; then
    prompt="Port(s) to forward — comma separated, e.g. 1080,443 (type 'none' to disable)"
  else
    prompt="Port(s) to forward — comma separated, e.g. 1080,443 (Enter = none)"
  fi

  csv="$(ask "$prompt" "$existing_csv")" || csv=""
  if [[ -n "$csv" && "$csv" != "none" && "$csv" != "-" ]]; then
    local -a sp
    IFS=',' read -ra sp <<< "$(printf '%s' "$csv" | tr -d ' ')"
    for port in "${sp[@]}"; do
      [[ -z "$port" ]] && continue
      if ! is_port "$port"; then
        warn "  skipping invalid port: $port"
        continue
      fi
      items+=("{\"port\":${port},\"target_port\":${port},\"proto\":\"tcp\"}")
      items+=("{\"port\":${port},\"target_port\":${port},\"proto\":\"udp\"}")
      msg "  queued: ${port}/tcp+udp -> foreign:${port}"
    done
  fi

  if (( ${#items[@]} == 0 )); then
    CFG_FWD_JSON="[]"
  else
    local IFS=,
    CFG_FWD_JSON="[${items[*]}]"
  fi
}

fwd_menu() {
  while true; do
    clear
    hdr "Port Forwarding (DNAT + Static SNAT)"
    if [[ ! -f "$CONF" ]]; then warn "Set up the tunnel first."; pause; return; fi
    local role; role="$(json_get "$CONF" role)"
    [[ "$role" == "a" ]] || printf '%sNote: forwarding is normally configured on the Iran (role a) server.%s\n\n' "$Y" "$N"
    printf 'Current forwards:\n'
    local rows; rows="$(fwd_list_from_conf)"
    if [[ -z "$rows" ]]; then
      printf '  (none)\n'
    else
      printf '  %-8s %-8s %-6s\n' "PORT" "TARGET" "PROTO"
      printf '%s\n' "$rows" | awk '{printf "  %-8s %-8s %-6s\n",$1,$2,$3}'
    fi
    cat <<EOF

  ${C}1${N}) Add forward(s)
  ${C}2${N}) Remove forward(s)
  ${C}3${N}) Re-apply rules now
  ${C}0${N}) Back
EOF
    local c; c="$(ask 'Select' '0')" || return
    case "$c" in
      1)
        local ports_csv proto port n=0
        ports_csv="$(ask "Public port(s) to forward — comma separated (e.g. 443,2083)" "")"
        proto="$(ask_choice "Protocol" "both" "both" "tcp" "udp")"
        local -a add_ports
        IFS=',' read -ra add_ports <<< "$(printf '%s' "$ports_csv" | tr -d ' ')"
        for port in "${add_ports[@]}"; do
          [[ -z "$port" ]] && continue
          if ! is_port "$port"; then warn "  skipping invalid port: $port"; continue; fi
          fwd_add "$port" "$port" "$proto"
          n=$(( n + 1 ))
        done
        if (( n > 0 )); then
          fwd_apply
          msg "${n} port(s) added and applied."
        else
          err "No valid ports entered."
        fi
        pause ;;
      2)
        local ports_csv proto port
        ports_csv="$(ask "Public port(s) to remove — comma separated" "")"
        proto="$(ask_choice "Protocol to remove" "both" "both" "tcp" "udp")"
        local -a rm_ports
        IFS=',' read -ra rm_ports <<< "$(printf '%s' "$ports_csv" | tr -d ' ')"
        for port in "${rm_ports[@]}"; do
          is_port "$port" || continue
          fwd_remove "$port" "$proto"
          if [[ "$proto" == "both" ]]; then
            close_firewall "$port" tcp
            close_firewall "$port" udp
          else
            close_firewall "$port" "$proto"
          fi
        done
        fwd_apply
        msg "Forward(s) removed."
        pause ;;
      3) fwd_apply; pause ;;
      0) return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  Streamlined Interactive Setup (High-Speed Stable Defaults + IPv4/IPv6 + BBR)
# =============================================================================
interactive_setup() {
  hdr "aestun Tunnel Setup (High-Speed IPv4 & IPv6 + BBR)"
  sync_mgr_bin
  ensure_deps
  ensure_tun_device || { pause; return 1; }
  sync_clock_http
  ensure_binary || { pause; return 1; }

  printf '\n'
  detect_public_ips

  # 1. Server Role
  printf '\n%sWhich side is THIS server?%s\n' "$BOLD" "$N"
  printf '  %s1%s) Iran server    (inside / behind DPI)  -> role a, tunnel IP 10.8.0.1\n' "$C" "$N"
  printf '  %s2%s) Foreign server (outside / exit)       -> role b, tunnel IP 10.8.0.2\n' "$C" "$N"
  local sel; sel="$(ask "Select" "1")" || return 1
  if [[ "$sel" == "2" ]]; then
    CFG_ROLE="b"; CFG_LOCAL_IP="10.8.0.2"; CFG_PEER_IP="10.8.0.1"
  else
    CFG_ROLE="a"; CFG_LOCAL_IP="10.8.0.1"; CFG_PEER_IP="10.8.0.2"
  fi

  # 2. Connection Protocol (1 = tcp, 2 = udp)
  printf '\n%sConnection protocol (must match on BOTH servers):%s\n' "$BOLD" "$N"
  printf '  %s1%s) tcp\n' "$C" "$N"
  printf '  %s2%s) udp (faster, lower latency)\n' "$C" "$N"
  local proto_sel; proto_sel="$(ask "Select" "2")" || return 1
  if [[ "$proto_sel" == "1" || "${proto_sel,,}" == "tcp" ]]; then
    CFG_TRANSPORT="tcp"
  else
    CFG_TRANSPORT="udp"
  fi

  # 3. Shared Key & Fixed Cipher/Obfuscation
  CFG_KEY="${AESTUN_PSK:-$DEFAULT_PSK}"
  CFG_CIPHER="aes-gcm"
  CFG_OBFS="quic"
  CFG_SNI="www.play.google.com"
  CFG_LISTEN_PORT="$DEFAULT_PORT"
  is_port "$CFG_LISTEN_PORT" || CFG_LISTEN_PORT=51456

  # 4. Remote Server Public IP (supports IPv4, IPv6, or domain)
  printf '\n'
  local raw_host phost
  while true; do
    raw_host="$(ask_req "Public IPv4 / IPv6 / domain of the OTHER server")" || return 1
    phost="$(normalize_host_input "$raw_host")"
    if looks_like_bare_port "$phost" || [[ -z "$phost" ]]; then
      err "  '$raw_host' looks like a port number. Enter the OTHER server's IPv4, IPv6, or domain."
      continue
    fi
    break
  done
  CFG_PEER="$(format_peer_endpoint "$phost" "$CFG_LISTEN_PORT")"
  if is_ipv6 "$phost"; then
    CFG_MTU=1280
    msg "Remote endpoint configured over IPv6: ${CFG_PEER} (${CFG_TRANSPORT}, MTU=${CFG_MTU})"
  else
    CFG_MTU=1320
    msg "Remote endpoint configured over IPv4/Host: ${CFG_PEER} (${CFG_TRANSPORT}, MTU=${CFG_MTU})"
  fi

  # 5. High-Speed, Uncapped, Stable Tunnel Parameters
  CFG_TUN="tun0"
  CFG_TXQ=10000
  CFG_PAD=0
  CFG_REKEY=3600
  CFG_KA=6
  CFG_BUF="$(recommended_sock_buf)"

  CFG_DPI=false
  CFG_DPI_PROBE=false

  CFG_DESYNC=false
  CFG_DESYNC_REP=4
  CFG_DESYNC_BADSUM=false
  CFG_SPLIT=false
  CFG_JUNK=false
  CFG_JUNK_COUNT=4
  CFG_HOP=false
  CFG_HOP_PORTS="443, 8443, 2053, 2083, 2087, 2096"
  CFG_HOP_INT=180

  printf '\n'
  msg "Tunnel endpoints : ${CFG_LOCAL_IP} <-> ${CFG_PEER_IP} (${CFG_TUN}, MTU ${CFG_MTU}, proto=${CFG_TRANSPORT})"
  msg "Speed profile    : Max Speed & Stability (BBR + fq, buf=$(human "$CFG_BUF"), txq=${CFG_TXQ}, pad=0, keepalive=${CFG_KA}s)"
  msg "Anti-DPI extras  : obfs=${CFG_OBFS}, sni=${CFG_SNI}, desync=off, junk=off, hop=off (configurable in menu 11)"

  # 6. Port Forwarding (asked only on Iran server)
  CFG_FWD_JSON="[]"
  if [[ "$CFG_ROLE" == "a" ]]; then
    fwd_wizard_collect
  fi

  write_config
  write_service
  systemctl daemon-reload

  # 7. Apply BBR & Tunnel Network Optimization (IPv4 + IPv6)
  apply_network_opt "1"

  # 8. Flush stale conntrack BEFORE starting aestun, then enable & start cleanly
  systemctl enable aestun >/dev/null 2>&1 || true
  if restart_tunnel_clean >/dev/null 2>&1; then
    msg "Service enabled and started."
  else
    err "Failed to start aestun — check: journalctl -u aestun -n 50"
  fi
  sleep 1
  fwd_apply no
  write_watchdog_units

  printf '\n'
  msg "Done on the ${CFG_ROLE^^} side (${CFG_LOCAL_IP} -> ${CFG_PEER_IP})."
  printf '\n'; hdr "Quick self-check on THIS side (no ping)"
  sleep 1
  post_install_check
  return 0
}

# Local-only post-install check — service/interface/port/firewall state.
post_install_check() {
  [[ -f "$CONF" ]] || return 0
  local transport port svc_state tun
  transport="$(json_get "$CONF" transport)"; transport="${transport:-udp}"
  port="$(json_get "$CONF" listen)"; port="${port##*:}"
  tun="$(json_get "$CONF" tun_name)"; tun="${tun:-tun0}"

  svc_state="$(svc_active aestun)"
  if [[ "$svc_state" == "active" ]]; then
    msg "service: active"
  else
    err "service: ${svc_state} — check: journalctl -u aestun -n 50"
  fi

  if ip link show "$tun" >/dev/null 2>&1 && ip link show "$tun" 2>/dev/null | grep -qE "state (UP|UNKNOWN)"; then
    msg "interface ${tun}: up (MTU $(cat "/sys/class/net/${tun}/mtu" 2>/dev/null || echo '-'), txq $(cat "/sys/class/net/${tun}/tx_queue_len" 2>/dev/null || echo '-'))"
  else
    warn "interface ${tun}: not up yet (may still be negotiating)"
  fi

  if [[ -n "$port" ]]; then
    if port_is_bound "$port" "$transport"; then
      msg "carrier port ${port}/${transport}: listening locally"
    else
      warn "carrier port ${port}/${transport}: not listening yet"
    fi
    if fw_rule_present "$port" "$transport"; then
      msg "local firewall: ${port}/${transport} allowed"
    else
      open_firewall "$port" "$transport"
      msg "local firewall: ${port}/${transport} rule added"
    fi
  fi

  printf '\n%s\n' "${D}No ping test run during install — use option 4 (Connectivity Test & Diagnostics) any time to test the link to the other side.${N}"
}

# ------------------------------------------------------------------ service control
svc() {
  if [[ "$1" == "restart" ]]; then
    restart_tunnel_clean && msg "service: restart done." || err "operation 'restart' failed."
  else
    systemctl "$1" aestun && msg "service: $1 done." || err "operation '$1' failed."
  fi
}

service_menu() {
  while true; do
    clear
    local st; st="$(svc_active aestun)"
    hdr "Service Management (state: ${st})"
    cat <<EOF

  ${C}1${N}) Start service
  ${C}2${N}) Stop service
  ${C}3${N}) Restart service
  ${C}4${N}) Enable at boot
  ${C}5${N}) Disable at boot
  ${C}6${N}) Full systemd status
  ${C}0${N}) Back
EOF
    local __c; __c="$(ask 'Select' '0')" || return
    case "$__c" in
      1) svc start; pause ;;
      2) svc stop; pause ;;
      3) svc restart; pause ;;
      4) svc enable; pause ;;
      5) svc disable; pause ;;
      6) systemctl --no-pager status aestun | head -n 25; pause ;;
      0) return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# --------------------------------------------------------------------- live monitor
monitor() {
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; pause; return; }
  local iface; iface="$(json_get "$CONF" tun_name)"; iface="${iface:-tun0}"
  local prev_tx=0 prev_rx=0 first=1 prev_epoch
  prev_epoch="$(date +%s)"
  while true; do
    local now_tx now_rx txp rxp af rd up peer lastrx nowu rekey
    now_tx="$(json_get "$STATS" tx_bytes)";  now_rx="$(json_get "$STATS" rx_bytes)"
    txp="$(json_get "$STATS" tx_packets)";   rxp="$(json_get "$STATS" rx_packets)"
    af="$(json_get "$STATS" auth_fail)";     rd="$(json_get "$STATS" replay_drop)"
    up="$(json_get "$STATS" uptime_seconds)"; peer="$(json_get "$STATS" peer)"
    lastrx="$(json_get "$STATS" last_rx_unix)"; nowu="$(json_get "$STATS" now_unix)"
    rekey="$(json_get "$STATS" rekey_interval)"

    is_uint "$now_tx" || now_tx=0
    is_uint "$now_rx" || now_rx=0
    is_uint "$txp"    || txp=0
    is_uint "$rxp"    || rxp=0
    is_uint "$af"     || af=0
    is_uint "$rd"     || rd=0
    is_uint "$up"     || up=0
    is_uint "$lastrx" || lastrx=0
    is_uint "$rekey"  || rekey=0

    local now_epoch el dtx=0 drx=0
    now_epoch="$(date +%s)"; el=$(( now_epoch - prev_epoch )); (( el < 1 )) && el=1
    if [[ $first -eq 0 ]]; then
      dtx=$(( (now_tx - prev_tx) / el ))
      drx=$(( (now_rx - prev_rx) / el ))
    fi
    (( dtx < 0 )) && dtx=0; (( drx < 0 )) && drx=0
    prev_tx=$now_tx; prev_rx=$now_rx; prev_epoch=$now_epoch; first=0

    local svc_state; svc_state="$(svc_active aestun)"
    local svc_c="$R"; [[ "$svc_state" == active ]] && svc_c="$G"

    local link="down" link_c="$R"
    if ip link show "$iface" >/dev/null 2>&1; then
      if ip link show "$iface" 2>/dev/null | grep -qE "state (UP|UNKNOWN)"; then link="up"; link_c="$G"; fi
    fi

    local age="-" age_c="$Y"
    if (( lastrx > 0 )); then
      age=$(( now_epoch - lastrx ))
      (( age < 0 )) && age=0
      (( age <= 15 )) && age_c="$G"
      age="${age}s"
    fi

    local rk="static"; (( rekey > 0 )) && rk="every ${rekey}s"

    clear
    printf '%s\n' "${BOLD}${C}+-- aestun live monitor -------------------------------+${N}"
    printf '  service  : %s%-8s%s   interface %s: %s%s%s\n' "$svc_c" "$svc_state" "$N" "$iface" "$link_c" "$link" "$N"
    printf '  uptime   : %-12s last RX: %s%s%s ago\n' "$(fmt_dur "$up")" "$age_c" "$age" "$N"
    printf '  peer     : %s%s%s\n' "$W" "${peer:--}" "$N"
    printf '%s\n' "${C}+-- traffic -------------------------------------------+${N}"
    printf '  TX : %s%12s%s  (%s%s%s/s)  packets: %s\n' "$W" "$(human "$now_tx")" "$N" "$G" "$(human "$dtx")" "$N" "$txp"
    printf '  RX : %s%12s%s  (%s%s%s/s)  packets: %s\n' "$W" "$(human "$now_rx")" "$N" "$G" "$(human "$drx")" "$N" "$rxp"
    printf '%s\n' "${C}+-- security ------------------------------------------+${N}"
    printf '  auth failures (auth_fail) : %s%s%s\n' "$Y" "$af" "$N"
    printf '  replay drops              : %s%s%s\n' "$Y" "$rd" "$N"
    printf '  key rotation              : %s\n' "$rk"

    local dpi probes scans inj repl ttla loss rtt bh ciph
    dpi="$(json_get "$STATS" dpi_enabled)"
    if [[ "$dpi" == "true" ]]; then
      probes="$(json_get "$STATS" dpi_probes)"; scans="$(json_get "$STATS" dpi_scans)"
      inj="$(json_get "$STATS" dpi_injections)"; repl="$(json_get "$STATS" dpi_replays)"
      ttla="$(json_get "$STATS" dpi_ttl_anomalies)"; loss="$(json_get "$STATS" loss_pct)"
      rtt="$(json_get "$STATS" rtt_ms)"; bh="$(json_get "$STATS" dpi_blackholed_now)"
      is_uint "$probes" || probes=0
      is_uint "$scans"  || scans=0
      is_uint "$inj"    || inj=0
      is_uint "$repl"   || repl=0
      is_uint "$ttla"   || ttla=0
      : "${loss:=-}" "${rtt:=-}"
      local pc="$G"
      (( probes > 0 || repl > 0 || inj > 0 || ttla > 0 )) && pc="$R"
      printf '%s\n' "${C}+-- DPI observer --------------------------------------+${N}"
      printf '  active probes / replays   : %s%s%s / %s%s%s\n' "$pc" "$probes" "$N" "$pc" "$repl" "$N"
      printf '  injections / TTL anomalies: %s%s%s / %s%s%s\n' "$pc" "$inj" "$N" "$pc" "$ttla" "$N"
      printf '  background scanning       : %s\n' "$scans"
      printf '  path loss / RTT           : %s%%  /  %s ms\n' "$loss" "$rtt"
      if [[ "$bh" == "true" ]]; then
        printf '  %scarrier looks BLOCKED — sending, nothing coming back%s\n' "$R" "$N"
      fi
    fi
    ciph="$(json_get "$STATS" cipher)"
    [[ -n "$ciph" ]] && printf '%s\n' "${D}  cipher: ${ciph}${N}"
    printf '%s\n' "${C}+------------------------------------------------------+${N}"
    printf '%s\n' "${D}refresh every 2s — press q to quit${N}"

    local key=""
    read_tty key -r -t 2 -n 1 || true
    [[ "${key:-}" == "q" ]] && break
  done
}

# ------------------------------------------------------------------- connectivity
diag_report() {
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; return 1; }
  ensure_tun_network nowait

  local transport port peer host peer_ip pip_ip tun listen ok=1
  transport="$(json_get "$CONF" transport)"; transport="${transport:-udp}"
  listen="$(json_get "$CONF" listen)"; port="${listen##*:}"
  peer="$(json_get "$CONF" peer)"
  host="$(peer_extract_host "$peer")"
  peer_ip="$(json_get "$CONF" peer_ip)"
  pip_ip="${peer_ip%/*}"
  tun="$(json_get "$CONF" tun_name)"; tun="${tun:-tun0}"

  local svc_state; svc_state="$(svc_active aestun)"
  if [[ "$svc_state" == "active" ]]; then
    msg "service: active"
  else
    err "service: ${svc_state} — check: journalctl -u aestun -n 50"
    ok=0
  fi

  local wd_state; wd_state="$(svc_active aestun-watchdog.timer)"
  if [[ "$wd_state" == "active" ]]; then
    msg "watchdog: active"
  else
    warn "watchdog: ${wd_state} — run setup (option 1) to enable"
  fi

  local cc; cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '-')"
  msg "congestion control: ${cc} (qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo '-'))"

  if ip link show "$tun" >/dev/null 2>&1; then
    if ip link show "$tun" 2>/dev/null | grep -qE "state (UP|UNKNOWN)"; then
      msg "interface ${tun}: up ($(ip -4 -o addr show dev "$tun" 2>/dev/null | awk '{print $4}' | head -1), MTU $(cat "/sys/class/net/${tun}/mtu" 2>/dev/null || echo '-'))"
    else
      err "interface ${tun}: exists but is DOWN"; ok=0
    fi
  else
    err "interface ${tun}: does not exist yet"; ok=0
  fi

  if [[ -n "$port" ]]; then
    if port_is_bound "$port" "$transport"; then
      msg "carrier port ${port}/${transport}: listening locally (IPv4/IPv6)"
    else
      err "carrier port ${port}/${transport}: nothing is listening locally"; ok=0
    fi
    if fw_rule_present "$port" "$transport"; then
      msg "local firewall: ${port}/${transport} allowed (iptables/ip6tables)"
    else
      open_firewall "$port" "$transport"
      msg "local firewall: ${port}/${transport} rule added"
    fi
  fi

  local af; af="$(json_get "$STATS" auth_fail)"; is_uint "$af" || af=0
  if (( af > 0 )); then
    warn "auth_fail=${af} detected — ensure BOTH servers use the exact same key."
  fi

  if [[ -n "$host" ]] && is_ipv6 "$host"; then
    printf '\nChecking IPv6 carrier reachability (%s)...\n' "$host"
    if ping -6 -c 2 -W 2 "$host" >/dev/null 2>&1; then
      msg "IPv6 carrier host ${host} is reachable."
    else
      warn "No ICMPv6 ping reply from ${host} (may just have ICMPv6 filtered)."
    fi
  fi

  if [[ -n "$pip_ip" ]]; then
    printf '\nPinging %s%s%s (peer tunnel IP)...\n\n' "$W" "$pip_ip" "$N"
    if ping -c 4 -W 2 "$pip_ip"; then
      printf '\n'; msg "tunnel link is healthy — ${pip_ip} replies."
    else
      printf '\n'; err "no reply from ${pip_ip} yet (make sure the OTHER server is also installed and running with the same protocol '${transport}')."
      ok=0
    fi
  else
    err "peer_ip not set in config."; ok=0
  fi

  if (( ok == 0 )); then
    return 1
  fi
  printf '\n'; msg "Everything checks out on this side."
  return 0
}

test_conn() {
  clear
  hdr "Connectivity Test & Diagnostics"
  diag_report || true
  pause
}

show_logs() {
  clear
  hdr "Live Logs (Ctrl+C to return)"
  journalctl -u aestun -f --no-hostname 2>/dev/null || journalctl -u aestun -n 50 --no-pager
}

edit_config() {
  [[ -f "$CONF" ]] || { err "No config present."; pause; return; }
  "${EDITOR:-nano}" "$CONF"
  if confirm "Restart the service and re-apply forwarding rules?"; then
    restart_tunnel_clean && msg "Service restarted."
    sleep 1
    fwd_apply no
  fi
  pause
}

do_keygen() {
  ensure_binary || { pause; return; }
  clear
  hdr "Shared Key Management"
  local cur_k=""
  [[ -f "$CONF" ]] && cur_k="$(json_get "$CONF" key)"
  [[ -n "$cur_k" ]] && printf 'Current active key : %s%s%s\n' "$C" "$cur_k" "$N"
  printf 'Default shared key : %s%s%s\n\n' "$G" "$DEFAULT_PSK" "$N"
  cat <<EOF
  ${C}1${N}) Reset to default shared key (recommended for auto-pairing)
  ${C}2${N}) Generate a brand new random key
  ${C}3${N}) Enter a custom key manually
  ${C}0${N}) Back
EOF
  local kc new_k=""
  kc="$(ask 'Select' '0')" || return
  case "$kc" in
    1) new_k="$DEFAULT_PSK" ;;
    2) new_k="$("$BIN_DST" keygen 2>/dev/null)" ;;
    3) new_k="$(ask_req 'Paste shared key')" || return ;;
    0|*) return ;;
  esac
  if [[ -n "$new_k" && -f "$CONF" ]]; then
    python3 - "$CONF" "$new_k" <<'PY'
import json,sys
with open(sys.argv[1]) as fp:
    c=json.load(fp)
c["key"]=sys.argv[2]
with open(sys.argv[1],"w") as fp:
    json.dump(c,fp,indent=2)
PY
    chmod 600 "$CONF"
    restart_tunnel_clean >/dev/null 2>&1 || true
    msg "Key updated in $CONF and service restarted."
    printf '\nActive key (must match on BOTH servers):\n\n   %s%s%s\n\n' "$BOLD" "$new_k" "$N"
  elif [[ -n "$new_k" ]]; then
    printf '\nGenerated key:\n\n   %s%s%s\n\n' "$BOLD" "$new_k" "$N"
  fi
  pause
}

show_config() {
  clear
  hdr "Current Configuration ($CONF)"
  if [[ -f "$CONF" ]]; then
    cat "$CONF"
  else
    warn "Not configured yet."
  fi
  pause
}

# ----------------------------------------------------------- network optimization
netopt_menu() {
  while true; do
    clear
    hdr "Network Optimization & BBR Tuning"
    cat <<EOF

  ${C}1${N}) Show current kernel & buffer settings
  ${C}2${N}) Apply / re-apply BBR + FQ + 64MB Buffer Tuning
  ${C}3${N}) Remove tuning
  ${C}0${N}) Back
EOF
    local __c; __c="$(ask 'Select' '0')" || return
    case "$__c" in
      1) show_network_opt; pause ;;
      2) apply_network_opt "1"; pause ;;
      3) remove_network_opt; pause ;;
      0) return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  zapret module (DPI desync on the tunnel carrier packets — IPv4 & IPv6)
# =============================================================================
zap_installed() { [[ -x "$ZAP_BIN" ]]; }

zap_install() {
  hdr "Install zapret (builds nfqws from source)"
  ensure_deps
  export DEBIAN_FRONTEND=noninteractive
  msg "Installing build dependencies..."
  apt-get update -y >/dev/null 2>&1 || true
  if ! apt-get install -y git iptables build-essential zlib1g-dev \
        libnetfilter-queue-dev libnfnetlink-dev libmnl-dev libcap-dev >/dev/null 2>&1; then
    err "Failed to install build dependencies (apt)."; pause; return
  fi

  if [[ -d "$ZAPRET_DIR/.git" ]]; then
    warn "Repo present; updating..."
    ( cd "$ZAPRET_DIR" && git pull --ff-only ) >/dev/null 2>&1 || warn "git pull failed (continuing)."
  else
    msg "Cloning zapret..."
    git clone --depth 1 https://github.com/bol-van/zapret "$ZAPRET_DIR" \
      || { err "git clone failed."; pause; return; }
  fi

  msg "Building nfqws..."
  if make -C "$ZAPRET_DIR/nfq" nfqws >/tmp/nfqws-build.log 2>&1 && zap_installed; then
    msg "zapret ready: ${ZAP_BIN}"
    "$ZAP_BIN" --version 2>/dev/null | head -1 || true
  else
    err "Build failed. Last lines of /tmp/nfqws-build.log:"
    tail -8 /tmp/nfqws-build.log
  fi
  pause
}

zap_enable() {
  hdr "Enable zapret on the tunnel port"
  zap_installed || { err "Install zapret first (option 1)."; pause; return; }
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; pause; return; }

  local peer host port ports qnum=200 transport desync filter_flag
  peer="$(json_get "$CONF" peer)"
  host="$(peer_extract_host "$peer")"
  port="$(peer_extract_port "$peer")"
  [[ -z "$port" || -z "$host" ]] && { err "Could not read peer host/port from config."; pause; return; }
  transport="$(json_get "$CONF" transport)"; transport="${transport:-udp}"
  ports="$(zap_ports_list "$port")"
  [[ -n "$ports" ]] || ports="$port"

  if [[ "$transport" == "udp" ]]; then
    filter_flag="--filter-udp"
    desync="${filter_flag}=${ports} --dpi-desync=fake --dpi-desync-any-protocol=1 --dpi-desync-repeats=4 --dpi-desync-autottl=2"
  else
    filter_flag="--filter-tcp"
    desync="${filter_flag}=${ports} --dpi-desync=multisplit --dpi-desync-split-pos=1,4,8"
    desync+=" --new --dpi-desync=fake --dpi-desync-any-protocol=1 --dpi-desync-cutoff=n8 --dpi-desync-repeats=2 --dpi-desync-autottl=2"
  fi
  printf 'Carrier = %s%s / %s:%s%s  (watching ports: %s)\n' "$W" "$transport" "$host" "$port" "$N" "$ports"

  ensure_deps
  zap_rule del 2>/dev/null || true
  sync_mgr_bin

  cat > "$ZAP_SERVICE" <<EOF
[Unit]
Description=aestun-zapret - DPI desync (nfqws) for the tunnel carrier
After=network-online.target
Wants=network-online.target
Before=aestun.service
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=${MGR_DST} zap-rule add
ExecStart=${ZAP_BIN} --qnum=${qnum} ${desync}
ExecStartPost=-${MGR_DST} zap-rule rearm
ExecStopPost=-${MGR_DST} zap-rule del
Restart=always
RestartSec=3
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable aestun-zapret >/dev/null 2>&1
  systemctl restart aestun-zapret >/dev/null 2>&1 && msg "zapret enabled (${transport}/${ports} desync via nfqws)."
  sleep 2
  local fired; fired="$(awk -v q="$qnum" '$1==q {print $8}' /proc/net/netfilter/nfnetlink_queue 2>/dev/null)"
  if is_uint "$fired" && (( fired > 0 )); then
    msg "Desync fired on ${fired} carrier packet(s)."
  else
    warn "Queue armed (waiting for new carrier flow packets)."
  fi
  pause
}

zap_disable() {
  systemctl disable --now aestun-zapret >/dev/null 2>&1 || true
  zap_rule del 2>/dev/null || true
  msg "zapret disabled."
  pause
}

zap_status() {
  hdr "zapret Status"
  if zap_installed; then msg "installed: yes (${ZAPRET_DIR})"; else warn "installed: no"; fi
  systemctl --no-pager status aestun-zapret 2>/dev/null | head -n 12 || warn "zapret service not active."
  printf '\niptables/ip6tables rules (mangle/OUTPUT):\n'
  ipt4 -t mangle -S OUTPUT 2>/dev/null | grep NFQUEUE || true
  command -v ip6tables >/dev/null 2>&1 && ipt6 -t mangle -S OUTPUT 2>/dev/null | grep NFQUEUE || true
  pause
}

zap_remove() {
  systemctl disable --now aestun-zapret >/dev/null 2>&1 || true
  zap_rule del 2>/dev/null || true
  rm -f "$ZAP_SERVICE" "$ZAP_RULES"
  systemctl daemon-reload
  confirm "Also delete ${ZAPRET_DIR}?" && rm -rf "$ZAPRET_DIR"
  msg "zapret removed."
  pause
}

zapret_menu() {
  while true; do
    clear
    local ins="no"; zap_installed && ins="yes"
    local act; act="$(svc_active aestun-zapret)"
    hdr "Zapret Module (installed: ${ins} | service: ${act})"
    cat <<EOF

  ${C}1${N}) Install / update zapret
  ${C}2${N}) Enable on tunnel port
  ${C}3${N}) Disable zapret
  ${C}4${N}) Status & queue health
  ${C}5${N}) Remove completely
  ${C}0${N}) Back
EOF
    local __c; __c="$(ask 'Select' '0')" || return
    case "$__c" in
      1) zap_install ;;
      2) zap_enable ;;
      3) zap_disable ;;
      4) zap_status ;;
      5) zap_remove ;;
      0) return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# --------------------------------------------------------------------- uninstall
uninstall_all() {
  clear
  hdr "Uninstall Tunnel"
  if ! confirm "Remove EVERYTHING aestun installed (service, binary, config, zapret, network tuning)?"; then
    warn "Cancelled — nothing was removed."
    pause
    return
  fi
  local port="" iface="tun0"
  if [[ -f "$CONF" ]]; then
    port="$(json_get "$CONF" listen)"; port="${port##*:}"
    iface="$(json_get "$CONF" tun_name)"; iface="${iface:-tun0}"
  fi
  fwd_rule del 2>/dev/null || true
  ipt_flush_comment "aestun-fw"
  systemctl disable --now aestun >/dev/null 2>&1 || true
  systemctl disable --now aestun-watchdog.timer >/dev/null 2>&1 || true
  zap_rule del 2>/dev/null || true
  systemctl disable --now aestun-zapret >/dev/null 2>&1 || true
  rm -f "$SERVICE" "$ZAP_SERVICE" "$ZAP_RULES" "$FWD_SERVICE" "$WATCHDOG_SERVICE" "$WATCHDOG_TIMER" "$BIN_DST" "$MGR_DST"
  systemctl daemon-reload
  ip link del "$iface" 2>/dev/null || true
  if is_port "$port"; then
    close_firewall "$port" udp
    close_firewall "$port" tcp
  fi
  remove_network_opt
  rm -rf "$CONF_DIR" "$ZAPRET_DIR"
  msg "Everything removed."
  pause
}

# =============================================================================
#  DPI / probe log
# =============================================================================
dpi_enabled_in_cfg() {
  [[ -f "$CONF" ]] || return 1
  python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    c=json.load(open(sys.argv[1]))
    d=c.get("dpi_log",{"enabled":False})
    sys.exit(0 if d.get("enabled",False) else 1)
except Exception:
    sys.exit(1)
PY
}

dpi_log_path() {
  local p=""
  if [[ -f "$CONF" ]] && command -v python3 >/dev/null 2>&1; then
    p="$(python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    c=json.load(open(sys.argv[1]))
    print(c.get("dpi_log",{}).get("path",""))
except Exception:
    pass
PY
)"
  fi
  printf '%s' "${p:-$DPI_LOG}"
}

dpi_set_enabled() {
  local want="$1" lp
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; return 1; }
  lp="$(dpi_log_path)"
  python3 - "$CONF" "$want" "$lp" <<'PY'
import json,sys
p,want,lp=sys.argv[1],sys.argv[2]=="true",sys.argv[3]
with open(p) as fp:
    c=json.load(fp)
d=c.setdefault("dpi_log",{"path":lp,"probe":want})
d["enabled"]=want
d["probe"]=want
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
  msg "dpi_log.enabled = $want"
  if ask_yn "Restart aestun now to apply" "Y"; then
    restart_tunnel_clean && msg "restarted."
  fi
}

dpi_menu() {
  while true; do
    clear
    local state="off" sc="$R" lp sz
    dpi_enabled_in_cfg && { state="on"; sc="$G"; }
    lp="$(dpi_log_path)"
    sz="-"; [[ -f "$lp" ]] && sz="$(du -h "$lp" 2>/dev/null | cut -f1)"
    hdr "DPI & Probe Log (state: ${sc}${state}${N}${BOLD}${C} | size: ${sz})"
    cat <<EOF

  ${C}1${N}) Report — last 24 hours
  ${C}2${N}) Report — last 7 days
  ${C}3${N}) Live tail (high/warn findings)
  ${C}4${N}) Raw log tail
  ${C}5${N}) Self-test probe detector
  ${C}6${N}) Toggle enable / disable
  ${C}7${N}) Clear log files
  ${C}0${N}) Back
EOF
    local c; c="$(ask 'Select' '0')" || return
    case "$c" in
      1) clear; "$BIN_DST" dpi-report -log "$lp" -hours 24 2>&1 | ${PAGER:-less} -R ;;
      2) clear; "$BIN_DST" dpi-report -log "$lp" -hours 168 2>&1 | ${PAGER:-less} -R ;;
      3) clear
         printf '%s\n' "${D}streaming findings — Ctrl-C to stop${N}"
         journalctl -u aestun -f -o cat 2>/dev/null | grep --line-buffered '\[dpi\]' || true ;;
      4) clear; tail -f "$lp" || true ;;
      5) dpi_selftest ;;
      6) if dpi_enabled_in_cfg; then dpi_set_enabled false; else dpi_set_enabled true; fi; pause ;;
      7) if confirm "Delete $lp and its rotated copies?"; then
           rm -f "$lp" "$lp".[0-9]; msg "Cleared."
         fi; pause ;;
      0) return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

dpi_selftest() {
  clear
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; pause; return; }
  local port lp
  port="$(json_get "$CONF" listen)"; port="${port##*:}"
  lp="$(dpi_log_path)"
  hdr "DPI Observer Self-Test"
  printf 'Sending local test probes to 127.0.0.1:%s...\n' "$port"
  "$BIN_DST" probe -target "127.0.0.1:${port}" -mode quic -sni www.google.com -count 3 || true
  "$BIN_DST" probe -target "127.0.0.1:${port}" -mode junk -count 25 -size 200 || true

  local flush=65
  printf 'Waiting %ss for observer aggregation flush' "$flush"
  for _ in $(seq 1 $flush); do printf '.'; sleep 1; done
  printf '\n\n'
  "$BIN_DST" dpi-report -log "$lp" -hours 1
  pause
}

# =============================================================================
#  Anti-DPI & Speed Profile Menu (desync / junk / port-hop / split / presets)
# =============================================================================
antidpi_state() {
  [[ -f "$CONF" ]] || { printf 'no-config'; return; }
  python3 - "$CONF" 2>/dev/null <<'PY' || printf 'parse-error'
import json,sys
with open(sys.argv[1]) as fp:
    c=json.load(fp)
def st(k):
    v=c.get(k,{})
    return "on" if isinstance(v,dict) and v.get("enabled") else "off"
print("pad=%s ka=%ss desync=%s junk=%s hop=%s split=%s"%(
    c.get("pad_max",0), c.get("keepalive",6),
    st("desync"), st("junk"), st("hop"), st("split")))
PY
}

antidpi_apply_preset() {
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; return 1; }
  local mode="$1" buf
  buf="$(recommended_sock_buf)"
  python3 - "$CONF" "$mode" "$buf" <<'PY'
import json,sys
p,mode,buf=sys.argv[1],sys.argv[2],int(sys.argv[3])
with open(p) as fp:
    c=json.load(fp)
c["rcvbuf"]=buf
c["sndbuf"]=buf
c["txqueuelen"]=10000
c["keepalive"]=6
if mode=="speed":
    c["pad_max"]=0
    c.setdefault("desync",{})["enabled"]=False
    c.setdefault("junk",{})["enabled"]=False
    c.setdefault("hop",{})["enabled"]=False
    c.setdefault("split",{})["enabled"]=False
    c.setdefault("dpi_log",{})["enabled"]=False
    c["dpi_log"]["probe"]=False
elif mode=="balanced":
    c["pad_max"]=16
    c.setdefault("desync",{})["enabled"]=False
    c.setdefault("junk",{}).update({"enabled":True,"count":4,"min_ms":5,"max_ms":25})
    c.setdefault("hop",{})["enabled"]=False
    c.setdefault("split",{})["enabled"]=False
elif mode=="heavy":
    c["pad_max"]=32
    c.setdefault("desync",{}).update({"enabled":True,"repeats":3,"autottl":True,"delta":-1,"badsum":False})
    c.setdefault("junk",{}).update({"enabled":True,"count":6,"min_ms":5,"max_ms":30})
    c.setdefault("hop",{}).update({"enabled":True,"ports":c.get("hop",{}).get("ports",[443,8443,2053,2083,2087,2096]),"interval":180})
    c.setdefault("split",{})["enabled"]=False
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
  msg "Applied '${mode}' profile to ${CONF}. (Apply the SAME profile on the other server if hop changed.)"
}

antidpi_set() {
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; return 1; }
  python3 - "$CONF" "$1" "$2" <<'PY'
import json,sys
p,mod,want=sys.argv[1],sys.argv[2],sys.argv[3]=="true"
with open(p) as fp:
    c=json.load(fp)
c.setdefault(mod,{})["enabled"]=want
d=c[mod]
if mod=="desync": d.setdefault("repeats",3); d.setdefault("autottl",True); d.setdefault("delta",-1); d.setdefault("badsum",False)
if mod=="junk":   d.setdefault("count",4); d.setdefault("min_ms",5); d.setdefault("max_ms",25)
if mod=="hop":    d.setdefault("ports",[443,8443,2053,2083,2087,2096]); d.setdefault("interval",180)
if mod=="split":  d.setdefault("frag_pos",24)
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
}

antidpi_set_hop_ports() {
  local hp
  hp="$(ask "Port set (comma separated, IDENTICAL on BOTH servers)" "443,8443,2053,2083,2087,2096")"
  hp="$(printf '%s' "$hp" | tr -d ' ')"
  python3 - "$CONF" "$hp" <<'PY'
import json,sys
p,ports=sys.argv[1],[int(x) for x in sys.argv[2].split(',') if x.strip().isdigit()]
with open(p) as fp:
    c=json.load(fp)
c.setdefault("hop",{})["ports"]=ports or [443,8443,2053,2083,2087,2096]
with open(p,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
  local p
  for p in ${hp//,/ }; do
    open_firewall "$p" udp
    open_firewall "$p" tcp
  done
  msg "Hop ports configured and opened in local firewall (IPv4 & IPv6)."
}

antidpi_menu() {
  local changed=0
  while true; do
    clear
    local state; state="$(antidpi_state)"
    hdr "Speed & Anti-DPI Hardening (${state})"
    cat <<EOF

  ${G}Presets (recommended):${N}
  ${C}1${N}) Max Speed & Stability  (pad=0, desync/junk/hop/split=off, uncapped)
  ${C}2${N}) Balanced Anti-DPI      (pad=16, light junk, no hop stalls)
  ${C}3${N}) Heavy Anti-DPI         (pad=32, desync + junk + 180s port-hop)

  ${G}Manual toggles:${N}
  ${C}4${N}) Toggle desync (fake QUIC injector)
  ${C}5${N}) Toggle junk (flow-start cover packets)
  ${C}6${N}) Toggle port hopping (keyed port rotation)
  ${C}7${N}) Toggle split (IP-fragment fakes)
  ${C}8${N}) Configure port-hopping ports
  ${C}0${N}) Back & Apply
EOF
    local c; c="$(ask 'Select' '0')" || return
    case "$c" in
      1) antidpi_apply_preset speed; changed=1; sleep 1 ;;
      2) antidpi_apply_preset balanced; changed=1; sleep 1 ;;
      3) antidpi_apply_preset heavy; changed=1; sleep 1 ;;
      4) if [[ "$state" == *desync=on* ]]; then antidpi_set desync false; else antidpi_set desync true; fi; changed=1 ;;
      5) if [[ "$state" == *junk=on* ]]; then antidpi_set junk false; else antidpi_set junk true; fi; changed=1 ;;
      6) if [[ "$state" == *hop=on* ]]; then
           antidpi_set hop false
         else
           antidpi_set hop true
           antidpi_set_hop_ports
         fi; changed=1 ;;
      7) if [[ "$state" == *split=on* ]]; then antidpi_set split false; else antidpi_set split true; fi; changed=1 ;;
      8) antidpi_set_hop_ports; changed=1; pause ;;
      0)
        if (( changed == 1 )); then
          restart_tunnel_clean >/dev/null 2>&1 || true
          sleep 1
          fwd_apply no >/dev/null 2>&1 || true
        fi
        return ;;
      *) warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  Auto-test (uncapped iperf3 + safe password cleanup)
# =============================================================================
autotest() {
  clear; hdr "Auto-Test Methods & Protocols (Uncapped)"
  [[ -f "$CONF" ]] || { err "Set up the tunnel first."; pause; return; }
  local role; role="$(json_get "$CONF" role)"
  [[ "$role" == "a" ]] || { err "Run auto-test from the role 'a' (Iran) server."; pause; return; }
  ensure_deps
  command -v sshpass >/dev/null 2>&1 || apt-get install -y sshpass >/dev/null 2>&1 || true
  command -v sshpass >/dev/null 2>&1 || { err "sshpass is required (apt-get install sshpass)."; pause; return; }

  local peer host; peer="$(json_get "$CONF" peer)"
  host="$(peer_extract_host "$peer")"
  printf '\n%sThis tests multiple speed & anti-DPI profiles across BOTH servers (~4-5 minutes).%s\n\n' "$Y" "$N"
  local fuser fhost fpass
  fhost="$(ask 'Foreign (role b) SSH host (IPv4 or IPv6)' "$host")" || return
  fhost="$(strip_brackets "$fhost")"
  fuser="$(ask 'Foreign SSH user' 'root')" || return
  printf '%sForeign SSH password%s (hidden): ' "$W" "$N"; read_tty fpass -rs; printf '\n'
  [[ -n "$fpass" ]] || { err "No password provided."; pause; return; }

  local pwf RESULTFILE
  pwf="$(mktemp)"; chmod 600 "$pwf"; printf '%s' "$fpass" > "$pwf"; unset fpass
  RESULTFILE="$(mktemp)"
  cleanup_autotest() {
    shred -u "${pwf:-}" 2>/dev/null || rm -f "${pwf:-}"
    rm -f "${RESULTFILE:-}" "${CONF}.autotest.bak" "${CONF}.try" "${CONF}.best"
    trap - RETURN INT TERM
  }
  trap cleanup_autotest RETURN INT TERM

  local -a RSSH=(sshpass -f "$pwf" ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "${fuser}@${fhost}")
  if ! "${RSSH[@]}" 'echo ok' >/dev/null 2>&1; then
    err "SSH connection to foreign server failed."
    pause; return
  fi
  msg "SSH to foreign server OK."

  local RCONF="/etc/aestun/config.json"
  cp -a "$CONF" "${CONF}.autotest.bak"
  "${RSSH[@]}" "cp -a $RCONF ${RCONF}.autotest.bak" >/dev/null 2>&1
  local peer_ip; peer_ip="$(json_get "$CONF" peer_ip)"; peer_ip="${peer_ip%/*}"; peer_ip="${peer_ip:-10.8.0.2}"

  local variants=(
    "udp-max-speed|{\"transport\":\"udp\",\"obfs\":\"quic\",\"pad_max\":0,\"keepalive\":10}"
    "udp-balanced|{\"transport\":\"udp\",\"obfs\":\"quic\",\"pad_max\":16,\"keepalive\":10,\"junk\":{\"enabled\":true,\"count\":4}}"
    "udp-desync+junk|{\"transport\":\"udp\",\"obfs\":\"quic\",\"pad_max\":16,\"desync\":{\"enabled\":true,\"repeats\":3},\"junk\":{\"enabled\":true,\"count\":4}}"
    "udp-port-hop|{\"transport\":\"udp\",\"obfs\":\"quic\",\"pad_max\":0,\"hop\":{\"enabled\":true,\"ports\":[443,8443,2053,2083,2087,2096],\"interval\":180}}"
    "tcp-max-speed|{\"transport\":\"tcp\",\"obfs\":\"quic\",\"pad_max\":0,\"keepalive\":10}"
    "tcp+junk|{\"transport\":\"tcp\",\"obfs\":\"quic\",\"pad_max\":0,\"junk\":{\"enabled\":true,\"count\":4}}"
  )

  local best_name="" best_loss=100 best_rate="-" best_score=-1000000 best_over="{}"
  printf '%-18s %6s %8s %8s  %s\n' "VARIANT" "LOSS%" "PING_ms" "Mbit/s" "NOTE" | tee "$RESULTFILE"
  printf '%s\n' "--------------------------------------------------------------" | tee -a "$RESULTFILE"

  local v name over
  for v in "${variants[@]}"; do
    name="${v%%|*}"; over="${v#*|}"
    autotest_merge "${CONF}.autotest.bak" "$over" "$CONF"
    "${RSSH[@]}" "$(autotest_merge_remote_cmd "${RCONF}.autotest.bak" "$over" "$RCONF")" >/dev/null 2>&1
    printf '%s testing %-20s%s ' "$D" "$name" "$N"
    "${RSSH[@]}" 'systemctl restart aestun' >/dev/null 2>&1
    restart_tunnel_clean >/dev/null 2>&1
    sleep 2
    fwd_apply no >/dev/null 2>&1 || true
    "${RSSH[@]}" "${MGR_DST} fwd-rule add" >/dev/null 2>&1 || true
    local up=0 r1 r2 i
    for i in 1 2 3 4 5 6 7 8; do
      r1="$(json_get "$STATS" rx_packets)"; sleep 2; r2="$(json_get "$STATS" rx_packets)"
      is_uint "$r1" || r1=0; is_uint "$r2" || r2=0
      (( r2 > r1 )) && { up=1; break; }
    done
    local loss pingms rate transport throttled=0
    transport="$(json_get "$CONF" transport)"; transport="${transport:-udp}"
    if [[ "$up" == 1 ]]; then
      rate="-"; local r_start="-" r_end="-"
      if command -v iperf3 >/dev/null 2>&1 && "${RSSH[@]}" "command -v iperf3 >/dev/null 2>&1"; then
        "${RSSH[@]}" "pkill -x iperf3 2>/dev/null; (iperf3 -s -B $peer_ip -D 2>/dev/null || true)" >/dev/null 2>&1
        sleep 1
        local ivals; ivals="$(iperf3 -c "$peer_ip" -P 4 -t 16 -i 8 -O 1 2>/dev/null \
          | awk '/\[SUM\]/ && /bits\/sec/ && !/sender|receiver/{
              for(i=1;i<=NF;i++) if($i ~ /bits\/sec/){
                v=$(i-1)+0;
                if($i=="Gbits/sec") v=v*1000;
                else if($i=="Kbits/sec") v=v/1000;
                else if($i=="bits/sec") v=v/1000000;
                printf "%.2f\n", v
              }}')"
        r_start="$(printf '%s\n' "$ivals" | head -1)"; r_end="$(printf '%s\n' "$ivals" | tail -1)"
        rate="${r_end:--}"
        if [[ "$r_start" =~ ^[0-9.]+$ && "$r_end" =~ ^[0-9.]+$ ]]; then
          awk "BEGIN{exit !($r_start>20 && $r_end < $r_start*0.45)}" && throttled=1
        fi
      fi
      local pout; pout="$(ping -c 30 -i 0.3 -W 2 "$peer_ip" 2>/dev/null || true)"
      loss="$(printf '%s' "$pout" | sed -nE 's/.* ([0-9.]+)% packet loss.*/\1/p' | head -1)"
      pingms="$(printf '%s' "$pout" | sed -nE 's#.*= [0-9.]+/([0-9.]+)/.*#\1#p' | head -1)"
      awk "BEGIN{exit !(${loss:-100} >= 25)}" && throttled=1
    else
      loss="100"; pingms="-"; rate="0"; throttled=1
    fi
    : "${loss:=100}" "${pingms:=-}" "${rate:=-}"
    local tag=""; [[ "$throttled" == 1 ]] && tag="THROTTLED"
    printf '%-18s %6s %8s %8s  %s\n' "$name" "$loss" "$pingms" "$rate" "$tag" | tee -a "$RESULTFILE"
    local score
    if [[ "$throttled" == 1 ]]; then
      score=-100000
    else
      score="$(awk -v r="$rate" -v l="$loss" -v t="$transport" 'BEGIN{
        rr=(r ~ /^[0-9.]+$/)?r:0; ll=(l ~ /^[0-9.]+$/)?l:100;
        printf "%.2f", rr - ll*5 + (t=="udp"?20:0)}')"
    fi
    awk "BEGIN{exit !($score > $best_score)}" && {
      best_score="$score"; best_name="$name"; best_loss="$loss"; best_rate="$rate"; best_over="$over"
    }
  done

  "${RSSH[@]}" 'pkill -x iperf3 2>/dev/null' >/dev/null 2>&1 || true
  echo
  hdr "Auto-Test Results"
  cat "$RESULTFILE"
  echo
  if [[ -n "$best_name" ]]; then
    msg "Best variant: ${BOLD}${best_name}${N} (loss ${best_loss}%, ~${best_rate} Mbit/s)"
    if ask_yn "Apply '${best_name}' to BOTH servers now" "Y"; then
      autotest_merge "${CONF}.autotest.bak" "$best_over" "$CONF"
      "${RSSH[@]}" "$(autotest_merge_remote_cmd "${RCONF}.autotest.bak" "$best_over" "$RCONF")" >/dev/null 2>&1
      chmod 600 "$CONF"; "${RSSH[@]}" "chmod 600 $RCONF" >/dev/null 2>&1
      "${RSSH[@]}" 'systemctl restart aestun' >/dev/null 2>&1
      restart_tunnel_clean >/dev/null 2>&1
      sleep 1
      fwd_apply no
      msg "Applied '${best_name}' on both servers."
    else
      cp "${CONF}.autotest.bak" "$CONF"; "${RSSH[@]}" "cp ${RCONF}.autotest.bak $RCONF" >/dev/null 2>&1
      "${RSSH[@]}" 'systemctl restart aestun' >/dev/null 2>&1; restart_tunnel_clean >/dev/null 2>&1
      warn "Reverted to pre-test configuration."
    fi
  else
    err "No variant succeeded; reverting."
    cp "${CONF}.autotest.bak" "$CONF"; "${RSSH[@]}" "cp ${RCONF}.autotest.bak $RCONF" >/dev/null 2>&1
    "${RSSH[@]}" 'systemctl restart aestun' >/dev/null 2>&1; restart_tunnel_clean >/dev/null 2>&1
  fi
  "${RSSH[@]}" "rm -f ${RCONF}.autotest.bak" >/dev/null 2>&1 || true
  pause
}

autotest_merge() {
  python3 - "$1" "$2" > "$3" <<'PY'
import json,sys
with open(sys.argv[1]) as fp:
    c=json.load(fp)
o=json.loads(sys.argv[2])
def m(a,b):
    for k,v in b.items():
        a[k]=m(a[k],v) if isinstance(v,dict) and isinstance(a.get(k),dict) else v
    return a
for blk in ("desync","junk","hop","split","tcp_rotate"):
    c.setdefault(blk,{})["enabled"]=False
c["transport"]="udp"; c["obfs"]="quic"
m(c,o)
json.dump(c,sys.stdout,indent=2)
PY
}

autotest_merge_remote_cmd() {
  local py; py=$(cat <<'PY'
import json,sys,base64
base,ovr,out=sys.argv[1],base64.b64decode(sys.argv[2]).decode(),sys.argv[3]
with open(base) as fp:
    c=json.load(fp)
o=json.loads(ovr)
def m(a,b):
    for k,v in b.items():
        a[k]=m(a[k],v) if isinstance(v,dict) and isinstance(a.get(k),dict) else v
    return a
for blk in ("desync","junk","hop","split","tcp_rotate"):
    c.setdefault(blk,{})["enabled"]=False
c["transport"]="udp"; c["obfs"]="quic"
m(c,o)
with open(out,"w") as fp:
    json.dump(c,fp,indent=2)
PY
)
  local ovr_b64; ovr_b64="$(printf '%s' "$2" | base64 -w0)"
  printf "python3 -c %q %q %q %q" "$py" "$1" "$ovr_b64" "$3"
}

# =============================================================================
#  Clean Vertical Main Menu (Numbered 1 to 15 + 0)
# =============================================================================
status_panel() {
  local st role peer wd lip pip trn mtu cc
  st="$(svc_active aestun)"
  wd="$(svc_active aestun-watchdog.timer)"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '-')"
  local st_c="$R"; [[ "$st" == active ]] && st_c="$G"
  local wd_c="$Y"; [[ "$wd" == active ]] && wd_c="$G"
  if [[ -f "$CONF" ]]; then
    role="$(json_get "$CONF" role)"
    peer="$(json_get "$CONF" peer)"
    lip="$(json_get "$CONF" local_ip)"
    pip="$(json_get "$CONF" peer_ip)"
    trn="$(json_get "$CONF" transport)"
    mtu="$(json_get "$CONF" mtu)"
  fi
  printf '  Service  : %s%-10s%s  Watchdog : %s%-10s%s  CC: %s%s%s\n' "$st_c" "$st" "$N" "$wd_c" "$wd" "$N" "$G" "$cc" "$N"
  printf '  Role     : %-10s  Arch     : %s (MTU %s)\n' "${role:-unconfigured}" "$(arch_tag)" "${mtu:--}"
  printf '  Local IP : %-10s  Peer IP  : %s\n' "${lip:--}" "${pip:--}"
  printf '  Remote   : %s (%s)\n' "${peer:--}" "${trn:-udp}"
}

main_menu() {
  while true; do
    clear
    printf '%s\n' "${BOLD}${C}====================================================${N}"
    printf '%s\n' "${BOLD}${W}          AESTUN — ANTI-DPI TUNNEL MANAGER          ${N}"
    printf '%s\n' "${BOLD}${C}====================================================${N}"
    status_panel
    cat <<EOF
${C}----------------------------------------------------${N}
  ${C} 1${N}) Setup / Reconfigure Tunnel
  ${C} 2${N}) Live Monitoring Dashboard
  ${C} 3${N}) Service Management
  ${C} 4${N}) Connectivity Test & Diagnostics
  ${C} 5${N}) Live Logs
  ${C} 6${N}) Show Configuration
  ${C} 7${N}) Edit Configuration
  ${C} 8${N}) Shared Key Management
  ${C} 9${N}) Network Optimization & BBR Tuning
  ${C}10${N}) DPI & Probe Log
  ${C}11${N}) Speed & Anti-DPI Profiles (Desync / Junk / Hop)
  ${C}12${N}) Auto-Test Methods & Profiles
  ${C}13${N}) Port Forwarding (DNAT / SNAT)
  ${C}14${N}) Zapret Module (NFQUEUE Bypass)
  ${C}15${N}) Uninstall Tunnel
  ${C} 0${N}) Exit
${C}----------------------------------------------------${N}
EOF
    local __c; __c="$(ask 'Select option' '0')" || { clear; exit 0; }
    case "$__c" in
      1)  interactive_setup; pause ;;
      2)  monitor ;;
      3)  service_menu ;;
      4)  test_conn ;;
      5)  show_logs ;;
      6)  show_config ;;
      7)  edit_config ;;
      8)  do_keygen ;;
      9)  netopt_menu ;;
      10) dpi_menu ;;
      11) antidpi_menu ;;
      12) autotest ;;
      13) fwd_menu ;;
      14) zapret_menu ;;
      15) uninstall_all ;;
      0)  clear; exit 0 ;;
      *)  warn "Invalid option"; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  zap-rule — NFQUEUE plumbing for the tunnel carrier (IPv4 & IPv6)
# =============================================================================
zap_ports_list() {
  local base="$1" extra=""
  if [[ -f "$CONF" ]] && command -v python3 >/dev/null 2>&1; then
    extra="$(python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    c=json.load(open(sys.argv[1]))
    h=c.get("hop",{})
    if isinstance(h,dict) and h.get("enabled"):
        print(" ".join(str(x) for x in h.get("ports",[]) if str(x).isdigit()))
except Exception:
    pass
PY
)"
  fi
  printf '%s %s\n' "$base" "$extra" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -
}

zap_rule() {
  local peer host base_port ports qnum=200 resolved target_v4="" target_v6=""
  case "${1:-}" in
    del)
      ipt_flush_comment "aestun-zap"
      return 0 ;;
  esac

  peer="$(json_get "$CONF" peer)"
  host="$(peer_extract_host "$peer")"
  base_port="$(peer_extract_port "$peer")"
  [[ -n "$host" && -n "$base_port" ]] || { echo "zap-rule: cannot read peer from $CONF" >&2; return 1; }
  ports="$(zap_ports_list "$base_port")"
  [[ -n "$ports" ]] || ports="$base_port"

  resolved="$(resolve_host_ips "$host")"
  target_v4="${resolved%%|*}"
  target_v6="${resolved#*|}"

  local -a dport_match=(--dport "$ports")
  [[ "$ports" == *,* ]] && dport_match=(-m multiport --dports "$ports")

  local -a target=(-m comment --comment aestun-zap -j NFQUEUE --queue-num "$qnum" --queue-bypass)
  local pr
  case "${1:-}" in
    add)
      ipt_flush_comment "aestun-zap"
      for pr in tcp udp; do
        if [[ -n "$target_v4" ]]; then
          ipt4 -t mangle -A OUTPUT -d "$target_v4" -p "$pr" "${dport_match[@]}" \
            -m connbytes --connbytes-dir both --connbytes-mode packets --connbytes 1:8 \
            "${target[@]}" 2>/dev/null || true
        fi
        if [[ -n "$target_v6" ]] && command -v ip6tables >/dev/null 2>&1; then
          ipt6 -t mangle -A OUTPUT -d "$target_v6" -p "$pr" "${dport_match[@]}" \
            -m connbytes --connbytes-dir both --connbytes-mode packets --connbytes 1:8 \
            "${target[@]}" 2>/dev/null || true
        fi
      done ;;
    rearm)
      command -v conntrack >/dev/null 2>&1 || return 0
      local i p
      for i in $(seq 1 50); do
        awk -v q="$qnum" '$1==q {f=1} END{exit !f}' /proc/net/netfilter/nfnetlink_queue 2>/dev/null && break
        sleep 0.1
      done
      for p in ${ports//,/ }; do
        for pr in tcp udp; do
          if [[ -n "$target_v4" ]]; then
            conntrack -D -p "$pr" -s "$target_v4" --dport "$p" >/dev/null 2>&1 || true
            conntrack -D -p "$pr" -d "$target_v4" --dport "$p" >/dev/null 2>&1 || true
          fi
          if [[ -n "$target_v6" ]]; then
            conntrack -D -f ipv6 -p "$pr" -s "$target_v6" --dport "$p" >/dev/null 2>&1 || true
            conntrack -D -f ipv6 -p "$pr" -d "$target_v6" --dport "$p" >/dev/null 2>&1 || true
          fi
        done
      done
      return 0 ;;
    *) echo "usage: $0 zap-rule {add|del|rearm}" >&2; return 1 ;;
  esac
}

# =============================================================================
#  Watchdog — self-heals a silently-wedged tunnel without false restarts
# =============================================================================
write_watchdog_units() {
  cat > "$WATCHDOG_SERVICE" <<EOF
[Unit]
Description=aestun watchdog - restart the tunnel if it goes silent
After=aestun.service

[Service]
Type=oneshot
ExecStart=${MGR_DST} watchdog-check
EOF

  cat > "$WATCHDOG_TIMER" <<EOF
[Unit]
Description=Run the aestun watchdog periodically

[Timer]
OnBootSec=60s
OnUnitActiveSec=15s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now aestun-watchdog.timer >/dev/null 2>&1 || true
}

watchdog_check() {
  [[ -f "$CONF" ]] || return 0
  mkdir -p "$(dirname "$WATCHDOG_STATE")"

  if [[ "$(svc_active aestun)" != "active" ]]; then
    restart_tunnel_clean >/dev/null 2>&1 || true
    return 0
  fi

  ensure_tun_network nowait

  # Allow freshly started service 30s grace period to complete handshake
  local up; up="$(json_get "$STATS" uptime_seconds)"
  if is_uint "$up" && (( up < 30 )); then
    return 0
  fi

  local _cs_now _cs_last=0
  _cs_now="$(date +%s)"
  [[ -f "$CLOCK_SYNC_STATE" ]] && _cs_last="$(cat "$CLOCK_SYNC_STATE" 2>/dev/null || echo 0)"
  is_uint "$_cs_last" || _cs_last=0
  if (( _cs_now - _cs_last >= CLOCK_SYNC_INTERVAL )); then
    echo "$_cs_now" > "$CLOCK_SYNC_STATE"
    sync_clock_http
  fi

  local peer_ip pip_ip
  peer_ip="$(json_get "$CONF" peer_ip)"
  pip_ip="${peer_ip%/*}"
  if [[ -n "$pip_ip" ]] && ping -c 2 -W 2 "$pip_ip" >/dev/null 2>&1; then
    echo 0 > "$WATCHDOG_FAILS"
    return 0
  fi

  local ka lastrx real_now age thresh fails=0 role cooldown
  ka="$(json_get "$CONF" keepalive)"; is_uint "$ka" || ka=6
  lastrx="$(json_get "$STATS" last_rx_unix)"; is_uint "$lastrx" || lastrx=0
  real_now="$(date +%s)"

  if (( lastrx > 0 )); then
    age=$(( real_now - lastrx ))
  else
    age=999
  fi
  thresh=$(( ka * 3 )); (( thresh < 24 )) && thresh=24
  (( age < thresh )) && { echo 0 > "$WATCHDOG_FAILS"; return 0; }

  # Require 2 consecutive failed intervals before restarting (prevents micro-jitter drops)
  [[ -f "$WATCHDOG_FAILS" ]] && fails="$(cat "$WATCHDOG_FAILS" 2>/dev/null || echo 0)"
  is_uint "$fails" || fails=0
  fails=$(( fails + 1 ))
  echo "$fails" > "$WATCHDOG_FAILS"
  (( fails < 2 )) && return 0

  # Stagger cooldown across roles so both servers never restart in lockstep
  role="$(json_get "$CONF" role)"
  cooldown=45
  [[ "$role" == "b" ]] && cooldown=75

  local last_restart=0
  [[ -f "$WATCHDOG_STATE" ]] && last_restart="$(cat "$WATCHDOG_STATE" 2>/dev/null || echo 0)"
  is_uint "$last_restart" || last_restart=0
  (( real_now - last_restart < cooldown )) && return 0

  logger -t aestun-watchdog "no reply from ${pip_ip:-peer} for ${age}s (${fails} checks) — flushing conntrack, syncing clock and restarting aestun" 2>/dev/null || true
  echo "$real_now" > "$WATCHDOG_STATE"
  echo 0 > "$WATCHDOG_FAILS"
  sync_clock_http
  restart_tunnel_clean >/dev/null 2>&1 || true
}

# =============================================================================
#  build — cross-compile a static Linux binary
# =============================================================================
do_build() {
  local arch="${1:-amd64}" mode="${2:-plain}"
  command -v go >/dev/null 2>&1 || { err "Go is not installed."; return 1; }
  check_build_deps
  local out="aestun-linux-${arch}"

  if [[ "$mode" == "obfuscate" || "$mode" == "garble" ]]; then
    if ! command -v garble >/dev/null 2>&1; then
      warn "garble not found; installing..."
      go install mvdan.cc/garble@latest >/dev/null 2>&1 || go install github.com/burrowers/garble@latest >/dev/null 2>&1
      command -v garble >/dev/null 2>&1 || export PATH="$PATH:$(go env GOPATH)/bin"
    fi
    if command -v garble >/dev/null 2>&1; then
      out="aestun-linux-${arch}-obf"
      ( cd "$LIB_DIR" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
          garble -tiny -literals build -trimpath -o "$out" . ) \
        && msg "built (obfuscated): ${out}" \
        && return 0
      err "garble build failed; falling back to plain build."
    else
      err "could not obtain garble; doing a plain build instead."
    fi
  fi

  local tags=()
  if [[ "$mode" == "pprof" ]]; then
    tags=(-tags pprof); out="${out}-pprof"
  fi
  ( cd "$LIB_DIR" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build "${tags[@]}" -trimpath -ldflags "-s -w" -o "$out" . ) \
    && msg "built: ${out}" \
    && printf '   copy to a server:  scp %s root@SERVER:/usr/local/bin/aestun\n' "$out"
}

# =============================================================================
#  upgrade (applies bug fixes & BBR tuning to existing installs without wiping user anti-DPI)
# =============================================================================
do_upgrade() {
  need_root
  [[ -f "$CONF" ]] || { err "Nothing to upgrade: $CONF does not exist. Run 'install' first."; exit 1; }
  hdr "aestun Upgrade & Speed Optimization"

  local stamp bak sock_buf
  stamp="$(date +%Y%m%d-%H%M%S)"
  bak="/root/aestun-upgrade-${stamp}"
  mkdir -p "$bak"
  cp -a "$CONF" "$bak/config.json"
  [[ -f "$BIN_DST" ]] && cp -a "$BIN_DST" "$bak/aestun.bin"
  [[ -f "$SERVICE" ]] && cp -a "$SERVICE" "$bak/aestun.service"
  msg "Backup saved in $bak"

  sync_mgr_bin
  ensure_deps
  ensure_tun_device || return 1
  sync_clock_http
  ensure_binary || { err "No binary available."; return 1; }

  write_service
  systemctl daemon-reload
  apply_network_opt "1"
  write_watchdog_units

  sock_buf="$(recommended_sock_buf)"
  python3 - "$CONF" "$DPI_LOG" "$DEFAULT_PSK" "$DEFAULT_PORT" "$sock_buf" <<'PY'
import json,sys
path,logpath,def_psk,def_port,sock_buf=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4],int(sys.argv[5])
with open(path) as fp:
    c=json.load(fp)
c["cipher"]="aes-gcm"
if not c.get("key"):
    c["key"]=def_psk

# Auto-repair corrupted markdown SNI if present
sni=str(c.get("sni",""))
if not sni or "[" in sni or "(" in sni or "http" in sni:
    c["sni"]="www.play.google.com"

if "local_ip" in c and "/" in str(c["local_ip"]):
    c["local_ip"]=str(c["local_ip"]).split("/")[0]
if "peer_ip" in c and "/" in str(c["peer_ip"]):
    c["peer_ip"]=str(c["peer_ip"]).split("/")[0]
l=c.get("listen",":"+def_port)
port=l.split(":")[-1] if ":" in l else def_port
c["listen"]=":"+port

# High-speed & stability tuning
peer=str(c.get("peer",""))
is_v6 = peer.startswith("[") or peer.count(":") > 1
c["mtu"] = 1280 if is_v6 else 1320
c["txqueuelen"] = 10000
c["rcvbuf"] = sock_buf
c["sndbuf"] = sock_buf
c.setdefault("pad_max", 0)
c["keepalive"] = 6

d=c.setdefault("dpi_log",{})
d["path"]=logpath
d.setdefault("enabled", False)
d.setdefault("probe", False)

c.setdefault("desync",{}).setdefault("enabled", False)
c.setdefault("junk",{}).setdefault("enabled", False)
c.setdefault("hop",{}).setdefault("enabled", False)
c["hop"].setdefault("interval", 180)
c.setdefault("split",{}).setdefault("enabled", False)

with open(path,"w") as fp:
    json.dump(c,fp,indent=2)
PY
  chmod 600 "$CONF"
  msg "Config upgraded for max speed & stability (MTU tuned, BBR applied, buf=$(human "$sock_buf"), txq=10000)."

  restart_tunnel_clean && msg "aestun restarted." || err "restart failed — see: journalctl -u aestun -n 50"
  sleep 1
  fwd_apply no
}

# =============================================================================
#  installer entry
# =============================================================================
do_install() {
  need_root
  printf '%s\n' "${BOLD}${C}"
  cat <<'BANNER'
   +---------------------------------------------+
   |   aestun — AES-256-GCM anti-DPI tunnel      |
   |   server-to-server installer (IPv4 & IPv6)  |
   +---------------------------------------------+
BANNER
  printf '%s\n' "${N}"
  interactive_setup || { err "Setup aborted."; exit 1; }
  sync_mgr_bin
}

# =============================================================================
#  dispatcher
# =============================================================================
case "${1:-menu}" in
  zap-rule)       shift; zap_rule "$@"; exit $? ;;
  fwd-rule)       shift; fwd_rule "$@"; exit $? ;;
  watchdog-check) shift; watchdog_check "$@"; exit $? ;;
  fetch-core)     fetch_core; exit $? ;;
  build)          shift; do_build "$@"; exit $? ;;
  dpi-report)     shift; "$BIN_DST" dpi-report -config "$CONF" "$@"; exit $? ;;
  install)        need_root; auto_bootstrap; do_install; exit $? ;;
  upgrade)        do_upgrade; exit $? ;;
  menu|"")        need_root; auto_bootstrap; sync_mgr_bin; main_menu ;;
  -h|--help|help)
    cat <<'USAGE'
aestun.sh — installer + manager + monitor + zapret + build + port-forward.

  sudo ./aestun.sh                     open management menu
  sudo ./aestun.sh install             interactive installer
  sudo ./aestun.sh upgrade             upgrade binary, BBR speed tuning and unit files
  ./aestun.sh build [arch] [obfuscate] cross-compile binary
  ./aestun.sh dpi-report               summarise the DPI/probe log
  ./aestun.sh zap-rule {add|del|rearm} NFQUEUE helper
  ./aestun.sh fwd-rule {pre|add|del}   DNAT/SNAT/MSS helper
  ./aestun.sh fetch-core               download upstream core and binaries
USAGE
    exit 0 ;;
  *) err "Unknown command: $1 (try: install | menu | upgrade | zap-rule | fwd-rule | fetch-core | build)"; exit 1 ;;
esac
