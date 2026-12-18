# 通用日志、环境探测、参数校验与随机数工具库（被 source 时无副作用）

# 终端颜色定义（采用高亮度 ANSI 91-96 色且不带前置 0;，既提升黑底终端清晰度，也避免重置前置 $BOLD 加粗）
RED='\033[91m'
GREEN='\033[92m'
YELLOW='\033[93m'
BLUE='\033[94m'
CYAN='\033[96m'
# 次要元素（分隔线、已关闭等）使用标准浅灰 (\033[37m)，避免 90m/2m 在 Xshell 黑底发暗发虚
GRAY='\033[37m'
BOLD='\033[1m'
NC='\033[0m'

# 项目公开问题反馈与文档地址
XRAYCTL_ISSUES_URL='https://github.com/xyz690/xray/issues'
XRAYCTL_WIKI_URL='https://github.com/xyz690/xray/wiki'

# 输出普通信息
log_info() { printf '%b[信息]%b %s\n' "$CYAN" "$NC" "$*"; }
# 输出成功信息
log_ok() { printf '%b[成功]%b %s\n' "$GREEN" "$NC" "$*"; }
# 输出警告信息
log_warn() { printf '%b[警告]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
# 输出错误信息
log_err() { printf '%b[错误]%b %s\n' "$RED" "$NC" "$*" >&2; }

# 输出错误并退出
# 参数: $1 错误描述
die() {
	log_err "$*"
	exit 1
}

# 打印分隔线
# 参数: $1 可选，分隔线宽度（默认 58）
print_line() {
	local len="${1:-58}" line=""
	((len < 1)) && len=58
	printf -v line '%*s' "$len" ""
	printf '%b%s%b\n' "$GRAY" "${line// /-}" "$NC"
}

# 计算字符串的终端显示宽度（ASCII 与 2 字节字符计 1 列，中文/全角/Emoji 等 3-4 字节 UTF-8 字符计 2 列）
# 参数: $1 字符串  $2 可选，接收结果的变量名（省略时输出到 stdout）
str_display_width() {
	# 内部变量统一加 _sdw_ 前缀，避免动态作用域下与调用方传入的同名接收变量（如 width）发生遮蔽
	local _sdw_s="$1" _sdw_out="${2:-}"
	# 临时切换 LC_ALL=C 按 UTF-8 字节特征统计，兼容未安装 UTF-8 locale 的精简容器且无需外部进程
	local LC_ALL=C
	local _sdw_no_cont _sdw_no_wide _sdw_val
	_sdw_no_cont="${_sdw_s//[$'\x80'-$'\xbf']/}"
	_sdw_no_wide="${_sdw_no_cont//[$'\xe0'-$'\xff']/}"
	_sdw_val=$((${#_sdw_no_cont} * 2 - ${#_sdw_no_wide}))
	if [[ -n "$_sdw_out" ]]; then
		printf -v "$_sdw_out" '%d' "$_sdw_val"
	else
		printf '%d\n' "$_sdw_val"
	fi
}

# 按终端视觉宽度动态对齐并打印制表符分隔的表格（首行为表头，自动适配中英文宽字符与超长列）
# 参数: [--indent <前缀>] [--gap <列间距，默认2>] <表头TSV> [数据行TSV...]
print_table() {
	local indent="" gap=2
	while (($# > 0)); do
		case "$1" in
		--indent)
			indent="${2:-}"
			shift 2
			;;
		--gap)
			gap="${2:-2}"
			shift 2
			;;
		--)
			shift
			break
			;;
		*)
			break
			;;
		esac
	done
	(($# == 0)) && return 0

	local rows=("$@")
	local col_widths=() ncols=0
	local row rest cell idx w

	# 第一遍扫描：统计每列的最大显示宽度（严格按单个 Tab 切分，避免空列被 IFS 折叠）
	for row in "${rows[@]}"; do
		local cells=()
		rest="$row"
		while [[ "$rest" == *$'\t'* ]]; do
			cells+=("${rest%%$'\t'*}")
			rest="${rest#*$'\t'}"
		done
		cells+=("$rest")

		idx=0
		for cell in "${cells[@]}"; do
			str_display_width "$cell" w
			if ((idx >= ${#col_widths[@]})); then
				col_widths[idx]=$w
			elif ((w > col_widths[idx])); then
				col_widths[idx]=$w
			fi
			idx=$((idx + 1))
		done
		((idx > ncols)) && ncols=$idx
	done

	# 计算整表视觉总宽用于绘制自适应分隔线
	local total_width=0 c
	for ((c = 0; c < ncols; c++)); do
		total_width=$((total_width + col_widths[c]))
	done
	((ncols > 1)) && total_width=$((total_width + gap * (ncols - 1)))
	((total_width < 20)) && total_width=20

	# 第二遍输出：首行加粗作表头，上下附等宽分隔线，末列不补尾随空格
	local r_idx=0 pad_len spaces line_buf last_idx
	for row in "${rows[@]}"; do
		local cells=()
		rest="$row"
		while [[ "$rest" == *$'\t'* ]]; do
			cells+=("${rest%%$'\t'*}")
			rest="${rest#*$'\t'}"
		done
		cells+=("$rest")

		line_buf=""
		last_idx=$((${#cells[@]} - 1))
		for ((c = 0; c <= last_idx; c++)); do
			cell="${cells[c]}"
			line_buf+="$cell"
			if ((c < last_idx)); then
				str_display_width "$cell" w
				pad_len=$((col_widths[c] - w + gap))
				((pad_len < 1)) && pad_len=1
				printf -v spaces '%*s' "$pad_len" ""
				line_buf+="$spaces"
			fi
		done

		if ((r_idx == 0)); then
			printf '%s%b%s%b\n' "$indent" "$BOLD" "$line_buf" "$NC"
			printf '%s' "$indent"
			print_line "$total_width"
		else
			printf '%s%s\n' "$indent" "$line_buf"
		fi
		r_idx=$((r_idx + 1))
	done
	printf '%s' "$indent"
	print_line "$total_width"
}

# 打印带标题的区块头
# 参数: $1 标题文字
print_header() {
	printf '\n%b%b================ %s ================%b\n' "$BOLD" "$CYAN" "$1" "$NC"
}

# 读取用户输入（支持默认值）
# 参数: $1 提示文案  $2 默认值（可空）
# 输出: 用户输入值或默认值
prompt_input() {
	local prompt="$1" default="${2:-}" answer=""
	if [[ -n "$default" ]]; then
		printf '%s [%b%s%b]: ' "$prompt" "$GREEN" "$default" "$NC" >&2
	else
		printf '%s: ' "$prompt" >&2
	fi
	if ! IFS= read -r answer; then
		answer=""
	fi
	answer="${answer#"${answer%%[![:space:]]*}"}"
	answer="${answer%"${answer##*[![:space:]]}"}"
	if [[ -z "$answer" ]]; then
		printf '%s' "$default"
	else
		printf '%s' "$answer"
	fi
}

# 确认提示（Y/n 或 y/N）
# 参数: $1 提示文案  $2 默认值（y 或 n，默认 y）
# 返回: 0 确认 / 1 取消
prompt_confirm() {
	local prompt="$1" default="${2:-y}" hint="Y/n" answer=""
	[[ "$default" == "n" || "$default" == "N" ]] && hint="y/N"
	printf '%s [%s]: ' "$prompt" "$hint" >&2
	if ! IFS= read -r answer; then
		answer=""
	fi
	answer="${answer:-$default}"
	case "$answer" in
	[yY] | [yY][eE][sS]) return 0 ;;
	*) return 1 ;;
	esac
}

# 交互暂停，便于用户阅读输出
pause() {
	if [[ -t 0 ]]; then
		printf '\n%b按回车键继续...%b' "$GRAY" "$NC" >&2
		IFS= read -r _ || true
	fi
}

# 校验当前是否为 root 用户
# 返回: 0 是 root / 1 非 root
require_root() {
	if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
		log_err "请使用 root 用户运行此脚本（可执行 sudo -i 后重试）。"
		return 1
	fi
}

# 探测 CPU 架构并设置各组件对应架构名
# 产出变量: XRAY_ARCH, CADDY_ARCH, JQ_ARCH
# 返回: 0 支持 / 1 不支持
detect_arch() {
	local machine="${1:-$(uname -m)}"
	case "$machine" in
	x86_64 | amd64)
		XRAY_ARCH="64"
		CADDY_ARCH="amd64"
		JQ_ARCH="amd64"
		;;
	aarch64 | arm64 | armv8*)
		XRAY_ARCH="arm64-v8a"
		CADDY_ARCH="arm64"
		JQ_ARCH="arm64"
		;;
	*)
		log_err "暂不支持当前 CPU 架构: ${machine}（仅支持 64 位 x86_64 / arm64）。"
		return 1
		;;
	esac
}

# 探测 Linux 发行版与包管理器（支持 Debian 11+ / Ubuntu 20.04+ / RHEL 8+）
# 参数: $1 可选，os-release 文件路径（测试用，默认 /etc/os-release）
# 产出变量: OS_ID, OS_VERSION_ID, OS_NAME, OS_FAMILY, PKG_MGR
# 返回: 0 支持 / 1 不支持
detect_os() {
	local os_release="${1:-/etc/os-release}"
	if [[ ! -r "$os_release" ]]; then
		log_err "无法读取 ${os_release}，无法识别当前系统发行版。"
		return 1
	fi

	# 仅解析需要的字段，避免直接 source 未知脚本污染全局环境
	OS_ID="$(awk -F= '/^ID=/{gsub(/"/, "", $2); print $2; exit}' "$os_release")"
	OS_VERSION_ID="$(awk -F= '/^VERSION_ID=/{gsub(/"/, "", $2); print $2; exit}' "$os_release")"
	OS_NAME="$(awk -F= '/^PRETTY_NAME=/{gsub(/"/, "", $2); print $2; exit}' "$os_release")"
	[[ -z "$OS_NAME" ]] && OS_NAME="${OS_ID} ${OS_VERSION_ID}"

	local major="${OS_VERSION_ID%%.*}"
	[[ "$major" =~ ^[0-9]+$ ]] || major=0

	case "$OS_ID" in
	debian)
		if ((major > 0 && major < 11)); then
			log_err "当前系统为 ${OS_NAME}，请升级至 Debian 11 及以上版本。"
			return 1
		fi
		OS_FAMILY="debian"
		PKG_MGR="apt-get"
		;;
	ubuntu)
		if ((major > 0 && major < 20)); then
			log_err "当前系统为 ${OS_NAME}，请升级至 Ubuntu 20.04 及以上版本。"
			return 1
		fi
		OS_FAMILY="debian"
		PKG_MGR="apt-get"
		;;
	rocky | almalinux | centos | rhel | ol | fedora)
		if [[ "$OS_ID" != "fedora" ]] && ((major > 0 && major < 8)); then
			log_err "当前系统为 ${OS_NAME}，已停止维护，请使用 RHEL 系 8/9+ 或 Debian 12+。"
			return 1
		fi
		OS_FAMILY="rhel"
		if command -v dnf >/dev/null 2>&1; then
			PKG_MGR="dnf"
		else
			PKG_MGR="yum"
		fi
		;;
	*)
		log_err "当前系统 (${OS_NAME}) 不在官方支持列表内（支持 Debian 11+ / Ubuntu 20.04+ / Rocky / Alma / CentOS Stream 8+ / Fedora）。"
		return 1
		;;
	esac
}

