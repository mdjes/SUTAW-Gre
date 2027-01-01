# ---------------------------------------------------------------- misc commands
update_core() (
    root; deps
    command -v curl >/dev/null || die 'Install curl first.'
    local tmp remote
    tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 120 "$UPDATE_URL?cache=$(date +%s)" -o "$tmp"
    validate_core "$tmp" || die 'Downloaded script validation failed.'
    remote=$(sed -n 's/^VERSION="\([0-9.]*\)"$/\1/p' "$tmp" | head -n1)
    if [[ $(printf '%s\n%s\n' "$VERSION" "$remote" | sort -V | head -n1) != "$VERSION" ]]; then die "Refusing downgrade to $remote."; fi
    if [[ $remote == "$VERSION" ]]; then ok "Already on $VERSION."; exit 0; fi
    warn "Downloaded $remote from GitHub."
    [[ ${1:-} == --yes ]] || confirm 'Install downloaded version?' || exit 0
    if relay_only; then install_relay_script "$tmp"; else deploy "$tmp"; fi
)
upgrade_local() {
    local src
    src=$(source_file)
    [[ $src == "$INSTALL_PATH" ]] || import_cores "$(dirname "$src")/cores"
    if relay_only; then install_relay_script "$src"; else deploy "$src"; fi
}
# A server that only relays has no tunnel settings, so an update just replaces the script and re-adds the rules.
relay_only() { [[ ! -f $CONFIG && -n $(relay_ids) ]]; }
install_relay_script() {
    root; validate_core "$1" || die 'Invalid script.'
    install -m 0755 "$1" "$INSTALL_PATH.new"; mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    systemctl restart "$RELAY_SERVICE"
    ok "Relay updated to $(bash "$INSTALL_PATH" version)."
}
remove_all() {
    root; deps
    [[ ${1:-} == --yes ]] || confirm 'Remove SUTAW-Gre completely (all tunnels, panel, config)?' || return 0
    systemctl disable --now "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :
    systemctl disable --now "$TIMER" 2>/dev/null || :
    systemctl stop "$HEALTH_SERVICE" 2>/dev/null || :
    systemctl stop "$SERVICE" 2>/dev/null || :
    stop_runtime
    remove_relay
    systemctl disable "$SERVICE" 2>/dev/null || :
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER" "$UNIT_DIR/$PANEL_SERVICE" "$UNIT_DIR/$AGENT_SERVICE" "$UNIT_DIR/$CARRIER_UNIT" "$CONFIG" "$INSTALL_PATH" "$SHORTCUT"
    rm -rf "$CONF_DIR" "$LIB_DIR" "$STATE" 2>/dev/null || :
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    ok 'Removed. Shared IPv4 forwarding and unrelated firewall rules were not touched.'
}
install_deps() {
    root
    command -v apt-get >/dev/null || die 'Debian/Ubuntu only.'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y iproute2 kmod iptables iputils-ping python3 curl ca-certificates util-linux openssl
}
banner() {
    printf '\n%s╔══════════════════════════════════════════════╗%s\n' "$C" "$N"
    printf '%s║%s  %sSUTAW Tunnel v%-6s%s  by MDJE              %s║%s\n' "$C" "$N" "$B" "$VERSION" "$N" "$C" "$N"
    printf '%s╚══════════════════════════════════════════════╝%s\n' "$C" "$N"
    if [[ -f $CONFIG ]]; then
        ( SUTAW_QUIET=1 load_config 2>/dev/null && printf '  %s%s%s server | %s | tunnels: %s | service: %s\n' "$B" "$ROLE" "$N" "$PUBLIC_IP" "$(tunnel_ids | wc -l)" "$(systemctl is-active "$SERVICE" 2>/dev/null || :)" ) || :
        if [[ -f $PANEL_CONF ]]; then
            ( SUTAW_QUIET=1 parse_kv "$PANEL_CONF" P_ PORT BASE; SUTAW_QUIET=1 load_config 2>/dev/null; printf '  panel: %shttps://%s:%s/%s/%s\n' "$C" "$PUBLIC_IP" "$P_PORT" "$P_BASE" "$N" ) || :
        fi
    else
        printf '  %snot installed yet - choose 1 (Iran) or 2 (Foreign)%s\n' "$D" "$N"
    fi
}
menu() {
    root
    self_install
    banner
    cat <<EOF

  ${B}Install${N}
   1) Install Iran server
   2) Install Foreign server (mother panel / join)
  ${B}Web panel${N}
   3) Show panel address, user and password
   4) Reset panel password            18) Remove the browser certificate warning
  ${B}Tunnels${N}
   5) List tunnels / join commands
   6) Add Foreign server (Iran only)
   7) Remove a tunnel
   8) Change ports of a tunnel        17) Change tunnel type
  ${B}Relay${N} (run on a third server that only passes a tunnel on)
  19) Add a relay (paste the code from the panel)   20) List / remove relays
  ${B}Diagnostics${N}
   9) Live tunnel test (Iran: get code / Foreign: paste code)
  10) Status
  11) Path MTU test
  ${B}Service${N}
  12) Restart / repair     13) Stop     14) Update from GitHub
  15) Upgrade from this local file     16) Uninstall everything
   0) Exit
