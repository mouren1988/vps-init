#!/usr/bin/env bash
# Gamebox 隧道：面板机 xrayserver / 国内机 xrayclient 一键部署
# 二进制：/usr/sbin/xray
# 配置：  /etc/xrayserver.json  或  /etc/xrayclient.json
# 仓库：  https://github.com/XTLS/Xray-core
#
# 用法：
#   bash install-xray.sh                 # 交互菜单
#   bash install-xray.sh server [面板公网IP]
#   bash install-xray.sh client <面板公网IP>
#   bash install-xray.sh uninstall
#
# 可选环境变量：
#   XRAY_VERSION=v25.12.8                    # 固定版本，默认拉 latest
#   GITHUB_PROXY=https://v4.gh-proxy.org/    # 下载加速前缀（默认已开；GITHUB_PROXY= 可关闭）
#   XRAY_SKIP_START=1                        # 只装不启动

set -euo pipefail

ROLE="${1:-}"
PANEL_IP="${2:-}"

# 国内机通常直连 GitHub 失败；默认走 gh-proxy。海外可：GITHUB_PROXY= bash install-xray.sh ...
# 使用 ${VAR-default}：未设置时用默认；显式 GITHUB_PROXY= 表示关闭代理
GITHUB_PROXY="${GITHUB_PROXY-https://v4.gh-proxy.org/}"

BIN="/usr/sbin/xray"
UNIT="/etc/systemd/system/xray.service"
SERVER_CFG="/etc/xrayserver.json"
CLIENT_CFG="/etc/xrayclient.json"

# 与现网一致的 REALITY / UUID（换密钥可自行改 JSON 后 systemctl restart xray）
UUID="254fbe8c-3d97-40bd-bddf-21be248ead42"
SHORT_ID="21be248ead42"
PRIVATE_KEY="4El63s4U_aibmAF0nFJeQn_l1kvScCbmw2UuwbKeAmc"
PUBLIC_KEY="y2wfa3BnspvI30PuTaXEnrVHsa5BcpzftTN14Kjrtnw"
SNI="deb.debian.org"
LISTEN_VLESS=465
PORT_SUB=1688
PORT_API=1699

red() { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
info() { printf '\033[36m==>\033[0m %s\n' "$*"; }

need_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    red "请用 root 运行：sudo bash $0 ..."
    exit 1
  fi
}

detect_asset() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64) echo "Xray-linux-64.zip" ;;
    aarch64|arm64) echo "Xray-linux-arm64-v8a.zip" ;;
    armv7l|armhf) echo "Xray-linux-arm32-v7a.zip" ;;
    *)
      red "不支持的架构: $arch"
      exit 1
      ;;
  esac
}

