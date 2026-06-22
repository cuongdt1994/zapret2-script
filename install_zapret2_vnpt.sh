#!/usr/bin/env bash
# Zapret2 installer for Debian/Ubuntu + systemd
# - Uses bol-van/zapret2 (nfqws2)
# - Applies DPI bypass to ALL domains on TCP 80/443 and UDP 443 (QUIC)
# - Does NOT install, remove, reconfigure, restart, or touch any DNS service
# - Does NOT modify /etc/resolv.conf or systemd-resolved

set -Eeuo pipefail
IFS=$'\n\t'

readonly ZAPRET2_DIR="/opt/zapret2"
readonly ZAPRET2_SERVICE="zapret2.service"
readonly FALLBACK_TAG="v1.0.2"
readonly USER_AGENT="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/149 Safari/537.36"
readonly SCRIPT_VERSION="2026.06.22-v4"

DEBUG=0
RUN_TESTS=1
TEST_ONLY=0
REQUESTED_TAG=""
FWTYPE="nftables"
LAN_IFACE=""
WAN_IFACE=""
ONE_NIC_IFACE=""
GATEWAY_ONE_NIC=0
ONE_NIC_LAN_CIDR=""
MIKROTIK_GATEWAY=""

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Cách dùng:
  sudo bash install_zapret2_vnpt.sh [tùy chọn]

Tùy chọn:
  --version TAG       Cài tag cụ thể, ví dụ v1.0.2. Mặc định: release mới nhất.
  --fwtype TYPE       nftables hoặc iptables. Mặc định: nftables.
  --gateway-one-nic   Dùng VM một NIC làm gateway cho LAN; bật IPv4 forwarding.
  --iface IFACE       NIC duy nhất, ví dụ ens160. Nếu bỏ trống sẽ tự lấy default route.
  --lan-cidr CIDR     Mạng client cho one-arm NAT, ví dụ 10.100.101.0/24.
  --mikrotik-gateway IP  Gateway upstream; mặc định tự lấy default route.
  --lan IFACE         Chế độ router nhiều NIC: interface LAN.
  --wan IFACE         Chế độ router nhiều NIC: interface WAN.
  --no-test           Không kiểm tra xvideos.com và pornhub.com sau khi cài.
  --test-only         Chỉ kiểm tra dịch vụ và hai domain, không cài đặt.
  --debug             Hiện lệnh đang chạy.
  --script-version    Hiện phiên bản script rồi thoát.
  -h, --help          Hiện trợ giúp.

Ví dụ VM Ubuntu chỉ có một NIC ens18 và làm gateway cho LAN:
  sudo bash install_zapret2_vnpt.sh --gateway-one-nic --iface ens160 \
    --lan-cidr 10.100.101.0/24 --mikrotik-gateway 10.100.101.1

Chỉ bypass lưu lượng do chính VM tạo ra:
  sudo bash install_zapret2_vnpt.sh
EOF
}

