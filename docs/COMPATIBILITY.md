# Compatibility and test status

What "tested" means here: the type connected and carried traffic between two virtual servers (network namespaces or QEMU VMs) with a real Linux kernel, at the version the type was added; the whole list was not re-run for 6.0. It does **not** mean it passes any particular real network. Only "Protocol tests" in the panel shows that for your path.

| Type | Id | Encrypted | Marked | Tested in the lab |
|---|---|---|---|---|
| GRE | `gre` | no | stable | yes, Ubuntu kernel VM |
| GRETAP | `gretap` | no | stable | yes, Ubuntu kernel VM |
| IPIP | `ipip` | no | stable | yes, Ubuntu kernel VM |
| VXLAN | `vxlan` | no | stable | yes, Ubuntu kernel VM |
| GENEVE | `geneve` | no | stable | yes, Ubuntu kernel VM |
| GRE over UDP | `gre-udp` | no | stable | yes, Ubuntu kernel VM |
| IPIP over UDP | `ipip-udp` | no | stable | yes, Ubuntu kernel VM |
| GUE | `gue` | no | stable | yes, Ubuntu kernel VM |
| WireGuard | `wireguard` | yes | stable | yes, Ubuntu kernel VM |
| OpenVPN UDP | `openvpn-udp` | yes | stable | yes, Ubuntu kernel VM |
| OpenVPN TCP | `openvpn-tcp` | yes | stable | yes, Ubuntu kernel VM |
| WireGuard + TLS | `wg-tls` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + WSS | `wg-wss` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + QUIC | `wg-quic` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + KCP | `wg-kcp` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + FRP | `wg-frp` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| WireGuard + FRP WebSocket | `wg-frp-ws` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| WireGuard + Rathole | `wg-rathole` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| WireGuard + Hysteria 2 | `wg-hy2` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| WireGuard + Hysteria 2 Salamander | `wg-hy2-obfs` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| WireGuard + TCP | `wg-tcp` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + WebSocket | `wg-ws` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + HTTP/2 | `wg-h2` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + gRPC | `wg-grpc` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + SSH | `wg-ssh` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + HTTP obfs | `wg-ohttp` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + TLS obfs | `wg-otls` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + HTTPS poll | `wg-phts` | yes | experimental | yes, Ubuntu kernel VM |
| WireGuard + ICMP | `wg-icmp` | yes | experimental | yes, Ubuntu kernel VM |
| DNS (iodine) | `dns` | no | experimental | yes, Ubuntu kernel VM |
| REALITY | `reality` | yes | experimental | yes, network namespace lab with a local cover site |
| WireGuard + FakeTCP | `wg-fake` | yes | experimental | yes, Ubuntu 26.04 kernel VM |
| Backhaul TCP | `bh-tcp` | no | experimental | yes, Backhaul lab |
| Backhaul TCPMUX | `bh-tcpmux` | no | experimental | yes, Backhaul lab |
| Backhaul WebSocket | `bh-ws` | no | experimental | yes, Backhaul lab |
| Backhaul WebSocket Mux | `bh-wsmux` | no | experimental | yes, Backhaul lab |
| Backhaul WebSocket TLS | `bh-wss` | TLS, server key pinned | experimental | yes, Backhaul lab |
| Backhaul WebSocket TLS Mux | `bh-wssmux` | TLS, server key pinned | experimental | yes, Backhaul lab |
| Backhaul UDP | `bh-udp` | no | experimental | yes, Backhaul lab |
| BackPack Stealth | `bp-stealth` | Noise | experimental | yes, BackPack lab |
| BackPack WSS Mux | `bp-wssmux` | TLS, token bound to the session | experimental | yes, BackPack lab |
| BackPack KCP + FEC | `bp-kcp` | token key | experimental | yes, BackPack lab |
| BackPack QUIC | `bp-quic` | TLS 1.3 | experimental | yes, BackPack lab |

## Features new in 6.0

| Feature | Tested with |
|---|---|
| Relay | VXLAN, OpenVPN TCP/UDP and Backhaul TCP with the direct path blocked (lab) |
| Load sharing | VXLAN to two Foreign servers (lab) |
| Address lists | VXLAN and Backhaul TCP (lab) |
| Offline bundle | amd64 install and upgrade on hosts without internet (lab); arm64 bundle built, not run |

## Features new in 6.1

| Feature | Tested with |
|---|---|
| Remember me | unit tests and a browser against the lab panel |
| Automatic certificate | unit tests of the trigger and retries; fetching itself was tested in 5.10 against a test certificate authority |

## Systems

| System | Status |
|---|---|
| Ubuntu 26.04 | WireGuard types and the emergency protocols tested in a VM |
| Ubuntu 22.04, 24.04, Debian 12 and 13 | expected to work, not verified per release |
| arm64 | builds exist, not tested on hardware |

Not tested: high load, capacity, long-running stability on real servers.

## Not supported

Backhaul Premium (UTCPMUX, UWSMUX, TCPTUN, FAKETCPTUN: closed source), IPsec, SoftEther, FRP, Rathole and Hysteria 2 as port forwarders (they only carry WireGuard), BackPack transports other than the four above, TUIC, VPP, DPDK, XDP.
