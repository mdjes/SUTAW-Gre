# ---------------------------------------------------------------- Backhaul core (github.com/Musixal/Backhaul, AGPL-3.0)
# A port forwarder, not a network interface: the Iran server listens on the tunnel's ports and the Foreign server
# dials in and connects each of them to 127.0.0.1. The bh-* types therefore need an explicit port list and have no
# tunnel addresses; health and speed are measured through one extra forwarded port that only this server can reach.
BACKHAUL_VERSION=0.7.2
BACKHAUL_COMMIT=df7966f8f725837a680ea7b90bd37ea52666c277
# Upstream plus tools/patches/backhaul-tls-pin.patch: the dialing end accepts only the expected server key
# (WSS, WSSMUX). Upstream checks no certificate at all, so anyone on the path could have read the token.
BACKHAUL_RELEASE=backhaul-$BACKHAUL_VERSION-pin1
BACKHAUL_BIN=$LIB_DIR/backhaul-pin
BACKHAUL_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/$BACKHAUL_RELEASE/backhaul-linux
BACKHAUL_MAX_PORTS=256
declare -A BACKHAUL_SHA=([amd64]='ba722cd9524cf8702bc73d36e32996b6ee2bb9c2fa093964b3ec5cd57c98f81f' [arm64]='ed0308cc608ce4caf21c7b9d1ccce2399328822161f3ee6180fc74d95d3f38a3')
# The unpatched 0.7.2 that 6.2 and older installed. It still serves where nothing has to be checked.
BACKHAUL_OLD_BIN=$LIB_DIR/backhaul
declare -A BACKHAUL_OLD_SHA=([amd64]='00f95b6b64294cf5dfaa00ead0b755dc541aa13bf79fddcacdad6ba831a43078' [arm64]='d8fd9700614e393900d83b5398208eaafd30ee97c4552d49d9e5ba5155b0c92e')

# The kinds that forward ports themselves, with no network interface.
is_forward() { [[ ${P_KIND[$1]:-} == @(backhaul|backpack|reality) ]]; }
backhaul_ok() {
    local want=${BACKHAUL_SHA[$(machine_arch)]:-none}
    [[ -x $BACKHAUL_BIN && $(sha256sum "$BACKHAUL_BIN" | cut -d' ' -f1) == "$want" ]]
}
# The program this end runs for a transport. Only the dialing end of WSS/WSSMUX has to check a certificate, so
# everywhere else the old program still does while the new one cannot be downloaded.
backhaul_program() { # TYPE
    local want=${BACKHAUL_OLD_SHA[$(machine_arch)]:-none}
    if backhaul_ok; then printf '%s\n' "$BACKHAUL_BIN"
    elif [[ ${ROLE:-} == iran || ${P_VIA[$1]} != wss* ]] && [[ -x $BACKHAUL_OLD_BIN && $(sha256sum "$BACKHAUL_OLD_BIN" | cut -d' ' -f1) == "$want" ]]; then
        printf '%s\n' "$BACKHAUL_OLD_BIN"
    else return 1; fi
}
install_backhaul() { install_pinned Backhaul "$BACKHAUL_BIN" "$BACKHAUL_URL" "${BACKHAUL_SHA[$(machine_arch)]:-}" "${1:-}"; }

