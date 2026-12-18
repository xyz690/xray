# 跨防火墙自动检测与按需端口放行/回收模块（被 source 时无副作用）
# 设计原则：
#   1. 绝不关闭系统防火墙（防止暴露本机其他服务）
#   2. 绝不强行开启未启用的防火墙（防止非 22 端口 SSH 被锁死）
#   3. 仅针对当前活跃防火墙精确放行 Xray/Caddy/端口跳跃所需端口，并记录状态以供变更和卸载时回收

# 查找原生 nftables 中生效的入站拦截链（排除 iptables-nft 生成的 ip/ip6 filter INPUT）
# 输出: "<family> <table> <chain>"
_firewall_nft_input_chain() {
	command -v nft >/dev/null 2>&1 || return 1
	local ruleset chain_info
	ruleset="$(LC_ALL=C nft list ruleset 2>/dev/null || true)"
	[[ -n "$ruleset" ]] || return 1

	chain_info="$(printf '%s\n' "$ruleset" | awk '
		function count_char(str, ch,    tmp) {
			tmp = str
			return gsub(ch, "", tmp)
		}
		BEGIN { depth=0; cur_family=""; cur_table=""; cur_chain=""; is_input=0; is_blocking=0 }
		{
			line = $0
			opens = count_char(line, "\\{")
			closes = count_char(line, "\\}")

			if (depth == 0 && match(line, /^[[:space:]]*table[[:space:]]+([a-z0-9]+)[[:space:]]+([A-Za-z0-9_.-]+)[[:space:]]*\{/)) {
				split(line, parts, /[[:space:]]+/)
				idx = (parts[1] == "") ? 2 : 1
				cur_family = parts[idx + 1]
				cur_table = parts[idx + 2]
			} else if (depth == 1 && match(line, /^[[:space:]]*chain[[:space:]]+([A-Za-z0-9_.-]+)[[:space:]]*\{/)) {
				split(line, parts, /[[:space:]]+/)
				idx = (parts[1] == "") ? 2 : 1
				cur_chain = parts[idx + 1]
				is_input = 0
				is_blocking = 0
			}

			if (depth >= 2 && cur_chain != "") {
				if (line ~ /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/) is_input = 1
				if (line ~ /policy[[:space:]]+drop/ || line ~ /(^|[[:space:]])(drop|reject)([[:space:];]|$)/) is_blocking = 1
			}

			prev_depth = depth
			depth = depth + opens - closes
			if (depth < 0) depth = 0

			if (prev_depth >= 2 && depth == 1 && cur_chain != "") {
				is_ipt_nft = ((cur_family == "ip" || cur_family == "ip6") && cur_table == "filter" && cur_chain == "INPUT")
				if (is_input && is_blocking && !is_ipt_nft) {
					printf "%s %s %s\n", cur_family, cur_table, cur_chain
					exit 0
				}
				cur_chain = ""; is_input = 0; is_blocking = 0
			} else if (depth == 0) {
				cur_family = ""; cur_table = ""; cur_chain = ""
			}
		}
	')"

	[[ -n "$chain_info" ]] || return 1
	printf '%s\n' "$chain_info"
}

# 检测指定 iptables/ip6tables INPUT 链是否处于拦截模式
# 参数: $1 命令名
_firewall_iptables_family_active() {
	local ipt_cmd="$1" rules
	command -v "$ipt_cmd" >/dev/null 2>&1 || return 1
	rules="$(LC_ALL=C "$ipt_cmd" -S INPUT 2>/dev/null || true)"
	[[ -n "$rules" ]] || return 1
	printf '%s\n' "$rules" | grep -qE '(^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)([[:space:]]|$))'
}

# 自动检测当前生效的系统防火墙类型
# 输出: firewalld | ufw | nftables | iptables | none
firewall_detect() {
	if command -v firewall-cmd >/dev/null 2>&1 && LC_ALL=C firewall-cmd --state >/dev/null 2>&1; then
		printf 'firewalld\n'
		return 0
	fi
	if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qiE '^Status:[[:space:]]*active'; then
		printf 'ufw\n'
		return 0
	fi
	if _firewall_nft_input_chain >/dev/null 2>&1; then
		printf 'nftables\n'
		return 0
	fi
	if _firewall_iptables_family_active iptables || _firewall_iptables_family_active ip6tables; then
		printf 'iptables\n'
		return 0
	fi
	printf 'none\n'
}

# 从全部 conf.d/*.json 与端口跳跃状态中汇总所有需要对外放行的端口规格
# 输出: 每行一条 "<port>/<proto>" 或 "<start>-<end>/<proto>"
firewall_collect_ports() {
	local specs=() f listen port proto net need_caddy=0

	if [[ -d "${XRAY_CONFD_DIR:-}" ]]; then
		for f in "$XRAY_CONFD_DIR"/*.json; do
			[[ -f "$f" ]] || continue
			listen="$(jq -r '.inbounds[0].listen // empty' "$f" 2>/dev/null || true)"
			port="$(jq -r '.inbounds[0].port // empty' "$f" 2>/dev/null || true)"
			proto="$(jq -r '.inbounds[0].protocol // empty' "$f" 2>/dev/null || true)"
			net="$(jq -r '.inbounds[0].settings.network // empty' "$f" 2>/dev/null || true)"

			# 若存在 Caddy 站点配置（VLESS-XHTTP-TLS），由 Caddy 监听公网 80/443
			local tag meta_type
			tag="$(basename "$f" .json)"
			meta_type="$(node_meta_get "$tag" '.type' '')"
			if [[ "$meta_type" == "vless-xhttp-tls" ]]; then
				need_caddy=1
			fi

			# 仅监听本机回环的入站不对外放行
			if [[ "$listen" == "127.0.0.1" || "$listen" == "::1" || "$listen" == "localhost" ]]; then
				continue
			fi
			is_valid_port "$port" || continue

			case "$proto" in
			hysteria)
				specs+=("${port}/udp")
				;;
			shadowsocks | dokodemo-door)
				if [[ -z "$net" || "$net" == *tcp* ]]; then specs+=("${port}/tcp"); fi
				if [[ "$net" == *udp* ]]; then specs+=("${port}/udp"); fi
				;;
			socks)
				specs+=("${port}/tcp" "${port}/udp")
				;;
			*)
				specs+=("${port}/tcp")
				;;
			esac
		done
	fi

	if ((need_caddy == 1)); then
		specs+=("80/tcp" "443/tcp" "443/udp")
	fi

	# 汇总 Hysteria2 端口跳跃所需 UDP 端口范围
	if declare -F porthop_list_firewall_specs >/dev/null 2>&1; then
		local hop_spec
		while IFS= read -r hop_spec; do
			[[ -n "$hop_spec" ]] && specs+=("$hop_spec")
		done < <(porthop_list_firewall_specs)
	fi

	if ((${#specs[@]} > 0)); then
		printf '%s\n' "${specs[@]}" | awk '!seen[$0]++'
	fi
}

# 判断单个端口规格是否已在指定防火墙中放行
# 参数: $1 backend  $2 spec
_firewall_has_port() {
	local backend="$1" spec="$2"
	local port="${spec%/*}" proto="${spec#*/}"
	case "$backend" in
	firewalld)
		firewall-cmd --query-port="$spec" >/dev/null 2>&1
		;;
	ufw)
		local ufw_spec="${port/-/:}/${proto}"
		LC_ALL=C ufw status 2>/dev/null | awk -v target="$ufw_spec" '
			$1 == target && toupper($2) == "ALLOW" && ($3 == "IN" || $3 == "Anywhere" || $3 == "") { found=1; exit }
			END { exit !found }
		'
		;;
	nftables)
		local chain_info family table chain
		chain_info="$(_firewall_nft_input_chain)" || return 1
		read -r family table chain <<<"$chain_info"
		LC_ALL=C nft list chain "$family" "$table" "$chain" 2>/dev/null |
			grep -qE "${proto}[[:space:]]+dport[[:space:]]+${port}[[:space:]].*accept"
		;;
	iptables)
		local ipt_port="${port/-/:}" checked=0 ipt_cmd
		for ipt_cmd in iptables ip6tables; do
			if _firewall_iptables_family_active "$ipt_cmd"; then
				checked=1
				"$ipt_cmd" -C INPUT -p "$proto" --dport "$ipt_port" -j ACCEPT >/dev/null 2>&1 || return 1
			fi
		done
		((checked == 1))
		;;
	*) return 1 ;;
	esac
}

