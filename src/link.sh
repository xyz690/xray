# 节点信息卡片、全协议分享链接与终端二维码生成模块（被 source 时无副作用）

# 根据节点 JSON 与元数据推导协议类型
# 参数: $1 tag
node_detect_type() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json"
	local mtype
	mtype="$(node_meta_get "$tag" '.type' '')"
	if [[ -n "$mtype" ]]; then
		printf '%s\n' "$mtype"
		return 0
	fi
	[[ -f "$cfg" ]] || return 1

	local proto net sec
	proto="$(jq -r '.inbounds[0].protocol // empty' "$cfg")"
	net="$(jq -r '.inbounds[0].streamSettings.network // empty' "$cfg")"
	sec="$(jq -r '.inbounds[0].streamSettings.security // empty' "$cfg")"

	case "$proto" in
	vless)
		if [[ "$net" == "xhttp" && "$sec" == "reality" ]]; then
			printf 'vless-xhttp-reality\n'
		elif [[ "$net" == "xhttp" ]]; then
			printf 'vless-xhttp-tls\n'
		else
			printf 'vless-reality\n'
		fi
		;;
	hysteria) printf 'hysteria2\n' ;;
	shadowsocks) printf 'ss2022\n' ;;
	socks) printf 'socks5\n' ;;
	http) printf 'http\n' ;;
	vmess) printf 'vmess-tcp\n' ;;
	dokodemo-door) printf 'dokodemo\n' ;;
	*) printf '%s\n' "$proto" ;;
	esac
}

# 解析节点连接地址（优先节点专属域名，再按本机对外地址偏好解析 IPv4 / IPv6 / 自定义地址）
# 参数: $1 tag
_node_connect_host() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json"
	local listen domain
	domain="$(node_meta_get "$tag" '.domain' '')"
	if [[ -n "$domain" ]]; then
		printf '%s\n' "$domain"
		return 0
	fi
	listen="$(jq -r '.inbounds[0].listen // empty' "$cfg" 2>/dev/null || true)"
	if [[ "$listen" == "127.0.0.1" || "$listen" == "::1" ]]; then
		printf '%s\n' "$listen"
		return 0
	fi
	public_host_resolve 2>/dev/null || printf 'YOUR_SERVER_IP\n'
}

# 推导 REALITY 公钥（优先读元数据，缺失时用 xray x25519 -i 反推）
# 参数: $1 tag
_node_reality_pubkey() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json" pbk priv raw
	pbk="$(node_meta_get "$tag" '.public_key' '')"
	if [[ -n "$pbk" ]]; then
		printf '%s\n' "$pbk"
		return 0
	fi
	priv="$(jq -r '.inbounds[0].streamSettings.realitySettings.privateKey // empty' "$cfg" 2>/dev/null || true)"
	if [[ -n "$priv" && -x "$XRAY_BIN" ]]; then
		raw="$("$XRAY_BIN" x25519 -i "$priv" 2>/dev/null || true)"
		if parse_x25519_output "$raw"; then
			printf '%s\n' "$X25519_PUBLIC_KEY"
			return 0
		fi
	fi
	return 1
}

