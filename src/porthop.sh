# Hysteria2 UDP 端口跳跃（Port Hopping）管理与持久化模块（被 source 时无副作用）
# 原理：通过独立的 nftables 表（inet xray_porthop）或 iptables NAT 自定义链（XRAY_PORTHOP），
# 将跳跃端口范围的 UDP 流量重定向到 Hysteria2 实际监听端口，零侵入用户既有规则。

# 检测可用的端口跳跃转发后端
# 输出: nftables | iptables | none
porthop_detect_backend() {
	if command -v nft >/dev/null 2>&1; then
		printf 'nftables\n'
		return 0
	fi
	if command -v iptables >/dev/null 2>&1; then
		printf 'iptables\n'
		return 0
	fi
	printf 'none\n'
}

# 添加或更新某个节点的端口跳跃记录（写入状态文件）
# 参数: $1 tag  $2 range(start-end)  $3 target_port
porthop_set_rule() {
	local tag="$1" range="$2" target_port="$3"
	is_valid_port_range "$range" || {
		log_err "无效的端口跳跃范围: ${range}（示例: 20000-50000）"
		return 1
	}
	is_valid_port "$target_port" || {
		log_err "无效的目标端口: ${target_port}"
		return 1
	}

	mkdir -p "$XRAY_STATE_DIR"
	local tmp="${XRAY_PORTHOP_STATE}.tmp.$$"
	if [[ -f "$XRAY_PORTHOP_STATE" ]]; then
		awk -v t="$tag" '$1 != t && NF == 3 { print }' "$XRAY_PORTHOP_STATE" >"$tmp"
	else
		: >"$tmp"
	fi
	printf '%s %s %s\n' "$tag" "$range" "$target_port" >>"$tmp"
	mv -f "$tmp" "$XRAY_PORTHOP_STATE"
}

# 删除某个节点的端口跳跃记录
# 参数: $1 tag
porthop_remove_rule() {
	local tag="$1"
	[[ -f "$XRAY_PORTHOP_STATE" ]] || return 0
	local tmp="${XRAY_PORTHOP_STATE}.tmp.$$"
	awk -v t="$tag" '$1 != t && NF == 3 { print }' "$XRAY_PORTHOP_STATE" >"$tmp"
	if [[ -s "$tmp" ]]; then
		mv -f "$tmp" "$XRAY_PORTHOP_STATE"
	else
		rm -f "$tmp" "$XRAY_PORTHOP_STATE"
	fi
}

# 读取全部端口跳跃需要放行的防火墙端口规格（供 firewall.sh 调用）
# 输出: 每行一条 "<start>-<end>/udp"
porthop_list_firewall_specs() {
	[[ -f "$XRAY_PORTHOP_STATE" ]] || return 0
	awk 'NF == 3 && $2 ~ /^[0-9]+-[0-9]+$/ { print $2 "/udp" }' "$XRAY_PORTHOP_STATE" | awk '!seen[$0]++'
}

# 生成独立的持久化执行脚本，供 systemd 开机恢复或手动清理调用
porthop_write_apply_script() {
	mkdir -p "$XRAY_STATE_DIR"
	cat >"$XRAY_PORTHOP_SCRIPT" <<EOF
#!/usr/bin/env bash
# 由 xrayctl 自动生成：应用或清理 Hysteria2 UDP 端口跳跃规则
set -euo pipefail

STATE_FILE="${XRAY_PORTHOP_STATE}"
ACTION="\${1:-apply}"

clear_nft() {
	command -v nft >/dev/null 2>&1 || return 0
	nft delete table inet xray_porthop >/dev/null 2>&1 || true
}

clear_ipt_cmd() {
	local cmd="\$1"
	command -v "\$cmd" >/dev/null 2>&1 || return 0
	while "\$cmd" -t nat -C PREROUTING -j XRAY_PORTHOP >/dev/null 2>&1; do
		"\$cmd" -t nat -D PREROUTING -j XRAY_PORTHOP >/dev/null 2>&1 || break
	done
	"\$cmd" -t nat -F XRAY_PORTHOP >/dev/null 2>&1 || true
	"\$cmd" -t nat -X XRAY_PORTHOP >/dev/null 2>&1 || true
}

apply_nft() {
	clear_nft
	[[ -s "\$STATE_FILE" ]] || return 0
	local rules="" tag range target
	while read -r tag range target; do
		[[ -n "\$tag" && "\$range" =~ ^[0-9]+-[0-9]+$ && "\$target" =~ ^[0-9]+$ ]] || continue
		rules+=\$'\\t\\tudp dport '"\${range}"' redirect to :'"\${target}"\$'\\n'
	done <"\$STATE_FILE"
	[[ -n "\$rules" ]] || return 0
	nft -f - <<NFT
table inet xray_porthop {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
\${rules}	}
}
NFT
}

