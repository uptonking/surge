#!/bin/sh
# Binary installers, multi-relay validation/rendering, and Xray/Hysteria2 config builders.

install_base_packages() {
	detect_os
	need_iptables=""
	if { [ "${HYSTERIA_ENABLE:-0}" = "1" ] && [ -n "${HYSTERIA_HOP_PORTS:-}" ]; } || printf '%s' "${RELAYS:-}" | grep -q '/'; then
		need_iptables="iptables:iptables"
	fi
	case "$OS_ID" in
		debian|ubuntu)
			missing=""
			for pkg_cmd in "curl:curl" "unzip:unzip" "openssl:openssl" "ca-certificates:update-ca-certificates" "iproute2:ss" $need_iptables; do
				pkg="${pkg_cmd%%:*}"; cmd="${pkg_cmd#*:}"
				command -v "$cmd" >/dev/null 2>&1 || missing="${missing} ${pkg}"
			done
			if [ -n "$missing" ]; then
				log "installing Debian/Ubuntu packages:${missing}"
				export DEBIAN_FRONTEND=noninteractive
				apt-get update -qq
				# shellcheck disable=SC2086
				apt-get install -y -qq --no-install-recommends $missing
			fi
			apt-get clean >/dev/null 2>&1 || true
			rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb 2>/dev/null || true
			;;
		alpine)
			missing=""
			for pkg_cmd in "curl:curl" "unzip:unzip" "openssl:openssl" "ca-certificates:update-ca-certificates" "iproute2-ss:ss" $need_iptables; do
				pkg="${pkg_cmd%%:*}"; cmd="${pkg_cmd#*:}"
				command -v "$cmd" >/dev/null 2>&1 || missing="${missing} ${pkg}"
			done
			if [ -n "$missing" ]; then
				log "installing Alpine packages:${missing}"
				# shellcheck disable=SC2086
				apk add --no-cache $missing
			fi
			rm -rf /var/cache/apk/* 2>/dev/null || true
			;;
		*) die "unsupported OS_ID: ${OS_ID}" ;;
	esac
}

install_xray() {
	[ "${XRAY_ENABLE:-1}" = "1" ] || return 0
	want_ver="${XRAY_VERSION#v}"
	if [ -x /usr/local/bin/xray ]; then
		cur_ver="$(/usr/local/bin/xray version 2>/dev/null | awk 'NR==1 {print $2}' || true)"
		[ "$cur_ver" = "$want_ver" ] && { log "xray v${want_ver} already installed"; return 0; }
	fi
	log "downloading xray ${XRAY_VERSION} (linux-${XRAY_ARCH}) ..."
	tmp_dir="$(mktemp -d)"
	url="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-linux-${XRAY_ARCH}.zip"
	download_verified "$url" "${tmp_dir}/xray.zip" "${url}.dgst" dgst "Xray-linux-${XRAY_ARCH}.zip"
	unzip -q -o "${tmp_dir}/xray.zip" xray -d "$tmp_dir"
	install -m 0755 "${tmp_dir}/xray" /usr/local/bin/xray
	rm -rf "$tmp_dir" /usr/local/share/xray 2>/dev/null || true
	log "installed $(/usr/local/bin/xray version | head -n 1)"
}

install_hysteria() {
	[ "${HYSTERIA_ENABLE:-0}" = "1" ] || return 0
	want_ver="v${HYSTERIA_VERSION#v}"
	if [ -x /usr/local/bin/hysteria ]; then
		cur_ver="$(/usr/local/bin/hysteria version 2>/dev/null | awk '/^Version:/ {print $2}' || true)"
		[ "$cur_ver" = "$want_ver" ] && { log "hysteria ${want_ver} already installed"; return 0; }
	fi
	log "downloading hysteria ${want_ver} (linux-${HYSTERIA_ARCH}) ..."
	tmp_dir="$(mktemp -d)"
	url="https://github.com/apernet/hysteria/releases/download/app%2F${want_ver}/hysteria-linux-${HYSTERIA_ARCH}"
	download_verified "$url" "${tmp_dir}/hysteria" \
		"https://github.com/apernet/hysteria/releases/download/app%2F${want_ver}/hashes.txt" hashes "hysteria-linux-${HYSTERIA_ARCH}"
	install -m 0755 "${tmp_dir}/hysteria" /usr/local/bin/hysteria
	rm -rf "$tmp_dir"
	log "installed hysteria $(/usr/local/bin/hysteria version 2>/dev/null | awk '/^Version:/ {print $2}')"
}

validate_relays() {
	for entry in $(iter_relays); do
		IFS='|' read -r rname rproto rpub rlport rtarget extra <<EOF
$entry
EOF
		[ -z "$extra" ] || die "invalid RELAYS entry '${entry}': unexpected extra field"
		[ -n "$rname" ] && [ -n "$rproto" ] && [ -n "$rpub" ] && [ -n "$rlport" ] && [ -n "$rtarget" ] || \
			die "invalid RELAYS entry '${entry}' (expected name|proto|public_port[/hop]|listen_port|@bayvergeX|host:port)"
		case "$rproto" in
			vless|hy2) ;;
			*) die "invalid relay proto '${rproto}' in '${entry}' (expected vless or hy2)" ;;
		esac
		case "$rlport" in
			''|*[!0-9]*) die "invalid relay listen_port '${rlport}' in '${entry}'" ;;
		esac
		[ "$rlport" -ge 1 ] && [ "$rlport" -le 65535 ] || die "out-of-range listen_port '${rlport}'"
		case "$rpub" in
			*/*) validate_port_hop_spec "${rpub#*/}" ;;
		esac
		case "$rtarget" in
			*:*)
				thost="${rtarget%:*}"
				tport="${rtarget##*:}"
				[ -n "$thost" ] || die "empty target host in '${entry}'"
				case "$tport" in ''|*[!0-9]*) die "invalid target port in '${entry}'" ;; esac
				;;
			*) die "invalid target '${rtarget}' in '${entry}' (expected @alias or host:port)" ;;
		esac
	done
}

