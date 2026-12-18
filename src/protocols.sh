# 9 种协议元数据、JSON 构造器、REALITY 目标探测与证书生成模块（被 source 时无副作用）

# 支持的全部协议有序列表（前 4 项抗封锁公网协议，后 5 项内网/中转/兼容协议）
PROTO_LIST=(
	"vless-reality"
	"vless-xhttp-reality"
	"vless-xhttp-tls"
	"hysteria2"
	"ss2022"
	"socks5"
	"http"
	"vmess-tcp"
	"dokodemo"
)

# REALITY 默认候选伪装目标池（避开 Xray 内核警告的 apple/icloud/microsoft 等过度使用域名；支持 TLS 1.3 + H2）
REALITY_DEFAULT_TARGETS=(
	"www.amazon.com"
	"www.samsung.com"
	"www.oracle.com"
	"www.cisco.com"
	"www.amd.com"
	"www.sony.com"
)

# uTLS 主流浏览器指纹列表
UTLS_FINGERPRINTS=(
	"chrome"
	"firefox"
	"safari"
	"edge"
	"randomized"
)

# Shadowsocks-2022 支持的加密算法
SS2022_METHODS=(
	"2022-blake3-aes-128-gcm"
	"2022-blake3-aes-256-gcm"
	"2022-blake3-chacha20-poly1305"
)

# Hysteria2 默认伪装反代站点
HY2_DEFAULT_MASQ_URL="https://news.ycombinator.com"

# 校验协议代号是否受支持
# 参数: $1 协议代号
is_supported_proto() {
	local p="$1" item
	for item in "${PROTO_LIST[@]}"; do
		[[ "$item" == "$p" ]] && return 0
	done
	return 1
}

# 归一化协议别名（方便老手敲简写）
# 参数: $1 输入名称
# 输出: 标准协议代号
normalize_proto_name() {
	case "${1,,}" in
	reality | vless-reality | vr | vision) printf 'vless-reality\n' ;;
	xhttp-reality | vless-xhttp-reality | xr | vxr) printf 'vless-xhttp-reality\n' ;;
	xhttp-tls | vless-xhttp-tls | xhttp | vxt) printf 'vless-xhttp-tls\n' ;;
	hy2 | hy | hysteria | hysteria2) printf 'hysteria2\n' ;;
	ss | ss2022 | shadowsocks | shadowsocks-2022) printf 'ss2022\n' ;;
	socks | socks5) printf 'socks5\n' ;;
	http) printf 'http\n' ;;
	vmess | vmess-tcp) printf 'vmess-tcp\n' ;;
	dokodemo | dokodemo-door | forward) printf 'dokodemo\n' ;;
	*) return 1 ;;
	esac
}

# 返回协议中文可读名称
# 参数: $1 标准协议代号
proto_display_name() {
	case "$1" in
	vless-reality) printf 'VLESS + Vision + REALITY（主力抗封锁，无需域名）\n' ;;
	vless-xhttp-reality) printf 'VLESS + XHTTP + REALITY（无域名备选）\n' ;;
	vless-xhttp-tls) printf 'VLESS + XHTTP + TLS（需域名，支持过 CDN）\n' ;;
	hysteria2) printf 'Hysteria2（高速 UDP 补充，支持端口跳跃）\n' ;;
	ss2022) printf 'Shadowsocks-2022（内网 / 中转落地）\n' ;;
	socks5) printf 'SOCKS5 代理（带认证，内网 / 链式代理）\n' ;;
	http) printf 'HTTP 代理（带认证，内网 / 本地工具）\n' ;;
	vmess-tcp) printf 'VMess-TCP（老客户端兼容，非抗封锁）\n' ;;
	dokodemo) printf 'Dokodemo-door（TCP/UDP 端口转发）\n' ;;
	*) printf '%s\n' "$1" ;;
	esac
}

# 判断协议是否属于抗封锁公网协议
# 参数: $1 标准协议代号
proto_is_anticensorship() {
	case "$1" in
	vless-reality | vless-xhttp-reality | vless-xhttp-tls | hysteria2) return 0 ;;
	*) return 1 ;;
	esac
}

