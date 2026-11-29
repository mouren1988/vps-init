#!/usr/bin/env bash
#===================================================================
# init — Debian VPS 一键初始化
# BBR / 上海时区 / IPv4 优先 / 常用软件 / DoH+SmartDNS / Xanmod 内核
#===================================================================
# 用法:
#   bash <(curl -fsSL https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)
#   # 国内加速入口见 README
#
# 环境变量:
#   REGION=cn|overseas     强制地区（跳过自动探测）
#   SKIP_REBOOT=1          安装 Xanmod 后不自动重启
#   SKIP_XANMOD=1          跳过 Xanmod 内核安装
#   FORCE_XANMOD=1         强制安装（忽略容器环境检测）
#   SKIP_DNS=1             跳过加密 DNS
#   GITHUB_PROXY=...       强制 GitHub 加速前缀（默认按 REGION 自动选择）
#===================================================================

set -euo pipefail

GREEN="\033[32m"
YELLOW="\033[33m"
CYAN="\033[36m"
RED="\033[31m"
RESET="\033[0m"

REPO_RELEASE="https://github.com/mouren1988/vps-init/releases/download/xanmod-x64v3"
GH_PROXY_DEFAULT="https://gh-proxy.org/"
ORIG_DNS_FILE="/etc/resolv.conf.orig"

log()  { echo -e "${CYAN}==>${RESET} $*"; }
ok()   { echo -e "${GREEN}[OK]${RESET} $*"; }
warn() { echo -e "${YELLOW}[警告]${RESET} $*"; }
die()  { echo -e "${RED}[错误]${RESET} $*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行此脚本！"
}

need_debian() {
  [ -r /etc/os-release ] || die "无法读取 /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = "debian" ] || die "仅支持 Debian 系统（当前: ${ID:-unknown}）"
  ARCH="$(uname -m)"
  case "$ARCH" in
    x86_64|amd64) ARCH="amd64" ;;
    *) die "仅支持 x86_64/amd64（当前: $(uname -m)）" ;;
  esac
  CODENAME="${VERSION_CODENAME:-}"
  [ -n "$CODENAME" ] || die "无法识别 Debian 版本代号"
  ok "系统: Debian ${VERSION_ID:-?} ($CODENAME) / $ARCH"
}

# 新机可能只有 wget / 甚至两者都没有：优先 apt 装 curl
ensure_curl() {
  if command -v curl >/dev/null 2>&1; then
    return 0
  fi
  log "未检测到 curl，正在自动安装..."
  export DEBIAN_FRONTEND=noninteractive
  # 先清掉可能损坏的 xanmod 源，避免 apt update 失败
  rm -f /etc/apt/sources.list.d/xanmod-release.list \
        /etc/apt/sources.list.d/xanmod-release.sources \
        /etc/apt/keyrings/xanmod-archive-keyring.gpg \
        /usr/share/keyrings/xanmod-archive-keyring.gpg 2>/dev/null || true
  apt-get update
  apt-get install -y curl ca-certificates
  command -v curl >/dev/null 2>&1 || die "自动安装 curl 失败，请手动执行: apt-get install -y curl"
  ok "curl 已安装"
}

# 探测能否直连 GitHub；失败则视为国内环境
detect_region() {
  if [ -n "${REGION:-}" ]; then
    case "$REGION" in
      cn|overseas) ok "地区已强制指定: $REGION"; return ;;
      *) die "REGION 仅支持 cn 或 overseas" ;;
    esac
  fi
  log "正在探测网络环境（GitHub 连通性）..."
  local probe
  for probe in \
    "https://raw.githubusercontent.com/mouren1988/vps-init/main/README.md" \
    "https://github.com/"; do
    if curl -fsI --connect-timeout 4 --max-time 8 "$probe" >/dev/null 2>&1; then
      REGION="overseas"
      ok "判定为海外环境（可直连 GitHub）"
      return
    fi
  done
  REGION="cn"
  ok "判定为国内环境（将使用加速站）"
}

# 解析下载 URL：国内走 gh-proxy
resolve_url() {
  local url="$1"
  if [ "${REGION}" != "cn" ]; then
    printf '%s\n' "$url"
    return
  fi
  local p="${GITHUB_PROXY:-$GH_PROXY_DEFAULT}"
  p="${p%/}/"
  printf '%s%s\n' "$p" "$url"
}

