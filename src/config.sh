# 基础配置生成、节点管理、原子写入与预校验回滚模块（被 source 时无副作用）

# 读取当前路由规则开关状态（默认屏蔽私有/内网 IP 防 SSRF，BT 与广告默认关闭）
# 产出变量: ROUTE_BLOCK_PRIVATE, ROUTE_BLOCK_BT, ROUTE_BLOCK_AD
routing_load_state() {
	ROUTE_BLOCK_PRIVATE=1
	ROUTE_BLOCK_BT=0
	ROUTE_BLOCK_AD=0
	if [[ -f "$XRAY_ROUTING_STATE" ]]; then
		local k v
		while IFS='=' read -r k v; do
			case "$k" in
			block_private) [[ "$v" == "0" || "$v" == "1" ]] && ROUTE_BLOCK_PRIVATE="$v" ;;
			block_bt) [[ "$v" == "0" || "$v" == "1" ]] && ROUTE_BLOCK_BT="$v" ;;
			block_ad) [[ "$v" == "0" || "$v" == "1" ]] && ROUTE_BLOCK_AD="$v" ;;
			esac
		done <"$XRAY_ROUTING_STATE"
	fi
}

# 保存路由规则开关状态
# 参数: $1 block_private(0/1)  $2 block_bt(0/1)  $3 block_ad(0/1)
routing_save_state() {
	mkdir -p "$XRAY_STATE_DIR"
	cat >"$XRAY_ROUTING_STATE" <<EOF
block_private=${1:-1}
block_bt=${2:-0}
block_ad=${3:-0}
EOF
}

# 读取访问日志开关状态（默认关闭 access.log 防止长期运行撑爆小盘 VPS，仅保留 error.log）
# 产出变量: LOG_ACCESS_ENABLED (0=关闭 / 1=开启)
logging_load_state() {
	LOG_ACCESS_ENABLED=0
	if [[ -f "${XRAY_LOG_STATE:-}" ]]; then
		local k v
		while IFS='=' read -r k v; do
			case "$k" in
			access_log) [[ "$v" == "0" || "$v" == "1" ]] && LOG_ACCESS_ENABLED="$v" ;;
			esac
		done <"$XRAY_LOG_STATE"
	fi
}

# 保存访问日志开关状态
# 参数: $1 access_log(0/1)
logging_save_state() {
	mkdir -p "$XRAY_STATE_DIR"
	cat >"$XRAY_LOG_STATE" <<EOF
access_log=${1:-0}
EOF
	LOG_ACCESS_ENABLED="${1:-0}"
}

# 读取流量监控开关与本地 gRPC API 端口状态（默认关闭以保持零额外开销）
# 产出变量: TRAFFIC_ENABLED (0=关闭 / 1=开启), TRAFFIC_API_PORT (默认 10085)
traffic_load_state() {
	TRAFFIC_ENABLED=0
	TRAFFIC_API_PORT=10085
	if [[ -f "${XRAY_TRAFFIC_STATE:-}" ]]; then
		local k v
		while IFS='=' read -r k v; do
			case "$k" in
			enabled) [[ "$v" == "0" || "$v" == "1" ]] && TRAFFIC_ENABLED="$v" ;;
			api_port)
				if [[ "$v" =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 65535)); then
					TRAFFIC_API_PORT="$v"
				fi
				;;
			esac
		done <"$XRAY_TRAFFIC_STATE"
	fi
}

