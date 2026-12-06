#!/bin/sh
# surge-boot: One-shot boot synchronization hook executed before proxy services start.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

require_root
detect_os
detect_resources
load_env

log "=== surge boot initialization: node=${NODE_NAME} os=${OS_ID} init=${INIT_SYSTEM} ==="

[ -f /etc/sysctl.d/99-bbr.conf ] && sysctl -q -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || true
ensure_clean_resolv_conf || true
refresh_hosts_cache || true
reconcile_all_port_hops || warn "port hop initialization failed"

log "=== surge boot initialization complete ==="
