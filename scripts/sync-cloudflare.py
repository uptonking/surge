#!/usr/bin/env python3
"""Reconcile canonical DNS-only A records for surge nodes in Cloudflare and prune legacy *-relay hosts."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

SURGE_ROOT = Path(__file__).resolve().parent.parent
if str(SURGE_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(SURGE_ROOT / "scripts"))

import importlib.util

_spec = importlib.util.spec_from_file_location("surge_sync_clash", SURGE_ROOT / "scripts/sync-clash.py")
_sc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_sc)

CF_API = "https://api.cloudflare.com/client/v4"
OBSOLETE_SUBDOMAINS = ("surge-relay", "stash1-relay", "surging1-relay", "surge1-relay")


def cf_request(token: str, method: str, path: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        f"{CF_API}{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = json.loads(resp.read().decode())
    if not body.get("success"):
        raise RuntimeError(f"Cloudflare API error on {method} {path}: {body.get('errors')}")
    return body


def resolve_cf_token(profiles: dict[str, dict[str, str]]) -> str:
    tok = os.environ.get("CLOUDFLARE_API_TOKEN", "").strip()
    if tok:
        return tok
    if "surge" in profiles and profiles["surge"].get("SSH_TARGET"):
        sec = _sc.fetch_remote_secrets(profiles["surge"]["SSH_TARGET"])
        if sec.get("HYSTERIA_CF_DNS_TOKEN"):
            return sec["HYSTERIA_CF_DNS_TOKEN"]
    raise SystemExit("CLOUDFLARE_API_TOKEN is not set and HYSTERIA_CF_DNS_TOKEN not found on surge")


def discover_public_ipv4(ssh_target: str, fqdn: str) -> str:
    res = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", ssh_target, "curl -4 -fsS --max-time 5 https://api.ipify.org"],
        capture_output=True, text=True, check=False,
    )
    ip = res.stdout.strip()
    if ip and _sc.resolve_ipv4(ip):
        return ip
    return _sc.resolve_ipv4(fqdn)


def plan_dns_changes(
    desired_a: dict[str, str],
    existing_records: list[dict[str, Any]],
    obsolete_fqdns: set[str],
    prune: bool = False,
) -> list[tuple[str, str, dict[str, Any]]]:
    """Compute idempotent (action, record_id_or_name, payload) operations."""
    by_name_a: dict[str, list[dict[str, Any]]] = {}
    for rec in existing_records:
        if rec.get("type") == "A":
            by_name_a.setdefault(str(rec.get("name", "")), []).append(rec)

    ops: list[tuple[str, str, dict[str, Any]]] = []
    for fqdn, ip in sorted(desired_a.items()):
        want = {"type": "A", "name": fqdn, "content": ip, "ttl": 1, "proxied": False}
        cur = by_name_a.get(fqdn, [])
        if not cur:
            ops.append(("CREATE", fqdn, want))
        else:
            primary = cur[0]
            if primary.get("content") != ip or bool(primary.get("proxied")) is not False:
                ops.append(("UPDATE", str(primary["id"]), want))
            for extra in cur[1:]:
                ops.append(("DELETE", str(extra["id"]), {"name": fqdn, "content": extra.get("content")}))

    if prune:
        for fqdn in sorted(obsolete_fqdns):
            for rec in existing_records:
                if str(rec.get("name", "")) == fqdn and rec.get("type") in ("A", "AAAA", "CNAME"):
                    ops.append(("DELETE", str(rec["id"]), {"name": fqdn, "content": rec.get("content")}))
    return ops


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--prune", action="store_true")
    args = parser.parse_args()

    profiles = _sc.load_node_profiles()
    domain = next(iter(profiles.values()))["DOMAIN_NAME"]
    desired_a: dict[str, str] = {}
    for prof in profiles.values():
        fqdn = prof["NODE_HOST"]
        ip = discover_public_ipv4(prof["SSH_TARGET"], fqdn)
        if not ip:
            raise SystemExit(f"Unable to determine public IPv4 for {fqdn}")
        desired_a[fqdn] = ip

    token = resolve_cf_token(profiles)
    zones = cf_request(token, "GET", f"/zones?name={urllib.parse.quote(domain)}").get("result", [])
    if not zones:
        raise SystemExit(f"Cloudflare zone not found for {domain}")
    zone_id = zones[0]["id"]
    records = cf_request(token, "GET", f"/zones/{zone_id}/dns_records?per_page=200").get("result", [])
    obsolete = {f"{sub}.{domain}" for sub in OBSOLETE_SUBDOMAINS}
    ops = plan_dns_changes(desired_a, records, obsolete, prune=args.prune)

    if not ops:
        print(f"OK: Cloudflare DNS for *.{domain} is already in sync ({len(desired_a)} A records).")
        return 0

    for action, target, payload in ops:
        prefix = "[DRY-RUN] " if args.dry_run else ""
        print(f"{prefix}{action:6s} {payload['name']} -> {payload.get('content')}")
        if args.dry_run:
            continue
        if action == "CREATE":
            cf_request(token, "POST", f"/zones/{zone_id}/dns_records", payload)
        elif action == "UPDATE":
            cf_request(token, "PUT", f"/zones/{zone_id}/dns_records/{target}", payload)
        elif action == "DELETE":
            cf_request(token, "DELETE", f"/zones/{zone_id}/dns_records/{target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
