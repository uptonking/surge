#!/bin/sh
# Offline test runner for surge refactor, multi-relay rendering, and Clash sync.

set -eu

SURGE_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
cd "$SURGE_ROOT"

./scripts/tests/check-code-size.sh

for f in $(find scripts -type f -name '*.sh' | sort); do
	sh -n "$f"
done
printf 'OK: POSIX sh syntax checks passed.\n'

PY="python3"
if [ -x "$SURGE_ROOT/../llm-hub-bay/.venv/bin/python3" ]; then
	PY="$SURGE_ROOT/../llm-hub-bay/.venv/bin/python3"
fi
"$PY" scripts/tests/test_surge.py