# 判断协议是否支持单端口多用户管理（排除 ss2022 双密钥复杂度与无用户的 dokodemo）
# 参数: $1 标准协议代号
proto_supports_multi_user() {
	case "$1" in
	vless-reality | vless-xhttp-reality | vless-xhttp-tls | hysteria2 | vmess-tcp | socks5 | http) return 0 ;;
	*) return 1 ;;
	esac
}

# 使用 `xray tls ping` 实测目标域名是否适合作为 REALITY 伪装目标（TLS 1.3 握手成功）
# 参数: $1 域名（如 www.apple.com）
# 返回: 0 可用 / 1 不可用
probe_reality_target() {
	local domain="$1"
	[[ -x "$XRAY_BIN" ]] || return 1
	local out
	if command -v timeout >/dev/null 2>&1; then
		out="$(timeout 5 "$XRAY_BIN" tls ping "$domain" 2>&1 || true)"
	else
		out="$("$XRAY_BIN" tls ping "$domain" 2>&1 || true)"
	fi
	printf '%s\n' "$out" | grep -q "Handshake succeeded" && printf '%s\n' "$out" | grep -q "TLSv1.3"
}

# 从默认候选池中自动挑选一个本机可达且支持 TLS 1.3 的 REALITY 伪装域名
# 离线或全部探测失败时回退首个默认域名
pick_best_reality_target() {
	local domain
	if [[ -z "${XRAYCTL_OFFLINE:-}" && -x "$XRAY_BIN" ]]; then
		log_info "正在探测本机低延迟且支持 TLS 1.3 的 REALITY 伪装目标，请稍候..." >&2
		for domain in "${REALITY_DEFAULT_TARGETS[@]}"; do
			if probe_reality_target "$domain"; then
				printf '%s\n' "$domain"
				return 0
			fi
		done
	fi
	printf '%s\n' "${REALITY_DEFAULT_TARGETS[0]}"
}

# 生成 Hysteria2 自签名证书并计算 Leaf SHA256 指纹
# 参数: $1 节点 tag  $2 伪装域名（如 bing.com）
# 产出变量: HY2_CERT_FILE, HY2_KEY_FILE, HY2_PIN_SHA256
# 返回: 0 成功 / 1 失败
generate_hy2_self_signed_cert() {
	local tag="$1" sni="${2:-bing.com}"
	mkdir -p "$XRAY_CERT_DIR"
	local prefix="${XRAY_CERT_DIR}/${tag}"
	HY2_CERT_FILE="${prefix}.crt"
	HY2_KEY_FILE="${prefix}.key"
	HY2_PIN_SHA256=""

	if [[ -x "$XRAY_BIN" ]]; then
		"$XRAY_BIN" tls cert -domain="$sni" -name="$sni" -org="$sni" -expire=87600h -file="$prefix" -json=false >/dev/null 2>&1 || {
			log_err "调用 xray tls cert 生成自签名证书失败。"
			return 1
		}
		chmod 600 "$HY2_KEY_FILE"
		chmod 644 "$HY2_CERT_FILE"
		HY2_PIN_SHA256="$("$XRAY_BIN" tls hash -cert="$HY2_CERT_FILE" 2>/dev/null | awk '/Leaf SHA256:/{print $NF; exit}')"
	elif command -v openssl >/dev/null 2>&1; then
		# 离线单元测试无 xray 二进制时的回退
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
			-keyout "$HY2_KEY_FILE" -out "$HY2_CERT_FILE" -days 3650 -nodes \
			-subj "/CN=${sni}" >/dev/null 2>&1 || return 1
		chmod 600 "$HY2_KEY_FILE"
		chmod 644 "$HY2_CERT_FILE"
		HY2_PIN_SHA256="$(openssl x509 -in "$HY2_CERT_FILE" -outform der 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}')"
	else
		log_err "未找到 xray 或 openssl，无法生成 TLS 证书。"
		return 1
	fi

	[[ -f "$HY2_CERT_FILE" && -f "$HY2_KEY_FILE" && -n "$HY2_PIN_SHA256" ]]
}

