#!/bin/sh
# Network tuning, DNS hygiene, /etc/hosts pinning, iptables UDP hop rules, and firewall helpers.

ensure_clean_resolv_conf() {
	[ -w /etc ] || return 0
	gw_ip="$(ip route show default 2>/dev/null | awk '{print $3; exit}' || true)"
	rm -f /etc/resolv.conf
	{
		echo "nameserver 1.1.1.1"
		echo "nameserver 8.8.8.8"
		if [ -f /run/systemd/resolve/resolv.conf ]; then
			awk '/^nameserver/ && !/127\./ {print $0}' /run/systemd/resolve/resolv.conf 2>/dev/null || true
		fi
		case "$gw_ip" in
			10.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|192.168.*)
				echo "nameserver $gw_ip"
				;;
		esac
		echo "options timeout:2 attempts:2"
	} | awk '!seen[$0]++' > /etc/resolv.conf
}

tune_os() {
	detect_os
	detect_resources

	if [ "$MEM_MB" -le 320 ]; then
		tcp_buf_max="4194304"; tcp_buf_default="131072"
	elif [ "$MEM_MB" -le 768 ]; then
		tcp_buf_max="8388608"; tcp_buf_default="262144"
	else
		tcp_buf_max="16777216"; tcp_buf_default="524288"
	fi

	mkdir -p /etc/sysctl.d
	rm -f /etc/sysctl.d/99-surge.conf /etc/sysctl.d/99-surge-tcp.conf 2>/dev/null || true
	: > /etc/sysctl.d/99-bbr.conf
	while IFS='=' read -r k v; do
		[ -n "$k" ] || continue
		proc_path="/proc/sys/$(printf '%s' "$k" | tr '.' '/')"
		[ -e "$proc_path" ] || continue
		if sys_out="$(sysctl -w "${k}=${v}" 2>&1)" && ! printf '%s' "$sys_out" | grep -qiE 'error|cannot|denied|permitted|invalid|read-only|unknown'; then
			printf '%s=%s\n' "$k" "$v" >> /etc/sysctl.d/99-bbr.conf
		fi
	done <<EOF
net.ipv4.tcp_congestion_control=bbr
net.core.default_qdisc=fq
net.ipv4.tcp_fastopen=3
net.core.rmem_default=${tcp_buf_default}
net.core.wmem_default=${tcp_buf_default}
net.core.rmem_max=${tcp_buf_max}
net.core.wmem_max=${tcp_buf_max}
net.ipv4.tcp_rmem=4096 87380 ${tcp_buf_max}
net.ipv4.tcp_wmem=4096 65536 ${tcp_buf_max}
net.ipv4.tcp_moderate_rcvbuf=1
net.ipv4.tcp_window_scaling=1
net.ipv4.tcp_adv_win_scale=1
net.ipv4.tcp_sack=1
net.ipv4.tcp_dsack=1
net.ipv4.tcp_timestamps=1
net.ipv4.tcp_rfc1337=0
net.ipv4.tcp_synack_retries=2
net.ipv4.tcp_syn_retries=3
net.ipv4.conf.all.rp_filter=1
net.ipv4.conf.default.rp_filter=1
net.ipv4.tcp_ecn=0
net.ipv4.tcp_notsent_lowat=32768
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=10
net.ipv4.tcp_orphan_retries=2
net.ipv4.tcp_retries2=8
net.ipv4.tcp_keepalive_time=30
net.ipv4.tcp_keepalive_intvl=10
net.ipv4.tcp_keepalive_probes=3
net.ipv4.tcp_max_syn_backlog=8192
net.ipv4.ip_local_port_range=32768 60999
net.ipv4.udp_rmem_min=16384
net.ipv4.udp_wmem_min=16384
net.core.netdev_max_backlog=10000
net.core.somaxconn=4096
EOF

	if [ "$INIT_SYSTEM" = "systemd" ]; then
		if [ "${MEM_MB:-1024}" -le 512 ]; then
			for unit in systemd-resolved polkit systemd-logind; do
				systemctl stop "$unit" 2>/dev/null || true
				systemctl disable "$unit" 2>/dev/null || true
				systemctl mask "$unit" 2>/dev/null || true
			done
			if [ -f /etc/pam.d/common-session ]; then
				sed -i 's/^session[[:space:]]\+optional[[:space:]]\+pam_systemd\.so/# &/' /etc/pam.d/common-session 2>/dev/null || true
			fi
			systemctl stop user@0.service 2>/dev/null || true
			ensure_clean_resolv_conf
		fi
		mkdir -p /etc/systemd/journald.conf.d
		cat > /etc/systemd/journald.conf.d/99-surge.conf <<'EOF'
[Journal]
SystemMaxUse=16M
RuntimeMaxUse=8M
MaxFileSec=3day
EOF
		systemctl restart systemd-journald >/dev/null 2>&1 || true
		journalctl --vacuum-size=4M >/dev/null 2>&1 || true
	elif [ "$INIT_SYSTEM" = "openrc" ]; then
		rc-update add sysctl boot >/dev/null 2>&1 || true
		rc-update add crond default >/dev/null 2>&1 || true
		rc-service crond start >/dev/null 2>&1 || true
	fi
}