# shellcheck disable=SC2089,SC2090
compute_xray_json_vars() {
	if ping6 -c 1 -w 1 2001:4860:4860::8888 >/dev/null 2>&1; then
		BLOCKED_IPS_JSON='["10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16","::1/128","fc00::/7","fe80::/10"]'
	else
		BLOCKED_IPS_JSON='["10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16","::1/128","fc00::/7","fe80::/10","::/0"]'
	fi

	BLOCKED_UDP_RULE=''
	[ "${UDP_DISABLE:-0}" = "1" ] && BLOCKED_UDP_RULE='{"type": "field", "network": "udp", "outboundTag": "blocked"},'

	RELAY_INBOUNDS_JSON=""
	RELAY_ROUTING_RULES_JSON=""
	r_idx=0
	r_tags=""
	for entry in $(iter_relays); do
		IFS='|' read -r _rname rproto _rpub rlport rtarget <<EOF
$entry
EOF
		thost="${rtarget%:*}"
		tport="${rtarget##*:}"
		rtag="in-relay-${r_idx}"
		r_tags="${r_tags:+${r_tags},}\"${rtag}\""
		if [ "$rproto" = "hy2" ]; then
			RELAY_INBOUNDS_JSON="${RELAY_INBOUNDS_JSON},{\"tag\":\"${rtag}\",\"listen\":\"0.0.0.0\",\"port\":${rlport},\"protocol\":\"dokodemo-door\",\"settings\":{\"address\":\"${thost}\",\"port\":${tport},\"network\":\"udp\"}}"
		else
			RELAY_INBOUNDS_JSON="${RELAY_INBOUNDS_JSON},{\"tag\":\"${rtag}\",\"listen\":\"0.0.0.0\",\"port\":${rlport},\"protocol\":\"dokodemo-door\",\"settings\":{\"address\":\"${thost}\",\"port\":${tport},\"network\":\"tcp\"},\"streamSettings\":{\"sockopt\":{\"tcpFastOpen\":true,\"tcpNoDelay\":true,\"tcpCongestion\":\"bbr\",\"tcpKeepAliveIdle\":${TCP_KEEPALIVE_IDLE},\"tcpKeepAliveInterval\":${TCP_KEEPALIVE_INTERVAL}}}}"
		fi
		r_idx=$((r_idx + 1))
	done
	if [ -n "$r_tags" ]; then
		RELAY_ROUTING_RULES_JSON="{\"type\":\"field\",\"inboundTag\":[${r_tags}],\"outboundTag\":\"direct\"},"
	fi
	export BLOCKED_IPS_JSON BLOCKED_UDP_RULE RELAY_INBOUNDS_JSON RELAY_ROUTING_RULES_JSON
}

