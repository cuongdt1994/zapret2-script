#!/usr/bin/env bash
# Zapret2 VNPT one-arm gateway manager for Debian/Ubuntu + systemd
# - Resolves the newest GitHub release at runtime; no hard-coded fallback version
# - Downloads a full release asset when available, otherwise builds the source archive
# - Stages and validates updates before switching; automatically rolls back on failure
# - Default "smooth" profile uses autohostlist and avoids tampering with normal websites
# - Keeps an optional "all" profile for all-domain TCP 80/443 and UDP 443 processing
# - Does not install, remove, restart, reconfigure, or modify any DNS service
# - Does not modify /etc/resolv.conf or AdGuard Home

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_VERSION="2026.06.22-v6"
readonly REPO="bol-van/zapret2"
readonly ZAPRET2_DIR="/opt/zapret2"
readonly ROLLBACK_DIR="/opt/zapret2.rollback"
readonly STATE_FILE="/etc/default/zapret2-vnpt"
readonly HOSTS_FILE="/etc/zapret2-vnpt-hosts.txt"
readonly MANAGER_PATH="/usr/local/sbin/zapret2-vnpt-manager"
readonly UPDATE_SERVICE="zapret2-vnpt-update.service"
readonly UPDATE_TIMER="zapret2-vnpt-update.timer"
readonly USER_AGENT="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/149 Safari/537.36"

DEBUG=0
RUN_TESTS=1
TEST_ONLY=0
UPDATE_ONLY=0
CHECK_UPDATE=0
FORCE_UPDATE=0
ALLOW_DOWNGRADE=0
ADOPT_CURRENT_TAG=""
REQUESTED_TAG=""
CHANNEL="release"
FWTYPE="nftables"
PROFILE="smooth"
RUN_PROFILE_TEST=1
AUTO_UPDATE=1
LAN_IFACE=""
WAN_IFACE=""
ONE_NIC_IFACE=""
GATEWAY_ONE_NIC=0
ONE_NIC_LAN_CIDR=""
MIKROTIK_GATEWAY=""
LATEST_TAG=""
DOWNLOAD_URL=""
DOWNLOAD_KIND="source"
INSTALLED_TAG=""
APT_UPDATED=0

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Cách dùng:
  sudo bash install_zapret2_vnpt_v6.sh [tùy chọn]

Cài đặt/cập nhật:
  --version TAG          Cài tag cụ thể. Mặc định tự lấy release mới nhất.
  --channel release|tag  release: bản phát hành mới nhất; tag: tag semver lớn nhất.
  --force-update         Cài lại ngay cả khi tag không đổi.
  --allow-downgrade      Cho phép hạ xuống tag có phiên bản thấp hơn.
  --adopt-current TAG    Ghi nhận version của bản cũ trước khi v5 quản lý.
  --update-only          Dùng cấu hình đã lưu và chỉ kiểm tra/cập nhật Zapret2.
  --check-update         Chỉ in phiên bản hiện tại và phiên bản mới nhất.

Cấu hình DPI:
  --profile smooth|all   smooth: tự học/chỉ xử lý domain bị chặn; all: xử lý mọi domain.
  --no-profile-test      Không so sánh profile smooth/all sau lần cài thủ công.
  --no-test              Không chạy kiểm tra kết nối sau khi cài.
  --test-only            Chỉ kiểm tra dịch vụ, tốc độ cơ bản và hai domain.

Mạng:
  --fwtype nftables|iptables
  --gateway-one-nic      VM một NIC làm gateway cho client.
  --iface IFACE          Ví dụ ens160.
  --lan-cidr CIDR        Ví dụ 10.100.101.0/24.
  --mikrotik-gateway IP  Ví dụ 10.100.101.1; mặc định lấy default route.
  --lan IFACE            Chế độ router nhiều NIC: interface LAN.
  --wan IFACE            Chế độ router nhiều NIC: interface WAN.

Tự cập nhật:
  --auto-update          Bật timer kiểm tra release hằng tuần (mặc định).
  --no-auto-update       Không cài hoặc tắt timer tự cập nhật.

Khác:
  --debug
  --script-version
  -h, --help

Ví dụ đúng với mô hình hiện tại:
  sudo bash install_zapret2_vnpt_v6.sh \
    --gateway-one-nic --iface ens160 \
    --lan-cidr 10.100.101.0/24 \
    --profile smooth
EOF
}

# update-only must load saved settings before the normal parser so command-line options can override them.
for _arg in "$@"; do
  case "${_arg//$'\r'/}" in
    --update-only) UPDATE_ONLY=1 ;;
  esac
done