# Parser chấp nhận cả dạng "--opt value" và "--opt=value".
# Các bí danh được giữ để tránh lỗi khi dùng lại lệnh từ bản script cũ.
while (($#)); do
  # Loại bỏ CR nếu tham số được sao chép từ file kiểu Windows.
  arg="${1//$'\r'/}"

  case "$arg" in
    --version)
      [[ $# -ge 2 ]] || die "Thiếu TAG sau --version"
      REQUESTED_TAG="${2//$'\r'/}"
      shift 2
      ;;
    --version=*)
      REQUESTED_TAG="${arg#*=}"
      [[ -n "$REQUESTED_TAG" ]] || die "Thiếu TAG sau --version="
      shift
      ;;
    --fwtype)
      [[ $# -ge 2 ]] || die "Thiếu TYPE sau --fwtype"
      FWTYPE="${2//$'\r'/}"
      shift 2
      ;;
    --fwtype=*)
      FWTYPE="${arg#*=}"
      [[ -n "$FWTYPE" ]] || die "Thiếu TYPE sau --fwtype="
      shift
      ;;
    --gateway-one-nic|--gateway_one_nic|--one-nic-gateway|--gateway)
      GATEWAY_ONE_NIC=1
      shift
      ;;
    --iface)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --iface"
      ONE_NIC_IFACE="${2//$'\r'/}"
      shift 2
      ;;
    --iface=*)
      ONE_NIC_IFACE="${arg#*=}"
      [[ -n "$ONE_NIC_IFACE" ]] || die "Thiếu interface sau --iface="
      shift
      ;;
    --lan-cidr)
      [[ $# -ge 2 ]] || die "Thiếu CIDR sau --lan-cidr"
      ONE_NIC_LAN_CIDR="${2//$'\r'/}"
      shift 2
      ;;
    --lan-cidr=*)
      ONE_NIC_LAN_CIDR="${arg#*=}"
      [[ -n "$ONE_NIC_LAN_CIDR" ]] || die "Thiếu CIDR sau --lan-cidr="
      shift
      ;;
    --mikrotik-gateway)
      [[ $# -ge 2 ]] || die "Thiếu IP sau --mikrotik-gateway"
      MIKROTIK_GATEWAY="${2//$'\r'/}"
      shift 2
      ;;
    --mikrotik-gateway=*)
      MIKROTIK_GATEWAY="${arg#*=}"
      [[ -n "$MIKROTIK_GATEWAY" ]] || die "Thiếu IP sau --mikrotik-gateway="
      shift
      ;;
    --lan)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --lan"
      LAN_IFACE="${2//$'\r'/}"
      shift 2
      ;;
    --lan=*)
      LAN_IFACE="${arg#*=}"
      [[ -n "$LAN_IFACE" ]] || die "Thiếu interface sau --lan="
      shift
      ;;
    --wan)
      [[ $# -ge 2 ]] || die "Thiếu interface sau --wan"
      WAN_IFACE="${2//$'\r'/}"
      shift 2
      ;;
    --wan=*)
      WAN_IFACE="${arg#*=}"
      [[ -n "$WAN_IFACE" ]] || die "Thiếu interface sau --wan="
      shift
      ;;
    --no-test)
      RUN_TESTS=0
      shift
      ;;
    --test-only)
      TEST_ONLY=1
      shift
      ;;
    --debug)
      DEBUG=1
      shift
      ;;
    --script-version)
      printf '%s\n' "$SCRIPT_VERSION"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Tùy chọn không hợp lệ: $arg (script $SCRIPT_VERSION)"
      ;;
  esac
done

[[ "$FWTYPE" == "nftables" || "$FWTYPE" == "iptables" ]] || \
  die "--fwtype chỉ nhận nftables hoặc iptables"

(( DEBUG == 0 )) || set -x

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Hãy chạy script bằng sudo hoặc tài khoản root."
}

require_supported_system() {
  [[ "$(uname -s)" == "Linux" ]] || die "Script này chỉ hỗ trợ Linux."
  command -v systemctl >/dev/null 2>&1 || die "Script này yêu cầu systemd."
  command -v apt-get >/dev/null 2>&1 || die "Script này được chuẩn hóa cho Debian/Ubuntu dùng apt."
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

  [[ -z "$LAN_IFACE" && -z "$WAN_IFACE" ]] || \
    die "Không dùng --lan/--wan cùng --gateway-one-nic."

  if [[ -z "$ONE_NIC_IFACE" ]]; then
    ONE_NIC_IFACE="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {print $5}')"
  fi
  [[ -n "$ONE_NIC_IFACE" ]] || die "Không tự xác định được NIC mặc định; hãy thêm --iface ens160."
  check_interface "$ONE_NIC_IFACE"

  if [[ -z "$ONE_NIC_LAN_CIDR" ]]; then
    ONE_NIC_LAN_CIDR="$(ip -4 route show dev "$ONE_NIC_IFACE" proto kernel scope link 2>/dev/null | awk '$1 ~ /^[0-9]+\./ && $1 ~ /\// {print $1; exit}')"
  fi
  [[ -n "$ONE_NIC_LAN_CIDR" ]] || die "Không tự xác định được mạng LAN; hãy thêm --lan-cidr 10.100.101.0/24."

  if [[ -z "$MIKROTIK_GATEWAY" ]]; then
    MIKROTIK_GATEWAY="$(ip -4 route show default dev "$ONE_NIC_IFACE" 2>/dev/null | awk 'NR==1 {print $3}')"
  fi
  [[ -n "$MIKROTIK_GATEWAY" ]] || die "Không tìm thấy gateway upstream; hãy thêm --mikrotik-gateway 10.100.101.1."
}

