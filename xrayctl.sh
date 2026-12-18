#!/usr/bin/env bash
# Xray 轻量化一键管理脚本主入口（xrayctl / xr）

XRAYCTL_VERSION="v1.0.0"

set -u

# 解析符号链接定位真实脚本目录，保证通过 /usr/local/bin/xrayctl 或 xr 调用都能找到 src/
_resolve_script_dir() {
	local src="${BASH_SOURCE[0]}"
	while [[ -L "$src" ]]; do
		local dir
		dir="$(cd -P "$(dirname "$src")" && pwd)"
		src="$(readlink "$src")"
		[[ "$src" != /* ]] && src="${dir}/${src}"
	done
	cd -P "$(dirname "$src")" && pwd
}

SCRIPT_DIR="$(_resolve_script_dir)"

# 按依赖顺序加载无副作用模块库
for _mod in paths.sh common.sh download.sh systemd.sh config.sh protocols.sh caddy.sh porthop.sh firewall.sh users.sh link.sh traffic.sh doctor.sh ui.sh; do
	# shellcheck source=/dev/null
	source "${SCRIPT_DIR}/src/${_mod}"
done

# 打印 CLI 帮助文档
show_help() {
	cat <<EOF
Xray 管理工具 (xr ${XRAYCTL_VERSION})

用法:
  xr                        打开中文交互式管理菜单（完整命令: xrayctl）
  xr list                   列出全部已配置节点
  xr info [tag] [user]      查看节点详细参数、分享链接与二维码
  xr url [tag] [user]       仅输出节点分享链接（便于脚本复制）
  xr qr [tag] [user] [--ansi|--utf8]  输出节点终端二维码（默认自动适配宽度）
  xr export [--base64]      批量导出全部节点与多用户分享链接
  xr add [协议] [选项...]    添加新节点（不带参数进入中文向导）
  xr edit [tag]             修改已有节点参数或管理节点多用户
  xr user [list|add|del|info|url|qr] [tag] [user]  单节点多用户管理（不带参数进入交互管理）
  xr del [tag] [--yes]      删除节点并自动回收端口与规则

运维与排错:
  xr doctor                 一键体检与新手中文排错报告（含外网连通性）
  xr ping [tag|all|IP:端口] 检测节点或指定端口的外网连通性与被墙对照链接
  xr status|start|stop|restart  控制 xray.service
  xr test                   校验当前 Xray 全量配置语法
  xr log [status|on|off]    查看访问日志或切换开关（默认关闭防占满磁盘）
  xr logerr                 查看错误日志
  xr traffic [show|on|off|reset|watch|status]  实时流量监控（默认关闭，按需开启）
  xr host [status|auto|ipv4|ipv6|<域名或IP>]  设置节点对外连接地址
  xr firewall [status|sync] 查看或同步本地防火墙端口放行规则
  xr routing [status|private|bt|ad] [on|off]  管理安全路由规则
  xr bbr                    一键开启 TCP BBR 拥塞控制加速
  xr backup [输出路径]       一键备份全部节点配置与证书 (.tar.gz)
  xr restore <归档> [--yes]  从备份归档恢复配置（内建校验回滚）
  xr update [core|geo|script|caddy] [ver]     更新指定组件
  xr uninstall [--yes]      彻底卸载 Xray 及管理脚本
  xr version                显示脚本与 Xray 内核版本

支持的协议代号:
  抗封锁公网: vless-reality, vless-xhttp-reality, vless-xhttp-tls, hysteria2
  内网与中转: ss2022, socks5, http, vmess-tcp, dokodemo

文档与问题反馈:
  项目文档: ${XRAYCTL_WIKI_URL}
  问题反馈: ${XRAYCTL_ISSUES_URL}
EOF
}

main() {
	local cmd="${1:-menu}"
	(($# > 0)) && shift

	# help 与 version 不要求 root，便于随时查看
	case "$cmd" in
	-h | --help | help)
		show_help
		return 0
		;;
	-v | --version | version)
		printf 'xr (xrayctl) %s\n' "$XRAYCTL_VERSION"
		if [[ -x "$XRAY_BIN" ]]; then
			"$XRAY_BIN" version | head -n1
		fi
		return 0
		;;
	esac

	require_root || exit 1

	case "$cmd" in
	menu)
		main_menu
		;;
	list | ls)
		nodes_print_table
		;;
	info | i)
		local tag
		tag="$(_select_node_tag "${1:-}")" || exit 1
		node_print_info "$tag" "" "${2:-}"
		;;
	url | link | l)
		local tag
		tag="$(_select_node_tag "${1:-}")" || exit 1
		node_share_url "$tag" "${2:-}" || die "节点 ${tag} 为端口转发类型，无客户端分享链接。"
		;;
	qr | q)
		local tag="" uref="" qr_mode="auto" url="" hint_cmd="xr qr"
		while (($# > 0)); do
			case "$1" in
			--ansi) qr_mode="ansi"; shift ;;
			--utf8) qr_mode="utf8"; shift ;;
			-*) die "未知 qr 参数: $1（支持: --ansi | --utf8）" ;;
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
		tag="$(_select_node_tag "$tag")" || exit 1
		url="$(node_share_url "$tag" "$uref")" || die "节点 ${tag} 无客户端分享链接。"
		hint_cmd="xr qr ${tag}${uref:+ ${uref}}"
		print_qr_text "$url" "$qr_mode" "$hint_cmd"
		;;
	export | exp)
		cmd_export "$@"
		;;
	add | a)
		cmd_add "$@"
		;;
	edit | c | change)
		cmd_edit "$@"
		;;
	user | usr)
		cmd_user "$@"
		;;
	del | rm | d)
		cmd_del "$@"
		;;
	doctor | diag | check)
		doctor_run
		;;
	ping | probe)
		cmd_ping "$@"
		;;
	status | s)
		svc_action status xray
		;;
	start | stop | restart)
		svc_action "$cmd" xray && log_ok "已执行: xray ${cmd}"
		;;
	test | t)
		if xray_test_config "$XRAY_BASE_CONFIG" "$XRAY_CONFD_DIR"; then
			log_ok "Xray 全量配置语法校验通过。"
		else
			exit 1
		fi
		;;
	log)
		cmd_log "$@"
		;;
	logerr)
		[[ -f "$XRAY_ERROR_LOG" ]] && tail -n 50 "$XRAY_ERROR_LOG" || log_info "暂无错误日志。"
		;;
	traffic | stats | stat)
		cmd_traffic "$@"
		;;
	host)
		cmd_host "$@"
		;;
	backup)
		cmd_backup "$@"
		;;
	restore)
		cmd_restore "$@"
		;;
	firewall | fw)
		if [[ "${1:-status}" == "sync" ]]; then
			porthop_sync || true
			firewall_sync
		fi
		firewall_print_summary
		;;
	routing | route)
		cmd_routing "$@"
		;;
	bbr)
		cmd_bbr
		;;
	update | u)
		cmd_update "$@"
		;;
	uninstall | un)
		cmd_uninstall "$@"
		;;
	*)
		log_err "未知命令: ${cmd}"
		show_help
		exit 1
		;;
	esac
}

main "$@"
