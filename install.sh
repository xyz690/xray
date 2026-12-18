#!/usr/bin/env bash
# Xray 轻量化一键安装入口脚本（面向新手开箱即用，支持单文件 curl 远程执行与本地测试）
# 默认一路回车安装 VLESS + XTLS-Vision + REALITY（443 端口），装完即输出分享链接与二维码。

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

_info() { printf '%b[信息]%b %s\n' "$CYAN" "$NC" "$*"; }
_ok() { printf '%b[成功]%b %s\n' "$GREEN" "$NC" "$*"; }
_warn() { printf '%b[警告]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
_err() { printf '%b[错误]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

# 默认配置（支持环境变量 XRAYCTL_REPO_URL 覆写，供本地 Docker / 镜像源测试）
REPO_SLUG="${XRAYCTL_REPO:-xyz690/xray}"
REPO_BRANCH="${XRAYCTL_BRANCH:-main}"
REPO_URL="${XRAYCTL_REPO_URL:-https://github.com/${REPO_SLUG}.git}"
INSTALL_DIR="/usr/local/share/xrayctl"
BIN_LINK="/usr/local/bin/xrayctl"
SHORT_LINK="/usr/local/bin/xr"

OPT_LOCAL=0
OPT_AUTO=0
OPT_CORE_VER=""
OPT_CORE_FILE=""
OPT_PROXY=""
OPT_PORT=""
OPT_SNI=""
OPT_SKIP_NODE=0

show_usage() {
	cat <<'EOF'
Xray 一键安装脚本 (xr)

用法:
  bash install.sh [选项]

选项:
  --auto                    全自动静默安装（默认部署 VLESS-Vision-REALITY）
  --local                   从当前本地目录复制安装脚本（用于离线/本地开发测试）
  --branch <name>           指定拉取的脚本分支（默认 main）
  --version <ver>           指定 Xray-core 版本（如 v26.11.9，默认最新）
  --core-file <path>        使用本地 Xray-linux-*.zip 安装包
  --proxy <url>             通过代理下载（如 http://127.0.0.1:7890）
  --port <port>             初始节点监听端口（默认 443）
  --sni <domain>            初始 REALITY 伪装目标域名
  --skip-node               仅安装 Xray 内核与 xr 管理命令，不自动创建初始节点
  -h, --help                显示此帮助信息
EOF
}

parse_args() {
	while (($# > 0)); do
		case "$1" in
		--auto) OPT_AUTO=1; shift ;;
		--local) OPT_LOCAL=1; shift ;;
		--branch) REPO_BRANCH="$2"; shift 2 ;;
		--version) OPT_CORE_VER="$2"; shift 2 ;;
		--core-file) OPT_CORE_FILE="$2"; shift 2 ;;
		--proxy) OPT_PROXY="$2"; shift 2 ;;
		--port) OPT_PORT="$2"; shift 2 ;;
		--sni) OPT_SNI="$2"; shift 2 ;;
		--skip-node) OPT_SKIP_NODE=1; shift ;;
		-h | --help) show_usage; exit 0 ;;
		*) _err "未知参数: $1（使用 --help 查看帮助）" ;;
		esac
	done
}

# 安装或更新管理脚本到 /usr/local/share/xrayctl
deploy_scripts() {
	local src_dir=""
	if ((OPT_LOCAL == 1)); then
		src_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
		if [[ ! -f "${src_dir}/xrayctl.sh" || ! -d "${src_dir}/src" ]]; then
			_err "本地安装目录 (${src_dir}) 不完整，缺少 xrayctl.sh 或 src/。"
		fi
		_info "正在从本地目录安装管理脚本: ${src_dir}"
		rm -rf "$INSTALL_DIR"
		mkdir -p "$INSTALL_DIR"
		cp -Rf "${src_dir}/xrayctl.sh" "${src_dir}/install.sh" "${src_dir}/src" "$INSTALL_DIR/"
	else
		_info "正在获取管理脚本 (${REPO_URL} @ ${REPO_BRANCH})..."
		if command -v git >/dev/null 2>&1; then
			local tmp_clone
			tmp_clone="$(mktemp -d)"
			local git_env=()
			[[ -n "$OPT_PROXY" ]] && git_env+=(env "https_proxy=${OPT_PROXY}" "http_proxy=${OPT_PROXY}")
			if "${git_env[@]}" git clone --depth=1 -b "$REPO_BRANCH" "$REPO_URL" "$tmp_clone" >/dev/null 2>&1; then
				rm -rf "$INSTALL_DIR"
				mv "$tmp_clone" "$INSTALL_DIR"
			else
				rm -rf "$tmp_clone"
				# 若配置了自定义 REPO_URL 克隆失败，直接报错不误回退线上
				if [[ -n "${XRAYCTL_REPO_URL:-}" ]]; then
					_err "从指定仓库克隆失败: ${REPO_URL}"
				fi
			fi
		fi

		if [[ ! -f "${INSTALL_DIR}/xrayctl.sh" ]]; then
			local tmp_zip
			tmp_zip="$(mktemp -d)"
			local zip_url="https://github.com/${REPO_SLUG}/archive/refs/heads/${REPO_BRANCH}.zip"
			local curl_args=(-fsSL --retry 3 --connect-timeout 10 -o "${tmp_zip}/repo.zip")
			[[ -n "$OPT_PROXY" ]] && curl_args+=(-x "$OPT_PROXY")
			curl "${curl_args[@]}" "$zip_url" || {
				rm -rf "$tmp_zip"
				_err "下载管理脚本失败: ${zip_url}（如为纯 IPv6 或受限网络机器，可加参数 --proxy http://代理地址:端口 重试）"
			}
			unzip -qo "${tmp_zip}/repo.zip" -d "${tmp_zip}/out"
			local extracted
			extracted="$(find "${tmp_zip}/out" -mindepth 1 -maxdepth 1 -type d | head -n1)"
			[[ -n "$extracted" && -f "${extracted}/xrayctl.sh" ]] || {
				rm -rf "$tmp_zip"
				_err "解压后的脚本目录结构异常。"
			}
			rm -rf "$INSTALL_DIR"
			mkdir -p "$INSTALL_DIR"
			cp -Rf "${extracted}/xrayctl.sh" "${extracted}/install.sh" "${extracted}/src" "$INSTALL_DIR/"
			rm -rf "$tmp_zip"
		fi
	fi

	chmod +x "${INSTALL_DIR}/xrayctl.sh" "${INSTALL_DIR}/install.sh"
	mkdir -p "$(dirname "$BIN_LINK")"
	ln -sf "${INSTALL_DIR}/xrayctl.sh" "$BIN_LINK"
	ln -sf "${INSTALL_DIR}/xrayctl.sh" "$SHORT_LINK"
	_ok "管理命令已就绪: xr（完整命令: xrayctl）"
}

