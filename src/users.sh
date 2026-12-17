# 单节点多用户管理模块（支持 VLESS 3种 / Hysteria2 / VMess / SOCKS5 / HTTP；被 source 时无副作用）

# 返回节点使用的用户列表类型：clients | accounts | none
# 参数: $1 tag
_node_user_store() {
	local ntype
	ntype="$(node_detect_type "$1")"
	case "$ntype" in
	vless-reality | vless-xhttp-reality | vless-xhttp-tls | hysteria2 | vmess-tcp)
		printf 'clients\n'
		;;
	socks5 | http)
		printf 'accounts\n'
		;;
	*)
		printf 'none\n'
		;;
	esac
}

# 统计节点下的用户数量（单用户节点返回 1，dokodemo 返回 0）
# 参数: $1 tag
node_user_count() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json"
	[[ -f "$cfg" ]] || { printf '0\n'; return 0; }
	local store
	store="$(_node_user_store "$tag")"
	case "$store" in
	clients) jq -r '(.inbounds[0].settings.clients // []) | length' "$cfg" ;;
	accounts) jq -r '(.inbounds[0].settings.accounts // []) | length' "$cfg" ;;
	*)
		local ntype
		ntype="$(node_detect_type "$tag")"
		[[ "$ntype" == "ss2022" ]] && printf '1\n' || printf '0\n'
		;;
	esac
}

# 列出节点全部用户（每行格式: "<1-based序号>\t<用户名>\t<凭证>"）
# 参数: $1 tag
node_list_users() {
	local tag="$1" cfg="${XRAY_CONFD_DIR}/${1}.json"
	[[ -f "$cfg" ]] || return 1
	local store
	store="$(_node_user_store "$tag")"
	case "$store" in
	clients)
		jq -r '
			(.inbounds[0].settings.clients // [])
			| to_entries[]
			| [
				(.key + 1),
				(if (.value.email // "") != "" then .value.email elif .key == 0 then "default" else "user-\(.key + 1)" end),
				(.value.id // .value.auth // "")
			] | @tsv
		' "$cfg"
		;;
	accounts)
		jq -r '
			(.inbounds[0].settings.accounts // [])
			| to_entries[]
			| [(.key + 1), (.value.user // "default"), (.value.pass // "")]
			| @tsv
		' "$cfg"
		;;
	*)
		return 1
		;;
	esac
}

# 根据用户输入（用户名、1-based 序号或空字符串）解析出 0-based 数组下标
# 参数: $1 tag  $2 user_ref（可空，默认 0）
# 输出: 0-based 下标
node_resolve_user_index() {
	local tag="$1" ref="${2:-}" cfg="${XRAY_CONFD_DIR}/${1}.json"
	[[ -f "$cfg" ]] || return 1
	local count
	count="$(node_user_count "$tag")"
	((count > 0)) || return 1

	if [[ -z "$ref" ]]; then
		printf '0\n'
		return 0
	fi

	# 先按用户名精确匹配
	local idx name _cred
	while IFS=$'\t' read -r idx name _cred; do
		if [[ "$name" == "$ref" ]]; then
			printf '%d\n' "$((idx - 1))"
			return 0
		fi
	done < <(node_list_users "$tag")

	# 再按 1-based 序号匹配
	if [[ "$ref" =~ ^[0-9]+$ ]] && ((ref >= 1 && ref <= count)); then
		printf '%d\n' "$((ref - 1))"
		return 0
	fi
	return 1
}

# 根据 0-based 下标读取用户名
# 参数: $1 tag  $2 0-based index
node_user_name_by_index() {
	local tag="$1" idx="${2:-0}" cfg="${XRAY_CONFD_DIR}/${1}.json"
	local store name=""
	store="$(_node_user_store "$tag")"
	case "$store" in
	clients)
		name="$(jq -r --argjson i "$idx" '.inbounds[0].settings.clients[$i].email // empty' "$cfg" 2>/dev/null || true)"
		if [[ -z "$name" ]]; then
			((idx == 0)) && name="default" || name="user-$((idx + 1))"
		fi
		;;
	accounts)
		name="$(jq -r --argjson i "$idx" '.inbounds[0].settings.accounts[$i].user // empty' "$cfg" 2>/dev/null || true)"
		[[ -z "$name" ]] && name="user-$((idx + 1))"
		;;
	*)
		name="default"
		;;
	esac
	printf '%s\n' "$name"
}

# 打印节点用户列表表格
# 参数: $1 tag
node_users_print_table() {
	local tag="$1" ntype
	ntype="$(node_detect_type "$tag")"
	if ! proto_supports_multi_user "$ntype"; then
		log_warn "节点 ${tag} (${ntype}) 不支持单端口多用户管理（如需多组配置请直接添加新节点）。"
		return 1
	fi

	printf '\n%b节点 %s (%s) 用户列表:%b\n' "$BOLD" "$tag" "$ntype" "$NC"
	local rows=("序号"$'\t'"用户名 (Email / User)"$'\t'"凭证 (UUID / Password)")
	local idx name cred
	while IFS=$'\t' read -r idx name cred; do
		rows+=("${idx}"$'\t'"${name}"$'\t'"${cred}")
	done < <(node_list_users "$tag")
	print_table --indent "  " "${rows[@]}"
}

# 为指定节点新增一个用户（经 xray run -test 原子校验通过后生效）
# 参数: $1 tag  $2 用户名（字母/数字/._-/@）  $3 可选自定义凭证（UUID 或密码，留空自动生成）
# 返回: 0 成功 / 1 失败
node_user_add() {
	local tag="$1" raw_name="$2" cred="${3:-}"
	local cfg="${XRAY_CONFD_DIR}/${tag}.json"
	local meta="${XRAY_META_DIR}/${tag}.json"
	[[ -f "$cfg" ]] || { log_err "节点 ${tag} 不存在。"; return 1; }

	local ntype
	ntype="$(node_detect_type "$tag")"
	if ! proto_supports_multi_user "$ntype"; then
		log_err "协议 ${ntype} 不支持单端口多用户管理，如需隔离请使用 'xrayctl add' 新建节点。"
		return 1
	fi

	# 校验用户名格式（允许常用邮箱/昵称字符，禁止空格和特殊分隔符）
	if [[ -z "$raw_name" || ! "$raw_name" =~ ^[A-Za-z0-9._@-]{1,48}$ ]]; then
		log_err "用户名无效: '${raw_name}'（仅允许 1-48 位字母、数字、._-@）。"
		return 1
	fi

	# 重名检查
	local _idx existing _c
	while IFS=$'\t' read -r _idx existing _c; do
		if [[ "$existing" == "$raw_name" ]]; then
			log_err "节点 ${tag} 中已存在名为 '${raw_name}' 的用户，请换一个名称。"
			return 1
		fi
	done < <(node_list_users "$tag")

	local inbound_json meta_json
	inbound_json="$(cat "$cfg")"
	if [[ -f "$meta" ]]; then
		meta_json="$(cat "$meta")"
	else
		meta_json="$(jq -nc --arg t "$ntype" '{type:$t}')"
	fi

	case "$ntype" in
	vless-reality)
		[[ -z "$cred" ]] && cred="$(gen_uuid)"
		inbound_json="$(jq --arg id "$cred" --arg email "$raw_name" \
			'.inbounds[0].settings.clients += [{id:$id, flow:"xtls-rprx-vision", email:$email}]' <<<"$inbound_json")"
		;;
	vless-xhttp-reality | vless-xhttp-tls | vmess-tcp)
		[[ -z "$cred" ]] && cred="$(gen_uuid)"
		inbound_json="$(jq --arg id "$cred" --arg email "$raw_name" \
			'.inbounds[0].settings.clients += [{id:$id, email:$email}]' <<<"$inbound_json")"
		;;
	hysteria2)
		[[ -z "$cred" ]] && cred="$(gen_random_alnum 20)"
		inbound_json="$(jq --arg auth "$cred" --arg email "$raw_name" \
			'.inbounds[0].settings.clients += [{auth:$auth, email:$email}]' <<<"$inbound_json")"
		;;
	socks5 | http)
		[[ -z "$cred" ]] && cred="$(gen_random_alnum 16)"
		inbound_json="$(jq --arg user "$raw_name" --arg pass "$cred" \
			'.inbounds[0].settings.accounts += [{user:$user, pass:$pass}]' <<<"$inbound_json")"
		;;
	esac

	write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		svc_action restart xray || {
			log_err "重启 xray.service 失败，请执行 'xrayctl doctor' 检查。"
			return 1
		}
	fi
	return 0
}

