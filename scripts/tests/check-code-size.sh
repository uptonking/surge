#!/bin/sh
# Enforce < 600 LOC across all shell scripts and test files (AGENTS.md invariant).

set -eu

MAX_LINES=599
SURGE_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
failed=0

for file in $(find "$SURGE_ROOT" -type f \( -name '*.sh' -o -path '*/tests/*' \) -not -path '*/.git/*' | sort); do
	lines="$(wc -l < "$file" | tr -d '[:space:]')"
	if [ "$lines" -gt "$MAX_LINES" ]; then
		printf 'FAIL: %s has %s lines (limit <= %s)\n' "$file" "$lines" "$MAX_LINES" >&2
		failed=1
	fi
done

[ "$failed" -eq 0 ] || exit 1
printf 'OK: all surge shell scripts and test files are under 600 lines.\n'