# 生成单个节点的标准客户端分享链接（输出到 stdout；dokodemo 无客户端分享链接返回 1）
# 参数: $1 tag  $2 可选 user_ref（用户名或 1-based 序号，默认第 1 个用户）
node_share_url() {
	local tag="$1" user_ref="${2:-}" cfg="${XRAY_CONFD_DIR}/${1}.json"
	[[ -f "$cfg" ]] || return 1

	local ntype host host_url port idx=0 ucount=1 uname="" remark enc_tag
	ntype="$(node_detect_type "$tag")"
	host="$(_node_connect_host "$tag")"
	host_url="$(format_host_for_url "$host")"
	port="$(jq -r '.inbounds[0].port // empty' "$cfg")"

	if declare -F proto_supports_multi_user >/dev/null 2>&1 && proto_supports_multi_user "$ntype"; then
		if declare -F node_resolve_user_index >/dev/null 2>&1; then
			idx="$(node_resolve_user_index "$tag" "$user_ref")" || return 1
			ucount="$(node_user_count "$tag")"
			uname="$(node_user_name_by_index "$tag" "$idx")"
		fi
	fi

	remark="$tag"
	if ((ucount > 1)) && [[ -n "$uname" ]]; then
		remark="${tag}-${uname}"
	fi
	enc_tag="$(url_encode "$remark")"

	case "$ntype" in
	vless-reality)
		local uuid sni sid fp pbk
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' "$cfg")"
		sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // ""' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		pbk="$(_node_reality_pubkey "$tag" || true)"
		printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=%s&pbk=%s&sid=%s&type=tcp#%s\n' \
			"$uuid" "$host_url" "$port" "$sni" "$fp" "$pbk" "$sid" "$enc_tag"
		;;
	vless-xhttp-reality)
		local uuid sni sid fp pbk path mode enc_path
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' "$cfg")"
		sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // ""' "$cfg")"
		path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$cfg")"
		mode="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // "auto"' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		pbk="$(_node_reality_pubkey "$tag" || true)"
		enc_path="$(url_encode "$path")"
		printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=%s&pbk=%s&sid=%s&type=xhttp&path=%s&mode=%s#%s\n' \
			"$uuid" "$host_url" "$port" "$sni" "$fp" "$pbk" "$sid" "$enc_path" "$mode" "$enc_tag"
		;;
	vless-xhttp-tls)
		local uuid domain path mode fp enc_path
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		domain="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host' "$cfg")"
		path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$cfg")"
		mode="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // "auto"' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		enc_path="$(url_encode "$path")"
		printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&fp=%s&type=xhttp&host=%s&path=%s&mode=%s#%s\n' \
			"$uuid" "$domain" "$domain" "$fp" "$domain" "$enc_path" "$mode" "$enc_tag"
		;;
	hysteria2)
		local auth enc_auth sni hop cert_mode pin query
		auth="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].auth' "$cfg")"
		enc_auth="$(url_encode "$auth")"
		sni="$(node_meta_get "$tag" '.sni' 'bing.com')"
		hop="$(node_meta_get "$tag" '.hop_range' '')"
		cert_mode="$(node_meta_get "$tag" '.cert_mode' 'self-signed')"
		pin="$(node_meta_get "$tag" '.pin_sha256' '')"
		query="sni=$(url_encode "$sni")&alpn=h3"
		[[ -n "$hop" ]] && query+="&mport=${hop}"
		if [[ "$cert_mode" == "self-signed" ]]; then
			[[ -n "$pin" ]] && query+="&pinSHA256=${pin}"
			query+="&insecure=1"
		fi
		printf 'hysteria2://%s@%s:%s?%s#%s\n' "$enc_auth" "$host_url" "$port" "$query" "$enc_tag"
		;;
	ss2022)
		local method pass userinfo
		method="$(jq -r '.inbounds[0].settings.method' "$cfg")"
		pass="$(jq -r '.inbounds[0].settings.password' "$cfg")"
		userinfo="$(printf '%s:%s' "$method" "$pass" | base64 | tr -d '\r\n')"
		printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$host_url" "$port" "$enc_tag"
		;;
	vmess-tcp)
		local uuid vmess_json b64
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		vmess_json="$(jq -nc \
			--arg ps "$remark" \
			--arg add "$host" \
			--arg port "$port" \
			--arg id "$uuid" \
			'{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"tcp",type:"none",host:"",path:"",tls:""}')"
		b64="$(printf '%s' "$vmess_json" | base64 | tr -d '\r\n')"
		printf 'vmess://%s\n' "$b64"
		;;
	socks5)
		local user pass userinfo
		user="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].user' "$cfg")"
		pass="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].pass' "$cfg")"
		userinfo="$(printf '%s:%s' "$user" "$pass" | base64 | tr -d '\r\n')"
		printf 'socks://%s@%s:%s#%s\n' "$userinfo" "$host_url" "$port" "$enc_tag"
		;;
	http)
		local user pass enc_u enc_p
		user="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].user' "$cfg")"
		pass="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].pass' "$cfg")"
		enc_u="$(url_encode "$user")"
		enc_p="$(url_encode "$pass")"
		printf 'http://%s:%s@%s:%s\n' "$enc_u" "$enc_p" "$host_url" "$port"
		;;
	dokodemo)
		return 1
		;;
	*)
		return 1
		;;
	esac
}