# 从指定节点删除一个用户（至少保留 1 个用户，删除后立即生效）
# 参数: $1 tag  $2 user_ref（用户名或 1-based 序号）
# 返回: 0 成功 / 1 失败
node_user_del() {
	local tag="$1" ref="$2"
	local cfg="${XRAY_CONFD_DIR}/${tag}.json"
	local meta="${XRAY_META_DIR}/${tag}.json"
	[[ -f "$cfg" ]] || { log_err "节点 ${tag} 不存在。"; return 1; }

	local ntype
	ntype="$(node_detect_type "$tag")"
	if ! proto_supports_multi_user "$ntype"; then
		log_err "协议 ${ntype} 不支持单端口多用户管理。"
		return 1
	fi

	local count
	count="$(node_user_count "$tag")"
	if ((count <= 1)); then
		log_err "节点 ${tag} 当前仅剩 1 个用户，无法删除（如需移除整个节点请执行 'xrayctl del ${tag}'）。"
		return 1
	fi

	local idx
	idx="$(node_resolve_user_index "$tag" "$ref")" || {
		log_err "节点 ${tag} 中未找到用户: '${ref}'。"
		return 1
	}

	local inbound_json meta_json store
	inbound_json="$(cat "$cfg")"
	if [[ -f "$meta" ]]; then
		meta_json="$(cat "$meta")"
	else
		meta_json="$(jq -nc --arg t "$ntype" '{type:$t}')"
	fi

	store="$(_node_user_store "$tag")"
	if [[ "$store" == "clients" ]]; then
		inbound_json="$(jq --argjson i "$idx" 'del(.inbounds[0].settings.clients[$i])' <<<"$inbound_json")"
	else
		inbound_json="$(jq --argjson i "$idx" 'del(.inbounds[0].settings.accounts[$i])' <<<"$inbound_json")"
	fi

	write_node_atomic "$tag" "$inbound_json" "$meta_json" || return 1
	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		svc_action restart xray || {
			log_err "重启 xray.service 失败，请执行 'xrayctl doctor' 检查。"
			return 1
		}
	fi
	return 0
}
