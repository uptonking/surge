#!/bin/sh
# Restart enabled surge services.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

require_root
detect_os
detect_resources
load_env "${1:-}"

reconcile_all_port_hops || warn "port hopping reconciliation reported a warning"
[ "${XRAY_ENABLE:-1}" = "1" ] && svc_enable_and_restart xray
[ "${HYSTERIA_ENABLE:-0}" = "1" ] && svc_enable_and_restart hysteria

"${SCRIPT_DIR}/status.sh"
