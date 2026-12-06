#!/bin/sh
# Core logging, OS/resource detection, config loading, target resolution, and secret management.

log() {
	printf '[surge] %s\n' "$*"
}

warn() {
	printf '[surge] WARN: %s\n' "$*" >&2
}

die() {
	printf '[surge] ERROR: %s\n' "$*" >&2
	exit 1
}

require_root() {
	[ "$(id -u)" -eq 0 ] || die "must be run as root"
}

detect_os() {
	OS_ID="unknown"
	OS_PRETTY="Linux"
	if [ -f /etc/os-release ]; then
		# shellcheck disable=SC1091
		. /etc/os-release
		OS_ID="${ID:-unknown}"
		OS_PRETTY="${PRETTY_NAME:-$OS_ID}"
	fi

	if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
		INIT_SYSTEM="systemd"
	elif command -v rc-service >/dev/null 2>&1; then
		INIT_SYSTEM="openrc"
	else
		die "unsupported init system on ${OS_PRETTY} (expected systemd or openrc)"
	fi

	ARCH_RAW="$(uname -m)"
	case "$ARCH_RAW" in
		x86_64|amd64)   XRAY_ARCH="64";        HYSTERIA_ARCH="amd64" ;;
		aarch64|arm64)  XRAY_ARCH="arm64-v8a"; HYSTERIA_ARCH="arm64" ;;
		*)              die "unsupported CPU architecture: ${ARCH_RAW}" ;;
	esac
	export OS_ID OS_PRETTY INIT_SYSTEM ARCH_RAW XRAY_ARCH HYSTERIA_ARCH
}

detect_resources() {
	MEM_TOTAL_MB="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 512)"
	MEM_AVAIL_MB="$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo "$MEM_TOTAL_MB")"
	MEM_MB="$MEM_TOTAL_MB"

	if [ -f /sys/fs/cgroup/memory.max ]; then
		cg_max="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)"
		case "$cg_max" in
			''|max) ;;
			*)
				cg_mb=$((cg_max / 1048576))
				[ "$cg_mb" -gt 0 ] && [ "$cg_mb" -lt "$MEM_MB" ] && MEM_MB="$cg_mb"
				;;
		esac
	fi
	if [ "$MEM_MB" -gt 2048 ] && [ "$MEM_AVAIL_MB" -gt 0 ] && [ "$MEM_AVAIL_MB" -le 512 ]; then
		MEM_MB="$MEM_AVAIL_MB"
	fi

	DISK_AVAIL_MB="$(df -Pm / | awk 'NR==2 {print $4}' 2>/dev/null || echo 500)"
	NCPU="$(nproc 2>/dev/null || echo 1)"
	GOGC="${GOGC:-100}"
	if [ -z "${GOMAXPROCS:-}" ]; then
		GOMAXPROCS="1"
		[ "$NCPU" -ge 2 ] && GOMAXPROCS="$NCPU"
	fi

	if [ -z "${XRAY_GOMEMLIMIT:-}" ]; then
		if [ "$MEM_MB" -le 320 ]; then XRAY_GOMEMLIMIT="160MiB"
		elif [ "$MEM_MB" -le 512 ]; then XRAY_GOMEMLIMIT="224MiB"
		else XRAY_GOMEMLIMIT="512MiB"; fi
	fi
	if [ -z "${HYSTERIA_GOMEMLIMIT:-}" ]; then
		if [ "$MEM_MB" -le 320 ]; then HYSTERIA_GOMEMLIMIT="128MiB"
		elif [ "$MEM_MB" -le 512 ]; then HYSTERIA_GOMEMLIMIT="192MiB"
		else HYSTERIA_GOMEMLIMIT="512MiB"; fi
	fi

	if [ -z "${XRAY_BUFFER_SIZE:-}" ]; then
		if [ "$MEM_MB" -le 320 ]; then XRAY_BUFFER_SIZE="1024"
		elif [ "$MEM_MB" -le 768 ]; then XRAY_BUFFER_SIZE="2048"
		else XRAY_BUFFER_SIZE="4096"; fi
	fi

	if [ "$MEM_MB" -le 320 ]; then
		HYSTERIA_INIT_STREAM_WIN="2097152"
		HYSTERIA_MAX_STREAM_WIN="8388608"
		HYSTERIA_INIT_CONN_WIN="5242880"
		HYSTERIA_MAX_CONN_WIN="20971520"
		HYSTERIA_MAX_STREAMS="512"
	elif [ "$MEM_MB" -le 768 ]; then
		HYSTERIA_INIT_STREAM_WIN="4194304"
		HYSTERIA_MAX_STREAM_WIN="12582912"
		HYSTERIA_INIT_CONN_WIN="10485760"
		HYSTERIA_MAX_CONN_WIN="31457280"
		HYSTERIA_MAX_STREAMS="1024"
	else
		HYSTERIA_INIT_STREAM_WIN="8388608"
		HYSTERIA_MAX_STREAM_WIN="16777216"
		HYSTERIA_INIT_CONN_WIN="20971520"
		HYSTERIA_MAX_CONN_WIN="41943040"
		HYSTERIA_MAX_STREAMS="2048"
	fi

	export MEM_MB DISK_AVAIL_MB GOGC GOMAXPROCS XRAY_GOMEMLIMIT HYSTERIA_GOMEMLIMIT XRAY_BUFFER_SIZE
	export HYSTERIA_INIT_STREAM_WIN HYSTERIA_MAX_STREAM_WIN HYSTERIA_INIT_CONN_WIN HYSTERIA_MAX_CONN_WIN HYSTERIA_MAX_STREAMS
}

