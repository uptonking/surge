#!/bin/sh
# Install/refresh Hysteria2 and relay UDP port-hopping REDIRECT rules.
# Always exits 0: a hop failure must never prevent primary listeners from starting.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"

load_env
reconcile_all_port_hops || true
