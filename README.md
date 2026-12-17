# Xray 轻量化一键管理脚本（`xrayctl`）

面向新手与运维的轻量化 **Xray-core** Linux 一键搭建与管理工具。

- **开箱即用**：一路回车默认部署 **VLESS + XTLS-Vision + REALITY**（443 端口），无需购买域名、无需折腾证书，装完直接生成分享链接与终端二维码。
- **官方标准布局**：严格采用 `/usr/local/bin/xray`、`/usr/local/etc/xray`、`/usr/local/share/xray`，管理命令独立为 `xrayctl`（短命令 `xr`），不抢占原生 `xray`。
- **原生多节点模块化**：采用 `-confdir /usr/local/etc/xray/conf.d` 单节点独立文件管理，全量通过 `jq` 生成 JSON，每次修改前均经 `xray run -test` 校验，失败自动回滚不中断服务。
- **单进程原生 Hysteria2 + 按需 Caddy**：直接基于 Xray-core 原生 `hysteria` v2 入站（含伪装站与 UDP 端口跳跃）；仅在添加 `VLESS-XHTTP-TLS` 时才按需安装 Caddy 自动签发/续期证书。
- **安全与新手友好**：默认拦截代理访问私有/内网 IP（防 SSRF）、跨防火墙按需放行（绝不暴力关闭防火墙）、内置 `xrayctl doctor` 一键中文体检排错。

---

## 系统要求

- 架构：64 位 Linux（`x86_64` / `arm64`）
- 发行版：Debian 11+ / Ubuntu 20.04+ / Rocky Linux 8+ / AlmaLinux 8+ / CentOS Stream 8+ / Fedora（基于 `systemd`）
- 权限：`root` 用户

---

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xyz690/xray/main/install.sh)
```

全自动无人值守安装（全程无需交互，默认 443 端口部署 `VLESS + Vision + REALITY`）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xyz690/xray/main/install.sh) --auto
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

安装完成后，在终端输入 `xrayctl` 或简写 `xr` 即可进入中文交互菜单：

```bash
xrayctl                  # 打开中文交互管理菜单（短别名: xr）
xrayctl list             # 查看所有已配置节点列表
xrayctl info [tag] [用户] # 查看节点详情、分享链接与二维码
xrayctl url [tag] [用户]  # 仅输出分享链接
xrayctl add              # 添加新节点（支持交互向导或 CLI 参数）
xrayctl edit [tag]       # 修改端口 / UUID / SNI / 密钥 / 管理多用户
xrayctl user list|add|del|info [tag] [用户]  # 单端口多用户管理（共享 443 端口）
xrayctl del [tag]        # 删除节点并自动回收端口与规则
xrayctl doctor           # 一键体检与中文排错助手（连不上时首选）
xrayctl firewall status  # 查看本地防火墙状态与云安全组需放行端口
xrayctl routing          # 切换私有 IP 防护 / 屏蔽 BT / 屏蔽广告
xrayctl bbr              # 一键开启 TCP BBR 加速
xrayctl update           # 更新 Xray 内核 / Geo 规则 / 管理脚本 / Caddy
xrayctl uninstall        # 彻底卸载并清理所有规则与残留
```

---

## 推荐客户端

请尽量使用较新版本客户端以完整支持 REALITY、XHTTP 与 Hysteria2：

- **Windows / macOS / Linux**：[v2rayN](https://github.com/2dust/v2rayN) / [Karing](https://github.com/KaringX/karing)
- **Android**：[v2rayNG](https://github.com/2dust/v2rayNG) / [Karing](https://github.com/KaringX/karing)
- **iOS**：Shadowrocket / Happ / [Karing](https://github.com/KaringX/karing)

---

## 常见问题排查

1. **装完连不上怎么办？**
   运行 `xrayctl doctor`，按提示重点检查两点：
   - 云厂商网页控制台（AWS / 阿里云 / 腾讯云 / Oracle 等）的**安全组 / 防火墙**是否已放行对应端口（默认 `443/tcp`）。
   - 若使用 REALITY，确认所选伪装目标域名在本机房可达且支持 TLS 1.3（可用 `xrayctl edit` 更换为同机房低延迟目标域名，避免使用被过度滥用的域名）。
2. **同时部署 REALITY 和 VLESS-XHTTP-TLS 提示 443 冲突？**
   Caddy 需要独占 80/443 端口自动签发 HTTPS 证书；如需共存，可通过 `xrayctl edit` 将 REALITY 节点改至其他高位端口，或单独使用 `VLESS-XHTTP-TLS`。

---

## 致谢与许可

- 核心内核：[XTLS/Xray-core](https://github.com/XTLS/Xray-core)
- 开源协议：[MIT License](./LICENSE)
