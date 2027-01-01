# ---------------------------------------------------------------- runtime
lock_runtime() {
    mkdir -p /run/lock "$STATE"
    exec 9>/run/lock/sutaw-gre-runtime.lock
    flock -w 30 9 || die 'Another SUTAW-Gre runtime operation is active.'
}
chain_specs() {
    printf '%s\n' "filter INPUT $C_INPUT" "filter FORWARD $C_FORWARD" \
        "mangle PREROUTING $C_MANGLE" "nat PREROUTING $C_NAT_PRE" \
        "nat POSTROUTING $C_NAT_POST" "mangle FORWARD $C_MSS_FWD" "mangle OUTPUT $C_MSS_OUT"
}
iran_only_chain() { [[ $1 == "$C_FORWARD" || $1 == "$C_MANGLE" || $1 == "$C_NAT_PRE" || $1 == "$C_NAT_POST" ]]; }
remove_chain() {
    local t=$1 p=$2 c=$3
    while ipt -t "$t" -C "$p" -j "$c" 2>/dev/null; do ipt -t "$t" -D "$p" -j "$c" || return 1; done
    if ipt -t "$t" -S "$c" >/dev/null 2>&1; then ipt -t "$t" -F "$c" && ipt -t "$t" -X "$c" || return 1; fi
}
# All SUTAW GRE interfaces: v4 sgreN plus the v2/v3 interface name.
owned_ifaces() {
    ip -o link show 2>/dev/null | awk -F': ' '{split($2,a,"@"); print a[1]}' |
        grep -E "^(${TUN_PREFIX}[0-9]{1,3}|${LEGACY_TUN})$" || :
}
# Removes only SUTAW-named chains/interfaces and the exact SUTAW rule; this also cleans v2/v3 leftovers
# (the v2->v3 upgrade bug: old runtime stayed up and blocked the new install).
cleanup_runtime() {
    local t p c i rc=0
    remove_chain nat PREROUTING "$C_NAT_PRE" || rc=1
    remove_chain mangle PREROUTING "$C_MANGLE" || rc=1
    while read -r t p c; do remove_chain "$t" "$p" "$c" || rc=1; done < <(chain_specs)
    while ip rule del priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE" 2>/dev/null; do :; done
    ip route del unreachable default metric 42760 table "$TABLE" 2>/dev/null || :
    for i in $(owned_ifaces); do
        ip route flush table "$TABLE" dev "$i" 2>/dev/null || :
        ip link del "$i" 2>/dev/null || ip tunnel del "$i" 2>/dev/null || rc=1
    done
    if (( rc == 0 )); then
        rm -f "$STATE/active" "$STATE/owns-table" "$STATE/route-destination" "$STATE/peer-health" "$STATE/mtu"
        rm -rf "$STATE/tunnels"
    fi
    return "$rc"
}
preflight_global() {
    WAN_IF=$(ip -o -4 addr show | awk -v ip="$PUBLIC_IP" '{split($4,a,"/"); if (a[1]==ip) {print $2; exit}}')
    [[ -n $WAN_IF ]] || die "$PUBLIC_IP is not assigned to any local interface (NAT VPS is not supported)."
    WAN_IF=${WAN_IF%%@*}
    [[ $WAN_IF != lo && ! $WAN_IF =~ ^${TUN_PREFIX}[0-9] ]] || die 'Invalid WAN interface.'
}
# Sets TUN_MTU / MSS for the loaded tunnel; returns 1 if the peer is not routable.
tunnel_preflight() {
    local route dev wan_mtu route_mtu
    route=$(ip -4 route get "$T_PEER_IP" from "$PUBLIC_IP" 2>/dev/null) || { warn "Tunnel $T_ID: no route to $T_PEER_IP."; return 1; }
    dev=$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}' <<< "$route")
    [[ -n $dev && $dev != lo && ! $dev =~ ^${TUN_PREFIX}[0-9] && $dev != "$LEGACY_TUN" ]] || { warn "Tunnel $T_ID: invalid path to peer."; return 1; }
    wan_mtu=$(cat "/sys/class/net/$dev/mtu")
    route_mtu=$(awk '{for(i=1;i<NF;i++) if($i=="mtu"){print $(i+1);exit}}' <<< "$route")
    if [[ $route_mtu =~ ^[0-9]+$ ]] && (( route_mtu < wan_mtu )); then wan_mtu=$route_mtu; fi
    local overhead
    case $T_TYPE in ipip) overhead=20;; vxlan) overhead=50;; wireguard) overhead=60;; *) overhead=24;; esac
    TUN_MTU=$((wan_mtu-overhead))
    local want=$T_MTU
    [[ $want == auto ]] && want=$MTU
    if [[ $want == auto ]]; then
        if (( TUN_MTU > 1500-overhead )); then TUN_MTU=$((1500-overhead)); fi
    elif (( want < TUN_MTU )); then TUN_MTU=$want; fi
    (( TUN_MTU >= 576 )) || { warn "Tunnel $T_ID: underlying MTU too small."; return 1; }
    MSS=$((TUN_MTU-40))
}
# WireGuard keys are derived from the tunnel's 256-bit token, which both ends already share,
# so changing the tunnel type never needs a key exchange.
wg_priv() { printf 'sutaw-wg|%s|%s' "$1" "$T_AGENT_TOKEN" | openssl dgst -sha256 -binary | base64 -w0; }
wg_pub() {
    { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'; base64 -d <<< "$1"; } |
        openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64 -w0
}
make_wireguard() {
    local other=foreign keys rc=0
    [[ $ROLE == foreign ]] && other=iran
    keys=$(mktemp -d)
    wg_priv "$ROLE" > "$keys/priv"; wg_priv psk > "$keys/psk"
    ip link add "$T_IF" type wireguard &&
        wg set "$T_IF" listen-port "$T_UDP" private-key "$keys/priv" peer "$(wg_pub "$(wg_priv "$other")")" \
            preshared-key "$keys/psk" endpoint "$T_PEER_IP:$T_UDP" allowed-ips 0.0.0.0/0 persistent-keepalive 15 || rc=1
    rm -rf "$keys"
    return "$rc"
}
# Installs what a tunnel type needs and checks that this kernel supports it.
ensure_type() {
    local t=$1
    if [[ $t == wireguard ]] && ! command -v wg >/dev/null; then
        log 'Installing wireguard-tools...'
        timeout 180 env DEBIAN_FRONTEND=noninteractive apt-get install -y wireguard-tools >/dev/null 2>&1 ||
            { timeout 120 apt-get update && timeout 180 env DEBIAN_FRONTEND=noninteractive apt-get install -y wireguard-tools; } >/dev/null 2>&1 || :
        command -v wg >/dev/null || die 'WireGuard tools could not be installed (apt-get install wireguard-tools).'
    fi
    type_supported "$t" || die "This server's kernel does not support $t tunnels."
}
type_supported() {
    local probe=sgrechk
    local -a opts=()
    case $1 in
        gre|ipip) opts=(local 127.0.0.1 remote 127.0.0.2);;
        vxlan) opts=(id 1 dstport 4789);;
        wireguard) ;;
        *) return 1;;
    esac
    ip link del "$probe" 2>/dev/null || :
    ip link add "$probe" type "$1" "${opts[@]}" 2>/dev/null || return 1
    ip link del "$probe" 2>/dev/null || :
}
make_tunnel() {
    case $T_TYPE in
        gre) ip tunnel add "$T_IF" mode gre local "$PUBLIC_IP" remote "$T_PEER_IP" ttl 255 || return 1;;
        ipip) ip tunnel add "$T_IF" mode ipip local "$PUBLIC_IP" remote "$T_PEER_IP" ttl 255 || return 1;;
        # A fixed source port keeps both directions in one UDP flow, which stateful firewalls on the path accept.
        vxlan) ip link add "$T_IF" type vxlan id "$T_VNI" local "$PUBLIC_IP" remote "$T_PEER_IP" ttl 255 \
                   dstport "$T_UDP" srcport "$T_UDP" "$((T_UDP+1))" nolearning || return 1;;
        wireguard) make_wireguard || return 1;;
    esac
    ip link set dev "$T_IF" mtu "$TUN_MTU"
    ip -4 addr add "$T_LOCAL_TUN/30" dev "$T_IF"
    ip link set dev "$T_IF" up
    printf '2\n' > "/proc/sys/net/ipv4/conf/$T_IF/rp_filter"
}
# Rules for the encapsulated packets themselves. They are the only ones that depend on the tunnel type.
tunnel_outer_rules() {
    local -a match
    case $T_TYPE in
        gre) match=(-p 47);;
        ipip) match=(-p 4);;
        *) match=(-p udp --dport "$T_UDP");;
    esac
    ipt -I "$C_INPUT" 1 -i "$WAN_IF" -s "$T_PEER_IP" -d "$PUBLIC_IP" "${match[@]}" -j ACCEPT
    # An "all ports" tunnel must not forward the UDP packets that carry a tunnel.
    if [[ $ROLE == iran && ( $T_TYPE == vxlan || $T_TYPE == wireguard ) ]]; then
        ipt -t mangle -I "$C_MANGLE" 1 -i "$WAN_IF" -s "$T_PEER_IP" -d "$PUBLIC_IP" "${match[@]}" -j RETURN
        ipt -t nat -I "$C_NAT_PRE" 1 -i "$WAN_IF" -s "$T_PEER_IP" -d "$PUBLIC_IP" "${match[@]}" -j RETURN
    fi
}
del_rules_matching() { # TABLE CHAIN PATTERN
    local line
    local -a words
    while read -r line; do
        [[ $line == "-A $2 "* ]] || continue
        read -ra words <<< "${line#-A }"
        ipt -t "$1" -D "${words[@]}"
    done < <(ipt -t "$1" -S "$2" 2>/dev/null | grep -E -- "$3" || :)
}
# Rebuild one tunnel's interface (new type, MTU or a repair) without touching the other tunnels.
tunnel_swap() {
    local id=$1 peer
    lock_runtime
    load_tunnel "$id"
    [[ -f $STATE/active && $T_ENABLED == yes ]] || return 0
    preflight_global
    peer=${T_PEER_IP//./\\.}
    ip link del "$T_IF" 2>/dev/null || ip tunnel del "$T_IF" 2>/dev/null || :
    del_rules_matching filter "$C_INPUT" "-s $peer/32 .*-i $WAN_IF "
    del_rules_matching mangle "$C_MSS_FWD" "-[io] $T_IF "
    del_rules_matching mangle "$C_MSS_OUT" "-o $T_IF "
    if [[ $ROLE == iran ]]; then
        del_rules_matching mangle "$C_MANGLE" "-s $peer/32 .*-j RETURN"
        del_rules_matching nat "$C_NAT_PRE" "-s $peer/32 .*-j RETURN"
    fi
    if ! tunnel_preflight || ! make_tunnel; then
        ip link del "$T_IF" 2>/dev/null || :
        printf 'error\n' > "$STATE/tunnels/$id"
        return 1
    fi
    tunnel_outer_rules
    tunnel_mss_rules
    if [[ $ROLE == iran ]]; then ip -4 route replace "$T_DEST/32" dev "$T_IF" table "$TABLE"; fi
    printf 'up %s\n' "$TUN_MTU" > "$STATE/tunnels/$id"
}
# Iran node of a Foreign master created by v4.1+: also reachable through its in-tunnel agent.
tunnel_agent_managed() { [[ $ROLE == iran && -n $T_AGENT_TOKEN && $T_LOCAL_TUN == "$MOTHER_NET".* ]]; }
tunnel_input_rules() {
    local proto
    ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -p icmp -j ACCEPT
    # Replies to connections this server opens over the tunnel (live test, diagnostics).
    ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    # Iran managed by a mother panel: its agent answers only the Foreign tunnel IP (requests are also HMAC-signed).
    if tunnel_agent_managed; then
        ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -p tcp --dport "$AGENT_PORT" -j ACCEPT
    fi
    if [[ $ROLE == foreign ]]; then
        # Forwarded user traffic arrives addressed to the tunnel IP (v4) or the public IP (v3 Iran / TARGET=public).
        for proto in tcp udp; do
            ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -p "$proto" -m conntrack ! --ctstate INVALID -j ACCEPT
            ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$PUBLIC_IP" -p "$proto" -m conntrack ! --ctstate INVALID -j ACCEPT
        done
        ipt -A "$C_INPUT" -i "$T_IF" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    fi
}
tunnel_mss_rules() {
    ipt -t mangle -A "$C_MSS_FWD" -i "$T_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
    ipt -t mangle -A "$C_MSS_FWD" -o "$T_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
    # VXLAN routes its outer packets with the inner packet's mark, which would send them to our own table.
    if [[ $ROLE == iran ]]; then ipt -t mangle -A "$C_MSS_FWD" -o "$T_IF" -j MARK --set-xmark "0x0/$MASK"; fi
    ipt -t mangle -A "$C_MSS_OUT" -o "$T_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
}
# Iran: mark + DNAT selected public ports (or all non-excluded ports) to this tunnel's Foreign server.
tunnel_iran_rules() {
    local proto s dport to
    ip -4 route add "$T_DEST/32" dev "$T_IF" table "$TABLE"
    for proto in tcp udp; do
        if [[ $T_PORTS == all ]]; then
            ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" -j MARK --set-xmark "$MARK/$MASK"
            ipt -t nat -A "$C_NAT_PRE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" -m mark --mark "$MARK/$MASK" -j DNAT --to-destination "$T_DEST"
        else
            for s in $T_PORTS; do
                if [[ $s =~ ^([0-9]+)-([0-9]+)$ ]]; then dport="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"; to=$T_DEST
                elif [[ $s =~ ^([0-9]+):([0-9]+)$ ]]; then dport=${BASH_REMATCH[1]}; to="$T_DEST:${BASH_REMATCH[2]}"
                else dport=$s; to=$T_DEST; fi
                ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$dport" -j MARK --set-xmark "$MARK/$MASK"
                ipt -t nat -A "$C_NAT_PRE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$dport" -m mark --mark "$MARK/$MASK" -j DNAT --to-destination "$to"
            done
        fi
        ipt -A "$C_FORWARD" -i "$WAN_IF" -o "$T_IF" -d "$T_DEST" -p "$proto" -m conntrack --ctstate NEW,ESTABLISHED --ctdir ORIGINAL --ctorigdst "$PUBLIC_IP" -j ACCEPT
    done
    ipt -t nat -A "$C_NAT_POST" -o "$T_IF" -d "$T_DEST" -m conntrack --ctdir ORIGINAL --ctorigdst "$PUBLIC_IP" -j SNAT --to-source "$T_LOCAL_TUN"
    ipt -A "$C_FORWARD" -i "$T_IF" -s "$T_DEST" -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigdst "$PUBLIC_IP" -j ACCEPT
}
iran_exclusions() {
    local proto p ex
    for proto in tcp udp; do
        if [[ $proto == tcp ]]; then ex="$SSH_PORT $EXCLUDE_TCP $PANEL_PORT"; else ex=$EXCLUDE_UDP; fi
        for p in $ex; do
            ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$p" -j RETURN
            ipt -t nat -A "$C_NAT_PRE" -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$p" -j RETURN
        done
    done
}
check_iran_reserved() {
    [[ -z $(ip -4 route show table "$TABLE" 2>/dev/null || :) ]] || die "Routing table $TABLE is used by something else."
    if ip -4 rule show | grep -Eq "^${PRIORITY}:"; then die "Rule priority $PRIORITY is used by something else."; fi
}
apply() {
    root; deps; load_config; lock_runtime; preflight_global
    cleanup_runtime || die 'Cannot clean previous runtime.'
    [[ $ROLE == iran ]] && check_iran_reserved
    trap 'rc=$?; trap - EXIT; if (( rc != 0 )); then warn "Apply failed; cleaning runtime"; cleanup_runtime || warn "Cleanup incomplete"; fi; exit "$rc"' EXIT
    mkdir -p "$STATE/tunnels"; touch "$STATE/active"
    local t p c id up=0 order=()
    while read -r t p c; do
        if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
        ipt -t "$t" -N "$c"
    done < <(chain_specs)
    if [[ $ROLE == iran ]]; then
        ip -4 route add unreachable default metric 42760 table "$TABLE"
        ip -4 rule add priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE"
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || sysctl -w net.ipv4.ip_forward=1 >/dev/null
        ipt -A "$C_INPUT" -i "$WAN_IF" -d "$PUBLIC_IP" -p icmp --icmp-type fragmentation-needed -j ACCEPT
        iran_exclusions
        ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$PUBLIC_IP" -p icmp -m conntrack --ctstate RELATED --ctorigdst "$PUBLIC_IP" -j MARK --set-xmark "$MARK/$MASK"
    else
        ipt -A "$C_INPUT" -i "$WAN_IF" -d "$PUBLIC_IP" -p icmp --icmp-type fragmentation-needed -j ACCEPT
    fi
    # Port-specific tunnels first; the single "all ports" tunnel (if any) is the catch-all.
    for id in $(tunnel_ids); do load_tunnel "$id"; [[ $T_PORTS == all ]] || order+=("$id"); done
    for id in $(tunnel_ids); do load_tunnel "$id"; [[ $T_PORTS == all ]] && order+=("$id"); done
    for id in "${order[@]}"; do
        load_tunnel "$id"
        if [[ $T_ENABLED != yes ]]; then printf 'disabled\n' > "$STATE/tunnels/$id"; continue; fi
        if ! tunnel_preflight; then printf 'error\n' > "$STATE/tunnels/$id"; continue; fi
        if ! make_tunnel; then
            warn "Tunnel $id: could not create a $T_TYPE interface."
            ip link del "$T_IF" 2>/dev/null || :
            printf 'error\n' > "$STATE/tunnels/$id"; continue
        fi
        tunnel_outer_rules
        tunnel_input_rules
        tunnel_mss_rules
        [[ $ROLE == iran ]] && tunnel_iran_rules
        printf 'up %s\n' "$TUN_MTU" > "$STATE/tunnels/$id"
        up=$((up+1))
        log "Tunnel $id ($T_NAME): $T_TYPE $T_IF $T_LOCAL_TUN -> $T_PEER_IP | MTU $TUN_MTU | ports: $T_PORTS"
    done
    # The node agent answers only the mother panel over its tunnel (accepted per tunnel above); never the internet.
    [[ $ROLE == iran ]] && ipt -A "$C_INPUT" -p tcp --dport "$AGENT_PORT" -j DROP
    [[ $ROLE == iran ]] && ipt -A "$C_FORWARD" -o "$TUN_PREFIX+" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    [[ $ROLE == iran ]] && ipt -A "$C_FORWARD" -i "$TUN_PREFIX+" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    while read -r t p c; do
        if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
        [[ $c == "$C_NAT_PRE" ]] && continue
        ipt -t "$t" -I "$p" 1 -j "$c"
    done < <(chain_specs)
    # Destination NAT goes live last, when routes and return rules already exist.
    [[ $ROLE == iran ]] && ipt -t nat -I PREROUTING 1 -j "$C_NAT_PRE"
    trap - EXIT
    ok "SUTAW-Gre $VERSION active ($ROLE, $up tunnel(s) up)."
}
stop_runtime() {
    root; deps; lock_runtime
    cleanup_runtime || die 'Cleanup incomplete.'
    ok 'SUTAW-Gre runtime stopped.'
}
tunnel_ok() {
    local link
    link=$(ip -o -d link show dev "$T_IF" 2>/dev/null) || return 1
    case $T_TYPE in
        wireguard) [[ $link == *wireguard* ]] || return 1;;
        vxlan) [[ $link == *"vxlan id $T_VNI remote $T_PEER_IP "* ]] || return 1;;
        *) [[ $link == *"$T_TYPE"*"remote $T_PEER_IP "* ]] || return 1;;
    esac
    ip -o link show dev "$T_IF" | grep -Eq '<[^>]*\bUP\b' || return 1
    ip -o -4 addr show dev "$T_IF" | grep -Fq "$T_LOCAL_TUN/30"
}
local_health() {
    local t p c id
    [[ -f $STATE/active ]] || return 1
    while read -r t p c; do
        if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
        ipt -t "$t" -C "$p" -j "$c" >/dev/null 2>&1 || return 1
    done < <(chain_specs)
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ $T_ENABLED == yes && $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] || continue
        tunnel_ok || return 1
    done
    if [[ $ROLE == iran ]]; then
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || return 1
        ip -4 rule show priority "$PRIORITY" | grep -q "lookup $TABLE" || return 1
    fi
}
# Per-tunnel ICMP probe; writes "state rtt_ms loss% unix_time" for status/panel.
probe_tunnel() {
    local out loss rtt state=unreachable
    out=$(ping -4 -n -q -I "$T_IF" -c "${1:-3}" -i 0.3 -W 1 "$T_PEER_TUN" 2>/dev/null || :)
    loss=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' <<< "$out"); loss=${loss:-100}
    rtt=$(sed -n 's#.*= [0-9.]*/\([0-9.]*\)/.*#\1#p' <<< "$out"); rtt=${rtt:--}
    [[ $rtt != - ]] && state=reachable
    PROBE="$state $rtt $loss $(date +%s)"
}
health() {
    root; deps
    if ! systemctl is-active --quiet "$SERVICE"; then
        if systemctl is-failed --quiet "$SERVICE" && systemctl is-enabled --quiet "$SERVICE"; then
            warn 'Enabled tunnel service failed; retrying startup.'
            systemctl start "$SERVICE"
        fi
        return 0
    fi
    SUTAW_QUIET=1 load_config
    if ! local_health; then
        warn 'Local tunnel configuration damaged; restarting service once.'
        systemctl try-restart "$SERVICE"
        return 0
    fi
    local id old
    mkdir -p "$STATE/health"
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] || continue
        probe_tunnel 3
        old=$(cut -d' ' -f1 "$STATE/health/$id" 2>/dev/null || :)
        [[ ${PROBE%% *} != "$old" ]] && log "Tunnel $id ($T_PEER_IP): ${PROBE%% *}"
        printf '%s\n' "$PROBE" > "$STATE/health/$id"
    done
    return 0
}
status() {
    root; deps; load_config
    local id st
    printf '\n%sSUTAW-Gre v%s%s | role: %s%s%s | public IP: %s\n' "$B" "$VERSION" "$N" "$C" "$ROLE" "$N" "$PUBLIC_IP"
    printf 'Service: %s (%s)\n' "$(systemctl is-active "$SERVICE" 2>/dev/null || :)" "$(systemctl is-enabled "$SERVICE" 2>/dev/null || :)"
    [[ -n $PANEL_PORT ]] && printf 'Web panel: %s (port %s)\n' "$(systemctl is-active "$PANEL_SERVICE" 2>/dev/null || :)" "$PANEL_PORT"
    if local_health; then ok 'Local configuration check passed.'; else warn 'Local configuration not healthy (service stopped or damaged).'; fi
    printf '\n%s%-4s %-14s %-10s %-16s %-14s %-12s %-22s %s%s\n' "$B" ID NAME TYPE PEER TUNNEL-IP STATE LATENCY/LOSS PORTS "$N"
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        st=$(cut -d' ' -f1 "$STATE/tunnels/$id" 2>/dev/null || echo down)
        local lat='-'
        if [[ $st == up ]] && tunnel_ok; then
            probe_tunnel 5
            read -r ps pr pl _ <<< "$PROBE"
            if [[ $ps == reachable ]]; then st="${G}online${N}"; lat="${pr} ms / ${pl}%"; else st="${R}no-reply${N}"; lat="loss ${pl}%"; fi
        elif [[ $st == disabled ]]; then st="${D}disabled${N}"
        else st="${R}down${N}"; fi
        printf '%-4s %-14s %-10s %-16s %-14s %-21b %-22s %s\n' "$id" "${T_NAME:0:14}" "$T_TYPE" "$T_PEER_IP" "$T_LOCAL_TUN" "$st" "$lat" "$T_PORTS"
    done
    [[ -n $(tunnel_ids) ]] || warn 'No tunnels configured yet.'
    echo
}
probe_mtu() {
    root; deps; load_config
    local id=${1:-} lo=576 hi mid best=0
    id=$(pick_tunnel "$id")
    load_tunnel "$id"
    hi=$(cat "/sys/class/net/$T_IF/mtu" 2>/dev/null) || die 'Tunnel is not running.'
    log "Testing DF ping to $T_PEER_TUN over $T_IF; nothing will be changed."
    while (( lo <= hi )); do
        mid=$(( (lo+hi)/2 ))
        if ping -4 -I "$T_IF" -M "do" -s "$((mid-28))" -c 2 -W 1 "$T_PEER_TUN" >/dev/null 2>&1; then best=$mid; lo=$((mid+1)); else hi=$((mid-1)); fi
    done
    (( best > 0 )) || die 'No DF probe succeeded; check peer connectivity.'
    ok "Largest successful packet through tunnel $id: $best bytes (interface MTU $hi)."
}
