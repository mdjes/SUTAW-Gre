# ---------------------------------------------------------------- rules in one step
# iptables-restore swaps the contents of the SUTAW chains in a single commit per table, so a change to one tunnel
# never leaves the others without their rules, not even for a moment.
batch_start() { RULE_BATCH=$(mktemp -d); }
batch_end() { rm -rf "$RULE_BATCH"; RULE_BATCH=''; }
rule_record() { # [-t TABLE] -N CHAIN | -A ... | -I ...
    local t=filter
    [[ $1 != -t ]] || { t=$2; shift 2; }
    case $1 in
        -N) printf ':%s - [0:0]\n' "$2" >> "$RULE_BATCH/$t.chains";;
        -A|-I) printf '%s\n' "$*" >> "$RULE_BATCH/$t.rules";;
        *) iptables -w 10 -t "$t" "$@";;
    esac
}
# A listed chain is emptied and refilled. JUMPS (optional) are extra lines for the built-in chains.
batch_load() { # TABLE [JUMPS]
    {
        printf '*%s\n' "$1"
        [[ ! -f $RULE_BATCH/$1.chains ]] || sort -u "$RULE_BATCH/$1.chains"
        [[ ! -f $RULE_BATCH/$1.rules ]] || cat "$RULE_BATCH/$1.rules"
        [[ -z ${2:-} ]] || printf '%s' "$2"
        printf 'COMMIT\n'
    } | iptables-restore -w 10 --noflush
}
# Writes every table. The jumps into the SUTAW chains are put back on top, in a fixed order; destination NAT last.
rules_commit() {
    local table t p c n jumps
    for table in filter mangle nat; do
        jumps=''
        while read -r t p c; do
            [[ $t == "$table" ]] || continue
            if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
            n=$(iptables -w 10 -t "$t" -S "$p" | grep -cx -- "-A $p -j $c" || :)
            while (( n-- > 0 )); do jumps+="-D $p -j $c"$'\n'; done
            jumps+="-I $p 1 -j $c"$'\n'
        done < <(chain_specs)
        batch_load "$table" "$jumps" || return 1
    done
}
# Rules of a running protocol test or live test stay: they were put on top, so they go back on top.
keep_test_rules() {
    local t p c line
    local -a words
    while read -r t p c; do
        while read -r line; do
            read -ra words <<< "${line#-A "$c" }"
            ipt -t "$t" -I "$c" 1 "${words[@]}"
        done < <(iptables -w 10 -t "$t" -S "$c" 2>/dev/null |
            grep -E -- '-[io] sgpr[0-9]+ |--comment "?(outer|acct)-sgpr[0-9]+|--comment "?sutaw-test' | tac || :)
    done < <(chain_specs)
}
# Chains of tunnels that no longer share ports or restrict addresses: nothing jumps to them any more.
chains_prune() {
    local spec t base c rules
    for spec in "nat $C_LB" "mangle $C_ACL"; do
        read -r t base <<< "$spec"
        rules=$(iptables -w 10 -t "$t" -S)
        for c in $(awk -v p="$base" '$1=="-N" && $2!=p && index($2,p)==1 {print $2}' <<< "$rules"); do
            grep -q -- "-j $c\$" <<< "$rules" || { iptables -w 10 -t "$t" -F "$c" && iptables -w 10 -t "$t" -X "$c"; } || :
        done
    done
}
# ---------------------------------------------------------------- runtime
lock_runtime() {
    mkdir -p /run/lock "$STATE"
    exec 9>/run/lock/sutaw-gre-runtime.lock
    flock -w 30 9 || die 'Another SUTAW-Gre runtime operation is active.'
}
chain_specs() {
    printf '%s\n' "filter INPUT $C_INPUT" "filter FORWARD $C_FORWARD" \
        "mangle PREROUTING $C_MANGLE" "mangle PREROUTING $C_ACL" "nat PREROUTING $C_NAT_PRE" \
        "nat POSTROUTING $C_NAT_POST" "mangle FORWARD $C_MSS_FWD" "mangle OUTPUT $C_MSS_OUT"
}
iran_only_chain() { [[ $1 == "$C_FORWARD" || $1 == "$C_MANGLE" || $1 == "$C_ACL" || $1 == "$C_NAT_PRE" || $1 == "$C_NAT_POST" ]]; }
remove_chain() {
    local t=$1 p=$2 c=$3
    while ipt -t "$t" -C "$p" -j "$c" 2>/dev/null; do ipt -t "$t" -D "$p" -j "$c" || return 1; done
    if ipt -t "$t" -S "$c" >/dev/null 2>&1; then ipt -t "$t" -F "$c" && ipt -t "$t" -X "$c" || return 1; fi
}
# All SUTAW GRE interfaces: v4 sgreN plus the v2/v3 interface name.
owned_ifaces() {
    ip -o link show 2>/dev/null | awk -F': ' '{split($2,a,"@"); print a[1]}' |
        grep -E "^((${TUN_PREFIX}|${PROBE_PREFIX})[0-9]{1,3}|${LEGACY_TUN})$" || :
}
# Removes only SUTAW-named chains/interfaces and the exact SUTAW rule; this also cleans v2/v3 leftovers
# (the v2->v3 upgrade bug: old runtime stayed up and blocked the new install).
cleanup_runtime() {
    local t p c i rc=0
    [[ -z $RULE_BATCH ]] || batch_end
    remove_chain nat PREROUTING "$C_NAT_PRE" || rc=1
    pool_clear
    remove_chain mangle PREROUTING "$C_MANGLE" || rc=1
    while read -r t p c; do remove_chain "$t" "$p" "$c" || rc=1; done < <(chain_specs)
    acl_clear
    while ip rule del priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE" 2>/dev/null; do :; done
    ip route del unreachable default metric 42760 table "$TABLE" 2>/dev/null || :
    for i in $(owned_ifaces); do
        ip route flush table "$TABLE" dev "$i" 2>/dev/null || :
        drop_tunnel "$i" || rc=1
    done
    for i in "$RUN_DIR"/carriers/*/; do [[ ! -d $i ]] || stop_carrier "$(basename "$i")"; done
    if (( rc == 0 )); then
        rm -f "$STATE/active" "$STATE/owns-table" "$STATE/route-destination" "$STATE/peer-health" "$STATE/mtu" "$STATE"/forward-* "$STATE"/retry-*
        rm -rf "$STATE/tunnels" "$STATE/links"
    fi
    return "$rc"
}
preflight_global() {
    WAN_IF=$(ip -o -4 addr show | awk -v ip="$PUBLIC_IP" '{split($4,a,"/"); if (a[1]==ip && !seen++) print $2}')
    [[ -n $WAN_IF ]] || die "$PUBLIC_IP is not assigned to any local interface (NAT VPS is not supported)."
    WAN_IF=${WAN_IF%%@*}
    [[ $WAN_IF != lo && ! $WAN_IF =~ ^${TUN_PREFIX}[0-9] ]] || die 'Invalid WAN interface.'
}
# Sets TUN_MTU / MSS for the loaded tunnel; returns 1 if the peer is not routable.
tunnel_preflight() {
    local route dev wan_mtu route_mtu
    route=$(ip -4 route get "$T_REMOTE" from "$PUBLIC_IP" 2>/dev/null) || { warn "Tunnel $T_ID: no route to $T_REMOTE."; return 1; }
    dev=$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}' <<< "$route")
    [[ -n $dev && $dev != lo && ! $dev =~ ^${TUN_PREFIX}[0-9] && $dev != "$LEGACY_TUN" ]] || { warn "Tunnel $T_ID: invalid path to peer."; return 1; }
    wan_mtu=$(cat "/sys/class/net/$dev/mtu")
    route_mtu=$(awk '{for(i=1;i<NF;i++) if($i=="mtu"){print $(i+1);exit}}' <<< "$route")
    if [[ $route_mtu =~ ^[0-9]+$ ]] && (( route_mtu < wan_mtu )); then wan_mtu=$route_mtu; fi
    local overhead=${P_OVERHEAD[$T_TYPE]}
    TUN_MTU=$((wan_mtu-overhead))
    local want=$T_MTU
    [[ $want == auto ]] && want=$MTU
    if [[ $want == auto ]]; then
        if (( TUN_MTU > 1500-overhead )); then TUN_MTU=$((1500-overhead)); fi
    elif (( want < TUN_MTU )); then TUN_MTU=$want; fi
    (( TUN_MTU >= 576 )) || { warn "Tunnel $T_ID: underlying MTU too small."; return 1; }
    MSS=$((TUN_MTU-40))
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
# Everything the interface (or program) of the loaded tunnel is built from. Ports matter here only to the types
# that forward them themselves; for the others they are firewall rules, which change without a reconnect.
link_signature() {
    {
        printf '%s\n' "$T_TYPE" "$T_PEER_IP" "$T_REMOTE" "$T_LOCAL_TUN" "$T_PEER_TUN" "$T_PORT" "$T_MTU" "$T_DIAL" \
            "$T_DOMAIN" "$T_TUNE" "$T_AGENT_TOKEN" "$T_TARGET"
        ! is_forward "$T_TYPE" || printf '%s\n' "$T_PORTS"
    } | sha256sum | cut -d' ' -f1
}
# Creates the interface, or starts the program, of the loaded tunnel.
link_up() {
    mkdir -p "$STATE/tunnels" "$STATE/links"
    if ! tunnel_preflight || ! make_tunnel; then
        warn "Tunnel $T_ID: could not create the ${P_NAME[$T_TYPE]} tunnel."
        printf 'error\n' > "$STATE/tunnels/$T_ID"
        return 1
    fi
    if is_forward "$T_TYPE"; then
        touch "$STATE/forward-$T_ID"
        log "Tunnel $T_ID ($T_NAME): $T_TYPE port forwarding with $T_REMOTE on port $T_UDP | ports: $T_PORTS"
    else
        log "Tunnel $T_ID ($T_NAME): $T_TYPE $T_IF $T_LOCAL_TUN -> $T_PEER_IP${T_VIA:+ via $T_VIA} | MTU $TUN_MTU | ports: $T_PORTS"
    fi
    link_signature > "$STATE/links/$T_ID"
    printf 'up %s\n' "$TUN_MTU" > "$STATE/tunnels/$T_ID"
}
link_down() { # ID
    probe_clean "$1"
    drop_tunnel "$TUN_PREFIX$1" || warn "Tunnel $1: its interface could not be removed."
    rm -f "$STATE/links/$1" "$STATE/forward-$1"
}
# Every SUTAW rule, written again from the tunnels that are running. No interface or program is touched.
rules_write() {
    local t p c id mtu rc=0
    local -a order=() shared=()
    batch_start
    while read -r t p c; do
        if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
        ipt -t "$t" -N "$c"
    done < <(chain_specs)
    ipt -A "$C_INPUT" -i "$WAN_IF" -d "$PUBLIC_IP" -p icmp --icmp-type fragmentation-needed -j ACCEPT
    if [[ $ROLE == iran ]]; then
        iran_exclusions
        ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$PUBLIC_IP" -p icmp -m conntrack --ctstate RELATED --ctorigdst "$PUBLIC_IP" -j MARK --set-xmark "$MARK/$MASK"
    fi
    # Port-specific tunnels first; the single "all ports" tunnel (if any) is the catch-all.
    for id in $(tunnel_ids); do load_tunnel "$id"; [[ $T_PORTS == all ]] || order+=("$id"); done
    for id in $(tunnel_ids); do load_tunnel "$id"; if [[ $T_PORTS == all ]]; then order+=("$id"); fi; done
    for id in ${order[@]+"${order[@]}"}; do
        load_tunnel "$id"
        [[ $T_ENABLED == yes ]] || continue
        if [[ $ROLE == iran && -n $T_SHARE ]] && ! is_forward "$T_TYPE"; then shared+=("$id"); fi
        [[ $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] || continue
        if is_forward "$T_TYPE"; then tunnel_outer_rules; continue; fi
        mtu=$(cat "/sys/class/net/$T_IF/mtu" 2>/dev/null) || continue
        TUN_MTU=$mtu MSS=$((mtu-40))
        tunnel_outer_rules
        tunnel_input_rules
        tunnel_mss_rules
        [[ $ROLE != iran ]] || tunnel_iran_rules
    done
    # Shared ports last: every member tunnel exists now. They keep working when their own tunnel could not start.
    # pool_fill records who receives each group; a group that was switched off leaves no record behind.
    rm -f "${STATE:?}"/pool-*
    for id in ${shared[@]+"${shared[@]}"}; do
        load_tunnel "$id"; tunnel_preflight >/dev/null 2>&1 || :
        pool_rules; pool_fill || warn "Tunnel $id: could not share its ports."
    done
    if [[ $ROLE == iran ]]; then
        acl_rules
        # The node agent answers only the mother panel over its tunnel (accepted per tunnel above); never the internet.
        ipt -A "$C_INPUT" -p tcp --dport "$AGENT_PORT" -j DROP
        ipt -A "$C_FORWARD" -o "$TUN_PREFIX+" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
        ipt -A "$C_FORWARD" -i "$TUN_PREFIX+" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    fi
    keep_test_rules
    rules_commit || rc=1
    batch_end
    (( rc )) || chains_prune
    return "$rc"
}
routing_ensure() {
    [[ $ROLE == iran ]] || return 0
    ip -4 route replace unreachable default metric 42760 table "$TABLE"
    ip -4 rule show priority "$PRIORITY" | grep -q "lookup $TABLE" || ip -4 rule add priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE"
    [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || sysctl -w net.ipv4.ip_forward=1 >/dev/null
}
# Brings what is running in line with the saved settings. A tunnel whose link did not change keeps running.
reconcile() {
    root; deps; load_config; lock_runtime; preflight_global
    [[ -f $STATE/active ]] || die 'The service is not running.'
    mkdir -p "$STATE/tunnels" "$STATE/links"
    routing_ensure
    local id
    # Removed, paused and changed tunnels first, so that their addresses and ports are free for the new ones.
    for id in $({ ls "$STATE/tunnels" "$STATE/links"; owned_ifaces | sed -n "s/^$TUN_PREFIX//p"; } 2>/dev/null | grep -Ex '[0-9]+' | sort -un); do
        if [[ ! -f $TUN_DIR/$id.conf ]]; then
            link_down "$id"; rm -f "$STATE/tunnels/$id" "$STATE/health/$id" "$STATE/retry-$id"
            continue
        fi
        load_tunnel "$id"
        if [[ $T_ENABLED != yes ]]; then link_down "$id"; continue; fi
        [[ $(cat "$STATE/links/$id" 2>/dev/null) == "$(link_signature)" ]] && tunnel_ok || link_down "$id"
    done
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        if [[ $T_ENABLED != yes ]]; then printf 'disabled\n' > "$STATE/tunnels/$id"; continue; fi
        [[ -f $STATE/links/$id ]] || link_up || :
    done
    rules_write || die 'Could not write the firewall rules.'
}
# Rebuild one tunnel (new type, MTU, direction or a repair) without touching the other tunnels.
tunnel_swap() {
    local id=$1 rc=0
    lock_runtime
    load_tunnel "$id"
    [[ -f $STATE/active && $T_ENABLED == yes ]] || return 0
    preflight_global
    link_down "$id"
    link_up || rc=1
    rules_write || rc=1
    return "$rc"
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
    ip -4 route replace "$T_DEST/32" dev "$T_IF" table "$TABLE"
    for proto in tcp udp; do
        if [[ -n $T_SHARE ]]; then
            : # pool_rules forwards these ports
        elif [[ $T_PORTS == all ]]; then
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
    mkdir -p "$STATE/tunnels" "$STATE/links"; touch "$STATE/active"
    routing_ensure
    local id up=0
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        if [[ $T_ENABLED != yes ]]; then printf 'disabled\n' > "$STATE/tunnels/$id"; continue; fi
        if link_up; then up=$((up+1)); fi
    done
    # The rules, and with them destination NAT, go live when routes and interfaces already exist.
    rules_write || die 'Could not write the firewall rules.'
    trap - EXIT
    ok "SUTAW-Gre $VERSION active ($ROLE, $up tunnel(s) up)."
}
stop_runtime() {
    root; deps; lock_runtime
    cleanup_runtime || die 'Cleanup incomplete.'
    ok 'SUTAW-Gre runtime stopped.'
}
local_health() {
    local t p c id
    [[ -f $STATE/active ]] || return 1
    while read -r t p c; do
        if [[ $ROLE == foreign ]] && iran_only_chain "$c"; then continue; fi
        ipt -t "$t" -C "$p" -j "$c" >/dev/null 2>&1 || return 1
    done < <(chain_specs)
    if [[ $ROLE == iran ]]; then
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || return 1
        ip -4 rule show priority "$PRIORITY" | grep -q "lookup $TABLE" || return 1
    fi
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ $T_ENABLED == yes && $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] || continue
        tunnel_ok || return 2
    done
}
# Per-tunnel ICMP probe; writes "state rtt_ms loss% unix_time" for status/panel.
probe_tunnel() {
    local out loss rtt state=unreachable
    if is_forward "$T_TYPE"; then
        rtt=- loss=100
        if [[ $ROLE == iran ]]; then
            read -r rtt loss < <(python3 -I "$HELPER" bhping "$T_BHP" "${1:-3}" "$([[ ${P_VIA[$T_TYPE]} == udp ]] && echo udp || echo tcp)" 2>/dev/null) || :
            [[ ${rtt:=-} == - ]] || state=reachable
        elif bh_connected; then state=reachable loss=0
        fi
        PROBE="$state $rtt ${loss:-100} $(date +%s)"
        return
    fi
    out=$(ping -4 -n -q -I "$T_IF" -c "${1:-3}" -i 0.3 -W 1 "$T_PEER_TUN" 2>/dev/null || :)
    loss=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' <<< "$out"); loss=${loss:-100}
    rtt=$(sed -n 's#.*= [0-9.]*/\([0-9.]*\)/.*#\1#p' <<< "$out"); rtt=${rtt:--}
    [[ $rtt != - ]] && state=reachable
    PROBE="$state $rtt $loss $(date +%s)"
}
# A tunnel that cannot start is tried again after 1, 2, 4 ... minutes, then every half hour.
retry_due() { local next=0; read -r next _ 2>/dev/null < "$STATE/retry-$1" || :; (( $(date +%s) >= ${next:-0} )); }
retry_later() { # ID
    local delay=0
    read -r _ delay 2>/dev/null < "$STATE/retry-$1" || :
    delay=$(( ${delay:-0} ? delay * 2 : 60 )); (( delay <= 1800 )) || delay=1800
    printf '%s %s\n' "$(( $(date +%s) + delay ))" "$delay" > "$STATE/retry-$1"
}
# The count starts again only after the tunnel stayed healthy for one more wait, so one that keeps breaking is not
# rebuilt every minute.
retry_clear() { # ID
    local next=0 delay=0
    read -r next delay 2>/dev/null < "$STATE/retry-$1" || return 0
    (( $(date +%s) < ${next:-0} + ${delay:-0} )) || rm -f "$STATE/retry-$1"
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
    local id old rc=0
    local_health || rc=$?
    if (( rc == 1 )); then
        warn 'Firewall or routing rules are damaged; writing them again.'
        { [[ -f $STATE/active ]] && "$INSTALL_PATH" reconcile; } || systemctl try-restart "$SERVICE"
        return 0
    fi
    # Repair a single broken tunnel, or one that could not start at boot, without interrupting the others.
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ $T_ENABLED == yes ]] || continue
        if [[ $(cat "$STATE/tunnels/$id" 2>/dev/null) != up* ]]; then
            if retry_due "$id" && ( preflight_global && tunnel_preflight ) >/dev/null 2>&1; then
                warn "Tunnel $id is not running; starting it again."
                # Its program may be missing or, after an update, too old: fetch it first.
                { type_supported "$T_TYPE" >/dev/null 2>&1 || "$INSTALL_PATH" type-install "$T_TYPE"; } &&
                    "$INSTALL_PATH" tunnel-rebuild "$id" || retry_later "$id"
            fi
        elif ! tunnel_ok; then
            # A crashing Backhaul process is restarted by systemd; this only covers one that was stopped.
            if retry_due "$id"; then
                warn "Tunnel $id is damaged; rebuilding it."
                "$INSTALL_PATH" tunnel-rebuild "$id" || warn "Tunnel $id could not be rebuilt."
                retry_later "$id"
            fi
        else retry_clear "$id"; fi
        # A test tunnel left behind by an interrupted test.
        if [[ -n $(find "/sys/class/net/$PROBE_PREFIX$id/" -maxdepth 0 -mmin +5 2>/dev/null) ]]; then "$INSTALL_PATH" probe-down "$id" || :; fi
    done
    mkdir -p "$STATE/health"
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] || continue
        probe_tunnel 3
        old=$(cut -d' ' -f1 "$STATE/health/$id" 2>/dev/null || :)
        [[ ${PROBE%% *} != "$old" ]] && log "Tunnel $id ($T_PEER_IP): ${PROBE%% *}"
        printf '%s\n' "$PROBE" > "$STATE/health/$id"
    done
    [[ $ROLE != iran ]] || pool_refresh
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
    ! is_forward "$T_TYPE" || die 'Backhaul tunnels have no interface, so there is no tunnel MTU to test.'
    hi=$(cat "/sys/class/net/$T_IF/mtu" 2>/dev/null) || die 'Tunnel is not running.'
    log "Testing DF ping to $T_PEER_TUN over $T_IF; nothing will be changed."
    while (( lo <= hi )); do
        mid=$(( (lo+hi)/2 ))
        if ping -4 -I "$T_IF" -M "do" -s "$((mid-28))" -c 2 -W 1 "$T_PEER_TUN" >/dev/null 2>&1; then best=$mid; lo=$((mid+1)); else hi=$((mid-1)); fi
    done
    (( best > 0 )) || die 'No DF probe succeeded; check peer connectivity.'
    ok "Largest successful packet through tunnel $id: $best bytes (interface MTU $hi)."
}
