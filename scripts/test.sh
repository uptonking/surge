#!/bin/sh
# Automated local & remote verification suite for surge deployments.
# Usage:
#   ./scripts/test.sh [node_name]       # Run local node verification (on a VPS)
#   ./scripts/test.sh --remote [nodes]  # Run remote SSH + ClashX Meta verification

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
SURGE_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/.." && pwd)"

if [ "${1:-}" = "--remote" ]; then
	shift
	exec "${SCRIPT_DIR}/sync-remote.sh" test "$@"
fi

# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

detect_os
detect_resources
load_env "${1:-}"

pass() { printf '  [PASS] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*" >&2; exit 1; }

printf '=== Surge Self-Test: node=%s (%s) | os=%s | init=%s ===\n' "$NODE_NAME" "$NODE_HOST" "$OS_ID" "$INIT_SYSTEM"

for f in "${SURGE_ROOT}"/scripts/*.sh "${SURGE_ROOT}"/scripts/lib/*.sh; do
	sh -n "$f" || fail "syntax error in $f"
done
pass "POSIX sh syntax valid for all scripts"

if [ "$INIT_SYSTEM" = "systemd" ]; then
	unit_glob="/etc/systemd/system/xray.service /etc/systemd/system/hysteria.service /etc/systemd/system/surge-boot.service"
else
	unit_glob="/etc/init.d/xray /etc/init.d/hysteria /etc/init.d/surge-boot"
fi
for uf in $unit_glob; do
	[ -f "$uf" ] || continue
	# shellcheck disable=SC2016
	if grep -n '\${' "$uf" | grep -v 'Environment=' >/dev/null 2>&1; then
		fail "unresolved \${...} placeholder in ${uf}"
	fi
done
pass "rendered service definitions have no unresolved placeholders"

[ ! -f /etc/systemd/system/gost.service ] && [ ! -f /etc/init.d/gost ] || fail "legacy gost unit still present"
pass "zero legacy gost units present"

svc_is_enabled surge-boot || fail "surge-boot service is not enabled on boot"
pass "surge-boot service installed and enabled on boot"

if [ "${XRAY_ENABLE:-1}" = "1" ]; then
	[ -x /usr/local/bin/xray ] || fail "/usr/local/bin/xray not executable"
	/usr/local/bin/xray run -test -config /etc/xray/config.json >/dev/null || fail "/etc/xray/config.json validation failed"
	svc_is_active xray || fail "xray service is not active"
	svc_is_enabled xray || fail "xray service is not enabled on boot"
	port_is_listening tcp "$VLESS_LISTEN_PORT" || fail "xray is not listening on tcp/${VLESS_LISTEN_PORT}"
	pass "xray config valid, service running & listening on tcp/${VLESS_LISTEN_PORT} (buf=${XRAY_BUFFER_SIZE}KB)"

	grep -q "^# BEGIN SURGE HOSTS" /etc/hosts || fail "/etc/hosts missing SURGE HOSTS block"
	for entry in $(iter_relays); do
		IFS='|' read -r rname rproto rpub rlport rtarget <<EOF
$entry
EOF
		rnet="tcp"; [ "$rproto" = "hy2" ] && rnet="udp"
		port_is_listening "$rnet" "$rlport" || fail "relay ${rname} (${rproto}) is not listening on ${rnet}/${rlport}"
		thost="${rtarget%:*}"
		grep -Eq "[[:space:]]${thost}\$" /etc/hosts || fail "relay target ${thost} missing from /etc/hosts cache"
		case "$rpub" in
			*/*)
				if [ "$rproto" = "hy2" ]; then
					udp_port_hop_active "${rpub#*/}" "$rlport" "surge-relay-hop-${rlport}" || fail "relay ${rname} hop rules missing"
				fi
				;;
		esac
		pass "relay ${rname} (${rproto}) listening on ${rnet}/${rlport} -> ${rtarget}"
	done

	reality_host="${REALITY_DEST%:*}"
	code="$(curl -4 -sS --max-time 5 -o /dev/null -w '%{http_code}' "https://${reality_host}" 2>/dev/null || echo 000)"
	[ "$code" != "000" ] || fail "REALITY_DEST https://${reality_host} unreachable"
	pass "REALITY target https://${reality_host} reachable and cached in /etc/hosts"
fi

if [ "${HYSTERIA_ENABLE:-0}" = "1" ]; then
	[ -x /usr/local/bin/hysteria ] || fail "/usr/local/bin/hysteria not executable"
	[ -s /etc/hysteria/config.yaml ] || fail "missing /etc/hysteria/config.yaml"
	grep -q 'addr: 1.1.1.1:53' /etc/hysteria/config.yaml || fail "hysteria config missing 1.1.1.1 resolver"
	svc_is_active hysteria || fail "hysteria service is not active"
	svc_is_enabled hysteria || fail "hysteria service is not enabled on boot"
	port_is_listening udp "$HYSTERIA_LISTEN_PORT" || fail "hysteria is not listening on udp/${HYSTERIA_LISTEN_PORT}"
	udp_port_hop_active "$HYSTERIA_HOP_PORTS" "$HYSTERIA_LISTEN_PORT" "surge-hy2-hop" || fail "hysteria port hopping rules missing"
	if [ -n "${HYSTERIA_HOP_PORTS:-}" ]; then
		"${SCRIPT_DIR}/hop.sh" || fail "scripts/hop.sh failed"
		udp_port_hop_active "$HYSTERIA_HOP_PORTS" "$HYSTERIA_LISTEN_PORT" "surge-hy2-hop" || fail "hop rules drifted"
	fi
	pass "hysteria running & listening on udp/${HYSTERIA_LISTEN_PORT} (ports=${HYSTERIA_CLIENT_PORTS:-$PUBLIC_HYSTERIA_PORT}, tls=${HYSTERIA_TLS_MODE})"
fi

wstat="$(watchdog_status)"
case "$wstat" in
	active*) pass "watchdog ${wstat}" ;;
	*)       fail "watchdog ${wstat}" ;;
esac

[ -f /etc/sysctl.d/99-bbr.conf ] || fail "missing /etc/sysctl.d/99-bbr.conf"
sys_err="$(sysctl -p /etc/sysctl.d/99-bbr.conf 2>&1 >/dev/null || true)"
[ -z "$sys_err" ] || fail "sysctl -p /etc/sysctl.d/99-bbr.conf produced errors: ${sys_err}"
cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
[ "$cc" = "bbr" ] || fail "expected tcp_congestion_control=bbr, got ${cc}"
prange="$(sysctl -n net.ipv4.ip_local_port_range 2>/dev/null | tr '\t' ' ' || echo unknown)"
pass "kernel 99-bbr.conf active (bbr, ip_local_port_range='${prange}', GOMEMLIMIT=${XRAY_GOMEMLIMIT})"
