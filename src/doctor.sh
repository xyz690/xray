# 一键体检与新手中文排错助手（xrayctl doctor；被 source 时无副作用）

_doc_ok() { printf '  %b[正常]%b %s\n' "$GREEN" "$NC" "$*"; }
_doc_warn() { printf '  %b[警告]%b %s\n' "$YELLOW" "$NC" "$*"; }
_doc_fail() { printf '  %b[异常]%b %s\n' "$RED" "$NC" "$*"; }

# 将常见 Xray 错误日志关键字翻译为小白能看懂的中文排查提示
# 参数: $1 错误日志文本
doctor_translate_errors() {
	local log_text="$1"
	local matched=0

	if grep -qi "address already in use" <<<"$log_text"; then
		_doc_warn "排查建议: 检测到「端口被占用 (address already in use)」，请用 'xrayctl edit' 更换节点端口，或停用占用该端口的软件（如 Nginx/Apache）。"
		matched=1
	fi
	if grep -qiE "permission denied|no such file" <<<"$log_text"; then
		_doc_warn "排查建议: 检测到「文件不存在或无权限」，请检查证书路径、geoip.dat/geosite.dat 与 /var/log/xray 目录是否完整。"
		matched=1
	fi
	if grep -qiE "rejected.*reality|invalid.*shortId|handshake failure" <<<"$log_text"; then
		_doc_warn "排查建议: 检测到「REALITY 握手或校验异常」，请确认客户端 UUID、PublicKey、ShortId、SNI 与服务端完全一致，且客户端内核已更新到较新版本。"
		matched=1
	fi
	if grep -qiE "time|expired|clock" <<<"$log_text"; then
		_doc_warn "排查建议: 检测到「时间/证书过期」相关日志，请确认本机与客户端设备系统时间误差不超过 1 分钟。"
		matched=1
	fi
	return "$((matched == 0))"
}

