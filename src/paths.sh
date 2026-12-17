# 全局路径与仓库常量定义（被 source 时无副作用）
# 严格遵循 Xray 官方目录布局；支持通过 XRAYCTL_PREFIX 在测试沙箱中重定向全部路径。

# 初始化或重算全部运行时路径常量
# 参数: $1 可选，路径前缀（默认读取环境变量 XRAYCTL_PREFIX，生产环境为空）
# 返回: 0
xrayctl_init_paths() {
	local prefix="${1-${XRAYCTL_PREFIX:-}}"
	prefix="${prefix%/}"
	XRAYCTL_PREFIX="$prefix"

	# Xray 官方目录布局
	XRAY_BIN="${prefix}/usr/local/bin/xray"
	XRAY_ASSET_DIR="${prefix}/usr/local/share/xray"
	XRAY_CONF_DIR="${prefix}/usr/local/etc/xray"
	XRAY_BASE_CONFIG="${XRAY_CONF_DIR}/config.json"
	XRAY_CONFD_DIR="${XRAY_CONF_DIR}/conf.d"
	XRAY_CERT_DIR="${XRAY_CONF_DIR}/certs"
	XRAY_STATE_DIR="${XRAY_CONF_DIR}/state"
	XRAY_LOG_DIR="${prefix}/var/log/xray"
	XRAY_ACCESS_LOG="${XRAY_LOG_DIR}/access.log"
	XRAY_ERROR_LOG="${XRAY_LOG_DIR}/error.log"

	# 状态持久化文件
	XRAY_FIREWALL_STATE="${XRAY_STATE_DIR}/firewall.ports"
	XRAY_PORTHOP_STATE="${XRAY_STATE_DIR}/porthop.rules"
	XRAY_PORTHOP_SCRIPT="${XRAY_STATE_DIR}/apply-porthop.sh"
	XRAY_ROUTING_STATE="${XRAY_STATE_DIR}/routing.conf"
	XRAY_LOG_STATE="${XRAY_STATE_DIR}/logging.conf"
	XRAY_TRAFFIC_STATE="${XRAY_STATE_DIR}/traffic.conf"
	XRAY_HOST_STATE="${XRAY_STATE_DIR}/public_host.conf"
	XRAY_META_DIR="${XRAY_STATE_DIR}/nodes"

	# 管理脚本自身安装路径（不覆盖官方 /usr/local/bin/xray）
	XRAYCTL_DIR="${prefix}/usr/local/share/xrayctl"
	XRAYCTL_BIN="${prefix}/usr/local/bin/xrayctl"
	XRAYCTL_SHORT_BIN="${prefix}/usr/local/bin/xr"

	# systemd 单元路径
	XRAY_SYSTEMD_DIR="${prefix}/etc/systemd/system"
	XRAY_SERVICE_FILE="${XRAY_SYSTEMD_DIR}/xray.service"
	XRAY_PORTHOP_SERVICE_FILE="${XRAY_SYSTEMD_DIR}/xray-porthop.service"
	CADDY_SERVICE_FILE="${XRAY_SYSTEMD_DIR}/caddy.service"

	# 按需安装的 Caddy 路径（仅 VLESS-XHTTP-TLS 使用）
	CADDY_BIN="${prefix}/usr/local/bin/caddy"
	CADDY_DIR="${prefix}/etc/caddy"
	CADDY_FILE="${CADDY_DIR}/Caddyfile"
	CADDY_CONFD_DIR="${CADDY_DIR}/conf.d"

	# 上游与自身 GitHub 仓库
	XRAY_REPO="${XRAY_REPO:-XTLS/Xray-core}"
	XRAYCTL_REPO="${XRAYCTL_REPO:-xyz690/xray}"
	XRAYCTL_BRANCH="${XRAYCTL_BRANCH:-main}"
	CADDY_REPO="${CADDY_REPO:-caddyserver/caddy}"
}

xrayctl_init_paths
