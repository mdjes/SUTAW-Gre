# ---------------------------------------------------------------- config files
# Parse KEY='value' lines; never execute config as shell code. Unknown keys are ignored (forward/backward compatible).
parse_kv() {
    local file=$1 prefix=$2 line key value k found
    shift 2
    [[ -f $file && ! -L $file ]] || die "Missing or unsafe file: $file"
    for k in "$@"; do printf -v "${prefix}${k}" '%s' ''; done
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
        [[ $line == *=* ]] || die "Invalid line in $file"
        key=${line%%=*}; value=${line#*=}
        if [[ ${#value} -ge 2 && ( $value == \'*\' || $value == \"*\" ) ]]; then value=${value:1:${#value}-2}; fi
        found=0
        for k in "$@"; do
            if [[ $key == "$k" ]]; then printf -v "${prefix}${k}" '%s' "$value"; found=1; break; fi
        done
        (( found )) || [[ ${SUTAW_QUIET:-} == 1 ]] || warn "Ignoring unknown key '$key' in $file"
    done < "$file"
}
# write_kv FILE KEY=VALUE... (atomic). Values are validated by callers and never contain quotes.
write_kv() {
    local file=$1 tmp kv
    shift
    mkdir -p "$(dirname "$file")"
    tmp=$(mktemp "$file.XXXXXX")
    for kv in "$@"; do
        [[ ${kv#*=} != *\'* && ${kv#*=} != *$'\n'* ]] || { rm -f "$tmp"; die 'Refusing unsafe config value.'; }
        printf "%s='%s'\n" "${kv%%=*}" "${kv#*=}" >> "$tmp"
    done
    chmod 600 "$tmp"; mv -f "$tmp" "$file"
}
save_global() {
    write_kv "${1:-$CONFIG}" "ROLE=$ROLE" "PUBLIC_IP=$PUBLIC_IP" "SSH_PORT=$SSH_PORT" \
        "EXCLUDE_TCP=$EXCLUDE_TCP" "EXCLUDE_UDP=$EXCLUDE_UDP" "MTU=$MTU"
}
save_tunnel() {
    write_kv "$1" "ID=$T_ID" "NAME=$T_NAME" "PEER_IP=$T_PEER_IP" "LOCAL_TUN=$T_LOCAL_TUN" \
        "PEER_TUN=$T_PEER_TUN" "PORTS=$T_PORTS" "MTU=$T_MTU" "ENABLED=$T_ENABLED" "CREATED=$T_CREATED" "TARGET=$T_TARGET" "AGENT_TOKEN=$T_AGENT_TOKEN" \
        "TYPE=${T_TYPE:-gre}" "PORT=${T_PORT:-}" "CTRL=${T_CTRL:-}" "DIAL=${T_DIAL:-}" "DOMAIN=${T_DOMAIN:-}" "TUNE=${T_TUNE:-}" ${T_VIA:+"VIA=$T_VIA"} ${T_SHARE:+"SHARE=$T_SHARE"} ${T_LB:+"LB=$T_LB"} ${T_ALLOW:+"ALLOW=$T_ALLOW"} ${T_BLOCK:+"BLOCK=$T_BLOCK"}
}
load_config() {
    parse_kv "$CONFIG" '' ROLE PUBLIC_IP IRAN_IP FOREIGN_IP SSH_PORT EXCLUDE_TCP EXCLUDE_UDP MTU
    SSH_PORT=${SSH_PORT:-22}; MTU=${MTU:-auto}
    [[ $ROLE == iran || $ROLE == foreign ]] || die 'Invalid role in config.'
    if [[ -z $PUBLIC_IP ]]; then
        if [[ $ROLE == iran ]]; then PUBLIC_IP=$IRAN_IP; else PUBLIC_IP=$FOREIGN_IP; fi
    fi
    valid_ip "$PUBLIC_IP" || die 'Invalid public IPv4 in config.'
    valid_port "$SSH_PORT" && valid_ports "$EXCLUDE_TCP" && valid_ports "$EXCLUDE_UDP" || die 'Invalid port list in config.'
    valid_mtu "$MTU" || die 'Invalid MTU in config.'
    migrate_legacy
    load_panel_port
}
# v2/v3 single-tunnel config (IRAN_IP + FOREIGN_IP) -> v4 global config + tunnel 1 forwarding all ports.
# The legacy 10.200.200.0/30 inner addresses are kept so a not-yet-upgraded peer keeps working.
migrate_legacy() {
    [[ -n $IRAN_IP && -n $FOREIGN_IP ]] || return 0
    [[ $EUID -eq 0 ]] || return 0
    valid_ip "$IRAN_IP" && valid_ip "$FOREIGN_IP" || die 'Invalid legacy endpoint addresses.'
    if [[ -z $(tunnel_ids) ]]; then
        # TARGET=public keeps v3 behaviour (DNAT to the Foreign public IP) so an old Foreign peer keeps accepting it.
        T_ID=1 T_NAME=main T_PORTS=all T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=public T_AGENT_TOKEN='' T_TYPE=gre T_PORT='' T_CTRL='' T_DIAL='' T_DOMAIN='' T_TUNE='' T_VIA='' T_SHARE='' T_LB='' T_ALLOW='' T_BLOCK=''
        if [[ $ROLE == iran ]]; then T_PEER_IP=$FOREIGN_IP T_LOCAL_TUN=$LEGACY_NET.1 T_PEER_TUN=$LEGACY_NET.2
        else T_PEER_IP=$IRAN_IP T_LOCAL_TUN=$LEGACY_NET.2 T_PEER_TUN=$LEGACY_NET.1; fi
        save_tunnel "$TUN_DIR/1.conf"
    fi
    save_global
    IRAN_IP='' FOREIGN_IP=''
    ok 'Migrated single-tunnel configuration to multi-tunnel format (tunnel 1).'
}
load_panel_port() {
    PANEL_PORT=''
    if [[ -f $PANEL_CONF ]]; then
        SUTAW_QUIET=1 parse_kv "$PANEL_CONF" P_ PORT
        valid_port "$P_PORT" && PANEL_PORT=$P_PORT
    fi
    return 0
}
tunnel_ids() {
    local f
    [[ -d $TUN_DIR ]] || return 0
    for f in "$TUN_DIR"/*.conf; do
        [[ -f $f ]] || continue
        f=${f##*/}; f=${f%.conf}
        if valid_id "$f"; then printf '%s\n' "$f"; fi
    done | sort -n
}
load_tunnel_file() {
    parse_kv "$1" T_ ID NAME PEER_IP LOCAL_TUN PEER_TUN PORTS MTU ENABLED CREATED TARGET AGENT_TOKEN TYPE PORT CTRL DIAL DOMAIN TUNE VIA SHARE LB ALLOW BLOCK
}
# Ports and ids that both ends derive from the shared inner subnet (10.B.C.0/30).
tunnel_numbers() {
    local -a o
    IFS=. read -ra o <<< "$T_LOCAL_TUN"
    T_IDX=$(( o[2] + (o[1] == 201 ? 256 : 0) ))
    local base=$T_IDX
    T_VNI=$(( o[1]*256 + o[2] ))
    if [[ -n $T_PROBE ]]; then base=$((base+3000)) T_VNI=$((T_VNI+65536)); fi
    T_UDP=${T_PORT:-$(( 21000 + base ))} T_WGPORT=$(( 22000 + base )) T_RELAY=$(( 23000 + base ))
    T_BHP=$(( 27000 + base )) T_BHE=$(( 28000 + base ))
}
load_tunnel() {
    local id=$1
    parse_kv "$TUN_DIR/$id.conf" T_ ID NAME PEER_IP LOCAL_TUN PEER_TUN PORTS MTU ENABLED CREATED TARGET AGENT_TOKEN TYPE PORT CTRL DIAL DOMAIN TUNE VIA SHARE LB ALLOW BLOCK
    T_ID=$id; T_IF=$TUN_PREFIX$id; T_TARGET=${T_TARGET:-tun}
    [[ -z $T_AGENT_TOKEN ]] || valid_token "$T_AGENT_TOKEN" || die "Tunnel $id: invalid AGENT_TOKEN."
    T_TYPE=${T_TYPE:-gre}
    valid_type "$T_TYPE" || die "Tunnel $id: invalid TYPE."
    [[ -z $T_PORT ]] || valid_port "$T_PORT" || die "Tunnel $id: invalid PORT."
    [[ -z $T_CTRL ]] || valid_ctrl "$T_CTRL" || die "Tunnel $id: invalid CTRL."
    ! needs_token "$T_TYPE" || [[ -n $T_AGENT_TOKEN ]] || die "Tunnel $id: ${P_NAME[$T_TYPE]} needs a tunnel token; run the join command again."
    valid_dial "$T_DIAL" || die "Tunnel $id: invalid DIAL."
    valid_domain "$T_DOMAIN" || die "Tunnel $id: invalid DOMAIN."
    valid_tune "$T_TUNE" || die "Tunnel $id: invalid TUNE."
    [[ -z $T_VIA ]] || valid_ip "$T_VIA" || die "Tunnel $id: invalid VIA."
    valid_share "$T_SHARE" && valid_lb "$T_LB" || die "Tunnel $id: invalid SHARE/LB."
    valid_cidrs "$T_ALLOW" && valid_cidrs "$T_BLOCK" || die "Tunnel $id: invalid ALLOW/BLOCK."
    # Where the packets of the tunnel go: the other server itself, or the relay in front of it.
    T_REMOTE=${T_VIA:-$T_PEER_IP}
    T_MTU=${T_MTU:-auto}; T_ENABLED=${T_ENABLED:-yes}; T_PORTS=${T_PORTS:-all}; T_CREATED=${T_CREATED:-0}
    valid_ip "$T_PEER_IP" && valid_ip "$T_LOCAL_TUN" && valid_ip "$T_PEER_TUN" || die "Tunnel $id: invalid addresses."
    valid_specs "$T_PORTS" && valid_mtu "$T_MTU" && valid_name "$T_NAME" || die "Tunnel $id: invalid ports/MTU/name."
    [[ $T_ENABLED == yes || $T_ENABLED == no ]] || die "Tunnel $id: invalid ENABLED."
    [[ $T_TARGET == tun || $T_TARGET == public ]] || die "Tunnel $id: invalid TARGET."
    T_PROBE=''
    tunnel_numbers
    # Where Iran sends forwarded traffic. The Foreign tunnel IP (default) makes UDP replies from
    # services bound to 0.0.0.0 leave with the right source address; "public" is the v3 behaviour.
    if [[ $T_TARGET == tun ]]; then T_DEST=$T_PEER_TUN; else T_DEST=$T_PEER_IP; fi
}
