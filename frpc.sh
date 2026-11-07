#!/usr/bin/env bash
# FRPC Linux installer / manager
# Style follows the user's V2node installer:
#   bash frpc.sh [version]
#   frpc                     management menu
#   frpc start|stop|restart|status|enable|disable|log|update|install|uninstall|version
# First install silently creates the user's original default frpc.toml.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_VERSION="1.1.0"
readonly REPO="fatedier/frp"
readonly INSTALL_DIR="/usr/local/lib/frp"
readonly BIN="${INSTALL_DIR}/frpc"
readonly INSTALLER="${INSTALL_DIR}/frpc-installer.sh"
readonly FRPC_COMMAND="/usr/local/bin/frpc"
readonly CONFIG_DIR="/etc/frp"
readonly CONFIG="${CONFIG_DIR}/frpc.toml"
readonly SYSTEMD_UNIT="/etc/systemd/system/frpc.service"
readonly OPENRC_SERVICE="/etc/init.d/frpc"
readonly BACKUP_DIR="/var/backups/frpc"

# Third-party GitHub proxy prefixes. The script falls through to the next
# mirror on metadata/download/hash failure and never installs an unverified file.
MIRRORS=(
  "https://gh-proxy.org/"
  "https://ghfast.top/"
  "https://gh-proxy.com/"
)

STAGE=""
OS_FAMILY=""
SERVICE_MANAGER=""
ARCH=""
REQUESTED_VERSION=""
RELEASE_TAG=""
VERSION_NUMBER=""
ASSET_NAME=""
EXPECTED_SHA=""

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
blue='\033[0;34m'
plain='\033[0m'

log()  { echo -e "${blue}[FRPC]${plain} $*"; }
ok()   { echo -e "${green}[成功]${plain} $*"; }
warn() { echo -e "${yellow}[提示]${plain} $*"; }
err()  { echo -e "${red}[错误]${plain} $*" >&2; }
die()  { err "$*"; exit 1; }

# Resolve the current installer path before changing directories.
SCRIPT_SOURCE="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"

cleanup() {
  if [[ -n "${STAGE:-}" && -d "$STAGE" ]]; then
    rm -rf -- "$STAGE"
  fi
  return 0
}
trap cleanup EXIT

usage() {
  cat <<USAGE
FRPC 客户端安装脚本 v${SCRIPT_VERSION}

用法：
  bash frpc.sh                 安装或升级到 FRP 最新稳定版
  bash frpc.sh 0.72.0          安装或升级到指定版本
  bash frpc.sh --help          显示帮助

首次安装默认配置（无需交互输入）：
  FRPS：frp.aicn.plus:5443
  Token：使用你原脚本提供的默认 Token
  SSH：127.0.0.1:22 -> 服务端 60022

安装后管理命令：
  frpc                       显示管理菜单
  frpc start|stop|restart   服务控制
  frpc status                查看状态
  frpc enable|disable        设置/取消开机自启
  frpc log                   查看实时日志
  frpc update [版本号]       更新到最新版或指定版本
  frpc install [版本号]      安装/重新安装
  frpc config                编辑配置
  frpc verify                校验配置
  frpc version               查看版本
  frpc uninstall             卸载

升级不会覆盖已有的 ${CONFIG}。
USAGE
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "必须使用 root 用户运行：sudo bash frpc.sh"
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    REQUESTED_VERSION=""
    return 0
  fi
  case "$1" in
    -h|--help)
      [[ $# -eq 1 ]] || die "--help 不接受其他参数。"
      usage
      exit 0
      ;;
    --*) die "未知参数：$1（使用 --help 查看用法）" ;;
    *)
      [[ $# -eq 1 ]] || die "只允许指定一个版本号，例如：bash frpc.sh 0.72.0"
      REQUESTED_VERSION="$1"
      [[ "$REQUESTED_VERSION" =~ ^v?[0-9][0-9A-Za-z.+_-]*$ ]] || die "版本号格式不正确：$REQUESTED_VERSION"
      ;;
  esac
}

require_supported_os() {
  [[ -r /etc/os-release ]] || die "未找到 /etc/os-release，无法识别 Linux 发行版。"
  # shellcheck disable=SC1091
  . /etc/os-release
  local id="${ID:-}" like="${ID_LIKE:-}"
  case "$id" in
    alpine) OS_FAMILY="alpine" ;;
    debian|ubuntu|linuxmint|kali) OS_FAMILY="debian" ;;
    rhel|centos|rocky|almalinux|ol|fedora|amzn) OS_FAMILY="rhel" ;;
    arch|manjaro) OS_FAMILY="arch" ;;
    *)
      case " $like " in
        *" alpine "*) OS_FAMILY="alpine" ;;
        *" debian "*|*" ubuntu "*) OS_FAMILY="debian" ;;
        *" rhel "*|*" fedora "*|*" centos "*) OS_FAMILY="rhel" ;;
        *" arch "*) OS_FAMILY="arch" ;;
        *) die "暂不支持该发行版：${PRETTY_NAME:-$id}。支持 Debian/Ubuntu、RHEL 系、Alpine、Arch。" ;;
      esac
      ;;
  esac
  log "系统类型：${PRETTY_NAME:-$OS_FAMILY}"
}