download() {
  local url="$1" out="$2"
  log "下载: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --connect-timeout 15 --max-time 900 --retry 3 --retry-delay 2 -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$out" --timeout=900 --tries=3 "$url"
  else
    die "需要 curl 或 wget 才能下载文件"
  fi
}

enable_bbr() {
  log "[1/6] 开启 BBR + FQ..."
  modprobe tcp_bbr 2>/dev/null || true
  touch /etc/sysctl.conf
  grep -qxF 'net.core.default_qdisc=fq' /etc/sysctl.conf || \
    echo 'net.core.default_qdisc=fq' >> /etc/sysctl.conf
  grep -qxF 'net.ipv4.tcp_congestion_control=bbr' /etc/sysctl.conf || \
    echo 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
  sysctl -p >/dev/null 2>&1 || sysctl -p || true
  local cc qdisc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  if [ "$cc" = "bbr" ]; then
    ok "拥塞控制: $cc + $qdisc"
  else
    warn "当前拥塞控制为 $cc（可能需安装 Xanmod 并重启后才有 BBR）"
  fi
}

set_timezone_shanghai() {
  log "[2/6] 设置时区 Asia/Shanghai..."
  timedatectl set-timezone Asia/Shanghai
  ok "当前时间: $(date '+%Y-%m-%d %H:%M:%S %Z')"
}

set_ipv4_prefer() {
  log "[3/6] 设置 IPv4 优先 (gai.conf)..."
  touch /etc/gai.conf
  sed -i '/^[[:space:]]*precedence[[:space:]]\+::ffff:0:0\/96[[:space:]]/d' /etc/gai.conf
  printf '%s\n' 'precedence ::ffff:0:0/96 100' >> /etc/gai.conf
  ok "已写入 precedence ::ffff:0:0/96 100"
}

# 清理残留/损坏的 Xanmod APT 源（缺密钥会导致 apt update 直接失败）
# 本脚本改从 GitHub Releases 装内核，不需要官方源
cleanup_xanmod_apt() {
  local removed=0
  local f
  for f in \
    /etc/apt/sources.list.d/xanmod-release.list \
    /etc/apt/sources.list.d/xanmod-release.sources \
    /etc/apt/sources.list.d/xanmod*.list \
    /etc/apt/sources.list.d/xanmod*.sources
  do
    if [ -e "$f" ]; then
      rm -f "$f"
      removed=1
    fi
  done
  rm -f /etc/apt/keyrings/xanmod-archive-keyring.gpg \
        /usr/share/keyrings/xanmod-archive-keyring.gpg
  # 兜底：sources.list 里若手写了 deb.xanmod.org 也注释掉
  if [ -f /etc/apt/sources.list ] && grep -qE 'deb\.xanmod\.org' /etc/apt/sources.list 2>/dev/null; then
    sed -i '/deb\.xanmod\.org/s/^[[:space:]]*/# /' /etc/apt/sources.list
    removed=1
  fi
  if [ "$removed" -eq 1 ]; then
    ok "已清理残留的 Xanmod APT 源（改用 Releases 安装内核）"
  fi
}

install_packages() {
  log "[4/6] 安装常用软件..."
  cleanup_xanmod_apt
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y \
    sudo wget curl vim htop iptables host mtr-tiny iftop iperf3 tcpdump \
    bind9-dnsutils netcat-openbsd ca-certificates gnupg \
    iproute2 util-linux
  ok "常用软件安装完成"
}

# ---- DoH + SmartDNS（逻辑对齐 dnstool 菜单 1-1 / 2-1，独立实现，不调用 dnstool.sh）----

ignore_err() { "$@" >/dev/null 2>&1 || true; }

is_file_immutable() {
  local target="$1"
  if [ -e "$target" ] && [ ! -L "$target" ]; then
    if lsattr -d "$target" 2>/dev/null | awk '{print $1}' | grep -q "i"; then
      return 0
    fi
  fi
  return 1
}

is_usable_orig_ip() {
  local ip="$1"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [[ "$ip" =~ ^127\. ]] && return 1
  [ "$ip" = "0.0.0.0" ] && return 1
  return 0
}

