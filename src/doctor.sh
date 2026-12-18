# 一键体检、外网端口连通性探测与新手中文排错助手（xrayctl doctor / ping；被 source 时无副作用）

_doc_ok() { printf '  %b[正常]%b %s\n' "$GREEN" "$NC" "$*"; }
_doc_warn() { printf '  %b[警告]%b %s\n' "$YELLOW" "$NC" "$*"; }
_doc_fail() { printf '  %b[异常]%b %s\n' "$RED" "$NC" "$*"; }

# 解析单个节点的对外连接端点信息，供外网连通性探测与排错提示复用
# 参数: $1 节点 tag
# 产出变量: NODE_EP_TYPE, NODE_EP_HOST, NODE_EP_PORT, NODE_EP_TRANSPORT(tcp|udp|both),
#           NODE_EP_LOCAL_PORT, NODE_EP_LISTEN
# 返回: 0 成功 / 1 节点不存在
node_resolve_public_endpoint() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json"
	[[ -f "$cfg" ]] || return 1

	NODE_EP_TYPE="$(node_detect_type "$tag")"
	NODE_EP_HOST="$(_node_connect_host "$tag")"
	NODE_EP_LOCAL_PORT="$(jq -r '.inbounds[0].port // empty' "$cfg")"
	NODE_EP_LISTEN="$(jq -r '.inbounds[0].listen // empty' "$cfg")"
	NODE_EP_PORT="$NODE_EP_LOCAL_PORT"
	NODE_EP_TRANSPORT="tcp"

	case "$NODE_EP_TYPE" in
	vless-xhttp-tls)
		# Caddy 独占公网 443 提供 TLS 入口，Xray 仅监听本机回环内部端口
		NODE_EP_PORT="443"
		NODE_EP_TRANSPORT="tcp"
		NODE_EP_LISTEN=""
		;;
	hysteria2)
		NODE_EP_TRANSPORT="udp"
		;;
	ss2022 | socks5)
		NODE_EP_TRANSPORT="both"
		;;
	dokodemo)
		local net
		net="$(jq -r '.inbounds[0].settings.network // "tcp,udp"' "$cfg")"
		net="${net,,}"
		if [[ "$net" == *tcp* && "$net" == *udp* ]]; then
			NODE_EP_TRANSPORT="both"
		elif [[ "$net" == *udp* ]]; then
			NODE_EP_TRANSPORT="udp"
		else
			NODE_EP_TRANSPORT="tcp"
		fi
		;;
	*)
		NODE_EP_TRANSPORT="tcp"
		;;
	esac
	return 0
}

