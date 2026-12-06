#!/bin/sh
# Reconcile desired state: pull git changes (unless SURGE_SKIP_GIT_PULL=1),
# render configs, install/enable systemd or OpenRC units, and start/restart services.
# Usage: ./scripts/deploy.sh [node_name]

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

require_root
detect_os
detect_resources
load_env "${1:-}"

log "=== surge deploy: node=${NODE_NAME} (${NODE_HOST}) os=${OS_ID} init=${INIT_SYSTEM} ==="

if [ "${SURGE_SKIP_GIT_PULL:-0}" != "1" ] && [ -d "${SURGE_ROOT}/.git" ] && command -v git >/dev/null 2>&1; then
	old_head="$(git -C "$SURGE_ROOT" rev-parse HEAD 2>/dev/null || true)"
	git -C "$SURGE_ROOT" pull --ff-only 2>/dev/null || true
	new_head="$(git -C "$SURGE_ROOT" rev-parse HEAD 2>/dev/null || true)"
	if [ "$old_head" != "$new_head" ] && [ -z "${SURGE_REEXEC:-}" ]; then
		log "repository updated (${old_head%"${old_head#???????}"} -> ${new_head%"${new_head#???????}"}), re-executing deploy"
		SURGE_REEXEC=1 exec "$0" "$@"
	fi
	load_env "${1:-}"
fi

install_base_packages
tune_os
cleanup_legacy_services
[ "${XRAY_ENABLE:-1}" = "1" ] && install_xray
[ "${HYSTERIA_ENABLE:-0}" = "1" ] && install_hysteria
ensure_secrets
persist_cli_overrides
load_env "${1:-}"

if [ "${XRAY_ENABLE:-1}" = "1" ]; then
	mkdir -p /etc/xray
	render_template "${SURGE_ROOT}/services/xray/config.json.template" /etc/xray/config.json
	chmod 0600 /etc/xray/config.json
	/usr/local/bin/xray run -test -config /etc/xray/config.json >/dev/null

	if [ "$INIT_SYSTEM" = "systemd" ]; then
		render_template "${SURGE_ROOT}/services/systemd/xray.service.template" /etc/systemd/system/xray.service
	else
		render_template "${SURGE_ROOT}/services/openrc/xray.initd.template" /etc/init.d/xray
	fi
	svc_enable_and_restart xray
	log "xray enabled on TCP :${VLESS_LISTEN_PORT} (public ${NODE_HOST}:${PUBLIC_VLESS_PORT}, buf=${XRAY_BUFFER_SIZE}KB)"
	for entry in $(iter_relays); do
		IFS='|' read -r rname rproto rpub rlport rtarget <<EOF
$entry
EOF
		log "xray relay ${rname} (${rproto}) :${rlport} (public ${rpub}) -> ${rtarget}"
	done
else
	svc_disable_and_stop xray
fi

reconcile_all_port_hops || warn "port hopping reconciliation reported a non-fatal warning"

if [ "${HYSTERIA_ENABLE:-0}" = "1" ]; then
	install_hysteria
	render_hysteria_config
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		render_template "${SURGE_ROOT}/services/systemd/hysteria.service.template" /etc/systemd/system/hysteria.service
	else
		render_template "${SURGE_ROOT}/services/openrc/hysteria.initd.template" /etc/init.d/hysteria
	fi
	svc_enable_and_restart hysteria
	wait_i=0
	while [ "$wait_i" -lt 45 ] && ! port_is_listening udp "$HYSTERIA_LISTEN_PORT"; do
		sleep 2
		wait_i=$((wait_i + 1))
	done
	if port_is_listening udp "$HYSTERIA_LISTEN_PORT"; then
		log "hysteria enabled on UDP :${HYSTERIA_LISTEN_PORT} (public ${NODE_HOST}:${HYSTERIA_CLIENT_PORTS:-$PUBLIC_HYSTERIA_PORT}, tls=${HYSTERIA_TLS_MODE})"
	else
		warn "hysteria failed to bind UDP :${HYSTERIA_LISTEN_PORT} after 90s"
		[ "$INIT_SYSTEM" = "systemd" ] && journalctl -u hysteria -n 15 --no-pager 2>/dev/null || tail -n 15 /var/log/hysteria.log 2>/dev/null || true
	fi
else
	svc_disable_and_stop hysteria
fi

refresh_hosts_cache
configure_firewall
install_boot_service
install_watchdog

log "=== deploy complete ==="
"${SCRIPT_DIR}/status.sh"