EOF
    local choice id p; read -rp 'Select: ' choice || choice=0
    case $choice in
        1) setup_iran;; 2) setup_foreign;;
        3) if [[ -f $PANEL_CONF ]]; then panel_info; else panel_install; fi;;
        4) panel_passwd;;
        18) SUTAW_QUIET=1 load_config; ask p 'Domain that points to this server (empty: use the IP)' ''; panel_cert "$p";;
        5) root; SUTAW_QUIET=1 load_config; list_tunnels; [[ $ROLE == iran ]] && show_join_codes;;
        6) tunnel_add;; 7) tunnel_del;;
        8) SUTAW_QUIET=1 load_config; id=$(pick_tunnel ''); ask p 'New ports (e.g. 2050 2080:443, or all)' ''; tunnel_set_ports "$id" "$p";;
        17) SUTAW_QUIET=1 load_config; id=$(pick_tunnel ''); ask p "New type ($TYPES)" vxlan
            tunnel_set "$id" --type "$p"; warn 'The other server must use the same type (automatic when it is linked to the panel).';;
        9) live_test;; 10) status;; 11) probe_mtu;;
        19) ask p 'Relay code' ''; relay_add "$p";;
        20) relay_list; ask id 'Entry to remove (empty: none)' ''; [[ -z $id ]] || relay_remove "$id";;
        12) systemctl restart "$SERVICE"; status;; 13) systemctl stop "$SERVICE";;
        14) update_core;; 15) upgrade_local;; 16) remove_all;; 0) return 0;;
        *) die 'Invalid option.';;
    esac
}
usage() {
    cat <<EOF
Usage: sutaw-gre.sh [command]
  menu                         interactive menu (default)
  install-iran | install-foreign
  join <code>                  connect this Foreign server using a code from Iran / panel
  tunnel-add [--peer IP] [--ports "2050 2080:443 3000-3100|all"] [--name N]
             [--type T] [--udp-port P] [--yes]
  tunnel-set <id> [--type T] [--udp-port P] [--dial iran|foreign] [--domain D] [--mtu M] [--name N]
  types                        tunnel types and whether this server can run them
  type-install <type>          install what a tunnel type needs
  carrier-install [file]       install GOST (the wg-* carried types), also from a local file
  core-install <core> [file]   install gost, backhaul, backpack, xray, udp2raw, wireguard, openvpn or iodine (the first five also from a file)
  core-remove <core>           remove gost, backhaul, backpack, xray or udp2raw when no tunnel uses it
  tunnel-config <id>           show the Backhaul or REALITY config of a tunnel (secrets hidden)
  tunnel-enable <id> yes|no    resume / pause a tunnel
  tunnel-del <id> [--yes]      remove a tunnel
  tunnels | codes [id]         list tunnels / print join commands
  test [id | <code>]           live test: on Iran prints a code, on Foreign paste it
  status | mtu-test [id]
  tunnel-set <id> --share "2 3:2"|none --lb rr|source|standby   share this tunnel's ports with other servers
  relay-add <code> | relay-list | relay-remove <id>    this server as a relay
  via <other_server_ip> <relay_ip|none>                  reach the other server through a relay
  panel-install | panel-info | panel-passwd | panel-cert [domain] | panel-remove
  start | stop | restart | deps | update | upgrade-local | remove | version
EOF
}
show_types() {
    root
    local t st
    for t in $TYPES; do
        if type_supported "$t"; then st="${G}ready${N}"; elif type_supported "$t" --installable; then st="${Y}needs: ${P_DEPS[$t]}${N}"; else st="${D}not supported by this kernel${N}"; fi
        printf '  %-12s %-18s %s\n' "$t" "${P_NAME[$t]}" "$st"
    done
}
