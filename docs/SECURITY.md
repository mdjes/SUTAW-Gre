# Security

## What protects the panel

- HTTPS on a random port and secret path. The first certificate is self-signed. The panel then fetches a Let's Encrypt one on its own, which lists the server's address in public certificate logs; removing the certificate turns this off.
- Passwords stored with scrypt, optional TOTP with recovery codes, rate limits on sign-in.
- "Remember me" (ticked by default, untick on shared computers) keeps a sign-in for 30 days. Only a digest of the session is stored, and changing the password ends it.
- Four roles (viewer, operator, admin, owner), session list, activity log.
- Strict Content-Security-Policy, SameSite cookies, a custom header required on changing requests.

## Between servers

- A node pins the panel's certificate and signs every request with a key derived from the tunnel token. Replayed requests are refused.
- A node runs only a fixed list of actions.

## Things to know

- The REALITY port is open to everyone on purpose: a visitor without the key is passed on to the cover site.
- The panel and services run as root, because they change interfaces and firewall rules.
- Join commands, relay codes and backup files are secrets (a relay code holds addresses and ports, not keys). Encrypt backups that leave the server.
- GRE, GRETAP, IPIP, VXLAN, GENEVE, FOU, GUE, DNS and the Backhaul TCP/UDP/WS types do not encrypt. Use WireGuard or OpenVPN types for sensitive traffic.
- Network tools are for operators and above; they can reach any address the server can.
- Updates are downloaded over HTTPS from this repository. Core programs are checked against a fixed SHA-256. The installer script itself is not signed.

Report a problem privately to the repository owner, not in a public issue.
