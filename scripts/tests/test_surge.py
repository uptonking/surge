#!/usr/bin/env python3
"""Offline unit tests for surge single-source @alias relays, adaptive buffers, DNS sync, and Clash merge."""
from __future__ import annotations

import importlib.util
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SURGE_ROOT = Path(__file__).resolve().parent.parent.parent


def load_mod(name: str, rel: str):
    if str(SURGE_ROOT / "scripts") not in sys.path:
        sys.path.insert(0, str(SURGE_ROOT / "scripts"))
    spec = importlib.util.spec_from_file_location(name, SURGE_ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_single_source_alias_and_multirelay_render() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        for d in ("nodes", "scripts/lib", "services/xray"):
            shutil.copytree(SURGE_ROOT / d, tmp / d)
        shutil.copy2(SURGE_ROOT / "config.env", tmp / "config.env")
        (tmp / ".node").write_text("surge\n")
        (tmp / ".secrets.env").write_text(
            "VLESS_UUID='11111111-1111-4111-8111-111111111111'\n"
            "REALITY_PRIVATE_KEY='priv_key'\n"
            "REALITY_PUBLIC_KEY='pub_key'\n"
            "HYSTERIA_PASSWORD='hy_pw'\n"
            "HYSTERIA_CF_DNS_TOKEN='cf_tok'\n"
        )
        # Override UPSTREAM_BAY_DOMAIN via CLI env to prove single-source re-targeting
        script = (
            f"set -eu; export SURGE_ROOT='{tmp}' DOMAIN_NAME='custom.example.org' UPSTREAM_BAY_DOMAIN='bay.example.net'; "
            f"cd '{tmp}'; . '{tmp}/scripts/lib/common.sh'; load_env; "
            f"render_template '{tmp}/services/xray/config.json.template' '{tmp}/rendered.json'; "
            f"printf '%s|%s|%s\\n' \"$NODE_HOST\" \"$HYSTERIA_TLS_MODE\" \"$XRAY_BUFFER_SIZE\""
        )
        res = subprocess.run(["sh", "-c", script], capture_output=True, text=True, check=True)
        host, tls_mode, buf_sz = res.stdout.strip().splitlines()[-1].split("|")
        assert host == "surge.custom.example.org", f"Unexpected NODE_HOST: {host}"
        assert tls_mode == "acme-dns"
        assert int(buf_sz) >= 1024, f"Expected tuned XRAY_BUFFER_SIZE >= 1024, got {buf_sz}"

        xray_cfg = json.loads((tmp / "rendered.json").read_text())
        assert xray_cfg["policy"]["levels"]["0"]["bufferSize"] == int(buf_sz)
        assert xray_cfg["inbounds"][0]["streamSettings"]["sockopt"]["tcpNoDelay"] is True
        inbounds = xray_cfg["inbounds"]
        assert len(inbounds) == 3, f"Expected VLESS + 2 relays on surge, got {len(inbounds)}"
        assert inbounds[1]["settings"] == {"address": "bayverge3.bay.example.net", "port": 8443, "network": "tcp"}
        assert inbounds[1]["streamSettings"]["sockopt"]["tcpNoDelay"] is True
        assert inbounds[2]["settings"] == {"address": "bayverge3.bay.example.net", "port": 443, "network": "udp"}
        assert xray_cfg["routing"]["rules"][0]["inboundTag"] == ["in-relay-0", "in-relay-1"]


def test_clash_sync_and_cloudflare_plan() -> None:
    mod = load_mod("surge_sync_clash", "scripts/sync-clash.py")
    cf_mod = load_mod("surge_sync_cf", "scripts/sync-cloudflare.py")
    from ruamel.yaml import YAML

    yaml = YAML()
    with tempfile.TemporaryDirectory() as td:
        cfg_file = Path(td) / "verge.yaml"
        seed = {
            "hosts": {
                "surge-relay.aichorage.de": "154.23.172.251",
                "bayverge3.aichorage.dpdns.org": "170.205.52.32",
            },
            "proxies": [
                {"name": "Surge-Relay", "type": "vless", "server": "surge-relay.aichorage.de", "port": 23112},
                {"name": "bayverge3", "type": "vless", "server": "bayverge3.aichorage.dpdns.org", "port": 8443},
                {"name": "Verge5-Hy2", "type": "hysteria2", "server": "verge5.aichorage.de", "port": 443},
                {"name": "Verge2", "type": "vless", "server": "verge2.aichorage.de", "port": 8443, "udp": False, "uuid": "u2", "servername": "www.yahoo.com", "reality-opts": {"public-key": "pk2", "short-id": "a3f1"}},
            ],
            "proxy-groups": [
                {"name": "Verge", "type": "select", "proxies": ["BAY-Fallback", "Surge-Relay", "bayverge3", "Verge5-Hy2", "DIRECT"]},
                {"name": "BAY-Fallback", "type": "fallback", "proxies": ["bayverge3", "DIRECT"]},
                {"name": "Surge-Auto", "type": "url-test", "proxies": ["Surge-Relay"]},
                {"name": "Surge-Cluster", "type": "load-balance", "proxies": ["Surge-Relay"]},
            ],
            "rules": ["DOMAIN,surge-relay.aichorage.de,DIRECT", "MATCH,Verge"],
        }
        with cfg_file.open("w") as f:
            yaml.dump(seed, f)

        profiles = mod.load_node_profiles(["surge"])
        assert profiles["surge"]["NODE_HOST"] == "surge.aichorage.de"
        secrets = {"surge": {"VLESS_UUID": "u-s", "REALITY_PUBLIC_KEY": "pk-s", "HYSTERIA_PASSWORD": "hp-s", "HYSTERIA_CF_DNS_TOKEN": "tok"}}
        bay = {
            "bayverge3.aichorage.dpdns.org": {
                "ip": "170.205.52.32", "vless_port": 8443, "hy2_port": 443,
                "vless_uuid": "u-b3", "reality_servername": "www.apple.com",
                "reality_public_key": "pk-b3", "reality_short_id": "sid3",
                "hy2_password": "hp3", "hy2_obfs_password": "op3", "hy2_hop_interval": 45,
            }
        }
        hosts_map, direct, relays, exp, bay_rel_names = mod.build_surge_entries(profiles, secrets, bay, seed)
        hosts_map["surge.aichorage.de"] = "154.23.172.251"
        assert exp["Surge-Relay"] == "170.205.52.32"
        assert bay_rel_names == {"Surge-Relay", "Surge-Relay-Hy2"}

        # Also test non-Bay external host:port relay inherits udp=False cleanly
        ext_prof = {"ext": {**profiles["surge"], "RELAYS": "Ext-Relay|vless|23199|80|verge2.aichorage.de:8443"}}
        _, _, ext_relays, _, ext_bay = mod.build_surge_entries(ext_prof, {"ext": secrets["surge"]}, bay, seed)
        assert ext_bay == set()
        assert ext_relays[0]["udp"] is False and "packet-encoding" not in ext_relays[0]

        mod.update_clash_yaml(
            cfg_file, shutil.which("true") or "/bin/true", hosts_map, direct + relays,
            {p["name"] for p in relays}, {"surge-relay.aichorage.de"}, bay_rel_names,
        )
        updated = yaml.load(cfg_file.read_text())
        g_by_name = {g["name"]: g for g in updated["proxy-groups"]}
        assert "BAY-Relay" in g_by_name
        assert list(g_by_name["BAY-Relay"]["proxies"]) == ["Surge-Relay-Hy2", "Surge-Relay"]
        assert "BAY-Relay" in g_by_name["Verge"]["proxies"]
        assert "surge-relay.aichorage.de" not in updated["hosts"]

        # Verify Cloudflare DNS planner
        ops = cf_mod.plan_dns_changes(
            {"surge.aichorage.de": "154.23.172.251", "stash1.aichorage.de": "156.238.254.181"},
            [
                {"id": "r1", "type": "A", "name": "surge.aichorage.de", "content": "154.23.172.251", "proxied": False},
                {"id": "r2", "type": "A", "name": "surge-relay.aichorage.de", "content": "154.23.172.251", "proxied": False},
            ],
            {"surge-relay.aichorage.de"},
            prune=True,
        )
        assert [o[0] for o in ops] == ["CREATE", "DELETE"]
        assert ops[0][1] == "stash1.aichorage.de" and ops[1][1] == "r2"


def main() -> int:
    test_single_source_alias_and_multirelay_render()
    test_clash_sync_and_cloudflare_plan()
    print("OK: surge single-source @alias rendering, adaptive buffers, DNS planner, and Clash merge passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