if (( UPDATE_ONLY == 1 )) && [[ -r "$STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  RUN_PROFILE_TEST=0
  RUN_TESTS=1
fi

while (($#)); do
  arg="${1//$'\r'/}"
  case "$arg" in
    --version)
      [[ $# -ge 2 ]] || die "Thiếu TAG sau --version"
      REQUESTED_TAG="${2//$'\r'/}"; shift 2 ;;
    --version=*) REQUESTED_TAG="${arg#*=}"; shift ;;
    --channel)
      [[ $# -ge 2 ]] || die "Thiếu channel"
      CHANNEL="${2//$'\r'/}"; shift 2 ;;
    --channel=*) CHANNEL="${arg#*=}"; shift ;;
    --force-update|--force) FORCE_UPDATE=1; shift ;;
    --allow-downgrade) ALLOW_DOWNGRADE=1; shift ;;
    --adopt-current)
      [[ $# -ge 2 ]] || die "Thiếu TAG sau --adopt-current"
      ADOPT_CURRENT_TAG="${2//$'\r'/}"; shift 2 ;;
    --adopt-current=*) ADOPT_CURRENT_TAG="${arg#*=}"; shift ;;
    --update-only) UPDATE_ONLY=1; RUN_PROFILE_TEST=0; shift ;;
    --check-update) CHECK_UPDATE=1; shift ;;
    --profile)
      [[ $# -ge 2 ]] || die "Thiếu profile"
      PROFILE="${2//$'\r'/}"; shift 2 ;;
    --profile=*) PROFILE="${arg#*=}"; shift ;;
    --no-profile-test) RUN_PROFILE_TEST=0; shift ;;
    --fwtype)
      [[ $# -ge 2 ]] || die "Thiếu TYPE sau --fwtype"
      FWTYPE="${2//$'\r'/}"; shift 2 ;;
    --fwtype=*) FWTYPE="${arg#*=}"; shift ;;
    --gateway-one-nic|--gateway_one_nic|--one-nic-gateway|--gateway)
      GATEWAY_ONE_NIC=1; shift ;;
    --iface)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --iface"
      ONE_NIC_IFACE="${2//$'\r'/}"; shift 2 ;;
    --iface=*) ONE_NIC_IFACE="${arg#*=}"; shift ;;
    --lan-cidr)
      [[ $# -ge 2 ]] || die "Thiếu CIDR sau --lan-cidr"
      ONE_NIC_LAN_CIDR="${2//$'\r'/}"; shift 2 ;;
    --lan-cidr=*) ONE_NIC_LAN_CIDR="${arg#*=}"; shift ;;
    --mikrotik-gateway)
      [[ $# -ge 2 ]] || die "Thiếu IP sau --mikrotik-gateway"
      MIKROTIK_GATEWAY="${2//$'\r'/}"; shift 2 ;;
    --mikrotik-gateway=*) MIKROTIK_GATEWAY="${arg#*=}"; shift ;;
    --lan)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --lan"
      LAN_IFACE="${2//$'\r'/}"; shift 2 ;;
    --lan=*) LAN_IFACE="${arg#*=}"; shift ;;
    --wan)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --wan"
      WAN_IFACE="${2//$'\r'/}"; shift 2 ;;
    --wan=*) WAN_IFACE="${arg#*=}"; shift ;;
    --auto-update) AUTO_UPDATE=1; shift ;;
    --no-auto-update) AUTO_UPDATE=0; shift ;;
    --no-test) RUN_TESTS=0; shift ;;
    --test-only) TEST_ONLY=1; shift ;;
    --debug) DEBUG=1; shift ;;
    --script-version) printf '%s\n' "$SCRIPT_VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Tùy chọn không hợp lệ: $arg (script $SCRIPT_VERSION)" ;;
  esac
done

[[ "$FWTYPE" == "nftables" || "$FWTYPE" == "iptables" ]] || die "--fwtype chỉ nhận nftables hoặc iptables"
[[ "$PROFILE" == "smooth" || "$PROFILE" == "all" ]] || die "--profile chỉ nhận smooth hoặc all"
[[ "$CHANNEL" == "release" || "$CHANNEL" == "tag" ]] || die "--channel chỉ nhận release hoặc tag"
(( DEBUG == 0 )) || set -x

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Hãy chạy bằng sudo hoặc tài khoản root."
}

require_supported_system() {
  [[ "$(uname -s)" == "Linux" ]] || die "Chỉ hỗ trợ Linux."
  command -v systemctl >/dev/null 2>&1 || die "Yêu cầu systemd."
  command -v apt-get >/dev/null 2>&1 || die "Script chuẩn hóa cho Debian/Ubuntu dùng apt."
}

apt_update_once() {
  if (( APT_UPDATED == 0 )); then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    APT_UPDATED=1
  fi
}

ensure_bootstrap_dependencies() {
  local missing=0 c
  for c in curl jq tar gzip sort awk sed ip; do
    command -v "$c" >/dev/null 2>&1 || missing=1
  done
  if (( missing == 1 )); then
    apt_update_once
    apt-get install -y --no-install-recommends \
      ca-certificates curl jq tar gzip xz-utils unzip coreutils gawk sed iproute2
  fi
}

install_runtime_and_build_dependencies() {
  apt_update_once
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y --no-install-recommends \
    ca-certificates curl jq tar gzip xz-utils unzip bash coreutils gawk sed \
    procps kmod iproute2 nftables iptables ipset file \
    libcap2 libmnl0 libnfnetlink0 libnetfilter-queue1 libnetfilter-conntrack3 \
    libluajit-5.1-2 \
    build-essential pkg-config \
    zlib1g-dev libcap-dev libnetfilter-queue-dev libmnl-dev \
    libsystemd-dev libluajit-5.1-dev
}

check_interface() {
  local iface="$1"
  [[ -z "$iface" ]] && return 0
  [[ -d "/sys/class/net/$iface" ]] || die "Không tìm thấy interface: $iface"
}