validate_port_hop_spec() {
	spec="${1:-}"
	[ -n "$spec" ] || return 0
	for item in $(printf '%s' "$spec" | tr ',' ' '); do
		case "$item" in
			''|*[!0-9-]*|-*|*-|*-*-*) die "invalid port-hop entry '${item}' (expected N or N-M)" ;;
		esac
		hp_lo="${item%%-*}"
		hp_hi="${item##*-}"
		if [ "$hp_lo" -lt 1 ] || [ "$hp_hi" -gt 65535 ] || [ "$hp_lo" -gt "$hp_hi" ]; then
			die "invalid port-hop range '${item}' (must satisfy 1 <= start <= end <= 65535)"
		fi
	done
}

compute_client_ports() {
	pub_port="${1:-}"
	hop_spec="${2:-}"
	[ -n "$hop_spec" ] || { printf ''; return 0; }
	is_in_range=0
	for item in $(printf '%s' "$hop_spec" | tr ',' ' '); do
		case "$item" in
			*-*)
				[ "$pub_port" -ge "${item%%-*}" ] && [ "$pub_port" -le "${item##*-}" ] && is_in_range=1 && break
				;;
			*)
				[ "$pub_port" -eq "$item" ] && is_in_range=1 && break
				;;
		esac
	done
	if [ "$is_in_range" -eq 1 ]; then
		printf '%s' "$hop_spec"
	else
		printf '%s,%s' "$pub_port" "$hop_spec"
	fi
}

clear_udp_port_hop() {
	c_tag="$1"
	for ipt in iptables ip6tables; do
		command -v "$ipt" >/dev/null 2>&1 || continue
		"$ipt" -t nat -S PREROUTING 2>/dev/null | grep -- "$c_tag" | while IFS= read -r rule; do
			del_rule="$(printf '%s' "$rule" | sed 's/^-A /-D /')"
			# shellcheck disable=SC2086
			"$ipt" -t nat $del_rule >/dev/null 2>&1 || true
		done
	done
}

udp_port_hop_active() {
	hop_spec="$1"; lport="$2"; c_tag="$3"
	[ -n "$hop_spec" ] || return 0
	command -v iptables >/dev/null 2>&1 || return 1
	want_cnt=0
	for item in $(printf '%s' "$hop_spec" | tr ',' ' '); do
		[ -n "$item" ] || continue
		dport_spec="$(printf '%s' "$item" | tr '-' ':')"
		iptables -t nat -C PREROUTING -p udp -m addrtype --dst-type LOCAL -m udp --dport "$dport_spec" \
			-m comment --comment "$c_tag" -j REDIRECT --to-ports "$lport" 2>/dev/null || return 1
		want_cnt=$((want_cnt + 1))
	done
	have_cnt="$(iptables -t nat -S PREROUTING 2>/dev/null | grep -c -- "$c_tag" || true)"
	[ "$have_cnt" -eq "$want_cnt" ]
}

reconcile_udp_port_hop() {
	hop_spec="$1"; lport="$2"; c_tag="$3"
	if [ -z "$hop_spec" ]; then
		clear_udp_port_hop "$c_tag"
		return 0
	fi
	if ! command -v iptables >/dev/null 2>&1; then
		warn "iptables missing; port hopping (${c_tag}) disabled"
		return 1
	fi
	if udp_port_hop_active "$hop_spec" "$lport" "$c_tag"; then
		return 0
	fi
	clear_udp_port_hop "$c_tag"
	for item in $(printf '%s' "$hop_spec" | tr ',' ' '); do
		[ -n "$item" ] || continue
		dport_spec="$(printf '%s' "$item" | tr '-' ':')"
		if ! iptables -t nat -A PREROUTING -p udp -m addrtype --dst-type LOCAL -m udp --dport "$dport_spec" \
			-m comment --comment "$c_tag" -j REDIRECT --to-ports "$lport" 2>/dev/null; then
			warn "failed to install ${c_tag} rule for udp ${dport_spec}"
			return 1
		fi
		if command -v ip6tables >/dev/null 2>&1; then
			ip6tables -t nat -A PREROUTING -p udp -m addrtype --dst-type LOCAL -m udp --dport "$dport_spec" \
				-m comment --comment "$c_tag" -j REDIRECT --to-ports "$lport" >/dev/null 2>&1 || true
		fi
	done
	log "port hop (${c_tag}) active: udp ${hop_spec} -> :${lport}"
}

