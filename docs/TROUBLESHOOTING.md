# Troubleshooting

| What you see | What to do |
|---|---|
| Panel says packets do not arrive in one direction | Open "Protocol tests" and run all. Change to a type that answered. |
| Every type fails | Check that the other server is on and that its firewall (also the data centre's) allows the tunnel port. If both reach a third server, use a relay. |
| Tunnel is up but the service does not answer | The service on the Foreign server must listen on `0.0.0.0` (Backhaul: `127.0.0.1` or `0.0.0.0`). The ports tab shows whether a program is listening. |
| Large downloads stall | Run "Set MTU automatically" on the tunnel's configuration tab. |
| Node "not connected to the panel" | Run the join command again on that server. The panel port must be reachable from it. |
| Browser certificate warning | Settings, Security, Panel certificate, "Get a certificate". Port 80 or 443 must be free for a few seconds. |
| Forgot the password | `mdtun`, option 4. This also turns off the owner's two-step login. |
| Update fails because GitHub is blocked | Use the offline bundle and `upgrade-local`. |

Useful commands:

```bash
sudo sutaw-gre.sh status
journalctl -u sutaw-gre -u sutaw-gre-panel -u sutaw-gre-agent -n 100
sudo iptables -t nat -S | grep SUTAWG
```

To go back to the previous version: `sudo bash /var/backups/sutaw-gre/v<version>/sutaw-gre.sh upgrade-local`.