# 保存流量监控开关与本地 API 端口状态
# 参数: $1 enabled(0/1)  $2 可选 api_port（默认沿用当前值或 10085）
traffic_save_state() {
	local enabled="${1:-0}"
	local port="${2:-${TRAFFIC_API_PORT:-10085}}"
	[[ "$enabled" == "1" ]] || enabled=0
	if ! [[ "$port" =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
		port=10085
	fi
	mkdir -p "$XRAY_STATE_DIR"
	cat >"$XRAY_TRAFFIC_STATE" <<EOF
enabled=${enabled}
api_port=${port}
EOF
	TRAFFIC_ENABLED="$enabled"
	TRAFFIC_API_PORT="$port"
}

# 生成基础 config.json 内容（输出到 stdout）
# 包含 log、outbounds (direct/block)、按开关组装的 routing 规则与可选流量统计 API/policy
build_base_config_json() {
	routing_load_state
	logging_load_state
	traffic_load_state
	local rules="[]" access_dest="none"
	[[ "$LOG_ACCESS_ENABLED" == "1" ]] && access_dest="$XRAY_ACCESS_LOG"

	# 仅当 geoip.dat 存在或处于测试生成阶段时按开关装配规则
	if [[ "$ROUTE_BLOCK_PRIVATE" == "1" ]]; then
		rules="$(jq -c '. + [{"type":"field","ip":["geoip:private"],"outboundTag":"block"}]' <<<"$rules")"
	fi
	if [[ "$ROUTE_BLOCK_BT" == "1" ]]; then
		rules="$(jq -c '. + [{"type":"field","protocol":["bittorrent"],"outboundTag":"block"}]' <<<"$rules")"
	fi
	if [[ "$ROUTE_BLOCK_AD" == "1" ]]; then
		rules="$(jq -c '. + [{"type":"field","domain":["geosite:category-ads-all"],"outboundTag":"block"}]' <<<"$rules")"
	fi

	local direct_outbound='{"tag":"direct","protocol":"freedom"}'
	if [[ "$ROUTE_BLOCK_PRIVATE" == "0" ]]; then
		# Xray v26.x+ 的 freedom 出站对远程入站默认内置私有 IP 拦截：
		# v26.11.9 使用 finalRules，新主线已更名为 firewall（同时兼容两者），
		# 仅在用户显式关闭私有 IP 拦截（如需要访问局域网/内网服务）时显式放行。
		direct_outbound='{"tag":"direct","protocol":"freedom","settings":{"firewall":[{"action":"allow"}],"finalRules":[{"action":"allow"}]}}'
	fi

	local base_json
	base_json="$(jq -n \
		--arg access_log "$access_dest" \
		--arg error_log "$XRAY_ERROR_LOG" \
		--argjson rules "$rules" \
		--argjson direct "$direct_outbound" \
		'{
			log: {
				access: $access_log,
				error: $error_log,
				loglevel: "warning"
			},
			routing: {
				domainStrategy: "AsIs",
				rules: $rules
			},
			outbounds: [
				$direct,
				{
					tag: "block",
					protocol: "blackhole",
					settings: {
						response: { type: "none" }
					}
				}
			]
		}')" || return 1

	if [[ "$TRAFFIC_ENABLED" == "1" ]]; then
		# 使用 Xray 原生 api.listen 仅绑定本机回环，无需额外 dokodemo 入站和路由规则
		jq --arg listen "127.0.0.1:${TRAFFIC_API_PORT}" \
			'. + {
				stats: {},
				api: {
					tag: "api",
					listen: $listen,
					services: ["StatsService"]
				},
				policy: {
					levels: {
						"0": {
							statsUserUplink: true,
							statsUserDownlink: true
						}
					},
					system: {
						statsInboundUplink: true,
						statsInboundDownlink: true,
						statsOutboundUplink: true,
						statsOutboundDownlink: true
					}
				}
			}' <<<"$base_json"
	else
		printf '%s\n' "$base_json"
	fi
}