resolve_one_nic_mode() {
  if (( GATEWAY_ONE_NIC == 0 )); then
    [[ -z "$ONE_NIC_IFACE" ]] || warn "--iface chỉ có tác dụng cùng --gateway-one-nic."
    return 0
  fi

  [[ -z "$LAN_IFACE" && -z "$WAN_IFACE" ]] || die "Không dùng --lan/--wan cùng --gateway-one-nic."
  if [[ -z "$ONE_NIC_IFACE" ]]; then
    ONE_NIC_IFACE="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {print $5}')"
  fi
  [[ -n "$ONE_NIC_IFACE" ]] || die "Không xác định được NIC; thêm --iface ens160."
  check_interface "$ONE_NIC_IFACE"

  if [[ -z "$ONE_NIC_LAN_CIDR" ]]; then
    ONE_NIC_LAN_CIDR="$(ip -4 route show dev "$ONE_NIC_IFACE" proto kernel scope link 2>/dev/null | awk '$1 ~ /^[0-9]+\./ && $1 ~ /\// {print $1; exit}')"
  fi
  [[ -n "$ONE_NIC_LAN_CIDR" ]] || die "Không xác định được LAN CIDR; thêm --lan-cidr 10.100.101.0/24."

  if [[ -z "$MIKROTIK_GATEWAY" ]]; then
    MIKROTIK_GATEWAY="$(ip -4 route show default dev "$ONE_NIC_IFACE" 2>/dev/null | awk 'NR==1 {print $3}')"
  fi
  [[ -n "$MIKROTIK_GATEWAY" ]] || die "Không tìm thấy gateway MikroTik; thêm --mikrotik-gateway IP."
}

read_installed_tag() {
  INSTALLED_TAG=""
  if [[ -r "$ZAPRET2_DIR/.vnpt-installed-tag" ]]; then
    read -r INSTALLED_TAG < "$ZAPRET2_DIR/.vnpt-installed-tag" || true
  elif [[ -r "$ZAPRET2_DIR/.installed-tag" ]]; then
    read -r INSTALLED_TAG < "$ZAPRET2_DIR/.installed-tag" || true
  fi
}

normalize_tag() {
  local t="$1"
  [[ "$t" == v* ]] || t="v$t"
  printf '%s\n' "$t"
}

version_key() {
  # Only used to prevent accidental semantic-version downgrades.
  printf '%s\n' "${1#v}" | sed -E 's/[^0-9.].*$//' 
}

is_version_greater() {
  local a b highest
  a="$(version_key "$1")"
  b="$(version_key "$2")"
  [[ -n "$a" && -n "$b" ]] || return 1
  highest="$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1)"
  [[ "$highest" == "$a" && "$a" != "$b" ]]
}

resolve_latest() {
  local json="" tag="" asset="" tarball="" effective=""

  if [[ -n "$REQUESTED_TAG" ]]; then
    tag="$(normalize_tag "$REQUESTED_TAG")"
    json="$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 \
      -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/$REPO/releases/tags/$tag" 2>/dev/null || true)"
  elif [[ "$CHANNEL" == "release" ]]; then
    json="$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 \
      -H 'Accept: application/vnd.github+json' \
      'https://api.github.com/repos/bol-van/zapret2/releases/latest' 2>/dev/null || true)"
    tag="$(jq -r '.tag_name // empty' <<<"$json" 2>/dev/null || true)"
  else
    json="$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 \
      -H 'Accept: application/vnd.github+json' \
      'https://api.github.com/repos/bol-van/zapret2/tags?per_page=100' 2>/dev/null || true)"
    tag="$(jq -r '.[].name // empty' <<<"$json" 2>/dev/null | sort -V | tail -n1)"
    json=""
  fi

  if [[ -z "$tag" && -z "$REQUESTED_TAG" && "$CHANNEL" == "release" ]]; then
    effective="$(curl -fsSIL --connect-timeout 10 --max-time 30 --retry 2 \
      -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null || true)"
    if [[ "$effective" == */releases/tag/* ]]; then
      tag="${effective##*/}"
    fi
  fi

  [[ -n "$tag" ]] || {
    if [[ -d "$ZAPRET2_DIR" ]]; then
      warn "Không truy vấn được GitHub; giữ nguyên bản đang chạy, không xóa/cập nhật gì."
      return 2
    fi
    die "Không truy vấn được release/tag Zapret2 mới nhất từ GitHub."
  }

  tag="$(normalize_tag "$tag")"
  if [[ -n "$json" ]]; then
    asset="$(jq -r '
      [.assets[]? |
       select(.browser_download_url != null) |
       select(.name | test("zapret2.*(tar\\.gz|tgz|tar\\.xz|zip)$"; "i"))]
      | .[0].browser_download_url // empty' <<<"$json" 2>/dev/null || true)"
    tarball="$(jq -r '.tarball_url // empty' <<<"$json" 2>/dev/null || true)"
  fi

  LATEST_TAG="$tag"
  # On classic Ubuntu always prefer the complete source tree. Some release assets
  # are embedded/minimal bundles and may omit systemd integration. Missing binaries
  # are compiled locally before the active installation is touched.
  if [[ -n "$tarball" ]]; then
    DOWNLOAD_URL="$tarball"
  else
    DOWNLOAD_URL="https://github.com/$REPO/archive/refs/tags/${tag}.tar.gz"
  fi
  DOWNLOAD_KIND="source-full"
  return 0
}

print_update_status() {
  read_installed_tag
  printf 'Installed: %s\n' "${INSTALLED_TAG:-unknown}"
  printf 'Latest:    %s\n' "$LATEST_TAG"
  printf 'Channel:   %s\n' "$CHANNEL"
  printf 'Source:    %s\n' "$DOWNLOAD_KIND"
}

prepare_archive() {
  local url="$1" output="$2"
  log "Tải $LATEST_TAG từ GitHub ($DOWNLOAD_KIND)."
  curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 300 \
    -H "User-Agent: $USER_AGENT" -o "$output" "$url"
  [[ -s "$output" ]] || die "File tải về rỗng."
}

extract_archive() {
  local archive="$1" out="$2"
  mkdir -p "$out"
  case "$DOWNLOAD_URL" in
    *.zip) unzip -q "$archive" -d "$out" ;;
    *.tar.xz|*.txz) tar -xJf "$archive" -C "$out" ;;
    *) tar -xzf "$archive" -C "$out" ;;
  esac
}