# 探测当前终端行列数，结果写入全局变量 QR_TERM_ROWS / QR_TERM_COLS（无法探测时为 0）
# 支持通过 XRAYCTL_TERM_LINES / XRAYCTL_TERM_COLS 覆盖（用于自动化测试或显式指定）
_qr_detect_term_size() {
	QR_TERM_ROWS=0
	QR_TERM_COLS=0
	local tty_sz="" r="" c=""

	if [[ "${XRAYCTL_TERM_LINES:-}" =~ ^[1-9][0-9]*$ ]]; then
		QR_TERM_ROWS="$XRAYCTL_TERM_LINES"
	fi
	if [[ "${XRAYCTL_TERM_COLS:-}" =~ ^[1-9][0-9]*$ ]]; then
		QR_TERM_COLS="$XRAYCTL_TERM_COLS"
	fi
	if ((QR_TERM_ROWS > 0 && QR_TERM_COLS > 0)); then
		return 0
	fi

	# 仅在关联到交互终端时查询 TTY 尺寸，避免非交互管道/测试受外部控制终端干扰
	if [[ -t 0 || -t 1 || -t 2 ]]; then
		if [[ -r /dev/tty ]]; then
			tty_sz="$({ stty size </dev/tty; } 2>/dev/null || true)"
			if [[ -n "$tty_sz" ]]; then
				read -r r c <<<"$tty_sz" || true
				if ((QR_TERM_ROWS == 0)) && [[ "$r" =~ ^[1-9][0-9]*$ ]]; then
					QR_TERM_ROWS="$r"
				fi
				if ((QR_TERM_COLS == 0)) && [[ "$c" =~ ^[1-9][0-9]*$ ]]; then
					QR_TERM_COLS="$c"
				fi
			fi
		fi
		if ((QR_TERM_COLS == 0)) && command -v tput >/dev/null 2>&1; then
			c="$(tput cols 2>/dev/null || true)"
			if [[ "$c" =~ ^[1-9][0-9]*$ ]]; then
				QR_TERM_COLS="$c"
			fi
		fi
		if ((QR_TERM_ROWS == 0)) && command -v tput >/dev/null 2>&1; then
			r="$(tput lines 2>/dev/null || true)"
			if [[ "$r" =~ ^[1-9][0-9]*$ ]]; then
				QR_TERM_ROWS="$r"
			fi
		fi
	fi

	if ((QR_TERM_ROWS == 0)) && [[ "${LINES:-}" =~ ^[1-9][0-9]*$ ]]; then
		QR_TERM_ROWS="$LINES"
	fi
	if ((QR_TERM_COLS == 0)) && [[ "${COLUMNS:-}" =~ ^[1-9][0-9]*$ ]]; then
		QR_TERM_COLS="$COLUMNS"
	fi
	return 0
}