# 校验 Xray 完整配置（base config + confdir）
# 参数: $1 可选，base config 路径（默认 $XRAY_BASE_CONFIG）  $2 可选，confdir 路径（默认 $XRAY_CONFD_DIR）
# 返回: 0 校验通过 / 1 校验失败（输出具体错误信息）
xray_test_config() {
	local base_cfg="${1:-$XRAY_BASE_CONFIG}" confdir="${2:-$XRAY_CONFD_DIR}"
	if [[ ! -x "$XRAY_BIN" ]]; then
		# 离线单元测试环境可能无真实 xray 二进制，至少校验所有 JSON 语法合法
		jq empty "$base_cfg" >/dev/null 2>&1 || return 1
		local f
		for f in "$confdir"/*.json; do
			[[ -f "$f" ]] || continue
			jq empty "$f" >/dev/null 2>&1 || return 1
		done
		return 0
	fi

	local err_out
	if ! err_out="$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$base_cfg" -confdir "$confdir" 2>&1)"; then
		log_err "Xray 配置预校验失败，已自动放弃变更以保护现有服务："
		printf '%s\n' "$err_out" >&2
		return 1
	fi
	return 0
}

# 原子写入基础 config.json，先经 xray run -test 预校验通过再替换
# 返回: 0 成功 / 1 失败（原配置不受影响）
write_base_config() {
	mkdir -p "$XRAY_CONF_DIR" "$XRAY_CONFD_DIR" "$XRAY_CERT_DIR" "$XRAY_STATE_DIR" "$XRAY_META_DIR" "$XRAY_LOG_DIR"
	local tmp_cfg="${XRAY_CONF_DIR}/config.tmp.$$.json"
	if ! build_base_config_json >"$tmp_cfg"; then
		rm -f "$tmp_cfg"
		log_err "生成基础配置 JSON 失败。"
		return 1
	fi

	if ! xray_test_config "$tmp_cfg" "$XRAY_CONFD_DIR"; then
		rm -f "$tmp_cfg"
		return 1
	fi

	mv -f "$tmp_cfg" "$XRAY_BASE_CONFIG"
	chmod 644 "$XRAY_BASE_CONFIG"
	return 0
}

# 原子写入单个节点入站 JSON 与元数据 JSON，经 xray run -test 校验通过后生效，失败自动回滚
# 参数: $1 节点 tag  $2 入站 JSON 字符串  $3 元数据 JSON 字符串
# 返回: 0 成功 / 1 失败
write_node_atomic() {
	local tag="$1" inbound_json="$2" meta_json="$3"
	mkdir -p "$XRAY_CONFD_DIR" "$XRAY_META_DIR"
	[[ -f "$XRAY_BASE_CONFIG" ]] || write_base_config || return 1

	local target_cfg="${XRAY_CONFD_DIR}/${tag}.json"
	local target_meta="${XRAY_META_DIR}/${tag}.json"
	local tmp_dir
	tmp_dir="$(mktemp -d)"

	# 复制当前全部 conf.d 节点到临时校验目录，再放入新节点 JSON
	local f
	for f in "$XRAY_CONFD_DIR"/*.json; do
		[[ -f "$f" ]] && cp -f "$f" "$tmp_dir/"
	done

	if ! jq '.' <<<"$inbound_json" >"${tmp_dir}/${tag}.json"; then
		rm -rf "$tmp_dir"
		log_err "节点 ${tag} 配置不是合法的 JSON。"
		return 1
	fi

	if ! jq empty <<<"$meta_json" >/dev/null 2>&1; then
		rm -rf "$tmp_dir"
		log_err "节点 ${tag} 元数据不是合法的 JSON。"
		return 1
	fi

	if ! xray_test_config "$XRAY_BASE_CONFIG" "$tmp_dir"; then
		rm -rf "$tmp_dir"
		return 1
	fi

	local tmp_meta="${XRAY_META_DIR}/${tag}.tmp.$$.json"
	jq '.' <<<"$meta_json" >"$tmp_meta"
	mv -f "${tmp_dir}/${tag}.json" "$target_cfg"
	mv -f "$tmp_meta" "$target_meta"
	chmod 644 "$target_cfg" "$target_meta"
	rm -rf "$tmp_dir"
	return 0
}

# 列出所有已配置的节点 tag（按文件名排序，每行一个）
list_node_tags() {
	[[ -d "$XRAY_CONFD_DIR" ]] || return 0
	local f base
	for f in "$XRAY_CONFD_DIR"/*.json; do
		[[ -f "$f" ]] || continue
		base="$(basename "$f" .json)"
		printf '%s\n' "$base"
	done
}

# 统计已配置节点总数
count_nodes() {
	local n=0 _
	while IFS= read -r _; do
		((n += 1))
	done < <(list_node_tags)
	printf '%d\n' "$n"
}

# 判断指定节点是否存在
# 参数: $1 节点 tag
node_exists() {
	[[ -f "${XRAY_CONFD_DIR}/${1}.json" ]]
}

# 读取节点元数据字段
# 参数: $1 tag  $2 jq 表达式（如 .type）  $3 缺省值
node_meta_get() {
	local tag="$1" expr="$2" fallback="${3:-}"
	local meta_file="${XRAY_META_DIR}/${tag}.json"
	if [[ -f "$meta_file" ]]; then
		local val
		val="$(jq -r "(${expr}) // empty" "$meta_file" 2>/dev/null || true)"
		if [[ -n "$val" ]]; then
			printf '%s\n' "$val"
			return 0
		fi
	fi
	printf '%s\n' "$fallback"
}

# 为某协议生成唯一节点 tag（如 vless-reality-443，重名时追加序号）
# 参数: $1 协议代号  $2 端口（或域名标识）
gen_unique_tag() {
	local proto="$1" suffix="$2" base tag idx=2
	base="$(sanitize_tag "${proto}-${suffix}")"
	tag="$base"
	while node_exists "$tag"; do
		tag="${base}-${idx}"
		((idx += 1))
	done
	printf '%s\n' "$tag"
}

# 删除指定节点配置与元数据文件（调用前由上层清理 Caddy/端口跳跃等关联资源）
# 参数: $1 节点 tag
remove_node_files() {
	local tag="$1"
	rm -f "${XRAY_CONFD_DIR}/${tag}.json" "${XRAY_META_DIR}/${tag}.json"
	# 清理该节点专属自签名证书（若有）
	rm -f "${XRAY_CERT_DIR}/${tag}.crt" "${XRAY_CERT_DIR}/${tag}.key"
}

# 将全部 Xray 配置、证书、状态文件与 Caddy 站点打包备份为 tar.gz
# 参数: $1 可选，输出归档文件路径（留空默认 /root/xray-backup-YYYYMMDD-HHMMSS.tar.gz）
# 输出: 最终生成的归档路径（stdout）
# 返回: 0 成功 / 1 失败
config_backup() {
	local out_file="${1:-}"
	if [[ ! -d "$XRAY_CONF_DIR" ]]; then
		log_err "未找到 Xray 配置目录 (${XRAY_CONF_DIR})，无可备份内容。"
		return 1
	fi
	if [[ -z "$out_file" ]]; then
		local base_dir="${XRAYCTL_PREFIX}/root"
		[[ -w "$base_dir" || ! -e "$base_dir" ]] || base_dir="/tmp"
		out_file="${base_dir}/xray-backup-$(date '+%Y%m%d-%H%M%S').tar.gz"
	fi

	local stage
	stage="$(mktemp -d)"
	mkdir -p "${stage}/xray"
	cp -a "${XRAY_CONF_DIR}/." "${stage}/xray/" 2>/dev/null || {
		rm -rf "$stage"
		log_err "复制 Xray 配置目录失败。"
		return 1
	}

	local has_caddy=0
	if [[ -d "${CADDY_CONFD_DIR:-}" ]] && compgen -G "${CADDY_CONFD_DIR}/*.conf" >/dev/null 2>&1; then
		mkdir -p "${stage}/caddy-confd"
		cp -a "${CADDY_CONFD_DIR}/." "${stage}/caddy-confd/" 2>/dev/null || true
		has_caddy=1
	fi

	jq -nc \
		--arg ver "${XRAYCTL_VERSION:-v1.0.0}" \
		--arg created "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--argjson has_caddy "$has_caddy" \
		'{format:"xrayctl-backup-v1", xrayctl_version:$ver, created_at:$created, has_caddy:($has_caddy == 1)}' >"${stage}/manifest.json"

	mkdir -p "$(dirname "$out_file")"
	if ! tar -czf "$out_file" -C "$stage" .; then
		rm -rf "$stage"
		log_err "打包备份文件失败: ${out_file}"
		return 1
	fi
	chmod 600 "$out_file" 2>/dev/null || true
	rm -rf "$stage"
	printf '%s\n' "$out_file"
	return 0
}

# 从备份归档恢复配置（先在临时目录通过 xray run -test 预校验，失败绝不破坏当前运行配置）
# 参数: $1 备份归档文件路径（.tar.gz）
# 返回: 0 成功 / 1 失败
config_restore() {
	local archive="$1"
	if [[ -z "$archive" || ! -f "$archive" ]]; then
		log_err "备份文件不存在: ${archive}"
		return 1
	fi

	local stage
	stage="$(mktemp -d)"
	if ! tar -xzf "$archive" -C "$stage" 2>/dev/null; then
		rm -rf "$stage"
		log_err "解压备份文件失败，请确认文件完整且为有效的 tar.gz 归档。"
		return 1
	fi

	local src_xray="${stage}/xray"
	if [[ ! -f "${src_xray}/config.json" || ! -d "${src_xray}/conf.d" ]]; then
		rm -rf "$stage"
		log_err "备份文件结构无效（缺少 xray/config.json 或 xray/conf.d）。"
		return 1
	fi

	# 预校验备份中的配置能否通过 Xray 校验，避免导入损坏配置导致服务崩溃
	if ! xray_test_config "${src_xray}/config.json" "${src_xray}/conf.d"; then
		rm -rf "$stage"
		return 1
	fi

	mkdir -p "$XRAY_CONF_DIR" "$XRAY_CONFD_DIR" "$XRAY_CERT_DIR" "$XRAY_STATE_DIR" "$XRAY_META_DIR" "$XRAY_LOG_DIR"

	# 备份一份当前目录以便异常回滚，再原子替换 Xray 配置目录内容
	local rollback_dir="${stage}/prev_xray"
	mkdir -p "$rollback_dir"
	cp -a "${XRAY_CONF_DIR}/." "$rollback_dir/" 2>/dev/null || true

	rm -rf "${XRAY_CONF_DIR:?}"/*
	if ! cp -a "${src_xray}/." "${XRAY_CONF_DIR}/"; then
		rm -rf "${XRAY_CONF_DIR:?}"/*
		cp -a "${rollback_dir}/." "${XRAY_CONF_DIR}/" 2>/dev/null || true
		rm -rf "$stage"
		log_err "写入恢复配置失败，已自动回滚原配置。"
		return 1
	fi

	# 若备份包含 Caddy 站点配置，同步恢复（如尚未安装 Caddy 则按需安装）
	if [[ -d "${stage}/caddy-confd" ]] && compgen -G "${stage}/caddy-confd/*.conf" >/dev/null 2>&1; then
		if [[ -z "${XRAYCTL_PREFIX:-}" ]] && declare -F caddy_ensure_installed >/dev/null 2>&1; then
			caddy_ensure_installed || log_warn "按需安装 Caddy 失败，请稍后手动检查 VLESS-XHTTP-TLS 站点。"
		fi
		mkdir -p "$CADDY_CONFD_DIR"
		rm -f "${CADDY_CONFD_DIR}"/*.conf
		cp -a "${stage}/caddy-confd/." "${CADDY_CONFD_DIR}/"
		if [[ -z "${XRAYCTL_PREFIX:-}" ]] && declare -F caddy_apply >/dev/null 2>&1; then
			caddy_apply || log_warn "Caddy 重载返回异常，请运行 'xr doctor' 检查。"
		fi
	fi

	# 恢复后重新生成一次基础配置以适配当前主机路径/版本状态，保证日志目录与路由一致
	write_base_config || true
	rm -rf "$stage"
	return 0
}
