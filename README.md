# OpenWrt Per-Device DoH with Local `.lan` Resolution

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![OpenWrt](https://img.shields.io/badge/OpenWrt-23.05%2B-blue.svg)](https://openwrt.org/)

Per-device DNS-over-HTTPS (DoH) routing suite for OpenWrt routers (`fw4`/nftables). Routes each static client's DNS queries to dedicated upstream AdGuard Home endpoints while preserving local `.lan` and bare-hostname resolution, zero-flash-write RAM failover, IPv6/DoT/DDR leak prevention, MT7621 IRQ/RPS + hardware offload tuning, and IPv6 UPnP/PCP pinhole preservation.

## Features

- **Per-Device DoH Routing**: Intercepts port `53` DNS traffic per static DHCP lease (`fw4` `dstnat_lan`) and routes it through a dedicated `https-dns-proxy` instance (`/dns-query/<device>`) with IPv6-first bootstrap DNS. Devices listed in `EXCLUDE_OCTETS` (e.g., IoT bulbs) fall back to `doh_default` (`/home`) to save RAM.
- **Local `.lan` & Bare Hostname Resolution**: Per-device `dnsmasq` forwarders (`192.168.0.1:6000 + octet`, `cachesize=200`, `domainneeded=0`) forward bare names (`//127.0.0.1#53`), `/lan/`, and reverse PTR queries directly to `main` `dnsmasq` (`127.0.0.1#53`), with `rebind_protection='0'` for AdGuard Home compatibility.
- **Canary & DDR Blocking**: Returns local `NXDOMAIN` for `use-application-dns.net`, `mask.icloud.com`, `mask-h2.icloud.com`, and `/_dns.resolver.arpa/` (RFC 9462 DDR).
- **Zero-Flash-Write Failover Watchdog**: `S18doh-init` seeds `/tmp/doh/main.servers` before `dnsmasq` starts (`ujail`-compatible); `S95doh-watchdog` probes primary DoH (`FAIL_THRESHOLD=3`, IPv4 + IPv6 `pppoe-wan` connectivity check), swaps `/tmp/doh/main.servers` in place + sends `SIGHUP` via `ubus`, and installs a transient `table inet doh_failover` (`priority dstnat - 1`) to redirect LAN `:53` to Google DoH (`127.0.0.1#5054`) without touching flash.
- **Leak Prevention**: Rejects outbound IPv6 port `53` (`block_ipv6_dns`, `block_ipv6_dns_fwd`), disables IPv6 DNS advertisements in `odhcpd` (`dns_service='0'`), and rejects DNS-over-TLS (`853`) on both IPv4 and IPv6.
- **Automated UCI Sync**: `auto-doh-sync.sh` reacts to DHCP config changes (`procd` trigger + `rc.local`), syncs `odhcpd`, `https-dns-proxy`, `dnsmasq` `fwd_*`, and `firewall`, cleans up stale tmpfs artifacts, and hashes `dhcp.fwd_*` to heal manual edits.
- **AdGuard IPv4/IPv6 Rewrite Sync**: `ucode`-powered `adguard-rewrite-sync.sh` syncs `name.lan` (IPv4) and `name.web` (IPv6, canonical RFC 5952 `/64` matching with EUI-64 stability preservation) via hourly cron and `95-adguard-rewrite` (`ifup`/`ifupdate` on `wan`, `wan_6`, `wan6`, `lan`).
- **Hardware Offload, IRQ/RPS & Zram**: Pins Ethernet/MT7915E IRQs, NAPI/`mt76-tx` kthreads, and RPS/RFS (`irq-rps-tune.sh`, `90-irq-rps`, `90-wlan-post-up` keeping bridged AP interfaces in `fw4` `flowtable ft`), preserves `miniupnpd` IPv6 pinholes across `fw4 reload` (`firewall.miniupnpd-reload`), and tunes `zram-swap` (`lzo-rle` + `vm.page-cluster=0`).

## Quick Start

```bash
git clone https://github.com/possessed1911/OpenWRT_DoH.git
cd OpenWRT_DoH

# 1. Bootstrap environment and validate scripts
./setup.sh

# 2. Configure your environment
cp .env.example .env
# Edit .env with your AdGuard Home URL and credentials

# 3. Deploy to router over SSH
./setup.sh --deploy
```

See [CLAUDE.md](CLAUDE.md) for detailed commands, service management, and architecture.

## Architecture

- **Main `dnsmasq` (`127.0.0.1:53`, `::1:53`, `192.168.0.1:53`)**: Handles DHCPv4 (`192.168.0.50–199`, `2h`), static leases, `.lan`/PTR resolution, and reads upstreams from `/tmp/doh/main.servers` (`127.0.0.1#5000` primary, `127.0.0.1#5054` backup).
- **Per-device `dnsmasq` forwarders (`192.168.0.1:6000 + octet`)**:
  - Intercepts port `53` per static host via `firewall` DNAT (`doh_<octet>`), with `doh_default` (`src_dip !192.168.0.1`) catching remaining LAN hosts to `:53`.
  - Forwards `//`, `/lan/`, and `/0.168.192.in-addr.arpa/` to `127.0.0.1#53` (`domainneeded='0'`).
  - Blocks `use-application-dns.net`, `mask.icloud.com`, `mask-h2.icloud.com`, and `_dns.resolver.arpa`.
  - Forwards external queries to `127.0.0.1:5000 + octet` with `127.0.0.1#5054` (`dns.google`) as backup (`strictorder='1'`, `cachesize='200'`).
- **`https-dns-proxy` (`127.0.0.1:5000 + octet`)**: Proxies each device's DNS to `https://adgh.example.com/dns-query/<device>` using IPv6-first bootstrap DNS and `notrack_dns='1'`.

## Prerequisites

- **OpenWrt 23.05 or newer** (tested on OpenWrt 25.12.6, kernel 6.12) with `fw4` (`nftables`).
- Required packages on the router:
  - `https-dns-proxy`
  - `dnsmasq-full` (or `dnsmasq`)
  - `ucode`
  - `uclient-fetch`
  - `util-linux-flock`
  - `jsonfilter`
  - `bind-tools` (`nslookup`)
  - Optional: `zram-swap` (`kmod-zram`, `kmod-lib-lzo`, `kmod-crypto-acompress`)

## Configuration

Copy `.env.example` to `.env` to configure deployment and credentials:

```bash
cp .env.example .env
```

| Variable | Description | Default |
|---|---|---|
| `ADGH_URL` | AdGuard Home base API URL | `https://adgh.example.com` |
| `ADGH_USER` | AdGuard Home admin user | `REDACTED` |
| `ADGH_PASS` | AdGuard Home admin password | `REDACTED` |
| `LAN_IP` | Router LAN IP address | `192.168.0.1` |
| `ADGUARD_URL` | Base DoH query URL | `https://adgh.example.com/dns-query` |

## Repository Files

- [`etc/auto-doh-sync.sh`](etc/auto-doh-sync.sh) — Core sync engine: parses static DHCP leases (with `EXCLUDE_OCTETS`) and generates `https-dns-proxy`, `dnsmasq` `fwd_*`, and `firewall` configs.
- [`etc/doh-common.sh`](etc/doh-common.sh) — Shared library for `flock` locking, redirect enumeration, and in-place `/tmp/doh/main.servers` + `table inet doh_failover` switching.
- [`etc/adguard-rewrite-sync.sh`](etc/adguard-rewrite-sync.sh) — `ucode`-backed sync of `name.lan` (IPv4) and `name.web` (IPv6) rewrites to AdGuard Home.
- [`usr/bin/doh-watchdog.sh`](usr/bin/doh-watchdog.sh) — `procd` watchdog for DoH health checks (`FAIL_THRESHOLD=3`, IPv4 + IPv6 WAN check) and zero-flash failover.
- [`etc/init.d/doh-init`](etc/init.d/doh-init) — `S18` boot init script seeding `/tmp/doh/main.servers` for `ujail`.
- [`etc/init.d/doh-watchdog`](etc/init.d/doh-watchdog) — `S95` `procd` service init script with `dhcp` config-change trigger.
- [`etc/irq-rps-tune.sh`](etc/irq-rps-tune.sh) — IRQ, NAPI/`mt76-tx`, and RPS/RFS pinning script.
- [`etc/hotplug.d/iface/90-irq-rps`](etc/hotplug.d/iface/90-irq-rps), [`etc/hotplug.d/iface/95-adguard-rewrite`](etc/hotplug.d/iface/95-adguard-rewrite), [`etc/hotplug.d/net/90-wlan-post-up`](etc/hotplug.d/net/90-wlan-post-up) — Interface and wireless post-up hotplug hooks.
- [`etc/firewall.miniupnpd-reload`](etc/firewall.miniupnpd-reload) — `fw4` include script restarting `miniupnpd` after firewall reloads to preserve IPv6 UPnP/PCP pinholes.
- [`etc/config/dhcp`](etc/config/dhcp), [`etc/config/firewall`](etc/config/firewall), [`etc/config/https-dns-proxy`](etc/config/https-dns-proxy), [`etc/config/network`](etc/config/network), [`etc/config/wireless`](etc/config/wireless), [`etc/config/system`](etc/config/system), [`etc/config/dropbear`](etc/config/dropbear), [`etc/config/upnpd`](etc/config/upnpd) — Sanitized UCI configuration templates.
- [`etc/rc.local`](etc/rc.local), [`etc/sysctl.conf`](etc/sysctl.conf), [`etc/sysctl.d/12-tcp-bbr.conf`](etc/sysctl.d/12-tcp-bbr.conf), [`etc/modules.d/tcp-bbr`](etc/modules.d/tcp-bbr), [`etc/sysupgrade.conf`](etc/sysupgrade.conf), [`etc/apk/world`](etc/apk/world) — Boot hooks, kernel/VM tuning, sysupgrade list, and package list.
- [`setup.sh`](setup.sh) — Installation, validation, and deployment script.

## Development & Verification

```bash
# Verify script syntax locally
sh -n etc/*.sh usr/bin/*.sh etc/hotplug.d/iface/* etc/hotplug.d/net/*

# On the router
nslookup example.com 127.0.0.1 -port=5000
nslookup example.com 192.168.0.1 -port=6003
nslookup client-3 192.168.0.1 -port=6003
nslookup _dns.resolver.arpa 192.168.0.1 -port=6003
logread -e doh-watchdog
```

## License

MIT License — see [LICENSE](LICENSE) for details.

## Contributing

Contributions, bug reports, and suggestions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) before submitting pull requests.