backup_original_dns() {
  [ -f "$ORIG_DNS_FILE" ] && return 0
  local raw_ips valid_list="" ip
  raw_ips=$(awk '/^nameserver/ && $2 !~ /^127\./ && $2 != "::1" {print $2}' /etc/resolv.conf 2>/dev/null || true)
  if [ -z "$raw_ips" ] && [ -f /run/systemd/resolve/resolv.conf ]; then
    raw_ips=$(awk '/^nameserver/ && $2 !~ /^127\./ && $2 != "::1" {print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null || true)
  fi
  for ip in $raw_ips; do
    if is_usable_orig_ip "$ip"; then
      valid_list="${valid_list:+$valid_list$'\n'}$ip"
    fi
  done
  if [ -n "$valid_list" ]; then
    printf '%s\n' "$valid_list" > "$ORIG_DNS_FILE"
    ignore_err chmod 600 "$ORIG_DNS_FILE"
  fi
}

get_fallback_dns() {
  local valid_count=0 line
  if [ -f "$ORIG_DNS_FILE" ] && [ -s "$ORIG_DNS_FILE" ]; then
    while IFS= read -r line; do
      if is_usable_orig_ip "$line"; then
        echo "$line"
        valid_count=$((valid_count + 1))
      fi
    done < "$ORIG_DNS_FILE"
  fi
  if [ "$valid_count" -eq 0 ]; then
    if [ "${REGION:-}" = "cn" ]; then
      echo "223.5.5.5"
    else
      echo "8.8.8.8"
    fi
  fi
}

unlock_dns_files() {
  ignore_err chattr -i /etc/resolv.conf
  ignore_err chattr -i /etc/smartdns/smartdns.conf
  if is_file_immutable /etc/resolv.conf; then
    die "无法解除 /etc/resolv.conf 的 +i 锁定"
  fi
  if is_file_immutable /etc/smartdns/smartdns.conf; then
    die "无法解除 /etc/smartdns/smartdns.conf 的 +i 锁定"
  fi
}

atomic_write_resolv() {
  local tmp_file="/etc/resolv.conf.tmp.$$"
  cat > "$tmp_file" || { rm -f "$tmp_file"; return 1; }
  unlock_dns_files
  if [ -L /etc/resolv.conf ]; then
    rm -f /etc/resolv.conf || { rm -f "$tmp_file"; return 1; }
  fi
  mv -f "$tmp_file" /etc/resolv.conf || { rm -f "$tmp_file"; return 1; }
  ignore_err chmod 644 /etc/resolv.conf
  return 0
}

lock_dns_files() {
  local lock_ok=1
  if ! chattr +i /etc/resolv.conf 2>/dev/null || ! is_file_immutable /etc/resolv.conf; then
    lock_ok=0
  fi
  if [ -f /etc/smartdns/smartdns.conf ]; then
    if ! chattr +i /etc/smartdns/smartdns.conf 2>/dev/null || ! is_file_immutable /etc/smartdns/smartdns.conf; then
      lock_ok=0
    fi
  fi
  if [ "$lock_ok" -eq 1 ]; then
    ok "已锁定 DNS 配置文件 (+i)"
  else
    warn "锁定配置文件 (+i) 失败（当前环境可能不支持 chattr +i）"
  fi
}

check_port_53_ok() {
  local ss_out line
  ss_out=$(ss -H -lntup '( sport = :53 )' 2>/dev/null || true)
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    [[ "$line" == *'("smartdns",'* ]] && continue
    [[ "$line" == *'("systemd-resolve",'* ]] && continue
    warn "53 端口被占用: $line"
    return 1
  done <<< "$ss_out"
  return 0
}

verify_dns_local() {
  local domain="deb.debian.org"
  if command -v dig >/dev/null 2>&1; then
    dig @127.0.0.1 "$domain" A +time=3 +tries=1 +short 2>/dev/null | grep -qE '^[0-9]+\.' || return 1
  fi
  getent ahostsv4 "$domain" >/dev/null 2>&1
}

install_smartdns_pkg() {
  if command -v smartdns >/dev/null 2>&1; then
    return 0
  fi
  log "安装 SmartDNS..."
  if ! getent ahostsv4 deb.debian.org >/dev/null 2>&1; then
    {
      echo "options timeout:2 attempts:1"
      echo "nameserver $(get_fallback_dns | head -n1)"
      echo "nameserver 8.8.8.8"
      echo "nameserver 1.1.1.1"
    } | atomic_write_resolv || die "写入临时 DNS 失败"
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -o Acquire::ForceIPv4=true
  apt-get install -y -o Acquire::ForceIPv4=true smartdns
  command -v smartdns >/dev/null 2>&1 || die "SmartDNS 安装失败"
}

write_smartdns_doh_conf() {
  local upstreams="$1"
  local tmp_conf="/etc/smartdns/smartdns.conf.tmp.$$"
  local url
  mkdir -p /etc/smartdns
  cat << 'EOF' > "$tmp_conf"
# =================================================================
# SmartDNS 极速缓存优化配置 (与 dnstool DoH 模式一致)
# =================================================================
bind 127.0.0.1:53
max-query-limit 2048
cache-size 16384
cache-persist no
prefetch-domain yes
serve-expired yes
serve-expired-ttl 86400
serve-expired-reply-ttl 1
speed-check-mode none
response-mode fastest-response
force-AAAA-SOA yes
log-level error
EOF
  for url in $upstreams; do
    echo "server-https ${url}" >> "$tmp_conf"
  done
  mv -f "$tmp_conf" /etc/smartdns/smartdns.conf

  mkdir -p /etc/systemd/system/smartdns.service.d
  cat << 'EOF' > /etc/systemd/system/smartdns.service.d/override.conf
[Unit]
StartLimitIntervalSec=60
StartLimitBurst=20

[Service]
Restart=always
RestartSec=1
EOF
}

setup_dns() {
  if [ "${SKIP_DNS:-0}" = "1" ]; then
    warn "已跳过加密 DNS (SKIP_DNS=1)"
    return
  fi
  log "[5/6] 配置加密 DNS (DoH + SmartDNS)..."

  local upstreams mode_desc fb_ip
  if [ "$REGION" = "cn" ]; then
    # 对齐 dnstool 菜单 2-1
    upstreams="https://223.5.5.5/dns-query https://1.12.12.12/dns-query https://223.6.6.6/dns-query https://120.53.53.53/dns-query"
    mode_desc="国内加密 DNS (DoH + SmartDNS 缓存)"
  else
    # 对齐 dnstool 菜单 1-1
    upstreams="https://1.1.1.1/dns-query https://1.0.0.1/dns-query"
    mode_desc="国外加密 DNS (DoH + SmartDNS 缓存)"
  fi

  backup_original_dns
  unlock_dns_files
  install_smartdns_pkg

  if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    ignore_err systemctl disable --now systemd-resolved
  elif systemctl is-enabled --quiet systemd-resolved 2>/dev/null; then
    ignore_err systemctl disable systemd-resolved
  fi

  check_port_53_ok || die "53 端口仍被其它进程占用，无法启动 SmartDNS"

  write_smartdns_doh_conf "$upstreams"
  systemctl daemon-reload
  systemctl enable smartdns >/dev/null
  systemctl restart smartdns
  systemctl is-active --quiet smartdns || {
    journalctl -u smartdns -n 20 --no-pager || true
    die "SmartDNS 启动失败"
  }

  {
    echo "nameserver 127.0.0.1"
    while IFS= read -r fb_ip; do
      [ -n "$fb_ip" ] && echo "nameserver ${fb_ip}"
    done < <(get_fallback_dns | head -n 2)
  } | atomic_write_resolv || die "写入 /etc/resolv.conf 失败"

  if verify_dns_local; then
    ok "${mode_desc} 已生效"
  else
    warn "SmartDNS 已启动，但首次解析抽检未通过，请稍后复查"
  fi
  lock_dns_files
}

# 容器共享宿主机内核，无法自行更换；仅 KVM/QEMU 等完整虚拟机或物理机适合装 Xanmod
# 返回 0 = 应跳过（并向 stdout 打印原因）；返回 1 = 可以安装
detect_xanmod_skip_reason() {
  local virt=""

  if [ "${SKIP_XANMOD:-0}" = "1" ]; then
    echo "SKIP_XANMOD=1"
    return 0
  fi
  if [ "${FORCE_XANMOD:-0}" = "1" ]; then
    return 1
  fi

  if command -v systemd-detect-virt >/dev/null 2>&1; then
    if systemd-detect-virt --quiet --container 2>/dev/null; then
      virt="$(systemd-detect-virt 2>/dev/null || echo container)"
      echo "容器环境 (${virt})，与宿主机共享内核"
      return 0
    fi
  fi

  if [ -f /.dockerenv ]; then
    echo "Docker 容器，无法更换独立内核"
    return 0
  fi

  if tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -qE '^container=(lxc|podman|docker)'; then
    virt="$(tr '\0' '\n' < /proc/1/environ | sed -n 's/^container=//p' | head -n1)"
    echo "容器环境 (${virt})，与宿主机共享内核"
    return 0
  fi

  if [ -d /dev/lxd ] || [ -f /dev/.lxc-boot-id ]; then
    echo "LXC/LXD 容器，与宿主机共享内核"
    return 0
  fi

  # OpenVZ / Virtuozzo
  if [ -d /proc/vz ] && [ -f /proc/user_beancounters ]; then
    echo "OpenVZ/Virtuozzo 容器，无法更换独立内核"
    return 0
  fi

  return 1
}

install_xanmod() {
  local skip_reason=""
  if skip_reason="$(detect_xanmod_skip_reason)"; then
    warn "已跳过 Xanmod：${skip_reason}"
    return 1
  fi

  log "[6/6] 从 GitHub Releases 安装 Xanmod (linux-xanmod-x64v3)..."

  if uname -r | grep -qi xanmod; then
    ok "当前内核已是 Xanmod ($(uname -r))，跳过安装"
    return 1
  fi

  # amd64 x64v3 需要较新 CPU；无法检测时仍尝试安装
  if [ -r /proc/cpuinfo ] && ! grep -qw avx2 /proc/cpuinfo; then
    warn "CPU 可能不支持 x64v3 (缺 AVX2)，跳过 Xanmod；可用 FORCE_XANMOD=1 强制尝试"
    return 1
  fi

  local work version_url tarball_url version tarball
  work="$(mktemp -d /tmp/xanmod-init.XXXXXX)"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  version_url="$(resolve_url "${REPO_RELEASE}/VERSION")"
  if ! download "$version_url" "$work/VERSION" 2>/dev/null; then
    rm -rf "$work"
    trap - EXIT
    die "无法获取 Xanmod VERSION。请先在仓库跑通 sync-xanmod Actions 生成 Release。"
  fi
  version="$(tr -d '[:space:]' < "$work/VERSION")"
  if [ -z "$version" ]; then
    rm -rf "$work"
    trap - EXIT
    die "VERSION 文件为空"
  fi

  tarball="xanmod-x64v3-${version}.tar.gz"
  tarball_url="$(resolve_url "${REPO_RELEASE}/${tarball}")"
  download "$tarball_url" "$work/$tarball"

  mkdir -p "$work/pkg"
  tar -xzf "$work/$tarball" -C "$work/pkg"
  shopt -s nullglob
  local debs=( "$work"/pkg/*.deb )
  shopt -u nullglob
  if [ "${#debs[@]}" -eq 0 ]; then
    rm -rf "$work"
    trap - EXIT
    die "Release 包内未找到 .deb 文件"
  fi

  export DEBIAN_FRONTEND=noninteractive
  dpkg -i "${debs[@]}" || apt-get install -y -f
  ok "Xanmod 包已安装 (version=$version)"
  rm -rf "$work"
  trap - EXIT
  return 0
}

print_summary() {
  echo
  echo -e "${GREEN}================== init 完成 ==================${RESET}"
  echo "  地区判定     : ${REGION}"
  echo "  拥塞控制     : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo n/a) + $(sysctl -n net.core.default_qdisc 2>/dev/null || echo n/a)"
  echo "  时区         : $(timedatectl show -p Timezone --value 2>/dev/null || echo Asia/Shanghai)"
  echo "  IPv4 优先    : $(grep -E '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96' /etc/gai.conf 2>/dev/null | awk '{print $3}' || echo n/a)"
  echo "  当前内核     : $(uname -r)"
  echo -e "${GREEN}===============================================${RESET}"
}

maybe_reboot() {
  local need_reboot="${1:-0}"
  if [ "$need_reboot" != "1" ]; then
    return
  fi
  if [ "${SKIP_REBOOT:-0}" = "1" ]; then
    warn "已安装 Xanmod，但 SKIP_REBOOT=1，请稍后手动 reboot"
    return
  fi
  log "5 秒后重启以启用新内核... (Ctrl+C 可取消)"
  sleep 5
  reboot
}

main() {
  need_root
  need_debian
  ensure_curl
  detect_region

  # 国内默认启用 gh-proxy；海外保持空（可用环境变量覆盖）
  if [ "$REGION" = "cn" ] && [ -z "${GITHUB_PROXY+x}" ]; then
    GITHUB_PROXY="$GH_PROXY_DEFAULT"
  elif [ "$REGION" = "overseas" ] && [ -z "${GITHUB_PROXY+x}" ]; then
    GITHUB_PROXY=""
  fi
  export GITHUB_PROXY

  enable_bbr
  set_timezone_shanghai
  set_ipv4_prefer
  install_packages
  setup_dns

  local reboot_needed=0
  if install_xanmod; then
    reboot_needed=1
  fi

  print_summary
  maybe_reboot "$reboot_needed"
}

main "$@"
