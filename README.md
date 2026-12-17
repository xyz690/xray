# Xray 轻量化一键管理脚本（`xr`）

面向新手与运维的轻量化 **Xray-core** Linux 一键搭建与管理工具。

- **开箱即用**：一路回车默认部署 **VLESS + XTLS-Vision + REALITY**（443 端口），无需购买域名、无需折腾证书，装完直接生成分享链接与终端二维码。
- **官方标准布局**：严格采用 `/usr/local/bin/xray`、`/usr/local/etc/xray`、`/usr/local/share/xray`，默认管理命令为 `xr`（完整命令 `xrayctl`），不抢占原生 `xray`。
- **原生多节点模块化**：采用 `-confdir /usr/local/etc/xray/conf.d` 单节点独立文件管理，全量通过 `jq` 生成 JSON，每次修改前均经 `xray run -test` 校验，失败自动回滚不中断服务。
- **单进程原生 Hysteria2 + 按需 Caddy**：直接基于 Xray-core 原生 `hysteria` v2 入站（含伪装站与 UDP 端口跳跃）；仅在添加 `VLESS-XHTTP-TLS` 时才按需安装 Caddy 自动签发/续期证书。
- **安全与新手友好**：默认拦截代理访问私有/内网 IP（防 SSRF）、跨防火墙按需放行（绝不暴力关闭防火墙）、内置 `xr doctor` 一键中文体检排错。

---

## 系统要求

- 架构：64 位 Linux（`x86_64` / `arm64`）
- 发行版：Debian 11+ / Ubuntu 20.04+ / Rocky Linux 8+ / AlmaLinux 8+ / CentOS Stream 8+ / Fedora（基于 `systemd`）
- 权限：`root` 用户

---

## 一键安装

> 提示：AWS / Oracle / GCP / Ubuntu 等云服务器默认登录的通常是非 `root` 用户，请先执行 `sudo -i` 切换至 `root` 后再运行下方命令。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xyz690/xray/main/install.sh)
```

全自动无人值守安装（全程无需交互，默认 443 端口部署 `VLESS + Vision + REALITY`）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xyz690/xray/main/install.sh) --auto
```