install_dependencies() {
  local required=(curl jq tar gzip sha256sum awk install readlink)
  local missing=() cmd
  for cmd in "${required[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0

  log "正在安装必要依赖：${missing[*]}"
  case "$OS_FAMILY" in
    debian)
      command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。"
      apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        curl ca-certificates jq tar gzip coreutils
      ;;
    alpine)
      command -v apk >/dev/null 2>&1 || die "未找到 apk。"
      apk add --no-cache curl ca-certificates jq tar gzip coreutils
      ;;
    rhel)
      if command -v dnf >/dev/null 2>&1; then
        # jq may be provided by EPEL on some RHEL-compatible systems.
        dnf install -y epel-release >/dev/null 2>&1 || true
        dnf install -y curl ca-certificates jq tar gzip coreutils
      elif command -v yum >/dev/null 2>&1; then
        yum install -y epel-release >/dev/null 2>&1 || true
        yum install -y curl ca-certificates jq tar gzip coreutils
      else
        die "未找到 dnf 或 yum。"
      fi
      ;;
    arch)
      command -v pacman >/dev/null 2>&1 || die "未找到 pacman。"
      pacman -Sy --needed --noconfirm curl ca-certificates jq tar gzip coreutils
      ;;
  esac

  for cmd in "${required[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || die "依赖安装后仍缺少命令：$cmd"
  done
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    armv7l|armv7*|armv8l) ARCH="arm_hf" ;;
    armv6l|arm) ARCH="arm" ;;
    i386|i486|i586|i686) ARCH="386" ;;
    loongarch64|loong64) ARCH="loong64" ;;
    s390x) ARCH="s390x" ;;
    riscv64) ARCH="riscv64" ;;
    mips) ARCH="mips" ;;
    mipsel|mipsle) ARCH="mipsle" ;;
    mips64) ARCH="mips64" ;;
    mips64el|mips64le) ARCH="mips64le" ;;
    *) die "暂不支持的 CPU 架构：$machine。为避免下载错误架构，不会回退到 amd64。" ;;
  esac
  log "CPU 架构：${machine} -> linux_${ARCH}"
}

detect_service_manager() {
  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    SERVICE_MANAGER="systemd"
  elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
    SERVICE_MANAGER="openrc"
  else
    die "未检测到正在运行的 systemd 或 OpenRC，无法保证开机自启。"
  fi
  log "服务管理方式：${SERVICE_MANAGER}"
}

create_stage() {
  STAGE="$(mktemp -d /tmp/frpc-install.XXXXXX)" || die "无法创建临时目录。"
  chmod 700 "$STAGE"
}