# 放行单个端口规格
# 参数: $1 backend  $2 spec
_firewall_open_port() {
	local backend="$1" spec="$2"
	local port="${spec%/*}" proto="${spec#*/}"
	case "$backend" in
	firewalld)
		firewall-cmd --permanent --add-port="$spec" >/dev/null 2>&1 || return 1
		;;
	ufw)
		local ufw_spec="${port/-/:}/${proto}"
		ufw allow "$ufw_spec" comment "xrayctl-managed" >/dev/null 2>&1 ||
			ufw allow "$ufw_spec" >/dev/null 2>&1 || return 1
		;;
	nftables)
		local chain_info family table chain
		chain_info="$(_firewall_nft_input_chain)" || return 1
		read -r family table chain <<<"$chain_info"
		nft insert rule "$family" "$table" "$chain" "$proto" dport "$port" accept comment "\"xrayctl-managed\"" >/dev/null 2>&1 ||
			nft insert rule "$family" "$table" "$chain" "$proto" dport "$port" accept >/dev/null 2>&1 || return 1
		;;
	iptables)
		local ipt_port="${port/-/:}" ipt_cmd
		for ipt_cmd in iptables ip6tables; do
			if _firewall_iptables_family_active "$ipt_cmd"; then
				"$ipt_cmd" -C INPUT -p "$proto" --dport "$ipt_port" -j ACCEPT >/dev/null 2>&1 ||
					"$ipt_cmd" -I INPUT 1 -p "$proto" --dport "$ipt_port" -j ACCEPT >/dev/null 2>&1 || return 1
			fi
		done
		;;
	*) return 1 ;;
	esac
}

