# ---------------------------------------------------------------- Foreign: join
join_cmd() (
    root; deps
    local code=${1:-} src mypub
    [[ -n $code ]] || read -rp 'Paste the code from the Iran server: ' code
    decode_code "$code" || die 'Invalid or damaged code. Copy the whole code from the Iran server.'
    if [[ $J_TYPE == i ]]; then
        mypub=$(default_public_ip)
        valid_ip "$mypub" || die 'Cannot detect this server public IPv4.'
        log "Registering $mypub with the Iran panel at $J_IRAN:$J_PPORT ..."
        local helper; helper=$(mktemp); trap 'rm -f "$helper"' EXIT
        helper_src > "$helper"
        code=$(python3 -I "$helper" redeem "$J_IRAN" "$J_PPORT" "$J_TOKEN" "$J_FP" "$mypub") || die 'Registration failed.'
        decode_code "$code" && [[ $J_TYPE == j ]] || die 'Iran panel returned an invalid code.'
    fi
    if [[ $J_TYPE == r ]]; then join_mother; exit; fi
    [[ $J_TYPE == j ]] || die 'This is not a join code (test codes are used with: test <code>).'
    ip -o -4 addr show | awk '{split($4,a,"/"); print a[1]}' | grep -Fxq "$J_FOREIGN" ||
        die "This code is for Foreign server $J_FOREIGN, but that IP is not on this server."
    ROLE=foreign PUBLIC_IP=$J_FOREIGN SSH_PORT=$(detect_ssh_port) EXCLUDE_TCP='' EXCLUDE_UDP='' MTU=auto
    if [[ -f $CONFIG ]]; then
        SUTAW_QUIET=1 load_config
        [[ $ROLE == foreign ]] || die 'This server is configured as Iran. A server is either Iran or Foreign.'
        [[ $PUBLIC_IP == "$J_FOREIGN" ]] || die "Configured public IP is $PUBLIC_IP but the code targets $J_FOREIGN."
    fi
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_global "$STAGE/sutaw-gre.conf"
    local id existing=''
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        if [[ $T_PEER_IP == "$J_IRAN" ]]; then existing=$id; fi
    done
    if [[ -n $existing ]]; then id=$existing; log "Updating existing tunnel $id to $J_IRAN."
    else
        id=$(free_tunnel_id)
        for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ ${T_LOCAL_TUN%.*} != "${J_FTUN%.*}" ]] || die "Inner subnet ${J_FTUN%.*}.0/30 already used by tunnel $i."; done
    fi
    T_ID=$id T_NAME=iran-$id T_PEER_IP=$J_IRAN T_LOCAL_TUN=$J_FTUN T_PEER_TUN=$J_ITUN T_PORTS=$J_PORTS
    T_MTU=$J_MTU T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun T_AGENT_TOKEN=$J_TOKEN
    T_TYPE=$J_TTYPE T_PORT=$J_UDP T_CTRL=${J_PPORT:+$J_IRAN:$J_PPORT:$J_FP} T_DIAL=$J_DIAL T_DOMAIN='' T_TUNE='' T_VIA='' T_SHARE='' T_LB='' T_ALLOW='' T_BLOCK=''
    ensure_type "$T_TYPE"
    save_tunnel "$STAGE/tunnels/$id.conf"
    src=$(source_file)
    deploy "$src" "$STAGE"
    sleep 2
    SUTAW_QUIET=1 load_config; load_tunnel "$id"
    probe_tunnel 4
    if [[ ${PROBE%% *} == reachable ]]; then ok "Connected! Tunnel to Iran $J_IRAN is up (latency $(cut -d' ' -f2 <<< "$PROBE") ms)."
    else warn "Tunnel created but Iran $J_IRAN does not answer yet. The panel shows why and can switch the tunnel type."; fi
    [[ -z $T_CTRL ]] || ok 'This server now reports to the panel; tests and changes are done there.'
    printf '\n  Open the menu any time by typing:  %s%smdtun%s\n\n' "$B" "$G" "$N"
)
# Iran side of a mother-panel invite (SGR- code): register with the Foreign panel, then build the tunnel.
join_mother() {
    local helper resp itun ftun name token type udp src
    ROLE=iran PUBLIC_IP='' SSH_PORT='' EXCLUDE_TCP='' EXCLUDE_UDP='' MTU=auto
    if [[ -f $CONFIG ]]; then
        SUTAW_QUIET=1 load_config
        [[ $ROLE == iran ]] || die 'This server is configured as Foreign; mother-panel codes are run on Iran servers.'
    fi
    detect_wan_defaults
    valid_ip "$PUBLIC_IP" || die 'Cannot detect this server public IPv4.'
    keep_session_port
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_global "$STAGE/sutaw-gre.conf"
    # Validate the port list against this Iran server first, so nothing is created on Foreign if it would fail here.
    local existing='' i
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ $T_PEER_IP == "$J_FOREIGN" ]] && existing=$i; done
    if [[ -n $existing ]]; then printf '%s\n' "$existing" > "$STAGE/remove"; fi
    stage_new_tunnel "$J_FOREIGN" "$J_PORTS" "mother"
    log "Registering $PUBLIC_IP with the mother panel at $J_FOREIGN:$J_PPORT ..."
    helper=$(mktemp); helper_src > "$helper"
    resp=$(python3 -I "$helper" redeem-iran "$J_FOREIGN" "$J_PPORT" "$J_TOKEN" "$J_FP" "$PUBLIC_IP" "$(used_nets)") || { rm -f "$helper"; die 'Registration failed.'; }
    rm -f "$helper"
    read -r itun ftun token name type udp <<< "$resp"
    type=${type:-gre}
    valid_ip "$itun" && valid_ip "$ftun" && valid_token "$token" && valid_type "$type" && { [[ -z $udp ]] || valid_port "$udp"; } || die 'Mother panel returned invalid data.'
    [[ -n $name ]] && valid_name "$name" || name=mother
    SUTAW_QUIET=1 load_tunnel_file "$STAGE/tunnels/$NEW_ID.conf"
    T_LOCAL_TUN=$itun T_PEER_TUN=$ftun T_AGENT_TOKEN=$token T_NAME=$name
    T_TYPE=$type T_PORT=$udp T_CTRL=$J_FOREIGN:$J_PPORT:$J_FP T_DIAL='' T_DOMAIN='' T_TUNE='' T_VIA='' T_SHARE='' T_LB='' T_ALLOW='' T_BLOCK=''
    ensure_type "$type"
    save_tunnel "$STAGE/tunnels/$NEW_ID.conf"
    validate_stage || die 'Tunnel rejected.'
    src=$(source_file)
    deploy "$src" "$STAGE"
    sleep 2
    SUTAW_QUIET=1 load_config; load_tunnel "$NEW_ID"
    probe_tunnel 4
    if [[ ${PROBE%% *} == reachable ]]; then ok "Connected to mother panel server $J_FOREIGN (latency $(cut -d' ' -f2 <<< "$PROBE") ms). Manage it from the panel."
    else warn "Tunnel created but $J_FOREIGN does not answer yet; the panel shows why and can switch the tunnel type."; fi
    printf '\n  Open the menu any time by typing:  %s%smdtun%s\n\n' "$B" "$G" "$N"
}
setup_foreign() (
    root; deps
    printf '\n%sForeign server setup%s\n' "$B" "$N"
    printf '  1) Mother panel on this Foreign server: manage many Iran servers from here (recommended)\n'
    printf '  2) Join an Iran server using a code from its panel / menu\n'
    printf '  3) Manual: connect to an older single-tunnel Iran server\n'
    local c src; read -rp 'Select [1]: ' c || c=''
    case ${c:-1} in
        2) join_cmd; exit;;
        3) local iran foreign itun
           ask iran 'Iran public IPv4' ''
           ask foreign 'This Foreign server public IPv4' "$(default_public_ip)"
           ask itun 'Iran tunnel IP' "$LEGACY_NET.1"
           valid_ip "$iran" && valid_ip "$foreign" && valid_ip "$itun" && [[ $itun =~ \.1$ ]] || die 'Invalid input.'
           join_cmd "$(make_join_code "$iran" "$foreign" "$itun" "${itun%.1}.2" all auto)"; exit;;
    esac
    ROLE=foreign PUBLIC_IP='' SSH_PORT='' EXCLUDE_TCP='' EXCLUDE_UDP='' MTU=auto
    if [[ -f $CONFIG ]]; then
        load_config
        [[ $ROLE == foreign ]] || die 'This server is configured as Iran. Uninstall first (menu option 16).'
    fi
    detect_wan_defaults
    ask PUBLIC_IP 'This Foreign server public IPv4' "$PUBLIC_IP"
    valid_ip "$PUBLIC_IP" || die 'Invalid IPv4.'
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_global "$STAGE/sutaw-gre.conf"
    src=$(source_file)
    deploy "$src" "$STAGE"
    panel_install --auto
    summary
)
