# ---------------------------------------------------------------- who may use a tunnel's ports (Iran)
# ALLOW and BLOCK are lists of source addresses. Only new connections to the forwarded ports are looked at, so SSH,
# the panel, the server's own connections and connections that are already open are never touched.
C_ACL=SUTAWG_ACL

valid_cidrs() {
    local s ip bits
    local -a list
    read -ra list <<< "${1:-}"
    (( ${#list[@]} <= 64 )) || return 1
    for s in ${list[@]+"${list[@]}"}; do
        [[ $s =~ ^([0-9.]+)(/([0-9]{1,2}))?$ ]] || return 1
        ip=${BASH_REMATCH[1]} bits=${BASH_REMATCH[3]:-32}
        valid_ip "$ip" && (( 10#$bits >= 1 && 10#$bits <= 32 )) || return 1
    done
}
# The rules of the loaded tunnel.
acl_tunnel() {
    local c=$C_ACL$T_ID proto dport suffix s
    local -a match list
    if [[ -n ${T_ALLOW:-}${T_BLOCK:-} ]]; then
        ipt -t mangle -N "$c"
        read -ra list <<< "${T_BLOCK:-}"
        for s in ${list[@]+"${list[@]}"}; do ipt -t mangle -A "$c" -s "$s" -j DROP; done
        if [[ -n ${T_ALLOW:-} ]]; then
            read -ra list <<< "$T_ALLOW"
            for s in "${list[@]}"; do ipt -t mangle -A "$c" -s "$s" -j RETURN; done
            ipt -t mangle -A "$c" -j DROP
        fi
    fi
    while read -r dport suffix; do
        for proto in tcp udp; do
            match=(-i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto")
            [[ $dport == all ]] || match+=(--dport "$dport")
            [[ -z ${T_ALLOW:-}${T_BLOCK:-} ]] || ipt -t mangle -A "$C_ACL" "${match[@]}" -m conntrack --ctstate NEW -j "$c"
            # A port of this tunnel is decided here, so that the rules of an "all ports" tunnel do not apply to it.
            [[ $dport == all ]] || ipt -t mangle -A "$C_ACL" "${match[@]}" -j RETURN
        done
    done < <(pool_specs)
}
acl_clear() {
    local c
    for c in $(ipt -t mangle -S 2>/dev/null | awk -v p="$C_ACL" '$1=="-N" && $2!=p && index($2,p)==1 {print $2}'); do
        ipt -t mangle -F "$c" 2>/dev/null && ipt -t mangle -X "$c" 2>/dev/null || :
    done
}
# The rules of every tunnel, from the tunnel files (recorded for rules_write or acl_apply).
acl_rules() {
    local id any=0 p proto ex
    for id in $(tunnel_ids); do
        ( SUTAW_QUIET=1 load_tunnel "$id"; [[ $T_ENABLED == yes && -n $T_ALLOW$T_BLOCK ]] ) && any=1
    done
    (( any )) || return 0
    # Never filtered: SSH, the panel and other reserved ports, and the other servers of the tunnels themselves.
    for proto in tcp udp; do
        if [[ $proto == tcp ]]; then ex="$SSH_PORT $EXCLUDE_TCP $PANEL_PORT"; else ex=$EXCLUDE_UDP; fi
        for p in $ex; do ipt -t mangle -A "$C_ACL" -p "$proto" --dport "$p" -j RETURN; done
    done
    for id in $(tunnel_ids); do
        (
            SUTAW_QUIET=1 load_tunnel "$id"
            ipt -t mangle -A "$C_ACL" -s "$T_PEER_IP" -j RETURN
            [[ -z $T_VIA ]] || ipt -t mangle -A "$C_ACL" -s "$T_VIA" -j RETURN
        )
    done
    # Tunnels with a port list first; the one that takes all ports is the catch-all.
    for p in list all; do
        for id in $(tunnel_ids); do
            (
                SUTAW_QUIET=1 load_tunnel "$id"
                [[ $T_ENABLED == yes ]] || exit 0
                if [[ $p == all ]]; then [[ $T_PORTS == all ]] || exit 0; else [[ $T_PORTS != all ]] || exit 0; fi
                acl_tunnel
            ) || warn "Tunnel $id: could not restrict its ports."
        done
    done
}
# Writes the address lists again in one step. The C_ACL chain itself exists while the service runs.
acl_apply() {
    local rc=0
    iptables -w 10 -t mangle -S "$C_ACL" >/dev/null 2>&1 || return 0
    batch_start
    ipt -t mangle -N "$C_ACL"
    acl_rules
    batch_load mangle || rc=1
    batch_end
    (( rc )) || chains_prune
    return "$rc"
}
# What saving these lists would add, without changing anything.
acl_preview() (
    root; SUTAW_QUIET=1 load_config; preflight_global
    local id=${1:-}
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    SUTAW_QUIET=1 load_tunnel "$id"
    valid_cidrs "${2:-}" && valid_cidrs "${3:-}" || die 'Use IPv4 addresses or ranges like 5.6.7.0/24 (at most 64).'
    T_ALLOW=${2:-} T_BLOCK=${3:-}
    ipt() { printf 'iptables %s\n' "$*"; }
    acl_tunnel
)