# 回收单个端口规格
# 参数: $1 backend  $2 spec
_firewall_close_port() {
	local backend="$1" spec="$2"
	local port="${spec%/*}" proto="${spec#*/}"
	case "$backend" in
	firewalld)
		firewall-cmd --permanent --remove-port="$spec" >/dev/null 2>&1 || true
		;;
	ufw)
		local ufw_spec="${port/-/:}/${proto}"
		ufw --force delete allow "$ufw_spec" >/dev/null 2>&1 || true
		;;
	nftables)
		local chain_info family table chain handle
		chain_info="$(_firewall_nft_input_chain)" || return 0
		read -r family table chain <<<"$chain_info"
		while IFS= read -r handle; do
			[[ -n "$handle" ]] && nft delete rule "$family" "$table" "$chain" handle "$handle" >/dev/null 2>&1 || true
		done < <(LC_ALL=C nft -a list chain "$family" "$table" "$chain" 2>/dev/null |
			awk -v proto="$proto" -v port="$port" '
				$0 ~ (proto "[[:space:]]+dport[[:space:]]+" port "([[:space:]]|$)") && $0 ~ /accept/ && $0 ~ /xrayctl-managed/ {
					for (i = 1; i <= NF; i++) if ($i == "handle" && i < NF) { print $(i + 1); break }
				}
			')
		;;
	iptables)
		local ipt_port="${port/-/:}" ipt_cmd
		for ipt_cmd in iptables ip6tables; do
			command -v "$ipt_cmd" >/dev/null 2>&1 || continue
			while "$ipt_cmd" -C INPUT -p "$proto" --dport "$ipt_port" -j ACCEPT >/dev/null 2>&1; do
				"$ipt_cmd" -D INPUT -p "$proto" --dport "$ipt_port" -j ACCEPT >/dev/null 2>&1 || break
			done
		done
		;;
	esac
}

# 使防火墙持久化生效
# 参数: $1 backend
_firewall_commit() {
	local backend="$1"
	case "$backend" in
	firewalld)
		firewall-cmd --reload >/dev/null 2>&1 || return 1
		;;
	iptables)
		if command -v netfilter-persistent >/dev/null 2>&1; then
			netfilter-persistent save >/dev/null 2>&1 || true
		elif command -v iptables-save >/dev/null 2>&1 && [[ -d /etc/iptables ]]; then
			iptables-save >/etc/iptables/rules.v4 2>/dev/null || true
			command -v ip6tables-save >/dev/null 2>&1 && ip6tables-save >/etc/iptables/rules.v6 2>/dev/null || true
		fi
		;;
	nftables)
		if [[ -w /etc/nftables.conf ]] && command -v nft >/dev/null 2>&1 &&
			systemctl is-enabled nftables >/dev/null 2>&1; then
			local tmp="/etc/nftables.conf.xrayctl.tmp.$$"
			{
				printf '#!/usr/sbin/nft -f\nflush ruleset\n'
				nft list ruleset 2>/dev/null
			} >"$tmp" && mv -f "$tmp" /etc/nftables.conf || rm -f "$tmp"
		fi
		;;
	esac
}

_firewall_in_list() {
	local target="$1"
	shift
	local item
	for item in "$@"; do
		[[ "$item" == "$target" ]] && return 0
	done
	return 1
}

_firewall_read_state() {
	[[ -f "$XRAY_FIREWALL_STATE" ]] || return 0
	awk 'NF == 2 { print $1, $2 }' "$XRAY_FIREWALL_STATE"
}