csv_to_json_array() {
	printf '%s' "$1" | awk -F',' '{
		printf "["
		n=0
		for (i=1; i<=NF; i++) {
			gsub(/^[ \t]+|[ \t]+$/, "", $i)
			if ($i != "") {
				if (n > 0) printf ","
				printf "\"%s\"", $i
				n++
			}
		}
		printf "]"
	}'
}

resolve_relay_target() {
	rt_proto="$1"
	rt_spec="$2"
	case "$rt_spec" in
		@*:*)
			rt_alias="${rt_spec#@}"
			rt_name="${rt_alias%:*}"
			rt_port="${rt_alias##*:}"
			if [ -n "$rt_name" ] && [ -n "$rt_port" ]; then
				printf '%s.%s:%s' "$rt_name" "${UPSTREAM_BAY_DOMAIN}" "$rt_port"
			else
				printf '%s' "$rt_spec"
			fi
			;;
		@*)
			rt_name="${rt_spec#@}"
			if [ -z "$rt_name" ]; then
				printf '%s' "$rt_spec"
			elif [ "$rt_proto" = "hy2" ]; then
				printf '%s.%s:%s' "$rt_name" "${UPSTREAM_BAY_DOMAIN}" "${UPSTREAM_BAY_HY2_PORT}"
			else
				printf '%s.%s:%s' "$rt_name" "${UPSTREAM_BAY_DOMAIN}" "${UPSTREAM_BAY_VLESS_PORT}"
			fi
			;;
		*)
			printf '%s' "$rt_spec"
			;;
	esac
}

iter_relays() {
	[ -n "${RELAYS:-}" ] || return 0
	raw_entries="$(printf '%s\n' "$RELAYS" | awk '{
		gsub(/#.*/, "")
		for (i = 1; i <= NF; i++) {
			if ($i != "") print $i
		}
	}')"
	for ir_entry in $raw_entries; do
		IFS='|' read -r ir_name ir_proto ir_pub ir_lport ir_target ir_extra <<EOF
$ir_entry
EOF
		if [ -n "$ir_extra" ] || [ -z "$ir_target" ]; then
			printf '%s\n' "$ir_entry"
		else
			ir_resolved="$(resolve_relay_target "$ir_proto" "$ir_target")"
			printf '%s|%s|%s|%s|%s\n' "$ir_name" "$ir_proto" "$ir_pub" "$ir_lport" "$ir_resolved"
		fi
	done
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	else
		openssl dgst -sha256 "$1" | awk '{print $NF}'
	fi
}

