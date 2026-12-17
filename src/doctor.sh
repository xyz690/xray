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
		_doc_warn "排查建议: 检测到「端口被占用 (address already in use)」，请用 'xr edit' 更换节点端口，或停用占用该端口的软件（如 Nginx/Apache）。"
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

# 将 Caddy 常见证书/端口错误日志翻译为新手能看懂的中文提示
# 参数: $1 Caddy 日志文本
doctor_translate_caddy_errors() {
	local log_text="$1"
	local matched=0

	if grep -qiE "address already in use|bind:.*(80|443)" <<<"$log_text"; then
		_doc_warn "Caddy 排查建议: 80 或 443 端口被其他程序占用（如 REALITY / Nginx / Apache），请先释放 80/443 后重试。"
		matched=1
	fi
	if grep -qiE "obtaining certificate|acme|challenge|tls-alpn-01|http-01|NXDOMAIN|no such host|timeout" <<<"$log_text"; then
		_doc_warn "Caddy 排查建议: 自动签发 HTTPS 证书失败！请检查：① 域名 A/AAAA 记录已解析到本机 IP；② 若使用 Cloudflare 请先关闭小黄云（仅 DNS）；③ 如服务商启用了安全组/云防火墙，确认已放行 80/tcp 与 443/tcp。"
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
			_doc_fail "xray.service 未运行！可执行 'xr restart' 并查看 'xr logerr'。"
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
				_doc_warn "检测到端口跳跃配置，但 xray-porthop.service 未激活，建议执行 'xr firewall sync'。"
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
		_doc_warn "缺少 geoip.dat 或 geosite.dat，可执行 'xr update geo' 补齐。"
	fi

	local node_cnt
	node_cnt="$(count_nodes)"
	if ((node_cnt == 0)); then
		_doc_warn "当前尚未配置任何节点（${XRAY_CONFD_DIR} 为空），请运行 'xr add' 添加。"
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

	# 5. REALITY 伪装目标与 Caddy TLS 域名检测
	local has_reality=0 has_tls=0 sni tls_dom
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
				_doc_warn "节点 ${tag} 目标 ${sni}:443 探测失败或不支持 TLS 1.3，建议用 'xr edit ${tag}' 更换本机房低延迟目标域名。"
			fi
		fi

		if [[ "$(node_detect_type "$tag")" == "vless-xhttp-tls" ]]; then
			tls_dom="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host // empty' "$cfg" 2>/dev/null || true)"
			if ((has_tls == 0)); then
				printf '\n%b5b. Caddy 自动证书与 80/443 端口核对%b\n' "$BOLD" "$NC"
				has_tls=1
				if [[ -z "${XRAYCTL_PREFIX:-}" ]]; then
					local p80_owner p443_owner
					p80_owner="$(port_owner_desc 80 tcp || true)"
					p443_owner="$(port_owner_desc 443 tcp || true)"
					if [[ "$p443_owner" == "caddy" ]]; then
						_doc_ok "公网 443/tcp 由 caddy 正常监听"
					elif [[ -n "$p443_owner" ]]; then
						_doc_fail "公网 443/tcp 当前被非 Caddy 进程 (${p443_owner}) 占用，Caddy 无法提供 HTTPS 证书！"
						((issues += 1))
					else
						_doc_warn "公网 443/tcp 暂未检测到监听，请确认 caddy.service 已正常启动。"
					fi
					if [[ -n "$p80_owner" && "$p80_owner" != "caddy" ]]; then
						_doc_warn "公网 80/tcp 当前被 (${p80_owner}) 占用，可能影响 Caddy 自动签发/续期证书。"
					fi
				fi
			fi
			if [[ -n "$tls_dom" ]]; then
				if [[ -n "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PREFIX:-}" ]]; then
					_doc_ok "节点 ${tag} 域名 ${tls_dom}（离线/沙箱跳过 DNS 解析检查）"
				elif check_domain_dns "$tls_dom" >/dev/null 2>&1; then
					_doc_ok "节点 ${tag} 域名 ${tls_dom} DNS 已解析到本机公网 IP"
				else
					_doc_warn "节点 ${tag} 域名 ${tls_dom} 当前未直接解析到本机 IP（若使用 Cloudflare 首次签发证书请先关闭小黄云）。"
				fi
			fi
		fi
	done < <(list_node_tags)

	if ((has_tls == 1)) && [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v journalctl >/dev/null 2>&1; then
		local caddy_logs
		caddy_logs="$(journalctl -u caddy -n 15 --no-pager -o cat 2>/dev/null | grep -iE 'error|fail|unable|denied|timeout|already in use' || true)"
		if [[ -n "$caddy_logs" ]]; then
			_doc_warn "检测到最近 Caddy 异常日志片段："
			printf '%s\n' "$caddy_logs" | tail -n 5 | sed 's/^/    /'
			doctor_translate_caddy_errors "$caddy_logs" || true
		fi
	fi

	# 6. 系统时间、日志策略与对外地址环境
	printf '\n%b6. 系统时间、日志与对外地址%b\n' "$BOLD" "$NC"
	printf '  当前系统时间: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
	if command -v timedatectl >/dev/null 2>&1; then
		if timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qi "yes"; then
			_doc_ok "系统时钟已通过 NTP 自动同步"
		else
			_doc_warn "系统未开启 NTP 时间同步，若误差超过 90 秒可能导致连接失败（可执行 timedatectl set-ntp true）。"
		fi
	fi

	logging_load_state
	if [[ "$LOG_ACCESS_ENABLED" == "1" ]]; then
		_doc_warn "访问日志 (access.log) 当前已开启；排错结束后建议执行 'xr log off' 关闭以防长期占满磁盘。"
	else
		_doc_ok "访问日志默认关闭（仅保留 error.log，防止小盘 VPS 磁盘爆满；排错可临时运行 'xr log on'）"
	fi

	public_host_load
	local resolved_host="未知"
	if [[ -z "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PUBLIC_IP:-}" || "$PUBLIC_HOST_MODE" == "custom" ]]; then
		resolved_host="$(public_host_resolve 2>/dev/null || echo "未知")"
	fi
	printf '  对外连接地址模式: %b%s%b (当前解析: %s)\n' "$CYAN" "$PUBLIC_HOST_MODE" "$NC" "$resolved_host"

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
		log_ok "体检完成：未发现阻塞性异常。"
		printf '  %b若客户端仍连不上，请按顺序做 2 步外部排查:%b\n' "$GRAY" "$NC"
		printf '    1) 若使用带安全组/云防火墙的云厂商（AWS / 阿里云 / 腾讯云 / Oracle 等），确认网页后台已放行上方端口（搬瓦工 / DMIT / Vultr 等默认全放行 VPS 可跳过）；\n'
		printf '    2) 在本地电脑或在线 TCP 端口检测工具（如 ping.pe / itdog.cn）测试 %s 对应端口是否可达（若国外通、国内不通则可能 IP 或端口受限）。\n' "$resolved_host"
	else
		log_warn "体检完成：共发现 ${issues} 项异常，请按上方红色 [异常] 提示逐项排查。"
	fi
	return "$issues"
}