# --- tuning: "profile=NAME,key=value,..." kept in the tunnel's TUNE setting; both ends use the same string
valid_tune() {
    local kv k v
    [[ -z ${1:-} ]] && return 0
    [[ $1 =~ ^[a-z_]+=[a-z0-9]+(,[a-z_]+=[a-z0-9]+)*$ ]] || return 1
    for kv in ${1//,/ }; do
        k=${kv%%=*} v=${kv#*=}
        if [[ $k == profile ]]; then [[ -n ${BH_PROFILE[$v]+x} ]] || return 1; continue; fi
        [[ -n ${BH_TOML[$k]:-} && $v =~ ^[0-9]{1,9}$ ]] && (( 10#$v >= BH_MIN[$k] && 10#$v <= BH_MAX[$k] )) || return 1
    done
    (( $(bh_value streambuf "$1") <= $(bh_value recvbuf "$1") ))
}
# bh_value KEY TUNE: an explicit setting wins over the profile, which wins over Backhaul's own default.
bh_value() {
    local kv out=${BH_DEF[$1]} profile=''
    for kv in ${2//,/ }; do [[ ${kv%%=*} != profile ]] || profile=${kv#*=}; done
    for kv in ${BH_PROFILE[${profile:-balanced}]:-} ${2//,/ }; do [[ ${kv%%=*} != "$1" ]] || out=${kv#*=}; done
    printf '%s\n' "$((10#$out))"
}
# bh_settings SIDE VIA: the TOML lines that this side and this transport actually read.
bh_settings() {
    local k v
    for k in $BH_KEYS; do
        [[ ${BH_SIDE[$k]} == both || ${BH_SIDE[$k]} == "$1" ]] || continue
        [[ -z ${BH_MUX[$k]} || $2 == *mux ]] || continue
        [[ -z ${BH_TCPONLY[$k]} || $2 != udp ]] || continue
        v=$(bh_value "$k" "$T_TUNE")
        if [[ -n ${BH_BOOL[$k]} ]]; then if (( v )); then v=true; else v=false; fi; fi
        printf '%s = %s\n' "${BH_TOML[$k]}" "$v"
    done
}

# --- ports
# "LISTEN TARGET" for every forwarded port of the loaded tunnel.
bh_ports() {
    local s lo hi p n=0
    [[ $T_PORTS != all ]] || return 1
    for s in $T_PORTS; do
        if [[ $s =~ ^([0-9]+):([0-9]+)$ ]]; then printf '%d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"; n=$((n+1))
        else
            read -r lo hi < <(spec_range "$s")
            (( hi - lo < BACKHAUL_MAX_PORTS )) || return 1
            for ((p = lo; p <= hi; p++)); do printf '%d %d\n' "$p" "$p"; n=$((n+1)); done
        fi
        (( n <= BACKHAUL_MAX_PORTS )) || return 1
    done
}
# The first wanted port that another program holds. Our own forwarders do not count: a restart frees them.
bh_busy_port() {
    local lp tp proto flag
    while read -r lp tp; do
        for proto in $(bh_protos "$T_TYPE"); do
            flag=t; [[ $proto == tcp ]] || flag=u
            if ss -Hlnp"$flag" "sport = :$lp" 2>/dev/null | grep -qvE '"(backhaul|backhaul-pin|backpack|xray)"'; then printf '%s/%s\n' "$lp" "$proto"; return 0; fi
        done
    done < <(bh_ports)
    return 1
}
bh_check_ports() {
    local busy
    busy=$(bh_busy_port) || return 0
    die "Port $busy is used by another program on this server, so the tunnel cannot listen on it."
}
bh_protos() { case ${P_KIND[$1]}:${P_VIA[$1]} in backpack:*|*:tcp) echo tcp udp;; *:udp) echo udp;; *) echo tcp;; esac; }
bh_token() { derive sutaw-backhaul token | od -An -v -tx1 | tr -d ' \n'; }
# The listening end's TLS key (EC P-256) comes from the tunnel token, so the dialing end knows which key to
# expect without any exchange. The bytes around it are the DER form of such a key.
bh_tls_key() {
    { printf '\x30\x31\x02\x01\x01\x04\x20'; derive sutaw-backhaul tls; printf '\xa0\x0a\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07'; } |
        openssl ec -inform DER 2>/dev/null
}
bh_tls_pin() { bh_tls_key | openssl pkey -pubout -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1; }
bh_cert() { # DIR
    bh_tls_key > "$1/leaf.key" && openssl req -new -x509 -key "$1/leaf.key" -sha256 -days 3650 -subj /CN=node \
        -addext "subjectAltName=IP:$PUBLIC_IP" -out "$1/leaf.crt"
}

# The config file of this end. The Iran end is Backhaul's "server" (it listens), the Foreign end its "client".
bh_config() { # TOKEN CERT_DIR
    local via=${P_VIA[$T_TYPE]} side=client lp tp list=''
    [[ $ROLE == iran ]] && side=server
    printf '[%s]\n' "$side"
    if [[ $side == server ]]; then printf 'bind_addr = "%s:%s"\n' "$PUBLIC_IP" "$T_UDP"
    else printf 'remote_addr = "%s:%s"\n' "$T_REMOTE" "$T_UDP"; fi
    printf 'transport = "%s"\ntoken = "%s"\n' "$via" "$1"
    bh_settings "$side" "$via"
    # Backhaul would otherwise raise kernel buffers by itself, open a web page on every address and count traffic.
    printf '%s\n' 'log_level = "info"' 'skip_optz = true' 'sniffer = false' 'web_port = 0'
    if [[ $side == client && $via == wss* ]]; then printf 'tls_pin = "%s"\n' "$(bh_tls_pin)"; fi
    [[ $side == server ]] || return 0
    [[ $via != tcp ]] || echo 'accept_udp = true'
    [[ $via != wss* ]] || printf 'tls_cert = "%s"\ntls_key = "%s"\n' "$2/leaf.crt" "$2/leaf.key"
    if [[ -z $T_PROBE ]]; then
        while read -r lp tp; do list+="\"$PUBLIC_IP:$lp=127.0.0.1:$tp\", "; done < <(bh_ports)
    fi
    printf 'ports = [%s"127.0.0.1:%s=127.0.0.1:%s"]\n' "$list" "$T_BHP" "$T_BHE"
}
up_backhaul() {
    local via=${P_VIA[$T_TYPE]} token lp tp proto bin
    bin=$(backhaul_program "$T_TYPE") || { warn 'The Backhaul core is not installed (mdtun core-install backhaul).'; return 1; }
    [[ -n $T_PROBE ]] || bh_ports >/dev/null || { warn "Backhaul needs a list of ports (at most $BACKHAUL_MAX_PORTS), not \"all\"."; return 1; }
    new_carrier_dir
    token=$(bh_token)
    if [[ $ROLE == iran ]]; then
        # Backhaul exits when any of its ports is taken, so say which one beforehand.
        for proto in tcp udp; do
            [[ $proto == tcp || $via == udp ]] || continue
            ! port_taken "$proto" "$T_UDP" || { warn "Port $T_UDP is used by another program."; return 1; }
        done
        if [[ -z $T_PROBE ]]; then
            while read -r lp tp; do
                for proto in $(bh_protos "$T_TYPE"); do
                    ! port_taken "$proto" "$lp" || { warn "Port $lp ($proto) is already used by a program on this server."; return 1; }
                done
            done < <(bh_ports)
        fi
        [[ $via != wss* ]] || bh_cert "$CDIR" 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    fi
    bh_config "$token" "$CDIR" > "$CDIR/backhaul.toml"
    {
        # The Foreign end also answers the health and speed checks that arrive through the tunnel.
        [[ $ROLE == iran ]] || printf 'python3 -I %q bhecho %s &\n' "$HELPER" "$T_BHE"
        # Backhaul can log the token it expected; it must not reach the journal.
        printf 'exec > >(exec sed -u "s/%s/[token]/g") 2>&1\n' "$token"
        printf 'exec %q -c %q\n' "$bin" "$CDIR/backhaul.toml"
    } > "$CDIR/run"
    chmod 600 "$CDIR/run" "$CDIR/backhaul.toml"
    # How the panel measures this tunnel: the probe port on Iran, and which socket type it speaks.
    printf '%s %s %s\n' "$ROLE" "$T_BHP" "$([[ $via == udp ]] && echo udp || echo tcp)" > "$CDIR/forward"
    start_carrier
}
bh_firewall() {
    local net=${P_NET[$T_TYPE]} proto lp tp dir=--dport out=--sport
    local -a tag=(-m comment --comment "outer-$T_IF") ends=(-i "$WAN_IF" -s "$T_REMOTE" -d "$PUBLIC_IP")
    local -a protos=("$net")
    # Backhaul's UDP transport has a TCP control connection; BackPack's KCP and QUIC are UDP only.
    [[ $net != udp || ${P_KIND[$T_TYPE]} == backpack ]] || protos=(tcp udp)
    if [[ $ROLE != iran ]]; then dir=--sport out=--dport; fi
    for proto in "${protos[@]}"; do
        # The tunnel port answers only the peer: the token travels unencrypted on most transports.
        [[ $ROLE != iran ]] || ipt -I "$C_INPUT" 1 -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$T_UDP" "${tag[@]}" -j DROP
        accept_outer "${ends[@]}" -p "$proto" "$dir" "$T_UDP" "${tag[@]}"
    done
    if [[ $ROLE == iran && -z $T_PROBE ]]; then
        while read -r lp tp; do
            for proto in $(bh_protos "$T_TYPE"); do accept_outer -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$lp" "${tag[@]}"; done
        done < <(bh_ports)
    fi
    # Rules without a target only count; the panel reads them as this tunnel's traffic. They must come first.
    for proto in "${protos[@]}"; do
        ipt -I "$C_INPUT" 1 "${ends[@]}" -p "$proto" "$dir" "$T_UDP" -m comment --comment "acct-$T_IF"
        ipt -t mangle -I "$C_MSS_OUT" 1 -d "$T_REMOTE" -p "$proto" "$out" "$T_UDP" -m comment --comment "acct-$T_IF"
    done
}
# Up and, on the Foreign end, connected to Iran. REALITY is the other way round: Iran connects to Foreign.
bh_connected() {
    local port=dport
    # BackPack's KCP and QUIC leave no connected socket to look at, so the engine is asked.
    [[ ${P_KIND[$T_TYPE]} != backpack ]] || { python3 -I "$HELPER" bpstatus "$T_IF"; return; }
    [[ ${P_KIND[$T_TYPE]} != reality ]] || port=sport
    [[ -n $(ss -Htn state established "dst $T_REMOTE and $port = :$T_UDP" 2>/dev/null) ]]
}

# The config this end runs with, token hidden (the panel's export and preview).
tunnel_config() {
    valid_id "${1:-}" && [[ -f $TUN_DIR/$1.conf ]] || die 'Unknown tunnel id.'
    load_tunnel "$1"
    case ${P_KIND[$T_TYPE]} in
        backhaul) bh_config '[hidden]' "$RUN_DIR/carriers/$T_IF";;
        backpack) bp_config '[hidden]' "$RUN_DIR/carriers/$T_IF";;
        reality) reality_config hide;;
        frp) frp_config '[hidden]' "$RUN_DIR/carriers/$T_IF";;
        rathole) rathole_config '[hidden]' '[hidden]' "$(wg_pub "$(rathole_private)")";;
        hysteria) hysteria_config '[hidden]' "$([[ ${P_VIA[$T_TYPE]} != salamander ]] || echo '[hidden]')" "$RUN_DIR/carriers/$T_IF";;
        *) die "${P_NAME[$T_TYPE]} has no config file to show.";;
    esac
}