download_verified() {
	dv_url="$1"; dv_dest="$2"; dv_sumurl="$3"; dv_fmt="$4"; dv_name="$5"
	curl -fsSL --retry 3 --connect-timeout 10 -o "$dv_dest" "$dv_url" || die "download failed: ${dv_url}"
	dv_sums="${dv_dest}.sums"
	if ! curl -fsSL --retry 2 --connect-timeout 10 -o "$dv_sums" "$dv_sumurl" 2>/dev/null; then
		[ "${SURGE_REQUIRE_CHECKSUM:-0}" != "1" ] || die "checksum file unavailable: ${dv_sumurl}"
		warn "checksum file unavailable, skipping verification of ${dv_name}"
		return 0
	fi
	case "$dv_fmt" in
		dgst)   dv_want="$(awk '/^SHA2-256=/ {print $2}' "$dv_sums")" ;;
		hashes) dv_want="$(awk -v n="build/${dv_name}" '$2 == n {print $1}' "$dv_sums")" ;;
		*)      dv_want="$(awk -v n="${dv_name}" '$2 == n {print $1}' "$dv_sums")" ;;
	esac
	rm -f "$dv_sums"
	if [ -z "$dv_want" ]; then
		[ "${SURGE_REQUIRE_CHECKSUM:-0}" != "1" ] || die "no checksum entry for ${dv_name}"
		warn "no checksum entry for ${dv_name}, skipping verification"
		return 0
	fi
	dv_got="$(sha256_of "$dv_dest")"
	[ "$dv_got" = "$dv_want" ] || die "SHA-256 mismatch for ${dv_name}: expected ${dv_want}, got ${dv_got}"
	log "verified SHA-256 of ${dv_name}"
}

upsert_env_var() {
	key="$1"
	val="$2"
	touch "$SECRETS_ENV"
	chmod 600 "$SECRETS_ENV"
	grep -v "^${key}=" "$SECRETS_ENV" > "${SECRETS_ENV}.tmp" || true
	escaped_val="$(printf '%s' "$val" | sed "s/'/'\\\\''/g")"
	printf "%s='%s'\n" "$key" "$escaped_val" >> "${SECRETS_ENV}.tmp"
	mv "${SECRETS_ENV}.tmp" "$SECRETS_ENV"
	chmod 600 "$SECRETS_ENV"
}

capture_cli_overrides() {
	[ -z "${_SURGE_CLI_CAPTURED:-}" ] || return 0
	_cli_NODE_NAME="${NODE_NAME:-}"
	_cli_DISPLAY_NAME="${DISPLAY_NAME:-}"
	_cli_NODE_HOST="${NODE_HOST:-}"
	_cli_DOMAIN_NAME="${DOMAIN_NAME:-}"
	_cli_UPSTREAM_BAY_DOMAIN="${UPSTREAM_BAY_DOMAIN:-}"
	_cli_XRAY_ENABLE="${XRAY_ENABLE:-}"
	_cli_PUBLIC_VLESS_PORT="${PUBLIC_VLESS_PORT:-}"
	_cli_VLESS_LISTEN_PORT="${VLESS_LISTEN_PORT:-}"
	_cli_HYSTERIA_ENABLE="${HYSTERIA_ENABLE:-}"
	_cli_PUBLIC_HYSTERIA_PORT="${PUBLIC_HYSTERIA_PORT:-}"
	_cli_HYSTERIA_LISTEN_PORT="${HYSTERIA_LISTEN_PORT:-}"
	_cli_HYSTERIA_HOP_PORTS="${HYSTERIA_HOP_PORTS:-}"
	_cli_HYSTERIA_HOP_INTERVAL="${HYSTERIA_HOP_INTERVAL:-}"
	_cli_HYSTERIA_SNI="${HYSTERIA_SNI:-}"
	_cli_HYSTERIA_OBFS="${HYSTERIA_OBFS:-}"
	_cli_HYSTERIA_CF_DNS_TOKEN="${HYSTERIA_CF_DNS_TOKEN:-}"
	_cli_RELAYS="${RELAYS:-}"
	_SURGE_CLI_CAPTURED=1
}