validate_port() {
  local label="$1" value="$2"
  [[ "$value" =~ ^[0-9]{1,5}$ ]] || die "$label 必须是 1-65535 的数字。"
  (( 10#$value >= 1 && 10#$value <= 65535 )) || die "$label 必须在 1-65535 范围内。"
}

toml_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "$value"
}

create_default_config() {
  if [[ -e "$CONFIG" ]]; then
    [[ -s "$CONFIG" ]] || die "配置文件存在但内容为空：$CONFIG。为避免覆盖，请先检查或删除该空文件。"
    chmod 600 "$CONFIG"
    log "检测到已有配置，保留原配置：$CONFIG"
    return 0
  fi

  # Defaults are intentionally identical to the user's original frpc.sh.
  local server_addr="frp.aicn.plus"
  local server_port="5443"
  local token="8lrnHG4y51ymzO7M"
  local proxy_name="customer-debian-ssh"
  local local_ip="127.0.0.1"
  local local_port="22"
  local remote_port="60022"

  validate_port "FRPS 端口" "$server_port"
  validate_port "本地服务端口" "$local_port"
  validate_port "远程映射端口" "$remote_port"
  install -d -m 0750 "$CONFIG_DIR"
  local temp_config="${CONFIG}.new.$$"
  umask 077
  {
    printf 'serverAddr = "%s"\n' "$(toml_escape "$server_addr")"
    printf 'serverPort = %s\n\n' "$((10#$server_port))"
    printf '[auth]\nmethod = "token"\ntoken = "%s"\n\n' "$(toml_escape "$token")"
    printf '[[proxies]]\nname = "%s"\ntype = "tcp"\nlocalIP = "%s"\nlocalPort = %s\nremotePort = %s\n' \
      "$(toml_escape "$proxy_name")" "$(toml_escape "$local_ip")" \
      "$((10#$local_port))" "$((10#$remote_port))"
  } > "$temp_config"
  chmod 600 "$temp_config"
  mv -f "$temp_config" "$CONFIG"
  ok "已自动创建默认配置：$CONFIG（没有交互询问）"
}

fetch_release_metadata() {
  local api_url="$1" output_file="$2"
  local mirror response tag version asset digest
  response="${STAGE}/release.json"

  for mirror in "${MIRRORS[@]}"; do
    log "通过镜像查询 FRP 发布信息：${mirror}"
    rm -f "$response"
    if ! curl -fsSL --connect-timeout 12 --max-time 60 --retry 1 \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "${mirror}${api_url}" -o "$response"; then
      warn "镜像暂时无法获取发布信息，尝试下一个。"
      continue
    fi
    if ! jq -e '.tag_name and (.assets | type == "array")' "$response" >/dev/null 2>&1; then
      warn "镜像返回的内容不是有效的 Release 数据，尝试下一个。"
      continue
    fi

    tag="$(jq -r '.tag_name' "$response")"
    [[ "$tag" =~ ^v?[0-9][0-9A-Za-z.+_-]*$ ]] || {
      warn "Release 版本号格式异常，尝试下一个镜像。"
      continue
    }
    version="${tag#v}"
    asset="frp_${version}_linux_${ARCH}.tar.gz"
    digest="$(jq -r --arg name "$asset" '.assets[]? | select(.name == $name) | (.digest // empty)' "$response" | head -n1)"
    digest="${digest#sha256:}"
    if [[ ! "$digest" =~ ^[A-Fa-f0-9]{64}$ ]]; then
      warn "该镜像没有返回此架构安装包的 SHA256，尝试下一个镜像。"
      continue
    fi

    RELEASE_TAG="$tag"
    VERSION_NUMBER="$version"
    ASSET_NAME="$asset"
    EXPECTED_SHA="${digest,,}"
    printf '%s\n%s\n%s\n' "$RELEASE_TAG" "$ASSET_NAME" "$EXPECTED_SHA" > "$output_file"
    return 0
  done
  return 1
}

download_and_verify() {
  local asset_url="$1" archive="${STAGE}/${ASSET_NAME}"
  local mirror actual
  for mirror in "${MIRRORS[@]}"; do
    rm -f "$archive"
    log "尝试下载 FRPC：${mirror}"
    if ! curl -fL --connect-timeout 15 --max-time 900 --retry 1 --retry-delay 2 \
      --progress-bar "${mirror}${asset_url}" -o "$archive"; then
      warn "下载失败，切换下一个镜像。"
      continue
    fi
    actual="$(sha256sum "$archive" | awk '{print $1}')"
    if [[ "${actual,,}" == "$EXPECTED_SHA" ]]; then
      ok "SHA256 校验通过：$actual"
      return 0
    fi
    warn "SHA256 不匹配（期望 $EXPECTED_SHA，实际 $actual），丢弃后切换镜像。"
  done
  rm -f "$archive"
  return 1
}

write_systemd_service() {
  cat > "$SYSTEMD_UNIT" <<'UNIT'
[Unit]
Description=FRP Client Service
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
WorkingDirectory=/etc/frp
User=root
Group=root
ExecStart=/usr/local/lib/frp/frpc -c /etc/frp/frpc.toml
Restart=always
RestartSec=5s
LimitNOFILE=1048576
KillSignal=SIGINT
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$SYSTEMD_UNIT"
  systemctl daemon-reload
  systemctl enable frpc
}

write_openrc_service() {
  cat > "$OPENRC_SERVICE" <<'UNIT'
#!/sbin/openrc-run
name="frpc"
description="FRP Client Service"
command="/usr/local/lib/frp/frpc"
command_args="-c /etc/frp/frpc.toml"
directory="/etc/frp"
command_background="yes"
command_user="root"
pidfile="/run/frpc.pid"
output_log="/var/log/frpc.log"
error_log="/var/log/frpc.log"

depend() {
    need net
}
UNIT
  chmod 755 "$OPENRC_SERVICE"
  rc-update add frpc default
}

write_manager_command() {
  install -d -m 0755 "$(dirname "$FRPC_COMMAND")"
  local temp_command="${FRPC_COMMAND}.new"
  cat > "$temp_command" <<'MANAGER_EOF'
#!/usr/bin/env bash
# FRPC command manager, following the V2node command style.
set -Eeuo pipefail

BIN="/usr/local/lib/frp/frpc"
INSTALLER="/usr/local/lib/frp/frpc-installer.sh"
CONFIG="/etc/frp/frpc.toml"
CONFIG_DIR="/etc/frp"
FRPC_COMMAND="/usr/local/bin/frpc"
SYSTEMD_UNIT="/etc/systemd/system/frpc.service"
OPENRC_SERVICE="/etc/init.d/frpc"
BACKUP_DIR="/var/backups/frpc"
OLD_MANAGER_ALIAS="/usr/local/bin/frpc-manage"
OLD_INTERNAL_MANAGER="/usr/local/lib/frp/frpc-manager"

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

manager_type() {
  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    echo systemd
  elif command -v rc-service >/dev/null 2>&1 && [[ -x "$OPENRC_SERVICE" ]]; then
    echo openrc
  else
    echo unknown
  fi
}

need_root() {
  [[ ${EUID} -eq 0 ]] || { echo -e "${red}请使用 root 用户运行此命令。${plain}" >&2; exit 1; }
}

MGR="$(manager_type)"
ACTION="${1:-menu}"

service_action() {
  local action="$1"
  case "$MGR" in
    systemd)
      case "$action" in
        status)
          if systemctl is-active --quiet frpc; then
            echo -e "${green}FRPC 正在运行${plain}"
          else
            echo -e "${yellow}FRPC 当前未运行${plain}"
          fi
          systemctl status frpc --no-pager || true
          ;;
        enable) systemctl enable frpc ;;
        disable) systemctl disable frpc ;;
        *) systemctl "$action" frpc ;;
      esac
      ;;
    openrc)
      case "$action" in
        enable) rc-update add frpc default ;;
        disable) rc-update del frpc default ;;
        status)
          if rc-service frpc status; then
            echo -e "${green}FRPC 正在运行${plain}"
          else
            echo -e "${yellow}FRPC 当前未运行${plain}"
            return 1
          fi
          ;;
        *) rc-service frpc "$action" ;;
      esac
      ;;
    *)
      echo -e "${red}未检测到 systemd/OpenRC 服务，请检查服务是否已安装。${plain}" >&2
      return 1
      ;;
  esac
}