find_source_root() {
  local extracted="$1" root
  root="$(find "$extracted" -maxdepth 4 -type f -name install_bin.sh -printf '%h\n' | head -n1)"
  [[ -n "$root" ]] || return 1
  printf '%s\n' "$root"
}

copy_runtime_lists() {
  local target="$1" old="$ZAPRET2_DIR/ipset"
  mkdir -p "$target/ipset"

  # During profile benchmarking target is the active directory itself.
  # Do not copy a file onto itself.
  if [[ "$target" == "$ZAPRET2_DIR" ]]; then
    return 0
  fi

  if [[ -d "$old" ]]; then
    local f
    for f in zapret-hosts-user.txt zapret-hosts-user-exclude.txt \
             zapret-hosts-user-ipban.txt zapret-hosts-auto.txt \
             zapret-hosts-auto.txt.gz; do
      [[ -e "$old/$f" ]] && cp -a "$old/$f" "$target/ipset/$f"
    done
  fi

  [[ -f "$target/ipset/zapret-hosts-user-exclude.txt" ]] || \
    : > "$target/ipset/zapret-hosts-user-exclude.txt"
  [[ -f "$target/ipset/zapret-hosts-user-ipban.txt" ]] || \
    : > "$target/ipset/zapret-hosts-user-ipban.txt"
}

ensure_seed_hosts() {
  mkdir -p "$(dirname "$HOSTS_FILE")"
  if [[ ! -f "$HOSTS_FILE" ]]; then
    cat > "$HOSTS_FILE" <<'EOF'
# Domain luôn được áp dụng profile bypass ngay từ lần truy cập đầu.
xvideos.com
www.xvideos.com
pornhub.com
www.pornhub.com
EOF
  fi
}

merge_seed_hosts() {
  local target="$1" tmp
  ensure_seed_hosts
  tmp="$(mktemp)"
  {
    [[ -f "$target/ipset/zapret-hosts-user.txt" ]] && cat "$target/ipset/zapret-hosts-user.txt"
    cat "$HOSTS_FILE"
  } | sed 's/\r$//' | awk 'NF && $1 !~ /^#/ {print tolower($1)}' | sort -u > "$tmp"
  mv "$tmp" "$target/ipset/zapret-hosts-user.txt"
  chmod 0644 "$target/ipset/zapret-hosts-user.txt"
}

build_or_install_binaries() {
  local target="$1"
  chmod +x "$target/install_bin.sh" "$target/install_prereq.sh" \
    "$target/install_easy.sh" "$target/uninstall_easy.sh" \
    "$target/blockcheck2.sh" "$target/init.d/sysv/zapret2" 2>/dev/null || true

  if "$target/install_bin.sh"; then
    ok "Release có binary phù hợp với máy."
  else
    warn "Release/source không có binary phù hợp; tự build target systemd cho Ubuntu."
    install_runtime_and_build_dependencies
    [[ -f "$target/Makefile" ]] || die "Không tìm thấy Makefile."
    OPTIMIZE=-O2 make -C "$target" systemd || die "Biên dịch Zapret2 thất bại."
    "$target/install_bin.sh" || die "Build xong nhưng install_bin.sh không nhận binary."
  fi

  [[ -x "$target/nfq2/nfqws2" ]] || die "Thiếu nfqws2."
  [[ -x "$target/ip2net/ip2net" ]] || die "Thiếu ip2net."
  [[ -x "$target/mdig/mdig" ]] || die "Thiếu mdig."
}

ipv6_disable_line() {
  if ip -6 route show default 2>/dev/null | grep -q '^default'; then
    printf '%s\n' '#DISABLE_IPV6=1'
  else
    printf '%s\n' 'DISABLE_IPV6=1'
  fi
}

write_config_to() {
  local target="$1" profile="$2" mode_filter flowoffload
  case "$profile" in
    smooth)
      mode_filter="autohostlist"
      # Do not modify system flow-offload policy. Only initial packets are queued.
      flowoffload="donttouch"
      ;;
    all)
      mode_filter="none"
      flowoffload="donttouch"
      ;;
    *) die "Profile không hợp lệ: $profile" ;;
  esac

  cat > "$target/config" <<EOF
# Managed by install_zapret2_vnpt_v6.sh $SCRIPT_VERSION
# Profile: $profile
# smooth = hostlist + autohostlist, avoids tampering with normal sites.
# all    = apply strategy to all detected HTTP/TLS/QUIC payloads.

FWTYPE=$FWTYPE
DESYNC_MARK=0x40000000
DESYNC_MARK_POSTNAT=0x20000000

NFQWS2_ENABLE=1
NFQWS2_PORTS_TCP=80,443
NFQWS2_PORTS_UDP=443

# Official conservative connbytes window: only initial packets enter NFQUEUE.
NFQWS2_TCP_PKT_OUT=20
NFQWS2_TCP_PKT_IN=10
NFQWS2_UDP_PKT_OUT=5
NFQWS2_UDP_PKT_IN=3

# Official low-overhead baseline strategy from current zapret2 config.default.
NFQWS2_OPT="
--filter-tcp=80 --filter-l7=http <HOSTLIST> --payload=http_req --lua-desync=fake:blob=fake_default_http:tcp_md5 --lua-desync=multisplit:pos=method+2 --new
--filter-tcp=443 --filter-l7=tls <HOSTLIST> --payload=tls_client_hello --lua-desync=fake:blob=fake_default_tls:tcp_md5:tcp_seq=-10000 --lua-desync=multidisorder:pos=1,midsld --new
--filter-udp=443 --filter-l7=quic <HOSTLIST_NOAUTO> --payload=quic_initial --lua-desync=fake:blob=fake_default_quic:repeats=6
"