# ---------------------------------------------------------------- cores: the programs the tunnel types run on
core_of() { # TYPE
    case ${P_KIND[$1]} in
        kernel) echo kernel;; wireguard) echo wireguard;; openvpn) echo openvpn;; dns) echo iodine;;
        carrier) echo gost;; backhaul) echo backhaul;; backpack) echo backpack;; reality) echo xray;; faketcp) echo udp2raw;;
        frp) echo frp;; rathole) echo rathole;; hysteria) echo hysteria;;
    esac
}
core_users() { # CORE: ids of enabled tunnels that need it
    local id
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        [[ $(core_of "$T_TYPE") == "$1" || ( $1 == wireguard && $(core_of "$T_TYPE") == @(gost|udp2raw|frp|rathole|hysteria) ) ]] && printf '%s ' "$id"
    done
    return 0
}
core_rss() { # BINARY_PATH: resident memory of its running processes, bytes
    local p kb total=0
    for p in /proc/[0-9]*; do
        [[ $(readlink "$p/exe" 2>/dev/null) == "$1" ]] || continue
        kb=$(awk '/^VmRSS:/ {print $2}' "$p/status" 2>/dev/null) || continue
        total=$((total + ${kb:-0}))
    done
    printf '%s\n' "$((total * 1024))"
}
core_row() { # ID INSTALLED VERSION INTEGRITY PATH
    local rss=0 users
    [[ -z $5 || $2 != true ]] || rss=$(core_rss "$5")
    users=$(core_users "$1")
    printf '{"id":"%s","installed":%s,"version":"%s","integrity":"%s","rss":%s,"tunnels":[%s]}' \
        "$1" "$2" "$(tr -cd 'A-Za-z0-9 .:_+~-' <<< "$3")" "$4" "$rss" "$(tr ' ' '\n' <<< "$users" | grep . | paste -sd, -)"
}
pinned_state() { # BIN SHA
    if [[ ! -x $1 ]]; then echo 'false - -'
    elif [[ $(sha256sum "$1" | cut -d' ' -f1) == "$2" ]]; then echo 'true pinned verified'
    else echo 'true unknown mismatch'; fi
}
package_row() { # ID COMMAND PACKAGE
    local path v
    path=$(command -v "$2" 2>/dev/null) || { core_row "$1" false '' none ''; return; }
    v=$(dpkg-query -W -f='${Version}' "$3" 2>/dev/null) || v=''
    core_row "$1" true "$v" package "$(readlink -f "$path")"
}
cores_json() {
    SUTAW_QUIET=1 load_config
    local ok v integ
    printf '['
    core_row kernel true "$(uname -r)" kernel ''
    printf ,; package_row wireguard wg wireguard-tools
    printf ,; package_row openvpn openvpn openvpn
    printf ,; package_row iodine iodined iodine
    read -r ok v integ < <(pinned_state "$GOST_BIN" "${GOST_SHA[$(machine_arch)]:-}")
    [[ $v != pinned ]] || v='3 (648a12e)'
    printf ,; core_row gost "$ok" "$v" "$integ" "$GOST_BIN"
    local bh=$BACKHAUL_BIN sha=${BACKHAUL_SHA[$(machine_arch)]:-} label=+tls-pin
    if [[ ! -x $bh && -x $BACKHAUL_OLD_BIN ]]; then bh=$BACKHAUL_OLD_BIN sha=${BACKHAUL_OLD_SHA[$(machine_arch)]:-} label=' previous build'; fi
    read -r ok v integ < <(pinned_state "$bh" "$sha")
    [[ $v != pinned ]] || v=$BACKHAUL_VERSION+${BACKHAUL_COMMIT:0:7}$label
    printf ,; core_row backhaul "$ok" "$v" "$integ" "$bh"
    read -r ok v integ < <(pinned_state "$BACKPACK_BIN" "${BACKPACK_SHA[$(machine_arch)]:-}")
    [[ $v != pinned ]] || v=$BACKPACK_VERSION+${BACKPACK_COMMIT:0:7}
    printf ,; core_row backpack "$ok" "$v" "$integ" "$BACKPACK_BIN"
    read -r ok v integ < <(pinned_state "$XRAY_BIN" "${XRAY_SHA[$(machine_arch)]:-}")
    [[ $v != pinned ]] || v=$XRAY_VERSION
    printf ,; core_row xray "$ok" "$v" "$integ" "$XRAY_BIN"
    read -r ok v integ < <(pinned_state "$UDP2RAW_BIN" "${UDP2RAW_SHA[$(machine_arch)]:-}")
    [[ $v != pinned ]] || v=${UDP2RAW_COMMIT:0:7}
    printf ,; core_row udp2raw "$ok" "$v" "$integ" "$UDP2RAW_BIN"
    # FRP is installed as two programs; the row is only as good as the weaker of the two.
    local ok2 integ2 arch
    arch=$(machine_arch)
    read -r ok v integ < <(pinned_state "$FRPS_BIN" "${FRPS_SHA[$arch]:-}")
    read -r ok2 _ integ2 < <(pinned_state "$FRPC_BIN" "${FRPC_SHA[$arch]:-}")
    [[ $ok2 == true ]] || ok=false
    [[ $integ2 == verified && $integ == verified ]] || integ=mismatch
    [[ $ok == true ]] || integ=-
    v=-; [[ $integ != verified ]] || v=$FRP_VERSION+${FRP_COMMIT:0:7}
    printf ,; core_row frp "$ok" "$v" "$integ" "$FRPC_BIN"
    read -r ok v integ < <(pinned_state "$RATHOLE_BIN" "${RATHOLE_SHA[$arch]:-}")
    [[ $v != pinned ]] || v=$RATHOLE_VERSION+${RATHOLE_COMMIT:0:7}
    printf ,; core_row rathole "$ok" "$v" "$integ" "$RATHOLE_BIN"
    read -r ok v integ < <(pinned_state "$HYSTERIA_BIN" "${HYSTERIA_SHA[$arch]:-}")
    [[ $v != pinned ]] || v=$HYSTERIA_VERSION+${HYSTERIA_COMMIT:0:7}
    printf ,; core_row hysteria "$ok" "$v" "$integ" "$HYSTERIA_BIN"
    printf ']\n'
}
core_install() { # CORE [FILE]
    local t
    case $1 in
        gost) install_gost "${2:-}";;
        backhaul) install_backhaul "${2:-}";;
        backpack) install_backpack "${2:-}";;
        xray) install_xray "${2:-}";;
        udp2raw) install_udp2raw "${2:-}";;
        frp) install_frp "${2:-}";;
        rathole) install_rathole "${2:-}";;
        hysteria) install_hysteria "${2:-}";;
        wireguard|openvpn|iodine)
            [[ -z ${2:-} ]] || die "$1 comes from the system packages; install it with apt."
            case $1 in wireguard) t=wireguard;; openvpn) t=openvpn-udp;; iodine) t=dns;; esac
            ensure_type "$t";;
        *) die 'Unknown core (gost, backhaul, backpack, xray, udp2raw, frp, rathole, hysteria, wireguard, openvpn, iodine).';;
    esac
    ok "$1 is ready."
}
# After an update a tunnel may need a newer program than the installed one. It is fetched while the old one
# keeps running, so a failed download never takes a tunnel down.
cores_refresh() {
    local id
    SUTAW_QUIET=1 load_config
    for id in $(tunnel_ids); do
        (
            SUTAW_QUIET=1 load_tunnel "$id"
            [[ $T_ENABLED == yes ]] || exit 0
            case ${P_KIND[$T_TYPE]} in
                # Only when the installed one cannot serve: this must not stall an update on a server without GitHub.
                backhaul) backhaul_program "$T_TYPE" >/dev/null || install_backhaul;;
                backpack) install_backpack;;
                reality) install_xray;;
                faketcp) install_udp2raw;;
                frp) install_frp;;
                rathole) install_rathole;;
                hysteria) install_hysteria;;
                *) ! uses_gost "$T_TYPE" || install_gost;;
            esac
        ) || warn "Tunnel $id: its program could not be updated now; try: mdtun core-install"
    done
}
core_remove() {
    local bin users
    SUTAW_QUIET=1 load_config
    case ${1:-} in
        gost) bin=$GOST_BIN;; backhaul) bin=$BACKHAUL_BIN;; backpack) bin=$BACKPACK_BIN;; xray) bin=$XRAY_BIN;; udp2raw) bin=$UDP2RAW_BIN;;
        frp) bin=$FRPC_BIN;; rathole) bin=$RATHOLE_BIN;; hysteria) bin=$HYSTERIA_BIN;;
        *) die 'Only the gost, backhaul, backpack, xray, udp2raw, frp, rathole and hysteria cores can be removed here.';;
    esac
    users=$(core_users "$1")
    [[ -z $users ]] || die "Tunnel ${users% } still uses $1; change its type first."
    rm -f "$bin"
    [[ $1 != frp ]] || rm -f "$FRPS_BIN"
    [[ $1 != backhaul ]] || rm -f "$BACKHAUL_OLD_BIN"
    ok "$1 removed."
}