install_dependencies() {
  log "Cài các gói cần cho Zapret2; không cài hoặc chỉnh sửa DNS."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --no-install-recommends \
    ca-certificates curl tar gzip bash coreutils procps kmod iproute2 \
    nftables iptables ipset \
    libcap2 libmnl0 libnfnetlink0 libnetfilter-queue1 libnetfilter-conntrack3 \
    libluajit-5.1-2 \
    build-essential pkg-config \
    zlib1g-dev libcap-dev libnetfilter-queue-dev libmnl-dev \
    libsystemd-dev libluajit-5.1-dev
}

stop_old_installations() {
  log "Dừng Zapret/Zapret2 cũ và gỡ rule cũ nếu có."

  systemctl disable --now zapret.service >/dev/null 2>&1 || true
  systemctl disable --now zapret2.service >/dev/null 2>&1 || true
  systemctl disable --now zapret2-list-update.timer >/dev/null 2>&1 || true
  systemctl disable --now zapret2-onearm-router.service >/dev/null 2>&1 || true
  if [[ -x /usr/local/sbin/zapret2-onearm-router ]]; then
    /usr/local/sbin/zapret2-onearm-router stop >/dev/null 2>&1 || true
  fi
  rm -f /etc/systemd/system/zapret2-onearm-router.service /usr/local/sbin/zapret2-onearm-router

  local init_script
  for init_script in \
    /opt/zapret/init.d/sysv/zapret \
    /opt/zapret/init.d/sysv/zapret2 \
    /opt/zapret2/init.d/sysv/zapret2; do
    if [[ -x "$init_script" ]]; then
      "$init_script" stop >/dev/null 2>&1 || true
    fi
  done

  if [[ -f /opt/zapret2/config ]]; then
    mkdir -p /var/backups
    cp -a /opt/zapret2/config \
      "/var/backups/zapret2-config-$(date +%Y%m%d-%H%M%S)" || true
  fi

  rm -f \
    /etc/systemd/system/zapret.service \
    /etc/systemd/system/zapret2.service \
    /etc/systemd/system/zapret2-list-update.service \
    /etc/systemd/system/zapret2-list-update.timer

  rm -rf /opt/zapret /opt/zapret2
  systemctl daemon-reload
}

get_latest_tag() {
  local json tag

  if [[ -n "$REQUESTED_TAG" ]]; then
    printf '%s\n' "$REQUESTED_TAG"
    return 0
  fi

  json="$(curl -fsSL \
    --connect-timeout 10 --max-time 30 --retry 3 \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    https://api.github.com/repos/bol-van/zapret2/releases/latest 2>/dev/null || true)"

  tag="$(printf '%s\n' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"

  if [[ -z "$tag" ]]; then
    warn "Không lấy được release mới nhất; dùng bản dự phòng $FALLBACK_TAG."
    tag="$FALLBACK_TAG"
  fi

  printf '%s\n' "$tag"
}

