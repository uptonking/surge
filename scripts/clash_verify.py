#!/usr/bin/env python3
"""Live Mihomo HTTP egress, IPv6 leak, and SOCKS5 UDP/XUDP datagram verifier for surge."""
from __future__ import annotations

import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

from ruamel.yaml import YAML


def detect_physical_interface() -> str | None:
    if sys.platform != "darwin":
        return None
    try:
        out = subprocess.check_output(["route", "-n", "get", "default"], text=True, timeout=3)
    except Exception:
        return None
    for line in out.splitlines():
        if "interface:" in line:
            iface = line.split("interface:", 1)[1].strip()
            if iface and not iface.startswith("utun"):
                return iface
    return None


def socks5_udp_dns_probe(socks_port: int, timeout: float = 5.0) -> tuple[bool, int]:
    """Send a real RFC1928 SOCKS5 UDP ASSOCIATE DNS query to 1.1.1.1:53 and verify A-record reply."""
    tcp = socket.create_connection(("127.0.0.1", socks_port), timeout=timeout)
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.settimeout(timeout)
    try:
        tcp.sendall(b"\x05\x01\x00")
        if tcp.recv(2) != b"\x05\x00":
            return False, 0
        tcp.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
        hdr = tcp.recv(4)
        if len(hdr) < 4 or hdr[1] != 0x00:
            return False, 0
        atyp = hdr[3]
        if atyp == 1:
            addr = socket.inet_ntoa(tcp.recv(4))
        elif atyp == 3:
            ln = tcp.recv(1)[0]
            addr = tcp.recv(ln).decode()
        else:
            addr = socket.inet_ntop(socket.AF_INET6, tcp.recv(16))
        port = struct.unpack("!H", tcp.recv(2))[0]
        if addr in ("0.0.0.0", "::"):
            addr = "127.0.0.1"
        dns_q = (
            b"\xca\xfe\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
            b"\x07example\x03com\x00\x00\x01\x00\x01"
        )
        pkt = b"\x00\x00\x00\x01" + socket.inet_aton("1.1.1.1") + struct.pack("!H", 53) + dns_q
        t0 = time.monotonic()
        udp.sendto(pkt, (addr, port))
        resp, _ = udp.recvfrom(2048)
        rtt = int((time.monotonic() - t0) * 1000)
        if len(resp) > 22 and resp[10:12] == b"\xca\xfe" and (resp[13] & 0x0F) == 0:
            ancount = struct.unpack("!H", resp[16:18])[0]
            return ancount >= 1, rtt
        return False, 0
    except Exception:
        return False, 0
    finally:
        udp.close()
        tcp.close()


def peer_probe_hy2_direct(
    p: dict[str, Any], hosts_map: dict[str, str], exp_ip: str, peer_ip: str, hy2_image: str
) -> bool:
    if not peer_ip or not hy2_image:
        return False
    fqdn = str(p["server"])
    connect_ip = hosts_map.get(fqdn, fqdn)
    obfs_block = ""
    if p.get("obfs") == "salamander" and p.get("obfs-password"):
        obfs_block = f"obfs:\n  type: salamander\n  salamander:\n    password: {p['obfs-password']}\n"
    insecure_line = "  insecure: true\n" if p.get("skip-cert-verify") else ""
    script = (
        f"cat >/tmp/hy2s.yaml <<'EOF'\n"
        f"server: {connect_ip}:{p['port']}\n"
        f"tls:\n  sni: {p.get('sni', fqdn)}\n{insecure_line}"
        f"auth: {p['password']}\n{obfs_block}"
        f"socks5:\n  listen: 127.0.0.1:18091\nEOF\n"
        f"docker run --rm --network host -v /tmp/hy2s.yaml:/tmp/hy2s.yaml:ro {hy2_image} "
        f"client -c /tmp/hy2s.yaml >/dev/null 2>&1 &\n"
        f"pid=$!; sleep 2.5\n"
        f"ip4=$(curl -fsS --max-time 6 -x socks5h://127.0.0.1:18091 https://api64.ipify.org 2>/dev/null || echo ERR)\n"
        f"ip6=$(curl -fsS --max-time 4 -x socks5h://127.0.0.1:18091 https://api6.ipify.org 2>/dev/null || echo '')\n"
        f"kill $pid 2>/dev/null || true; rm -f /tmp/hy2s.yaml\n"
        f"printf '%s|%s\\n' \"$ip4\" \"$ip6\""
    )
    res = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", f"root@{peer_ip}", script],
        capture_output=True, text=True, check=False,
    )
    last = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else "ERR|"
    ip4, _, ip6 = last.partition("|")
    ok = (ip4 == exp_ip if exp_ip else ip4 != "ERR") and not ip6
    print(f"{'PEER OK  ' if ok else 'PEER FAIL'} {p['name']:<18s} ipv4={ip4:<16s} expected={exp_ip:<16s} ip6={'LEAK' if ip6 else 'BLOCKED'}")
    return ok


