# 组件下载与安装模块：Xray-core、Geo 数据与按需 Caddy（被 source 时无副作用）

# 带代理与重试封装的 curl 下载
# 参数: $1 URL  $2 输出路径
# 返回: 0 成功 / 非 0 失败
_download_file() {
	local url="$1" dest="$2"
	local curl_args=(-fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 -o "$dest")
	if [[ -n "${XRAYCTL_PROXY:-}" ]]; then
		curl_args+=(-x "$XRAYCTL_PROXY")
	fi
	curl "${curl_args[@]}" "$url"
}

# 安装脚本运行所需的最小基础系统依赖
# 返回: 0 成功 / 1 失败
install_base_deps() {
	local missing=() cmd pkg
	for cmd in curl unzip jq qrencode openssl ss; do
		if ! command -v "$cmd" >/dev/null 2>&1; then
			case "$cmd" in
			ss)
				if [[ "${OS_FAMILY:-debian}" == "rhel" ]]; then
					pkg="iproute"
				else
					pkg="iproute2"
				fi
				;;
			*) pkg="$cmd" ;;
			esac
			missing+=("$pkg")
		fi
	done

	if ((${#missing[@]} == 0)); then
		return 0
	fi

	log_info "正在安装基础依赖包: ${missing[*]}"
	if [[ "${OS_FAMILY:-debian}" == "debian" ]]; then
		DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
		DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1 || {
			# 部分精简镜像中 qrencode 可能在 universe 或缺失，核心依赖优先保障
			DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl unzip openssl iproute2 ca-certificates >/dev/null 2>&1 || true
			DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq qrencode >/dev/null 2>&1 || true
		}
	else
		# RHEL 系可能需要 EPEL 才能安装 jq / qrencode，且 Rocky 9 预装 curl-minimal
		"$PKG_MGR" install -y -q epel-release >/dev/null 2>&1 || true
		"$PKG_MGR" install -y -q "${missing[@]}" >/dev/null 2>&1 || {
			"$PKG_MGR" install -y -q unzip openssl iproute ca-certificates >/dev/null 2>&1 || true
			"$PKG_MGR" install -y -q jq qrencode >/dev/null 2>&1 || true
		}
	fi

	# 若系统源仍缺少 jq，则回退到 jqlang 官方静态二进制
	if ! command -v jq >/dev/null 2>&1; then
		detect_arch || return 1
		log_warn "系统软件源未提供 jq，尝试从官方发布页下载静态版本..."
		local jq_url="https://github.com/jqlang/jq/releases/latest/download/jq-linux-${JQ_ARCH}"
		_download_file "$jq_url" "${XRAYCTL_PREFIX}/usr/local/bin/jq" || {
			log_err "下载 jq 失败，请手动安装 jq 后重试。"
			return 1
		}
		chmod +x "${XRAYCTL_PREFIX}/usr/local/bin/jq"
	fi

	for cmd in curl unzip jq; do
		if ! command -v "$cmd" >/dev/null 2>&1; then
			log_err "核心依赖 ${cmd} 安装失败，请手动安装后重试。"
			return 1
		fi
	done
	return 0
}

# 查询 GitHub 仓库最新 Release Tag
# 参数: $1 仓库名（如 XTLS/Xray-core）
# 输出: tag 名（如 v26.11.9）
github_latest_tag() {
	local repo="$1" api_url="https://api.github.com/repos/${1}/releases/latest" tag=""
	local curl_args=(-fsSL --connect-timeout 8 --max-time 20)
	[[ -n "${XRAYCTL_PROXY:-}" ]] && curl_args+=(-x "$XRAYCTL_PROXY")
	tag="$(curl "${curl_args[@]}" "$api_url" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
	if [[ -z "$tag" ]]; then
		# 回退通过 releases/latest 跳转 URL 提取版本号，避免 GitHub API 匿名限流
		tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "${curl_args[@]}" "https://github.com/${repo}/releases/latest" 2>/dev/null | awk -F'/tag/' 'NF>1{print $2}')"
	fi
	[[ -n "$tag" ]] || return 1
	printf '%s\n' "$tag"
}

# 下载并安装 Xray-core 到官方路径（/usr/local/bin/xray 与 /usr/local/share/xray）
# 参数: $1 版本号（可空，默认 latest）  $2 本地 zip 文件路径（可空）
# 返回: 0 成功 / 1 失败
install_xray_core() {
	local version="${1:-}" local_zip="${2:-}"
	detect_arch || return 1

	local tmpdir zip_file
	tmpdir="$(mktemp -d)"
	zip_file="${tmpdir}/xray.zip"

	if [[ -n "$local_zip" ]]; then
		if [[ ! -f "$local_zip" ]]; then
			rm -rf "$tmpdir"
			log_err "指定的本地 Xray 安装包不存在: ${local_zip}"
			return 1
		fi
		cp -f "$local_zip" "$zip_file"
		log_info "使用本地 Xray 安装包: ${local_zip}"
	else
		local url
		if [[ -n "$version" ]]; then
			version="v${version#v}"
			url="https://github.com/${XRAY_REPO}/releases/download/${version}/Xray-linux-${XRAY_ARCH}.zip"
			log_info "正在下载 Xray-core (${version}, ${XRAY_ARCH})..."
		else
			url="https://github.com/${XRAY_REPO}/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip"
			log_info "正在下载最新版 Xray-core (${XRAY_ARCH})..."
		fi
		if ! _download_file "$url" "$zip_file"; then
			rm -rf "$tmpdir"
			log_err "下载 Xray-core 失败: ${url}（如为纯 IPv6 或访问 GitHub 受限环境，可设置环境变量 XRAYCTL_PROXY 或使用 --proxy 参数）"
			return 1
		fi
	fi

	mkdir -p "${tmpdir}/extract"
	if ! unzip -qo "$zip_file" -d "${tmpdir}/extract"; then
		rm -rf "$tmpdir"
		log_err "解压 Xray 安装包失败，文件可能已损坏。"
		return 1
	fi

	if [[ ! -f "${tmpdir}/extract/xray" ]]; then
		rm -rf "$tmpdir"
		log_err "压缩包内缺少 xray 可执行文件。"
		return 1
	fi

	mkdir -p "$(dirname "$XRAY_BIN")" "$XRAY_ASSET_DIR" "$XRAY_CONF_DIR" "$XRAY_CONFD_DIR" "$XRAY_CERT_DIR" "$XRAY_STATE_DIR" "$XRAY_LOG_DIR"
	install -m 755 "${tmpdir}/extract/xray" "$XRAY_BIN"
	[[ -f "${tmpdir}/extract/geoip.dat" ]] && install -m 644 "${tmpdir}/extract/geoip.dat" "${XRAY_ASSET_DIR}/geoip.dat"
	[[ -f "${tmpdir}/extract/geosite.dat" ]] && install -m 644 "${tmpdir}/extract/geosite.dat" "${XRAY_ASSET_DIR}/geosite.dat"

	rm -rf "$tmpdir"
	local installed_ver
	installed_ver="$("$XRAY_BIN" version 2>/dev/null | head -n1 || true)"
	log_ok "Xray-core 安装完成: ${installed_ver:-已就绪}"
	return 0
}

# 更新 GeoIP 与 GeoSite 路由规则数据文件
# 返回: 0 成功 / 1 失败
update_geo_data() {
	local tmpdir
	tmpdir="$(mktemp -d)"
	mkdir -p "$XRAY_ASSET_DIR"

	local geoip_url="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat"
	local geosite_url="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat"

	log_info "正在下载最新 geoip.dat 与 geosite.dat..."
	if ! _download_file "$geoip_url" "${tmpdir}/geoip.dat" || ! _download_file "$geosite_url" "${tmpdir}/geosite.dat"; then
		rm -rf "$tmpdir"
		log_err "下载 Geo 路由数据失败，请检查网络连接。"
		return 1
	fi

	install -m 644 "${tmpdir}/geoip.dat" "${XRAY_ASSET_DIR}/geoip.dat"
	install -m 644 "${tmpdir}/geosite.dat" "${XRAY_ASSET_DIR}/geosite.dat"
	rm -rf "$tmpdir"
	log_ok "Geo 路由数据已更新到 ${XRAY_ASSET_DIR}"
	return 0
}

# 按需下载并安装 Caddy（仅在配置 VLESS-XHTTP-TLS 时调用）
# 参数: $1 指定版本（可空，默认 latest）
# 返回: 0 成功 / 1 失败
install_caddy_bin() {
	local version="${1:-}"
	detect_arch || return 1

	if [[ -z "$version" ]]; then
		version="$(github_latest_tag "$CADDY_REPO")" || {
			log_err "获取 Caddy 最新版本号失败。"
			return 1
		}
	fi
	local ver_num="${version#v}"
	local url="https://github.com/${CADDY_REPO}/releases/download/v${ver_num}/caddy_${ver_num}_linux_${CADDY_ARCH}.tar.gz"

	local tmpdir
	tmpdir="$(mktemp -d)"
	log_info "正在按需下载 Caddy (v${ver_num}, ${CADDY_ARCH})..."
	if ! _download_file "$url" "${tmpdir}/caddy.tar.gz"; then
		rm -rf "$tmpdir"
		log_err "下载 Caddy 失败: ${url}（如访问 GitHub 受限，可设置环境变量 XRAYCTL_PROXY 后重试）"
		return 1
	fi

	if ! tar -xzf "${tmpdir}/caddy.tar.gz" -C "$tmpdir" caddy 2>/dev/null; then
		rm -rf "$tmpdir"
		log_err "解压 Caddy 安装包失败。"
		return 1
	fi

	mkdir -p "$(dirname "$CADDY_BIN")" "$CADDY_DIR" "$CADDY_CONFD_DIR"
	install -m 755 "${tmpdir}/caddy" "$CADDY_BIN"
	rm -rf "$tmpdir"
	log_ok "Caddy 安装完成: $("$CADDY_BIN" version 2>/dev/null | head -n1 || echo "v${ver_num}")"
	return 0
}