download_and_install_source() {
  local tag="$1"
  local tmp_dir archive url

  tmp_dir="$(mktemp -d /tmp/zapret2-install.XXXXXX)"
  archive="$tmp_dir/zapret2.tar.gz"
  url="https://github.com/bol-van/zapret2/archive/refs/tags/${tag}.tar.gz"

  log "Tải bol-van/zapret2 $tag"
  if ! curl -fL --retry 3 --connect-timeout 15 --max-time 180 \
    -o "$archive" "$url"; then
    rm -rf "$tmp_dir"
    die "Không tải được Zapret2 $tag."
  fi

  mkdir -p "$ZAPRET2_DIR"
  if ! tar -xzf "$archive" --strip-components=1 -C "$ZAPRET2_DIR"; then
    rm -rf "$tmp_dir" "$ZAPRET2_DIR"
    die "Gói Zapret2 tải về không hợp lệ."
  fi
  rm -rf "$tmp_dir"
  chmod +x \
    "$ZAPRET2_DIR/install_bin.sh" \
    "$ZAPRET2_DIR/install_prereq.sh" \
    "$ZAPRET2_DIR/install_easy.sh" \
    "$ZAPRET2_DIR/uninstall_easy.sh" \
    "$ZAPRET2_DIR/blockcheck2.sh" \
    "$ZAPRET2_DIR/init.d/sysv/zapret2"

  if ! "$ZAPRET2_DIR/install_bin.sh"; then
    warn "Source archive không kèm binary phù hợp; bắt đầu biên dịch Zapret2 cho máy này."

    command -v make >/dev/null 2>&1 || die "Thiếu make dù build-essential đã được cài."
    command -v gcc >/dev/null 2>&1 || die "Thiếu gcc dù build-essential đã được cài."
    command -v pkg-config >/dev/null 2>&1 || die "Thiếu pkg-config."
    [[ -f "$ZAPRET2_DIR/Makefile" ]] || die "Không tìm thấy Makefile của Zapret2."

    # Zapret2 yêu cầu target systemd để liên kết libsystemd trên Ubuntu.
    # Không dùng -march=native để binary vẫn ổn định nếu VM đổi CPU host.
    if ! OPTIMIZE=-O2 make -C "$ZAPRET2_DIR" systemd; then
      die "Biên dịch Zapret2 thất bại. Kiểm tra phần lỗi compiler ở phía trên."
    fi

    "$ZAPRET2_DIR/install_bin.sh" || \
      die "Đã build nhưng install_bin.sh vẫn không nhận binary vừa biên dịch."
  fi

  [[ -x "$ZAPRET2_DIR/nfq2/nfqws2" ]] || die "nfqws2 chưa được cài đúng."
  [[ -x "$ZAPRET2_DIR/ip2net/ip2net" ]] || die "ip2net chưa được cài đúng."
  [[ -x "$ZAPRET2_DIR/mdig/mdig" ]] || die "mdig chưa được cài đúng."
  ok "Đã cài Zapret2 $tag vào $ZAPRET2_DIR"
}

ipv6_disable_line() {
  if ip -6 route show default 2>/dev/null | grep -q '^default'; then
    printf '%s\n' '# IPv6 có default route: Zapret2 xử lý cả IPv4 và IPv6.'
    printf '%s\n' '#DISABLE_IPV6=1'
  else
    printf '%s\n' '# Không có default route IPv6: bỏ qua IPv6 để tránh rule thừa.'
    printf '%s\n' 'DISABLE_IPV6=1'
  fi
}