show_help() {
  cat <<'HELP'
FRPC 客户端管理命令：
  frpc                     显示管理菜单
  frpc start                启动 FRPC
  frpc stop                 停止 FRPC
  frpc restart              重启 FRPC
  frpc status               查看 FRPC 状态
  frpc enable               设置开机自启
  frpc disable              取消开机自启
  frpc log                  查看实时日志
  frpc config               编辑配置文件
  frpc verify               校验配置文件
  frpc update               更新到最新版本
  frpc update x.x.x         更新到指定版本
  frpc install              安装/重新安装最新版
  frpc install x.x.x        安装/重新安装指定版本
  frpc version              查看 FRPC 版本
  frpc uninstall            卸载 FRPC
  frpc help                 显示帮助

配置文件：/etc/frp/frpc.toml
HELP
}

run_installer() {
  [[ -x "$INSTALLER" || -f "$INSTALLER" ]] || {
    echo -e "${red}未找到内置安装器：$INSTALLER。请重新运行 frpc.sh 安装脚本。${plain}" >&2
    exit 1
  }
  shift
  if [[ $# -gt 1 ]]; then
    echo "用法：frpc update [版本号]"
    exit 2
  fi
  if [[ $# -eq 1 ]]; then
    [[ "$1" =~ ^v?[0-9][0-9A-Za-z.+_-]*$ ]] || { echo "版本号格式不正确：$1" >&2; exit 2; }
    exec bash "$INSTALLER" "$1"
  else
    exec bash "$INSTALLER"
  fi
}

edit_config() {
  [[ -f "$CONFIG" ]] || { echo "配置文件不存在：$CONFIG" >&2; return 1; }
  local editor="${EDITOR:-}"
  if [[ -n "$editor" ]] && command -v "${editor%% *}" >/dev/null 2>&1; then
    # EDITOR may contain arguments, so intentionally allow shell-style splitting here.
    # shellcheck disable=SC2086
    $editor "$CONFIG"
  elif command -v nano >/dev/null 2>&1; then
    nano "$CONFIG"
  elif command -v vi >/dev/null 2>&1; then
    vi "$CONFIG"
  else
    echo "未找到 nano/vi，请直接编辑：$CONFIG"
    return 1
  fi
}

show_log() {
  case "$MGR" in
    systemd)
      command -v journalctl >/dev/null 2>&1 || { echo "未找到 journalctl。" >&2; exit 1; }
      journalctl -u frpc -f --no-pager
      ;;
    openrc)
      touch /var/log/frpc.log
      tail -n 100 -f /var/log/frpc.log
      ;;
    *) echo "未检测到服务管理器。" >&2; return 1 ;;
  esac
}

uninstall_frpc() {
  local answer="" remove_config=""
  read -r -p "确定要卸载 FRPC 客户端吗？[y/N]: " answer || true
  [[ "$answer" =~ ^[Yy]$ ]] || { echo "已取消卸载。"; return 0; }
  read -r -p "是否同时删除配置文件 $CONFIG_DIR？[y/N]: " remove_config || true

  case "$MGR" in
    systemd)
      systemctl disable --now frpc 2>/dev/null || true
      rm -f "$SYSTEMD_UNIT"
      systemctl daemon-reload || true
      ;;
    openrc)
      rc-service frpc stop 2>/dev/null || true
      rc-update del frpc default 2>/dev/null || true
      rm -f "$OPENRC_SERVICE" /run/frpc.pid
      ;;
    *) true ;;
  esac

  rm -f "$BIN" "$FRPC_COMMAND" "$INSTALLER" "$OLD_MANAGER_ALIAS" "$OLD_INTERNAL_MANAGER"
  rm -f /var/log/frpc.log
  rm -rf "$BACKUP_DIR"
  if [[ "$remove_config" =~ ^[Yy]$ ]]; then
    rm -rf "$CONFIG_DIR"
    echo -e "${green}FRPC、服务文件、配置和备份已卸载。${plain}"
  else
    echo -e "${green}FRPC 和服务文件已卸载；配置保留在 $CONFIG_DIR。${plain}"
  fi
  rmdir /usr/local/lib/frp 2>/dev/null || true
}