github_url() {
  local path="$1"
  local proxy="${GITHUB_PROXY:-}"
  if [[ -n "$proxy" ]]; then
    proxy="${proxy%/}/"
    # 支持 https://xxx/ 或 https://xxx/https:// 两种习惯
    if [[ "$proxy" == *://github.com/* ]] || [[ "$proxy" == *github.com/* ]]; then
      echo "${proxy}${path#https://}"
    else
      echo "${proxy}${path}"
    fi
  else
    echo "$path"
  fi
}

download() {
  local url="$1" out="$2"
  info "下载: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$out" "$url"
  else
    red "需要 curl 或 wget"
    exit 1
  fi
}

resolve_version_tag() {
  if [[ -n "${XRAY_VERSION:-}" ]]; then
    echo "$XRAY_VERSION"
    return
  fi
  local api tmp tag
  api="$(github_url "https://api.github.com/repos/XTLS/Xray-core/releases/latest")"
  tmp="$(mktemp)"
  if ! curl -fsSL --retry 2 "$api" -o "$tmp" 2>/dev/null; then
    # API 失败时退回一个已知较新版本，可被 XRAY_VERSION 覆盖
    echo "v25.8.3"
    rm -f "$tmp"
    return
  fi
  tag="$(grep -oE '"tag_name":[[:space:]]*"[^"]+"' "$tmp" | head -n1 | cut -d'"' -f4 || true)"
  rm -f "$tmp"
  if [[ -z "$tag" ]]; then
    echo "v25.8.3"
  else
    echo "$tag"
  fi
}

install_binary() {
  local asset tag ver url tmpdir zip
  asset="$(detect_asset)"
  tag="$(resolve_version_tag)"
  ver="${tag#v}"
  info "安装 Xray ${tag} (${asset})"
  url="$(github_url "https://github.com/XTLS/Xray-core/releases/download/${tag}/${asset}")"
  tmpdir="$(mktemp -d)"
  zip="${tmpdir}/${asset}"
  download "$url" "$zip"
  command -v unzip >/dev/null 2>&1 || {
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y unzip
    elif command -v yum >/dev/null 2>&1; then
      yum install -y unzip
    else
      red "请先安装 unzip"
      exit 1
    fi
  }
  unzip -o -q "$zip" -d "$tmpdir"
  if [[ ! -f "${tmpdir}/xray" ]]; then
    red "压缩包内未找到 xray 二进制"
    exit 1
  fi
  install -m 755 "${tmpdir}/xray" "$BIN"
  rm -rf "$tmpdir"
  "$BIN" version || true
  green "已安装: $BIN"
}

write_server_json() {
  cat >"$SERVER_CFG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-in",
      "listen": "0.0.0.0",
      "port": ${LISTEN_VLESS},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision",
            "email": "cn-tunnel"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${SNI}:443",
          "xver": 0,
          "serverNames": ["${SNI}"],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": ["${SHORT_ID}"]
        }
      },
      "sniffing": {
        "enabled": false
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    }
  ]
}
EOF
  chmod 644 "$SERVER_CFG"
  green "已写入 $SERVER_CFG"
}

write_client_json() {
  local ip="$1"
  cat >"$CLIENT_CFG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "web",
      "protocol": "tunnel",
      "listen": "0.0.0.0",
      "port": "${PORT_SUB},${PORT_API}",
      "settings": {
        "Network": "tcp",
        "portMap": {
          "${PORT_SUB}": "127.0.0.1:${PORT_SUB}",
          "${PORT_API}": "127.0.0.1:${PORT_API}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "tag": "add-pp",
      "protocol": "freedom",
      "settings": {
        "proxyProtocol": 2
      },
      "proxySettings": {
        "tag": "vless-out"
      }
    },
    {
      "tag": "vless-out",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${ip}",
            "port": ${LISTEN_VLESS},
            "users": [
              {
                "id": "${UUID}",
                "encryption": "none",
                "flow": "xtls-rprx-vision"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "fingerprint": "chrome",
          "serverName": "${SNI}",
          "password": "${PUBLIC_KEY}",
          "shortId": "${SHORT_ID}"
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "inboundTag": ["web"],
        "outboundTag": "add-pp"
      }
    ]
  }
}
EOF
  chmod 644 "$CLIENT_CFG"
  green "已写入 $CLIENT_CFG （面板 ${ip}:${LISTEN_VLESS}）"
}

write_client_json_dokodemo() {
  local ip="$1"
  cat >"$CLIENT_CFG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "sub-in",
      "listen": "0.0.0.0",
      "port": ${PORT_SUB},
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1",
        "port": ${PORT_SUB},
        "network": "tcp"
      }
    },
    {
      "tag": "api-in",
      "listen": "0.0.0.0",
      "port": ${PORT_API},
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1",
        "port": ${PORT_API},
        "network": "tcp"
      }
    }
  ],
  "outbounds": [
    {
      "tag": "add-pp",
      "protocol": "freedom",
      "settings": {
        "proxyProtocol": 2
      },
      "proxySettings": {
        "tag": "vless-out"
      }
    },
    {
      "tag": "vless-out",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${ip}",
            "port": ${LISTEN_VLESS},
            "users": [
              {
                "id": "${UUID}",
                "encryption": "none",
                "flow": "xtls-rprx-vision"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "fingerprint": "chrome",
          "serverName": "${SNI}",
          "password": "${PUBLIC_KEY}",
          "shortId": "${SHORT_ID}"
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "inboundTag": ["sub-in", "api-in"],
        "outboundTag": "add-pp"
      }
    ]
  }
}
EOF
  chmod 644 "$CLIENT_CFG"
  green "已写入 dokodemo 版 $CLIENT_CFG"
}