# 检查 systemd 是否可用
# 返回: 0 可用 / 1 不可用
require_systemd() {
	if ! command -v systemctl >/dev/null 2>&1; then
		log_err "当前系统未安装 systemd（缺少 systemctl），无法托管服务。"
		return 1
	fi
}

# 校验端口号是否合法（1-65535 纯整数）
# 参数: $1 端口号
# 返回: 0 合法 / 1 非法
is_valid_port() {
	local port="${1:-}"
	[[ "$port" =~ ^[0-9]+$ ]] || return 1
	((port >= 1 && port <= 65535))
}

# 校验端口范围（start-end，且 start < end）
# 参数: $1 端口范围字符串
# 返回: 0 合法 / 1 非法
is_valid_port_range() {
	local range="${1:-}"
	[[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
	local start="${BASH_REMATCH[1]}" end="${BASH_REMATCH[2]}"
	is_valid_port "$start" && is_valid_port "$end" && ((start < end))
}

# 校验域名格式（至少包含一个点，不允许协议头与空格）
# 参数: $1 域名
# 返回: 0 合法 / 1 非法
is_valid_domain() {
	local domain="${1:-}"
	[[ -n "$domain" && ${#domain} -le 253 ]] || return 1
	[[ "$domain" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

# 校验 IPv4 地址
# 参数: $1 IP 字符串
is_valid_ipv4() {
	local ip="${1:-}"
	[[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
	local o1 o2 o3 o4
	IFS='.' read -r o1 o2 o3 o4 <<<"$ip"
	((o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255))
}

# 粗略校验 IPv6 地址（含冒号且仅含合法字符）
# 参数: $1 IP 字符串
is_valid_ipv6() {
	local ip="${1:-}"
	[[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

# 判断主机地址是否为内网/回环/保留占位地址（不适合发起公网探测）
# 参数: $1 IP 或域名字符串
# 返回: 0 内网或不可公网探测地址 / 1 公网地址或公网域名
is_private_or_loopback_host() {
	local h="${1:-}"
	h="${h#[}"
	h="${h%]}"
	h="${h,,}"
	[[ -z "$h" || "$h" == "localhost" || "$h" == "your_server_ip" || "$h" == *.local || "$h" == *.invalid ]] && return 0
	if is_valid_ipv4 "$h"; then
		local o1 o2 o3 o4
		IFS='.' read -r o1 o2 o3 o4 <<<"$h"
		# 使用 10# 强制十进制，避免含前导零字段触发八进制解析异常
		((10#$o1 == 0 || 10#$o1 == 10 || 10#$o1 == 127)) && return 0
		((10#$o1 == 169 && 10#$o2 == 254)) && return 0
		((10#$o1 == 172 && 10#$o2 >= 16 && 10#$o2 <= 31)) && return 0
		((10#$o1 == 192 && 10#$o2 == 168)) && return 0
		((10#$o1 == 100 && 10#$o2 >= 64 && 10#$o2 <= 127)) && return 0
		return 1
	fi
	if is_valid_ipv6 "$h"; then
		case "$h" in
		:: | ::1 | fc* | fd* | fe8* | fe9* | fea* | feb*) return 0 ;;
		esac
		return 1
	fi
	return 1
}

# 格式化主机名用于 URL（IPv6 自动加方括号）
# 参数: $1 主机/IP
format_host_for_url() {
	local host="$1"
	if [[ "$host" == *:* && "$host" != \[*\] ]]; then
		printf '[%s]' "$host"
	else
		printf '%s' "$host"
	fi
}

# 清洗节点名称（仅保留字母、数字、下划线和连字符）
# 参数: $1 原始名称
sanitize_tag() {
	local raw="$1"
	printf '%s' "$raw" | tr -cs 'A-Za-z0-9_-' '-' | sed 's/^-*//;s/-*$//'
}

# URL 百分号编码（优先使用 jq @uri，无 jq 时回退纯 bash）
# 参数: $1 原始字符串
url_encode() {
	local input="$1"
	if command -v jq >/dev/null 2>&1; then
		jq -rn --arg s "$input" '$s|@uri'
		return 0
	fi
	local i ch out=""
	local LC_ALL=C
	for ((i = 0; i < ${#input}; i++)); do
		ch="${input:i:1}"
		case "$ch" in
		[a-zA-Z0-9.~_-]) out+="$ch" ;;
		*) printf -v ch '%%%02X' "'$ch"; out+="$ch" ;;
		esac
	done
	printf '%s' "$out"
}

# 检查本机端口是否已被进程占用
# 参数: $1 端口号  $2 协议（tcp | udp | both，默认 tcp）
# 返回: 0 已被占用 / 1 空闲
is_port_in_use() {
	local port="$1" proto="${2:-tcp}" flags=""
	case "$proto" in
	tcp) flags="-tlnH" ;;
	udp) flags="-ulnH" ;;
	both) flags="-tulnH" ;;
	*) flags="-tlnH" ;;
	esac

	if command -v ss >/dev/null 2>&1; then
		ss "$flags" 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") || $5 ~ (p "$") {found=1; exit} END{exit !found}'
		return $?
	fi
	return 1
}

# 返回占用指定端口的进程名称（便于向新手清晰提示冲突来源）
# 参数: $1 端口号  $2 协议（tcp | udp，默认 tcp）
port_owner_desc() {
	local port="$1" proto="${2:-tcp}" flags="-tlnpH"
	[[ "$proto" == "udp" ]] && flags="-ulnpH"
	if command -v ss >/dev/null 2>&1; then
		ss "$flags" 2>/dev/null | awk -v p=":$port" '
			$4 ~ (p "$") || $5 ~ (p "$") {
				if (match($0, /users:\(\("([^"]+)"/, m)) { print m[1]; exit }
				print "未知进程"; exit
			}'
	fi
}

# 检查端口是否已被 conf.d 中已有节点配置占用
# 参数: $1 端口号  $2 可选，排除不计入冲突的节点 tag（修改该节点自身端口时使用）
# 返回: 0 已配置 / 1 未配置
is_port_configured() {
	local port="$1" exclude_tag="${2:-}" f base p
	[[ -d "${XRAY_CONFD_DIR:-}" ]] || return 1
	for f in "$XRAY_CONFD_DIR"/*.json; do
		[[ -f "$f" ]] || continue
		base="$(basename "$f" .json)"
		[[ -n "$exclude_tag" && "$base" == "$exclude_tag" ]] && continue
		p="$(jq -r '.inbounds[0].port // empty' "$f" 2>/dev/null || true)"
		if [[ "$p" == "$port" ]]; then
			return 0
		fi
	done
	return 1
}

# 查找占用指定端口的 conf.d 节点 tag（仅返回首个匹配节点，便于冲突时自动引导改端口）
# 参数: $1 端口号
# 输出: 节点 tag（未找到返回非 0）
find_node_by_port() {
	local port="$1" f p
	[[ -d "${XRAY_CONFD_DIR:-}" ]] || return 1
	for f in "$XRAY_CONFD_DIR"/*.json; do
		[[ -f "$f" ]] || continue
		p="$(jq -r '.inbounds[0].port // empty' "$f" 2>/dev/null || true)"
		if [[ "$p" == "$port" ]]; then
			basename "$f" .json
			return 0
		fi
	done
	return 1
}

# 选择一个未被本机监听也未被 Xray 配置占用的随机高位端口
# 参数: $1 最小端口（默认 10000） $2 最大端口（默认 55000）
pick_random_port() {
	local min="${1:-10000}" max="${2:-55000}" i port
	for ((i = 0; i < 60; i++)); do
		port="$(shuf -i "${min}-${max}" -n 1 2>/dev/null || echo $((min + RANDOM % (max - min + 1))))"
		if ! is_port_in_use "$port" both && ! is_port_configured "$port"; then
			printf '%s\n' "$port"
			return 0
		fi
	done
	printf '%s\n' "$min"
}

# 生成 UUIDv4
gen_uuid() {
	if [[ -x "${XRAY_BIN:-}" ]]; then
		"$XRAY_BIN" uuid 2>/dev/null && return 0
	fi
	if [[ -r /proc/sys/kernel/random/uuid ]]; then
		cat /proc/sys/kernel/random/uuid
		return 0
	fi
	openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
}

# 生成指定字节数的随机十六进制字符串
# 参数: $1 字节数（默认 4，对应 8 位十六进制）
gen_random_hex() {
	local bytes="${1:-4}"
	if command -v openssl >/dev/null 2>&1; then
		openssl rand -hex "$bytes"
	else
		od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
		printf '\n'
	fi
}

# 生成指定字节数的随机 Base64 字符串（用于 SS-2022 密钥）
# 参数: $1 字节数（16 或 32）
gen_random_b64() {
	local bytes="${1:-16}"
	if command -v openssl >/dev/null 2>&1; then
		openssl rand -base64 "$bytes" | tr -d '\n'
		printf '\n'
	else
		head -c "$bytes" /dev/urandom | base64 | tr -d '\n'
		printf '\n'
	fi
}

# 生成指定长度的随机字母数字字符串（用于路径、密码、用户名）
# 参数: $1 长度（默认 16）
gen_random_alnum() {
	local len="${1:-16}"
	LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
	printf '\n'
}

# 解析 `xray x25519` 输出，同时兼容 Xray v26+ 新格式与旧版格式：
#   v26+: PrivateKey: xxx / Password (PublicKey): yyy
#   v25 : PrivateKey: xxx / Password: yyy
#   旧版: Private key: xxx / Public key: yyy
# 参数: $1 命令原始输出文本
# 产出变量: X25519_PRIVATE_KEY, X25519_PUBLIC_KEY
# 返回: 0 成功 / 1 解析失败
parse_x25519_output() {
	local raw="$1"
	X25519_PRIVATE_KEY="$(printf '%s\n' "$raw" | awk -F': *' '
		tolower($1) ~ /^private[[:space:]]*key$/ { gsub(/[[:space:]]+/, "", $2); print $2; exit }
	')"
	X25519_PUBLIC_KEY="$(printf '%s\n' "$raw" | awk -F': *' '
		tolower($1) ~ /^(public[[:space:]]*key|password([[:space:]]*\(publickey\))?)$/ { gsub(/[[:space:]]+/, "", $2); print $2; exit }
	')"
	[[ -n "$X25519_PRIVATE_KEY" && -n "$X25519_PUBLIC_KEY" ]]
}

# 调用 xray x25519 生成密钥对
# 产出变量: X25519_PRIVATE_KEY, X25519_PUBLIC_KEY
gen_x25519_keypair() {
	local raw
	if [[ ! -x "${XRAY_BIN:-}" ]]; then
		log_err "未找到可执行文件 ${XRAY_BIN}，无法生成 REALITY 密钥对。"
		return 1
	fi
	raw="$("$XRAY_BIN" x25519 2>/dev/null)" || return 1
	parse_x25519_output "$raw"
}

# 获取服务器公网 IP（支持 XRAYCTL_PUBLIC_IP 环境变量覆写，便于离线/容器测试）
# 参数: $1 协议族（auto | 4 | 6，默认优先 4 回退 6）
# 输出: IP 地址
get_public_ip() {
	local family="${1:-auto}" ip=""

	if [[ -n "${XRAYCTL_PUBLIC_IP:-}" ]]; then
		printf '%s\n' "$XRAYCTL_PUBLIC_IP"
		return 0
	fi

	local url
	if [[ "$family" == "4" || "$family" == "auto" ]]; then
		if [[ -n "${PUBLIC_IPV4:-}" ]]; then
			printf '%s\n' "$PUBLIC_IPV4"
			return 0
		fi
		# 已探测过且确认无公网 IPv4 时直接跳过，避免在纯 IPv6 机器上反复等待超时
		if [[ "${PUBLIC_IPV4_PROBED:-0}" != "1" ]]; then
			for url in "https://api4.ipify.org" "https://ifconfig.me/ip" "https://one.one.one.one/cdn-cgi/trace"; do
				ip="$(curl -fsSL -4 --connect-timeout 3 --max-time 6 "$url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit} /^[0-9.]+$/{print; exit}')"
				if is_valid_ipv4 "$ip"; then
					PUBLIC_IPV4="$ip"
					printf '%s\n' "$ip"
					return 0
				fi
			done
		fi
		[[ "$family" == "4" ]] && return 1
	fi

	if [[ "$family" == "6" || "$family" == "auto" ]]; then
		if [[ -n "${PUBLIC_IPV6:-}" ]]; then
			printf '%s\n' "$PUBLIC_IPV6"
			return 0
		fi
		if [[ "${PUBLIC_IPV6_PROBED:-0}" != "1" ]]; then
			for url in "https://api6.ipify.org" "https://one.one.one.one/cdn-cgi/trace"; do
				ip="$(curl -fsSL -6 --connect-timeout 3 --max-time 6 "$url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit} /^[0-9a-fA-F:]+$/{print; exit}')"
				if is_valid_ipv6 "$ip"; then
					PUBLIC_IPV6="$ip"
					printf '%s\n' "$ip"
					return 0
				fi
			done
		fi
		[[ "$family" == "6" ]] && return 1
	fi

	# 无公网出口时的兜底（如隔离内网或离线容器）：回退到本机默认路由网卡 IP
	if [[ "$family" != "6" ]] && command -v ip >/dev/null 2>&1; then
		ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
		if is_valid_ipv4 "$ip"; then
			printf '%s\n' "$ip"
			return 0
		fi
	fi
	return 1
}

# 在当前 shell 中预热公网 IP 缓存，避免后续通过 $(...) 子 shell 调用重复触发外网查询
# 参数: $1 可选，协议族（auto | 4 | 6 | both，默认 auto）  $2 可选，传 force 强制刷新
refresh_public_ip_cache() {
	local family="${1:-auto}" force="${2:-}" ip=""
	[[ -n "${XRAYCTL_PUBLIC_IP:-}" ]] && return 0

	if [[ "$force" == "force" ]]; then
		PUBLIC_IPV4=""
		PUBLIC_IPV6=""
		PUBLIC_IPV4_PROBED=0
		PUBLIC_IPV6_PROBED=0
	fi

	if [[ "$family" == "4" || "$family" == "auto" || "$family" == "both" ]]; then
		if [[ -z "${PUBLIC_IPV4:-}" && "${PUBLIC_IPV4_PROBED:-0}" != "1" ]]; then
			ip="$(get_public_ip 4 2>/dev/null || true)"
			PUBLIC_IPV4_PROBED=1
			is_valid_ipv4 "$ip" && PUBLIC_IPV4="$ip"
		fi
	fi

	if [[ "$family" == "6" || "$family" == "both" || ( "$family" == "auto" && -z "${PUBLIC_IPV4:-}" ) ]]; then
		if [[ -z "${PUBLIC_IPV6:-}" && "${PUBLIC_IPV6_PROBED:-0}" != "1" ]]; then
			ip="$(get_public_ip 6 2>/dev/null || true)"
			PUBLIC_IPV6_PROBED=1
			is_valid_ipv6 "$ip" && PUBLIC_IPV6="$ip"
		fi
	fi
	return 0
}

# 读取对外连接地址偏好配置（支持 auto / ipv4 / ipv6 / custom）
# 产出变量: PUBLIC_HOST_MODE, PUBLIC_HOST_CUSTOM
public_host_load() {
	PUBLIC_HOST_MODE="auto"
	PUBLIC_HOST_CUSTOM=""
	if [[ -f "${XRAY_HOST_STATE:-}" ]]; then
		local k v
		while IFS='=' read -r k v; do
			case "$k" in
			mode)
				case "$v" in
				auto | ipv4 | ipv6 | custom) PUBLIC_HOST_MODE="$v" ;;
				esac
				;;
			custom)
				PUBLIC_HOST_CUSTOM="$v"
				;;
			esac
		done <"$XRAY_HOST_STATE"
	fi
	# custom 模式但值为空时安全回退 auto
	if [[ "$PUBLIC_HOST_MODE" == "custom" && -z "$PUBLIC_HOST_CUSTOM" ]]; then
		PUBLIC_HOST_MODE="auto"
	fi
}

# 保存对外连接地址偏好配置
# 参数: $1 mode(auto|ipv4|ipv6|custom)  $2 可选 custom 值（域名或 IP）
# 返回: 0 成功 / 1 参数非法
public_host_save() {
	local mode="${1:-auto}" custom="${2:-}"
	case "$mode" in
	auto | ipv4 | ipv6)
		custom=""
		;;
	custom)
		if ! is_valid_domain "$custom" && ! is_valid_ipv4 "$custom" && ! is_valid_ipv6 "$custom"; then
			log_err "无效的自定义连接地址: '${custom}'（请输入合法域名、IPv4 或 IPv6 地址）。"
			return 1
		fi
		;;
	*)
		log_err "未知地址模式: ${mode}（支持: auto | ipv4 | ipv6 | custom）"
		return 1
		;;
	esac

	mkdir -p "$XRAY_STATE_DIR"
	cat >"$XRAY_HOST_STATE" <<EOF
mode=${mode}
custom=${custom}
EOF
	PUBLIC_HOST_MODE="$mode"
	PUBLIC_HOST_CUSTOM="$custom"
	return 0
}

# 按当前偏好解析节点对外连接地址（XRAYCTL_PUBLIC_IP 环境变量具最高优先级）
# 输出: 地址字符串（域名 / IPv4 / IPv6）
public_host_resolve() {
	if [[ -n "${XRAYCTL_PUBLIC_IP:-}" ]]; then
		printf '%s\n' "$XRAYCTL_PUBLIC_IP"
		return 0
	fi

	public_host_load
	case "$PUBLIC_HOST_MODE" in
	custom)
		printf '%s\n' "$PUBLIC_HOST_CUSTOM"
		return 0
		;;
	ipv4)
		get_public_ip 4 2>/dev/null && return 0
		return 1
		;;
	ipv6)
		get_public_ip 6 2>/dev/null && return 0
		return 1
		;;
	*)
		get_public_ip auto 2>/dev/null && return 0
		return 1
		;;
	esac
}

# 检查域名 DNS 解析是否指向本机公网 IP（不阻断 CDN 场景，仅清晰提示）
# 参数: $1 域名
# 返回: 0 匹配本机 IP / 1 不匹配或解析失败
check_domain_dns() {
	local domain="$1" server_ip resolved=""
	server_ip="$(get_public_ip 4 2>/dev/null || get_public_ip 6 2>/dev/null || true)"
	if command -v getent >/dev/null 2>&1; then
		resolved="$(getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | sort -u)"
	fi
	if [[ -z "$resolved" ]]; then
		log_warn "暂未解析到域名 ${domain} 的 DNS 记录。请确认已在域名服务商处添加 A/AAAA 记录。"
		return 1
	fi
	if [[ -n "$server_ip" ]] && printf '%s\n' "$resolved" | grep -Fxq "$server_ip"; then
		log_ok "域名 ${domain} 已正确解析到本机 IP (${server_ip})。"
		return 0
	fi
	log_warn "域名 ${domain} 当前解析为 $(printf '%s' "$resolved" | tr '\n' ' ')，与本机 IP (${server_ip:-未知}) 不一致。"
	log_warn "如使用 Caddy 自动申请证书，请先关闭 Cloudflare 小黄云（改为仅 DNS）待签发完成后再开启。"
	return 1
}