# 生成 1: VLESS + XTLS-Vision + REALITY 入站 JSON
# 参数: $1 tag $2 port $3 uuid $4 sni $5 private_key $6 short_id
build_inbound_vless_reality() {
	local tag="$1" port="$2" uuid="$3" sni="$4" priv="$5" sid="$6"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg uuid "$uuid" \
		--arg sni "$sni" \
		--arg target "${sni}:443" \
		--arg priv "$priv" \
		--arg sid "$sid" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "vless",
				settings: {
					clients: [{
						id: $uuid,
						flow: "xtls-rprx-vision",
						email: "default"
					}],
					decryption: "none"
				},
				streamSettings: {
					network: "raw",
					security: "reality",
					realitySettings: {
						show: false,
						target: $target,
						xver: 0,
						serverNames: [$sni],
						privateKey: $priv,
						shortIds: [$sid]
					}
				},
				sniffing: {
					enabled: true,
					destOverride: ["http", "tls", "quic"],
					routeOnly: true
				}
			}]
		}'
}

# 生成 2: VLESS + XHTTP + REALITY 入站 JSON
# 参数: $1 tag $2 port $3 uuid $4 sni $5 private_key $6 short_id $7 path $8 mode(默认 auto)
build_inbound_vless_xhttp_reality() {
	local tag="$1" port="$2" uuid="$3" sni="$4" priv="$5" sid="$6" path="$7" mode="${8:-auto}"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg uuid "$uuid" \
		--arg sni "$sni" \
		--arg target "${sni}:443" \
		--arg priv "$priv" \
		--arg sid "$sid" \
		--arg path "$path" \
		--arg mode "$mode" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "vless",
				settings: {
					clients: [{
						id: $uuid,
						email: "default"
					}],
					decryption: "none"
				},
				streamSettings: {
					network: "xhttp",
					security: "reality",
					xhttpSettings: {
						path: $path,
						mode: $mode
					},
					realitySettings: {
						show: false,
						target: $target,
						xver: 0,
						serverNames: [$sni],
						privateKey: $priv,
						shortIds: [$sid]
					}
				},
				sniffing: {
					enabled: true,
					destOverride: ["http", "tls", "quic"],
					routeOnly: true
				}
			}]
		}'
}

# 生成 3: VLESS + XHTTP + TLS（Caddy 前置终止 TLS，Xray 仅监听 127.0.0.1）入站 JSON
# 参数: $1 tag $2 internal_port $3 uuid $4 domain $5 path $6 mode(默认 auto)
build_inbound_vless_xhttp_tls() {
	local tag="$1" port="$2" uuid="$3" domain="$4" path="$5" mode="${6:-auto}"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg uuid "$uuid" \
		--arg host "$domain" \
		--arg path "$path" \
		--arg mode "$mode" \
		'{
			inbounds: [{
				tag: $tag,
				listen: "127.0.0.1",
				port: $port,
				protocol: "vless",
				settings: {
					clients: [{
						id: $uuid,
						email: "default"
					}],
					decryption: "none"
				},
				streamSettings: {
					network: "xhttp",
					security: "none",
					xhttpSettings: {
						host: $host,
						path: $path,
						mode: $mode
					},
					sockopt: {
						# 入站仅监听 127.0.0.1 供本机 Caddy 反代，信任 X-Forwarded-For 以记录真实来源 IP 并避免 error.log 刷警告
						trustedXForwardedFor: ["X-Forwarded-For"]
					}
				},
				sniffing: {
					enabled: true,
					destOverride: ["http", "tls", "quic"],
					routeOnly: true
				}
			}]
		}'
}

# 生成 4: Hysteria2（Xray 原生 UDP/QUIC 入站）JSON
# 参数: $1 tag $2 port $3 password $4 cert_file $5 key_file $6 masq_url
build_inbound_hysteria2() {
	local tag="$1" port="$2" password="$3" cert_file="$4" key_file="$5" masq_url="${6:-$HY2_DEFAULT_MASQ_URL}"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg auth "$password" \
		--arg cert "$cert_file" \
		--arg key "$key_file" \
		--arg masq "$masq_url" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "hysteria",
				settings: {
					version: 2,
					clients: [{
						auth: $auth,
						email: "default"
					}]
				},
				streamSettings: {
					network: "hysteria",
					security: "tls",
					tlsSettings: {
						alpn: ["h3"],
						certificates: [{
							certificateFile: $cert,
							keyFile: $key
						}]
					},
					hysteriaSettings: {
						version: 2,
						masquerade: {
							type: "proxy",
							url: $masq,
							rewriteHost: true
						}
					}
				},
				sniffing: {
					enabled: true,
					destOverride: ["http", "tls", "quic"],
					routeOnly: true
				}
			}]
		}'
}

