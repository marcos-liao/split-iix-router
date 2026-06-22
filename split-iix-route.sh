#!/usr/bin/env bash
set -Eeuo pipefail

# Linux router script: split Indonesia/IIX prefixes to one ISP and
# everything else to another ISP. Default mode is dry-run.

DRY_RUN=1
MODE_SET=0
YES=0
VERBOSE=0
UPDATE_ONLY=0
INSTALL_SYSTEMD=0

PREFIX_FILE=""
PREFIX_FILE_DEFAULT="indonesia-prefixes.txt"
STATE_FILE=""
STATE_FILE_DEFAULT="/var/lib/split-iix-route/applied-prefixes.txt"
DOWNLOAD_PREFIXES=0
USE_SAMPLE_PREFIXES=0
PREFIX_CHANGED=0

LOCAL_IF=""
LOCAL_GW=""
INTL_IF=""
INTL_GW=""
LAN_IF=""

PREFIX_ROUTE_PREVIEW_LIMIT=25
PREFIX_ROUTES_PREVIEWED=0
PREFIX_ROUTES_HIDDEN=0
STALE_ROUTES_PREVIEWED=0
STALE_ROUTES_HIDDEN=0

APNIC_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"
SYSTEMD_SCRIPT="/usr/local/sbin/split-iix-route.sh"
SYSTEMD_PREFIX_FILE="/var/lib/split-iix-route/indonesia-prefixes.txt"
SYSTEMD_STATE_FILE="/var/lib/split-iix-route/applied-prefixes.txt"
SYSTEMD_SERVICE="/etc/systemd/system/split-iix-route.service"
SYSTEMD_TIMER="/etc/systemd/system/split-iix-route.timer"
SYSTEMD_ON_CALENDAR="*-*-* 04:30:00"

SAMPLE_PREFIXES=(
  "103.28.12.0/24"
  "103.247.8.0/24"
  "114.4.0.0/16"
  "180.250.0.0/16"
  "202.152.0.0/16"
)