# 执行完整一键体检，返回异常项计数（0 表示全部正常）
doctor_run() {
	local issues=0
	print_header "Xray 一键体检与排错报告 (doctor)"

	# 1. 核心组件与版本检查
	printf '\n%b1. 核心与服务状态%b\n' "$BOLD" "$NC"
	if [[ -x "$XRAY_BIN" ]]; then
		local ver
		ver="$("$XRAY_BIN" version 2>/dev/null | head -n1 || echo "未知版本")"
		_doc_ok "Xray 内核: ${ver}"
	else
		_doc_fail "未找到 Xray 可执行文件 (${XRAY_BIN})，请重新执行安装脚本。"
		((issues += 1))
	fi

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		if svc_action is-active xray 2>/dev/null; then
			_doc_ok "xray.service 运行正常"
		else
			_doc_fail "xray.service 未运行！可执行 'xrayctl restart' 并查看 'xrayctl logerr'。"
			((issues += 1))
		fi

		if caddy_is_installed; then
			if svc_action is-active caddy 2>/dev/null; then
				_doc_ok "caddy.service 运行正常（用于 VLESS-XHTTP-TLS 自动证书）"
			else
				_doc_fail "caddy.service 未运行！请运行 'systemctl status caddy --no-pager' 排查 80/443 占用或证书申请问题。"
				((issues += 1))
			fi
		fi

		if [[ -s "$XRAY_PORTHOP_STATE" ]]; then
			if svc_action is-active xray-porthop 2>/dev/null; then
				_doc_ok "xray-porthop.service 已激活（Hysteria2 UDP 端口跳跃生效中）"
			else
				_doc_warn "检测到端口跳跃配置，但 xray-porthop.service 未激活，建议执行 'xrayctl firewall sync'。"
			fi
		fi
	else
		_doc_ok "沙箱/非 systemd 环境，跳过服务存活检查"
	fi

	# 2. 配置文件校验
	printf '\n%b2. 配置文件与路由数据校验%b\n' "$BOLD" "$NC"
	if [[ -f "${XRAY_ASSET_DIR}/geoip.dat" && -f "${XRAY_ASSET_DIR}/geosite.dat" ]]; then
		_doc_ok "Geo 路由规则库存在 (${XRAY_ASSET_DIR})"
	else
		_doc_warn "缺少 geoip.dat 或 geosite.dat，可执行 'xrayctl update geo' 补齐。"
	fi

	local node_cnt
	node_cnt="$(count_nodes)"
	if ((node_cnt == 0)); then
		_doc_warn "当前尚未配置任何节点（${XRAY_CONFD_DIR} 为空），请运行 'xrayctl add' 添加。"
	elif xray_test_config "$XRAY_BASE_CONFIG" "$XRAY_CONFD_DIR" >/dev/null 2>&1; then
		_doc_ok "Xray 全量配置语法校验通过（共 ${node_cnt} 个节点）"
	else
		_doc_fail "Xray 配置校验失败！详细错误如下："
		xray_test_config "$XRAY_BASE_CONFIG" "$XRAY_CONFD_DIR" || true
		((issues += 1))
	fi

	# 3. 节点端口监听核对
	printf '\n%b3. 节点端口监听核对%b\n' "$BOLD" "$NC"
	local tag cfg port proto listen check_proto
	while IFS= read -r tag; do
		[[ -n "$tag" ]] || continue
		cfg="${XRAY_CONFD_DIR}/${tag}.json"
		port="$(jq -r '.inbounds[0].port // empty' "$cfg")"
		proto="$(jq -r '.inbounds[0].protocol // empty' "$cfg")"
		listen="$(jq -r '.inbounds[0].listen // "公网"' "$cfg")"
		check_proto="tcp"
		[[ "$proto" == "hysteria" ]] && check_proto="udp"

		if [[ -n "${XRAYCTL_PREFIX:-}" ]]; then
			_doc_ok "节点 ${tag} 配置端口 ${port}/${check_proto} (沙箱跳过实时监听检测)"
		elif is_port_in_use "$port" "$check_proto"; then
			_doc_ok "节点 ${tag} (${listen}:${port}/${check_proto}) 正在监听"
		else
			_doc_fail "节点 ${tag} (${listen}:${port}/${check_proto}) 未检测到监听！请检查服务是否启动成功。"
			((issues += 1))
		fi
	done < <(list_node_tags)

	# 4. 防火墙与云安全组提示
	printf '\n%b4. 防火墙与端口放行状态%b\n' "$BOLD" "$NC"
	firewall_print_summary

	# 5. REALITY 伪装目标 TLS 1.3 连通性检测
	local has_reality=0 sni
	while IFS= read -r tag; do
		[[ -n "$tag" ]] || continue
		cfg="${XRAY_CONFD_DIR}/${tag}.json"
		sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // empty' "$cfg" 2>/dev/null || true)"
		if [[ -n "$sni" ]]; then
			if ((has_reality == 0)); then
				printf '\n%b5. REALITY 伪装目标连通性检测%b\n' "$BOLD" "$NC"
				has_reality=1
			fi
			if [[ -n "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PREFIX:-}" ]]; then
				_doc_ok "节点 ${tag} 目标 ${sni}:443（离线/沙箱跳过外网探测）"
			elif probe_reality_target "$sni"; then
				_doc_ok "节点 ${tag} 目标 ${sni}:443 支持 TLS 1.3 且本机可达"
			else
				_doc_warn "节点 ${tag} 目标 ${sni}:443 探测失败或不支持 TLS 1.3，建议用 'xrayctl edit ${tag}' 更换本机房低延迟目标域名。"
			fi
		fi
	done < <(list_node_tags)

	# 6. 系统时间同步检查
	printf '\n%b6. 系统时间与基础环境%b\n' "$BOLD" "$NC"
	printf '  当前系统时间: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
	if command -v timedatectl >/dev/null 2>&1; then
		if timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qi "yes"; then
			_doc_ok "系统时钟已通过 NTP 自动同步"
		else
			_doc_warn "系统未开启 NTP 时间同步，若误差超过 90 秒可能导致连接失败（可执行 timedatectl set-ntp true）。"
		fi
	fi

	# 7. 错误日志摘要
	printf '\n%b7. 最近错误日志摘要%b\n' "$BOLD" "$NC"
	if [[ -s "$XRAY_ERROR_LOG" ]]; then
		local recent_err
		recent_err="$(tail -n 15 "$XRAY_ERROR_LOG" 2>/dev/null || true)"
		printf '%s\n' "$recent_err" | sed 's/^/    /'
		doctor_translate_errors "$recent_err" || true
	else
		_doc_ok "暂无错误日志记录 (${XRAY_ERROR_LOG})"
	fi

	print_line
	if ((issues == 0)); then
		log_ok "体检完成：未发现阻塞性异常。若客户端仍连不上，请重点核对云服务商网页后台的「安全组 / 防火墙」是否已放行上方端口。"
	else
		log_warn "体检完成：共发现 ${issues} 项异常，请按上方红色 [异常] 提示逐项排查。"
	fi
	return "$issues"
}