apply_cli_overrides() {
	[ -n "$_cli_NODE_NAME" ] && NODE_NAME="$_cli_NODE_NAME"
	[ -n "$_cli_DISPLAY_NAME" ] && DISPLAY_NAME="$_cli_DISPLAY_NAME"
	[ -n "$_cli_NODE_HOST" ] && NODE_HOST="$_cli_NODE_HOST"
	[ -n "$_cli_DOMAIN_NAME" ] && DOMAIN_NAME="$_cli_DOMAIN_NAME"
	[ -n "$_cli_UPSTREAM_BAY_DOMAIN" ] && UPSTREAM_BAY_DOMAIN="$_cli_UPSTREAM_BAY_DOMAIN"
	[ -n "$_cli_XRAY_ENABLE" ] && XRAY_ENABLE="$_cli_XRAY_ENABLE"
	[ -n "$_cli_PUBLIC_VLESS_PORT" ] && PUBLIC_VLESS_PORT="$_cli_PUBLIC_VLESS_PORT"
	[ -n "$_cli_VLESS_LISTEN_PORT" ] && VLESS_LISTEN_PORT="$_cli_VLESS_LISTEN_PORT"
	[ -n "$_cli_HYSTERIA_ENABLE" ] && HYSTERIA_ENABLE="$_cli_HYSTERIA_ENABLE"
	[ -n "$_cli_PUBLIC_HYSTERIA_PORT" ] && PUBLIC_HYSTERIA_PORT="$_cli_PUBLIC_HYSTERIA_PORT"
	[ -n "$_cli_HYSTERIA_LISTEN_PORT" ] && HYSTERIA_LISTEN_PORT="$_cli_HYSTERIA_LISTEN_PORT"
	[ -n "$_cli_HYSTERIA_HOP_PORTS" ] && HYSTERIA_HOP_PORTS="$_cli_HYSTERIA_HOP_PORTS"
	[ -n "$_cli_HYSTERIA_HOP_INTERVAL" ] && HYSTERIA_HOP_INTERVAL="$_cli_HYSTERIA_HOP_INTERVAL"
	[ -n "$_cli_HYSTERIA_SNI" ] && HYSTERIA_SNI="$_cli_HYSTERIA_SNI"
	[ -n "$_cli_HYSTERIA_OBFS" ] && HYSTERIA_OBFS="$_cli_HYSTERIA_OBFS"
	[ -n "$_cli_HYSTERIA_CF_DNS_TOKEN" ] && HYSTERIA_CF_DNS_TOKEN="$_cli_HYSTERIA_CF_DNS_TOKEN"
	[ -n "$_cli_RELAYS" ] && RELAYS="$_cli_RELAYS"
	return 0
}

load_env() {
	arg_node="${1:-}"
	capture_cli_overrides
	[ -n "$arg_node" ] && printf '%s\n' "$arg_node" > "$NODE_FILE"
	[ -f "$CONFIG_ENV" ] || die "missing ${CONFIG_ENV}"

	set -a
	# shellcheck disable=SC1090
	. "$CONFIG_ENV"
	if [ -f "$NODE_FILE" ]; then
		selected_node="$(tr -d '[:space:]' < "$NODE_FILE")"
		if [ -n "$selected_node" ]; then
			if [ -f "${SURGE_ROOT}/nodes/${selected_node}.env" ]; then
				# shellcheck disable=SC1090
				. "${SURGE_ROOT}/nodes/${selected_node}.env"
			else
				NODE_NAME="$selected_node"
			fi
		fi
	fi
	if [ -f "$SECRETS_ENV" ]; then
		# shellcheck disable=SC1090
		. "$SECRETS_ENV"
	fi
	set +a
	apply_cli_overrides

	[ -n "${XRAY_BUFFER_SIZE:-}" ] || detect_resources
	[ -z "${NODE_HOST:-}" ] && NODE_HOST="${NODE_NAME}.${DOMAIN_NAME}"
	if [ -z "${DISPLAY_NAME:-}" ]; then
		DISPLAY_NAME="$(printf '%s' "$NODE_NAME" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')"
	fi
	[ -z "${HYSTERIA_SNI:-}" ] && HYSTERIA_SNI="${NODE_HOST}"
	if [ -n "${HYSTERIA_CF_DNS_TOKEN:-}" ]; then
		HYSTERIA_TLS_MODE="acme-dns"
		HYSTERIA_SKIP_CERT_VERIFY="false"
	else
		HYSTERIA_TLS_MODE="self-signed"
		HYSTERIA_SKIP_CERT_VERIFY="true"
	fi

	HYSTERIA_CLIENT_PORTS="$(compute_client_ports "${PUBLIC_HYSTERIA_PORT:-}" "${HYSTERIA_HOP_PORTS:-}")"
	[ "${HYSTERIA_ENABLE:-0}" = "1" ] && validate_port_hop_spec "${HYSTERIA_HOP_PORTS:-}"
	validate_relays

	REALITY_SHORT_IDS_JSON="$(csv_to_json_array "${REALITY_SHORT_IDS}")"
	FIRST_SHORT_ID="$(printf '%s' "${REALITY_SHORT_IDS}" | cut -d',' -f1 | tr -d '[:space:]')"
	REALITY_SERVER_NAMES_JSON="$(csv_to_json_array "${REALITY_SERVER_NAMES:-$REALITY_SNI}")"
	compute_xray_json_vars

	export NODE_NAME DISPLAY_NAME NODE_HOST DOMAIN_NAME UPSTREAM_BAY_DOMAIN UPSTREAM_BAY_VLESS_PORT UPSTREAM_BAY_HY2_PORT
	export XRAY_ENABLE PUBLIC_VLESS_PORT VLESS_LISTEN_PORT XRAY_BUFFER_SIZE
	export HYSTERIA_ENABLE HYSTERIA_VERSION PUBLIC_HYSTERIA_PORT HYSTERIA_LISTEN_PORT HYSTERIA_HOP_PORTS HYSTERIA_HOP_INTERVAL HYSTERIA_CLIENT_PORTS HYSTERIA_SNI HYSTERIA_OBFS HYSTERIA_ACME_EMAIL HYSTERIA_MASQUERADE_URL HYSTERIA_TLS_MODE HYSTERIA_SKIP_CERT_VERIFY
	export RELAYS REALITY_SHORT_IDS_JSON FIRST_SHORT_ID REALITY_SERVER_NAMES_JSON
}

