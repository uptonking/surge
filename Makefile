SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

NODES ?= surge surging surging1 stash1 stash2
CLASH_CFG ?= $(HOME)/.config/clash.meta/verge2609.yaml
PY ?= $(shell if [ -x ../llm-hub-bay/.venv/bin/python3 ]; then echo ../llm-hub-bay/.venv/bin/python3; else echo python3; fi)

.PHONY: help lint test dns deploy status clash verify

help:
	@printf 'Targets:\n'
	@printf '  make lint    Check <600 LOC limit, shellcheck (if installed), and POSIX sh syntax\n'
	@printf '  make test    Run offline unit, @alias relay-render, DNS plan, and Clash sync tests\n'
	@printf '  make dns     Reconcile canonical *.aichorage.de A records and prune stale *-relay hosts\n'
	@printf '  make deploy  Parallel sync & deploy to surge nodes (NODES="$(NODES)")\n'
	@printf '  make status  Parallel live status across surge nodes\n'
	@printf '  make clash   Probe direct + relay proxies (TCP+UDP) and update Clash YAML\n'
	@printf '  make verify  Parallel remote node self-tests and live TCP+UDP egress verification\n'

lint:
	./scripts/tests/check-code-size.sh
	@while IFS= read -r f; do sh -n "$$f"; done < <(find scripts -type f -name '*.sh' | sort)
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -x -P scripts:scripts/lib scripts/*.sh scripts/lib/*.sh scripts/tests/*.sh; \
		printf 'OK: shellcheck passed.\n'; \
	fi
	@printf 'OK: surge POSIX sh lint passed.\n'

test:
	./scripts/tests/run-all.sh

dns:
	$(PY) ./scripts/sync-cloudflare.py --prune

deploy:
	./scripts/sync-remote.sh deploy $(NODES)

status:
	./scripts/sync-remote.sh status $(NODES)

clash:
	$(PY) ./scripts/sync-clash.py --config "$(CLASH_CFG)"

verify:
	./scripts/sync-remote.sh test $(NODES)
	$(PY) ./scripts/sync-clash.py --config "$(CLASH_CFG)" --verify-only
