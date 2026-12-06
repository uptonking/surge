#!/bin/sh
# Emit vless:// / hysteria2:// URIs and ClashX Meta YAML proxy entries for the current node.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

load_env "${1:-}"

printf '=== Client Config (%s) ===\n' "$DISPLAY_NAME"

if [ "${XRAY_ENABLE:-1}" = "1" ]; then
	if [ -z "${VLESS_UUID:-}" ] || [ -z "${REALITY_PUBLIC_KEY:-}" ]; then
		die "VLESS_UUID or REALITY_PUBLIC_KEY missing in .secrets.env (run ./scripts/bootstrap.sh first)"
	fi
	vless_uri="vless://${VLESS_UUID}@${NODE_HOST}:${PUBLIC_VLESS_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=${REALITY_FINGERPRINT}&pbk=${REALITY_PUBLIC_KEY}&sid=${FIRST_SHORT_ID}&type=tcp#${DISPLAY_NAME}"
	printf 'vless URI:\n  %s\n\n' "$vless_uri"
	printf 'ClashX Meta VLESS proxy entry:\n'
	if [ "${UDP_DISABLE:-0}" = "1" ]; then
		printf "  - { name: '%s', type: vless, server: %s, port: %s, uuid: '%s', network: tcp, udp: false, tls: true, servername: '%s', flow: 'xtls-rprx-vision', client-fingerprint: %s, reality-opts: { public-key: '%s', short-id: '%s' }, tfo: false }\n" \
			"$DISPLAY_NAME" "$NODE_HOST" "$PUBLIC_VLESS_PORT" "$VLESS_UUID" "$REALITY_SNI" "$REALITY_FINGERPRINT" "$REALITY_PUBLIC_KEY" "$FIRST_SHORT_ID"
	else
		printf "  - { name: '%s', type: vless, server: %s, port: %s, uuid: '%s', network: tcp, udp: true, packet-encoding: xudp, tls: true, servername: '%s', flow: 'xtls-rprx-vision', client-fingerprint: %s, reality-opts: { public-key: '%s', short-id: '%s' }, tfo: false }\n" \
			"$DISPLAY_NAME" "$NODE_HOST" "$PUBLIC_VLESS_PORT" "$VLESS_UUID" "$REALITY_SNI" "$REALITY_FINGERPRINT" "$REALITY_PUBLIC_KEY" "$FIRST_SHORT_ID"
	fi
else
	printf 'Xray is disabled (XRAY_ENABLE=0).\n'
fi

if [ "${HYSTERIA_ENABLE:-0}" = "1" ]; then
	[ -n "${HYSTERIA_PASSWORD:-}" ] || die "HYSTERIA_PASSWORD missing in .secrets.env (run ./scripts/bootstrap.sh first)"
	hy_name="${DISPLAY_NAME}-Hy2"
	hy_insecure="0"
	[ "${HYSTERIA_SKIP_CERT_VERIFY}" = "true" ] && hy_insecure="1"
	hy_obfs_q=""
	hy_obfs_yaml=""
	if [ "${HYSTERIA_OBFS:-}" = "salamander" ] && [ -n "${HYSTERIA_OBFS_PASSWORD:-}" ]; then
		hy_obfs_q="&obfs=salamander&obfs-password=${HYSTERIA_OBFS_PASSWORD}"
		hy_obfs_yaml=", obfs: salamander, obfs-password: '${HYSTERIA_OBFS_PASSWORD}'"
	fi
	if [ -n "${HYSTERIA_CLIENT_PORTS:-}" ]; then
		hy_uri="hysteria2://${HYSTERIA_PASSWORD}@${NODE_HOST}:${PUBLIC_HYSTERIA_PORT}?sni=${HYSTERIA_SNI}&insecure=${hy_insecure}&mport=${HYSTERIA_CLIENT_PORTS}${hy_obfs_q}#${hy_name}"
		printf '\nhysteria2 URI (%s, tls=%s, ports=%s):\n  %s\n\n' "$hy_name" "$HYSTERIA_TLS_MODE" "$HYSTERIA_CLIENT_PORTS" "$hy_uri"
		printf 'ClashX Meta Hysteria2 proxy entry:\n'
		printf "  - { name: '%s', type: hysteria2, server: %s, port: %s, ports: '%s', hop-interval: %s, password: '%s'%s, sni: '%s', skip-cert-verify: %s, udp: true, alpn: [h3] }\n" \
			"$hy_name" "$NODE_HOST" "$PUBLIC_HYSTERIA_PORT" "$HYSTERIA_CLIENT_PORTS" "${HYSTERIA_HOP_INTERVAL:-60}" "$HYSTERIA_PASSWORD" "$hy_obfs_yaml" "$HYSTERIA_SNI" "$HYSTERIA_SKIP_CERT_VERIFY"
	else
		hy_uri="hysteria2://${HYSTERIA_PASSWORD}@${NODE_HOST}:${PUBLIC_HYSTERIA_PORT}?sni=${HYSTERIA_SNI}&insecure=${hy_insecure}${hy_obfs_q}#${hy_name}"
		printf '\nhysteria2 URI (%s, tls=%s):\n  %s\n\n' "$hy_name" "$HYSTERIA_TLS_MODE" "$hy_uri"
		printf 'ClashX Meta Hysteria2 proxy entry:\n'
		printf "  - { name: '%s', type: hysteria2, server: %s, port: %s, password: '%s'%s, sni: '%s', skip-cert-verify: %s, udp: true, alpn: [h3] }\n" \
			"$hy_name" "$NODE_HOST" "$PUBLIC_HYSTERIA_PORT" "$HYSTERIA_PASSWORD" "$hy_obfs_yaml" "$HYSTERIA_SNI" "$HYSTERIA_SKIP_CERT_VERIFY"
	fi
fi

for entry in $(iter_relays); do
	IFS='|' read -r rname rproto rpub rlport rtarget <<EOF
$entry
EOF
	printf '\nRelay %s (%s): %s:%s (local :%s) -> %s\n' "$rname" "$rproto" "$NODE_HOST" "$rpub" "$rlport" "$rtarget"
done