write_config() {
  log "Ghi cấu hình VNPT: toàn bộ domain trên TCP 80/443 và UDP 443."

  cat > "$ZAPRET2_DIR/config" <<EOF
# Zapret2 all-domain profile for VNPT
# Không dùng hostlist/ipset domain: mọi domain trên các port web bên dưới đều được xử lý.

FWTYPE=$FWTYPE

DESYNC_MARK=0x40000000
DESYNC_MARK_POSTNAT=0x20000000

NFQWS2_ENABLE=1
NFQWS2_PORTS_TCP=80,443
NFQWS2_PORTS_UDP=443

# Chỉ đưa các packet đầu của mỗi connection vào NFQUEUE để giảm CPU.
NFQWS2_TCP_PKT_OUT=20
NFQWS2_TCP_PKT_IN=10
NFQWS2_UDP_PKT_OUT=5
NFQWS2_UDP_PKT_IN=3

NFQWS2_OPT="
--filter-tcp=80 --filter-l7=http --payload=http_req --lua-desync=fake:blob=fake_default_http:tcp_md5 --lua-desync=multisplit:pos=method+2 --new
--filter-tcp=443 --filter-l7=tls --payload=tls_client_hello --lua-desync=fake:blob=fake_default_tls:tcp_md5:tcp_seq=-10000 --lua-desync=multidisorder:pos=1,midsld --new
--filter-udp=443 --filter-l7=quic --payload=quic_initial --lua-desync=fake:blob=fake_default_quic:repeats=6
"

MODE_FILTER=none
GETLIST=

# Tắt flow offload cho luồng Zapret để packet không đi vòng qua NFQUEUE.
FLOWOFFLOAD=none
INIT_APPLY_FW=1
FILTER_TTL_EXPIRED_ICMP=1
EOF

  if (( GATEWAY_ONE_NIC == 1 )); then
    printf 'POSTNAT=1\n' >> "$ZAPRET2_DIR/config"
    printf 'IFACE_LAN="%s"\n' "$ONE_NIC_IFACE" >> "$ZAPRET2_DIR/config"
    printf 'IFACE_WAN="%s"\n' "$ONE_NIC_IFACE" >> "$ZAPRET2_DIR/config"
    printf 'IFACE_WAN6="%s"\n' "$ONE_NIC_IFACE" >> "$ZAPRET2_DIR/config"
  else
    if [[ -n "$LAN_IFACE" ]]; then
      printf 'IFACE_LAN="%s"\n' "$LAN_IFACE" >> "$ZAPRET2_DIR/config"
    fi
    if [[ -n "$WAN_IFACE" ]]; then
      printf 'IFACE_WAN="%s"\n' "$WAN_IFACE" >> "$ZAPRET2_DIR/config"
      printf 'IFACE_WAN6="%s"\n' "$WAN_IFACE" >> "$ZAPRET2_DIR/config"
    fi
  fi

  ipv6_disable_line >> "$ZAPRET2_DIR/config"
  chmod 600 "$ZAPRET2_DIR/config"
}

configure_kernel() {
  log "Nạp module NFQUEUE."
  modprobe nfnetlink_queue 2>/dev/null || true
  modprobe nf_conntrack 2>/dev/null || true

  if (( GATEWAY_ONE_NIC == 1 )); then
    log "Bật forwarding và tắt ICMP redirect/rp_filter cho one-arm gateway."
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
  log "Cài one-arm NAT/FORWARD: $ONE_NIC_LAN_CIDR -> $ONE_NIC_IFACE -> $MIKROTIK_GATEWAY"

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
  start|restart) del_rules; add_rules;;
  stop) del_rules;;
  *) exit 2;;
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

install_service() {
  log "Cài dịch vụ systemd Zapret2."
  install -m 0644 \
    "$ZAPRET2_DIR/init.d/systemd/zapret2.service" \
    /etc/systemd/system/zapret2.service

  # Không dùng danh sách domain nên không cần timer cập nhật list.
  systemctl disable --now zapret2-list-update.timer >/dev/null 2>&1 || true
  systemctl daemon-reload
  systemctl enable zapret2.service >/dev/null

  if ! systemctl restart zapret2.service; then
    journalctl -u zapret2.service -n 120 --no-pager >&2 || true
    die "Zapret2 không khởi động được."
  fi

  sleep 2
  systemctl is-active --quiet zapret2.service || {
    journalctl -u zapret2.service -n 120 --no-pager >&2 || true
    die "Zapret2 không ở trạng thái active."
  }

  pgrep -af nfqws2 >/dev/null 2>&1 || {
    journalctl -u zapret2.service -n 120 --no-pager >&2 || true
    die "Dịch vụ chạy nhưng không thấy tiến trình nfqws2."
  }

  ok "Zapret2 đang hoạt động."
}