# 测量 qrencode 输出文本的可见列宽与总行数，结果写入全局变量 QR_OUT_COLS / QR_OUT_ROWS
# 参数: $1 qrencode 输出内容
_qr_measure_output() {
	local qr_text="$1"
	QR_OUT_COLS=0
	QR_OUT_ROWS=0
	[[ -z "$qr_text" ]] && return 0

	local first_line="${qr_text%%$'\n'*}"
	local plain_line
	plain_line="$(printf '%s' "$first_line" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g')"
	QR_OUT_COLS=${#plain_line}

	local nl_only="${qr_text//[^$'\n']/}"
	QR_OUT_ROWS=$((${#nl_only} + 1))
	return 0
}

# 打印终端二维码（依赖 qrencode）
# 默认 auto 模式结合终端宽高自适应选择：
#   - 若当前终端宽高足以一屏完整容纳纯空格 ANSI 二维码（-t ANSI），优先使用纯空格白底黑码（兼容 Xshell/PuTTY 零错位）；
#   - 常见 30~45 行高终端一屏装不下约 60 行高的 ANSI 码，则自动使用紧凑模式 (-t ANSIUTF8 -m 2，约 30 行一屏完整展示)，
#     并在下方给出 --ansi 切换提示供 Xshell 扫码变形时按需调用。
# 参数: $1 分享链接字符串  $2 可选模式: auto(默认) | ansi | utf8  $3 可选提示命令(默认 "xr qr")
print_qr_text() {
	local text="$1" mode="${2:-auto}" hint_cmd="${3:-xr qr}"
	if ! command -v qrencode >/dev/null 2>&1; then
		log_warn "未安装 qrencode，跳过终端二维码输出（可直接复制上方链接导入客户端）。"
		return 0
	fi

	case "$mode" in
	utf8)
		qrencode -t ANSIUTF8 -m 2 "$text"
		return $?
		;;
	ansi | auto) ;;
	*)
		log_err "不支持的二维码渲染模式: ${mode}（可选: auto | ansi | utf8）"
		return 1
		;;
	esac

	_qr_detect_term_size

	local qr_ansi="" ansi_cols=0 ansi_rows=0
	qr_ansi="$(qrencode -t ANSI -m 2 "$text")" || return 1
	_qr_measure_output "$qr_ansi"
	ansi_cols="$QR_OUT_COLS"
	ansi_rows="$QR_OUT_ROWS"

	# 显式 --ansi：强制输出纯空格白底黑码（临界宽尝试 -m 1，仍不足则输出并提示）
	if [[ "$mode" == "ansi" ]]; then
		if ((QR_TERM_COLS > 0 && QR_TERM_COLS < ansi_cols)); then
			local qr_m1="" m1_cols=0 m1_rows=0
			qr_m1="$(qrencode -t ANSI -m 1 "$text")" || return 1
			_qr_measure_output "$qr_m1"
			m1_cols="$QR_OUT_COLS"
			m1_rows="$QR_OUT_ROWS"
			if ((QR_TERM_COLS >= m1_cols)); then
				printf '%s\n' "$qr_m1"
				if ((QR_TERM_ROWS > 0 && QR_TERM_ROWS < m1_rows)); then
					printf '%b提示%b: 二维码 %d 行 > 当前终端 %d 行，请按 Ctrl+滚轮 缩小字号后扫码。\n' \
						"$CYAN" "$NC" "$m1_rows" "$QR_TERM_ROWS"
				fi
				return 0
			fi
			printf '%s\n' "$qr_ansi"
			printf '%b提示%b: 终端宽度 %d 列 < 所需 %d 列（可能已折行），请拉宽窗口或缩小字号重扫。\n' \
				"$CYAN" "$NC" "$QR_TERM_COLS" "$ansi_cols"
			return 0
		fi
		printf '%s\n' "$qr_ansi"
		if ((QR_TERM_ROWS > 0 && QR_TERM_ROWS < ansi_rows)); then
			printf '%b提示%b: 二维码 %d 行 > 当前终端 %d 行，请按 Ctrl+滚轮 缩小字号后扫码。\n' \
				"$CYAN" "$NC" "$ansi_rows" "$QR_TERM_ROWS"
		fi
		return 0
	fi

	# auto 模式：仅在终端宽、高同时足以一屏容纳时优先输出纯空格 ANSI 码，避免普通窗口刷屏截断
	if ((QR_TERM_COLS >= ansi_cols && QR_TERM_ROWS >= ansi_rows)); then
		printf '%s\n' "$qr_ansi"
		return 0
	fi

	# 临界宽高下尝试 -m 1（省 4 列 2 行）
	if ((QR_TERM_COLS > 0 && QR_TERM_ROWS > 0)); then
		local qr_ansi_m1="" m1_cols=0 m1_rows=0
		qr_ansi_m1="$(qrencode -t ANSI -m 1 "$text")" || return 1
		_qr_measure_output "$qr_ansi_m1"
		m1_cols="$QR_OUT_COLS"
		m1_rows="$QR_OUT_ROWS"
		if ((QR_TERM_COLS >= m1_cols && QR_TERM_ROWS >= m1_rows)); then
			printf '%s\n' "$qr_ansi_m1"
			return 0
		fi
	fi

	# 常见 30~45 行高终端或非 TTY 场景默认输出紧凑模式（一屏完整显示，不滚出屏幕）
	qrencode -t ANSIUTF8 -m 2 "$text"
	printf '%b提示%b: Xshell 如扫码变形，可缩小字号执行 '\''%s --ansi'\'' 或直接复制上方链接。\n' \
		"$CYAN" "$NC" "$hint_cmd"
}

# 按终端视觉宽度对齐输出单行节点参数（中英文混排冒号严格对齐，方便对照客户端逐项填写）
# 参数: $1 字段名  $2 字段值  $3 可选颜色转义码
_info_row() {
	local label="$1" value="$2" color="${3:-}"
	local width pad_len spaces=""
	str_display_width "$label" width
	pad_len=$((28 - width))
	((pad_len < 1)) && pad_len=1
	printf -v spaces '%*s' "$pad_len" ""
	if [[ -n "$color" ]]; then
		printf '  %s%s: %b%s%b\n' "$label" "$spaces" "$color" "$value" "$NC"
	else
		printf '  %s%s: %b%s%b\n' "$label" "$spaces" "$BOLD" "$value" "$NC"
	fi
}

# 打印单个节点的中文参数卡片（字段标注客户端英文名，方便对照 v2rayN / v2rayNG / Shadowrocket / Happ / Karing）、分享链接与二维码
# 参数: $1 tag  $2 可选，传 no-qr 跳过二维码  $3 可选 user_ref（用户名或 1-based 序号）
node_print_info() {
	local tag="$1" mode="${2:-}" user_ref="${3:-}" cfg="${XRAY_CONFD_DIR}/${1}.json"
	if [[ ! -f "$cfg" ]]; then
		log_err "节点 ${tag} 不存在。"
		return 1
	fi

	# 在父 shell 预热公网 IP 缓存，避免后文 _node_connect_host 与 node_share_url 重复请求外网
	public_host_load
	case "$PUBLIC_HOST_MODE" in
	ipv4) refresh_public_ip_cache 4 ;;
	ipv6) refresh_public_ip_cache 6 ;;
	auto) refresh_public_ip_cache auto ;;
	esac

	local ntype host port idx=0 ucount=1 uname=""
	ntype="$(node_detect_type "$tag")"
	host="$(_node_connect_host "$tag")"
	port="$(jq -r '.inbounds[0].port // empty' "$cfg")"

	if declare -F proto_supports_multi_user >/dev/null 2>&1 && proto_supports_multi_user "$ntype"; then
		if declare -F node_resolve_user_index >/dev/null 2>&1; then
			idx="$(node_resolve_user_index "$tag" "$user_ref")" || {
				log_err "节点 ${tag} 中未找到用户: '${user_ref}'。"
				return 1
			}
			ucount="$(node_user_count "$tag")"
			uname="$(node_user_name_by_index "$tag" "$idx")"
		fi
	fi

	if ((ucount > 1)) && [[ -n "$uname" ]]; then
		print_header "节点详情: ${tag} [用户: ${uname}]"
	else
		print_header "节点详情: ${tag}"
	fi
	_info_row "协议 (Protocol)" "$(proto_display_name "$ntype")" "$GREEN"
	if ((ucount > 1)) && [[ -n "$uname" ]]; then
		_info_row "当前用户 (User)" "${uname} (该节点共 ${ucount} 个用户)" "$CYAN"
	fi
	_info_row "地址 (Address)" "$host"

	case "$ntype" in
	vless-reality)
		local uuid sni sid fp pbk
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' "$cfg")"
		sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // ""' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		pbk="$(_node_reality_pubkey "$tag" || true)"
		_info_row "端口 (Port)" "${port} (TCP)"
		_info_row "用户ID (UUID)" "$uuid"
		_info_row "加密 (Encryption)" "none"
		_info_row "流控 (Flow)" "xtls-rprx-vision"
		_info_row "传输协议 (Network)" "tcp (raw)"
		_info_row "传输安全 (TLS / Security)" "reality"
		_info_row "伪装域名 (SNI)" "$sni"
		_info_row "指纹 (Fingerprint)" "$fp"
		_info_row "公钥 (PublicKey)" "$pbk"
		_info_row "ShortId (shortId)" "$sid"
		_info_row "SpiderX (spiderX)" "/ (选填)"
		;;
	vless-xhttp-reality)
		local uuid sni sid fp pbk path xmode
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' "$cfg")"
		sid="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // ""' "$cfg")"
		path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$cfg")"
		xmode="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // "auto"' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		pbk="$(_node_reality_pubkey "$tag" || true)"
		_info_row "端口 (Port)" "${port} (TCP)"
		_info_row "用户ID (UUID)" "$uuid"
		_info_row "加密 (Encryption)" "none"
		_info_row "传输协议 (Network)" "xhttp"
		_info_row "路径 (Path)" "$path"
		_info_row "模式 (Mode)" "$xmode"
		_info_row "传输安全 (TLS / Security)" "reality"
		_info_row "伪装域名 (SNI)" "$sni"
		_info_row "指纹 (Fingerprint)" "$fp"
		_info_row "公钥 (PublicKey)" "$pbk"
		_info_row "ShortId (shortId)" "$sid"
		;;
	vless-xhttp-tls)
		local uuid domain path xmode fp masq
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		domain="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host' "$cfg")"
		path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$cfg")"
		xmode="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // "auto"' "$cfg")"
		fp="$(node_meta_get "$tag" '.fingerprint' 'chrome')"
		masq="$(node_meta_get "$tag" '.caddy_masq' '内置静态页')"
		_info_row "端口 (Port)" "443 (Caddy 自动 TLS -> 127.0.0.1:${port})"
		_info_row "用户ID (UUID)" "$uuid"
		_info_row "加密 (Encryption)" "none"
		_info_row "传输协议 (Network)" "xhttp"
		_info_row "伪装域名 (Host)" "$domain"
		_info_row "路径 (Path)" "$path"
		_info_row "模式 (Mode)" "$xmode"
		_info_row "传输安全 (TLS / Security)" "tls"
		_info_row "SNI (serverName)" "$domain"
		_info_row "指纹 (Fingerprint)" "$fp"
		_info_row "伪装站点 (Masquerade)" "$masq"
		;;
	hysteria2)
		local auth sni hop cert_mode pin masq insecure_desc
		auth="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].auth' "$cfg")"
		sni="$(node_meta_get "$tag" '.sni' 'bing.com')"
		hop="$(node_meta_get "$tag" '.hop_range' '未启用')"
		cert_mode="$(node_meta_get "$tag" '.cert_mode' 'self-signed')"
		pin="$(node_meta_get "$tag" '.pin_sha256' '')"
		masq="$(jq -r '.inbounds[0].streamSettings.hysteriaSettings.masquerade.url // ""' "$cfg")"
		if [[ "$cert_mode" == "self-signed" ]]; then
			insecure_desc="true (建议优先固定上方 pinSHA256)"
		else
			insecure_desc="false"
		fi
		_info_row "端口 (Port)" "${port} (UDP)"
		_info_row "端口跳跃 (Port Hopping)" "$hop"
		_info_row "认证密码 (Password)" "$auth"
		_info_row "传输安全 (TLS / Security)" "tls (${cert_mode})"
		_info_row "SNI (serverName)" "$sni"
		_info_row "ALPN (alpn)" "h3"
		[[ -n "$pin" ]] && _info_row "证书指纹 (pinSHA256)" "$pin"
		_info_row "跳过验证 (allowInsecure)" "$insecure_desc"
		_info_row "伪装站点 (Masquerade)" "$masq"
		;;
	ss2022)
		local method pass
		method="$(jq -r '.inbounds[0].settings.method' "$cfg")"
		pass="$(jq -r '.inbounds[0].settings.password' "$cfg")"
		_info_row "端口 (Port)" "${port} (TCP+UDP)"
		_info_row "加密方式 (Method)" "$method"
		_info_row "密码 (Password)" "$pass"
		;;
	socks5 | http)
		local user pass listen
		user="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].user' "$cfg")"
		pass="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].pass' "$cfg")"
		listen="$(jq -r '.inbounds[0].listen // "0.0.0.0/::"' "$cfg")"
		_info_row "监听地址 (Listen)" "$listen"
		_info_row "端口 (Port)" "$port"
		_info_row "用户名 (Username)" "$user"
		_info_row "密码 (Password)" "$pass"
		;;
	vmess-tcp)
		local uuid
		uuid="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].id' "$cfg")"
		_info_row "端口 (Port)" "${port} (TCP)"
		_info_row "用户ID (UUID)" "$uuid"
		_info_row "额外ID (AlterId)" "0 (标准 AEAD)"
		_info_row "加密方式 (Security)" "auto"
		_info_row "传输协议 (Network)" "tcp"
		_info_row "传输安全 (TLS)" "none"
		;;
	dokodemo)
		local taddr tport tnet
		taddr="$(jq -r '.inbounds[0].settings.address' "$cfg")"
		tport="$(jq -r '.inbounds[0].settings.port' "$cfg")"
		tnet="$(jq -r '.inbounds[0].settings.network // "tcp,udp"' "$cfg")"
		_info_row "本机端口 (Port)" "$port"
		_info_row "转发协议 (Network)" "$tnet"
		_info_row "目标地址 (Target Address)" "$taddr"
		_info_row "目标端口 (Target Port)" "$tport"
		;;
	esac

	local url=""
	if url="$(node_share_url "$tag" "$user_ref" 2>/dev/null)"; then
		print_line
		printf '%b%b分享链接（直接复制到客户端导入）:%b\n' "$BOLD" "$YELLOW" "$NC"
		printf '%s\n' "$url"
		if [[ "$mode" != "no-qr" ]]; then
			local qr_hint="xr qr ${tag}"
			if ((ucount > 1)) && [[ -n "$uname" ]]; then
				qr_hint="xr qr ${tag} ${uname}"
			fi
			printf '\n%b%b客户端扫码导入:%b\n' "$BOLD" "$YELLOW" "$NC"
			print_qr_text "$url" "auto" "$qr_hint"
		fi
		if ((ucount > 1)) && [[ -z "$user_ref" ]]; then
			print_line
			printf '%b提示%b: 该节点共有 %d 个用户，查看其他用户请用: xr user info %s <用户名>\n' "$CYAN" "$NC" "$ucount" "$tag"
		fi
		print_line
		printf '%b快速导入%b:\n' "$CYAN" "$NC"
		printf '  %b电脑端 %b: 复制上方链接，在 v2rayN 中按 Ctrl+V 粘贴导入\n' "$BOLD" "$NC"
		printf '  %b手机端 %b: 扫码或点「+」从剪贴板导入，然后开启代理\n' "$BOLD" "$NC"
		printf '\n%b推荐客户端%b（请保持内核较新）:\n' "$CYAN" "$NC"
		printf '  %b桌面端 %b: v2rayN / Karing (Windows / macOS / Linux)\n' "$BOLD" "$NC"
		printf '  %bAndroid%b: v2rayNG / Karing\n' "$BOLD" "$NC"
		printf '  %biOS    %b: Shadowrocket / Happ / Karing\n' "$BOLD" "$NC"
		printf '\n%b速度慢/怕被墙？推荐使用 JMS CN2 GIA 高速线路:%b %bhttps://www.itblogcn.com/article/1012.html%b\n' "$YELLOW" "$NC" "$CYAN" "$NC"
	fi
}

