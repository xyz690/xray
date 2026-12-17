# systemd 服务单元安装与生命周期管理模块（被 source 时无副作用）

# 生成并注册 xray.service
# 返回: 0 成功 / 1 失败
install_xray_service() {
	mkdir -p "$XRAY_SYSTEMD_DIR" "$XRAY_LOG_DIR"
	cat >"$XRAY_SERVICE_FILE" <<EOF
[Unit]
Description=Xray Service (managed by xrayctl)
Documentation=https://xtls.github.io/
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Environment=XRAY_LOCATION_ASSET=${XRAY_ASSET_DIR}
ExecStart=${XRAY_BIN} run -config ${XRAY_BASE_CONFIG} -confdir ${XRAY_CONFD_DIR}
Restart=on-failure
RestartSec=3s
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl daemon-reload >/dev/null 2>&1 || true
		systemctl enable xray >/dev/null 2>&1 || true
	fi
}

# 生成并注册 caddy.service（按需调用）
# 返回: 0 成功 / 1 失败
install_caddy_service() {
	mkdir -p "$XRAY_SYSTEMD_DIR"
	cat >"$CADDY_SERVICE_FILE" <<EOF
[Unit]
Description=Caddy Reverse Proxy (managed by xrayctl)
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=root
Group=root
ExecStart=${CADDY_BIN} run --environ --config ${CADDY_FILE} --adapter caddyfile
ExecReload=${CADDY_BIN} reload --config ${CADDY_FILE} --adapter caddyfile --force
TimeoutStopSec=5s
LimitNPROC=10000
LimitNOFILE=1048576
PrivateTmp=true
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl daemon-reload >/dev/null 2>&1 || true
		systemctl enable caddy >/dev/null 2>&1 || true
	fi
}

# 生成并注册 xray-porthop.service（重启后自动恢复 Hysteria2 UDP 端口跳跃规则）
# 返回: 0 成功 / 1 失败
install_porthop_service() {
	mkdir -p "$XRAY_SYSTEMD_DIR"
	cat >"$XRAY_PORTHOP_SERVICE_FILE" <<EOF
[Unit]
Description=Xray Hysteria2 UDP Port Hopping Rules
After=network-online.target nftables.service firewalld.service ufw.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${XRAY_PORTHOP_SCRIPT} apply
ExecStop=${XRAY_PORTHOP_SCRIPT} clear

[Install]
WantedBy=multi-user.target
EOF

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl daemon-reload >/dev/null 2>&1 || true
		systemctl enable xray-porthop >/dev/null 2>&1 || true
	fi
}

# 执行 systemd 服务动作
# 参数: $1 动作（start|stop|restart|reload|status|is-active）  $2 服务名（默认 xray）
svc_action() {
	local action="$1" service="${2:-xray}"
	if [[ -n "${XRAYCTL_PREFIX:-}" ]] || ! command -v systemctl >/dev/null 2>&1; then
		return 0
	fi
	case "$action" in
	is-active)
		systemctl is-active --quiet "$service"
		;;
	status)
		systemctl status "$service" --no-pager
		;;
	start | stop | restart | reload)
		systemctl "$action" "$service"
		;;
	*)
		return 1
		;;
	esac
}

# 获取服务状态中文描述（带颜色）
# 参数: $1 服务名（xray | caddy | xray-porthop）
svc_status_badge() {
	local service="$1"
	if svc_action is-active "$service" 2>/dev/null; then
		printf '%b运行中%b' "$GREEN" "$NC"
	else
		printf '%b未运行%b' "$RED" "$NC"
	fi
}

# 移除指定 systemd 单元文件并禁用
# 参数: $1 服务名  $2 单元文件路径
remove_systemd_unit() {
	local service="$1" unit_file="$2"
	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl stop "$service" >/dev/null 2>&1 || true
		systemctl disable "$service" >/dev/null 2>&1 || true
	fi
	rm -f "$unit_file"
	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl daemon-reload >/dev/null 2>&1 || true
	fi
}
