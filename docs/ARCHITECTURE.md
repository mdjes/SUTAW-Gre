# Architecture

## One file, built from parts

Servers install and update a single script, `sutaw-gre.sh`. It is built by `tools/build.py` from `src/` and committed. Never edit it by hand.

| Source | Content |
|---|---|
| `src/cli/*.sh` | the command line tool: config, tunnels, firewall, deployment, relay, load sharing, address lists |
| `src/helper/*.py` | panel, monitor, node agent, tests (Python 3, standard library only). Written to the server as one file |
| `src/web/` | panel pages (no framework, no CDN), fonts, icons, `en.json` translation |
| `src/protocols.json`, `src/backhaul.json` | the list of tunnel types and Backhaul parameters, shared by shell and Python |

## On a server

- `/etc/sutaw-gre/`: global config, one file per tunnel, panel config, relay files.
- `sutaw-gre.service` builds the interfaces and firewall rules; a timer checks them.
- The panel service serves HTTPS on a secret path and measures the tunnels.
- The node service on the other server opens an outgoing HTTPS link to the panel. It does not go through the tunnel, so it works while the tunnel is down. It accepts a fixed list of commands, signed with a per-tunnel key; there is no remote shell.

## Traffic

New connections to a forwarded port are marked (mangle), translated to the tunnel address of the other server (nat) and routed through the tunnel interface with a separate routing table. Only chains named `SUTAWG_*` and interfaces `sgreN` are created, changed or removed.

- **Relay:** the tunnel's outer packets go to the relay, which translates both directions between the two servers. The tunnel itself is unchanged.
- **Load sharing:** one NAT chain per shared port chooses among the tunnels that answer. It is rewritten in one `iptables-restore` step.
- **Address lists:** a mangle chain in front of the others drops new connections that are not allowed.

Backhaul types create no interface: the Backhaul program forwards the ports itself.