usage() {
  cat <<'EOF'
Usage:
  bash split-iix-route.sh [options]

Main modes:
  --dry-run             Print planned route/NAT commands only (default)
  --apply               Apply runtime Linux routes and NAT
  --update-only         Only refresh indonesia-prefixes.txt from APNIC
  --install-systemd     Install a daily + boot-time systemd refresh/apply timer

Router options:
  --local-if IFACE      Interface for Indonesia/IIX traffic
  --local-gw IPv4       Gateway for Indonesia/IIX traffic
  --intl-if IFACE       Interface for international/default traffic
  --intl-gw IPv4        Gateway for international/default traffic
  --lan-if IFACE        Optional LAN interface for client NAT/router mode

Prefix/state options:
  --prefix-file FILE    CIDR file, one IPv4 prefix per line
  --state-file FILE     Last-applied prefix state file for stale route cleanup
  --download-prefixes   Refresh prefix file from APNIC before loading it
  --sample-prefixes     Use a tiny built-in sample list for simulation only

Other options:
  --yes                 Do not ask for final apply confirmation
  --verbose             In dry-run, print every prefix route
  -h, --help            Show this help

Examples:
  bash split-iix-route.sh --dry-run --download-prefixes

  sudo bash split-iix-route.sh --apply --download-prefixes \
    --local-if wlan0 --local-gw 192.168.1.1 \
    --intl-if wlan1 --intl-gw 192.168.2.1 \
    --lan-if eth0 --yes

  sudo bash split-iix-route.sh --install-systemd \
    --local-if wlan0 --local-gw 192.168.1.1 \
    --intl-if wlan1 --intl-gw 192.168.2.1 \
    --lan-if eth0

Notes:
  - Target is Linux/router Linux only.
  - Apply mode changes runtime Linux routing; systemd timer reapplies at boot and daily.
  - Prefix download writes IPv4 Indonesia CIDR routes from APNIC delegated stats.
  - Dry-run previews the first 25 prefix routes; use --verbose to print all.
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

trim() {
  local value="$*"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

is_iface_name() {
  [[ "$1" =~ ^[A-Za-z0-9_.:-]+$ ]]
}

is_ipv4() {
  local a b c d octet

  IFS=. read -r a b c d <<< "$1"
  [[ -n "${a:-}" && -n "${b:-}" && -n "${c:-}" && -n "${d:-}" ]] || return 1

  for octet in "$a" "$b" "$c" "$d"; do
    [[ "$octet" =~ ^[0-9]{1,3}$ ]] || return 1
    ((octet >= 0 && octet <= 255)) || return 1
  done
}

is_ipv4_cidr() {
  local ip mask

  [[ "$1" =~ ^([^/]+)/([0-9]{1,2})$ ]] || return 1
  ip="${BASH_REMATCH[1]}"
  mask="${BASH_REMATCH[2]}"
  is_ipv4 "$ip" && ((mask >= 0 && mask <= 32))
}

print_cmd() {
  printf '+'
  local arg
  for arg in "$@"; do
    printf ' %q' "$arg"
  done
  printf '\n'
}

run() {
  if (( DRY_RUN )); then
    print_cmd "$@"
  else
    "$@"
  fi
}

run_optional() {
  if (( DRY_RUN )); then
    print_cmd "$@"
  else
    "$@" >/dev/null 2>&1 || true
  fi
}

run_prefix_route() {
  if (( DRY_RUN && ! VERBOSE )); then
    if (( PREFIX_ROUTES_PREVIEWED < PREFIX_ROUTE_PREVIEW_LIMIT )); then
      print_cmd "$@"
      PREFIX_ROUTES_PREVIEWED=$((PREFIX_ROUTES_PREVIEWED + 1))
    else
      PREFIX_ROUTES_HIDDEN=$((PREFIX_ROUTES_HIDDEN + 1))
    fi
  else
    run "$@"
  fi
}

run_stale_route_delete() {
  if (( DRY_RUN && ! VERBOSE )); then
    if (( STALE_ROUTES_PREVIEWED < PREFIX_ROUTE_PREVIEW_LIMIT )); then
      print_cmd "$@"
      STALE_ROUTES_PREVIEWED=$((STALE_ROUTES_PREVIEWED + 1))
    else
      STALE_ROUTES_HIDDEN=$((STALE_ROUTES_HIDDEN + 1))
    fi
  else
    run_optional "$@"
  fi
}

prompt() {
  local label="$1"
  local default_value="${2:-}"
  local answer

  [[ -t 0 ]] || die "input non-interaktif butuh argumen lengkap; prompt gagal untuk: $label"

  if [[ -n "$default_value" ]]; then
    read -r -p "$label [$default_value]: " answer
    printf '%s' "${answer:-$default_value}"
  else
    read -r -p "$label: " answer
    printf '%s' "$answer"
  fi
}

prompt_required() {
  local label="$1"
  local default_value="${2:-}"
  local answer

  while true; do
    answer="$(prompt "$label" "$default_value")"
    answer="$(trim "$answer")"
    [[ -n "$answer" ]] && {
      printf '%s' "$answer"
      return 0
    }
    echo "Input wajib diisi."
  done
}

fetch_apnic() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$APNIC_URL"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- "$APNIC_URL"
  else
    die "butuh curl atau wget untuk download prefix"
  fi
}

download_prefixes() {
  local output_file="$1"
  local output_dir
  local tmp_file
  local count

  command -v awk >/dev/null 2>&1 || die "command 'awk' tidak ditemukan"
  command -v mktemp >/dev/null 2>&1 || die "command 'mktemp' tidak ditemukan"

  output_dir="$(dirname "$output_file")"
  [[ "$output_dir" == "." ]] || mkdir -p "$output_dir"
  tmp_file="$(mktemp "${output_file}.tmp.XXXXXX")"

  echo "Download dan generate prefix Indonesia dari APNIC..."

  fetch_apnic | awk -F'|' '
    function ip2int(ip, octets) {
      split(ip, octets, ".")
      return (((octets[1] * 256 + octets[2]) * 256 + octets[3]) * 256 + octets[4])
    }

    function int2ip(num, a, b, c, d) {
      a = int(num / 16777216); num -= a * 16777216
      b = int(num / 65536); num -= b * 65536
      c = int(num / 256); d = num - c * 256
      return a "." b "." c "." d
    }

    function log2num(num, power) {
      power = 0
      while (num > 1) {
        num /= 2
        power++
      }
      return power
    }

    function emit_range(start_ip, count, start, max_size, prefix) {
      start = ip2int(start_ip)
      count += 0

      while (count > 0) {
        max_size = 1
        while ((start % (max_size * 2)) == 0 && (max_size * 2) <= 4294967296) {
          max_size *= 2
        }
        while (max_size > count) {
          max_size /= 2
        }

        prefix = 32 - log2num(max_size)
        print int2ip(start) "/" prefix
        start += max_size
        count -= max_size
      }
    }

    $1 == "apnic" && $2 == "ID" && $3 == "ipv4" && ($7 == "allocated" || $7 == "assigned") {
      emit_range($4, $5)
    }
  ' > "$tmp_file"

  count="$(wc -l < "$tmp_file" | tr -d '[:space:]')"
  if [[ -z "$count" || "$count" -eq 0 ]]; then
    rm -f "$tmp_file"
    die "prefix APNIC kosong; download atau parsing gagal"
  fi

  if [[ -r "$output_file" ]] && cmp -s "$tmp_file" "$output_file"; then
    PREFIX_CHANGED=0
    rm -f "$tmp_file"
    echo "Prefix tidak berubah: $output_file ($count prefix)"
  else
    PREFIX_CHANGED=1
    mv "$tmp_file" "$output_file"
    echo "Prefix tersimpan: $output_file ($count prefix)"
  fi
}

detect_default_gateway() {
  local iface="$1"

  command -v ip >/dev/null 2>&1 || return 0
  ip -4 route show default dev "$iface" 2>/dev/null | awk '
    {
      for (i = 1; i <= NF; i++) {
        if ($i == "via") {
          print $(i + 1)
          exit
        }
      }
    }' || true
}

validate_iface() {
  local iface="$1"
  local label="$2"

  is_iface_name "$iface" || die "$label punya nama interface tidak valid: $iface"

  if command -v ip >/dev/null 2>&1; then
    if ! ip link show dev "$iface" >/dev/null 2>&1; then
      if (( DRY_RUN )); then
        echo "WARN: interface '$iface' tidak ditemukan di sistem ini. Masih lanjut untuk simulasi."
      else
        die "interface '$iface' tidak ditemukan"
      fi
    fi
  fi
}

resolve_router_inputs() {
  if [[ -z "$LOCAL_IF" ]]; then
    LOCAL_IF="$(prompt_required "Interface ISP lokal/IIX" "wlan0")"
  fi
  validate_iface "$LOCAL_IF" "ISP lokal/IIX"

  if [[ -z "$LOCAL_GW" ]]; then
    LOCAL_GW="$(prompt_required "Gateway ISP lokal/IIX" "$(detect_default_gateway "$LOCAL_IF")")"
  fi
  is_ipv4 "$LOCAL_GW" || die "gateway ISP lokal/IIX bukan IPv4 valid: $LOCAL_GW"

  if [[ -z "$INTL_IF" ]]; then
    INTL_IF="$(prompt_required "Interface ISP international" "wlan1")"
  fi
  validate_iface "$INTL_IF" "ISP international"

  if [[ -z "$INTL_GW" ]]; then
    INTL_GW="$(prompt_required "Gateway ISP international" "$(detect_default_gateway "$INTL_IF")")"
  fi
  is_ipv4 "$INTL_GW" || die "gateway ISP international bukan IPv4 valid: $INTL_GW"

  if [[ -z "$LAN_IF" && -t 0 ]]; then
    local router_answer
    router_answer="$(prompt "Aktifkan NAT/router untuk client LAN juga? y/N" "N")"
    router_answer="$(trim "$router_answer")"
    if [[ "$router_answer" =~ ^[Yy]$ ]]; then
      LAN_IF="$(prompt_required "Interface LAN client" "eth0")"
    fi
  fi

  if [[ -n "$LAN_IF" ]]; then
    validate_iface "$LAN_IF" "LAN"
  fi
}

resolve_prefix_file() {
  if (( USE_SAMPLE_PREFIXES )); then
    PREFIX_FILE=""
    return 0
  fi

  if [[ -z "$PREFIX_FILE" ]]; then
    if [[ -t 0 ]]; then
      PREFIX_FILE="$(prompt "File prefix Indonesia/IIX" "$PREFIX_FILE_DEFAULT")"
      PREFIX_FILE="$(trim "$PREFIX_FILE")"
    fi
    [[ -n "$PREFIX_FILE" ]] || PREFIX_FILE="$PREFIX_FILE_DEFAULT"
  fi

  [[ -n "$STATE_FILE" ]] || STATE_FILE="$STATE_FILE_DEFAULT"
}

load_prefixes() {
  PREFIXES=()

  if (( USE_SAMPLE_PREFIXES )); then
    PREFIXES=("${SAMPLE_PREFIXES[@]}")
  else
    [[ -r "$PREFIX_FILE" ]] || die "prefix file tidak bisa dibaca: $PREFIX_FILE"

    local line cleaned
    while IFS= read -r line || [[ -n "$line" ]]; do
      cleaned="${line%%#*}"
      cleaned="$(trim "$cleaned")"
      [[ -z "$cleaned" ]] && continue
      is_ipv4_cidr "$cleaned" || die "prefix tidak valid di $PREFIX_FILE: $cleaned"
      PREFIXES+=("$cleaned")
    done < "$PREFIX_FILE"
  fi

  ((${#PREFIXES[@]} > 0)) || die "tidak ada prefix lokal/IIX yang dimuat"
}

ensure_apply_dependencies() {
  command -v ip >/dev/null 2>&1 || die "command 'ip' tidak ditemukan"
  if [[ -n "$LAN_IF" ]]; then
    command -v nft >/dev/null 2>&1 || die "command 'nft' tidak ditemukan untuk NAT/router mode"
  fi
}

delete_nat_table_if_exists() {
  if (( DRY_RUN )); then
    echo "+ nft list table ip split_iix_nat >/dev/null 2>&1 && nft delete table ip split_iix_nat"
  else
    if nft list table ip split_iix_nat >/dev/null 2>&1; then
      nft delete table ip split_iix_nat
    fi
  fi
}

remove_stale_prefix_routes() {
  local current_tmp
  local old_prefix

  [[ -n "$STATE_FILE" && -r "$STATE_FILE" ]] || return 0

  current_tmp="$(mktemp)"
  printf '%s\n' "${PREFIXES[@]}" > "$current_tmp"

  while IFS= read -r old_prefix || [[ -n "$old_prefix" ]]; do
    old_prefix="$(trim "${old_prefix%%#*}")"
    [[ -z "$old_prefix" ]] && continue
    is_ipv4_cidr "$old_prefix" || continue

    if ! grep -Fxq "$old_prefix" "$current_tmp"; then
      run_stale_route_delete ip route del "$old_prefix" via "$LOCAL_GW" dev "$LOCAL_IF" metric 50
    fi
  done < "$STATE_FILE"

  rm -f "$current_tmp"

  if (( DRY_RUN && ! VERBOSE && STALE_ROUTES_HIDDEN > 0 )); then
    echo "+ ... $STALE_ROUTES_HIDDEN stale route lain disembunyikan; pakai --verbose untuk tampilkan semua"
  fi
}

write_state_file() {
  [[ -n "$STATE_FILE" ]] || return 0
  mkdir -p "$(dirname "$STATE_FILE")"
  printf '%s\n' "${PREFIXES[@]}" > "$STATE_FILE"
}

print_plan() {
  echo
  echo "Rencana:"
  echo "  Lokal/IIX      : $LOCAL_IF via $LOCAL_GW"
  echo "  International  : $INTL_IF via $INTL_GW"
  echo "  Prefix lokal   : ${#PREFIXES[@]} prefix"
  echo "  NAT client LAN : ${LAN_IF:-tidak aktif}"
  echo "  Mode           : $([[ "$DRY_RUN" -eq 1 ]] && echo dry-run || echo apply)"
  if [[ -z "$PREFIX_FILE" ]]; then
    echo "  Prefix source  : sample simulasi, bukan daftar IIX lengkap"
  else
    echo "  Prefix source  : $PREFIX_FILE"
  fi
  if [[ -n "$STATE_FILE" ]] && (( ! DRY_RUN )); then
    echo "  State file     : $STATE_FILE"
  fi
  echo
}

apply_routes() {
  echo "Command yang $([[ "$DRY_RUN" -eq 1 ]] && echo 'akan dijalankan' || echo 'dijalankan'):"

  remove_stale_prefix_routes

  run ip route replace default via "$INTL_GW" dev "$INTL_IF" metric 100

  for prefix in "${PREFIXES[@]}"; do
    run_prefix_route ip route replace "$prefix" via "$LOCAL_GW" dev "$LOCAL_IF" metric 50
  done

  if (( DRY_RUN && ! VERBOSE && PREFIX_ROUTES_HIDDEN > 0 )); then
    echo "+ ... $PREFIX_ROUTES_HIDDEN route prefix lain disembunyikan; pakai --verbose untuk tampilkan semua"
  fi

  if [[ -n "$LAN_IF" ]]; then
    run sysctl -w net.ipv4.ip_forward=1
    delete_nat_table_if_exists
    run nft add table ip split_iix_nat
    run nft add chain ip split_iix_nat postrouting "{ type nat hook postrouting priority srcnat; }"
    run nft add rule ip split_iix_nat postrouting iifname "$LAN_IF" oifname "$LOCAL_IF" masquerade
    run nft add rule ip split_iix_nat postrouting iifname "$LAN_IF" oifname "$INTL_IF" masquerade
  fi

  if (( ! DRY_RUN )); then
    write_state_file
  fi
}

install_systemd_timer() {
  local lan_args=""

  (( EUID == 0 )) || die "--install-systemd harus dijalankan sebagai root"
  command -v systemctl >/dev/null 2>&1 || die "systemd/systemctl tidak ditemukan"

  [[ -n "$LOCAL_IF" && -n "$LOCAL_GW" && -n "$INTL_IF" && -n "$INTL_GW" ]] || {
    [[ -t 0 ]] || die "--install-systemd non-interaktif butuh --local-if/--local-gw/--intl-if/--intl-gw"
    resolve_router_inputs
  }

  validate_iface "$LOCAL_IF" "ISP lokal/IIX"
  validate_iface "$INTL_IF" "ISP international"
  [[ -z "$LAN_IF" ]] || validate_iface "$LAN_IF" "LAN"
  is_ipv4 "$LOCAL_GW" || die "gateway ISP lokal/IIX bukan IPv4 valid: $LOCAL_GW"
  is_ipv4 "$INTL_GW" || die "gateway ISP international bukan IPv4 valid: $INTL_GW"

  mkdir -p /usr/local/sbin /var/lib/split-iix-route
  install -m 0755 "$0" "$SYSTEMD_SCRIPT"

  if [[ -n "$LAN_IF" ]]; then
    lan_args=" --lan-if $LAN_IF"
  fi

  cat > "$SYSTEMD_SERVICE" <<EOF
[Unit]
Description=Split Indonesia/IIX and international routes
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$SYSTEMD_SCRIPT --apply --download-prefixes --yes --prefix-file $SYSTEMD_PREFIX_FILE --state-file $SYSTEMD_STATE_FILE --local-if $LOCAL_IF --local-gw $LOCAL_GW --intl-if $INTL_IF --intl-gw $INTL_GW$lan_args
EOF

  cat > "$SYSTEMD_TIMER" <<EOF
[Unit]
Description=Refresh APNIC Indonesia prefixes and reapply split routes

[Timer]
OnBootSec=2min
OnCalendar=$SYSTEMD_ON_CALENDAR
RandomizedDelaySec=30min
Persistent=true
Unit=split-iix-route.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now split-iix-route.timer

  echo "Systemd timer terpasang:"
  echo "  Service : $SYSTEMD_SERVICE"
  echo "  Timer   : $SYSTEMD_TIMER"
  echo "  Script  : $SYSTEMD_SCRIPT"
  echo "  Prefix  : $SYSTEMD_PREFIX_FILE"
  echo "  State   : $SYSTEMD_STATE_FILE"
  echo
  echo "Cek status:"
  echo "  systemctl status split-iix-route.timer"
  echo "  systemctl list-timers split-iix-route.timer"
}

while (($#)); do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      MODE_SET=1
      shift
      ;;
    --apply)
      DRY_RUN=0
      MODE_SET=1
      shift
      ;;
    --update-only)
      UPDATE_ONLY=1
      DOWNLOAD_PREFIXES=1
      shift
      ;;
    --install-systemd)
      INSTALL_SYSTEMD=1
      shift
      ;;
    --prefix-file)
      PREFIX_FILE="${2:-}"
      [[ -n "$PREFIX_FILE" ]] || die "--prefix-file butuh path file"
      shift 2
      ;;
    --state-file)
      STATE_FILE="${2:-}"
      [[ -n "$STATE_FILE" ]] || die "--state-file butuh path file"
      shift 2
      ;;
    --download-prefixes)
      DOWNLOAD_PREFIXES=1
      shift
      ;;
    --sample-prefixes)
      USE_SAMPLE_PREFIXES=1
      shift
      ;;
    --local-if)
      LOCAL_IF="${2:-}"
      [[ -n "$LOCAL_IF" ]] || die "--local-if butuh nama interface"
      shift 2
      ;;
    --local-gw)
      LOCAL_GW="${2:-}"
      [[ -n "$LOCAL_GW" ]] || die "--local-gw butuh IPv4 gateway"
      shift 2
      ;;
    --intl-if)
      INTL_IF="${2:-}"
      [[ -n "$INTL_IF" ]] || die "--intl-if butuh nama interface"
      shift 2
      ;;
    --intl-gw)
      INTL_GW="${2:-}"
      [[ -n "$INTL_GW" ]] || die "--intl-gw butuh IPv4 gateway"
      shift 2
      ;;
    --lan-if)
      LAN_IF="${2:-}"
      [[ -n "$LAN_IF" ]] || die "--lan-if butuh nama interface"
      shift 2
      ;;
    --yes)
      YES=1
      shift
      ;;
    --verbose)
      VERBOSE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      die "argumen tidak dikenal: $1"
      ;;
  esac
