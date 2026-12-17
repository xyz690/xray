# Xray 轻量实时流量监控模块（基于 Xray 原生 StatsService gRPC API；被 source 时无副作用）

# 将字节数格式化为人类可读的二进制单位（纯 awk 实现，不依赖 numfmt）
# 参数: $1 字节数（非负整数/浮点数，空或非法值按 0 处理）
# 输出: 如 "0 B"、"512 B"、"1.50 KiB"、"25.40 MiB"、"3.12 GiB"
traffic_format_bytes() {
	local raw="${1:-0}"
	awk -v v="$raw" 'BEGIN {
		val = v + 0
		if (val < 0) val = 0
		if (val < 1024) {
			printf "%.0f B\n", val
			exit
		}
		split("B KiB MiB GiB TiB PiB", u, " ")
		idx = 1
		while (val >= 1024 && idx < 6) {
			val /= 1024
			idx++
		}
		printf "%.2f %s\n", val, u[idx]
	}'
}

# 将字节/秒格式化为速率文本（如 "1.25 MiB/s"）
# 参数: $1 字节/秒
traffic_format_rate() {
	local bps="${1:-0}"
	printf '%s/s\n' "$(traffic_format_bytes "$bps")"
}

# 调用 Xray gRPC StatsService 查询原始统计 JSON（输出到 stdout）
# 参数: $1 可选，"reset" 表示查询同时重置计数器
# 返回: 0 成功 / 1 失败
traffic_query_raw() {
	local mode="${1:-}"
	traffic_load_state

	if [[ "$TRAFFIC_ENABLED" != "1" ]]; then
		log_info "流量监控当前处于关闭状态（默认关闭以保持零额外开销）。" >&2
		log_info "如需开启，请运行: xr traffic on" >&2
		return 1
	fi

	if [[ ! -x "$XRAY_BIN" ]]; then
		log_err "未找到 Xray 可执行文件 (${XRAY_BIN})，无法查询流量统计。"
		return 1
	fi

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		if ! svc_action is-active xray 2>/dev/null; then
			log_err "xray.service 当前未运行，无法连接流量统计接口 (127.0.0.1:${TRAFFIC_API_PORT})。"
			log_info "请先执行 'xr start' 启动服务或 'xr doctor' 排查。" >&2
			return 1
		fi
	fi

	local args=(api statsquery --server "127.0.0.1:${TRAFFIC_API_PORT}")
	if [[ "$mode" == "reset" ]]; then
		args+=(-reset=true)
	fi

	local out="" err_file=""
	err_file="$(mktemp)"
	if ! out="$("$XRAY_BIN" "${args[@]}" 2>"$err_file")"; then
		local err_msg=""
		err_msg="$(cat "$err_file" 2>/dev/null || true)"
		rm -f "$err_file"
		log_err "连接 Xray 流量统计 API (127.0.0.1:${TRAFFIC_API_PORT}) 失败。"
		[[ -n "$err_msg" ]] && printf '%s\n' "$err_msg" >&2
		log_info "请确认 Xray 已应用最新配置并正常运行（可尝试执行 'xr restart' 或 'xr doctor'）。" >&2
		return 1
	fi
	rm -f "$err_file"

	# 无任何统计项时 Xray 可能返回空串或 {}，归一化为空 JSON 对象便于下游 jq 处理
	if [[ -z "$out" ]]; then
		printf '{}\n'
	else
		printf '%s\n' "$out"
	fi
}