apply_ipt_cmd() {
	local cmd="\$1"
	command -v "\$cmd" >/dev/null 2>&1 || return 0
	clear_ipt_cmd "\$cmd"
	[[ -s "\$STATE_FILE" ]] || return 0
	"\$cmd" -t nat -N XRAY_PORTHOP 2>/dev/null || true
	local tag range target colon_range
	while read -r tag range target; do
		[[ -n "\$tag" && "\$range" =~ ^[0-9]+-[0-9]+$ && "\$target" =~ ^[0-9]+$ ]] || continue
		colon_range="\${range/-/:}"
		"\$cmd" -t nat -A XRAY_PORTHOP -p udp --dport "\$colon_range" -j REDIRECT --to-ports "\$target"
	done <"\$STATE_FILE"
	"\$cmd" -t nat -I PREROUTING 1 -j XRAY_PORTHOP
}

case "\$ACTION" in
clear)
	clear_nft
	clear_ipt_cmd iptables
	clear_ipt_cmd ip6tables
	;;
apply)
	if command -v nft >/dev/null 2>&1 && apply_nft 2>/dev/null; then
		clear_ipt_cmd iptables
		clear_ipt_cmd ip6tables
		exit 0
	fi
	clear_nft
	apply_ipt_cmd iptables || true
	apply_ipt_cmd ip6tables || true
	;;
*)
	echo "Usage: \$0 {apply|clear}" >&2
	exit 1
	;;
esac
EOF
	chmod 755 "$XRAY_PORTHOP_SCRIPT"
}

# 同步端口跳跃规则到内核并配置开机自启（无规则时自动停用并清理）
# 返回: 0 成功 / 1 失败
porthop_sync() {
	if [[ ! -s "$XRAY_PORTHOP_STATE" ]]; then
		porthop_cleanup
		return 0
	fi

	porthop_write_apply_script
	install_porthop_service

	# 沙箱单元测试模式下跳过真实内核规则写入
	if [[ -n "${XRAYCTL_PREFIX:-}" ]]; then
		return 0
	fi

	local backend
	backend="$(porthop_detect_backend)"
	if [[ "$backend" == "none" ]]; then
		log_warn "系统未安装 nftables 或 iptables，无法应用 UDP 端口跳跃规则。"
		return 1
	fi

	if ! "$XRAY_PORTHOP_SCRIPT" apply; then
		log_warn "应用 UDP 端口跳跃规则失败（若处于无 NET_ADMIN 权限容器内属正常现象）。"
		return 1
	fi
	return 0
}

# 彻底清理全部端口跳跃规则、持久化脚本与 systemd 单元
porthop_cleanup() {
	if [[ -z "${XRAYCTL_PREFIX:-}" && -x "$XRAY_PORTHOP_SCRIPT" ]]; then
		"$XRAY_PORTHOP_SCRIPT" clear >/dev/null 2>&1 || true
	fi
	remove_systemd_unit xray-porthop "$XRAY_PORTHOP_SERVICE_FILE"
	rm -f "$XRAY_PORTHOP_SCRIPT" "$XRAY_PORTHOP_STATE"
}
