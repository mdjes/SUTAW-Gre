# ---------------------------------------------------------------- Iran: setup & tunnels
detect_wan_defaults() {
    PUBLIC_IP=${PUBLIC_IP:-$(default_public_ip)}
    SSH_PORT=${SSH_PORT:-$(detect_ssh_port)}
    MTU=${MTU:-auto}
}
# Never forward the port of the SSH session we are running in.
keep_session_port() {
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        local cp=${SSH_CONNECTION##* }
        if valid_port "$cp" && [[ $cp != "$SSH_PORT" && " $EXCLUDE_TCP " != *" $cp "* ]]; then
            EXCLUDE_TCP="${EXCLUDE_TCP:+$EXCLUDE_TCP }$cp"; warn "Keeping current SSH session port $cp on this server."
        fi
    fi
}
setup_iran() (
    root; deps
    local src v c
    printf '\n%sIran server setup%s\n' "$B" "$N"
    printf '  1) Standalone: web panel on this Iran server (add Foreign servers with +)\n'
    printf '  2) Connect to a mother panel on a Foreign server (paste its code)\n'
    read -rp 'Select [1]: ' c || c=''
    if [[ ${c:-1} == 2 ]]; then join_cmd; exit; fi
    ROLE=iran PUBLIC_IP='' SSH_PORT='' EXCLUDE_TCP='' EXCLUDE_UDP='' MTU=auto
    if [[ -f $CONFIG ]]; then
        load_config
        [[ $ROLE == iran ]] || die 'This server is configured as Foreign. Uninstall first (menu option 16).'
    fi
    detect_wan_defaults
    ask PUBLIC_IP 'Iran public IPv4' "$PUBLIC_IP"
    ask SSH_PORT 'SSH port (never forwarded)' "$SSH_PORT"
    ask v 'Other local TCP ports to keep on Iran, e.g. "80 443" (Enter = none)' "${EXCLUDE_TCP:--}"; EXCLUDE_TCP=${v/#-/}
    EXCLUDE_TCP=$(norm_specs "$EXCLUDE_TCP"); [[ $EXCLUDE_TCP == all ]] && EXCLUDE_TCP=''
    valid_ip "$PUBLIC_IP" || die 'Invalid IPv4.'
    valid_port "$SSH_PORT" && valid_ports "$EXCLUDE_TCP" && valid_ports "$EXCLUDE_UDP" && valid_mtu "$MTU" || die 'Invalid ports or MTU.'
    keep_session_port
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_global "$STAGE/sutaw-gre.conf"
    src=$(source_file)
    deploy "$src" "$STAGE"
    panel_install --auto
    summary
)
summary() {
    SUTAW_QUIET=1 load_config
    local line='──────────────────────────────────────────────────────────────'
    printf '\n%s%s%s\n' "$G" "$line" "$N"
    printf '  %s✔ SUTAW-Gre %s is installed%s   (%s server, %s)\n' "$B" "$VERSION" "$N" "$ROLE" "$PUBLIC_IP"
    printf '%s%s%s\n' "$G" "$line" "$N"
    if [[ -f $PANEL_CONF ]]; then
        panel_info
        if [[ $ROLE == foreign ]]; then
            printf '  Next: open the panel, press %s+ Add Iran server%s and run the command it gives on each Iran server.\n' "$B" "$N"
        else
            printf '  Next: open the panel, press %s+ Add Foreign server%s and run the command it gives on the Foreign server.\n' "$B" "$N"
        fi
    fi
    printf '\n  Open this menu any time by typing:  %s%smdtun%s\n' "$B" "$G" "$N"
    printf '%s%s%s\n\n' "$G" "$line" "$N"
}
new_token() { od -An -tx1 -N32 /dev/urandom | tr -d ' \n'; }
# stage_new_tunnel PEER PORTS NAME [TYPE] [UDP_PORT] -> writes $STAGE/tunnels/<id>.conf and sets NEW_ID.
stage_new_tunnel() {
    local peer=$1 ports name=${3:-} id i
    ports=$(norm_specs "${2:-all}")
    valid_ip "$peer" || die "Invalid Foreign IPv4: $peer"
    valid_type "${4:-gre}" || die "Invalid tunnel type: $4 (one of: $TYPES)"
    [[ -z ${5:-} ]] || valid_port "$5" || die "Invalid UDP port: $5"
    [[ $peer != "$PUBLIC_IP" ]] || die 'Foreign IP cannot be this server.'
    valid_specs "$ports" || die "Invalid ports: $ports (examples: 2050  2080:443  3000-3100  all)"
    valid_name "$name" || die 'Invalid name (max 40 chars, no quotes or shell symbols).'
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ $T_PEER_IP != "$peer" ]] || die "A tunnel to $peer already exists (id $i)."; done
    id=$(free_tunnel_id)
    T_ID=$id T_NAME=${name:-foreign-$id} T_PEER_IP=$peer T_LOCAL_TUN=10.200.$id.1 T_PEER_TUN=10.200.$id.2
    T_PORTS=$ports T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun
    T_AGENT_TOKEN=$(new_token) T_TYPE=${4:-gre} T_PORT=${5:-} T_CTRL='' T_DIAL='' T_DOMAIN='' T_TUNE='' T_VIA='' T_SHARE='' T_LB='' T_ALLOW='' T_BLOCK=''
    save_tunnel "$STAGE/tunnels/$id.conf"
    # Validate the combined configuration before touching the live system.
    validate_stage || die 'Tunnel rejected.'
    ! is_forward "$T_TYPE" || bh_check_ports
    NEW_ID=$id
}
# Validate live tunnels + staged changes (stage/tunnels, stage/remove) without touching the system.
validate_stage() (
    local tmpconf id
    tmpconf=$(mktemp -d); cp -a "$TUN_DIR"/. "$tmpconf/" 2>/dev/null || :
    if [[ -f $STAGE/remove ]]; then while read -r id; do rm -f "$tmpconf/$id.conf"; done < "$STAGE/remove"; fi
    cp "$STAGE"/tunnels/*.conf "$tmpconf/" 2>/dev/null || :
    if [[ -f $STAGE/sutaw-gre.conf ]]; then CONFIG=$STAGE/sutaw-gre.conf; fi
    TUN_DIR=$tmpconf
    SUTAW_QUIET=1 check_config
    rm -rf "$tmpconf"
)
# tunnel-set-ports ID PORTS [--check]
tunnel_set_ports() (
    root; deps; SUTAW_QUIET=1 load_config
    local id=${1:-} ports check=0
    ports=$(norm_specs "${2:-}")
    [[ ${3:-} == --check ]] && check=1
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    valid_specs "$ports" || die "Invalid ports: $ports (examples: 2050  2080:443  3000-3100  all)"
    SUTAW_QUIET=1 load_tunnel "$id"
    T_PORTS=$ports
    if [[ $ROLE == foreign ]]; then
        # On Foreign the port list is informational (Iran applies it); no restart needed.
        (( check )) || save_tunnel "$TUN_DIR/$id.conf"
        exit 0
    fi
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_tunnel "$STAGE/tunnels/$id.conf"
    validate_stage || die 'Ports rejected.'
    ! is_forward "$T_TYPE" || bh_check_ports
    (( check )) && exit 0
    deploy "$INSTALL_PATH" "$STAGE" >&2
    ok "Tunnel $id ports: $ports"
)
# Mother panel (Foreign): add a tunnel to an Iran server that redeemed an invite.
# tunnel-add-managed --peer IP --local-tun A --peer-tun B --ports P --name N --agent-token T
tunnel_add_managed() (
    root; deps; SUTAW_QUIET=1 load_config
    [[ $ROLE == foreign ]] || die 'Managed tunnels are created on the Foreign (mother) server.'
    local peer='' ltun='' ptun='' ports='all' name='' token='' type=gre udp='' id i existing=''
    while (( $# )); do
        case $1 in
            --peer) peer=$2;; --local-tun) ltun=$2;; --peer-tun) ptun=$2;; --ports) ports=$2;; --name) name=$2;; --agent-token) token=$2;;
            --type) type=$2;; --udp-port) udp=$2;;
            *) die "Unknown option $1";;
        esac
        shift 2
    done
    valid_ip "$peer" && valid_ip "$ltun" && valid_ip "$ptun" && valid_specs "$ports" && valid_name "$name" && valid_token "$token" && valid_type "$type" || die 'Invalid managed tunnel parameters.'
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ $T_PEER_IP == "$peer" ]] && existing=$i; done
    ensure_type "$type" >&2
    id=${existing:-$(free_tunnel_id)}
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    T_ID=$id T_NAME=${name:-iran-$id} T_PEER_IP=$peer T_LOCAL_TUN=$ltun T_PEER_TUN=$ptun T_PORTS=$ports
    T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun T_AGENT_TOKEN=$token
    T_TYPE=$type T_PORT=$udp T_CTRL='' T_DIAL='' T_DOMAIN='' T_TUNE='' T_VIA='' T_SHARE='' T_LB='' T_ALLOW='' T_BLOCK=''
    save_tunnel "$STAGE/tunnels/$id.conf"
    validate_stage || die 'Tunnel rejected.'
    deploy "$INSTALL_PATH" "$STAGE" >&2
    printf '%s\n' "$id"
)
used_nets() { local i; for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; printf '%s,' "${T_LOCAL_TUN%.*}"; done; }
join_code_for() {
    local id=$1
    SUTAW_QUIET=1 load_tunnel "$id"
    local pport=- fp=-
    if [[ -n $PANEL_PORT && -f $CONF_DIR/panel.crt ]]; then
        pport=$PANEL_PORT
        fp=$(openssl x509 -in "$CONF_DIR/panel.crt" -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1)
    fi
    make_join_code_v5 "$PUBLIC_IP" "$T_PEER_IP" "$T_LOCAL_TUN" "$T_PEER_TUN" "$T_PORTS" "$T_MTU" \
        "$T_TYPE" "${T_PORT:--}" "${T_AGENT_TOKEN:--}" "$pport" "$fp" ${T_DIAL:+"$T_DIAL"}
}
print_join() {
    local id=$1 code
    code=$(join_code_for "$id")
    printf '\n%sTunnel %s%s -> %s | ports: %s\n' "$B" "$id" "$N" "$T_PEER_IP" "$T_PORTS"
    printf 'Run this on the Foreign server (%s):\n\n' "$T_PEER_IP"
    printf '  %scurl -fsSL -o sutaw-gre.sh %s && sudo bash sutaw-gre.sh join %s%s\n\n' "$G" "$UPDATE_URL" "$code" "$N"
}
show_join_codes() {
    root; SUTAW_QUIET=1 load_config
    [[ $ROLE == iran ]] || die 'Join codes are generated on the Iran server.'
    local id=${1:-}
    if [[ -n $id ]]; then valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'; print_join "$id"; return; fi
    for id in $(tunnel_ids); do print_join "$id"; done
}
# tunnel-add [--peer IP] [--ports SPEC] [--name NAME] [--yes] [--code-only]
tunnel_add() (
    root; deps; SUTAW_QUIET=1 load_config
    [[ $ROLE == iran ]] || die 'On a Foreign (mother) server add Iran servers from the web panel (+ button).'
    local peer='' ports='' name='' type='' udp='' yes=0 code_only=0
    while (( $# )); do
        case $1 in
            --peer) peer=${2:-}; shift 2;; --ports) ports=${2:-}; shift 2;; --name) name=${2:-}; shift 2;;
            --type) type=${2:-}; shift 2;; --udp-port) udp=${2:-}; shift 2;;
            --yes|-y) yes=1; shift;; --code-only) code_only=1; yes=1; shift;;
            *) die "Unknown option $1";;
        esac
    done
    [[ -n $peer ]] || ask peer 'Foreign public IPv4' ''
    [[ -n $ports ]] || ask ports 'Ports to forward (e.g. 2050 2080:443 3000-3100, or all)' 'all'
    (( yes )) || [[ -n $name ]] || ask name 'Name' "foreign-$(free_tunnel_id)"
    (( yes )) || [[ -n $type ]] || ask type "Tunnel type ($TYPES)" gre
    type=${type:-gre}
    valid_type "$type" || die "Invalid tunnel type: $type (one of: $TYPES)"
    ensure_type "$type" >&2
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    stage_new_tunnel "$peer" "$ports" "$name" "$type" "$udp"
    (( yes )) || confirm "Create tunnel $NEW_ID to $peer?" || exit 0
    if (( code_only )); then
        deploy "$INSTALL_PATH" "$STAGE" >&2
        join_code_for "$NEW_ID"; echo
    else
        deploy "$INSTALL_PATH" "$STAGE"
        print_join "$NEW_ID"
    fi
)
# tunnel-set ID [--type T] [--udp-port P] [--dial iran|foreign] [--domain D] [--mtu M] [--name N] [--ctrl C] [--check]
# Changes one tunnel in place; if the new setup cannot be created the old one is put back.
tunnel_set() (
    root; deps; SUTAW_QUIET=1 load_config
    local id=${1:-} check=0 swap=0 share=0 conf old
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    shift
    SUTAW_QUIET=1 load_tunnel "$id"
    while (( $# )); do
        case $1 in
            --type) valid_type "${2:-}" || die "Invalid tunnel type (one of: $TYPES)"
                    # The domain means something else for DNS (delegated zone) and REALITY (the site it imitates).
                    [[ ${P_KIND[$T_TYPE]} == "${P_KIND[$2]}" || ! ${P_KIND[$T_TYPE]} =~ ^(dns|reality)$ && ! ${P_KIND[$2]} =~ ^(dns|reality)$ ]] || T_DOMAIN=''
                    T_TYPE=$2 swap=1; shift 2;;
            --udp-port) [[ -z ${2:-} ]] || valid_port "$2" || die 'Invalid UDP port.'; T_PORT=${2:-} swap=1; shift 2;;
            --mtu) valid_mtu "${2:-}" || die 'Invalid MTU (576-9000 or auto).'; T_MTU=$2 swap=1; shift 2;;
            --name) valid_name "${2:-}" && [[ -n ${2:-} ]] || die 'Invalid name (max 40 chars, no quotes or shell symbols).'; T_NAME=$2; shift 2;;
            --dial) valid_dial "${2:-}" || die 'Invalid direction (iran or foreign).'; T_DIAL=${2:-} swap=1; shift 2;;
            --domain) valid_domain "${2:-}" || die 'Invalid domain name.'; T_DOMAIN=${2:-} swap=1; shift 2;;
            --tune) valid_tune "${2:-}" || die 'Invalid Backhaul settings.'; T_TUNE=${2:-} swap=1; shift 2;;
            --via) [[ ${2:-} == none ]] || valid_ip "${2:-}" || die 'Invalid relay address (an IPv4, or none).'
                   [[ $2 != "$PUBLIC_IP" && $2 != "$T_PEER_IP" ]] || die 'The relay must be a third server.'
                   T_VIA=${2/#none/} T_REMOTE=${T_VIA:-$T_PEER_IP} swap=1; shift 2;;
            --share) [[ $ROLE == iran ]] || die 'Ports are shared on the Iran server.'
                     [[ ${2:-} == none ]] && T_SHARE='' || { valid_share "${2:-}" && [[ -n $2 ]] || die 'Use: --share "2 3:2" (tunnel ids, optional weight) or none.'; T_SHARE=$2; }
                     share=1; shift 2;;
            --lb) valid_lb "${2:-}" || die 'Use rr, source or standby.'; T_LB=${2:-} share=1; shift 2;;
            --allow|--block) [[ $ROLE == iran ]] || die 'Ports are restricted on the Iran server.'
                     local list=''
                     [[ ${2:-} == none ]] || { valid_cidrs "${2:-}" && [[ -n $2 ]] || die 'Use IPv4 addresses or ranges like 5.6.7.0/24 (at most 64), or none.'; list=$2; }
                     if [[ $1 == --allow ]]; then T_ALLOW=$list; else T_BLOCK=$list; fi
                     shift 2;;
            --ctrl) valid_ctrl "${2:-}" || die 'Invalid control address.'; T_CTRL=$2; shift 2;;
            --check) check=1; shift;;
            *) die "Unknown option $1";;
        esac
    done
    if needs_token "$T_TYPE" && [[ -z $T_AGENT_TOKEN ]]; then die 'This tunnel has no token yet; run its join command on the other server once.'; fi
    (( swap )) && ensure_type "$T_TYPE" >&2
    if is_forward "$T_TYPE" && [[ $ROLE == iran ]]; then
        bh_ports >/dev/null || die "${P_NAME[$T_TYPE]} needs a list of ports (at most $BACKHAUL_MAX_PORTS), not \"all\". Set the ports first."
        (( ! swap )) || bh_check_ports
    fi
    if (( share )); then share_check; fi
    (( check )) && exit 0
    conf=$TUN_DIR/$id.conf old=$(mktemp)
    cp "$conf" "$old"
    save_tunnel "$conf"
    local new=$T_TYPE
    if (( swap )) && ! tunnel_swap "$id"; then
        install -m 0600 "$old" "$conf"; rm -f "$old"
        tunnel_swap "$id" || warn 'The previous tunnel could not be restored either.'
        die "Could not create the $new tunnel; the previous settings were restored."
    fi
    rm -f "$old"
    exec 9>&-   # a swap above still holds the runtime lock, which the steps below take themselves
    # The rules of shared ports span several tunnels, so all rules are written again; no tunnel reconnects.
    if (( share )); then ( lock_runtime; preflight_global; [[ ! -f $STATE/active ]] || rules_write ) || warn 'The shared ports could not be applied; restart the service.'; fi
    # Address lists apply at once, without restarting any tunnel.
    if [[ $ROLE == iran ]]; then ( lock_runtime; preflight_global; [[ ! -f $STATE/active ]] || acl_apply ) || warn 'The address lists could not be applied; restart the service.'; fi
    ok "Tunnel $id updated."
)
# Every tunnel named in SHARE must exist here and be able to carry the ports.
share_check() {
    [[ -n $T_SHARE ]] || return 0
    local m other
    ! is_forward "$T_TYPE" || die 'Port-forwarding tunnels cannot share their ports.'
    for m in $T_SHARE; do
        other=${m%%:*}
        [[ $other == "$id" ]] && continue
        valid_id "$other" && [[ -f $TUN_DIR/$other.conf ]] || die "No tunnel $other on this server."
        ( SUTAW_QUIET=1 load_tunnel "$other"; ! is_forward "$T_TYPE" ) || die "Tunnel $other forwards ports itself and cannot take shared ports."
    done
}
tunnel_rebuild() (
    root; deps; SUTAW_QUIET=1 load_config
    valid_id "${1:-}" && [[ -f $TUN_DIR/$1.conf ]] || die 'Unknown tunnel id.'
    tunnel_swap "$1"
)
tunnel_enable() (
    root; deps; SUTAW_QUIET=1 load_config
    local id=${1:-}
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    [[ ${2:-} == yes || ${2:-} == no ]] || die 'Use yes or no.'
    SUTAW_QUIET=1 load_tunnel "$id"
    [[ $T_ENABLED != "$2" ]] || exit 0
    T_ENABLED=$2
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    save_tunnel "$STAGE/tunnels/$id.conf"
    deploy "$INSTALL_PATH" "$STAGE" >&2
)
# Tunnels made before v5 on a master have no token; the node needs one to report to the panel.
ensure_tokens() {
    root; SUTAW_QUIET=1 load_config
    local id
    [[ $ROLE == iran && -f $PANEL_CONF ]] || return 0
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        [[ -z $T_AGENT_TOKEN && -z $T_CTRL ]] || continue
        T_AGENT_TOKEN=$(new_token)
        save_tunnel "$TUN_DIR/$id.conf"
    done
}
# restore-dir DIR: replace all tunnels with DIR/tunnels/*.conf (validated, with rollback).
restore_dir() (
    root; deps; SUTAW_QUIET=1 load_config
    local dir=${1:-} id f
    [[ -d $dir/tunnels ]] || die 'No backup to restore.'
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    for f in "$dir"/tunnels/*.conf; do
        [[ -f $f ]] || continue
        id=${f##*/}; id=${id%.conf}
        valid_id "$id" || die 'Invalid tunnel id in backup.'
        install -m 0600 "$f" "$STAGE/tunnels/$id.conf"
    done
    tunnel_ids > "$STAGE/remove"
    validate_stage || die 'Backup rejected.'
    deploy "$INSTALL_PATH" "$STAGE" >&2
)
tunnel_del() (
    root; deps; SUTAW_QUIET=1 load_config
    local id=${1:-} yes=0
    [[ ${2:-} == --yes || ${2:-} == -y ]] && yes=1
    if [[ -z $id ]]; then list_tunnels; ask id 'Tunnel id to remove' ''; fi
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    load_tunnel "$id"
    (( yes )) || confirm "Remove tunnel $id ($T_NAME -> $T_PEER_IP)?" || exit 0
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    printf '%s\n' "$id" > "$STAGE/remove"
    # A new tunnel may later get this id, so it leaves every group now.
    local other m keep
    for other in $(tunnel_ids); do
        [[ $other != "$id" ]] || continue
        SUTAW_QUIET=1 load_tunnel "$other"
        keep=''
        for m in $T_SHARE; do [[ ${m%%:*} == "$id" ]] || keep+="${keep:+ }$m"; done
        [[ $keep == "$T_SHARE" ]] || { T_SHARE=$keep; save_tunnel "$STAGE/tunnels/$other.conf"; }
    done
    deploy "$INSTALL_PATH" "$STAGE"
    ok "Tunnel $id removed."
)
list_tunnels() {
    local id
    printf '\n%s%-4s %-16s %-10s %-16s %-15s %s%s\n' "$B" ID NAME TYPE PEER TUNNEL-IP PORTS "$N"
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        printf '%-4s %-16s %-10s %-16s %-15s %s%s\n' "$id" "${T_NAME:0:16}" "$T_TYPE" "$T_PEER_IP" "$T_LOCAL_TUN" "$T_PORTS" "$([[ $T_ENABLED == no ]] && echo ' (disabled)')"
    done
    echo
}
pick_tunnel() {
    local id=${1:-} ids n
    ids=$(tunnel_ids); n=$(wc -w <<< "$ids")
    (( n > 0 )) || die 'No tunnels configured.'
    if [[ -z $id ]]; then
        if (( n == 1 )); then id=$ids; else list_tunnels >&2; read -rp 'Tunnel id: ' id; fi
    fi
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf ]] || die 'Unknown tunnel id.'
    printf '%s' "$id"
}