MODE_FILTER=$mode_filter
GETLIST=
FLOWOFFLOAD=$flowoffload
INIT_APPLY_FW=1
FILTER_TTL_EXPIRED_ICMP=1

# Stable autohostlist detector; avoids false positives from transient network errors.
AUTOHOSTLIST_INCOMING_MAXSEQ=4096
AUTOHOSTLIST_RETRANS_MAXSEQ=32768
AUTOHOSTLIST_RETRANS_RESET=1
AUTOHOSTLIST_RETRANS_THRESHOLD=3
AUTOHOSTLIST_FAIL_THRESHOLD=3
AUTOHOSTLIST_FAIL_TIME=60
AUTOHOSTLIST_UDP_IN=1
AUTOHOSTLIST_UDP_OUT=4
AUTOHOSTLIST_DEBUGLOG=0
EOF

  if (( GATEWAY_ONE_NIC == 1 )); then
    {
      printf 'POSTNAT=1\n'
      printf 'IFACE_LAN="%s"\n' "$ONE_NIC_IFACE"
      printf 'IFACE_WAN="%s"\n' "$ONE_NIC_IFACE"
      printf 'IFACE_WAN6="%s"\n' "$ONE_NIC_IFACE"
    } >> "$target/config"
  else
    [[ -n "$LAN_IFACE" ]] && printf 'IFACE_LAN="%s"\n' "$LAN_IFACE" >> "$target/config"
    if [[ -n "$WAN_IFACE" ]]; then
      printf 'IFACE_WAN="%s"\n' "$WAN_IFACE" >> "$target/config"
      printf 'IFACE_WAN6="%s"\n' "$WAN_IFACE" >> "$target/config"
    fi
  fi

  ipv6_disable_line >> "$target/config"
  chmod 0600 "$target/config"
  copy_runtime_lists "$target"
  merge_seed_hosts "$target"
}

preflight_stage() {
  local target="$1" missing=""
  [[ -f "$target/init.d/sysv/zapret2" ]] || die "Archive thiếu init.d/sysv/zapret2."
  [[ -f "$target/lua/zapret-lib.lua" ]] || die "Archive thiếu lua/zapret-lib.lua."
  [[ -f "$target/lua/zapret-antidpi.lua" ]] || die "Archive thiếu lua/zapret-antidpi.lua."
  chmod +x "$target/init.d/sysv/zapret2" 2>/dev/null || true
  bash -n "$target/init.d/sysv/zapret2" || die "init script Zapret2 lỗi cú pháp."
  bash -n "$target/install_bin.sh" || die "install_bin.sh lỗi cú pháp."

  if command -v ldd >/dev/null 2>&1; then
    missing="$(ldd "$target/nfq2/nfqws2" 2>/dev/null | awk '/not found/{print}' || true)"
    [[ -z "$missing" ]] || die "nfqws2 thiếu thư viện:\n$missing"
  fi

  timeout 5 "$target/ip2net/ip2net" </dev/null >/dev/null 2>&1 || true
  printf '%s\n' "$LATEST_TAG" > "$target/.vnpt-installed-tag"
  printf '%s\n' "$SCRIPT_VERSION" > "$target/.vnpt-manager-version"
  ok "Preflight stage thành công."
}

prepare_stage() {
  local stage="$1" temp archive extracted root
  temp="$(mktemp -d /tmp/zapret2-v6.XXXXXX)"
  archive="$temp/archive"
  extracted="$temp/extracted"
  prepare_archive "$DOWNLOAD_URL" "$archive"
  extract_archive "$archive" "$extracted"
  root="$(find_source_root "$extracted")" || {
    rm -rf "$temp"
    die "Archive không chứa install_bin.sh."
  }

  mkdir -p "$stage"
  cp -a "$root/." "$stage/"
  rm -rf "$temp"

  build_or_install_binaries "$stage"
  write_config_to "$stage" "$PROFILE"
  preflight_stage "$stage"
}

configure_kernel() {
  modprobe nfnetlink_queue 2>/dev/null || true
  modprobe nf_conntrack 2>/dev/null || true

  if (( GATEWAY_ONE_NIC == 1 )); then
    cat > /etc/sysctl.d/99-zapret2-router.conf <<EOF
net.ipv4.ip_forward=1
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
net.ipv4.conf.${ONE_NIC_IFACE}.send_redirects=0
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv4.conf.${ONE_NIC_IFACE}.accept_redirects=0
net.ipv4.conf.all.secure_redirects=0
net.ipv4.conf.default.secure_redirects=0
net.ipv4.conf.${ONE_NIC_IFACE}.secure_redirects=0
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
net.ipv4.conf.${ONE_NIC_IFACE}.rp_filter=0
EOF
    sysctl -q -p /etc/sysctl.d/99-zapret2-router.conf
  fi
}

