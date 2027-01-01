# ---------------------------------------------------------------- relay: this server only passes tunnels on
# Iran -> relay -> Foreign, and relays can be chained. Nothing is decrypted or stored here: addresses are rewritten,
# and only for the two servers named in each entry. A = the side towards Iran, B = the side towards Foreign.
RELAY_DIR=$CONF_DIR/relay
RELAY_SERVICE=sutaw-gre-relay.service
RELAY_CHECK=sutaw-gre-relay-check.service
RELAY_TIMER=sutaw-gre-relay-check.timer
C_R_PRE=SUTAWG_RPRE
C_R_POST=SUTAWG_RPOST
C_R_FWD=SUTAWG_RFWD

# SGV-<base64url("v|a|b|ports|panel_port|dns")>; ports: the tunnel port and the one protocol tests use, comma separated.
relay_decode() {
    local code=${1//[[:space:]]/} raw kind
    [[ $code =~ ^SGV-[A-Za-z0-9_-]{8,400}$ ]] || return 1
    raw=$(b64url_dec "${code#SGV-}") || return 1
    [[ $raw != *$'\n'* ]] || return 1
    IFS='|' read -r kind R_A R_B R_PORT R_PANEL R_DNS <<< "$raw"
    [[ $kind == v ]] && relay_valid
}
relay_valid() {
    local p
    R_PANEL=${R_PANEL#-}
    [[ $R_PORT =~ ^[0-9]+(,[0-9]+){0,3}$ ]] || return 1
    for p in ${R_PORT//,/ }; do valid_port "$p" || return 1; done
    valid_ip "$R_A" && valid_ip "$R_B" && [[ $R_A != "$R_B" ]] &&
        { [[ -z $R_PANEL ]] || valid_port "$R_PANEL"; } && [[ $R_DNS == yes || $R_DNS == no ]]
}
ports_overlap() { # LIST LIST
    local p
    for p in ${1//,/ }; do [[ ",$2," != *",$p,"* ]] || return 0; done
    return 1
}
relay_ids() {
    local f
    [[ -d $RELAY_DIR ]] || return 0
    for f in "$RELAY_DIR"/*.conf; do
        [[ -f $f ]] || continue
        f=${f##*/}; f=${f%.conf}
        if valid_id "$f"; then printf '%s\n' "$f"; fi
    done | sort -n
}
load_relay() {
    parse_kv "$RELAY_DIR/$1.conf" R_ A B ME PORT PANEL DNS
    relay_valid && valid_ip "$R_ME" || die "Relay entry $1 is not valid."
}
relay_clear() {
    remove_chain nat PREROUTING "$C_R_PRE" || :
    remove_chain nat POSTROUTING "$C_R_POST" || :
    remove_chain filter FORWARD "$C_R_FWD" || :
}
relay_dnat() { # FROM ME TO MATCH...
    local from=$1 me=$2 to=$3
    shift 3
    ipt -t nat -A "$C_R_PRE" -s "$from" -d "$me" "$@" -j DNAT --to-destination "$to"
}
relay_apply() {
    root
    relay_clear
    [[ -n $(relay_ids) ]] || return 0
    [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || sysctl -w net.ipv4.ip_forward=1 >/dev/null
    ipt -t nat -N "$C_R_PRE"; ipt -t nat -N "$C_R_POST"; ipt -N "$C_R_FWD"
    local id from to proto port other raw pairs=' '
    for id in $(relay_ids); do
        load_relay "$id"
        # GRE, IPIP and ping carry no port, so one address can pass them to one server only: the first entry gets them.
        raw=yes
        for other in $pairs; do
            [[ $other == "$R_A,$R_B" ]] || [[ ${other%,*} != "$R_A" && ${other#*,} != "$R_B" ]] || raw=no
        done
        # A second entry for the same two servers adds only its own ports.
        [[ $pairs != *" $R_A,$R_B "* ]] || raw=dup
        pairs+="$R_A,$R_B "
        for from in "$R_A" "$R_B"; do
            to=$R_B; [[ $from == "$R_A" ]] || to=$R_A
            for port in ${R_PORT//,/ }; do
                for proto in tcp udp; do relay_dnat "$from" "$R_ME" "$to" -p "$proto" --dport "$port"; done
            done
            [[ $R_DNS != yes ]] || relay_dnat "$from" "$R_ME" "$to" -p udp --dport 53
            if [[ $raw == yes ]]; then
                relay_dnat "$from" "$R_ME" "$to" -p 47
                relay_dnat "$from" "$R_ME" "$to" -p 4
                relay_dnat "$from" "$R_ME" "$to" -p icmp --icmp-type echo-request
            fi
            [[ $raw != dup ]] || continue
            ipt -t nat -A "$C_R_POST" -s "$from" -d "$to" -m conntrack --ctstate DNAT -j SNAT --to-source "$R_ME"
            ipt -A "$C_R_FWD" -s "$from" -d "$to" -j ACCEPT
        done
        # The other server reaches the panel the same way, so it can still be managed when the direct path is blocked.
        [[ -z $R_PANEL ]] || relay_dnat "$R_B" "$R_ME" "$R_A" -p tcp --dport "$R_PANEL"
    done
    ipt -t nat -I PREROUTING 1 -j "$C_R_PRE"
    ipt -t nat -I POSTROUTING 1 -j "$C_R_POST"
    ipt -I FORWARD 1 -j "$C_R_FWD"
}
relay_check() {
    root
    [[ -n $(relay_ids) ]] || return 0
    if ipt -t nat -C PREROUTING -j "$C_R_PRE" 2>/dev/null && ipt -t nat -C POSTROUTING -j "$C_R_POST" 2>/dev/null &&
        ipt -C FORWARD -j "$C_R_FWD" 2>/dev/null && [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]; then return 0; fi
    warn 'Relay rules are missing; adding them again.'
    relay_apply
}
write_relay_units() {
    cat > "$UNIT_DIR/$RELAY_SERVICE" <<EOF
[Unit]
Description=SUTAW Tunnel relay
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INSTALL_PATH relay-apply
ExecStop=$INSTALL_PATH relay-stop
[Install]
WantedBy=multi-user.target
EOF
    cat > "$UNIT_DIR/$RELAY_CHECK" <<EOF
[Unit]
Description=SUTAW Tunnel relay check
[Service]
Type=oneshot
ExecStart=$INSTALL_PATH relay-check
EOF
    cat > "$UNIT_DIR/$RELAY_TIMER" <<EOF
[Unit]
Description=SUTAW Tunnel relay periodic check
[Timer]
OnBootSec=1min
OnUnitInactiveSec=60s
Unit=$RELAY_CHECK
[Install]
WantedBy=timers.target
EOF
    chmod 644 "$UNIT_DIR/$RELAY_SERVICE" "$UNIT_DIR/$RELAY_CHECK" "$UNIT_DIR/$RELAY_TIMER"
}
relay_add() (
    root; deps; self_install
    local id new='' me ssh a b port panel dns p
    relay_decode "${1:-}" || die 'Invalid relay code. Copy the whole command from the panel.'
    a=$R_A b=$R_B port=$R_PORT panel=$R_PANEL dns=$R_DNS
    me=$(default_public_ip)
    valid_ip "$me" || die 'Could not find the public IPv4 of this server.'
    [[ $me != "$a" && $me != "$b" ]] || die 'Run this on the relay server, not on one of the two tunnel servers.'
    ssh=$(detect_ssh_port)
    for p in ${port//,/ } $panel; do [[ $p != "$ssh" && $p != 22 ]] || die "Port $p of this tunnel is the SSH port of this server."; done
    for id in $(relay_ids); do
        load_relay "$id"
        if ports_overlap "$R_PORT" "$port" && [[ $R_A == "$a" || $R_B == "$b" ]]; then
            [[ $R_A == "$a" && $R_B == "$b" ]] || die "Port $port is already relayed for other servers (entry $id)."
            new=$id
        fi
    done
    if [[ -z $new ]]; then
        for (( id=1; id<=250; id++ )); do [[ -e $RELAY_DIR/$id.conf ]] || { new=$id; break; }; done
    fi
    [[ -n $new ]] || die 'Too many relay entries.'
    write_kv "$RELAY_DIR/$new.conf" "A=$a" "B=$b" "ME=$me" "PORT=$port" "PANEL=$panel" "DNS=$dns"
    chmod 700 "$RELAY_DIR"
    write_relay_units
    systemctl daemon-reload
    systemctl enable "$RELAY_SERVICE" >/dev/null 2>&1
    systemctl restart "$RELAY_SERVICE" || die 'The relay rules could not be added; see: journalctl -u sutaw-gre-relay'
    systemctl enable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
    ok "Relay $new is on: $a <-> $me <-> $b (port $port${panel:+, panel port $panel})."
    log 'Now press "apply" for this route in the panel.'
)
relay_remove() (
    root; deps
    valid_id "${1:-}" && [[ -f $RELAY_DIR/$1.conf ]] || die 'Unknown relay entry (see: mdtun relay-list).'
    rm -f "${RELAY_DIR:?}/${1:?}.conf"
    if [[ -n $(relay_ids) ]]; then systemctl restart "$RELAY_SERVICE"
    else
        systemctl disable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
        systemctl disable --now "$RELAY_SERVICE" >/dev/null 2>&1 || :
        relay_clear
    fi
    ok "Relay entry $1 removed."
)
relay_list() {
    root
    local id
    [[ -n $(relay_ids) ]] || { warn 'This server relays nothing.'; return 0; }
    printf '%s%-4s %-16s %-16s %-7s %s%s\n' "$B" ID 'IRAN SIDE' 'FOREIGN SIDE' PORT 'PANEL PORT' "$N"
    for id in $(relay_ids); do
        load_relay "$id"
        printf '%-4s %-16s %-16s %-7s %s\n' "$id" "$R_A" "$R_B" "$R_PORT" "${R_PANEL:--}"
    done
}
remove_relay() {
    [[ -d $RELAY_DIR ]] || return 0
    systemctl disable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
    systemctl disable --now "$RELAY_SERVICE" >/dev/null 2>&1 || :
    relay_clear
    rm -f "${UNIT_DIR:?}/${RELAY_SERVICE:?}" "${UNIT_DIR:?}/${RELAY_CHECK:?}" "${UNIT_DIR:?}/${RELAY_TIMER:?}"
    rm -rf "${CONF_DIR:?}/relay"
}
# via OTHER_SERVER_IP RELAY_IP|none: for the server whose panel link is also blocked.
via_cmd() (
    root; SUTAW_QUIET=1 load_config
    local id found=''
    valid_ip "${1:-}" || die 'Use: mdtun via OTHER_SERVER_IP RELAY_IP|none'
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        [[ $T_PEER_IP != "$1" ]] || found=$id
    done
    [[ -n $found ]] || die "No tunnel to $1 on this server."
    tunnel_set "$found" --via "${2:-}"
)