若服务器位于纯 IPv6 或访问 GitHub 受限网络，可附加代理参数：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xyz690/xray/main/install.sh) --proxy http://127.0.0.1:7890
```

---

## 支持协议与选用建议

### 抗封锁公网协议（推荐公网科学上网使用）

| 协议代号 | 协议方案 | 需域名 | 适用场景 |
|---|---|---|---|
| `vless-reality` | **VLESS + XTLS-Vision + REALITY** | 否 | **主力首选**，直听 443，强制 uTLS 浏览器指纹，抗探测能力强 |
| `vless-xhttp-reality` | **VLESS + XHTTP + REALITY** | 否 | 无域名时的 HTTP 拟态备选方案 |
| `vless-xhttp-tls` | **VLESS + XHTTP + TLS** | 是 | 支持过 Cloudflare 等 CDN；自动按需安装 Caddy 申请证书并反代伪装站 |
| `hysteria2` | **Hysteria2（Xray 原生 UDP/QUIC）** | 可选 | 高丢包/晚高峰高速补充，支持自签名 + `pinSHA256`、伪装站与 UDP 端口跳跃 |

### 内网 / 中转 / 兼容协议（非抗封锁，请勿直接暴露公网过墙）

| 协议代号 | 协议方案 | 适用场景 |
|---|---|---|
| `ss2022` | **Shadowsocks-2022** | 专线中转落地、内网加密传输 |
| `socks5` | **SOCKS5（带认证）** | 内网/本机链式代理、工具代理 |
| `http` | **HTTP 代理（带认证）** | 内网/开发工具代理 |
| `vmess-tcp` | **VMess-TCP** | 仅用于兼容老旧客户端 |
| `dokodemo` | **Dokodemo-door** | TCP / UDP 端口转发中转 |

---

## 常用命令

安装完成后，在终端输入 `xr`（完整命令 `xrayctl`）即可进入中文交互菜单：

```bash
xr                  # 打开中文交互管理菜单（完整命令: xrayctl）
xr list             # 查看所有已配置节点列表
xr info [tag] [用户] # 查看节点详情、分享链接与二维码
xr url [tag] [用户]  # 仅输出分享链接
xr export [--base64] # 批量导出全部节点与多用户链接（支持 Base64 订阅）
xr add              # 添加新节点（支持交互向导或 CLI 参数）
xr edit [tag]       # 修改端口 / UUID / SNI / 密钥 / 管理多用户
xr user             # 单节点多用户交互管理（共享 443 端口，独立分配账号）
xr user list|add|del|info [tag] [用户]  # 命令行快捷管理多用户（查看/新增/删除/详情）
xr del [tag]        # 删除节点并自动回收端口与规则
xr doctor           # 一键体检与中文排错助手（连不上时首选）
xr host [auto|ipv4|ipv6|<域名或IP>]     # 设置对外连接地址（双栈 IPv6 / 中转域名）
xr log [status|on|off]                 # 查看或切换访问日志（默认关闭防占满磁盘）
xr traffic [on|off|reset|watch|status] # 实时流量监控（按节点/出站/用户统计，默认关闭）
xr firewall status  # 查看本地防火墙状态与对外需放行端口
xr routing          # 切换私有 IP 防护 / 屏蔽 BT / 屏蔽广告
xr bbr              # 一键开启 TCP BBR 加速
xr backup [路径]     # 一键备份全部配置与证书 (.tar.gz)
xr restore <归档>    # 从备份文件恢复配置（内建校验回滚）
xr update           # 更新 Xray 内核 / Geo 规则 / 管理脚本 / Caddy
xr uninstall        # 彻底卸载并清理所有规则与残留
```

---

## 推荐客户端与 3 步快速导入

请尽量使用较新版本客户端以完整支持 REALITY、XHTTP 与 Hysteria2：

- **Windows / macOS / Linux**：[v2rayN](https://github.com/2dust/v2rayN) / [Karing](https://github.com/KaringX/karing)
- **Android**：[v2rayNG](https://github.com/2dust/v2rayNG) / [Karing](https://github.com/KaringX/karing)
- **iOS**：Shadowrocket / Happ / [Karing](https://github.com/KaringX/karing)

**新手 3 步连接**：
1. 安装完成后复制终端里的 `vless://...` 分享链接（若终端二维码因字体/屏幕变形扫不出，直接复制链接最稳定；有多节点可执行 `xr export` 全选批量复制）。
2. 在电脑端打开 **v2rayN** 按 `Ctrl+V` 直接粘贴导入；在手机端打开 **v2rayNG / Shadowrocket / Karing** 点击右上角 `+` 选择「从剪贴板导入」或「扫描二维码」。
3. 选中导入的节点并开启客户端底部的「自动配置系统代理」或「TUN / VPN 开关」即可上网。

---

## 常见问题排查

1. **装完连不上怎么办？**
   运行 `xr doctor`，按提示重点检查两点：
   - 若使用带**安全组 / 云防火墙**的云厂商（如 AWS / 阿里云 / 腾讯云 / Oracle 等），确认网页控制台已放行对应端口（默认 `443/tcp`；若启用 Hysteria2 端口跳跃还需放行对应 UDP 端口段，如 `20000-50000/udp`）。搬瓦工 / DMIT / Vultr 等默认全放行的 VPS 可跳过此项。
   - 若本机体检全绿仍连不上，可在本地电脑或在线 TCP 端口检测工具（如 ping.pe / itdog.cn）测试服务器 IP 与端口是否可达；若使用 REALITY，确认所选伪装目标域名在本机房可达且支持 TLS 1.3。
2. **同时部署 REALITY 和 VLESS-XHTTP-TLS 提示 443 冲突？**
   Caddy 需要独占 80/443 端口自动签发 HTTPS 证书；在交互添加 `VLESS-XHTTP-TLS` 时脚本会自动引导将冲突的 443 节点一键迁移至高位端口，无需手工改配置。
3. **如何排查访问日志或节省磁盘？**
   为防止小盘 VPS 长期运行磁盘爆满，脚本默认关闭 `access.log`（仅保留 `error.log`）。如需临时排错可执行 `xr log on`，排查完毕后再 `xr log off`。

---

## 致谢与许可

- 核心内核：[XTLS/Xray-core](https://github.com/XTLS/Xray-core)
- 开源协议：[MIT License](./LICENSE)