install_onearm_gateway_service() {
  (( GATEWAY_ONE_NIC == 1 )) || return 0

  cat > /usr/local/sbin/zapret2-onearm-router <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
IFACE='$ONE_NIC_IFACE'
LAN_CIDR='$ONE_NIC_LAN_CIDR'
IPT="\$(command -v iptables)"
TAG='zapret2-onearm'
out_rule=(-i "\$IFACE" -o "\$IFACE" -s "\$LAN_CIDR" '!' -d "\$LAN_CIDR" -m conntrack --ctstate NEW,ESTABLISHED,RELATED -m comment --comment "\$TAG-out" -j ACCEPT)
in_rule=(-i "\$IFACE" -o "\$IFACE" '!' -s "\$LAN_CIDR" -d "\$LAN_CIDR" -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment "\$TAG-in" -j ACCEPT)
nat_rule=(-s "\$LAN_CIDR" '!' -d "\$LAN_CIDR" -o "\$IFACE" -m comment --comment "\$TAG-nat" -j MASQUERADE)
add_rules(){
  "\$IPT" -C FORWARD "\${out_rule[@]}" 2>/dev/null || "\$IPT" -I FORWARD 1 "\${out_rule[@]}"
  "\$IPT" -C FORWARD "\${in_rule[@]}" 2>/dev/null || "\$IPT" -I FORWARD 1 "\${in_rule[@]}"
  "\$IPT" -t nat -C POSTROUTING "\${nat_rule[@]}" 2>/dev/null || "\$IPT" -t nat -I POSTROUTING 1 "\${nat_rule[@]}"
}
del_rules(){
  while "\$IPT" -C FORWARD "\${out_rule[@]}" 2>/dev/null; do "\$IPT" -D FORWARD "\${out_rule[@]}"; done
  while "\$IPT" -C FORWARD "\${in_rule[@]}" 2>/dev/null; do "\$IPT" -D FORWARD "\${in_rule[@]}"; done
  while "\$IPT" -t nat -C POSTROUTING "\${nat_rule[@]}" 2>/dev/null; do "\$IPT" -t nat -D POSTROUTING "\${nat_rule[@]}"; done
}
case "\${1:-start}" in
  start|restart) del_rules; add_rules ;;
  stop) del_rules ;;
  *) exit 2 ;;
esac
EOF
  chmod 0755 /usr/local/sbin/zapret2-onearm-router

  cat > /etc/systemd/system/zapret2-onearm-router.service <<'EOF'
[Unit]
Description=Zapret2 one-arm gateway NAT and forwarding
Wants=network-online.target
After=network-online.target
Before=zapret2.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/zapret2-onearm-router start
ExecReload=/usr/local/sbin/zapret2-onearm-router restart
ExecStop=/usr/local/sbin/zapret2-onearm-router stop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now zapret2-onearm-router.service
}

install_zapret_service_unit() {
  local base="${1:-$ZAPRET2_DIR}"
  local source_unit="$base/init.d/systemd/zapret2.service"

  [[ -x "$base/init.d/sysv/zapret2" ]] || {
    warn "Thiếu $base/init.d/sysv/zapret2; không thể tạo service."
    return 1
  }

  if [[ -f "$source_unit" ]]; then
    install -m 0644 "$source_unit" /etc/systemd/system/zapret2.service
  else
    # Some release/embedded archives omit init.d/systemd. Generate the same
    # systemd wrapper used by upstream instead of failing the installation.
    warn "Archive không có init.d/systemd/zapret2.service; tự tạo unit systemd chuẩn."
    cat > /etc/systemd/system/zapret2.service <<EOF
[Unit]
Description=Zapret2 DPI bypass
After=network-online.target zapret2-onearm-router.service
Wants=network-online.target

[Service]
Type=forking
Restart=no
TimeoutSec=30sec
IgnoreSIGPIPE=no
GuessMainPID=no
RemainAfterExit=no
ExecStart=$base/init.d/sysv/zapret2 start
ExecStop=$base/init.d/sysv/zapret2 stop

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/systemd/system/zapret2.service
  fi
}

install_zapret_service() {
  install_zapret_service_unit "$ZAPRET2_DIR" || return 1
  systemctl disable --now zapret2-list-update.timer >/dev/null 2>&1 || true
  systemctl daemon-reload
  systemctl enable zapret2.service >/dev/null
  systemctl restart zapret2.service
  sleep 2
  systemctl is-active --quiet zapret2.service || return 1
  pgrep -af '[n]fqws2' >/dev/null 2>&1 || return 1
}

restore_rollback() {
  warn "Khôi phục bản Zapret2 trước đó."
  systemctl stop zapret2.service >/dev/null 2>&1 || true
  rm -rf "$ZAPRET2_DIR"
  if [[ -d "$ROLLBACK_DIR" ]]; then
    mv "$ROLLBACK_DIR" "$ZAPRET2_DIR"
    install_zapret_service_unit "$ZAPRET2_DIR" || true
    systemctl daemon-reload
    systemctl restart zapret2.service || true
  fi
}

activate_stage() {
  local stage="$1"
  systemctl stop zapret2.service >/dev/null 2>&1 || true
  rm -rf "$ROLLBACK_DIR"
  if [[ -d "$ZAPRET2_DIR" ]]; then
    mv "$ZAPRET2_DIR" "$ROLLBACK_DIR"
  fi
  mv "$stage" "$ZAPRET2_DIR"

  if ! install_zapret_service; then
    journalctl -u zapret2.service -n 120 --no-pager >&2 || true
    restore_rollback
    die "Bản mới không khởi động được; đã rollback."
  fi
  ok "Đã kích hoạt Zapret2 $LATEST_TAG."
}

probe_url() {
  local url="$1" result rc code connect app start total
  set +e
  result="$(curl -4 -sS -L -A "$USER_AGENT" \
    --connect-timeout 6 --max-time 20 --max-redirs 5 \
    -o /dev/null -w '%{http_code}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}' \
    "$url" 2>/dev/null)"
  rc=$?
  set -e
  (( rc == 0 )) || return 1
  IFS='|' read -r code connect app start total <<< "$result"
  [[ -n "$code" && "$code" != "000" ]] || return 1
  printf '%s|%s|%s|%s|%s\n' "$code" "$connect" "$app" "$start" "$total"
}

control_health() {
  local success=0
  probe_url 'https://connectivitycheck.gstatic.com/generate_204' >/dev/null && ((success+=1))
  probe_url 'https://www.cloudflare.com/cdn-cgi/trace' >/dev/null && ((success+=1))
  (( success >= 1 ))
}

