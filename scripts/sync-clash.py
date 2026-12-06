#!/usr/bin/env python3
"""Sync surge direct + multi-relay proxies into Clash Meta YAML with live TCP+UDP verification."""
from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from ruamel.yaml import YAML
from ruamel.yaml.comments import CommentedSeq

SURGE_ROOT = Path(__file__).resolve().parent.parent
if str(SURGE_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(SURGE_ROOT / "scripts"))

from clash_verify import verify_proxies_live  # noqa: E402

BAY_ROOT = SURGE_ROOT.parent / "llm-hub-bay"
DEFAULT_CLASH_CFG = Path.home() / ".config/clash.meta/verge2609.yaml"
MIHOMO_CANDIDATES = [
    "/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo",
    shutil.which("mihomo") or "",
    shutil.which("verge-mihomo") or "",
]


def find_mihomo() -> str:
    for c in MIHOMO_CANDIDATES:
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            return c
    raise SystemExit("Unable to locate verge-mihomo or mihomo binary")


def inline_seq(items: list[Any]) -> CommentedSeq:
    seq = CommentedSeq(items)
    seq.fa.set_flow_style()
    return seq


def parse_env_text(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for tok in shlex.split(text, comments=True, posix=True):
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def load_node_profiles(nodes_filter: list[str] | None = None) -> dict[str, dict[str, str]]:
    base = parse_env_text((SURGE_ROOT / "config.env").read_text())
    profiles: dict[str, dict[str, str]] = {}
    for p in sorted((SURGE_ROOT / "nodes").glob("*.env")):
        if nodes_filter and p.stem not in nodes_filter:
            continue
        merged = dict(base)
        merged.update(parse_env_text(p.read_text()))
        nname = merged.get("NODE_NAME") or p.stem
        merged["NODE_NAME"] = nname
        if not merged.get("NODE_HOST"):
            merged["NODE_HOST"] = f"{nname}.{merged['DOMAIN_NAME']}"
        if not merged.get("DISPLAY_NAME"):
            merged["DISPLAY_NAME"] = nname[:1].upper() + nname[1:]
        profiles[p.stem] = merged
    return profiles


def resolve_relay_target(proto: str, target_spec: str, prof: dict[str, str]) -> tuple[str, int]:
    bay_dom = prof.get("UPSTREAM_BAY_DOMAIN", "aichorage.dpdns.org")
    def_port = int(prof.get("UPSTREAM_BAY_HY2_PORT", "443") if proto == "hy2" else prof.get("UPSTREAM_BAY_VLESS_PORT", "8443"))
    if target_spec.startswith("@"):
        alias = target_spec[1:]
        if ":" in alias:
            name, p_str = alias.rsplit(":", 1)
            return f"{name}.{bay_dom}", int(p_str)
        return f"{alias}.{bay_dom}", def_port
    host, _, p_str = target_spec.rpartition(":")
    if not host or not p_str:
        raise ValueError(f"Invalid relay target '{target_spec}'")
    return host, int(p_str)


def parse_relays(raw: str, prof: dict[str, str]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for line in raw.splitlines():
        line = re.sub(r"#.*", "", line).strip()
        if not line:
            continue
        for tok in line.split():
            parts = tok.split("|")
            if len(parts) != 5:
                raise ValueError(f"Invalid relay entry: {tok}")
            name, proto, pub_spec, lport, target = parts
            pub_port, _, hop = pub_spec.partition("/")
            thost, tport = resolve_relay_target(proto, target, prof)
            out.append(
                {
                    "name": name,
                    "proto": proto,
                    "public_port": int(pub_port),
                    "hop_ports": hop,
                    "listen_port": int(lport),
                    "target_host": thost,
                    "target_port": tport,
                }
            )
    return out


def fetch_remote_secrets(ssh_target: str) -> dict[str, str]:
    cmd = "if [ -f /opt/surge/.secrets.env ]; then cat /opt/surge/.secrets.env; fi"
    res = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", ssh_target, cmd],
        capture_output=True, text=True, check=True,
    )
    return parse_env_text(res.stdout)


def load_bay_context() -> tuple[dict[str, dict[str, Any]], str, str]:
    if not (BAY_ROOT / "inventory/group_vars/all/cluster.yml").exists():
        return {}, "", ""
    yaml = YAML()
    cluster_doc = yaml.load((BAY_ROOT / "inventory/group_vars/all/cluster.yml").read_text())
    imgs_doc = yaml.load((BAY_ROOT / "inventory/group_vars/all/images.yml").read_text())
    domain = cluster_doc["cluster"]["domain"]
    pdef = cluster_doc["cluster"]["proxy_defaults"]
    leader_name = cluster_doc["cluster"]["leader_node"]
    hy2_image = imgs_doc["images"]["hysteria"]

    def sops_load(rel: str) -> dict[str, Any]:
        raw = subprocess.check_output(["sops", "-d", str(BAY_ROOT / rel)], cwd=BAY_ROOT, text=True)
        return yaml.load(raw) or {}

    ep = sops_load("inventory/group_vars/all/nodes.sops.yml").get("node_endpoints", {})
    psec = sops_load("inventory/group_vars/all/proxies.sops.yml").get("proxy_secrets", {})
    targets: dict[str, dict[str, Any]] = {}
    for nname, nd in cluster_doc["nodes"].items():
        fqdn = f"{nd['proxy_name']}.{domain}"
        sec = psec.get(nname, {})
        targets[fqdn] = {
            "ip": ep.get(nname, {}).get("public_ip", ""),
            "vless_port": int(pdef["vless_port"]),
            "hy2_port": int(pdef["hy2_port"]),
            "vless_uuid": sec.get("vless_uuid", ""),
            "reality_servername": pdef["reality_servername"],
            "reality_public_key": sec.get("reality_public_key", ""),
            "reality_short_id": sec.get("reality_short_id", ""),
            "hy2_password": sec.get("hy2_password", ""),
            "hy2_obfs_password": sec.get("hy2_obfs_password", ""),
            "hy2_hop_interval": int(pdef.get("hy2_hop_interval", 45)),
        }
    return targets, ep.get(leader_name, {}).get("public_ip", ""), hy2_image


def resolve_ipv4(host: str, fallback: str = "") -> str:
    try:
        ipaddress.IPv4Address(host)
        return host
    except Exception:
        pass
    try:
        infos = socket.getaddrinfo(host, None, socket.AF_INET, socket.SOCK_STREAM)
        if infos:
            return str(infos[0][4][0])
    except Exception:
        pass
    return fallback


def build_surge_entries(
    profiles: dict[str, dict[str, str]],
    secrets_by_node: dict[str, dict[str, str]],
    bay_targets: dict[str, dict[str, Any]],
    existing_cfg: dict[str, Any],
) -> tuple[dict[str, str], list[dict[str, Any]], list[dict[str, Any]], dict[str, str], set[str]]:
    existing_hosts = {str(k): str(v) for k, v in (existing_cfg.get("hosts") or {}).items()}
    existing_by_hostport: dict[tuple[str, int, str], dict[str, Any]] = {}
    for p in existing_cfg.get("proxies") or []:
        if isinstance(p, dict) and p.get("server") and p.get("port") and p.get("type"):
            existing_by_hostport[(str(p["server"]), int(p["port"]), str(p["type"]))] = dict(p)

    hosts_map: dict[str, str] = {}
    direct_proxies: list[dict[str, Any]] = []
    relay_proxies: list[dict[str, Any]] = []
    expected_egress: dict[str, str] = {}
    bay_relay_names: set[str] = set()

    for nname, prof in profiles.items():
        sec = secrets_by_node[nname]
        fqdn = prof["NODE_HOST"]
        dname = prof["DISPLAY_NAME"]
        ip = resolve_ipv4(fqdn, existing_hosts.get(fqdn, ""))
        if ip:
            hosts_map[fqdn] = ip

        short_id = prof["REALITY_SHORT_IDS"].split(",")[0].strip()
        if prof.get("XRAY_ENABLE", "1") == "1":
            udp_en = prof.get("UDP_DISABLE", "1") != "1"
            v_entry: dict[str, Any] = {
                "name": dname,
                "type": "vless",
                "server": fqdn,
                "port": int(prof["PUBLIC_VLESS_PORT"]),
                "uuid": sec["VLESS_UUID"],
                "network": "tcp",
                "udp": udp_en,
                "tls": True,
                "servername": prof["REALITY_SNI"],
                "flow": "xtls-rprx-vision",
                "client-fingerprint": prof["REALITY_FINGERPRINT"],
                "reality-opts": {"public-key": sec["REALITY_PUBLIC_KEY"], "short-id": short_id},
                "ip-version": "ipv4",
                "tfo": False,
            }
            if udp_en:
                v_entry["packet-encoding"] = "xudp"
            direct_proxies.append(v_entry)
            if ip:
                expected_egress[dname] = ip

        if prof.get("HYSTERIA_ENABLE", "0") == "1":
            pub_hy = int(prof["PUBLIC_HYSTERIA_PORT"])
            hop = prof.get("HYSTERIA_HOP_PORTS", "").strip()
            hy_entry: dict[str, Any] = {
                "name": f"{dname}-Hy2",
                "type": "hysteria2",
                "server": fqdn,
                "port": pub_hy,
                "password": sec["HYSTERIA_PASSWORD"],
                "sni": prof.get("HYSTERIA_SNI") or fqdn,
                "skip-cert-verify": not bool(sec.get("HYSTERIA_CF_DNS_TOKEN")),
                "udp": True,
                "ip-version": "ipv4",
                "alpn": inline_seq(["h3"]),
            }
            if hop:
                hy_entry["ports"] = hop if str(pub_hy) in hop else f"{pub_hy},{hop}"
                hy_entry["hop-interval"] = int(prof.get("HYSTERIA_HOP_INTERVAL", "60"))
            if prof.get("HYSTERIA_OBFS") == "salamander" and sec.get("HYSTERIA_OBFS_PASSWORD"):
                hy_entry["obfs"] = "salamander"
                hy_entry["obfs-password"] = sec["HYSTERIA_OBFS_PASSWORD"]
            direct_proxies.append(hy_entry)
            if ip:
                expected_egress[hy_entry["name"]] = ip

        for rel in parse_relays(prof.get("RELAYS", ""), prof):
            thost, tport = str(rel["target_host"]), int(rel["target_port"])
            tgt = bay_targets.get(thost)
            if tgt:
                bay_relay_names.add(rel["name"])
            if rel["proto"] == "vless":
                if tgt:
                    uuid, sni = tgt["vless_uuid"], tgt["reality_servername"]
                    pbk, sid = tgt["reality_public_key"], tgt["reality_short_id"]
                    exp_ip, udp_ok = tgt["ip"], True
                else:
                    ex = existing_by_hostport.get((thost, tport, "vless"), {})
                    ropts = ex.get("reality-opts") or {}
                    uuid, sni = ex["uuid"], ex["servername"]
                    pbk, sid = ropts["public-key"], ropts["short-id"]
                    exp_ip = resolve_ipv4(thost, existing_hosts.get(thost, ""))
                    udp_ok = bool(ex.get("udp", True))
                rv_entry: dict[str, Any] = {
                    "name": rel["name"],
                    "type": "vless",
                    "server": fqdn,
                    "port": int(rel["public_port"]),
                    "uuid": uuid,
                    "network": "tcp",
                    "udp": udp_ok,
                    "tls": True,
                    "servername": sni,
                    "flow": "xtls-rprx-vision",
                    "client-fingerprint": "chrome",
                    "reality-opts": {"public-key": pbk, "short-id": sid},
                    "ip-version": "ipv4",
                    "tfo": False,
                }
                if udp_ok:
                    rv_entry["packet-encoding"] = "xudp"
                relay_proxies.append(rv_entry)
                if exp_ip:
                    expected_egress[rel["name"]] = exp_ip
            elif rel["proto"] == "hy2" and tgt:
                pub_r = int(rel["public_port"])
                hy_rel: dict[str, Any] = {
                    "name": rel["name"],
                    "type": "hysteria2",
                    "server": fqdn,
                    "port": pub_r,
                    "password": tgt["hy2_password"],
                    "obfs": "salamander",
                    "obfs-password": tgt["hy2_obfs_password"],
                    "alpn": inline_seq(["h3"]),
                    "skip-cert-verify": False,
                    "udp": True,
                    "ip-version": "ipv4",
                    "sni": thost,
                }
                if rel["hop_ports"]:
                    hy_rel["ports"] = f"{pub_r},{rel['hop_ports']}"
                    hy_rel["hop-interval"] = tgt["hy2_hop_interval"]
                relay_proxies.append(hy_rel)
                if tgt["ip"]:
                    expected_egress[rel["name"]] = tgt["ip"]

    return hosts_map, direct_proxies, relay_proxies, expected_egress, bay_relay_names


def update_clash_yaml(
    cfg_path: Path,
    mihomo_bin: str,
    hosts_map: dict[str, str],
    managed_proxies: list[dict[str, Any]],
    all_possible_relay_names: set[str],
    obsolete_domains: set[str],
    bay_relay_names: set[str] | None = None,
) -> str:
    yaml = YAML()
    yaml.preserve_quotes = True
    yaml.width = 4096
    data = yaml.load(cfg_path.read_text())

    hosts = data.setdefault("hosts", {})
    for d in obsolete_domains:
        hosts.pop(d, None)
    for fqdn, ip in hosts_map.items():
        hosts[fqdn] = ip

    managed_names = {p["name"] for p in managed_proxies}
    drop_names = managed_names | all_possible_relay_names
    existing_proxies = [
        p for p in data.setdefault("proxies", [])
        if not (isinstance(p, dict) and str(p.get("name", "")) in drop_names)
    ]
    bay_idx = next((i for i, p in enumerate(existing_proxies) if isinstance(p, dict) and str(p.get("name", "")).startswith("bayverge")), None)
    data["proxies"] = (existing_proxies[:bay_idx] + managed_proxies + existing_proxies[bay_idx:]) if bay_idx is not None else (managed_proxies + existing_proxies)

    relay_hy2 = [p["name"] for p in managed_proxies if p.get("type") == "hysteria2" and "Relay" in p["name"]]
    direct_hy2 = [p["name"] for p in managed_proxies if p.get("type") == "hysteria2" and "Relay" not in p["name"]]
    relay_vless = [p["name"] for p in managed_proxies if p.get("type") == "vless" and "Relay" in p["name"]]
    direct_vless = [p["name"] for p in managed_proxies if p.get("type") == "vless" and "Relay" not in p["name"]]
    ordered_surge = relay_hy2 + direct_hy2 + relay_vless + direct_vless
    bay_rel_ordered = [n for n in (relay_hy2 + relay_vless) if not bay_relay_names or n in bay_relay_names]

    groups = [g for g in data.setdefault("proxy-groups", []) if not (isinstance(g, dict) and g.get("name") == "BAY-Relay")]
    if bay_rel_ordered:
        bay_rel_group = {
            "name": "BAY-Relay",
            "type": "url-test",
            "proxies": inline_seq(bay_rel_ordered),
            "url": "http://cp.cloudflare.com/generate_204",
            "interval": 180,
            "tolerance": 30,
        }
        g_idx = {g["name"]: i for i, g in enumerate(groups) if isinstance(g, dict) and "name" in g}
        ins_at = g_idx.get("BAY-Fallback", g_idx.get("Surge-Auto", len(groups)))
        groups.insert(ins_at, bay_rel_group)
    data["proxy-groups"] = groups

    select_with_relay_grp = {"Verge", "AI服务", "流媒体", "社交媒体", "谷歌服务", "苹果服务", "电报消息", "游戏平台"}
    for g in groups:
        if not isinstance(g, dict):
            continue
        gname = g.get("name")
        if gname in ("Surge-Auto", "Surge-Cluster"):
            g["proxies"] = inline_seq(ordered_surge)
            continue
        if gname not in (select_with_relay_grp | {"故障转移", "FastBack", "自动选择", "广告拦截"}):
            continue
        plist = [x for x in g.get("proxies", []) if str(x) not in (drop_names | {"BAY-Relay"})]
        if bay_rel_ordered and gname in select_with_relay_grp:
            b_idx = plist.index("BAY-Fallback") if "BAY-Fallback" in plist else (1 if plist else 0)
            plist.insert(b_idx, "BAY-Relay")
        bay_pos = next((i for i, x in enumerate(plist) if str(x).startswith("bayverge")), len(plist))
        if gname == "苹果服务":
            ins = [n for n in ordered_surge if n.startswith("Surge")]
        elif gname == "广告拦截":
            ins = [n for n in ["Surge-Hy2", "Surge"] if n in ordered_surge]
        else:
            ins = ordered_surge
        plist[bay_pos:bay_pos] = ins
        g["proxies"] = inline_seq(plist)

    top_rules = [f"DOMAIN,{fqdn},DIRECT" for fqdn in sorted(hosts_map)]
    ip_rules = [f"IP-CIDR,{ip}/32,DIRECT,no-resolve" for ip in sorted(set(hosts_map.values()))]
    managed_rule_set = set(top_rules + ip_rules) | {f"DOMAIN,{d},DIRECT" for d in obsolete_domains}
    cleaned = [r for r in data.get("rules", []) if not (isinstance(r, str) and r in managed_rule_set)]
    data["rules"] = top_rules + ip_rules + cleaned

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    bak = cfg_path.with_name(f"{cfg_path.name}.bak.{stamp}")
    shutil.copy2(cfg_path, bak)
    for old_bak in sorted(cfg_path.parent.glob(f"{cfg_path.name}.bak.20*"), key=lambda p: p.stat().st_mtime, reverse=True)[3:]:
        old_bak.unlink(missing_ok=True)

    tmp_out = cfg_path.with_suffix(".yaml.tmp")
    with tmp_out.open("w") as f:
        yaml.dump(data, f)
    subprocess.run([mihomo_bin, "-t", "-d", str(cfg_path.parent), "-f", str(tmp_out)], check=True)
    os.replace(tmp_out, cfg_path)
    try:
        req = urllib.request.Request(
            "http://127.0.0.1:9090/configs?force=true",
            data=json.dumps({"path": str(cfg_path)}).encode(),
            headers={"Content-Type": "application/json"},
            method="PUT",
        )
        urllib.request.urlopen(req, timeout=3).read()
    except Exception:
        pass
    return f"UPDATED {cfg_path} (backup: {bak.name})"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default=str(DEFAULT_CLASH_CFG))
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--nodes", nargs="*")
    args = parser.parse_args()

    cfg_path = Path(args.config)
    mihomo_bin = find_mihomo()
    yaml = YAML()
    existing_cfg = yaml.load(cfg_path.read_text())

    profiles = load_node_profiles(args.nodes or None)
    secrets_by_node = {n: fetch_remote_secrets(p["SSH_TARGET"]) for n, p in profiles.items()}
    bay_targets, peer_ip, hy2_image = load_bay_context()
    hosts_map, direct_proxies, relay_proxies, expected_egress, bay_relay_names = build_surge_entries(
        profiles, secrets_by_node, bay_targets, existing_cfg
    )
    all_possible_relays = {p["name"] for p in relay_proxies} | {"Surge1-Relay"}
    kept_direct, kept_relays = verify_proxies_live(
        mihomo_bin, hosts_map, direct_proxies, relay_proxies, expected_egress, peer_ip=peer_ip, hy2_image=hy2_image
    )
    if args.verify_only:
        print("VERIFY ONLY SUCCEEDED")
        return 0
    obsolete = {"surge-relay.aichorage.de", "stash1-relay.aichorage.de", "surging1-relay.aichorage.de", "surge1-relay.aichorage.de"}
    print(update_clash_yaml(cfg_path, mihomo_bin, hosts_map, kept_direct + kept_relays, all_possible_relays, obsolete, bay_relay_names))
    return 0


if __name__ == "__main__":
    sys.exit(main())