write_unit() {
  local cfg="$1"
  local desc="Xray Service"
  case "$cfg" in
    "$SERVER_CFG") desc="Xray Server (VLESS REALITY)" ;;
    "$CLIENT_CFG") desc="Xray Client (tunnel to panel)" ;;
  esac
  cat >"$UNIT" <<EOF
[Unit]
Description=${desc}
Documentation=https://github.com/XTLS/Xray-core
After=network-online.target
Wants=network-online.target
# 关闭短时间重启次数限制，避免连崩后被 systemd 永久停掉
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=${BIN} run -c ${cfg}
Restart=always
RestartSec=5
LimitNOFILE=51200
# 崩溃时把内核 core dump 关掉噪音（可选）
# LimitCORE=0

[Install]
WantedBy=multi-user.target
EOF
  green "已写入 $UNIT -> ${cfg}"
}

open_firewall() {
  local ports=("$@")
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi active; then
    for p in "${ports[@]}"; do ufw allow "${p}/tcp" || true; done
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    for p in "${ports[@]}"; do
      firewall-cmd --permanent --add-port="${p}/tcp" || true
    done
    firewall-cmd --reload || true
  fi
}

start_service() {
  local cfg="$1"
  "$BIN" run -test -c "$cfg"
  systemctl daemon-reload
  systemctl enable xray
  if [[ "${XRAY_SKIP_START:-0}" == "1" ]]; then
    info "已跳过启动（XRAY_SKIP_START=1）"
    return
  fi
  systemctl restart xray
  sleep 1
  systemctl --no-pager --full status xray || true
}

cmd_uninstall() {
  need_root
  echo "将完全删除本脚本安装的内容："
  echo "  服务单元  $UNIT"
  echo "  二进制    $BIN"
  echo "  面板配置  $SERVER_CFG"
  echo "  国内配置  $CLIENT_CFG"
  echo "  （并停止、取消开机自启）"
  local confirm=""
  read -r -p "确认完全卸载? [y/N]: " confirm || true
  case "${confirm}" in
    y|Y|yes|YES) ;;
    *)
      info "已取消卸载"
      exit 0
      ;;
  esac

  systemctl stop xray 2>/dev/null || true
  systemctl disable xray 2>/dev/null || true
  rm -f "$UNIT" "$BIN" "$SERVER_CFG" "$CLIENT_CFG"
  systemctl daemon-reload
  systemctl reset-failed xray 2>/dev/null || true
  green "已完全卸载：服务、开机自启、二进制与配置均已移除。"
}

usage() {
  cat <<EOF
用法:
  bash install-xray.sh                          # 交互菜单（推荐）
  bash install-xray.sh server [面板公网IP]      # 面板机
  bash install-xray.sh client <面板公网IP>      # 国内机（必填面板 IP）
  bash install-xray.sh client-dokodemo <面板IP> # tunnel 不支持时用
  bash install-xray.sh uninstall

环境变量:
  XRAY_VERSION=v25.8.3
  GITHUB_PROXY=https://v4.gh-proxy.org/   # 默认已启用；GITHUB_PROXY= 关闭
  XRAY_SKIP_START=1
EOF
}

ask_panel_ip() {
  local default_ip="${1:-}"
  local input=""
  if [[ -n "$default_ip" ]]; then
    read -r -p "面板机公网 IP [${default_ip}]: " input || true
    PANEL_IP="${input:-$default_ip}"
  else
    while true; do
      read -r -p "请输入面板机公网 IP: " input || true
      if [[ -n "${input// /}" ]]; then
        PANEL_IP="${input// /}"
        break
      fi
      red "面板 IP 不能为空"
    done
  fi
}

