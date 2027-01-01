# SUTAW Tunnel

[فارسی](README.md) · **English**

A tunnel manager for Linux servers (Ubuntu / Debian) with a web panel in Persian and English. By MDJE.

It connects an "Iran" server (where users arrive) to one or more "Foreign" servers (where the service runs) and forwards ports between them. The names only say which side the users are on; either server can hold the panel.

## What it does

- **34 tunnel types:** kernel tunnels (GRE, GRETAP, IPIP, VXLAN, GENEVE, FOU, GUE), WireGuard, OpenVPN, WireGuard carried by GOST (TLS, WebSocket, HTTP/2, gRPC, QUIC, KCP, SSH, ICMP and others), a DNS tunnel, seven Backhaul transports, REALITY (Xray) and WireGuard over FakeTCP (udp2raw). The panel gets a trusted certificate on its own and can keep you signed in for 30 days.
- **Test before you switch:** each type can be tested beside the running tunnel, on the real path.
- **Diagnosis and failover:** the panel says which direction is blocked, and switches to a backup type only after it has answered.
- **Relays:** route a tunnel through one to three other servers.
- **Load balancing and standby** between several Foreign servers.
- **IP allow / block lists** on forwarded ports, and network tools (ping, TCP, DNS, traceroute, MTU) from either end.
- Health score, history, traffic limits, alerts (Telegram, email, Discord, ntfy, webhook), backups, two-step login, roles, REST API with Prometheus metrics.
- Offline install bundles, and a panel that can be installed on a phone.

## Install

On the server that should hold the panel:

```bash
curl -fsSL -o sutaw-gre.sh https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh && sudo bash sutaw-gre.sh
```

Choose the server type in the menu. At the end the panel address, user and password are printed. Afterwards `mdtun` opens the menu again.

In the panel press **+**, give a name and the ports, and run the command it shows on the other server.

### Without access to GitHub

Download `sutaw-tunnel-<version>-offline-amd64.tar.gz` (or `arm64`) from the releases page on your own computer, copy it to the server, then:

```bash
tar -xzf sutaw-tunnel-*-offline-amd64.tar.gz && cd sutaw-tunnel-*/
sha256sum -c SHA256SUMS
sudo bash sutaw-gre.sh                 # first install
sudo bash sutaw-gre.sh upgrade-local   # upgrade
```

The bundle holds the GOST, Backhaul, Xray and udp2raw programs. It does not hold system packages (python3, iptables, and for some types wireguard-tools, openvpn or iodine).

## Ports

| Input | Meaning |
|---|---|
| `2050` | port 2050 on Iran to 2050 on Foreign |
| `2080:443` | port 2080 on Iran to 443 on Foreign |
| `3000-3100` | a range, same ports |
| `all` | every port except SSH, the panel and the exclusions (one tunnel only) |

## Commands

```
mdtun
sutaw-gre.sh tunnel-add --peer 1.2.3.4 --ports "2050 2080:443" --name de-1 --type vxlan
sutaw-gre.sh tunnel-set <id> --type TYPE [--udp-port P] [--dial iran|foreign] [--mtu M]
sutaw-gre.sh tunnel-set <id> --via <relay-ip>|none
sutaw-gre.sh tunnel-set <id> --share "2 3:2"|none --lb rr|source|standby
sutaw-gre.sh tunnel-set <id> --allow "5.6.7.0/24"|none --block "1.2.3.4"|none
sutaw-gre.sh relay-add SGV-... | relay-list | relay-remove [N]
sutaw-gre.sh tunnels | tunnel-del <id> | tunnel-set-ports <id> "<ports>"
sutaw-gre.sh status | types | mtu-test [id] | test [id]
sutaw-gre.sh core-install gost|backhaul FILE
sutaw-gre.sh panel-info | panel-passwd | panel-cert [domain]
sutaw-gre.sh update | upgrade-local | remove
```

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Compatibility and test status](docs/COMPATIBILITY.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Security](docs/SECURITY.md)
- [Contributing](docs/CONTRIBUTING.md) and [roadmap](docs/ROADMAP.md)
- [Changelog](CHANGELOG.md) (Persian)

## Licences

Vazirmatn font: OFL. GOST: MIT. Backhaul: AGPL-3.0, built unchanged from upstream source, which is attached to its release. Xray: MPL-2.0. udp2raw: MIT. WireGuard tools, OpenVPN and iodine come from the system's package repository.
