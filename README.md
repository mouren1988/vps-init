# vps-init

Debian VPS 初始化与运维小工具集。

---

# init（推荐一键）

新机一键完成：**BBR + 上海时区 + IPv4 优先 + 常用软件 + DoH/SmartDNS + Xanmod 内核**。

自动探测国内外：国内走 `gh-proxy.org` / `cdn.jsdmirror.com`，海外直连 GitHub；DNS 默认 **DoH + SmartDNS**（国内用阿里/腾讯，海外用 Cloudflare）。

### 一键执行

```bash
# 海外
bash <(curl -fsSL https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)

# 国内（任选其一）
bash <(curl -fsSL https://gh-proxy.org/https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)
bash <(curl -fsSL https://cdn.jsdmirror.com/gh/mouren1988/vps-init@main/init.sh)
```

新机若还没有 `curl`（无法直接 `curl | bash`），先装再跑，或改用 `wget`：

```bash
# 推荐：先装 curl 再执行（海外）
apt-get update && apt-get install -y curl && \
bash <(curl -fsSL https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)

# 或用 wget（海外）
bash <(wget -qO- https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)

# 国内 + 无 curl
apt-get update && apt-get install -y curl && \
bash <(curl -fsSL https://gh-proxy.org/https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)
```

> 脚本进入后也会检测并自动 `apt-get install curl`；但**拉取脚本本身**仍需要本机已有 `curl` 或 `wget` 之一。

### 可选环境变量

| 变量 | 说明 |
|------|------|
| `REGION=cn` / `REGION=overseas` | 强制地区，跳过自动探测 |
| `SKIP_REBOOT=1` | 装完 Xanmod 不自动重启 |
| `SKIP_XANMOD=1` | 跳过内核安装 |
| `FORCE_XANMOD=1` | 强制安装内核（忽略 LXC/Docker 等容器检测） |
| `SKIP_DNS=1` | 跳过加密 DNS |
| `GITHUB_PROXY=...` | 强制 GitHub 加速前缀；海外可设 `GITHUB_PROXY=` 关闭 |

> LXC / Docker / OpenVZ 等容器会**自动跳过** Xanmod（共享宿主机内核，换了也无法生效）。KVM 等完整虚拟机才会下载安装。

示例：

```bash
SKIP_REBOOT=1 bash <(curl -fsSL https://raw.githubusercontent.com/mouren1988/vps-init/main/init.sh)
```

### Xanmod 内核来源

内核包由 GitHub Actions（`.github/workflows/sync-xanmod.yml`）从官方 `deb.xanmod.org` 自动同步到 Release 标签 **`xanmod-x64v3`**，避免每台机器去官方源下密钥与大包。

- 触发：每周一自动 + Actions 页面手动 `workflow_dispatch`
- 首次使用前请在仓库 **Actions → Sync Xanmod Kernel to Release → Run workflow** 跑一遍，生成 Release 后再对新机执行 `init.sh`

> 目标包：`linux-xanmod-x64v3`（Debian trixie / amd64）。本脚本**不调用** `netfit.sh`。

---

# netfit

Debian / Ubuntu 服务器专属的内核网络与系统基线一键优化脚本。

### 核心特性
- **拥塞控制与低延迟**: 自动配置 `BBR` + `FQ` 算法，开启 TCP Fast Open 与 PMTU 黑洞探测，关闭空闲慢启动，大幅改善跨国网络与长连接质量。
- **高并发与大缓冲**: 动态扩容 TCP/UDP 单 Socket 缓冲区至 **25MB**（低内存机型自动智能收敛），并将全连接与半连接队列同步拉升至 `16384`，抗击突发流量洪峰。
- **端口保护与连接回收**: 划定出站端口池为 `10000-65535` 防止业务端口冲突；开启 `TIME_WAIT` 复用，并将 FIN 超时与死连接探测极限缩短，极速释放系统资源。
- **系统级资源解放**: 全局解除文件句柄限制（调整至 `65535`），永久锁定系统日志上限为 `1G` 防止爆盘；开启 IPv4 转发，并降低 Swap 依赖 (`swappiness=10`)。
- **基础环境修正**: 统一系统时区为 `Asia/Shanghai`，并设置 IPv4 优先解析权重。

### 一键执行命令

```bash
bash <(curl -sL https://raw.githubusercontent.com/mouren1988/vps-init/main/netfit.sh)
```

---

# dnstool

Linux 落地机专属 SmartDNS 极速解析与守护脚本，防污染与微秒级响应优化。

### 核心特性
- **极速纯内存缓存**: 强制关闭磁盘持久化，开启自动预取保鲜 (`prefetch-domain`) 与过期缓存救急 (`serve-expired`)，实现高频域名 `0.01ms` 级解析。
- **并发测速最优解**: 开启最快响应模式 (`fastest-response`)，并发请求多路优质上游，自动返回最低延迟 IP；禁用 IPv6 解析 (`force-AAAA-SOA`) 杜绝转圈卡顿。
- **防篡改与防污染**: 支持一键切换 DoH 加密 DNS 隧道，并利用 `chattr +i` 永久锁定 `/etc/resolv.conf` 及 SmartDNS 配置文件，防止系统重启后被强制重置。
- **交互式菜单与监控**: 内置可视化操作菜单支持无缝回滚，集成 `tcpdump` 一键监听本地 DNS 解析耗时及上游预取动态。

`init.sh` 内置与菜单「DoH + SmartDNS」相同的配置（国内外上游自动选择），不依赖本脚本。需要交互切换/监控时仍单独运行：

```bash
bash <(curl -sL https://raw.githubusercontent.com/mouren1988/vps-init/main/dnstool.sh)
```

---

# uninstall

Debian / Ubuntu 通用的深度卸载清理脚本，按关键词彻底清除指定软件的进程、服务、容器及残留文件。

### 核心特性
- **全方位清理**: 自动识别并终止相关进程，清理 Systemd/SysV 服务、软件包以及 Docker/Podman 资源（容器/镜像/网络/卷）。
- **深度扫盘去留**: 扫描本地文件系统，彻底清除残留的配置文件、数据及目录。
- **安全防误删**: 内置 `check` 预览模式，真实删除前需人工二次确认，并对输入的关键词进行严格校验防止大面积误伤。

> **注意**：请使用具有**唯一性**的软件名称，并提前做好数据备份。

```bash
# 1. 安全预览模式（仅列出匹配项，不执行删除）
sudo bash uninstall.sh <软件名> check

# 2. 正式卸载模式（执行清理，中途需确认）
sudo bash uninstall.sh <软件名>
```