# 解析 Check-Host check-tcp 任务元数据与轮询结果 JSON（纯函数，无网络副作用）
# 参数: $1 check-tcp 初始响应 JSON  $2 check-result 轮询响应 JSON
# 产出变量: CHKHOST_TOTAL, CHKHOST_DONE, CHKHOST_OK, CHKHOST_FAIL, CHKHOST_AVG_MS,
#           CHKHOST_TOP_ERR, CHKHOST_REPORT_URL, CHKHOST_OK_COUNTRIES, CHKHOST_FAIL_COUNTRIES
# 返回: 0 解析成功 / 1 JSON 非法
parse_check_host_tcp_result() {
	local init_json="$1" result_json="$2"
	CHKHOST_TOTAL=0
	CHKHOST_DONE=0
	CHKHOST_OK=0
	CHKHOST_FAIL=0
	CHKHOST_AVG_MS=0
	CHKHOST_TOP_ERR=""
	CHKHOST_REPORT_URL=""
	CHKHOST_OK_COUNTRIES=""
	CHKHOST_FAIL_COUNTRIES=""

	jq -e 'type == "object"' <<<"$init_json" >/dev/null 2>&1 || return 1
	jq -e 'type == "object"' <<<"$result_json" >/dev/null 2>&1 || return 1

	local fields=()
	mapfile -t fields < <(jq -r --argjson init "$init_json" '
		($init.nodes // {}) as $meta |
		($init.permanent_link // "") as $link |
		(to_entries) as $entries |
		($entries | length) as $total |
		[ $entries[] | select(.value != null and (.value | type) == "array" and (.value[0] | type) == "object") ] as $done |
		[ $done[] | select((.value[0].error // "") == "" and (.value[0].time | type) == "number") ] as $ok |
		[ $done[] | select((.value[0].error // "") != "") ] as $fail |
		(if ($ok | length) > 0 then (([$ok[].value[0].time] | add) / ($ok | length) * 1000 | round) else 0 end) as $avg |
		(if ($fail | length) > 0 then ($fail | group_by(.value[0].error) | max_by(length) | .[0].value[0].error) else "" end) as $top_err |
		([ $ok[] | ($meta[.key][1] // .key) ] | unique | .[:5] | join(", ")) as $ok_c |
		([ $fail[] | ($meta[.key][1] // .key) ] | unique | .[:5] | join(", ")) as $fail_c |
		[
			$total,
			($done | length),
			($ok | length),
			($fail | length),
			$avg,
			$top_err,
			$link,
			$ok_c,
			$fail_c
		] | .[] | tostring | gsub("[\r\n]"; " ")
	' <<<"$result_json" 2>/dev/null) || return 1

	((${#fields[@]} >= 9)) || return 1
	CHKHOST_TOTAL="${fields[0]}"
	CHKHOST_DONE="${fields[1]}"
	CHKHOST_OK="${fields[2]}"
	CHKHOST_FAIL="${fields[3]}"
	CHKHOST_AVG_MS="${fields[4]}"
	CHKHOST_TOP_ERR="${fields[5]}"
	CHKHOST_REPORT_URL="${fields[6]}"
	CHKHOST_OK_COUNTRIES="${fields[7]}"
	CHKHOST_FAIL_COUNTRIES="${fields[8]}"
	return 0
}

# 调用 Check-Host 免费公开 API 探测指定公网地址与 TCP 端口的外网可达性
# 参数: $1 主机(IPv4 或域名)  $2 端口号  $3 可选，最大探测节点数（默认 6）
# 产出变量: CHKHOST_* 及失败时的 CHKHOST_API_ERROR
# 返回: 0 至少 1 个海外节点连通 / 1 已返回节点全部失败 / 2 API 请求失败、限流或超时
probe_port_check_host() {
	local host="$1" port="$2" max_nodes="${3:-6}"
	local api_base="${XRAYCTL_CHECK_HOST_API:-https://check-host.net}"
	local poll_delay="${XRAYCTL_CHECK_HOST_POLL_DELAY:-2}"
	local poll_max="${XRAYCTL_CHECK_HOST_POLL_MAX:-3}"
	api_base="${api_base%/}"

	CHKHOST_API_ERROR=""
	CHKHOST_TOTAL=0
	CHKHOST_DONE=0
	CHKHOST_OK=0
	CHKHOST_FAIL=0
	CHKHOST_AVG_MS=0
	CHKHOST_TOP_ERR=""
	CHKHOST_REPORT_URL=""
	CHKHOST_OK_COUNTRIES=""
	CHKHOST_FAIL_COUNTRIES=""

	if ! command -v curl >/dev/null 2>&1; then
		CHKHOST_API_ERROR="缺少 curl 命令"
		return 2
	fi

	local curl_args=(-fsSL --connect-timeout 5 --max-time 10 -H "Accept: application/json")
	[[ -n "${XRAYCTL_PROXY:-}" ]] && curl_args+=(-x "$XRAYCTL_PROXY")

	local target_enc init_json req_id api_ok
	target_enc="$(url_encode "${host}:${port}")"
	init_json="$(curl "${curl_args[@]}" "${api_base}/check-tcp?host=${target_enc}&max_nodes=${max_nodes}" 2>/dev/null || true)"
	if [[ -z "$init_json" ]]; then
		CHKHOST_API_ERROR="无法连接 Check-Host 接口或请求超时"
		return 2
	fi

	api_ok="$(jq -r '.ok // 0' <<<"$init_json" 2>/dev/null || echo 0)"
	req_id="$(jq -r '.request_id // empty' <<<"$init_json" 2>/dev/null || true)"
	if [[ "$api_ok" != "1" || -z "$req_id" ]]; then
		CHKHOST_API_ERROR="$(jq -r '.error // "接口返回异常或触发频率限制"' <<<"$init_json" 2>/dev/null || echo "接口返回异常")"
		return 2
	fi

	local attempt res_json=""
	for ((attempt = 1; attempt <= poll_max; attempt++)); do
		if [[ "$poll_delay" != "0" ]]; then
			sleep "$poll_delay"
		fi
		res_json="$(curl "${curl_args[@]}" "${api_base}/check-result/${req_id}" 2>/dev/null || true)"
		if [[ -n "$res_json" ]] && parse_check_host_tcp_result "$init_json" "$res_json"; then
			if ((CHKHOST_TOTAL > 0 && CHKHOST_DONE >= CHKHOST_TOTAL)); then
				break
			fi
		fi
	done

	if ((CHKHOST_OK > 0)); then
		return 0
	fi
	if ((CHKHOST_FAIL > 0)); then
		return 1
	fi
	CHKHOST_API_ERROR="探测节点暂未返回结果"
	return 2
}

# 打印国内三网 / 被墙对照链接与判定口诀
# 参数: $1 主机(IP 或域名)  $2 端口号
doctor_print_ping_pe_hint() {
	local host="$1" port="$2"
	if is_valid_ipv6 "$host"; then
		printf '         %bIPv6 提示   %b: 在线 TCP 接口对裸 IPv6 支持有限，建议客户端直测或执行: nc -6 -zv %s %s\n' \
			"$CYAN" "$NC" "$host" "$port"
		return 0
	fi
	printf '\n  %b[国内自查]%b 复制链接到浏览器打开，核对国内是否被墙:\n' "$CYAN" "$NC"
	printf '         %btcp.ping.pe %b: %bhttps://tcp.ping.pe/%s:%s%b\n' "$CYAN" "$NC" "$BOLD" "$host" "$port" "$NC"
	printf '         %bITDog 三网  %b: https://www.itdog.cn/tcping/\n' "$CYAN" "$NC"
	printf '         %b判定口诀    %b: 海外通 + 国内全红 = 端口/IP 被墙（用 '\''xr edit'\'' 换端口复测）\n' "$CYAN" "$NC"
}

# 对指定公网地址与端口执行外网连通性检测并输出中文报告与被墙对照链接
# 参数: $1 主机  $2 端口  $3 传输协议(tcp|udp|both)  $4 可选前缀标签（如 "节点 xxx: "）
# 返回: 0 外网可达或无需探测 / 1 外网不可达 / 2 外部 API 暂不可用
doctor_check_port_reachability() {
	local host="$1" port="$2" transport="${3:-tcp}" prefix="${4:-}"

	if [[ "$transport" == "udp" ]]; then
		_doc_warn "${prefix}纯 UDP 协议 (${host}:${port}/udp)，在线接口仅支持 TCP 探测。"
		printf '         %b排查提示    %b: 请确认云安全组/防火墙已放行 %s/udp（及端口跳跃段），并用客户端直测。\n' "$CYAN" "$NC" "$port"
		return 0
	fi

	if is_private_or_loopback_host "$host"; then
		_doc_ok "${prefix}目标地址为内网/回环或测试占位 (${host}:${port})，跳过公网连通性探测。"
		return 0
	fi

	if is_valid_ipv6 "$host"; then
		_doc_warn "${prefix}对外地址为裸 IPv6 (${host}:${port})，Check-Host TCP 接口暂不支持裸 IPv6 地址。"
		doctor_print_ping_pe_hint "$host" "$port"
		return 0
	fi

	# 离线/沙箱环境跳过外网请求（显式配置 XRAYCTL_CHECK_HOST_API 时允许单元测试走本地 mock）
	if [[ -z "${XRAYCTL_CHECK_HOST_API:-}" ]] && [[ -n "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PREFIX:-}" ]]; then
		_doc_ok "${prefix}目标 ${host}:${port}/tcp（离线/沙箱模式跳过 Check-Host 外网探测）"
		doctor_print_ping_pe_hint "$host" "$port"
		return 0
	fi

	printf '  %b[探测]%b 正在通过 Check-Host 检测外网 TCP 连通性 (%s:%s)...\n' "$CYAN" "$NC" "$host" "$port"
	local rc=0
	probe_port_check_host "$host" "$port" 6 || rc=$?

	case "$rc" in
	0)
		printf '\n'
		_doc_ok "${prefix}外网 TCP 端口可达 (${host}:${port})"
		printf '         %b海外结果    %b: %b%d/%d 个海外节点连通%b，平均延迟 %d ms\n' \
			"$CYAN" "$NC" "$GREEN" "$CHKHOST_OK" "$CHKHOST_DONE" "$NC" "$CHKHOST_AVG_MS"
		[[ -n "$CHKHOST_OK_COUNTRIES" ]] && printf '         %b连通地区    %b: %s\n' "$CYAN" "$NC" "$CHKHOST_OK_COUNTRIES"
		if ((CHKHOST_FAIL > 0)); then
			printf '         %b未通节点    %b: %b%d 个未连通%b%s（可能为个别地区抖动）\n' \
				"$YELLOW" "$NC" "$YELLOW" "$CHKHOST_FAIL" "$NC" "${CHKHOST_FAIL_COUNTRIES:+ (${CHKHOST_FAIL_COUNTRIES})}"
		fi
		[[ -n "$CHKHOST_REPORT_URL" ]] && printf '         %b报告详情    %b: %s\n' "$CYAN" "$NC" "$CHKHOST_REPORT_URL"
		doctor_print_ping_pe_hint "$host" "$port"
		return 0
		;;
	1)
		printf '\n'
		_doc_fail "${prefix}外网 TCP 端口不可达 (${host}:${port})"
		printf '         %b海外结果    %b: %b0/%d 个海外节点连通%b（错误: %s）\n' \
			"$CYAN" "$NC" "$RED" "$CHKHOST_DONE" "$NC" "${CHKHOST_TOP_ERR:-未知}"
		if grep -qi "timed out" <<<"$CHKHOST_TOP_ERR"; then
			printf '         %b排查建议    %b: 海外全部超时！请检查云厂商网页后台「安全组 / 云防火墙」是否放行 %s/tcp。\n' "$YELLOW" "$NC" "$port"
		elif grep -qi "refused" <<<"$CHKHOST_TOP_ERR"; then
			printf '         %b排查建议    %b: 连接被拒绝，端口未在公网监听，请执行 '\''xr doctor'\'' 检查服务状态。\n' "$YELLOW" "$NC"
		else
			printf '         %b排查建议    %b: 请检查服务状态、本地防火墙、云安全组与域名 DNS 解析。\n' "$YELLOW" "$NC"
		fi
		[[ -n "$CHKHOST_REPORT_URL" ]] && printf '         %b报告详情    %b: %s\n' "$CYAN" "$NC" "$CHKHOST_REPORT_URL"
		doctor_print_ping_pe_hint "$host" "$port"
		return 1
		;;
	*)
		printf '\n'
		_doc_warn "${prefix}Check-Host 外网探测暂不可用 (${CHKHOST_API_ERROR:-网络超时或频率受限})，请直接用下方链接手动测试。"
		doctor_print_ping_pe_hint "$host" "$port"
		return 2
		;;
	esac
}

# 对单个已配置节点执行本机监听核对 + 外网端口连通性与被墙对照检测
# 参数: $1 节点 tag
# 返回: 0 正常或跳过 / 1 不可达 / 2 外部 API 暂不可用
doctor_check_node_connectivity() {
	local tag="$1"
	if ! node_resolve_public_endpoint "$tag"; then
		log_err "节点 ${tag} 不存在。"
		return 1
	fi

	# 预热公网 IP 缓存由调用方或 _node_connect_host 完成；先在真实系统短暂确认本机监听就绪
	if [[ -z "${XRAYCTL_PREFIX:-}" ]]; then
		local listen_port="$NODE_EP_PORT" listen_proto="tcp" i ready=0
		[[ "$NODE_EP_TRANSPORT" == "udp" ]] && listen_proto="udp"
		for ((i = 0; i < 8; i++)); do
			if is_port_in_use "$listen_port" "$listen_proto"; then
				ready=1
				break
			fi
			sleep 0.25
		done
		if ((ready == 1)); then
			_doc_ok "本机监听正常: 端口 ${listen_port}/${listen_proto} 已就绪"
		else
			_doc_fail "本机端口 ${listen_port}/${listen_proto} 暂未检测到监听！请执行 'xr doctor' 查看服务与错误日志。"
		fi
	fi

	if [[ "$NODE_EP_LISTEN" == "127.0.0.1" || "$NODE_EP_LISTEN" == "::1" ]]; then
		_doc_ok "节点 ${tag} 仅监听本机回环 (${NODE_EP_LISTEN}:${NODE_EP_PORT})，无需外网连通性探测。"
		return 0
	fi

	doctor_check_port_reachability "$NODE_EP_HOST" "$NODE_EP_PORT" "$NODE_EP_TRANSPORT" "节点 ${tag}: "
}

# 新增节点或修改端口后的连通性检测引导（不阻断主流程返回码）
# 参数: $1 节点 tag  $2 auto_mode(0 交互询问[默认Y] / 1 自动静默检测)
doctor_post_node_check() {
	local tag="$1" auto_mode="${2:-0}"
	node_resolve_public_endpoint "$tag" || return 0

	# 仅监听回环或目标为私网/测试占位地址时静默跳过，避免干扰内网节点与自动化容器测试
	if [[ "$NODE_EP_LISTEN" == "127.0.0.1" || "$NODE_EP_LISTEN" == "::1" ]] || is_private_or_loopback_host "$NODE_EP_HOST"; then
		return 0
	fi

	print_line
	if [[ "$NODE_EP_TRANSPORT" == "udp" ]]; then
		local hop
		hop="$(node_meta_get "$tag" '.hop_range' '')"
		printf '%b提示%b: 节点 %s 为 UDP 协议（%s/udp%s），请放行安全组 UDP 端口后用客户端直测。\n' \
			"$CYAN" "$NC" "$tag" "$NODE_EP_PORT" "${hop:+，跳跃 ${hop}/udp}"
		return 0
	fi

	if is_valid_ipv6 "$NODE_EP_HOST"; then
		printf '%b提示%b: 节点 %s 为 IPv6 (%s:%s)，请在 IPv6 网络用客户端直测。\n' \
			"$CYAN" "$NC" "$tag" "$NODE_EP_HOST" "$NODE_EP_PORT"
		return 0
	fi

	# 离线或沙箱测试环境（且未配置 mock API）直接输出对照链接即可
	if [[ -z "${XRAYCTL_CHECK_HOST_API:-}" ]] && [[ -n "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PREFIX:-}" ]]; then
		printf '%b连通性与被墙自检%b:\n' "$BOLD" "$NC"
		doctor_print_ping_pe_hint "$NODE_EP_HOST" "$NODE_EP_PORT"
		return 0
	fi

	if ((auto_mode == 1)); then
		printf '%b正在自动检查新节点外网连通性...%b\n' "$BOLD" "$NC"
		doctor_check_node_connectivity "$tag" || true
		return 0
	fi

	if prompt_confirm "是否立即检测外网连通性（Check-Host + tcp.ping.pe）？" "y"; then
		doctor_check_node_connectivity "$tag" || true
	else
		printf '%b提示%b: 随时可执行 '\''xr ping %s'\'' 复测，或访问 https://tcp.ping.pe/%s:%s\n' \
			"$CYAN" "$NC" "$tag" "$NODE_EP_HOST" "$NODE_EP_PORT"
	fi
	return 0
}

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

	# 7. 外网端口连通性与被墙对照
	printf '\n%b7. 外网端口连通性与被墙对照%b\n' "$BOLD" "$NC"
	if ((node_cnt == 0)); then
		_doc_ok "暂无已配置节点，跳过外网端口检测。"
	else
		if [[ -z "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PUBLIC_IP:-}" ]]; then
			case "$PUBLIC_HOST_MODE" in
			ipv4) refresh_public_ip_cache 4 ;;
			ipv6) refresh_public_ip_cache 6 ;;
			auto) refresh_public_ip_cache auto ;;
			esac
		fi
		local seen_eps="" probed_cnt=0 api_down=0 ep_key probe_rc=0
		while IFS= read -r tag; do
			[[ -n "$tag" ]] || continue
			node_resolve_public_endpoint "$tag" || continue
			if [[ "$NODE_EP_LISTEN" == "127.0.0.1" || "$NODE_EP_LISTEN" == "::1" ]]; then
				_doc_ok "节点 ${tag} 仅监听本机回环 (${NODE_EP_LISTEN}:${NODE_EP_PORT})，跳过外网探测"
				continue
			fi
			ep_key="${NODE_EP_HOST}:${NODE_EP_PORT}/${NODE_EP_TRANSPORT}"
			if [[ "$seen_eps" == *"|${ep_key}|"* ]]; then
				continue
			fi
			seen_eps+="|${ep_key}|"

			if [[ "$NODE_EP_TRANSPORT" == "udp" ]] || is_private_or_loopback_host "$NODE_EP_HOST" || is_valid_ipv6 "$NODE_EP_HOST"; then
				doctor_check_port_reachability "$NODE_EP_HOST" "$NODE_EP_PORT" "$NODE_EP_TRANSPORT" "节点 ${tag}: " || true
				continue
			fi

			# 防止多节点触发 Check-Host 频率限制：自动最多探测前 3 个公网 TCP 入口，其余直接给对照链接与单独命令
			if ((api_down == 1 || probed_cnt >= 3)); then
				_doc_ok "节点 ${tag} (${NODE_EP_HOST}:${NODE_EP_PORT}/tcp) 可执行 'xr ping ${tag}' 单独探测"
				doctor_print_ping_pe_hint "$NODE_EP_HOST" "$NODE_EP_PORT"
				continue
			fi

			probe_rc=0
			doctor_check_port_reachability "$NODE_EP_HOST" "$NODE_EP_PORT" "$NODE_EP_TRANSPORT" "节点 ${tag}: " || probe_rc=$?
			((probed_cnt += 1))
			((probe_rc == 2)) && api_down=1
		done < <(list_node_tags)
	fi

	# 8. 错误日志摘要
	printf '\n%b8. 最近错误日志摘要%b\n' "$BOLD" "$NC"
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
		printf '  %b仍连不上时按顺序核对:%b\n' "$BOLD" "$NC"
		printf '    1) 核对第 7 节 Check-Host 与 tcp.ping.pe 状态（随时 '\''xr ping'\'' 复测）\n'
		printf '    2) 若外网超时，检查云安全组 / 云防火墙是否放行对应端口\n'
		printf '    3) 将客户端软件与 Xray 核心更新到最新版本后重新导入节点（旧版客户端可能不识别 XHTTP 等新协议）\n'
	else
		log_warn "体检完成：发现 ${issues} 项异常，请按上方红色 [异常] 排查。"
	fi
	printf '  %b问题反馈%b: %b%s%b\n' "$CYAN" "$NC" "$CYAN" "$XRAYCTL_ISSUES_URL" "$NC"
	return "$issues"
}
