#!/bin/sh
# Parallel remote orchestrator: stream surge repo to VPS nodes (/opt/surge) and run deploy/test/status.
# Usage: ./scripts/sync-remote.sh <deploy|test|status> [node1 node2 ...]

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
SURGE_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/.." && pwd)"

action="${1:-deploy}"
shift || true
case "$action" in
	deploy|test|status) ;;
	*) printf '[sync-remote] ERROR: unknown action %s\n' "$action" >&2; exit 1 ;;
esac

nodes="${*:-surge surging surging1 stash1 stash2}"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT INT TERM

if [ "$action" = "deploy" ]; then
	COPYFILE_DISABLE=1 tar --no-xattrs -C "$SURGE_ROOT" \
		--exclude='.git' --exclude='.github' --exclude='.env' --exclude='.env.*' \
		--exclude='.secrets.env' --exclude='.node' --exclude='__pycache__' --exclude='.DS_Store' \
		-cf "${tmp_dir}/bundle.tar" .
fi

run_one() {
	r_node="$1"
	r_profile="${SURGE_ROOT}/nodes/${r_node}.env"
	[ -f "$r_profile" ] || { printf '[sync-remote] ERROR: missing %s\n' "$r_profile" >&2; return 1; }
	r_ssh="$(awk -F'=' '/^SSH_TARGET=/ {print $2}' "$r_profile" | tr -d '[:space:]')"
	[ -n "$r_ssh" ] || r_ssh="root@${r_node}"

	printf '=== [%s] %s -> %s ===\n' "$action" "$r_node" "$r_ssh"
	if [ "$action" = "deploy" ]; then
		ssh -o BatchMode=yes -o ConnectTimeout=12 "$r_ssh" \
			"mkdir -p /opt/surge && rm -rf /opt/surge/nodes/*.env /opt/surge/scripts/lib/*.sh /opt/surge/scripts/gost.sh /opt/surge/services/gost && tar -C /opt/surge --no-same-owner -xf - && chown -R root:root /opt/surge && chmod +x /opt/surge/scripts/*.sh /opt/surge/scripts/tests/*.sh && SURGE_SKIP_GIT_PULL=1 /opt/surge/scripts/deploy.sh '${r_node}' && /opt/surge/scripts/test.sh '${r_node}'" \
			< "${tmp_dir}/bundle.tar"
	elif [ "$action" = "test" ]; then
		ssh -o BatchMode=yes -o ConnectTimeout=10 "$r_ssh" "/opt/surge/scripts/test.sh '${r_node}'"
	else
		ssh -o BatchMode=yes -o ConnectTimeout=10 "$r_ssh" "/opt/surge/scripts/status.sh '${r_node}'"
	fi
}

pids=""
for node in $nodes; do
	if [ "${SURGE_JOBS:-5}" = "1" ]; then
		run_one "$node"
	else
		(
			set +e
			run_one "$node" > "${tmp_dir}/${node}.out" 2>&1
			printf '%s\n' "$?" > "${tmp_dir}/${node}.rc"
		) &
		pids="${pids} $!"
	fi
done

if [ "${SURGE_JOBS:-5}" != "1" ]; then
	for pid in $pids; do
		wait "$pid" || true
	done
	failed=0
	for node in $nodes; do
		cat "${tmp_dir}/${node}.out" 2>/dev/null || true
		rc="$(cat "${tmp_dir}/${node}.rc" 2>/dev/null || echo 1)"
		if [ "$rc" != "0" ]; then
			printf '[sync-remote] FAIL: node %s exited with status %s\n' "$node" "$rc" >&2
			failed=1
		fi
	done
	[ "$failed" -eq 0 ] || exit 1
fi