# 将 Xray statsquery 原始 JSON 解析并按维度聚合为 TSV（stdout）
# 参数: $1 可选，原始 JSON 字符串（省略时从 stdin 读取）
# 输出格式: 每行 "scope\tname\tuplink\tdownlink\ttotal"（按 scope 固定序、total 降序、name 升序）
traffic_parse_tsv() {
	local raw=""
	if (($# > 0)); then
		raw="$1"
	else
		raw="$(cat)"
	fi
	[[ -z "$raw" ]] && raw='{}'

	jq -r '
		def scope_rank:
			if . == "inbound" then 1
			elif . == "outbound" then 2
			elif . == "user" then 3
			else 9
			end;

		(.stat // [])
		| map(
			(.name // "") as $n
			| ($n | split(">>>")) as $p
			| select(($p | length) == 4 and ($p[0] == "inbound" or $p[0] == "outbound" or $p[0] == "user") and $p[2] == "traffic" and ($p[3] == "uplink" or $p[3] == "downlink"))
			| {
				scope: $p[0],
				name: $p[1],
				dir: $p[3],
				val: ((.value // 0) | tonumber)
			}
		)
		| group_by([.scope, .name])
		| map(
			(reduce .[] as $it (
				{up: 0, down: 0};
				if $it.dir == "uplink" then .up += $it.val else .down += $it.val end
			)) as $acc
			| {
				scope: .[0].scope,
				name: .[0].name,
				up: $acc.up,
				down: $acc.down,
				total: ($acc.up + $acc.down)
			}
		)
		| sort_by([(.scope | scope_rank), -(.total), .name])
		| .[]
		| "\(.scope)\t\(.name)\t\(.up)\t\(.down)\t\(.total)"
	' <<<"$raw"
}

# 检测是否存在跨节点重名的客户端 email（用于提示用户 Xray 按 email 全局合并统计）
# 返回: 0 存在重名 / 1 不存在
_traffic_has_duplicate_emails() {
	[[ -d "${XRAY_CONFD_DIR:-}" ]] || return 1
	local emails=""
	local f
	for f in "$XRAY_CONFD_DIR"/*.json; do
		[[ -f "$f" ]] || continue
		# 每个节点内部按 email 去重，再跨节点统计是否出现重复
		local node_emails=""
		node_emails="$(jq -r '[.inbounds[]?.settings.clients[]?.email // empty | select(. != "")] | unique | .[]' "$f" 2>/dev/null || true)"
		[[ -n "$node_emails" ]] && emails+="${node_emails}"$'\n'
	done
	[[ -n "$emails" ]] || return 1
	printf '%s' "$emails" | sort | uniq -d | grep -q .
}

# 渲染单个维度的流量汇总表格
# 参数: $1 标题  $2 scope(inbound|outbound|user)  $3 TSV 数据文本
_traffic_render_section() {
	local title="$1" target_scope="$2" tsv="$3"
	printf '\n%b%s%b\n' "$BOLD" "$title" "$NC"

	local rows=("名称	上行 (Up)	下行 (Down)	总计 (Total)")
	local scope name up down total
	local sum_up=0 sum_down=0 sum_total=0 count=0

	while IFS=$'\t' read -r scope name up down total; do
		[[ "$scope" == "$target_scope" ]] || continue
		rows+=("${name}	$(traffic_format_bytes "$up")	$(traffic_format_bytes "$down")	$(traffic_format_bytes "$total")")
		sum_up=$((sum_up + up))
		sum_down=$((sum_down + down))
		sum_total=$((sum_total + total))
		count=$((count + 1))
	done <<<"$tsv"

	if ((count == 0)); then
		printf '  %b(暂无流量记录)%b\n' "$GRAY" "$NC"
		return 0
	fi

	rows+=("合计	$(traffic_format_bytes "$sum_up")	$(traffic_format_bytes "$sum_down")	$(traffic_format_bytes "$sum_total")")
	print_table --indent "  " "${rows[@]}"
}

# 展示当前周期的完整流量统计报告
# 参数: $1 可选，"reset" 表示查询后立即清零计数器
# 返回: 0 成功 / 1 失败
traffic_show() {
	local mode="${1:-}"
	local raw="" tsv=""
	raw="$(traffic_query_raw "$mode")" || return 1
	tsv="$(traffic_parse_tsv "$raw")" || return 1

	traffic_load_state
	if [[ "$mode" == "reset" ]]; then
		print_header "Xray 流量统计（重置前汇总，计数器已清零）"
	else
		print_header "Xray 实时流量统计（127.0.0.1:${TRAFFIC_API_PORT}）"
	fi

	if [[ -z "$tsv" ]]; then
		log_info "当前尚无流量统计数据（计数器在 Xray 重启后会重新归零，产生代理流量后刷新查看）。"
		return 0
	fi

	_traffic_render_section "入站节点流量 (Inbound)" "inbound" "$tsv"
	_traffic_render_section "出站流量 (Outbound)" "outbound" "$tsv"
	_traffic_render_section "用户流量 (User)" "user" "$tsv"

	printf '\n  %b说明%b: 统计数据保存在 Xray 内存中，重启 Xray 服务或执行 reset 后将重新归零。\n' "$GRAY" "$NC"
	if _traffic_has_duplicate_emails; then
		printf '  %b提示%b: 检测到多个节点存在同名用户（如默认 default），User 表会按 email 全局合并；按节点区分请参考上方 Inbound 表。\n' "$GRAY" "$NC"
	fi
}

# 实时刷新展示累计流量与当前上/下行速率（按 Ctrl+C 退出）
# 参数: $1 可选，刷新间隔秒数（1-60，默认 2）  $2 可选，最大迭代次数（0=无限，用于测试）
# 返回: 0 正常退出 / 1 失败
traffic_watch() {
	local interval="${1:-2}" max_loops="${2:-0}"
	if ! [[ "$interval" =~ ^[0-9]+$ ]] || ((interval < 1 || interval > 60)); then
		log_err "刷新间隔必须为 1-60 之间的整数（秒）。"
		return 1
	fi

	traffic_load_state
	if [[ "$TRAFFIC_ENABLED" != "1" ]]; then
		log_info "流量监控当前处于关闭状态，请先运行: xr traffic on"
		return 1
	fi

	local -A prev_up=() prev_down=()
	local loop=0 stop_flag=0
	local old_int_trap="" old_term_trap=""
	old_int_trap="$(trap -p INT || true)"
	old_term_trap="$(trap -p TERM || true)"
	trap 'stop_flag=1' INT TERM

	while ((stop_flag == 0)); do
		local raw="" tsv=""
		if ! raw="$(traffic_query_raw)"; then
			if [[ -n "$old_int_trap" ]]; then eval "$old_int_trap"; else trap - INT; fi
			if [[ -n "$old_term_trap" ]]; then eval "$old_term_trap"; else trap - TERM; fi
			return 1
		fi
		tsv="$(traffic_parse_tsv "$raw")" || tsv=""

		# 仅在交互终端清屏重绘，便于脚本管道/测试采集纯文本输出
		if [[ -t 1 ]]; then
			printf '\033[2J\033[H'
		fi
		print_header "Xray 实时流量监控（每 ${interval}s 刷新 | 127.0.0.1:${TRAFFIC_API_PORT} | Ctrl+C 退出）"
		printf '  时间: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"

		local scope_item title
		for scope_item in "inbound:入站节点 (Inbound)" "outbound:出站 (Outbound)" "user:用户 (User)"; do
			local target_scope="${scope_item%%:*}"
			title="${scope_item#*:}"
			printf '\n%b%s%b\n' "$BOLD" "$title" "$NC"

			local rows=("名称	上行累计	下行累计	上行速率	下行速率")
			local scope name up down _ key dup ddown rate_up rate_down
			local sum_up=0 sum_down=0 sum_rup=0 sum_rdown=0 count=0

			while IFS=$'\t' read -r scope name up down _; do
				[[ "$scope" == "$target_scope" ]] || continue
				key="${scope}:${name}"
				if ((loop > 0)) && [[ -n "${prev_up[$key]+x}" ]]; then
					dup=$((up - prev_up[$key]))
					ddown=$((down - prev_down[$key]))
					((dup < 0)) && dup=0
					((ddown < 0)) && ddown=0
					rate_up=$((dup / interval))
					rate_down=$((ddown / interval))
				else
					rate_up=0
					rate_down=0
				fi
				prev_up[$key]="$up"
				prev_down[$key]="$down"

				rows+=("${name}	$(traffic_format_bytes "$up")	$(traffic_format_bytes "$down")	$(traffic_format_rate "$rate_up")	$(traffic_format_rate "$rate_down")")
				sum_up=$((sum_up + up))
				sum_down=$((sum_down + down))
				sum_rup=$((sum_rup + rate_up))
				sum_rdown=$((sum_rdown + rate_down))
				count=$((count + 1))
			done <<<"$tsv"

			if ((count == 0)); then
				printf '  %b(暂无流量记录)%b\n' "$GRAY" "$NC"
			else
				rows+=("合计	$(traffic_format_bytes "$sum_up")	$(traffic_format_bytes "$sum_down")	$(traffic_format_rate "$sum_rup")	$(traffic_format_rate "$sum_rdown")")
				print_table --indent "  " "${rows[@]}"
			fi
		done

		loop=$((loop + 1))
		if ((max_loops > 0 && loop >= max_loops)); then
			break
		fi
		sleep "$interval" || break
	done

	if [[ -n "$old_int_trap" ]]; then eval "$old_int_trap"; else trap - INT; fi
	if [[ -n "$old_term_trap" ]]; then eval "$old_term_trap"; else trap - TERM; fi
	return 0
}

# 开启流量监控（写入状态 -> 预校验生成 config.json -> 重启 Xray，失败自动回滚状态）
# 参数: $1 可选，本地 gRPC API 端口（默认沿用已保存端口或 10085）
# 返回: 0 成功 / 1 失败
traffic_enable() {
	traffic_load_state
	local had_state=0 old_enabled="$TRAFFIC_ENABLED" old_port="$TRAFFIC_API_PORT"
	[[ -f "$XRAY_TRAFFIC_STATE" ]] && had_state=1

	local port="${1:-$TRAFFIC_API_PORT}"
	if ! is_valid_port "$port"; then
		log_err "无效的 API 端口号: ${port}（必须为 1-65535 之间的整数）。"
		return 1
	fi

	# 当首次开启或切换新端口时校验端口冲突，避免覆盖节点端口或被其他进程占用
	if [[ "$old_enabled" != "1" || "$port" != "$old_port" ]]; then
		if is_port_configured "$port"; then
			log_err "端口 ${port} 已被现有 Xray 节点使用，请指定其他本地 API 端口（如: xr traffic on 10086）。"
			return 1
		fi
		if [[ -z "${XRAYCTL_PREFIX:-}" ]] && is_port_in_use "$port" tcp; then
			local owner=""
			owner="$(port_owner_desc "$port" tcp)"
			log_err "本地端口 ${port}/tcp 已被 (${owner:-其他进程}) 占用，请换一个端口（如: xr traffic on 10086）。"
			return 1
		fi
	fi

	traffic_save_state 1 "$port"
	if ! write_base_config; then
		# 预校验失败时完整回滚状态文件，避免状态与实际配置漂移
		if ((had_state == 1)); then
			traffic_save_state "$old_enabled" "$old_port"
		else
			rm -f "$XRAY_TRAFFIC_STATE"
			traffic_load_state
		fi
		return 1
	fi

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		if ! svc_action restart xray; then
			log_err "重启 xray.service 失败，请执行 'xr doctor' 排查。"
			return 1
		fi
	fi

	log_ok "流量监控已开启（仅监听本机 127.0.0.1:${port}，不对外暴露）。"
	log_info "执行 'xr traffic' 查看累计流量，'xr traffic watch' 查看实时速率，'xr traffic off' 可随时关闭。"
}

# 关闭流量监控（移除 config.json 中的 stats/api/policy 并重启 Xray，失败自动回滚）
# 返回: 0 成功 / 1 失败
traffic_disable() {
	traffic_load_state
	local had_state=0 old_enabled="$TRAFFIC_ENABLED" old_port="$TRAFFIC_API_PORT"
	[[ -f "$XRAY_TRAFFIC_STATE" ]] && had_state=1

	traffic_save_state 0 "$old_port"
	if ! write_base_config; then
		if ((had_state == 1)); then
			traffic_save_state "$old_enabled" "$old_port"
		else
			rm -f "$XRAY_TRAFFIC_STATE"
			traffic_load_state
		fi
		return 1
	fi

	if [[ -z "${XRAYCTL_PREFIX:-}" ]] && command -v systemctl >/dev/null 2>&1; then
		if ! svc_action restart xray; then
			log_err "重启 xray.service 失败，请执行 'xr doctor' 排查。"
			return 1
		fi
	fi

	log_ok "流量监控已关闭（已释放本地统计 API 端口 127.0.0.1:${old_port}）。"
}

# 交互式流量监控子菜单
traffic_menu() {
	while true; do
		traffic_load_state
		local badge=""
		if [[ "$TRAFFIC_ENABLED" == "1" ]]; then
			badge="${GREEN}已开启 (127.0.0.1:${TRAFFIC_API_PORT})${NC}"
		else
			badge="${GRAY}已关闭${NC}"
		fi

		print_header "流量监控管理（轻量实时统计）"
		printf '  当前状态: %b\n' "$badge"
		print_line
		printf '  1. 查看当前流量统计（入站 / 出站 / 用户）\n'
		printf '  2. 实时速率监控（每 2 秒刷新，Ctrl+C 退出）\n'
		printf '  3. 重置并清零流量计数器\n'
		if [[ "$TRAFFIC_ENABLED" == "1" ]]; then
			printf '  4. 修改本地 API 端口\n'
			printf '  5. 关闭流量监控\n'
		else
			printf '  4. 开启流量监控（默认端口 %s）\n' "$TRAFFIC_API_PORT"
			printf '  5. 关闭流量监控\n'
		fi
		printf '  0. 返回上级菜单\n'
		print_line

		local sel=""
		sel="$(prompt_input "请选择 (0-5)" "1")"
		case "$sel" in
		1)
			traffic_show || true
			pause
			;;
		2)
			traffic_watch 2 || true
			pause
			;;
		3)
			if [[ "$TRAFFIC_ENABLED" != "1" ]]; then
				log_info "流量监控尚未开启，无需重置。"
			elif prompt_confirm "确定查看并清零当前所有流量计数器吗？" "n"; then
				traffic_show reset || true
			fi
			pause
			;;
		4)
			local new_port=""
			new_port="$(prompt_input "请输入本地 API 监听端口 (仅绑定 127.0.0.1)" "$TRAFFIC_API_PORT")"
			traffic_enable "$new_port" || true
			pause
			;;
		5)
			if [[ "$TRAFFIC_ENABLED" != "1" ]]; then
				log_info "流量监控当前已处于关闭状态。"
			else
				traffic_disable || true
			fi
			pause
			;;
		0)
			return 0
			;;
		*)
			log_warn "无效选项，请输入 0-5。"
			;;
		esac
	done
}

# CLI 入口：xr traffic [show|on|off|reset|watch|status|menu]
# 参数: $1 子命令（留空默认 show）
cmd_traffic() {
	local action="${1:-show}"
	(($# > 0)) && shift

	case "$action" in
	show | list | ls)
		traffic_show
		;;
	status)
		traffic_load_state
		printf 'enabled=%s\napi_port=%s\n' "$TRAFFIC_ENABLED" "$TRAFFIC_API_PORT"
		;;
	on | enable | 1)
		local opt_port="${1:-}"
		traffic_enable "$opt_port"
		;;
	off | disable | 0)
		traffic_disable
		;;
	reset | clear)
		local force=0
		while (($# > 0)); do
			case "$1" in
			-y | --yes) force=1; shift ;;
			*) log_err "未知参数: $1（用法: xr traffic reset [--yes]）"; return 1 ;;
			esac
		done
		traffic_load_state
		if [[ "$TRAFFIC_ENABLED" != "1" ]]; then
			log_info "流量监控当前处于关闭状态，请先运行: xr traffic on"
			return 1
		fi
		if ((force == 0)) && [[ -t 0 ]]; then
			prompt_confirm "确定重置并清零当前所有流量计数器吗？" "n" || return 0
		fi
		traffic_show reset
		;;
	watch | top)
		local interval="${1:-2}"
		traffic_watch "$interval"
		;;
	menu)
		traffic_menu
		;;
	*)
		log_err "未知参数: ${action}（用法: xr traffic [show|on [端口]|off|reset [--yes]|watch [秒]|status]）"
		return 1
		;;
	esac
}
