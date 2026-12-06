#!/bin/sh
# Init-system abstraction (systemd / OpenRC), legacy cleanup, boot hooks, watchdog, and socket checks.

cleanup_legacy_services() {
	rm -f "${SURGE_ROOT}/.env.migrated.bak" 2>/dev/null || true

	if [ "$INIT_SYSTEM" = "openrc" ] && [ -f /etc/init.d/gost ]; then
		rc-service gost stop >/dev/null 2>&1 || true
		rc-update del gost default >/dev/null 2>&1 || true
		rm -f /etc/init.d/gost /var/log/gost.log
	elif [ "$INIT_SYSTEM" = "systemd" ] && [ -f /etc/systemd/system/gost.service ]; then
		systemctl disable --now gost >/dev/null 2>&1 || true
		rm -f /etc/systemd/system/gost.service
		systemctl daemon-reload >/dev/null 2>&1 || true
	fi
	rm -rf /etc/gost /usr/local/bin/gost 2>/dev/null || true

	if [ "${CLEANUP_LEGACY_HYSTERIA:-0}" = "1" ] && [ "${HYSTERIA_ENABLE:-0}" != "1" ]; then
		if [ "$INIT_SYSTEM" = "openrc" ] && [ -f /etc/init.d/hysteria ]; then
			log "stopping and removing legacy hysteria service on ${NODE_NAME}"
			rc-service hysteria stop >/dev/null 2>&1 || true
			rc-update del hysteria default >/dev/null 2>&1 || true
			rm -f /etc/init.d/hysteria /usr/local/bin/hysteria /var/log/hysteria.log
			rm -rf /etc/hysteria
		elif [ "$INIT_SYSTEM" = "systemd" ]; then
			for unit in hysteria hysteria2; do
				if [ -f "/etc/systemd/system/${unit}.service" ]; then
					systemctl disable --now "$unit" >/dev/null 2>&1 || true
					rm -f "/etc/systemd/system/${unit}.service"
				fi
			done
			rm -f /usr/local/bin/hysteria
			rm -rf /etc/hysteria
			systemctl daemon-reload >/dev/null 2>&1 || true
		fi
	fi
}

port_is_listening() {
	proto="$1"
	port="$2"
	if command -v ss >/dev/null 2>&1; then
		case "$proto" in
			tcp) ss -tln | grep -Eq ":${port}[[:space:]]" ;;
			udp) ss -uln | grep -Eq ":${port}[[:space:]]" ;;
			*)   return 1 ;;
		esac
	else
		netstat -tuln 2>/dev/null | grep -E "^${proto}" | grep -Eq ":${port}[[:space:]]"
	fi
}

svc_is_active() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl is-active --quiet "$1"
	else
		rc-service "$1" status >/dev/null 2>&1
	fi
}

svc_is_enabled() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl is-enabled --quiet "$1" 2>/dev/null
	else
		rc-update show 2>/dev/null | grep -Eq "(^|[[:space:]])${1}[[:space:]]*\\|"
	fi
}

svc_restart() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl restart "$1"
	else
		rc-service "$1" status >/dev/null 2>&1 || rc-service "$1" zap >/dev/null 2>&1 || true
		rc-service "$1" restart
	fi
}

svc_stop() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl stop "$1" >/dev/null 2>&1 || true
	else
		rc-service "$1" stop >/dev/null 2>&1 || true
	fi
}

svc_enable_and_restart() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl daemon-reload
		systemctl enable "$1" >/dev/null 2>&1
		systemctl restart "$1"
	else
		chmod 0755 "/etc/init.d/${1}"
		rc-update add "$1" default >/dev/null 2>&1 || true
		rc-service "$1" status >/dev/null 2>&1 || rc-service "$1" zap >/dev/null 2>&1 || true
		rc-service "$1" restart
	fi
}

svc_disable_and_stop() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		systemctl disable --now "$1" >/dev/null 2>&1 || true
		rm -f "/etc/systemd/system/${1}.service"
		systemctl daemon-reload >/dev/null 2>&1 || true
	else
		rc-service "$1" stop >/dev/null 2>&1 || true
		rc-update del "$1" default >/dev/null 2>&1 || true
		rm -f "/etc/init.d/${1}"
	fi
}

install_boot_service() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		render_template "${SURGE_ROOT}/services/systemd/surge-boot.service.template" /etc/systemd/system/surge-boot.service
		systemctl daemon-reload
		systemctl enable surge-boot.service >/dev/null 2>&1
		systemctl start surge-boot.service >/dev/null 2>&1 || true
	elif [ "$INIT_SYSTEM" = "openrc" ]; then
		render_template "${SURGE_ROOT}/services/openrc/surge-boot.initd.template" /etc/init.d/surge-boot
		chmod 0755 /etc/init.d/surge-boot
		rc-update add surge-boot boot >/dev/null 2>&1 || true
		rc-service surge-boot start >/dev/null 2>&1 || true
	fi
}

install_watchdog() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		rm -f /etc/cron.d/surge-watchdog 2>/dev/null || true
		cat > /etc/systemd/system/surge-watchdog.service <<EOF
[Unit]
Description=Surge Service and Hosts Cache Watchdog
After=network.target

[Service]
Type=oneshot
ExecStart=${SURGE_ROOT}/scripts/watchdog.sh
EOF
		cat > /etc/systemd/system/surge-watchdog.timer <<'EOF'
[Unit]
Description=Run Surge Watchdog every 2 minutes

[Timer]
OnBootSec=15s
OnUnitActiveSec=2min
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
		systemctl daemon-reload
		systemctl enable --now surge-watchdog.timer >/dev/null 2>&1
	elif [ -d /etc/crontabs ]; then
		touch /etc/crontabs/root
		grep -v "${SURGE_ROOT}/scripts/watchdog.sh" /etc/crontabs/root > /etc/crontabs/root.tmp || true
		printf '@reboot %s/scripts/watchdog.sh >/dev/null 2>&1\n' "${SURGE_ROOT}" >> /etc/crontabs/root.tmp
		printf '*/2 * * * * %s/scripts/watchdog.sh >/dev/null 2>&1\n' "${SURGE_ROOT}" >> /etc/crontabs/root.tmp
		mv /etc/crontabs/root.tmp /etc/crontabs/root
		chmod 0600 /etc/crontabs/root
	fi
}

watchdog_status() {
	if [ "$INIT_SYSTEM" = "systemd" ]; then
		if systemctl is-active --quiet surge-watchdog.timer 2>/dev/null; then
			printf 'active (systemd-timer: surge-watchdog.timer)'
		else
			printf 'inactive (systemd-timer)'
		fi
	else
		if rc-service crond status >/dev/null 2>&1 && grep -q "${SURGE_ROOT}/scripts/watchdog.sh" /etc/crontabs/root 2>/dev/null; then
			printf 'active (openrc-crond: */2 * * * *)'
		else
			printf 'inactive (openrc-crond)'
		fi
	fi
}