# 生成 5: Shadowsocks-2022 入站 JSON
# 参数: $1 tag $2 port $3 method $4 password
build_inbound_ss2022() {
	local tag="$1" port="$2" method="$3" password="$4"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg method "$method" \
		--arg password "$password" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "shadowsocks",
				settings: {
					method: $method,
					password: $password,
					network: "tcp,udp"
				}
			}]
		}'
}

# 生成 6: SOCKS5（强制用户名密码认证）入站 JSON
# 参数: $1 tag $2 port $3 user $4 pass $5 listen(空表示公网双栈，127.0.0.1 表示仅本机)
build_inbound_socks5() {
	local tag="$1" port="$2" user="$3" pass="$4" listen="${5:-}"
	if [[ -n "$listen" ]]; then
		jq -n \
			--arg tag "$tag" \
			--arg listen "$listen" \
			--argjson port "$port" \
			--arg user "$user" \
			--arg pass "$pass" \
			'{
				inbounds: [{
					tag: $tag,
					listen: $listen,
					port: $port,
					protocol: "socks",
					settings: {
						auth: "password",
						accounts: [{ user: $user, pass: $pass }],
						udp: true
					}
				}]
			}'
	else
		jq -n \
			--arg tag "$tag" \
			--argjson port "$port" \
			--arg user "$user" \
			--arg pass "$pass" \
			'{
				inbounds: [{
					tag: $tag,
					port: $port,
					protocol: "socks",
					settings: {
						auth: "password",
						accounts: [{ user: $user, pass: $pass }],
						udp: true
					}
				}]
			}'
	fi
}

# 生成 7: HTTP 代理（强制用户名密码认证）入站 JSON
# 参数: $1 tag $2 port $3 user $4 pass $5 listen(空表示公网双栈，127.0.0.1 表示仅本机)
build_inbound_http() {
	local tag="$1" port="$2" user="$3" pass="$4" listen="${5:-}"
	if [[ -n "$listen" ]]; then
		jq -n \
			--arg tag "$tag" \
			--arg listen "$listen" \
			--argjson port "$port" \
			--arg user "$user" \
			--arg pass "$pass" \
			'{
				inbounds: [{
					tag: $tag,
					listen: $listen,
					port: $port,
					protocol: "http",
					settings: {
						accounts: [{ user: $user, pass: $pass }]
					}
				}]
			}'
	else
		jq -n \
			--arg tag "$tag" \
			--argjson port "$port" \
			--arg user "$user" \
			--arg pass "$pass" \
			'{
				inbounds: [{
					tag: $tag,
					port: $port,
					protocol: "http",
					settings: {
						accounts: [{ user: $user, pass: $pass }]
					}
				}]
			}'
	fi
}

# 生成 8: VMess-TCP（AEAD 标准，老客户端兼容）入站 JSON
# 参数: $1 tag $2 port $3 uuid
build_inbound_vmess_tcp() {
	local tag="$1" port="$2" uuid="$3"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg uuid "$uuid" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "vmess",
				settings: {
					clients: [{ id: $uuid, email: "default" }]
				},
				streamSettings: {
					network: "raw"
				}
			}]
		}'
}

# 生成 9: Dokodemo-door（端口转发）入站 JSON
# 参数: $1 tag $2 port $3 target_addr $4 target_port $5 network(默认 tcp,udp)
build_inbound_dokodemo() {
	local tag="$1" port="$2" target_addr="$3" target_port="$4" network="${5:-tcp,udp}"
	jq -n \
		--arg tag "$tag" \
		--argjson port "$port" \
		--arg addr "$target_addr" \
		--argjson tport "$target_port" \
		--arg net "$network" \
		'{
			inbounds: [{
				tag: $tag,
				port: $port,
				protocol: "dokodemo-door",
				settings: {
					address: $addr,
					port: $tport,
					network: $net
				}
			}]
		}'
}

# 为指定加密算法生成符合长度要求的 Shadowsocks-2022 Base64 密钥
# 参数: $1 算法名
gen_ss2022_password() {
	case "$1" in
	2022-blake3-aes-128-gcm) gen_random_b64 16 ;;
	2022-blake3-aes-256-gcm | 2022-blake3-chacha20-poly1305) gen_random_b64 32 ;;
	*) gen_random_b64 16 ;;
	esac
}