curl_probe() {
  local label="$1"
  local url="$2"
  shift 2

  local result rc http_code effective remote_ip
  set +e
  result="$(curl -4 -sS \
    -A "$USER_AGENT" \
    --connect-timeout 8 --max-time 25 \
    -o /dev/null \
    -w '%{http_code}|%{url_effective}|%{remote_ip}' \
    "$@" "$url" 2>&1)"
  rc=$?
  set -e

  if (( rc == 0 )); then
    IFS='|' read -r http_code effective remote_ip <<< "$result"
    ok "$label -> HTTP $http_code, IP ${remote_ip:-unknown}, URL ${effective:-$url}"
    return 0
  fi

  warn "$label thất bại (curl code $rc): $result"
  return 1
}

run_connectivity_tests() {
  local failures=0 domain

  log "Kiểm tra Zapret2 với xvideos.com và pornhub.com."
  systemctl is-active --quiet zapret2.service || die "zapret2.service chưa hoạt động."

  for domain in xvideos.com pornhub.com; do
    curl_probe "HTTP/80  $domain" "http://$domain/" --http1.1 --max-redirs 0 || ((failures+=1))
    curl_probe "HTTPS/443 $domain" "https://$domain/" --http1.1 -L --max-redirs 5 || ((failures+=1))
  done

  if curl --version 2>/dev/null | grep -q 'HTTP3'; then
    for domain in xvideos.com pornhub.com; do
      curl_probe "QUIC/443 $domain" "https://$domain/" --http3-only -L --max-redirs 5 || ((failures+=1))
    done
  else
    warn "curl hiện tại không hỗ trợ HTTP/3; đã cấu hình UDP 443 nhưng bỏ qua bài test QUIC."
  fi

  if (( failures > 0 )); then
    warn "$failures bài kiểm tra không thành công. DPI thay đổi theo khu vực/thiết bị VNPT nên không có một chiến lược tuyệt đối cho mọi tuyến."
    warn "Chạy bộ dò chính thức để tìm chiến lược riêng cho đường truyền này:"
    printf '  sudo systemctl stop zapret2\n'
    printf '  sudo /opt/zapret2/blockcheck2.sh\n'
    printf '  sudo systemctl start zapret2\n'
    return 1
  fi

  ok "Các bài kiểm tra HTTP/HTTPS đã thành công."
}

print_summary() {
  cat <<EOF

Cài đặt hoàn tất.
  Zapret2:       $ZAPRET2_DIR
  Cấu hình:      $ZAPRET2_DIR/config
  Dịch vụ:       systemctl status zapret2
  Log:           journalctl -u zapret2 -f
  Firewall:      $FWTYPE
  Phạm vi:       mọi domain TCP 80/443 và UDP 443
  DNS/AdGuard:   không bị script thay đổi
  Chế độ:        $([[ $GATEWAY_ONE_NIC -eq 1 ]] && printf 'one-arm NAT %s qua %s' "$ONE_NIC_LAN_CIDR" "$ONE_NIC_IFACE" || printf 'máy cục bộ/router tùy interface')

Lưu ý: chỉ lưu lượng đi qua máy này mới được xử lý. Chế độ gateway một NIC yêu cầu
router/DHCP đặt VM làm gateway cho client hoặc có route policy đưa lưu lượng qua VM.
Ở chế độ one-arm, script tạo MASQUERADE/FORWARD riêng cho mạng client nhưng không sửa DHCP, DNS hoặc cấu hình MikroTik.
EOF
}

main() {
  log "Đang chạy install_zapret2_vnpt.sh $SCRIPT_VERSION"
  require_root
  require_supported_system
  check_interface "$LAN_IFACE"
  check_interface "$WAN_IFACE"
  resolve_one_nic_mode

  if (( TEST_ONLY == 1 )); then
    run_connectivity_tests
    exit $?
  fi

  install_dependencies
  stop_old_installations

  local tag
  tag="$(get_latest_tag)"
  [[ "$tag" == v* ]] || tag="v$tag"

  download_and_install_source "$tag"
  write_config
  configure_kernel
  install_onearm_gateway_service
  install_service

  if (( RUN_TESTS == 1 )); then
    run_connectivity_tests || true
  fi

  print_summary
}

main "$@"