main_menu() {
  local choice=""
  while true; do
    clear 2>/dev/null || true
    echo "=========================================="
    echo "          FRPC 客户端管理脚本"
    echo "=========================================="
    echo "  1. 启动 FRPC"
    echo "  2. 停止 FRPC"
    echo "  3. 重启 FRPC"
    echo "  4. 查看运行状态"
    echo "  5. 设置开机自启"
    echo "  6. 取消开机自启"
    echo "  7. 查看实时日志"
    echo "  8. 编辑配置文件"
    echo "  9. 校验配置文件"
    echo " 10. 更新 FRPC（最新版）"
    echo " 11. 查看 FRPC 版本"
    echo " 12. 卸载 FRPC"
    echo "  0. 退出"
    echo "------------------------------------------"
    read -r -p "请输入选项 [0-12]: " choice || return 0
    case "$choice" in
      1) service_action start || true ;;
      2) service_action stop || true ;;
      3) service_action restart || true ;;
      4) service_action status || true ;;
      5) service_action enable && echo "已设置开机自启。" || true ;;
      6) service_action disable && echo "已取消开机自启。" || true ;;
      7) show_log || true ;;
      8) edit_config || true ;;
      9) "$BIN" verify -c "$CONFIG" || true ;;
      10) run_installer update ;;
      11) "$BIN" --version || true ;;
      12) uninstall_frpc; return 0 ;;
      0) return 0 ;;
      *) echo "无效选项，请重新输入。" ;;
    esac
    echo
    read -r -p "按回车键继续..." _ || return 0
  done
}