def verify_proxies_live(
    mihomo_bin: str,
    hosts_map: dict[str, str],
    direct_proxies: list[dict[str, Any]],
    relay_proxies: list[dict[str, Any]],
    expected_egress: dict[str, str],
    peer_ip: str = "",
    hy2_image: str = "",
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    all_proxies = direct_proxies + relay_proxies
    phys_if = detect_physical_interface()
    probe_proxies = [{**dict(p), "interface-name": phys_if} if phys_if else dict(p) for p in all_proxies]
    listeners = [
        {"name": f"eg-{i}", "type": "mixed", "port": 19320 + i, "listen": "127.0.0.1", "udp": True, "proxy": p["name"]}
        for i, p in enumerate(probe_proxies)
    ]

    with tempfile.TemporaryDirectory(prefix="surge-mihomo-") as tmpdir:
        tmp = Path(tmpdir)
        cfg = {
            "log-level": "silent",
            "ipv6": False,
            "hosts": hosts_map,
            "dns": {"enable": True, "ipv6": False, "use-hosts": True, "enhanced-mode": "normal", "nameserver": ["223.5.5.5", "1.1.1.1"]},
            "listeners": listeners,
            "proxies": probe_proxies,
        }
        cfg_file = tmp / "verify.yaml"
        yaml = YAML()
        with cfg_file.open("w") as f:
            yaml.dump(cfg, f)

        proc = subprocess.Popen([mihomo_bin, "-d", str(tmp), "-f", str(cfg_file)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            time.sleep(1.8)
            relay_names = {p["name"] for p in relay_proxies}
            kept_relays: list[dict[str, Any]] = []
            failures: list[str] = []
            for idx, p in enumerate(all_proxies):
                name = p["name"]
                port = 19320 + idx
                exp_ip = expected_egress.get(name, "")
                want_udp = bool(p.get("udp"))
                ok, ip4, ip6_leak, ms, udp_ok, udp_ms = False, "ERR", False, 0, not want_udp, 0
                for attempt in range(2):
                    t0 = time.monotonic()
                    r4 = subprocess.run(
                        ["curl", "-fsS", "--max-time", "8", "-x", f"http://127.0.0.1:{port}", "https://api64.ipify.org"],
                        capture_output=True, text=True, check=False,
                    )
                    ms = int((time.monotonic() - t0) * 1000)
                    r6 = subprocess.run(
                        ["curl", "-fsS", "--max-time", "4", "-x", f"http://127.0.0.1:{port}", "https://api6.ipify.org"],
                        capture_output=True, text=True, check=False,
                    )
                    ip4 = r4.stdout.strip() if r4.returncode == 0 else f"ERR({r4.returncode})"
                    ip6_leak = r6.returncode == 0 and bool(r6.stdout.strip())
                    if want_udp and r4.returncode == 0:
                        udp_ok, udp_ms = socks5_udp_dns_probe(port)
                    ok = r4.returncode == 0 and (not exp_ip or ip4 == exp_ip) and not ip6_leak and udp_ok
                    if ok:
                        break
                    if attempt == 0:
                        time.sleep(1.0)
                best_effort = name in relay_names and p.get("type") == "hysteria2"
                udp_tag = f"udp=OK({udp_ms}ms)" if (want_udp and udp_ok) else ("udp=FAIL" if want_udp else "udp=OFF")
                if not ok and not best_effort and p.get("type") == "hysteria2" and peer_ip:
                    print(f"LOCAL ERR {name:<18s} ipv4={ip4:<16s} -> trying peer VPS Hysteria2 check...")
                    ok = peer_probe_hy2_direct(p, hosts_map, exp_ip, peer_ip, hy2_image)
                else:
                    label = "OK  " if ok else ("SKIP" if best_effort else "FAIL")
                    print(f"{label} {name:<18s} ipv4={ip4:<16s} expected={exp_ip:<16s} http={ms}ms {udp_tag}")
                if ok and name in relay_names:
                    kept_relays.append(p)
                elif not ok and not best_effort:
                    failures.append(f"{name}: ipv4={ip4} expected={exp_ip} ip6_leak={ip6_leak} {udp_tag}")
            if failures:
                raise SystemExit("Surge proxy/relay verification failed:\n  " + "\n  ".join(failures))
            return direct_proxies, kept_relays
        finally:
            proc.terminate()
            proc.wait(timeout=5)
