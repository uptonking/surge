# surge — Lightweight Multi-OS VLESS+Reality+Vision, Hysteria2 & Multi-Relay Stack

Zero-Docker, high-performance proxy and multi-relay automation stack for dedicated and NAT/LXC Linux VPS nodes running **Debian/Ubuntu (`systemd`)** or **Alpine Linux (`OpenRC`)**.

- **Direct VLESS+Reality+Vision (`XRAY_ENABLE=1`)**: `xray-core` (`v26.6.27`, ~20–25 MiB RSS) with adaptive `bufferSize` (`1–4 MiB`), `tcpNoDelay` + `tcpFastOpen`, BBR, and in-memory `serveStale` IPv4 DNS caching.
- **Direct Hysteria2 QUIC (`HYSTERIA_ENABLE=1`)**: `hysteria` (`v2.13.0`) over UDP with BBR congestion control, `iptables -t nat PREROUTING` `--dst-type LOCAL` port hopping (`HYSTERIA_HOP_PORTS`), Salamander obfuscation (`HYSTERIA_OBFS=salamander` where NAT gateways drop raw QUIC), explicit IPv4 `1.1.1.1:53` resolver + `outbounds.direct.mode: 4`, and ACME DNS-01 (`HYSTERIA_CF_DNS_TOKEN`).
- **Single-Source Multi-Relay Engine (`RELAYS`)**: Native Xray `dokodemo-door` zero-copy TCP (+XUDP) and UDP relays supporting `@bayvergeX` upstream cluster shorthand as well as arbitrary `host:port` targets, with `/etc/hosts` IPv4 pinning refreshed every 2 minutes by `surge-watchdog`.
- **Clean Secret Separation**: Per-node secrets live exclusively in gitignored `/opt/surge/.secrets.env` (`0600`).

---

## Cluster Topology (`*.aichorage.de` → `llm-hub-bay`)

| Node | Hostname | Direct Proxies | Relays (`RELAYS`) |
| :--- | :--- | :--- | :--- |
| `surge` | `surge.aichorage.de` | `Surge` (`:443/tcp`), `Surge-Hy2` (`:443,20000-30000/udp`) | `Surge-Relay` (`:23112/tcp` → `@bayverge3`), `Surge-Relay-Hy2` (`:23113,31000-31100/udp` → `@bayverge3`) |
| `surging` | `surging.aichorage.de` | `Surging` (`23101→:443/tcp`) | `Surging-Relay` (`23102→:80/tcp` → `@bayverge2`), `Surging-Relay-Hy2` (`23102→:80/udp` → `@bayverge2`) |
| `surging1` | `surging1.aichorage.de` | `Surging1` (`23191→:443/tcp`) | `Surging1-Relay` (`23192→:80/tcp` → `@bayverge5`), `Surging1-Relay-Hy2` (`23192→:80/udp` → `@bayverge5`) |
| `stash1` | `stash1.aichorage.de` | `Stash1` (`23111→:443/tcp`), `Stash1-Hy2` (`23116-23119→:80/udp`, salamander) | `Stash1-Relay` (`23112→:80/tcp` → `@bayverge4`) |
| `stash2` | `stash2.aichorage.de` | `Stash2` (`23121→:443/tcp`), `Stash2-Hy2` (`23126-23129→:80/udp`, salamander) | Ready for future `RELAYS` entries |

---

## Adding or Retargeting Relays / Domains

1. **Change domains or upstream ports globally** in `config.env` (`DOMAIN_NAME`, `UPSTREAM_BAY_DOMAIN`, `UPSTREAM_BAY_VLESS_PORT`, `UPSTREAM_BAY_HY2_PORT`).
2. **Add or retarget relays** in `nodes/<node>.env`:
   ```sh
   # Format: <name>|<proto:vless|hy2>|<public_port>[/<hop_range>]|<listen_port>|<@bayvergeX|host:port>
   RELAYS="
     Surge-Relay|vless|23112|23112|@bayverge3
     Surge-Relay-Hy2|hy2|23113/31000-31100|23113|@bayverge3
   "
   ```
3. **Deploy & update Clash Meta**:
   ```bash
   make deploy NODES="surge"
   make clash
   ```

---

## Day-2 Operations (`Makefile`)

```bash
make lint                       # Enforce <600 LOC limit, shellcheck & POSIX sh syntax
make test                       # Run offline @alias render, DNS plan & Clash merge tests
make dns                        # Reconcile canonical *.aichorage.de A records & prune *-relay
make deploy                     # Parallel sync & deploy across all 5 surge VPS nodes
make status                     # Parallel live status, sockets, relays & RSS memory
make clash                      # Verify TCP+UDP egress via Mihomo & update verge2609.yaml
make verify                     # Parallel remote node self-tests + live TCP+UDP verification
```