show_menu() {
  echo
  echo "========================================"
  echo "  Gamebox Xray 一键部署"
  echo "  二进制: ${BIN}"
  echo "========================================"
  echo "  1) 安装面板机 (xrayserver)  — 听 ${LISTEN_VLESS}"
  echo "  2) 安装国内机 (xrayclient)  — 听 ${PORT_SUB}/${PORT_API}"
  echo "  3) 安装国内机 dokodemo 备用"
  echo "  4) 完全卸载（服务+二进制+配置）"
  echo "  0) 退出"
  echo "========================================"
  local choice=""
  while true; do
    read -r -p "请选择 [0-4]: " choice || true
    case "$choice" in
      1)
        ROLE="server"
        echo "（可选）填面板公网 IP，仅用于装完后打印国内机安装命令；不影响本机 server 安装。"
        read -r -p "面板公网 IP（直接回车跳过）: " PANEL_IP || true
        break
        ;;
      2)
        ROLE="client"
        ask_panel_ip "${PANEL_IP:-}"
        break
        ;;
      3)
        ROLE="client-dokodemo"
        ask_panel_ip "${PANEL_IP:-}"
        break
        ;;
      4)
        ROLE="uninstall"
        break
        ;;
      0)
        echo "已取消"
        exit 0
        ;;
      *)
        red "无效选项，请输入 0-4"
        ;;
    esac
  done
  echo
}

main() {
  if [[ -z "$ROLE" ]]; then
    show_menu
  fi

  case "$ROLE" in
    server)
      need_root
      install_binary
      write_server_json
      write_unit "$SERVER_CFG"
      open_firewall "$LISTEN_VLESS"
      start_service "$SERVER_CFG"
      echo
      green "面板机部署完成。"
      echo "请放行安全组 TCP ${LISTEN_VLESS}"
      echo "本机检查: ss -lntp | grep ${LISTEN_VLESS}"
      if [[ -n "$PANEL_IP" ]]; then
        echo "国内机安装命令:"
        echo "  bash install-xray.sh client ${PANEL_IP}"
      fi
      ;;
    client)
      need_root
      if [[ -z "$PANEL_IP" ]]; then
        red "client 模式必须指定面板公网 IP"
        usage
        exit 1
      fi
      install_binary
      write_client_json "$PANEL_IP"
      if ! "$BIN" run -test -c "$CLIENT_CFG" 2>/tmp/xray-test.err; then
        if grep -qiE 'tunnel|unknown protocol|unknown config' /tmp/xray-test.err 2>/dev/null; then
          red "当前 Xray 可能不支持 tunnel，自动改用 dokodemo"
          write_client_json_dokodemo "$PANEL_IP"
        else
          cat /tmp/xray-test.err || true
          exit 1
        fi
      fi
      write_unit "$CLIENT_CFG"
      open_firewall "$PORT_SUB" "$PORT_API"
      start_service "$CLIENT_CFG"
      echo
      green "国内机部署完成。"
      echo "请放行安全组 TCP ${PORT_SUB} ${PORT_API}"
      echo "DNS: wegame.com.sub / wegame.com.api → 本机公网 IP"
      echo "本机检查: ss -lntp | grep -E '${PORT_SUB}|${PORT_API}'"
      echo "本机握手: curl -vk --resolve wegame.com.sub.aicn.plus:${PORT_SUB}:127.0.0.1 https://wegame.com.sub.aicn.plus:${PORT_SUB}/"
      ;;
    client-dokodemo)
      need_root
      if [[ -z "$PANEL_IP" ]]; then
        red "必须指定面板公网 IP"
        exit 1
      fi
      install_binary
      write_client_json_dokodemo "$PANEL_IP"
      write_unit "$CLIENT_CFG"
      open_firewall "$PORT_SUB" "$PORT_API"
      start_service "$CLIENT_CFG"
      green "国内机（dokodemo）部署完成。"
      ;;
    uninstall)
      cmd_uninstall
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main
