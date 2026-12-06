#!/bin/sh
# Shared library entrypoint for surge automation scripts (POSIX sh compatible).

set -eu

if [ -z "${SURGE_ROOT:-}" ]; then
	SURGE_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
	if [ ! -f "${SURGE_ROOT}/config.env" ] && [ -f "$(pwd)/config.env" ]; then
		SURGE_ROOT="$(pwd)"
	fi
fi
cd "$SURGE_ROOT"

CONFIG_ENV="${SURGE_ROOT}/config.env"
SECRETS_ENV="${SURGE_ROOT}/.secrets.env"
NODE_FILE="${SURGE_ROOT}/.node"

# shellcheck source=core.sh
. "${SURGE_ROOT}/scripts/lib/core.sh"
# shellcheck source=net.sh
. "${SURGE_ROOT}/scripts/lib/net.sh"
# shellcheck source=render.sh
. "${SURGE_ROOT}/scripts/lib/render.sh"
# shellcheck source=service.sh
. "${SURGE_ROOT}/scripts/lib/service.sh"
