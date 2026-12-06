#!/bin/sh
# Periodic watchdog executed every 2 minutes to ensure xray/hysteria,
# multi-relay listeners, port-hop rules, and /etc/hosts IPv4 cache stay healthy.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

detect_os
detect_resources
load_env

[ -f /etc/sysctl.d/99-bbr.conf ] && sysctl -q -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || true
refresh_hosts_cache || true

if [ "${XRAY_ENABLE:-1}" = "1" ]; then
	xray_needs_restart=0
	if ! svc_is_active xray || ! port_is_listening tcp "$VLESS_LISTEN_PORT"; then
		xray_needs_restart=1
	else
		for entry in $(iter_relays); do
			IFS='|' read -r _rn rproto _rpub rlport _rt <<EOF
$entry
EOF
			rnet="tcp"
			[ "$rproto" = "hy2" ] && rnet="udp"
			if ! port_is_listening "$rnet" "$rlport"; then
				xray_needs_restart=1
				break
			fi
		done
	fi
	if [ "$xray_needs_restart" -eq 1 ]; then
		svc_restart xray >/dev/null 2>&1 || svc_enable_and_restart xray >/dev/null 2>&1 || true
	fi
fi

reconcile_all_port_hops >/dev/null 2>&1 || true

if [ "${HYSTERIA_ENABLE:-0}" = "1" ]; then
	if ! svc_is_active hysteria; then
		svc_restart hysteria >/dev/null 2>&1 || svc_enable_and_restart hysteria >/dev/null 2>&1 || true
	elif ! port_is_listening udp "$HYSTERIA_LISTEN_PORT"; then
		if [ "${HYSTERIA_TLS_MODE}" = "self-signed" ] || [ -n "$(find /etc/hysteria/acme -name '*.crt' 2>/dev/null | head -n 1)" ]; then
			svc_restart hysteria >/dev/null 2>&1 || svc_enable_and_restart hysteria >/dev/null 2>&1 || true
		fi
	fi
fi

if [ "$INIT_SYSTEM" = "openrc" ]; then
	for lf in /var/log/xray.log /var/log/hysteria.log; do
		if [ -f "$lf" ] && [ "$(wc -c < "$lf" 2>/dev/null || echo 0)" -gt 1048576 ]; then
			: > "$lf"
		fi
	done
fi
