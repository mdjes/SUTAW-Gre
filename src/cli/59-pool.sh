# ---------------------------------------------------------------- sharing a tunnel's ports with other servers (Iran)
# A tunnel with SHARE="id[:weight] ..." spreads the new connections of its ports over itself and those tunnels.
# LB: rr = turn by turn, source = one user IP always goes to the same server, standby = others only while it is down.
# Connections stay on the server they started on (conntrack), and a server that stops answering is left out.
C_LB=SUTAWG_LB

valid_share() {
    [[ -z ${1:-} ]] && return 0
    [[ $1 =~ ^[0-9]{1,3}(:[0-9]{1,2})?(\ [0-9]{1,3}(:[0-9]{1,2})?){0,15}$ ]]
}
valid_lb() { [[ -z ${1:-} || $1 == rr || $1 == source || $1 == standby ]]; }
# "id weight" lines of the loaded tunnel's group, itself first (weight 1 unless it is listed).
pool_members() {
    local own=1 m id w
    local -a others=()
    for m in $T_SHARE; do
        id=${m%%:*}; w=1; [[ $m != *:* ]] || w=${m#*:}
        (( 10#$w >= 1 && 10#$w <= 10 )) || w=1
        if [[ $id == "$T_ID" ]]; then own=$((10#$w)); else others+=("$id $((10#$w))"); fi
    done
    printf '%s %s\n' "$T_ID" "$own"
    (( ${#others[@]} == 0 )) || printf '%s\n' "${others[@]}"
}
# "port_match foreign_suffix" per forwarded port spec: the same translation tunnel_iran_rules makes.
pool_specs() {
    local s
    [[ $T_PORTS != all ]] || { printf 'all -\n'; return; }
    for s in $T_PORTS; do
        if [[ $s =~ ^([0-9]+)-([0-9]+)$ ]]; then printf '%s -\n' "${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
        elif [[ $s =~ ^([0-9]+):([0-9]+)$ ]]; then printf '%s :%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        else printf '%s -\n' "$s"; fi
    done
}
# Marks the shared ports and sends them to one chain per port spec; pool_fill writes what those chains do.
pool_rules() {
    local proto dport suffix i=0
    local -a match
    ip -4 route replace "$T_DEST/32" dev "$T_IF" table "$TABLE" 2>/dev/null || :
    while read -r dport suffix; do
        i=$((i+1))
        for proto in tcp udp; do
            match=(-i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto")
            [[ $dport == all ]] || match+=(--dport "$dport")
            ipt -t mangle -A "$C_MANGLE" "${match[@]}" -j MARK --set-xmark "$MARK/$MASK"
            ipt -t nat -N "$C_LB${T_ID}_$i$proto"
            ipt -t nat -A "$C_NAT_PRE" "${match[@]}" -m mark --mark "$MARK/$MASK" -j "$C_LB${T_ID}_$i$proto"
        done
    done < <(pool_specs)
}
# The members that should get new connections now, as "id weight dest" lines.
pool_alive() {
    local id w mode=${T_LB:-rr} primary=$T_ID
    local -a all=() up=()
    while read -r id w; do
        # A subshell keeps the loaded tunnel; only an enabled interface tunnel can take part.
        if line=$(
            [[ -f $TUN_DIR/$id.conf ]] || exit 1
            SUTAW_QUIET=1 load_tunnel "$id"
            [[ $T_ENABLED == yes && $(cat "$STATE/tunnels/$id" 2>/dev/null) == up* ]] && ! is_forward "$T_TYPE" || exit 1
            probe_tunnel 2
            printf '%s %s %s %s\n' "$id" "$w" "$T_DEST" "${PROBE%% *}"
        ); then
            all+=("${line% *}")
            [[ ${line##* } != reachable ]] || up+=("${line% *}")
        fi
    done < <(pool_members)
    # Nothing answers: keep them all, so that the first one back is used at once.
    (( ${#up[@]} )) || up=("${all[@]}")
    (( ${#up[@]} )) || return 0
    if [[ $mode == standby ]]; then
        if [[ ${up[0]%% *} == "$primary" ]]; then printf '%s\n' "${up[0]}"; else printf '%s\n' "${up[@]}"; fi
    else printf '%s\n' "${up[@]}"; fi
}
# Writes the chains of the loaded tunnel in one step (iptables-restore), so no packet meets a half-written set.
pool_fill() {
    local members id w dest proto dport suffix i=0 k n bucket chain own='' rc=0
    local -a seq=() ids=()
    members=$(pool_alive)
    while read -r id w dest; do
        [[ -n $id ]] || continue
        ids+=("$id")
        for (( k=0; k<w; k++ )); do seq+=("$dest"); done
    done <<< "$members"
    n=${#seq[@]}
    # Inside rules_write the lines join its batch; on its own (pool_refresh) this is a batch of its own.
    [[ -n $RULE_BATCH ]] || { own=1; batch_start; }
    while read -r dport suffix; do
        i=$((i+1))
        [[ $suffix != - ]] || suffix=''
        for proto in tcp udp; do
            chain=$C_LB${T_ID}_$i$proto
            ipt -t nat -N "$chain"
            (( n )) || continue
            if [[ ${T_LB:-rr} == source ]]; then
                # 16 slices of the user's address: the same user reaches the same server.
                for (( bucket=0; bucket<16; bucket++ )); do
                    ipt -t nat -A "$chain" -s "0.0.0.$bucket/0.0.0.15" -p "$proto" -j DNAT --to-destination "${seq[$((bucket % n))]}$suffix"
                done
            else
                for (( k=0; k<n-1; k++ )); do
                    ipt -t nat -A "$chain" -p "$proto" -m statistic --mode nth --every "$((n-k))" --packet 0 -j DNAT --to-destination "${seq[$k]}$suffix"
                done
                ipt -t nat -A "$chain" -p "$proto" -j DNAT --to-destination "${seq[$((n-1))]}$suffix"
            fi
        done
    done < <(pool_specs)
    if [[ -n $own ]]; then batch_load nat || rc=1; batch_end; fi
    (( rc == 0 )) || return 1
    printf '%s\n' "${ids[*]-}" > "$STATE/pool-$T_ID"
}
# Every group, after a server stopped or started answering.
pool_refresh() (
    root; SUTAW_QUIET=1 load_config; lock_runtime
    [[ $ROLE == iran && -f $STATE/active ]] || return 0
    local id
    for id in $(tunnel_ids); do
        (
            SUTAW_QUIET=1 load_tunnel "$id"
            [[ -n $T_SHARE && $T_ENABLED == yes ]] && ! is_forward "$T_TYPE" || exit 0
            ipt -t nat -S "$C_NAT_PRE" 2>/dev/null | grep -q -- "-j $C_LB${id}_" || exit 0
            pool_fill
        ) || warn "Tunnel $id: could not update the shared ports."
    done
)
pool_clear() {
    local c
    for c in $(ipt -t nat -S 2>/dev/null | awk -v p="$C_LB" '$1=="-N" && index($2,p)==1 {print $2}'); do
        ipt -t nat -F "$c" 2>/dev/null && ipt -t nat -X "$c" 2>/dev/null || :
    done
    rm -f "${STATE:?}"/pool-*
}