ensure_secrets() {
	if [ "${XRAY_ENABLE:-1}" != "1" ] && [ "${HYSTERIA_ENABLE:-0}" != "1" ]; then
		return 0
	fi
	if [ -f "$SECRETS_ENV" ]; then
		# shellcheck disable=SC1090
		. "$SECRETS_ENV"
	else
		umask 077
		printf '# surge node secrets — generated %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$SECRETS_ENV"
		chmod 600 "$SECRETS_ENV"
	fi

	changed=0
	if [ "${XRAY_ENABLE:-1}" = "1" ]; then
		if [ -z "${VLESS_UUID:-}" ]; then
			VLESS_UUID="$(/usr/local/bin/xray uuid)"
			upsert_env_var VLESS_UUID "$VLESS_UUID"
			changed=1
		fi
		if [ -z "${REALITY_PRIVATE_KEY:-}" ] || [ -z "${REALITY_PUBLIC_KEY:-}" ]; then
			key_out="$(/usr/local/bin/xray x25519)"
			REALITY_PRIVATE_KEY="$(printf '%s\n' "$key_out" | awk -F': ' '/Private[Kk]ey|Private key/ {print $2}' | tr -d '[:space:]')"
			REALITY_PUBLIC_KEY="$(printf '%s\n' "$key_out" | awk -F': ' '/Public[Kk]ey|Public key|Password/ {print $2}' | tr -d '[:space:]')"
			[ -n "$REALITY_PRIVATE_KEY" ] && [ -n "$REALITY_PUBLIC_KEY" ] || die "failed to parse xray x25519 output"
			upsert_env_var REALITY_PRIVATE_KEY "$REALITY_PRIVATE_KEY"
			upsert_env_var REALITY_PUBLIC_KEY "$REALITY_PUBLIC_KEY"
			changed=1
		fi
	fi
	if [ "${HYSTERIA_ENABLE:-0}" = "1" ] && [ -z "${HYSTERIA_PASSWORD:-}" ]; then
		HYSTERIA_PASSWORD="$(openssl rand -hex 16)"
		upsert_env_var HYSTERIA_PASSWORD "$HYSTERIA_PASSWORD"
		changed=1
	fi
	if [ "${HYSTERIA_ENABLE:-0}" = "1" ] && [ "${HYSTERIA_OBFS:-}" = "salamander" ] && [ -z "${HYSTERIA_OBFS_PASSWORD:-}" ]; then
		HYSTERIA_OBFS_PASSWORD="$(openssl rand -hex 16)"
		upsert_env_var HYSTERIA_OBFS_PASSWORD "$HYSTERIA_OBFS_PASSWORD"
		changed=1
	fi
	if [ "$changed" -eq 1 ]; then
		log "updated secrets in ${SECRETS_ENV}"
	else
		log "keeping existing secrets in ${SECRETS_ENV}"
	fi
	export VLESS_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY HYSTERIA_PASSWORD HYSTERIA_OBFS_PASSWORD
}

persist_cli_overrides() {
	[ -n "${_cli_HYSTERIA_CF_DNS_TOKEN:-}" ] && upsert_env_var HYSTERIA_CF_DNS_TOKEN "$_cli_HYSTERIA_CF_DNS_TOKEN"
	return 0
}