target_health_count() {
  local count=0 domain
  for domain in xvideos.com pornhub.com; do
    probe_url "https://$domain/" >/dev/null && ((count+=1))
  done
  printf '%s\n' "$count"
}

median_control_ms() {
  local tmp i url r total count
  tmp="$(mktemp)"
  for i in 1 2 3; do
    for url in \
      'https://connectivitycheck.gstatic.com/generate_204' \
      'https://www.cloudflare.com/cdn-cgi/trace'; do
      if r="$(probe_url "$url")"; then
        total="${r##*|}"
        awk -v t="$total" 'BEGIN {printf "%.0f\n", t*1000}' >> "$tmp"
      fi
    done
  done
  count="$(wc -l < "$tmp")"
  if (( count == 0 )); then
    rm -f "$tmp"
    printf '999999\n'
    return
  fi
  sort -n "$tmp" | awk '{a[NR]=$1} END {if (NR%2) print a[(NR+1)/2]; else print int((a[NR/2]+a[NR/2+1])/2)}'
  rm -f "$tmp"
}

benchmark_profile() {
  local candidate="$1" targets latency
  write_config_to "$ZAPRET2_DIR" "$candidate"
  if ! systemctl restart zapret2.service; then
    printf '0|999999\n'
    return
  fi
  sleep 2
  if ! systemctl is-active --quiet zapret2.service; then
    printf '0|999999\n'
    return
  fi
  targets="$(target_health_count)"
  latency="$(median_control_ms)"
  printf '%s|%s\n' "$targets" "$latency"
}

select_best_profile() {
  local smooth all st sl at al chosen
  log "So sánh profile smooth và all trên chính đường truyền hiện tại."
  smooth="$(benchmark_profile smooth)"
  all="$(benchmark_profile all)"
  IFS='|' read -r st sl <<< "$smooth"
  IFS='|' read -r at al <<< "$all"

  {
    printf '%s profile=smooth targets=%s/2 control_median_ms=%s\n' "$(date -Is)" "$st" "$sl"
    printf '%s profile=all targets=%s/2 control_median_ms=%s\n' "$(date -Is)" "$at" "$al"
  } >> /var/log/zapret2-vnpt-profile-test.log

  chosen="smooth"
  if (( at > st )); then
    chosen="all"
  elif (( at == st && al + 50 < sl )); then
    chosen="all"
  fi

  PROFILE="$chosen"
  write_config_to "$ZAPRET2_DIR" "$PROFILE"
  if ! systemctl restart zapret2.service; then
    die "Profile được chọn không khởi động được."
  fi
  sleep 2
  systemctl is-active --quiet zapret2.service || die "Profile được chọn không ở trạng thái active."
  ok "Chọn profile $PROFILE: smooth=$st/2,$sl ms; all=$at/2,$al ms."
}

run_connectivity_tests() {
  local domain r failed=0
  systemctl is-active --quiet zapret2.service || die "zapret2.service chưa hoạt động."

  log "Kiểm tra control sites và xvideos.com/pornhub.com."
  for domain in xvideos.com pornhub.com; do
    if r="$(probe_url "https://$domain/")"; then
      ok "$domain HTTPS -> $r"
    else
      warn "$domain HTTPS không thành công."
      ((failed+=1))
    fi
  done

  for domain in \
    'https://connectivitycheck.gstatic.com/generate_204' \
    'https://www.cloudflare.com/cdn-cgi/trace'; do
    if r="$(probe_url "$domain")"; then
      ok "Control $domain -> $r"
    else
      warn "Control $domain thất bại."
      ((failed+=1))
    fi
  done

  if curl --version 2>/dev/null | grep -Eq '(^|[[:space:]])HTTP3([[:space:]]|$)|Features:.*HTTP3'; then
    for domain in xvideos.com pornhub.com; do
      if curl -4 -sS --http3-only -L --connect-timeout 6 --max-time 20 \
          -A "$USER_AGENT" -o /dev/null "https://$domain/"; then
        ok "$domain QUIC/HTTP3"
      else
        warn "$domain QUIC/HTTP3 không thành công; trình duyệt vẫn có thể fallback TCP/TLS."
      fi
    done
  else
    log "curl của Ubuntu không có HTTP/3; bỏ qua phép đo QUIC trực tiếp (không phải lỗi)."
    if [[ "$FWTYPE" == "nftables" ]] && nft list table inet zapret2 2>/dev/null | grep -Eq 'udp dport 443|udp.*443'; then
      ok "Rule UDP/443 của Zapret2 đã được cài trong nftables."
    elif [[ "$FWTYPE" == "iptables" ]] && iptables-save -t mangle 2>/dev/null | grep -Eq -- '--dport 443.*NFQUEUE'; then
      ok "Rule UDP/443 của Zapret2 đã được cài trong iptables."
    else
      warn "Chưa xác nhận được rule UDP/443 trong firewall; kiểm tra cấu hình Zapret2."
    fi
  fi

  (( failed == 0 ))
}

persist_state() {
  mkdir -p "$(dirname "$STATE_FILE")"
  {
    printf 'FWTYPE=%q\n' "$FWTYPE"
    printf 'PROFILE=%q\n' "$PROFILE"
    printf 'CHANNEL=%q\n' "$CHANNEL"
    printf 'GATEWAY_ONE_NIC=%q\n' "$GATEWAY_ONE_NIC"
    printf 'ONE_NIC_IFACE=%q\n' "$ONE_NIC_IFACE"
    printf 'ONE_NIC_LAN_CIDR=%q\n' "$ONE_NIC_LAN_CIDR"
    printf 'MIKROTIK_GATEWAY=%q\n' "$MIKROTIK_GATEWAY"
    printf 'LAN_IFACE=%q\n' "$LAN_IFACE"
    printf 'WAN_IFACE=%q\n' "$WAN_IFACE"
    printf 'AUTO_UPDATE=%q\n' "$AUTO_UPDATE"
    printf 'RUN_PROFILE_TEST=0\n'
  } > "$STATE_FILE"
  chmod 0600 "$STATE_FILE"
}