case "$ACTION" in
  start|stop|restart|status|enable|disable)
    need_root
    if [[ "$ACTION" == status && $# -gt 1 ]]; then
      exec "$BIN" "$@"
    fi
    service_action "$ACTION"
    ;;
  log)
    need_root
    show_log
    ;;
  config)
    need_root
    edit_config
    ;;
  verify)
    need_root
    if [[ $# -gt 1 ]]; then
      exec "$BIN" "$@"
    else
      "$BIN" verify -c "$CONFIG"
    fi
    ;;
  version)
    "$BIN" --version
    ;;
  update|install)
    need_root
    run_installer "$@"
    ;;
  uninstall)
    need_root
    uninstall_frpc
    ;;
  menu)
    need_root
    if [[ -t 0 ]]; then main_menu; else show_help; fi
    ;;
  help|-h|--help)
    show_help
    ;;
  *)
    # Forward native FRPC flags/subcommands to the actual FRPC executable.
    exec "$BIN" "$@"
    ;;
esac
MANAGER_EOF
  chmod 755 "$temp_command"
  mv -f "$temp_command" "$FRPC_COMMAND"
}

start_service() {
  case "$SERVICE_MANAGER" in
    systemd)
      systemctl restart frpc 2>/dev/null || systemctl start frpc
      sleep 2
      systemctl is-active --quiet frpc || return 1
      systemctl is-enabled --quiet frpc || return 1
      ;;
    openrc)
      rc-service frpc restart >/dev/null 2>&1 || rc-service frpc start
      sleep 2
      rc-service frpc status >/dev/null 2>&1 || return 1
      rc-update show default 2>/dev/null | grep -qE '(^|[[:space:]])frpc([[:space:]]|$)' || return 1
      ;;
  esac
}