# 批量导出全部节点（含多用户）的客户端分享链接，自动跳过无客户端链接的端口转发节点
# 参数: $1 可选，传 base64 输出 Base64 订阅编码文本；默认逐行明文输出
# 返回: 0 成功导出至少 1 条 / 1 无可导出链接
nodes_export_urls() {
	local fmt="${1:-plain}"
	public_host_load
	case "$PUBLIC_HOST_MODE" in
	ipv4) refresh_public_ip_cache 4 ;;
	ipv6) refresh_public_ip_cache 6 ;;
	auto) refresh_public_ip_cache auto ;;
	esac

	local urls=() tag ntype ucnt i u
	while IFS= read -r tag; do
		[[ -n "$tag" ]] || continue
		ntype="$(node_detect_type "$tag")"
		if declare -F proto_supports_multi_user >/dev/null 2>&1 && proto_supports_multi_user "$ntype" && declare -F node_user_count >/dev/null 2>&1; then
			ucnt="$(node_user_count "$tag")"
			for ((i = 1; i <= ucnt; i++)); do
				if u="$(node_share_url "$tag" "$i" 2>/dev/null)" && [[ -n "$u" ]]; then
					urls+=("$u")
				fi
			done
		else
			if u="$(node_share_url "$tag" 2>/dev/null)" && [[ -n "$u" ]]; then
				urls+=("$u")
			fi
		fi
	done < <(list_node_tags)

	if ((${#urls[@]} == 0)); then
		log_warn "当前没有可导出的客户端分享链接。"
		return 1
	fi

	if [[ "$fmt" == "base64" ]]; then
		printf '%s\n' "${urls[@]}" | base64 | tr -d '\r\n'
		printf '\n'
	else
		printf '%s\n' "${urls[@]}"
	fi
	return 0
}

# 以表格形式列出全部节点概览
nodes_print_table() {
	local tags=() t
	while IFS= read -r t; do
		[[ -n "$t" ]] && tags+=("$t")
	done < <(list_node_tags)

	if ((${#tags[@]} == 0)); then
		log_warn "当前尚未配置任何节点，请运行 'xr add' 添加。"
		return 0
	fi

	local rows=("序号"$'\t'"节点名称 (Tag)"$'\t'"协议类型"$'\t'"对外端口"$'\t'"摘要说明")
	local idx=1 cfg ntype port summary
	for t in "${tags[@]}"; do
		cfg="${XRAY_CONFD_DIR}/${t}.json"
		ntype="$(node_detect_type "$t")"
		port="$(jq -r '.inbounds[0].port // "-"' "$cfg")"
		summary=""
		case "$ntype" in
		vless-reality)
			summary="SNI: $(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // "-"' "$cfg")"
			port="${port}/tcp"
			;;
		vless-xhttp-reality)
			summary="SNI: $(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // "-"' "$cfg")"
			port="${port}/tcp"
			;;
		vless-xhttp-tls)
			summary="域名: $(jq -r '.inbounds[0].streamSettings.xhttpSettings.host // "-"' "$cfg")"
			port="443/tcp"
			;;
		hysteria2)
			local hop
			hop="$(node_meta_get "$t" '.hop_range' '')"
			summary="伪装站+QUIC"
			[[ -n "$hop" ]] && summary="跳跃:${hop}"
			port="${port}/udp"
			;;
		ss2022)
			summary="$(jq -r '.inbounds[0].settings.method // "-"' "$cfg")"
			port="${port}/tcp+udp"
			;;
		socks5 | http)
			local listen
			listen="$(jq -r '.inbounds[0].listen // "公网"' "$cfg")"
			summary="监听:${listen}"
			;;
		vmess-tcp)
			summary="老客户端兼容"
			port="${port}/tcp"
			;;
		dokodemo)
			summary="-> $(jq -r '.inbounds[0].settings.address' "$cfg"):$(jq -r '.inbounds[0].settings.port' "$cfg")"
			;;
		esac
		if declare -F node_user_count >/dev/null 2>&1; then
			local ucnt
			ucnt="$(node_user_count "$t")"
			((ucnt > 1)) && summary="${summary} (${ucnt}人)"
		fi
		rows+=("${idx}"$'\t'"${t}"$'\t'"${ntype}"$'\t'"${port}"$'\t'"${summary}")
		((idx += 1))
	done
	printf '\n'
	print_table "${rows[@]}"
}