escape_sed() {
	printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}

render_template() {
	src="$1"; dst="$2"
	mkdir -p "$(dirname "$dst")"
	sed \
		-e "s|\${SURGE_ROOT}|$(escape_sed "${SURGE_ROOT}")|g" \
		-e "s|\${VLESS_LISTEN_PORT}|$(escape_sed "${VLESS_LISTEN_PORT}")|g" \
		-e "s|\${VLESS_UUID}|$(escape_sed "${VLESS_UUID:-}")|g" \
		-e "s|\${VLESS_EMAIL}|$(escape_sed "${VLESS_EMAIL}")|g" \
		-e "s|\${XRAY_BUFFER_SIZE}|$(escape_sed "${XRAY_BUFFER_SIZE:-1024}")|g" \
		-e "s|\${REALITY_DEST}|$(escape_sed "${REALITY_DEST}")|g" \
		-e "s|\${REALITY_SNI}|$(escape_sed "${REALITY_SNI}")|g" \
		-e "s|\${REALITY_SERVER_NAMES_JSON}|$(escape_sed "${REALITY_SERVER_NAMES_JSON}")|g" \
		-e "s|\${REALITY_PRIVATE_KEY}|$(escape_sed "${REALITY_PRIVATE_KEY:-}")|g" \
		-e "s|\${REALITY_PUBLIC_KEY}|$(escape_sed "${REALITY_PUBLIC_KEY:-}")|g" \
		-e "s|\${REALITY_MIN_CLIENT_VER}|$(escape_sed "${REALITY_MIN_CLIENT_VER}")|g" \
		-e "s|\${REALITY_MAX_TIME_DIFF}|$(escape_sed "${REALITY_MAX_TIME_DIFF}")|g" \
		-e "s|\${REALITY_SHORT_IDS_JSON}|$(escape_sed "${REALITY_SHORT_IDS_JSON}")|g" \
		-e "s|\${BLOCKED_IPS_JSON}|$(escape_sed "${BLOCKED_IPS_JSON}")|g" \
		-e "s|\${BLOCKED_UDP_RULE}|$(escape_sed "${BLOCKED_UDP_RULE:-}")|g" \
		-e "s|\${TCP_KEEPALIVE_IDLE}|$(escape_sed "${TCP_KEEPALIVE_IDLE}")|g" \
		-e "s|\${TCP_KEEPALIVE_INTERVAL}|$(escape_sed "${TCP_KEEPALIVE_INTERVAL}")|g" \
		-e "s|\${RELAY_INBOUNDS_JSON}|$(escape_sed "${RELAY_INBOUNDS_JSON:-}")|g" \
		-e "s|\${RELAY_ROUTING_RULES_JSON}|$(escape_sed "${RELAY_ROUTING_RULES_JSON:-}")|g" \
		-e "s|\${GOGC}|$(escape_sed "${GOGC}")|g" \
		-e "s|\${GOMAXPROCS}|$(escape_sed "${GOMAXPROCS}")|g" \
		-e "s|\${XRAY_GOMEMLIMIT}|$(escape_sed "${XRAY_GOMEMLIMIT}")|g" \
		-e "s|\${HYSTERIA_GOMEMLIMIT}|$(escape_sed "${HYSTERIA_GOMEMLIMIT}")|g" \
		"$src" > "$dst"
}