_firewall_write_state() {
	local backend="$1"
	shift
	mkdir -p "$XRAY_STATE_DIR"
	if (($# == 0)); then
		rm -f "$XRAY_FIREWALL_STATE"
		return 0
	fi
	local tmp="${XRAY_FIREWALL_STATE}.tmp.$$" spec
	: >"$tmp"
	for spec in "$@"; do
		printf '%s %s\n' "$backend" "$spec" >>"$tmp"
	done
	mv -f "$tmp" "$XRAY_FIREWALL_STATE"
}

# 同步当前节点所需端口到系统活跃防火墙
# 参数: $1 可选，静默模式传 quiet
firewall_sync() {
	local quiet="${1:-}"
	local backend
	backend="$(firewall_detect)"

	local desired=() spec
	while IFS= read -r spec; do
		[[ -n "$spec" ]] && desired+=("$spec")
	done < <(firewall_collect_ports)

	local prev_specs=() prev_backend prev_spec
	while read -r prev_backend prev_spec; do
		[[ -n "$prev_spec" ]] || continue
		if [[ "$prev_backend" == "$backend" ]]; then
			prev_specs+=("$prev_spec")
		fi
	done < <(_firewall_read_state)

	if [[ "$backend" == "none" ]]; then
		if [[ "$quiet" != "quiet" ]]; then
			printf '%b[信息]%b 本地防火墙: %b未启用%b（如有云安全组请放行节点端口）\n' "$CYAN" "$NC" "$YELLOW" "$NC"
		fi
		return 0
	fi

	local next_managed=() changed=0 opened=() closed=() failed=()

	for spec in "${desired[@]}"; do
		if _firewall_in_list "$spec" "${prev_specs[@]}"; then
			if ! _firewall_has_port "$backend" "$spec"; then
				if _firewall_open_port "$backend" "$spec"; then
					changed=1
					opened+=("$spec")
				else
					failed+=("$spec")
				fi
			fi
			next_managed+=("$spec")
		elif _firewall_has_port "$backend" "$spec"; then
			# 用户原先已手动放行，记录不接管，避免卸载时误删
			continue
		else
			if _firewall_open_port "$backend" "$spec"; then
				changed=1
				opened+=("$spec")
				next_managed+=("$spec")
			else
				failed+=("$spec")
			fi
		fi
	done

	for spec in "${prev_specs[@]}"; do
		if ! _firewall_in_list "$spec" "${desired[@]}"; then
			_firewall_close_port "$backend" "$spec"
			changed=1
			closed+=("$spec")
		fi
	done

	if ((changed == 1)); then
		_firewall_commit "$backend" || true
	fi
	_firewall_write_state "$backend" "${next_managed[@]}"

	if [[ "$quiet" != "quiet" ]]; then
		if ((${#opened[@]} > 0)); then
			log_ok "防火墙 (${backend}) 已自动放行端口: ${opened[*]}"
		fi
		if ((${#closed[@]} > 0)); then
			log_info "防火墙 (${backend}) 已回收不再使用的端口: ${closed[*]}"
		fi
		if ((${#failed[@]} > 0)); then
			log_warn "防火墙 (${backend}) 放行失败，请手动处理: ${failed[*]}"
		fi
	fi
	((${#failed[@]} == 0))
}

# 打印防火墙状态与云主机安全组放行提醒
firewall_print_summary() {
	local backend
	backend="$(firewall_detect)"
	local ports=() spec
	while IFS= read -r spec; do
		[[ -n "$spec" ]] && ports+=("$spec")
	done < <(firewall_collect_ports)

	if [[ "$backend" == "none" ]]; then
		printf '  本地防火墙 : %b未启用%b\n' "$YELLOW" "$NC"
	else
		printf '  本地防火墙 : %b已启用 (%s)%b\n' "$GREEN" "$backend" "$NC"
	fi
	if ((${#ports[@]} > 0)); then
		if [[ "$backend" == "none" ]]; then
			printf '  需放行端口 : %b%s%b（如有云安全组请放行）\n' "$YELLOW" "${ports[*]}" "$NC"
		else
			printf '  需放行端口 : %b%s%b（本地已放行，有云安全组请同步放行）\n' "$YELLOW" "${ports[*]}" "$NC"
		fi
	else
		printf '  需放行端口 : %b无%b\n' "$GRAY" "$NC"
	fi
}

# 卸载时回收所有由 xrayctl 放行的防火墙规则
firewall_cleanup() {
	[[ -f "$XRAY_FIREWALL_STATE" ]] || return 0
	local active_backend prev_backend prev_spec touched_backends=()
	active_backend="$(firewall_detect)"

	while read -r prev_backend prev_spec; do
		[[ -n "$prev_backend" && -n "$prev_spec" ]] || continue
		if [[ "$prev_backend" == "$active_backend" || "$active_backend" == "none" ]]; then
			_firewall_close_port "$prev_backend" "$prev_spec"
			if ! _firewall_in_list "$prev_backend" "${touched_backends[@]}"; then
				touched_backends+=("$prev_backend")
			fi
		fi
	done < <(_firewall_read_state)

	local b
	for b in "${touched_backends[@]}"; do
		_firewall_commit "$b" >/dev/null 2>&1 || true
	done
	rm -f "$XRAY_FIREWALL_STATE"
}
