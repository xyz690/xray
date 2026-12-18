# 按需 Caddy 反向代理与自动 TLS 配置模块（仅 VLESS-XHTTP-TLS 使用；被 source 时无副作用）

# 判断 Caddy 是否已安装
caddy_is_installed() {
	[[ -x "$CADDY_BIN" && -f "$CADDY_FILE" ]]
}

# 确保 Caddy 二进制、基础 Caddyfile 与 systemd 单元均已就绪
# 返回: 0 成功 / 1 失败
caddy_ensure_installed() {
	if [[ ! -x "$CADDY_BIN" ]]; then
		install_caddy_bin || return 1
	fi
	mkdir -p "$CADDY_DIR" "$CADDY_CONFD_DIR"
	if [[ ! -f "$CADDY_FILE" ]]; then
		cat >"$CADDY_FILE" <<EOF
# Managed by xrayctl - 请勿手动破坏 import 结构
{
	admin off
}

import ${CADDY_CONFD_DIR}/*.conf
EOF
	fi
	if [[ ! -f "$CADDY_SERVICE_FILE" ]]; then
		install_caddy_service
	fi
	return 0
}

# 为 VLESS-XHTTP-TLS 节点生成独立的 Caddy 站点配置（自动申请/续期 HTTPS 证书 + XHTTP h2c 反代 + 伪装站点）
# 参数: $1 tag $2 domain $3 xhttp_path $4 internal_port $5 masq_site(可选，默认返回正常静态页)
# 返回: 0 成功 / 1 失败
caddy_write_xhttp_site() {
	local tag="$1" domain="$2" xhttp_path="$3" internal_port="$4" masq_site="${5:-}"
	mkdir -p "$CADDY_CONFD_DIR"

	# 去掉路径末尾斜杠以便统一匹配 <path> 与 <path>/*
	local clean_path="${xhttp_path%/}"
	[[ -z "$clean_path" ]] && clean_path="/xhttp"

	local site_file="${CADDY_CONFD_DIR}/${tag}.conf"
	local tmp_file="${CADDY_CONFD_DIR}/${tag}.tmp.$$.conf"

	if [[ -n "$masq_site" ]]; then
		local upstream="$masq_site"
		[[ "$upstream" != http://* && "$upstream" != https://* ]] && upstream="https://${upstream}"
		cat >"$tmp_file" <<EOF
${domain} {
	@xhttp path ${clean_path} ${clean_path}/*
	handle @xhttp {
		# 禁用响应缓冲，确保 XHTTP stream-up / stream-one 流式传输不被中间层卡住
		reverse_proxy h2c://127.0.0.1:${internal_port} {
			flush_interval -1
		}
	}
	handle {
		reverse_proxy ${upstream} {
			header_up Host {upstream_hostport}
		}
	}
}
EOF
	else
		cat >"$tmp_file" <<EOF
${domain} {
	@xhttp path ${clean_path} ${clean_path}/*
	handle @xhttp {
		# 禁用响应缓冲，确保 XHTTP stream-up / stream-one 流式传输不被中间层卡住
		reverse_proxy h2c://127.0.0.1:${internal_port} {
			flush_interval -1
		}
	}
	handle {
		header Content-Type "text/html; charset=utf-8"
		respond "<!doctype html><html><head><title>Welcome</title></head><body><h1>Service Online</h1></body></html>" 200
	}
}
EOF
	fi

	mv -f "$tmp_file" "$site_file"

	# 若本机装有真实 caddy 二进制，执行语法校验
	if [[ -x "$CADDY_BIN" && -f "$CADDY_FILE" ]]; then
		if ! "$CADDY_BIN" validate --config "$CADDY_FILE" --adapter caddyfile >/dev/null 2>&1; then
			rm -f "$site_file"
			log_err "Caddy 配置校验失败，已回滚站点配置 (${domain})。"
			return 1
		fi
	fi
	return 0
}

# 删除指定节点的 Caddy 站点配置；若已无其他站点则停止 Caddy
# 参数: $1 tag
caddy_remove_site() {
	local tag="$1"
	rm -f "${CADDY_CONFD_DIR}/${tag}.conf"

	local remain=0 f
	if [[ -d "$CADDY_CONFD_DIR" ]]; then
		for f in "$CADDY_CONFD_DIR"/*.conf; do
			[[ -f "$f" ]] && ((remain += 1))
		done
	fi

	if ((remain == 0)); then
		svc_action stop caddy >/dev/null 2>&1 || true
	elif caddy_is_installed; then
		svc_action reload caddy >/dev/null 2>&1 || svc_action restart caddy >/dev/null 2>&1 || true
	fi
}

# 启动或重载 Caddy
caddy_apply() {
	caddy_is_installed || return 0
	if svc_action is-active caddy 2>/dev/null; then
		svc_action reload caddy >/dev/null 2>&1 || svc_action restart caddy
	else
		svc_action start caddy
	fi
}

# 彻底卸载 Caddy（由 xrayctl uninstall 可选触发）
caddy_uninstall() {
	remove_systemd_unit caddy "$CADDY_SERVICE_FILE"
	rm -f "$CADDY_BIN"
	rm -rf "$CADDY_DIR"
}