render_hysteria_config() {
	mkdir -p /etc/hysteria
	chmod 0700 /etc/hysteria
	if [ -n "${HYSTERIA_CF_DNS_TOKEN:-}" ]; then
		mkdir -p /etc/hysteria/acme
		chmod 0700 /etc/hysteria/acme
		cat > /etc/hysteria/config.yaml <<EOF
listen: :${HYSTERIA_LISTEN_PORT}

acme:
  domains:
    - ${HYSTERIA_SNI}
  email: ${HYSTERIA_ACME_EMAIL}
  type: dns
  dns:
    name: cloudflare
    config:
      cloudflare_api_token: ${HYSTERIA_CF_DNS_TOKEN}
  dir: /etc/hysteria/acme
EOF
	else
		if [ ! -s /etc/hysteria/cert.pem ] || [ ! -s /etc/hysteria/key.pem ]; then
			log "generating self-signed ECDSA P-256 certificate for ${HYSTERIA_SNI}"
			openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
				-days 3650 -subj "/CN=${HYSTERIA_SNI}" -addext "subjectAltName=DNS:${HYSTERIA_SNI}" \
				-keyout /etc/hysteria/key.pem -out /etc/hysteria/cert.pem >/dev/null 2>&1
			chmod 0600 /etc/hysteria/key.pem /etc/hysteria/cert.pem
		fi
		cat > /etc/hysteria/config.yaml <<EOF
listen: :${HYSTERIA_LISTEN_PORT}

tls:
  cert: /etc/hysteria/cert.pem
  key: /etc/hysteria/key.pem
EOF
	fi

	cat >> /etc/hysteria/config.yaml <<EOF

congestion:
  type: bbr
  bbrProfile: standard

ignoreClientBandwidth: true

quic:
  initStreamReceiveWindow: ${HYSTERIA_INIT_STREAM_WIN}
  maxStreamReceiveWindow: ${HYSTERIA_MAX_STREAM_WIN}
  initConnReceiveWindow: ${HYSTERIA_INIT_CONN_WIN}
  maxConnReceiveWindow: ${HYSTERIA_MAX_CONN_WIN}
  maxIdleTimeout: 60s
  maxIncomingStreams: ${HYSTERIA_MAX_STREAMS}
  disablePathMTUDiscovery: true

auth:
  type: password
  password: "${HYSTERIA_PASSWORD}"
EOF
	if [ "${HYSTERIA_OBFS:-}" = "salamander" ] && [ -n "${HYSTERIA_OBFS_PASSWORD:-}" ]; then
		cat >> /etc/hysteria/config.yaml <<EOF

obfs:
  type: salamander
  salamander:
    password: "${HYSTERIA_OBFS_PASSWORD}"
EOF
	fi
	cat >> /etc/hysteria/config.yaml <<EOF

resolver:
  type: udp
  udp:
    addr: 1.1.1.1:53
    timeout: 4s

masquerade:
  type: proxy
  proxy:
    url: ${HYSTERIA_MASQUERADE_URL}
    rewriteHost: true

acl:
  inline:
    - reject(10.0.0.0/8)
    - reject(100.64.0.0/10)
    - reject(127.0.0.0/8)
    - reject(169.254.0.0/16)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(::1/128)
    - reject(fc00::/7)
    - reject(fe80::/10)

outbounds:
  - name: default
    type: direct
    direct:
      mode: 4
      fastOpen: true
EOF
	chmod 0600 /etc/hysteria/config.yaml
}