reconcile_all_port_hops() {
	if [ "${HYSTERIA_ENABLE:-0}" = "1" ] && [ -n "${HYSTERIA_HOP_PORTS:-}" ]; then
		reconcile_udp_port_hop "${HYSTERIA_HOP_PORTS}" "${HYSTERIA_LISTEN_PORT}" "surge-hy2-hop" || true
	else
		clear_udp_port_hop "surge-hy2-hop"
	fi

	active_relay_tags=""
	for entry in $(iter_relays); do
		IFS='|' read -r _rname rproto rpub rlport _rtarget <<EOF
$entry
EOF
		[ "$rproto" = "hy2" ] || continue
		case "$rpub" in
			*/*)
				rhop="${rpub#*/}"
				rtag="surge-relay-hop-${rlport}"
				active_relay_tags="${active_relay_tags} ${rtag} "
				reconcile_udp_port_hop "$rhop" "$rlport" "$rtag" || true
				;;
		esac
	done
	if command -v iptables >/dev/null 2>&1; then
		for cur_tag in $(iptables -t nat -S PREROUTING 2>/dev/null | grep -oE 'surge-relay-hop(-[0-9]+)?' | sort -u || true); do
			case "$active_relay_tags" in
				*" ${cur_tag} "*) ;;
				*) clear_udp_port_hop "$cur_tag" ;;
			esac
		done
	fi
}

clear_all_port_hops() {
	clear_udp_port_hop "surge-hy2-hop"
	clear_udp_port_hop "surge-relay-hop"
}

resolve_ipv4_dns() {
	host="$1"
	case "$host" in
		''|*[!0-9.]*) ;;
		*) printf '%s' "$host"; return 0 ;;
	esac
	ip=""
	if command -v dig >/dev/null 2>&1; then
		ip="$(dig +short +time=2 +tries=1 @1.1.1.1 A "$host" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
	fi
	if [ -z "$ip" ] && command -v nslookup >/dev/null 2>&1; then
		ip="$(nslookup -type=a "$host" 1.1.1.1 2>/dev/null | awk '/^Address:[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $2; exit}' || true)"
	fi
	if [ -z "$ip" ] && command -v getent >/dev/null 2>&1; then
		ip="$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
	fi
	printf '%s' "$ip"
}

refresh_hosts_cache() {
	[ -w /etc/hosts ] || return 0
	hosts_to_pin=""
	[ "${XRAY_ENABLE:-1}" = "1" ] && hosts_to_pin="${REALITY_DEST%:*}"

	for entry in $(iter_relays); do
		IFS='|' read -r _rn _rp _rpub _rlp rtarget <<EOF
$entry
EOF
		thost="${rtarget%:*}"
		if [ -n "$thost" ]; then
			case " $hosts_to_pin " in
				*" $thost "*) ;;
				*) hosts_to_pin="${hosts_to_pin:+$hosts_to_pin }${thost}" ;;
			esac
		fi
	done

	[ -n "$hosts_to_pin" ] || return 0
	entries=""
	for h in $hosts_to_pin; do
		hip="$(resolve_ipv4_dns "$h")"
		if [ -n "$hip" ]; then
			entries="${entries:+${entries}
}${hip} ${h}"
		fi
	done
	[ -n "$entries" ] || return 0

	want_block="# BEGIN SURGE HOSTS
${entries}
# END SURGE HOSTS"
	cur_block="$(awk '/^# BEGIN SURGE HOSTS$/{flag=1} flag{print} /^# END SURGE HOSTS$/{flag=0}' /etc/hosts 2>/dev/null || true)"
	[ "$cur_block" != "$want_block" ] || return 0

	tmp_hosts="$(mktemp)"
	awk '/^# BEGIN SURGE HOSTS$/{skip=1; next} /^# END SURGE HOSTS$/{skip=0; next} !skip{print}' /etc/hosts > "$tmp_hosts"
	printf '%s\n' "$want_block" >> "$tmp_hosts"
	cat "$tmp_hosts" > /etc/hosts
	rm -f "$tmp_hosts"
}

configure_firewall() {
	command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active" || return 0
	if [ "${XRAY_ENABLE:-1}" = "1" ]; then
		ufw allow "${VLESS_LISTEN_PORT}/tcp" comment "surge vless (${NODE_NAME})" >/dev/null 2>&1 || true
		for entry in $(iter_relays); do
			IFS='|' read -r rname rproto rpub rlport _rt <<EOF
$entry
EOF
			if [ "$rproto" = "vless" ]; then
				ufw allow "${rlport}/tcp" comment "surge relay ${rname}" >/dev/null 2>&1 || true
			else
				ufw allow "${rlport}/udp" comment "surge relay ${rname}" >/dev/null 2>&1 || true
				case "$rpub" in
					*/*)
						for item in $(printf '%s' "${rpub#*/}" | tr ',' ' '); do
							ufw allow "$(printf '%s' "$item" | tr '-' ':')/udp" comment "surge relay hop ${rname}" >/dev/null 2>&1 || true
						done
						;;
				esac
			fi
		done
	fi
	if [ "${HYSTERIA_ENABLE:-0}" = "1" ]; then
		ufw allow "${HYSTERIA_LISTEN_PORT}/udp" comment "surge hysteria2 (${NODE_NAME})" >/dev/null 2>&1 || true
		for item in $(printf '%s' "${HYSTERIA_HOP_PORTS:-}" | tr ',' ' '); do
			[ -n "$item" ] && ufw allow "$(printf '%s' "$item" | tr '-' ':')/udp" comment "surge hysteria2 hop (${NODE_NAME})" >/dev/null 2>&1 || true
		done
	fi
	log "ensured ufw rules for surge (${NODE_NAME})"
}