save_installer() {
  if [[ "$(readlink -f -- "$SCRIPT_SOURCE" 2>/dev/null || printf '%s' "$SCRIPT_SOURCE")" == \
        "$(readlink -f -- "$INSTALLER" 2>/dev/null || printf '%s' "$INSTALLER")" ]]; then
    chmod 700 "$INSTALLER"
    return 0
  fi
  local temp_installer="${INSTALLER}.new"
  install -m 700 "$SCRIPT_SOURCE" "$temp_installer"
  mv -f "$temp_installer" "$INSTALLER"
}

main() {
  require_root
  require_supported_os
  install_dependencies
  detect_arch
  detect_service_manager
  create_stage

  local api_url metadata_file asset_url candidate archive_list member
  if [[ -n "$REQUESTED_VERSION" ]]; then
    local requested_tag="v${REQUESTED_VERSION#v}"
    api_url="https://api.github.com/repos/${REPO}/releases/tags/${requested_tag}"
  else
    api_url="https://api.github.com/repos/${REPO}/releases/latest"
  fi

  metadata_file="${STAGE}/metadata.txt"
  fetch_release_metadata "$api_url" "$metadata_file" || die "无法通过国内镜像获取 FRP 发布信息或 SHA256；没有安装未经校验的文件。"
  RELEASE_TAG="$(sed -n '1p' "$metadata_file")"
  ASSET_NAME="$(sed -n '2p' "$metadata_file")"
  EXPECTED_SHA="$(sed -n '3p' "$metadata_file")"
  VERSION_NUMBER="${RELEASE_TAG#v}"

  log "准备安装 FRP ${RELEASE_TAG}（linux_${ARCH}）"
  asset_url="https://github.com/${REPO}/releases/download/${RELEASE_TAG}/${ASSET_NAME}"
  download_and_verify "$asset_url" || die "所有 GitHub 镜像下载失败或 SHA256 校验未通过。旧程序和配置未被替换。"

  archive_list="${STAGE}/archive.list"
  tar -tzf "${STAGE}/${ASSET_NAME}" > "$archive_list" || die "下载文件不是有效的 tar.gz 压缩包。"
  while IFS= read -r member; do
    case "$member" in
      /*|../*|*/../*|*/..) die "压缩包包含不安全的路径：$member" ;;
    esac
  done < "$archive_list"
  tar -xzf "${STAGE}/${ASSET_NAME}" -C "$STAGE" --no-same-owner
  candidate="${STAGE}/frp_${VERSION_NUMBER}_linux_${ARCH}/frpc"
  [[ -s "$candidate" && -f "$candidate" ]] || die "压缩包中没有预期的 frpc 二进制文件。"
  chmod 755 "$candidate"
  "$candidate" --version >/dev/null 2>&1 || die "下载的 frpc 无法正常执行，停止安装。"

  # Config is created only after the downloaded binary has passed validation.
  create_default_config
  "$candidate" verify -c "$CONFIG" || die "FRPC 配置校验失败；未替换现有程序。请检查 $CONFIG。"

  # Save currently installed files to a temporary rollback area.
  local had_old_bin="no" had_old_command="no" had_old_unit="no" had_old_installer="no"
  local service_file="$SYSTEMD_UNIT"
  [[ "$SERVICE_MANAGER" == openrc ]] && service_file="$OPENRC_SERVICE"
  local old_bin="${STAGE}/frpc.previous"
  local old_command="${STAGE}/frpc.command.previous"
  local old_unit="${STAGE}/frpc.service.previous"
  local old_installer="${STAGE}/frpc.installer.previous"

  if [[ -x "$BIN" ]]; then cp -a "$BIN" "$old_bin"; had_old_bin="yes"; fi
  if [[ -e "$FRPC_COMMAND" || -L "$FRPC_COMMAND" ]]; then cp -a "$FRPC_COMMAND" "$old_command"; had_old_command="yes"; fi
  if [[ -f "$service_file" ]]; then cp -a "$service_file" "$old_unit"; had_old_unit="yes"; fi
  if [[ -f "$INSTALLER" ]]; then cp -a "$INSTALLER" "$old_installer"; had_old_installer="yes"; fi

  install -d -m 0755 "$INSTALL_DIR"
  install -m 755 "$candidate" "${BIN}.new"
  mv -f "${BIN}.new" "$BIN"

  local activation_ok="yes"
  if [[ "$SERVICE_MANAGER" == systemd ]]; then
    write_systemd_service || activation_ok="no"
  else
    write_openrc_service || activation_ok="no"
  fi
  if [[ "$activation_ok" == yes ]]; then
    write_manager_command || activation_ok="no"
  fi
  if [[ "$activation_ok" == yes ]]; then
    save_installer || activation_ok="no"
  fi
  if [[ "$activation_ok" == yes ]]; then
    start_service || activation_ok="no"
  fi

  if [[ "$activation_ok" != yes ]]; then
    err "服务配置或启动失败，正在回滚。"
    if [[ "$had_old_bin" == yes ]]; then cp -a "$old_bin" "$BIN"; else rm -f "$BIN"; fi
    if [[ "$had_old_command" == yes ]]; then cp -a "$old_command" "$FRPC_COMMAND"; else rm -f "$FRPC_COMMAND"; fi
    if [[ "$had_old_installer" == yes ]]; then cp -a "$old_installer" "$INSTALLER"; else rm -f "$INSTALLER"; fi
    if [[ "$had_old_unit" == yes ]]; then cp -a "$old_unit" "$service_file"; else rm -f "$service_file"; fi
    if [[ "$SERVICE_MANAGER" == systemd ]]; then
      systemctl daemon-reload || true
      if [[ "$had_old_unit" == yes ]]; then systemctl restart frpc || true; else systemctl disable frpc 2>/dev/null || true; fi
    else
      if [[ "$had_old_unit" == yes ]]; then rc-service frpc restart || true; else rc-update del frpc default 2>/dev/null || true; fi
    fi
    die "安装/升级失败，已尝试恢复旧程序；配置文件未删除。请查看服务日志。"
  fi

  # Remove obsolete command aliases from earlier drafts; there is no legacy command mode.
  rm -f /usr/local/bin/frpc-manage "${INSTALL_DIR}/frpc-manager"

  install -d -m 0755 "$BACKUP_DIR"
  if [[ "$had_old_bin" == yes ]]; then
    cp -a "$old_bin" "${BACKUP_DIR}/frpc.previous.$(date +%Y%m%d-%H%M%S)"
  fi

  ok "FRPC ${RELEASE_TAG} 安装/升级完成。"
  ok "服务已启动，并已设置开机自启（${SERVICE_MANAGER}）。"
  echo
  echo "管理命令："
  echo "  frpc                    显示管理菜单"
  echo "  frpc start              启动 FRPC"
  echo "  frpc status             查看运行状态"
  echo "  frpc log                查看实时日志"
  echo "  frpc config             编辑配置文件"
  echo "  frpc update             更新到最新版"
  echo "  frpc update x.x.x       更新指定版本"
  echo "  frpc uninstall          卸载 FRPC"
  echo
  echo "配置文件：${CONFIG}"
  echo "程序文件：${BIN}"
  echo "管理命令：${FRPC_COMMAND}"
}

parse_args "$@"
log "开始安装 FRPC 客户端（脚本版本 ${SCRIPT_VERSION}）"
main