main() {
	parse_args "$@"

	if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
		_err "请使用 root 用户运行安装脚本（可执行 sudo -i 后重试）。"
	fi

	printf '\n%b%b================ Xray 一键安装向导 (xr) ================%b\n' "$BOLD" "$CYAN" "$NC"
	printf '  默认方案: VLESS + XTLS-Vision + REALITY（抗封锁主力，无需域名与证书）\n'
	printf '  安装布局: /usr/local/bin/xray + /usr/local/etc/xray（官方标准目录）\n\n'

	[[ -n "$OPT_PROXY" ]] && export XRAYCTL_PROXY="$OPT_PROXY"
	export XRAYCTL_BRANCH="$REPO_BRANCH"

	# 阶段 1: 先保障 curl/unzip 可用（精简镜像可能未预装）
	if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
		if command -v apt-get >/dev/null 2>&1; then
			DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
			DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl unzip ca-certificates >/dev/null 2>&1 || true
		elif command -v dnf >/dev/null 2>&1; then
			dnf install -y -q curl unzip ca-certificates >/dev/null 2>&1 || true
		elif command -v yum >/dev/null 2>&1; then
			yum install -y -q curl unzip ca-certificates >/dev/null 2>&1 || true
		fi
	fi

	# 阶段 2: 部署脚本源码并加载公共库
	deploy_scripts

	for _mod in paths.sh common.sh download.sh systemd.sh config.sh protocols.sh caddy.sh porthop.sh firewall.sh users.sh link.sh traffic.sh doctor.sh ui.sh; do
		# shellcheck source=/dev/null
		source "${INSTALL_DIR}/src/${_mod}"
	done

	# 阶段 3: 系统与架构预检 + 基础依赖安装
	detect_arch || exit 1
	detect_os || exit 1
	require_systemd || exit 1
	log_ok "系统检测通过: ${OS_NAME} (${XRAY_ARCH})"

	install_base_deps || exit 1

	# 尽量开启系统自动对时（不阻断安装）
	if command -v timedatectl >/dev/null 2>&1; then
		timedatectl set-ntp true >/dev/null 2>&1 || true
	fi

	# 阶段 4: 安装 Xray-core 到官方路径并初始化基础配置与 systemd 服务
	install_xray_core "$OPT_CORE_VER" "$OPT_CORE_FILE" || exit 1
	write_base_config || exit 1
	install_xray_service

	# 阶段 5: 创建首个默认节点（VLESS + Vision + REALITY）
	local existing_nodes
	existing_nodes="$(count_nodes)"
	if ((OPT_SKIP_NODE == 0)) && ((existing_nodes == 0)); then
		print_header "配置默认主力节点 (VLESS + Vision + REALITY)"
		local add_args=(vless-reality)
		((OPT_AUTO == 1)) && add_args+=(--auto)
		[[ -n "$OPT_PORT" ]] && add_args+=(--port "$OPT_PORT")
		[[ -n "$OPT_SNI" ]] && add_args+=(--sni "$OPT_SNI")
		cmd_add "${add_args[@]}"

		if ((OPT_AUTO == 0)); then
			if prompt_confirm "是否顺便开启 TCP BBR 拥塞控制加速（推荐）？" "y"; then
				cmd_bbr || true
			fi
		fi
	elif ((existing_nodes > 0)); then
		log_info "检测到已有 ${existing_nodes} 个节点配置，已保留原配置并重启服务。"
		_apply_runtime_changes || true
	else
		svc_action start xray >/dev/null 2>&1 || true
	fi

	print_line
	firewall_print_summary
	print_line
	printf '%b常用快捷命令:%b\n' "$BOLD" "$NC"
	printf '  %bxr%b (完整命令 %bxrayctl%b)   打开中文交互管理菜单\n' "$GREEN" "$NC" "$GREEN" "$NC"
	printf '  %bxr info%b              随时查看节点参数与二维码\n' "$GREEN" "$NC"
	printf '  %bxr export%b            批量导出全部节点链接（便于一次性粘贴导入）\n' "$GREEN" "$NC"
	printf '  %bxr user%b              单节点多用户管理（共享端口，给多设备/亲友独立分配）\n' "$GREEN" "$NC"
	printf '  %bxr add%b               添加 XHTTP / Hysteria2 / SS-2022 等更多节点\n' "$GREEN" "$NC"
	printf '  %bxr ping%b              检测节点外网端口连通性与国内被墙对照\n' "$GREEN" "$NC"
	printf '  %bxr doctor%b            连不上时一键体检排查原因\n\n' "$GREEN" "$NC"
}

main "$@"