install_auto_update() {
  local self
  if (( AUTO_UPDATE == 0 )); then
    systemctl disable --now "$UPDATE_TIMER" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$UPDATE_TIMER" "/etc/systemd/system/$UPDATE_SERVICE"
    systemctl daemon-reload
    return
  fi

  self="$(readlink -f "$0")"
  if [[ "$self" != "$MANAGER_PATH" ]]; then
    install -m 0755 "$self" "$MANAGER_PATH"
  fi

  cat > "/etc/systemd/system/$UPDATE_SERVICE" <<EOF
[Unit]
Description=Safely update Zapret2 to the newest GitHub release
Wants=network-online.target
After=network-online.target zapret2-onearm-router.service

[Service]
Type=oneshot
ExecStart=$MANAGER_PATH --update-only --no-profile-test
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
EOF

  cat > "/etc/systemd/system/$UPDATE_TIMER" <<'EOF'
[Unit]
Description=Weekly Zapret2 release update check

[Timer]
OnCalendar=Sun *-*-* 04:17:00
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now "$UPDATE_TIMER" >/dev/null
}

remove_legacy_zapret_after_success() {
  systemctl disable --now zapret.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/zapret.service
  rm -rf /opt/zapret
  systemctl daemon-reload
}

print_summary() {
  cat <<EOF

Hoàn tất.
  Zapret2:      $LATEST_TAG
  Profile:      $PROFILE
  Config:       $ZAPRET2_DIR/config
  Gateway:      $([[ $GATEWAY_ONE_NIC -eq 1 ]] && printf '%s (%s)' "$ONE_NIC_IFACE" "$ONE_NIC_LAN_CIDR" || printf 'local/multi-NIC')
  Upstream:     ${MIKROTIK_GATEWAY:-default route}
  Auto-update:  $([[ $AUTO_UPDATE -eq 1 ]] && printf 'weekly, safe rollback' || printf 'disabled')
  DNS/AdGuard:  không bị thay đổi

Kiểm tra:
  systemctl status zapret2 --no-pager
  systemctl status zapret2-onearm-router --no-pager
  systemctl list-timers $UPDATE_TIMER
  cat $STATE_FILE
  tail -n 20 /var/log/zapret2-vnpt-profile-test.log
EOF
}

main() {
  log "Đang chạy Zapret2 VNPT manager $SCRIPT_VERSION"
  require_root
  require_supported_system
  ensure_bootstrap_dependencies
  read_installed_tag

  if [[ -n "$ADOPT_CURRENT_TAG" ]]; then
    [[ -d "$ZAPRET2_DIR" ]] || die "--adopt-current chỉ dùng khi $ZAPRET2_DIR đã tồn tại."
    INSTALLED_TAG="$(normalize_tag "$ADOPT_CURRENT_TAG")"
    printf '%s\n' "$INSTALLED_TAG" > "$ZAPRET2_DIR/.vnpt-installed-tag"
    ok "Đã ghi nhận bản hiện tại là $INSTALLED_TAG."
  fi

  if ! resolve_latest; then
    # Existing installation is intentionally kept when GitHub cannot be reached.
    exit 0
  fi

  if (( CHECK_UPDATE == 1 )); then
    print_update_status
    exit 0
  fi

  check_interface "$LAN_IFACE"
  check_interface "$WAN_IFACE"
  resolve_one_nic_mode

  if (( TEST_ONLY == 1 )); then
    run_connectivity_tests
    exit $?
  fi

  if [[ -n "$INSTALLED_TAG" ]] && is_version_greater "$INSTALLED_TAG" "$LATEST_TAG" && (( ALLOW_DOWNGRADE == 0 )); then
    warn "Bản đang cài $INSTALLED_TAG mới hơn $LATEST_TAG; không tự động downgrade."
    LATEST_TAG="$INSTALLED_TAG"
    persist_state
    install_auto_update
    exit 0
  fi

  if [[ -n "$INSTALLED_TAG" && "$INSTALLED_TAG" == "$LATEST_TAG" && $FORCE_UPDATE -eq 0 ]]; then
    ok "Đã là bản mới nhất: $INSTALLED_TAG"
    persist_state
    install_auto_update
    if (( RUN_TESTS == 1 )); then run_connectivity_tests || true; fi
    exit 0
  fi

  install_runtime_and_build_dependencies
  configure_kernel
  install_onearm_gateway_service

  local stage baseline_control=0
  control_health && baseline_control=1 || true

  stage="$(mktemp -d /opt/.zapret2-stage.XXXXXX)"
  trap 'rm -rf "$stage"' EXIT
  prepare_stage "$stage"
  activate_stage "$stage"
  stage=""
  trap - EXIT

  if (( baseline_control == 1 )) && ! control_health; then
    restore_rollback
    die "Control sites hoạt động trước cập nhật nhưng mất kết nối sau cập nhật; đã rollback."
  fi

  if (( RUN_PROFILE_TEST == 1 && UPDATE_ONLY == 0 )); then
    select_best_profile
  fi

  if (( RUN_TESTS == 1 )); then
    run_connectivity_tests || warn "Một số bài test chưa đạt; xem log và chạy blockcheck2 nếu cần."
  fi

  persist_state
  install_auto_update
  remove_legacy_zapret_after_success
  print_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