done

echo "== Split IIX/International Linux Router =="
echo

if (( INSTALL_SYSTEMD )); then
  install_systemd_timer
  exit 0
fi

resolve_prefix_file

if (( UPDATE_ONLY )); then
  (( USE_SAMPLE_PREFIXES )) && die "--update-only tidak bisa memakai --sample-prefixes"
  download_prefixes "$PREFIX_FILE"
  exit 0
fi

if (( ! MODE_SET )); then
  mode="$(prompt "Mode: dry-run atau apply" "dry-run")"
  mode="$(trim "$mode")"
  case "$mode" in
    dry-run|"")
      DRY_RUN=1
      ;;
    apply)
      DRY_RUN=0
      ;;
    *)
      die "mode tidak valid: $mode"
      ;;
  esac
fi

resolve_router_inputs

if (( ! USE_SAMPLE_PREFIXES )) && [[ ! -r "$PREFIX_FILE" ]]; then
  if (( ! DOWNLOAD_PREFIXES )); then
    download_answer="$(prompt "Prefix file belum ada. Download/generate dari APNIC sekarang? Y/n" "Y")"
    download_answer="$(trim "$download_answer")"
    [[ "$download_answer" =~ ^[Nn]$ ]] || DOWNLOAD_PREFIXES=1
  fi
fi

if (( DOWNLOAD_PREFIXES )); then
  (( USE_SAMPLE_PREFIXES )) && die "--download-prefixes tidak bisa digabung dengan --sample-prefixes"
  download_prefixes "$PREFIX_FILE"
fi

load_prefixes

if (( ! DRY_RUN && USE_SAMPLE_PREFIXES )); then
  die "apply mode tidak boleh memakai --sample-prefixes"
fi

if (( ! DRY_RUN && EUID != 0 )); then
  die "apply mode harus dijalankan sebagai root"
fi

if (( ! DRY_RUN )); then
  ensure_apply_dependencies
fi

print_plan

if (( ! DRY_RUN && ! YES )); then
  confirm="$(prompt "Apply perubahan routing sekarang? ketik YES" "no")"
  [[ "$confirm" == "YES" ]] || die "dibatalkan"
fi

apply_routes

echo
if (( DRY_RUN )); then
  echo "Selesai simulasi. Belum ada route yang diubah."
else
  echo "Selesai apply. State prefix tersimpan untuk cleanup route lama pada apply berikutnya."
fi
