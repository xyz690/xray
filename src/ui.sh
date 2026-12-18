# 节点增删改、路由、BBR、更新、卸载与交互式主菜单模块（被 source 时无副作用）

# 选择单个已配置节点（若仅 1 个自动选中，否则弹出编号列表让用户选择）
# 参数: $1 可选，用户直接传入的 tag
# 输出: 选中的 tag
_select_node_tag() {
	local given="${1:-}"
	if [[ -n "$given" ]]; then
		if node_exists "$given"; then
			printf '%s\n' "$given"
			return 0
		fi
		log_err "未找到名为 '${given}' 的节点。"
		return 1
	fi

	local tags=() t
	while IFS= read -r t; do
		[[ -n "$t" ]] && tags+=("$t")
	done < <(list_node_tags)

	if ((${#tags[@]} == 0)); then
		log_warn "当前尚未配置任何节点。"
		return 1
	fi
	if ((${#tags[@]} == 1)); then
		printf '%s\n' "${tags[0]}"
		return 0
	fi

	nodes_print_table >&2
	local choice
	choice="$(prompt_input "请输入节点序号 (1-${#tags[@]}) 或节点名称" "1")"
	if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#tags[@]})); then
		printf '%s\n' "${tags[$((choice - 1))]}"
		return 0
	fi
	if node_exists "$choice"; then
		printf '%s\n' "$choice"
		return 0
	fi
	log_err "无效选择: ${choice}"
	return 1
}

# 交互式选择端口（检查格式与本机/已有配置冲突，给出清晰原因）
# 参数: $1 提示词  $2 默认端口  $3 协议(tcp|udp|both)  $4 是否允许自动跳过交互(0/1)
#       $5 可选，允许保持不变的原端口（修改已有节点端口时传入）  $6 可选，排除不计冲突的节点 tag
# 输出: 选中的端口号（用户输入 0 取消时返回 1）
_resolve_port() {
	local label="$1" default_port="$2" proto="${3:-tcp}" auto="${4:-0}" allow_port="${5:-}" exclude_tag="${6:-}"
	local port="$default_port" owner

	if ((auto == 1)); then
		if is_valid_port "$port" && { [[ -n "$allow_port" && "$port" == "$allow_port" ]] || { ! is_port_in_use "$port" "$proto" && ! is_port_configured "$port" "$exclude_tag"; }; }; then
			printf '%s\n' "$port"
			return 0
		fi
		pick_random_port
		return 0
	fi

	while true; do
		if [[ -z "$allow_port" || "$port" != "$allow_port" ]]; then
			if is_port_in_use "$port" "$proto"; then
				owner="$(port_owner_desc "$port" "$proto")"
				log_warn "默认端口 ${port}/${proto} 已被进程 (${owner:-未知}) 占用，已自动推荐高位空闲端口。" >&2
				default_port="$(pick_random_port)"
				port="$default_port"
			elif is_port_configured "$port" "$exclude_tag"; then
				log_warn "端口 ${port} 已被现有 Xray 节点占用，已自动推荐高位空闲端口。" >&2
				default_port="$(pick_random_port)"
				port="$default_port"
			fi
		fi

		port="$(prompt_input "$label" "$default_port")"
		if [[ -n "$allow_port" && "$port" == "0" ]]; then
			return 1
		fi
		if ! is_valid_port "$port"; then
			log_warn "端口号必须是 1-65535 之间的整数，请重新输入。" >&2
			port="$default_port"
			continue
		fi
		if [[ -n "$allow_port" && "$port" == "$allow_port" ]]; then
			printf '%s\n' "$port"
			return 0
		fi
		if is_port_in_use "$port" "$proto"; then
			owner="$(port_owner_desc "$port" "$proto")"
			log_warn "端口 ${port}/${proto} 正被 (${owner:-未知进程}) 占用，请换一个端口或先停止该服务。" >&2
			default_port="$(pick_random_port)"
			port="$default_port"
			continue
		fi
		if is_port_configured "$port" "$exclude_tag"; then
			log_warn "端口 ${port} 已被现有 Xray 节点使用，请选择其他端口。" >&2
			default_port="$(pick_random_port)"
			port="$default_port"
			continue
		fi
		printf '%s\n' "$port"
		return 0
	done
}

# 应用节点变更后的通用收尾：同步端口跳跃、防火墙与重启 Xray
_apply_runtime_changes() {
	local quiet="${1:-}"
	porthop_sync || true
	firewall_sync "$quiet" || true
	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		if ! svc_action restart xray; then
			log_err "重启 xray.service 失败，请执行 'xr doctor' 排查。"
			return 1
		fi
	fi
	return 0
}

# 添加新节点（支持全交互向导，也支持命令行参数一键创建）
# 用法: cmd_add [proto] [--tag NAME] [--port N] [--sni DOMAIN] [--fp FP] [--domain D] [--path P]
#               [--masq URL] [--hop START-END] [--cert FILE --key FILE] [--method M]
#               [--user U] [--pass P] [--listen ADDR] [--target HOST:PORT] [--network tcp,udp] [--auto] [--no-qr] [--no-check]
# shellcheck disable=SC2120
cmd_add() {
	local proto="" opt_tag="" opt_port="" opt_sni="" opt_fp="" opt_domain="" opt_path=""
	local opt_masq="" opt_hop="" opt_cert="" opt_key="" opt_method="" opt_user="" opt_pass=""
	local opt_listen="" opt_target="" opt_net="" opt_auto=0 opt_no_qr=0 opt_no_check=0

	if (($# > 0)) && [[ "$1" != --* ]]; then
		proto="$(normalize_proto_name "$1")" || {
			log_err "不支持的协议: $1（支持: ${PROTO_LIST[*]}）"
			return 1
		}
		shift
	fi

	while (($# > 0)); do
		case "$1" in
		--tag) opt_tag="$2"; shift 2 ;;
		--port) opt_port="$2"; shift 2 ;;
		--sni) opt_sni="$2"; shift 2 ;;
		--fp) opt_fp="$2"; shift 2 ;;
		--domain) opt_domain="$2"; shift 2 ;;
		--path) opt_path="$2"; shift 2 ;;
		--masq) opt_masq="$2"; shift 2 ;;
		--hop) opt_hop="$2"; shift 2 ;;
		--cert) opt_cert="$2"; shift 2 ;;
		--key) opt_key="$2"; shift 2 ;;
		--method) opt_method="$2"; shift 2 ;;
		--user) opt_user="$2"; shift 2 ;;
		--pass) opt_pass="$2"; shift 2 ;;
		--listen) opt_listen="$2"; shift 2 ;;
		--target) opt_target="$2"; shift 2 ;;
		--network) opt_net="$2"; shift 2 ;;
		--auto) opt_auto=1; shift ;;
		--no-qr) opt_no_qr=1; shift ;;
		--no-check) opt_no_check=1; shift ;;
		*) log_err "未知参数: $1"; return 1 ;;
		esac
	done

	# 未指定协议时弹出分组菜单供用户选择
	if [[ -z "$proto" ]]; then
		print_header "选择要添加的代理协议"
		printf '%b【抗封锁公网协议（推荐公网科学上网使用）】%b\n' "$GREEN" "$NC"
		printf '  1. %s\n' "$(proto_display_name vless-reality)"
		printf '  2. %s\n' "$(proto_display_name vless-xhttp-reality)"
		printf '  3. %s\n' "$(proto_display_name vless-xhttp-tls)"
		printf '  4. %s\n' "$(proto_display_name hysteria2)"
		printf '\n%b【内网 / 中转 / 兼容协议（非抗封锁，请勿直接暴露公网过墙）】%b\n' "$YELLOW" "$NC"
		printf '  5. %s\n' "$(proto_display_name ss2022)"
		printf '  6. %s\n' "$(proto_display_name socks5)"
		printf '  7. %s\n' "$(proto_display_name http)"
		printf '  8. %s\n' "$(proto_display_name vmess-tcp)"
		printf '  9. %s\n' "$(proto_display_name dokodemo)"
		print_line

		local sel
		sel="$(prompt_input "请选择协议编号 (1-9)" "1")"
		if [[ "$sel" =~ ^[1-9]$ ]]; then
			proto="${PROTO_LIST[$((sel - 1))]}"
		else
			log_err "无效编号: ${sel}"
			return 1
		fi
	fi

	local tag="" port="" inbound_json="" meta_json=""

	case "$proto" in
	vless-reality)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			port="$(_resolve_port "监听端口 (推荐 443)" "443" "tcp" "$opt_auto")"
		fi

		local sni="$opt_sni" fp="${opt_fp:-chrome}"
		if [[ -z "$sni" ]]; then
			local default_sni
			default_sni="$(pick_best_reality_target)"
			if ((opt_auto == 1)); then
				sni="$default_sni"
			else
				printf '%b提示%b: 直接回车使用默认伪装域名即可。\n' "$CYAN" "$NC"
				sni="$(prompt_input "REALITY 伪装目标域名 (SNI)" "$default_sni")"
			fi
		fi
		is_valid_domain "$sni" || { log_err "无效域名: ${sni}"; return 1; }

		local uuid sid
		uuid="$(gen_uuid)"
		sid="$(gen_random_hex 4)"
		gen_x25519_keypair || return 1

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		inbound_json="$(build_inbound_vless_reality "$tag" "$port" "$uuid" "$sni" "$X25519_PRIVATE_KEY" "$sid")"
		meta_json="$(jq -nc \
			--arg type "$proto" \
			--arg pbk "$X25519_PUBLIC_KEY" \
			--arg fp "$fp" \
			'{type:$type, public_key:$pbk, fingerprint:$fp}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		if [[ "$port" != "443" ]]; then
			log_info "云安全组请同步放行端口: ${YELLOW}${port}/tcp${NC}（默认全放行 VPS 忽略）"
		fi
		;;

	vless-xhttp-reality)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port)"
			port="$(_resolve_port "监听端口" "$def_p" "tcp" "$opt_auto")"
		fi

		local sni="$opt_sni" fp="${opt_fp:-chrome}" path="$opt_path"
		if [[ -z "$sni" ]]; then
			local default_sni
			default_sni="$(pick_best_reality_target)"
			if ((opt_auto == 1)); then
				sni="$default_sni"
			else
				sni="$(prompt_input "REALITY 伪装目标域名 (SNI)" "$default_sni")"
			fi
		fi
		is_valid_domain "$sni" || { log_err "无效域名: ${sni}"; return 1; }

		if [[ -z "$path" ]]; then
			local def_path
			def_path="/$(gen_random_alnum 10)"
			if ((opt_auto == 1)); then
				path="$def_path"
			else
				path="$(prompt_input "XHTTP 请求路径" "$def_path")"
			fi
		fi
		[[ "$path" == /* ]] || path="/${path}"

		local uuid sid
		uuid="$(gen_uuid)"
		sid="$(gen_random_hex 4)"
		gen_x25519_keypair || return 1

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		inbound_json="$(build_inbound_vless_xhttp_reality "$tag" "$port" "$uuid" "$sni" "$X25519_PRIVATE_KEY" "$sid" "$path" "auto")"
		meta_json="$(jq -nc \
			--arg type "$proto" \
			--arg pbk "$X25519_PUBLIC_KEY" \
			--arg fp "$fp" \
			'{type:$type, public_key:$pbk, fingerprint:$fp}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		;;

	vless-xhttp-tls)
		local domain="$opt_domain" path="$opt_path" masq="$opt_masq" fp="${opt_fp:-chrome}"
		if [[ -z "$domain" ]]; then
			domain="$(prompt_input "请输入已解析到本机的域名（如 sub.example.com）" "")"
		fi
		is_valid_domain "$domain" || { log_err "域名格式无效: ${domain}"; return 1; }
		[[ -z "${XRAYCTL_OFFLINE:-}" ]] && check_domain_dns "$domain" || true

		# 检查 443 端口冲突（若已有直听 443 的 Xray 节点，Caddy 无法同时占用 443/tcp，主动引导一键迁移避免留下坏节点）
		local conflict_tag=""
		if conflict_tag="$(find_node_by_port "443" 2>/dev/null)"; then
			log_warn "检测到现有 Xray 节点 '${conflict_tag}' 已占用 443 端口，而 Caddy 自动申请 HTTPS 证书必须独占 443/tcp。"
			if ((opt_auto == 1)); then
				log_err "443 端口被节点 '${conflict_tag}' 占用，请先执行 'xr edit ${conflict_tag}' 更换端口或删除该节点后再添加 VLESS-XHTTP-TLS。"
				return 1
			fi
			local new_alt_port
			new_alt_port="$(pick_random_port)"
			if prompt_confirm "是否自动将冲突节点 '${conflict_tag}' 迁移至高位空闲端口 ${new_alt_port} 以释放 443？" "y"; then
				local c_cfg="${XRAY_CONFD_DIR}/${conflict_tag}.json"
				local c_meta="${XRAY_META_DIR}/${conflict_tag}.json"
				local c_inbound c_meta_json
				c_inbound="$(jq --argjson p "$new_alt_port" '.inbounds[0].port = $p' "$c_cfg")"
				if [[ -f "$c_meta" ]]; then
					c_meta_json="$(cat "$c_meta")"
				else
					c_meta_json="$(jq -nc --arg t "$(node_detect_type "$conflict_tag")" '{type:$t}')"
				fi
				write_node_atomic "$conflict_tag" "$c_inbound" "$c_meta_json" || return 1
				_apply_runtime_changes quiet || true
				log_ok "已将节点 '${conflict_tag}' 迁移至 ${new_alt_port}/tcp（请同步更新客户端端口与云安全组）"
			else
				log_info "已取消添加 VLESS-XHTTP-TLS（你也可先手动运行 'xr edit ${conflict_tag}' 修改其端口后再重试）。"
				return 1
			fi
		fi

		if [[ -z "$path" ]]; then
			local def_path
			def_path="/$(gen_random_alnum 10)"
			if ((opt_auto == 1)); then
				path="$def_path"
			else
				path="$(prompt_input "XHTTP 路径" "$def_path")"
			fi
		fi
		[[ "$path" == /* ]] || path="/${path}"

		if ((opt_auto == 0)) && [[ -z "$masq" ]]; then
			masq="$(prompt_input "伪装反代目标网站（留空使用内置静态页，示例 https://www.bing.com）" "")"
		fi

		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效内部端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			port="$(pick_random_port 20000 45000)"
		fi

		# 按需安装 Caddy（仅在非沙箱环境下载，沙箱环境跳过外网下载）
		if [[ -z "${XRAYCTL_PREFIX:-}" ]]; then
			caddy_ensure_installed || return 1
		fi

		local uuid
		uuid="$(gen_uuid)"
		tag="${opt_tag:-$(gen_unique_tag "$proto" "${domain//./-}")}"
		inbound_json="$(build_inbound_vless_xhttp_tls "$tag" "$port" "$uuid" "$domain" "$path" "auto")"
		meta_json="$(jq -nc \
			--arg type "$proto" \
			--arg domain "$domain" \
			--arg fp "$fp" \
			--arg masq "${masq:-内置静态页}" \
			'{type:$type, domain:$domain, fingerprint:$fp, caddy_masq:$masq}')"

		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		if ! caddy_write_xhttp_site "$tag" "$domain" "$path" "$port" "$masq"; then
			remove_node_files "$tag"
			return 1
		fi
		caddy_apply || log_warn "Caddy 启动或重载返回异常，请使用 'xr doctor' 检查 80/443 端口与域名解析。"
		;;

	hysteria2)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port 10000 40000)"
			port="$(_resolve_port "Hysteria2 UDP 监听端口" "$def_p" "udp" "$opt_auto")"
		fi

		local password="${opt_pass:-$(gen_random_alnum 20)}"
		local masq="${opt_masq:-$HY2_DEFAULT_MASQ_URL}"
		local sni="${opt_sni:-bing.com}"
		local hop="$opt_hop"
		local cert_mode="self-signed" cert_file="" key_file="" pin_sha256="" domain=""

		if ((opt_auto == 0)); then
			if [[ -z "$opt_pass" ]]; then
				password="$(prompt_input "认证密码" "$password")"
			fi
			if [[ -z "$opt_masq" ]]; then
				masq="$(prompt_input "伪装反代站点 URL" "$masq")"
			fi
			if [[ -z "$opt_cert" && -z "$opt_key" ]]; then
				printf '证书模式:\n  1. 自动生成自签名证书 + pinSHA256（推荐新手，无需域名）\n  2. 使用已有域名证书文件（需提供 cert/key 路径与域名）\n'
				local cm
				cm="$(prompt_input "请选择证书模式 (1-2)" "1")"
				if [[ "$cm" == "2" ]]; then
					cert_mode="custom"
					domain="$(prompt_input "证书对应域名" "")"
					sni="$domain"
					opt_cert="$(prompt_input "证书文件路径 (.crt/.pem)" "")"
					opt_key="$(prompt_input "私钥文件路径 (.key)" "")"
				else
					sni="$(prompt_input "自签名证书伪装 SNI" "$sni")"
				fi
			fi
			if [[ -z "$hop" ]]; then
				if prompt_confirm "是否启用 UDP 端口跳跃（防运营商限速，有云安全组需放行对应端口段）？" "y"; then
					hop="$(prompt_input "端口跳跃范围（格式: 起始-结束）" "20000-50000")"
				fi
			fi
		fi

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"

		if [[ -n "$opt_cert" || -n "$opt_key" ]]; then
			[[ -f "$opt_cert" && -f "$opt_key" ]] || { log_err "指定的证书或私钥文件不存在。"; return 1; }
			cert_mode="custom"
			cert_file="$opt_cert"
			key_file="$opt_key"
			[[ -n "$opt_domain" ]] && domain="$opt_domain"
			[[ -n "$domain" ]] && sni="$domain"
		else
			generate_hy2_self_signed_cert "$tag" "$sni" || return 1
			cert_file="$HY2_CERT_FILE"
			key_file="$HY2_KEY_FILE"
			pin_sha256="$HY2_PIN_SHA256"
		fi

		if [[ -n "$hop" ]]; then
			is_valid_port_range "$hop" || { log_err "无效的端口跳跃范围: ${hop}"; return 1; }
		fi

		inbound_json="$(build_inbound_hysteria2 "$tag" "$port" "$password" "$cert_file" "$key_file" "$masq")"
		meta_json="$(jq -nc \
			--arg type "$proto" \
			--arg domain "$domain" \
			--arg sni "$sni" \
			--arg hop "$hop" \
			--arg cert_mode "$cert_mode" \
			--arg pin "$pin_sha256" \
			'{type:$type, domain:$domain, sni:$sni, hop_range:$hop, cert_mode:$cert_mode, pin_sha256:$pin}')"

		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		if [[ -n "$hop" ]]; then
			porthop_set_rule "$tag" "$hop" "$port" || true
		fi
		;;

	ss2022)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port)"
			port="$(_resolve_port "Shadowsocks-2022 监听端口" "$def_p" "both" "$opt_auto")"
		fi

		local method="${opt_method:-2022-blake3-aes-128-gcm}"
		if ((opt_auto == 0)) && [[ -z "$opt_method" ]]; then
			printf '加密方式:\n  1. 2022-blake3-aes-128-gcm（推荐，速度快）\n  2. 2022-blake3-aes-256-gcm\n  3. 2022-blake3-chacha20-poly1305\n'
			local msel
			msel="$(prompt_input "请选择加密方式 (1-3)" "1")"
			case "$msel" in
			2) method="2022-blake3-aes-256-gcm" ;;
			3) method="2022-blake3-chacha20-poly1305" ;;
			*) method="2022-blake3-aes-128-gcm" ;;
			esac
		fi
		local password="${opt_pass:-$(gen_ss2022_password "$method")}"

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		inbound_json="$(build_inbound_ss2022 "$tag" "$port" "$method" "$password")"
		meta_json="$(jq -nc --arg type "$proto" '{type:$type}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		;;

	socks5 | http)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port)"
			port="$(_resolve_port "${proto^^} 监听端口" "$def_p" "both" "$opt_auto")"
		fi

		local user="${opt_user:-user$(gen_random_alnum 6)}"
		local pass="${opt_pass:-$(gen_random_alnum 16)}"
		local listen="$opt_listen"
		if ((opt_auto == 0)); then
			[[ -z "$opt_user" ]] && user="$(prompt_input "认证用户名" "$user")"
			[[ -z "$opt_pass" ]] && pass="$(prompt_input "认证密码" "$pass")"
			if [[ -z "$opt_listen" ]]; then
				if prompt_confirm "是否仅监听本机回环 (127.0.0.1，更安全)？选 N 将监听公网" "n"; then
					listen="127.0.0.1"
				fi
			fi
		fi

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		if [[ "$proto" == "socks5" ]]; then
			inbound_json="$(build_inbound_socks5 "$tag" "$port" "$user" "$pass" "$listen")"
		else
			inbound_json="$(build_inbound_http "$tag" "$port" "$user" "$pass" "$listen")"
		fi
		meta_json="$(jq -nc --arg type "$proto" '{type:$type}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		;;

	vmess-tcp)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port)"
			port="$(_resolve_port "VMess-TCP 监听端口" "$def_p" "tcp" "$opt_auto")"
		fi
		local uuid
		uuid="$(gen_uuid)"
		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		inbound_json="$(build_inbound_vmess_tcp "$tag" "$port" "$uuid")"
		meta_json="$(jq -nc --arg type "$proto" '{type:$type}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		;;

	dokodemo)
		if [[ -n "$opt_port" ]]; then
			is_valid_port "$opt_port" || { log_err "无效监听端口: ${opt_port}"; return 1; }
			port="$opt_port"
		else
			local def_p
			def_p="$(pick_random_port)"
			port="$(_resolve_port "本机监听端口" "$def_p" "both" "$opt_auto")"
		fi

		local target_addr="" target_port="" net="${opt_net:-tcp,udp}"
		if [[ -n "$opt_target" ]]; then
			target_port="${opt_target##*:}"
			target_addr="${opt_target%:*}"
			target_addr="${target_addr#[}"
			target_addr="${target_addr%]}"
		else
			target_addr="$(prompt_input "目标服务器 IP 或域名" "")"
			target_port="$(prompt_input "目标服务器端口" "443")"
			net="$(prompt_input "转发协议类型 (tcp / udp / tcp,udp)" "tcp,udp")"
		fi
		[[ -n "$target_addr" ]] || { log_err "目标地址不能为空。"; return 1; }
		is_valid_port "$target_port" || { log_err "无效目标端口: ${target_port}"; return 1; }

		tag="${opt_tag:-$(gen_unique_tag "$proto" "$port")}"
		inbound_json="$(build_inbound_dokodemo "$tag" "$port" "$target_addr" "$target_port" "$net")"
		meta_json="$(jq -nc --arg type "$proto" '{type:$type}')"
		write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
		;;
	esac

	_apply_runtime_changes || true
	log_ok "节点 ${tag} 创建成功！"
	if ((opt_no_qr == 1)); then
		node_print_info "$tag" "no-qr"
	else
		node_print_info "$tag"
	fi
	if ((opt_no_check == 0)); then
		doctor_post_node_check "$tag" "$opt_auto"
	fi
}

# 修改已有节点常用参数（端口、UUID/密码、SNI/伪装等）
# 参数: $1 可选 tag
cmd_edit() {
	local tag
	tag="$(_select_node_tag "${1:-}")" || return 1
	local cfg="${XRAY_CONFD_DIR}/${tag}.json"
	local meta="${XRAY_META_DIR}/${tag}.json"
	local ntype
	ntype="$(node_detect_type "$tag")"

	local inbound_json meta_json
	inbound_json="$(cat "$cfg")"
	if [[ -f "$meta" ]]; then
		meta_json="$(cat "$meta")"
	else
		meta_json="$(jq -nc --arg t "$ntype" '{type:$t}')"
	fi

	print_header "修改节点: ${tag} (${ntype})"
	if [[ "$ntype" == "vless-xhttp-tls" ]]; then
		printf '  1. 修改内部监听端口（公网固定由 Caddy 443 入口提供）\n'
	else
		printf '  1. 修改监听端口\n'
	fi
	case "$ntype" in
	vless-reality)
		printf '  2. 重置 UUID\n'
		printf '  3. 修改伪装域名 (SNI) / uTLS 指纹\n'
		printf '  4. 重新生成 REALITY 密钥对与 ShortId\n'
		;;
	vless-xhttp-reality)
		printf '  2. 重置 UUID\n'
		printf '  3. 修改伪装域名 (SNI) / XHTTP 路径\n'
		printf '  4. 重新生成 REALITY 密钥对与 ShortId\n'
		;;
	vless-xhttp-tls)
		printf '  2. 重置 UUID\n'
		printf '  3. 修改 XHTTP 路径或伪装站点\n'
		;;
	hysteria2)
		printf '  2. 修改认证密码\n'
		printf '  3. 修改/关闭 UDP 端口跳跃范围\n'
		printf '  4. 修改伪装反代站点\n'
		;;
	ss2022)
		printf '  2. 重新生成密钥\n'
		;;
	socks5 | http)
		printf '  2. 修改用户名与密码\n'
		;;
	vmess-tcp)
		printf '  2. 重置 UUID\n'
		;;
	dokodemo)
		printf '  2. 修改转发目标地址与端口\n'
		;;
	esac
	if proto_supports_multi_user "$ntype"; then
		local ucnt
		ucnt="$(node_user_count "$tag")"
		printf '  5. 管理节点多用户（当前 %d 个用户：查看 / 添加 / 删除）\n' "$ucnt"
	fi
	printf '  0. 返回\n'

	local op
	op="$(prompt_input "请选择要修改的项目" "0")"
	[[ "$op" == "0" ]] && return 0

	local edited_user=""
	case "$op" in
	1)
		local cur_port new_port check_proto="tcp"
		cur_port="$(jq -r '.inbounds[0].port' <<<"$inbound_json")"
		[[ "$ntype" == "hysteria2" ]] && check_proto="udp"
		if ! new_port="$(_resolve_port "新的监听端口 (当前 ${cur_port}，输入 0 取消)" "$cur_port" "$check_proto" 0 "$cur_port" "$tag")"; then
			log_info "已取消修改端口。"
			return 0
		fi
		if [[ "$new_port" == "$cur_port" ]]; then
			log_info "监听端口保持 ${cur_port} 未变更。"
			return 0
		fi
		inbound_json="$(jq --argjson p "$new_port" '.inbounds[0].port = $p' <<<"$inbound_json")"
		if [[ "$ntype" == "hysteria2" ]]; then
			local cur_hop
			cur_hop="$(jq -r '.hop_range // empty' <<<"$meta_json")"
			[[ -n "$cur_hop" ]] && porthop_set_rule "$tag" "$cur_hop" "$new_port"
		fi
		if [[ "$ntype" == "vless-xhttp-tls" ]]; then
			local dom pth msq
			dom="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host' <<<"$inbound_json")"
			pth="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' <<<"$inbound_json")"
			msq="$(jq -r '.caddy_masq // empty' <<<"$meta_json")"
			[[ "$msq" == "内置静态页" ]] && msq=""
			caddy_write_xhttp_site "$tag" "$dom" "$pth" "$new_port" "$msq" || return 1
			caddy_apply || true
		fi
		;;
	2)
		local target_idx=0 target_uname=""
		if proto_supports_multi_user "$ntype"; then
			local cur_ucnt
			cur_ucnt="$(node_user_count "$tag")"
			if ((cur_ucnt > 1)); then
				edited_user="$(_select_node_user "$tag" "")" || return 1
				target_idx="$(node_resolve_user_index "$tag" "$edited_user")" || return 1
				target_uname="$(node_user_name_by_index "$tag" "$target_idx")"
			fi
		fi
		case "$ntype" in
		vless-reality | vless-xhttp-reality | vless-xhttp-tls | vmess-tcp)
			local new_uuid
			new_uuid="$(gen_uuid)"
			inbound_json="$(jq --argjson i "$target_idx" --arg u "$new_uuid" '.inbounds[0].settings.clients[$i].id = $u' <<<"$inbound_json")"
			log_info "已为用户 ${target_uname:-default} 生成新 UUID: ${new_uuid}"
			;;
		hysteria2)
			local new_pw
			new_pw="$(prompt_input "新的认证密码${target_uname:+ (用户 ${target_uname})}" "$(gen_random_alnum 20)")"
			inbound_json="$(jq --argjson i "$target_idx" --arg p "$new_pw" '.inbounds[0].settings.clients[$i].auth = $p' <<<"$inbound_json")"
			;;
		ss2022)
			local method new_pw
			method="$(jq -r '.inbounds[0].settings.method' <<<"$inbound_json")"
			new_pw="$(gen_ss2022_password "$method")"
			inbound_json="$(jq --arg p "$new_pw" '.inbounds[0].settings.password = $p' <<<"$inbound_json")"
			log_info "已生成新 SS-2022 密钥: ${new_pw}"
			;;
		socks5 | http)
			local new_u new_p
			new_u="$(prompt_input "新的用户名" "$(jq -r --argjson i "$target_idx" '.inbounds[0].settings.accounts[$i].user' <<<"$inbound_json")")"
			new_p="$(prompt_input "新的密码" "$(gen_random_alnum 16)")"
			inbound_json="$(jq --argjson i "$target_idx" --arg u "$new_u" --arg p "$new_p" '.inbounds[0].settings.accounts[$i] = {user:$u, pass:$p}' <<<"$inbound_json")"
			edited_user="$new_u"
			;;
		dokodemo)
			local new_addr new_tport
			new_addr="$(prompt_input "新的目标地址" "$(jq -r '.inbounds[0].settings.address' <<<"$inbound_json")")"
			new_tport="$(prompt_input "新的目标端口" "$(jq -r '.inbounds[0].settings.port' <<<"$inbound_json")")"
			is_valid_port "$new_tport" || { log_err "无效端口: ${new_tport}"; return 1; }
			inbound_json="$(jq --arg a "$new_addr" --argjson p "$new_tport" '.inbounds[0].settings.address = $a | .inbounds[0].settings.port = $p' <<<"$inbound_json")"
			;;
		esac
		;;
	3)
		case "$ntype" in
		vless-reality)
			local cur_sni new_sni cur_fp new_fp
			cur_sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' <<<"$inbound_json")"
			cur_fp="$(jq -r '.fingerprint // "chrome"' <<<"$meta_json")"
			new_sni="$(prompt_input "新的伪装目标域名 (SNI)" "$cur_sni")"
			is_valid_domain "$new_sni" || { log_err "无效域名: ${new_sni}"; return 1; }
			new_fp="$(prompt_input "新的 uTLS 指纹 (chrome/firefox/safari/edge/randomized)" "$cur_fp")"
			inbound_json="$(jq --arg s "$new_sni" --arg t "${new_sni}:443" \
				'.inbounds[0].streamSettings.realitySettings.target = $t | .inbounds[0].streamSettings.realitySettings.serverNames = [$s]' <<<"$inbound_json")"
			meta_json="$(jq --arg fp "$new_fp" '.fingerprint = $fp' <<<"$meta_json")"
			;;
		vless-xhttp-reality)
			local cur_sni new_sni cur_path new_path
			cur_sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' <<<"$inbound_json")"
			cur_path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' <<<"$inbound_json")"
			new_sni="$(prompt_input "新的伪装目标域名 (SNI)" "$cur_sni")"
			is_valid_domain "$new_sni" || { log_err "无效域名: ${new_sni}"; return 1; }
			new_path="$(prompt_input "新的 XHTTP 路径" "$cur_path")"
			[[ "$new_path" == /* ]] || new_path="/${new_path}"
			inbound_json="$(jq --arg s "$new_sni" --arg t "${new_sni}:443" --arg p "$new_path" \
				'.inbounds[0].streamSettings.realitySettings.target = $t | .inbounds[0].streamSettings.realitySettings.serverNames = [$s] | .inbounds[0].streamSettings.xhttpSettings.path = $p' <<<"$inbound_json")"
			;;
		vless-xhttp-tls)
			local cur_path new_path dom int_port new_masq
			dom="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.host' <<<"$inbound_json")"
			cur_path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' <<<"$inbound_json")"
			int_port="$(jq -r '.inbounds[0].port' <<<"$inbound_json")"
			new_path="$(prompt_input "新的 XHTTP 路径" "$cur_path")"
			[[ "$new_path" == /* ]] || new_path="/${new_path}"
			new_masq="$(prompt_input "新的伪装反代站点（留空恢复内置静态页）" "")"
			inbound_json="$(jq --arg p "$new_path" '.inbounds[0].streamSettings.xhttpSettings.path = $p' <<<"$inbound_json")"
			meta_json="$(jq --arg m "${new_masq:-内置静态页}" '.caddy_masq = $m' <<<"$meta_json")"
			caddy_write_xhttp_site "$tag" "$dom" "$new_path" "$int_port" "$new_masq" || return 1
			caddy_apply || true
			;;
		hysteria2)
			local cur_hop new_hop cur_port
			cur_hop="$(jq -r '.hop_range // ""' <<<"$meta_json")"
			cur_port="$(jq -r '.inbounds[0].port' <<<"$inbound_json")"
			new_hop="$(prompt_input "新的端口跳跃范围（输入 none 关闭，示例 20000-50000）" "${cur_hop:-20000-50000}")"
			if [[ "$new_hop" == "none" || -z "$new_hop" ]]; then
				porthop_remove_rule "$tag"
				meta_json="$(jq '.hop_range = ""' <<<"$meta_json")"
			else
				is_valid_port_range "$new_hop" || { log_err "无效范围: ${new_hop}"; return 1; }
				porthop_set_rule "$tag" "$new_hop" "$cur_port"
				meta_json="$(jq --arg h "$new_hop" '.hop_range = $h' <<<"$meta_json")"
			fi
			;;
		*)
			log_err "当前协议不支持此选项。"
			return 1
			;;
		esac
		;;
	4)
		case "$ntype" in
		vless-reality | vless-xhttp-reality)
			gen_x25519_keypair || return 1
			local new_sid
			new_sid="$(gen_random_hex 4)"
			inbound_json="$(jq --arg pk "$X25519_PRIVATE_KEY" --arg sid "$new_sid" \
				'.inbounds[0].streamSettings.realitySettings.privateKey = $pk | .inbounds[0].streamSettings.realitySettings.shortIds = [$sid]' <<<"$inbound_json")"
			meta_json="$(jq --arg pbk "$X25519_PUBLIC_KEY" '.public_key = $pbk' <<<"$meta_json")"
			;;
		hysteria2)
			local cur_masq new_masq
			cur_masq="$(jq -r '.inbounds[0].streamSettings.hysteriaSettings.masquerade.url' <<<"$inbound_json")"
			new_masq="$(prompt_input "新的伪装站点 URL" "$cur_masq")"
			inbound_json="$(jq --arg m "$new_masq" '.inbounds[0].streamSettings.hysteriaSettings.masquerade.url = $m' <<<"$inbound_json")"
			;;
		*)
			log_err "当前协议不支持此选项。"
			return 1
			;;
		esac
		;;
	5)
		if proto_supports_multi_user "$ntype"; then
			manage_node_users "$tag"
			return 0
		fi
		log_err "当前协议不支持单端口多用户管理。"
		return 1
		;;
	*)
		log_err "无效选项。"
		return 1
		;;
	esac

	write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
	_apply_runtime_changes || true
	log_ok "节点 ${tag} 修改成功！"
	node_print_info "$tag" "" "$edited_user"
	# 修改对外监听端口后顺带引导做一次外网连通性与被墙对照检测
	if [[ "$op" == "1" && "$ntype" != "vless-xhttp-tls" ]]; then
		doctor_post_node_check "$tag" 0
	fi
}

# 交互式选择节点内的某个用户（单用户自动返回，多用户展示列表）
# 参数: $1 tag  $2 可选，外部直接传入的用户名或序号
_select_node_user() {
	local tag="$1" given="${2:-}"
	if [[ -n "$given" ]]; then
		node_resolve_user_index "$tag" "$given" >/dev/null 2>&1 || {
			log_err "节点 ${tag} 中未找到用户: '${given}'。"
			return 1
		}
		printf '%s\n' "$given"
		return 0
	fi
	local ucnt
	ucnt="$(node_user_count "$tag")"
	if ((ucnt <= 1)); then
		printf '\n'
		return 0
	fi
	node_users_print_table "$tag" >&2
	prompt_input "请输入用户名或序号 (1-${ucnt})" "1"
}

# 单节点多用户交互管理子菜单
# 参数: $1 tag
manage_node_users() {
	local tag="$1"
	while true; do
		node_users_print_table "$tag" || return 1
		printf '  1. 查看指定用户详情 / 分享链接 / 二维码\n'
		printf '  2. 添加新用户（共享当前端口与伪装配置）\n'
		printf '  3. 删除用户（删除后立即失效）\n'
		printf '  0. 返回\n'
		local op
		op="$(prompt_input "请选择操作 (0-3)" "0")"
		case "$op" in
		1)
			local uref
			uref="$(_select_node_user "$tag" "")" || continue
			node_print_info "$tag" "" "$uref"
			pause
			;;
		2)
			local uname
			uname="$(prompt_input "请输入新用户名（如 alice / phone，仅限字母数字._-@）" "")"
			[[ -z "$uname" ]] && continue
			if node_user_add "$tag" "$uname"; then
				log_ok "已为节点 ${tag} 添加用户 '${uname}'！"
				node_print_info "$tag" "" "$uname"
			fi
			pause
			;;
		3)
			local uref
			uref="$(_select_node_user "$tag" "")" || continue
			if prompt_confirm "确定要删除用户 '${uref}' 吗？（该用户连接将立即失效）" "n"; then
				if node_user_del "$tag" "$uref"; then
					log_ok "用户 '${uref}' 已从节点 ${tag} 删除。"
				fi
			fi
			pause
			;;
		0) return 0 ;;
		*) log_warn "无效选项，请输入 0-3。" ;;
		esac
	done
}

# 多用户管理 CLI 入口：xrayctl user [list|add|del|info|url|qr] [tag] [user] [选项...]
cmd_user() {
	local action="${1:-}"
	if [[ -z "$action" ]]; then
		local tag
		tag="$(_select_node_tag "")" || return 1
		manage_node_users "$tag"
		return $?
	fi
	shift

	case "$action" in
	list | ls)
		local tag
		tag="$(_select_node_tag "${1:-}")" || return 1
		node_users_print_table "$tag"
		;;
	add | a)
		local tag="" uname="" cred="" no_qr=0
		while (($# > 0)); do
			case "$1" in
			--pass | --uuid | --cred) cred="$2"; shift 2 ;;
			--no-qr) no_qr=1; shift ;;
			*)
				if [[ -z "$tag" ]]; then
					tag="$1"
				elif [[ -z "$uname" ]]; then
					uname="$1"
				else
					log_err "多余参数: $1"
					return 1
				fi
				shift
				;;
			esac
		done
		tag="$(_select_node_tag "$tag")" || return 1
		[[ -z "$uname" ]] && uname="$(prompt_input "请输入新用户名（如 alice / phone）" "")"
		node_user_add "$tag" "$uname" "$cred" || return 1
		log_ok "已为节点 ${tag} 添加用户 '${uname}'！"
		if ((no_qr == 1)); then
			node_print_info "$tag" "no-qr" "$uname"
		else
			node_print_info "$tag" "" "$uname"
		fi
		;;
	del | rm | d)
		local tag="" uref="" force=0
		while (($# > 0)); do
			case "$1" in
			-y | --yes) force=1; shift ;;
			*)
				if [[ -z "$tag" ]]; then
					tag="$1"
				elif [[ -z "$uref" ]]; then
					uref="$1"
				fi
				shift
				;;
			esac
		done
		tag="$(_select_node_tag "$tag")" || return 1
		uref="$(_select_node_user "$tag" "$uref")" || return 1
		if ((force == 0)); then
			prompt_confirm "确定要删除节点 ${tag} 的用户 '${uref}' 吗？" "n" || return 0
		fi
		node_user_del "$tag" "$uref" || return 1
		log_ok "已删除节点 ${tag} 的用户 '${uref}'。"
		;;
	info | i)
		local tag uref
		tag="$(_select_node_tag "${1:-}")" || return 1
		uref="$(_select_node_user "$tag" "${2:-}")" || return 1
		node_print_info "$tag" "" "$uref"
		;;
	url | link | l)
		local tag uref
		tag="$(_select_node_tag "${1:-}")" || return 1
		uref="$(_select_node_user "$tag" "${2:-}")" || return 1
		node_share_url "$tag" "$uref" || die "节点 ${tag} 无客户端分享链接。"
		;;
	qr | q)
		local tag="" uref="" qr_mode="auto" url=""
		while (($# > 0)); do
			case "$1" in
			--ansi) qr_mode="ansi"; shift ;;
			--utf8) qr_mode="utf8"; shift ;;
			-*)
				log_err "未知 user qr 参数: $1（支持: --ansi | --utf8）"
				return 1
				;;
			*)
				if [[ -z "$tag" ]]; then
					tag="$1"
				elif [[ -z "$uref" ]]; then
					uref="$1"
				fi
				shift
				;;
			esac
		done
		tag="$(_select_node_tag "$tag")" || return 1
		uref="$(_select_node_user "$tag" "$uref")" || return 1
		url="$(node_share_url "$tag" "$uref")" || die "节点 ${tag} 无客户端分享链接。"
		print_qr_text "$url" "$qr_mode" "xr user qr ${tag} ${uref}"
		;;
	*)
		log_err "未知 user 子命令: ${action}（支持: list | add | del | info | url | qr）"
		return 1
		;;
	esac
}

# 删除指定节点（含自动清理 Caddy 站点、端口跳跃、证书与回收防火墙端口）
# 参数: $1 可选 tag  $2 可选 --yes
# shellcheck disable=SC2120
cmd_del() {
	local target="" force=0
	while (($# > 0)); do
		case "$1" in
		-y | --yes) force=1; shift ;;
		*) target="$1"; shift ;;
		esac
	done

	local tag
	tag="$(_select_node_tag "$target")" || return 1
	if ((force == 0)); then
		prompt_confirm "确定要删除节点 '${tag}' 吗？（操作不可撤销）" "n" || return 0
	fi

	local ntype
	ntype="$(node_detect_type "$tag")"
	remove_node_files "$tag"
	[[ "$ntype" == "vless-xhttp-tls" ]] && caddy_remove_site "$tag"
	[[ "$ntype" == "hysteria2" ]] && porthop_remove_rule "$tag"

	_apply_runtime_changes || true
	log_ok "节点 ${tag} 已删除，关联端口与规则已回收。"
}

# 查看并切换基础路由规则（私有 IP 拦截 / BT 拦截 / 广告拦截）
# 参数: $1 动作（status|private|bt|ad，可空进入交互）  $2 值（on|off）
cmd_routing() {
	local action="${1:-}" val="${2:-}"
	routing_load_state

	if [[ -z "$action" ]]; then
		print_header "基础安全路由规则设置"
		printf '  1. 拦截访问私有/内网 IP (防 SSRF): %s\n' "$([[ "$ROUTE_BLOCK_PRIVATE" == "1" ]] && printf '%b已开启%b' "$GREEN" "$NC" || printf '%b已关闭%b' "$GRAY" "$NC")"
		printf '  2. 拦截 BitTorrent / 磁力下载 (防版权投诉): %s\n' "$([[ "$ROUTE_BLOCK_BT" == "1" ]] && printf '%b已开启%b' "$GREEN" "$NC" || printf '%b已关闭%b' "$GRAY" "$NC")"
		printf '  3. 拦截常见广告域名 (geosite:category-ads-all): %s\n' "$([[ "$ROUTE_BLOCK_AD" == "1" ]] && printf '%b已开启%b' "$GREEN" "$NC" || printf '%b已关闭%b' "$GRAY" "$NC")"
		printf '  0. 返回\n'
		local sel
		sel="$(prompt_input "请输入要切换开关的编号 (0-3)" "0")"
		case "$sel" in
		1) ROUTE_BLOCK_PRIVATE=$((1 - ROUTE_BLOCK_PRIVATE)) ;;
		2) ROUTE_BLOCK_BT=$((1 - ROUTE_BLOCK_BT)) ;;
		3) ROUTE_BLOCK_AD=$((1 - ROUTE_BLOCK_AD)) ;;
		*) return 0 ;;
		esac
	elif [[ "$action" == "status" ]]; then
		printf 'block_private=%s\nblock_bt=%s\nblock_ad=%s\n' "$ROUTE_BLOCK_PRIVATE" "$ROUTE_BLOCK_BT" "$ROUTE_BLOCK_AD"
		return 0
	else
		local bit=1
		[[ "$val" == "off" || "$val" == "0" ]] && bit=0
		case "$action" in
		private) ROUTE_BLOCK_PRIVATE="$bit" ;;
		bt) ROUTE_BLOCK_BT="$bit" ;;
		ad) ROUTE_BLOCK_AD="$bit" ;;
		*) log_err "未知路由项: ${action}（支持: status | private | bt | ad）"; return 1 ;;
		esac
	fi

	routing_save_state "$ROUTE_BLOCK_PRIVATE" "$ROUTE_BLOCK_BT" "$ROUTE_BLOCK_AD"
	write_base_config || return 1
	svc_action restart xray >/dev/null 2>&1 || true
	log_ok "路由规则已更新并生效。"
}

# 一键开启 TCP BBR 拥塞控制加速
cmd_bbr() {
	local current
	current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")"
	if [[ "$current" == "bbr" ]]; then
		log_ok "当前内核已启用 TCP BBR 加速，无需重复配置。"
		return 0
	fi

	local avail
	avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
	if ! grep -qw bbr <<<"$avail"; then
		modprobe tcp_bbr >/dev/null 2>&1 || true
		avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
	fi
	if ! grep -qw bbr <<<"$avail"; then
		log_warn "当前系统内核暂不支持 BBR（通常发生在旧内核或容器环境）。"
		return 1
	fi

	local conf="${XRAYCTL_PREFIX}/etc/sysctl.d/99-xray-bbr.conf"
	mkdir -p "$(dirname "$conf")"
	cat >"$conf" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
	if sysctl --system >/dev/null 2>&1 || sysctl -p "$conf" >/dev/null 2>&1; then
		log_ok "TCP BBR 加速已开启（已写入 ${conf}）。"
	else
		log_warn "写入 BBR 配置完成，但 sysctl 加载受限（容器环境下属正常现象）。"
	fi
}

# 更新组件（core | geo | script | caddy）
# 参数: $1 目标组件  $2 可选版本号
cmd_update() {
	local target="${1:-}" ver="${2:-}"
	if [[ -z "$target" ]]; then
		print_header "更新管理"
		printf '  1. 更新 Xray-core 内核\n'
		printf '  2. 更新 GeoIP / GeoSite 路由数据\n'
		printf '  3. 更新 xr 管理脚本\n'
		printf '  4. 更新 Caddy（若已安装）\n'
		printf '  0. 返回\n'
		local sel
		sel="$(prompt_input "请选择要更新的项目 (0-4)" "0")"
		case "$sel" in
		1) target="core" ;;
		2) target="geo" ;;
		3) target="script" ;;
		4) target="caddy" ;;
		*) return 0 ;;
		esac
	fi

	case "$target" in
	core)
		install_xray_core "$ver" "" || return 1
		svc_action restart xray >/dev/null 2>&1 || true
		log_ok "Xray 服务已使用新内核重启。"
		;;
	geo)
		update_geo_data || return 1
		svc_action restart xray >/dev/null 2>&1 || true
		;;
	script)
		if [[ -d "${XRAYCTL_DIR}/.git" ]] && command -v git >/dev/null 2>&1; then
			log_info "正在通过 Git 检查管理脚本更新..."
			local remote_ver
			git -C "$XRAYCTL_DIR" fetch --depth=1 origin "$XRAYCTL_BRANCH" >/dev/null 2>&1 || {
				log_err "拉取远程更新失败，请检查网络连接。"
				return 1
			}
			remote_ver="$(git -C "$XRAYCTL_DIR" show FETCH_HEAD:xrayctl.sh 2>/dev/null | sed -n 's/^XRAYCTL_VERSION="\(.*\)"/\1/p' | head -n1)"
			if [[ -n "$remote_ver" && "$remote_ver" == "${XRAYCTL_VERSION:-}" ]] &&
				[[ "$(git -C "$XRAYCTL_DIR" rev-parse HEAD)" == "$(git -C "$XRAYCTL_DIR" rev-parse FETCH_HEAD)" ]]; then
				log_ok "当前已是最新版本 (${XRAYCTL_VERSION})。"
				return 0
			fi
			git -C "$XRAYCTL_DIR" reset --hard FETCH_HEAD >/dev/null 2>&1 || {
				log_err "更新脚本失败。"
				return 1
			}
			chmod +x "${XRAYCTL_DIR}/xrayctl.sh" "${XRAYCTL_DIR}/install.sh"
			log_ok "管理脚本已更新至 ${remote_ver:-最新版本}（如在交互菜单中，请退出后重新执行 xr 加载新版本）。"
		else
			log_info "正在从 GitHub 下载最新版管理脚本..."
			local tmpdir zip_url
			tmpdir="$(mktemp -d)"
			zip_url="https://github.com/${XRAYCTL_REPO}/archive/refs/heads/${XRAYCTL_BRANCH}.zip"
			if ! _download_file "$zip_url" "${tmpdir}/src.zip"; then
				rm -rf "$tmpdir"
				log_err "下载脚本更新包失败。"
				return 1
			fi
			unzip -qo "${tmpdir}/src.zip" -d "${tmpdir}/out"
			local extracted
			extracted="$(find "${tmpdir}/out" -mindepth 1 -maxdepth 1 -type d | head -n1)"
			if [[ -z "$extracted" || ! -f "${extracted}/xrayctl.sh" ]]; then
				rm -rf "$tmpdir"
				log_err "更新包结构异常，放弃更新。"
				return 1
			fi
			cp -Rf "${extracted}"/* "$XRAYCTL_DIR/"
			chmod +x "${XRAYCTL_DIR}/xrayctl.sh" "${XRAYCTL_DIR}/install.sh"
			rm -rf "$tmpdir"
			log_ok "管理脚本已更新完成（如在交互菜单中，请退出后重新执行 xr 加载新版本）。"
		fi
		;;
	caddy)
		if ! caddy_is_installed; then
			log_warn "当前尚未安装 Caddy，无需更新。"
			return 0
		fi
		install_caddy_bin "$ver" || return 1
		svc_action restart caddy >/dev/null 2>&1 || true
		;;
	*)
		log_err "未知更新项: ${target}（支持: core | geo | script | caddy）"
		return 1
		;;
	esac
}

# 管理访问日志开关或查看最近访问日志（默认关闭防止撑爆小盘 VPS）
# 参数: $1 可选（status | on | off，省略时查看最近日志或提示开启方式）
cmd_log() {
	local action="${1:-}"
	logging_load_state

	case "$action" in
	status)
		printf 'access_log=%s\n' "$LOG_ACCESS_ENABLED"
		return 0
		;;
	on | 1)
		logging_save_state 1
		write_base_config || return 1
		svc_action restart xray >/dev/null 2>&1 || true
		log_ok "访问日志已开启 (${XRAY_ACCESS_LOG})；排错完成后建议执行 'xr log off' 关闭以节省磁盘空间。"
		return 0
		;;
	off | 0)
		logging_save_state 0
		write_base_config || return 1
		svc_action restart xray >/dev/null 2>&1 || true
		log_ok "访问日志已关闭（仅保留 error.log）。"
		return 0
		;;
	"")
		if [[ "$LOG_ACCESS_ENABLED" != "1" ]]; then
			log_info "访问日志当前默认关闭（防止长期运行占满小盘 VPS 磁盘）。"
			log_info "如需临时开启排错，请运行: xr log on"
			return 0
		fi
		if [[ -s "$XRAY_ACCESS_LOG" ]]; then
			tail -n 50 "$XRAY_ACCESS_LOG"
		else
			log_info "访问日志已开启，但目前暂无访问记录 (${XRAY_ACCESS_LOG})。"
		fi
		return 0
		;;
	*)
		log_err "未知参数: ${action}（用法: xr log [status|on|off]）"
		return 1
		;;
	esac
}

# 批量导出全部节点与多用户分享链接
# 参数: 可选 --base64 / -b 输出 Base64 订阅内容
cmd_export() {
	local fmt="plain"
	while (($# > 0)); do
		case "$1" in
		--base64 | -b | base64) fmt="base64"; shift ;;
		*) log_err "未知参数: $1（支持: --base64）"; return 1 ;;
		esac
	done
	nodes_export_urls "$fmt"
}

# 查看或切换节点对外连接地址（auto / ipv4 / ipv6 / 自定义域名或中转 IP）
# 参数: $1 可选（status | auto | ipv4 | ipv6 | <域名或IP>，留空进入交互菜单）
cmd_host() {
	local action="${1:-}"
	public_host_load

	if [[ -z "$action" ]]; then
		local cur_resolved
		cur_resolved="$(public_host_resolve 2>/dev/null || echo "未知")"
		print_header "对外连接地址设置（影响所有非域名节点的分享链接）"
		printf '  当前模式: %b%s%b | 当前生效地址: %b%s%b\n' "$CYAN" "$PUBLIC_HOST_MODE" "$NC" "$GREEN" "$cur_resolved" "$NC"
		print_line
		printf '  1. 自动探测（默认：优先 IPv4，无 IPv4 时回退 IPv6）\n'
		printf '  2. 强制使用本机公网 IPv4\n'
		printf '  3. 强制使用本机公网 IPv6（适合双栈 VPS 走 IPv6 连接）\n'
		printf '  4. 自定义域名或中转入口 IP（如 my.example.com）\n'
		printf '  0. 返回\n'
		local sel
		sel="$(prompt_input "请选择 (0-4)" "0")"
		case "$sel" in
		1) action="auto" ;;
		2) action="ipv4" ;;
		3) action="ipv6" ;;
		4)
			local custom_val
			custom_val="$(prompt_input "请输入自定义域名或 IP 地址" "$PUBLIC_HOST_CUSTOM")"
			[[ -z "$custom_val" ]] && return 0
			action="$custom_val"
			;;
		*) return 0 ;;
		esac
	fi

	case "$action" in
	status)
		local cur_resolved
		cur_resolved="$(public_host_resolve 2>/dev/null || echo "未知")"
		printf 'mode=%s\ncustom=%s\nresolved=%s\n' "$PUBLIC_HOST_MODE" "$PUBLIC_HOST_CUSTOM" "$cur_resolved"
		return 0
		;;
	auto | ipv4 | ipv6)
		public_host_save "$action" || return 1
		;;
	*)
		public_host_save "custom" "$action" || return 1
		;;
	esac

	# 切换模式后刷新当前会话公网 IP 缓存
	case "$PUBLIC_HOST_MODE" in
	ipv4) refresh_public_ip_cache 4 ;;
	ipv6) refresh_public_ip_cache 6 ;;
	auto) refresh_public_ip_cache auto ;;
	esac

	local now_host
	now_host="$(public_host_resolve 2>/dev/null || echo "暂无法自动探测")"
	log_ok "对外连接地址已更新为模式 [${PUBLIC_HOST_MODE}]，当前生效地址: ${now_host}"
}

# 一键备份全部节点配置、证书、状态文件与 Caddy 站点
# 参数: $1 可选输出归档路径
cmd_backup() {
	local out_path="${1:-}" saved=""
	saved="$(config_backup "$out_path")" || return 1
	log_ok "配置已备份至: ${saved}"
	printf '  %b恢复命令%b: xr restore %s\n' "$CYAN" "$NC" "$saved"
}

# 一键从备份归档恢复配置（经 xray run -test 预校验，失败不破坏现网）
# 参数: $1 归档文件路径  [--yes]
# shellcheck disable=SC2120
cmd_restore() {
	local archive="" force=0
	while (($# > 0)); do
		case "$1" in
		-y | --yes) force=1; shift ;;
		*) archive="$1"; shift ;;
		esac
	done

	if [[ -z "$archive" ]]; then
		archive="$(prompt_input "请输入备份文件路径（.tar.gz）" "")"
		[[ -z "$archive" ]] && return 0
	fi
	if [[ ! -f "$archive" ]]; then
		log_err "备份文件不存在: ${archive}"
		return 1
	fi

	if ((force == 0)); then
		log_warn "恢复操作将覆盖当前 ${XRAY_CONF_DIR} 下的所有节点配置与状态（已内建校验回滚保护）。"
		prompt_confirm "确定从 '${archive}' 恢复配置吗？" "n" || return 0
	fi

	config_restore "$archive" || return 1
	_apply_runtime_changes || true
	log_ok "配置已成功恢复并重新生效！可使用 'xr list' 或 'xr info' 查看节点。"
}

# 彻底卸载 Xray、管理脚本、防火墙规则与端口跳跃规则（可选一并卸载 Caddy）
# 参数: --yes 跳过确认  --keep-caddy 保留 Caddy
# shellcheck disable=SC2120
cmd_uninstall() {
	local force=0 keep_caddy=0
	while (($# > 0)); do
		case "$1" in
		-y | --yes) force=1; shift ;;
		--keep-caddy) keep_caddy=1; shift ;;
		*) shift ;;
		esac
	done

	if ((force == 0)); then
		log_warn "即将彻底卸载 Xray-core、所有节点配置、日志、防火墙放行规则及 xr 管理脚本。"
		prompt_confirm "确定继续卸载吗？" "n" || return 0
	fi

	# 先回收防火墙与端口跳跃规则
	porthop_cleanup
	firewall_cleanup

	# 停止并移除 Xray 服务
	remove_systemd_unit xray "$XRAY_SERVICE_FILE"

	# 按需处理 Caddy
	if caddy_is_installed && ((keep_caddy == 0)); then
		if ((force == 1)) || prompt_confirm "检测到已安装 Caddy，是否一并卸载？" "y"; then
			caddy_uninstall
		fi
	fi

	rm -f "$XRAY_BIN" "$XRAYCTL_BIN" "$XRAYCTL_SHORT_BIN"
	rm -rf "$XRAY_ASSET_DIR" "$XRAY_CONF_DIR" "$XRAY_LOG_DIR" "$XRAYCTL_DIR"
	log_ok "Xray 及 xr 管理脚本已彻底卸载。"
	printf '%b问题反馈%b: %b%s%b\n' "$CYAN" "$NC" "$CYAN" "$XRAYCTL_ISSUES_URL" "$NC"
	printf '%b速度慢/怕被墙？推荐使用 JMS CN2 GIA 高速线路:%b %bhttps://www.itblogcn.com/article/1012.html%b\n' "$YELLOW" "$NC" "$CYAN" "$NC"
}

# 节点与任意 IP:端口 的外网连通性与被墙对照检测（xr ping [tag|all|port|host:port]）
# 参数: $1 可选目标（空则交互选择节点；支持 all / 节点tag / 端口号 / IP或域名:端口）
# shellcheck disable=SC2120
cmd_ping() {
	local target="${1:-}"

	# 预热公网 IP 缓存，避免后续子 shell 重复外网查询
	if [[ -z "${XRAYCTL_OFFLINE:-}" || -n "${XRAYCTL_PUBLIC_IP:-}" ]]; then
		public_host_load
		case "$PUBLIC_HOST_MODE" in
		ipv4) refresh_public_ip_cache 4 ;;
		ipv6) refresh_public_ip_cache 6 ;;
		auto) refresh_public_ip_cache auto ;;
		esac
	fi

	# 1. 指定检测全部已配置节点
	if [[ "$target" == "all" || "$target" == "--all" || "$target" == "-a" ]]; then
		local tags=() t
		while IFS= read -r t; do
			[[ -n "$t" ]] && tags+=("$t")
		done < <(list_node_tags)
		if ((${#tags[@]} == 0)); then
			log_warn "当前尚未配置任何节点（也可直接测试任意地址: xr ping <IP或域名>:<端口>）。"
			return 0
		fi
		print_header "全部节点外网连通性与被墙对照检测"
		local fail_cnt=0 rc=0
		for t in "${tags[@]}"; do
			rc=0
			doctor_check_node_connectivity "$t" || rc=$?
			((rc == 1)) && ((fail_cnt += 1))
			print_line
		done
		return "$((fail_cnt > 0 ? 1 : 0))"
	fi

	# 2. 直接传入已存在节点 tag
	if [[ -n "$target" ]] && node_exists "$target"; then
		print_header "节点外网连通性与被墙对照检测: ${target}"
		doctor_check_node_connectivity "$target"
		return $?
	fi

	# 3. 直接传入纯端口号（自动拼接本机对外连接地址）
	if [[ -n "$target" ]] && is_valid_port "$target"; then
		local host
		host="$(public_host_resolve 2>/dev/null || true)"
		if [[ -z "$host" ]]; then
			log_err "无法自动解析本机公网地址，请显式传入目标: xr ping <IP或域名>:${target}"
			return 1
		fi
		print_header "端口外网连通性与被墙对照检测: ${host}:${target}"
		doctor_check_port_reachability "$host" "$target" "tcp"
		return $?
	fi

	# 4. 直接传入 HOST:PORT（支持 IPv4:port、domain:port 与 [IPv6]:port）
	if [[ -n "$target" && "$target" == *:* ]]; then
		local t_port="${target##*:}"
		local t_host="${target%:*}"
		t_host="${t_host#[}"
		t_host="${t_host%]}"
		if is_valid_port "$t_port" && { is_valid_ipv4 "$t_host" || is_valid_ipv6 "$t_host" || is_valid_domain "$t_host"; }; then
			print_header "端口外网连通性与被墙对照检测: ${t_host}:${t_port}"
			doctor_check_port_reachability "$t_host" "$t_port" "tcp"
			return $?
		fi
		log_err "无效目标格式: '${target}'（示例: xr ping 1.2.3.4:443 或 xr ping <节点名>）"
		return 1
	fi

	# 5. 传入非空但既不是已有节点也不是合法端口/地址
	if [[ -n "$target" ]]; then
		log_err "未找到节点 '${target}'，且非合法的 <端口> 或 <IP/域名:端口> 格式。"
		return 1
	fi

	# 6. 无参数：单节点自动检测，多节点列出供选择（支持输入 all 测全部或自定义 IP:端口）
	local tags=() t
	while IFS= read -r t; do
		[[ -n "$t" ]] && tags+=("$t")
	done < <(list_node_tags)

	if ((${#tags[@]} == 0)); then
		log_warn "当前尚未配置任何节点。"
		local custom
		custom="$(prompt_input "请输入要测试的目标 (格式 IP:端口 或 域名:端口，留空返回)" "")"
		[[ -z "$custom" ]] && return 0
		cmd_ping "$custom"
		return $?
	fi

	if ((${#tags[@]} == 1)); then
		print_header "节点外网连通性与被墙对照检测: ${tags[0]}"
		doctor_check_node_connectivity "${tags[0]}"
		return $?
	fi

	nodes_print_table
	local choice
	choice="$(prompt_input "请输入节点序号 (1-${#tags[@]})、节点名、all（全部）或 自定义 IP:端口" "1")"
	[[ -z "$choice" ]] && return 0
	if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#tags[@]})); then
		print_header "节点外网连通性与被墙对照检测: ${tags[$((choice - 1))]}"
		doctor_check_node_connectivity "${tags[$((choice - 1))]}"
		return $?
	fi
	cmd_ping "$choice"
}

# 交互式主菜单（无参数运行 xrayctl / xr 时展示）
main_menu() {
	# 在主循环外预热一次公网 IP 缓存，避免每次返回主菜单重复发起外网查询造成卡顿
	public_host_load
	case "$PUBLIC_HOST_MODE" in
	ipv4) refresh_public_ip_cache 4 ;;
	ipv6) refresh_public_ip_cache 6 ;;
	auto) refresh_public_ip_cache auto ;;
	esac

	while true; do
		local ver node_cnt pub_host xray_badge caddy_line=""
		ver="$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $1, $2}' || echo "未安装")"
		node_cnt="$(count_nodes)"
		pub_host="$(public_host_resolve 2>/dev/null || echo "未知")"
		xray_badge="$(svc_status_badge xray)"
		if caddy_is_installed; then
			caddy_line=" | Caddy: $(svc_status_badge caddy)"
		fi

		printf '\n%b%b================ Xray 管理菜单 (xr %s) ================%b\n' "$BOLD" "$CYAN" "${XRAYCTL_VERSION:-v1.0.0}" "$NC"
		printf '  内核: %b%s%b | 状态: %b%b | 节点数: %b%s%b | 地址: %s\n' \
			"$GREEN" "$ver" "$NC" "$xray_badge" "$caddy_line" "$YELLOW" "$node_cnt" "$NC" "$pub_host"
		print_line
		printf '  1. 查看节点详情 / 分享链接 / 二维码\n'
		printf '  2. 添加新节点（抗封锁 / 内网协议）\n'
		printf '  3. 修改已有节点 / 管理多用户\n'
		printf '  4. 删除节点\n'
		printf '  5. 批量导出全部节点链接（明文 / Base64）\n'
		print_line
		printf '  6. 流量监控（查看 / 实时速率 / 开启与关闭 / 清零）\n'
		printf '  7. 服务与日志管理（启停 / 重启 / 错误与访问日志）\n'
		printf '  8. 网络与安全（防火墙 / BBR / 路由规则 / 对外地址）\n'
		printf '  9. 一键体检与排错 (doctor)\n'
		printf ' 10. 更新与备份（更新组件 / 备份与恢复配置）\n'
		printf ' 11. 卸载 Xray\n'
		printf '  0. 退出\n'
		print_line

		local choice
		choice="$(prompt_input "请输入操作编号 (0-11)" "0")"
		case "$choice" in
		1)
			local tag uref=""
			if tag="$(_select_node_tag "")"; then
				if uref="$(_select_node_user "$tag" "")"; then
					node_print_info "$tag" "" "$uref"
				fi
			fi
			pause
			;;
		2)
			cmd_add
			pause
			;;
		3)
			cmd_edit
			pause
			;;
		4)
			cmd_del
			pause
			;;
		5)
			print_header "批量导出全部节点链接"
			printf '  1. 逐行明文输出（全选复制，粘贴进 v2rayN / v2rayNG 批量导入）\n'
			printf '  2. Base64 订阅格式输出\n'
			printf '  0. 返回\n'
			local ec
			ec="$(prompt_input "请选择 (0-2)" "1")"
			case "$ec" in
			1) print_line; cmd_export; print_line ;;
			2) print_line; cmd_export --base64; print_line ;;
			esac
			pause
			;;
		6)
			traffic_menu
			;;
		7)
			logging_load_state
			local acc_badge
			acc_badge="$([[ "$LOG_ACCESS_ENABLED" == "1" ]] && printf '%b已开启%b' "$YELLOW" "$NC" || printf '%b已关闭%b' "$GRAY" "$NC")"
			print_header "服务与日志管理"
			printf '  1. 启动 Xray\n  2. 停止 Xray\n  3. 重启 Xray\n  4. 查看运行状态\n'
			printf '  5. 查看实时错误日志 (Ctrl+C 退出)\n'
			printf '  6. 查看访问日志末尾 50 行\n'
			printf '  7. 切换访问日志开关（当前: %b，默认关闭防占满磁盘）\n' "$acc_badge"
			printf '  0. 返回\n'
			local sc
			sc="$(prompt_input "请选择 (0-7)" "0")"
			case "$sc" in
			1) svc_action start xray && log_ok "Xray 已启动。" ;;
			2) svc_action stop xray && log_ok "Xray 已停止。" ;;
			3) svc_action restart xray && log_ok "Xray 已重启。" ;;
			4) svc_action status xray || true ;;
			5) [[ -f "$XRAY_ERROR_LOG" ]] && tail -n 30 -f "$XRAY_ERROR_LOG" || log_info "暂无错误日志文件。" ;;
			6) cmd_log ;;
			7)
				if [[ "$LOG_ACCESS_ENABLED" == "1" ]]; then
					cmd_log off
				else
					cmd_log on
				fi
				;;
			esac
			pause
			;;
		8)
			print_header "网络与安全设置"
			printf '  1. 查看防火墙状态并同步放行规则\n  2. 开启 TCP BBR 加速\n  3. 路由规则开关（防 SSRF / 禁 BT / 禁广告）\n  4. 设置对外连接地址（IPv4 / IPv6 / 自定义域名或中转 IP）\n  5. 检测节点端口外网连通性与被墙对照 (ping)\n  0. 返回\n'
			local nc
			nc="$(prompt_input "请选择 (0-5)" "0")"
			case "$nc" in
			1) firewall_sync; firewall_print_summary ;;
			2) cmd_bbr ;;
			3) cmd_routing ;;
			4) cmd_host ;;
			5) cmd_ping || true ;;
			esac
			pause
			;;
		9)
			doctor_run || true
			pause
			;;
		10)
			print_header "更新与配置备份"
			printf '  1. 更新组件（Xray 内核 / Geo 规则 / 脚本 / Caddy）\n'
			printf '  2. 一键备份全部配置 (.tar.gz)\n'
			printf '  3. 从备份文件恢复配置\n'
			printf '  0. 返回\n'
			local uc
			uc="$(prompt_input "请选择 (0-3)" "0")"
			case "$uc" in
			1) cmd_update ;;
			2) cmd_backup ;;
			3) cmd_restore ;;
			esac
			pause
			;;
		11)
			cmd_uninstall && exit 0
			pause
			;;
		0)
			exit 0
			;;
		*)
			log_warn "无效选项，请输入 0-11。"
			;;
		esac
	done
}
