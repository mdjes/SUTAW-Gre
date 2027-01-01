# ---------------------------------------------------------------- tunnel adapters
# One adapter per kind: kernel, wireguard, openvpn, carrier (WireGuard carried by GOST), faketcp (WireGuard in udp2raw),
# dns (iodine), and the port forwarders backhaul and reality. The P_* tables come from
# src/protocols.json. An adapter works on the loaded tunnel (T_*), which is a real tunnel or a temporary probe.
RUN_DIR=/run/sutaw-gre
CARRIER_UNIT=sutaw-tunnel@.service
GOST_BIN=$LIB_DIR/gost
GOST_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/carriers-1/gost-linux
declare -A GOST_SHA=(
    [amd64]=c65a95c8a6b239fd14da231c755eda999b8ab4fc8550fe2ffb239c062235d68b
    [arm64]=81f7b46c135208a784d6fc1b0be26f8537163c6057e38a98cfc6a4297fb5ab75
)
machine_arch() { case $(uname -m) in x86_64) echo amd64;; aarch64) echo arm64;; *) uname -m;; esac; }
uses_gost() { [[ ${P_KIND[$1]} == carrier ]]; }
needs_token() { [[ ${P_KIND[$1]} != kernel ]]; }   # every other kind derives its keys from the token
# The side that opens the connection (only for types with a client and a server).
is_dialer() { [[ $ROLE == "${T_DIAL:-iran}" ]]; }

# --- secrets: everything comes from the tunnel's 256-bit token, which both ends already share
derive() { printf '%s|%s|%s' "$1" "$2" "$T_AGENT_TOKEN" | openssl dgst -sha256 -binary; }
wg_priv() { derive sutaw-wg "$1" | base64 -w0; }
wg_pub() {
    { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'; base64 -d <<< "$1"; } |
        openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64 -w0
}
# A private CA per tunnel: both ends derive the same CA key, then sign their own leaf key with it.
# Fixed dates, because server clocks are often wrong. The directory is root-only and lives in /run.
make_certs() { # DIR client|server [p256]
    local d=$1 use=$2
    local -a key=(-algorithm ed25519)
    [[ ${3:-} != p256 ]] || key=(-algorithm EC -pkeyopt ec_paramgen_curve:P-256)
    { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20'; derive sutaw-ca key; } | openssl pkey -inform DER -out "$d/ca.key"
    cat > "$d/ca.cnf" <<EOF
[ca]
default_ca=d
[d]
database=$d/index
new_certs_dir=$d
rand_serial=yes
default_md=default
policy=p
unique_subject=no
[p]
commonName=supplied
[req]
distinguished_name=dn
prompt=no
[dn]
CN=node
[v3ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign
subjectKeyIdentifier=hash
[v3leaf]
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=${use}Auth
subjectAltName=IP:$PUBLIC_IP
EOF
    : > "$d/index"
    local dates=(-startdate 20200101000000Z -enddate 20491231235959Z -batch -notext -config "$d/ca.cnf")
    openssl req -new -key "$d/ca.key" -subj /CN=ca -config "$d/ca.cnf" -out "$d/ca.csr" &&
        openssl ca "${dates[@]}" -selfsign -keyfile "$d/ca.key" -extensions v3ca -in "$d/ca.csr" -out "$d/ca.crt" &&
        openssl genpkey "${key[@]}" -out "$d/leaf.key" &&
        openssl req -new -key "$d/leaf.key" -subj /CN=node -config "$d/ca.cnf" -out "$d/leaf.csr" &&
        openssl ca "${dates[@]}" -keyfile "$d/ca.key" -cert "$d/ca.crt" -extensions v3leaf -in "$d/leaf.csr" -out "$d/leaf.crt"
}

# --- carrier processes, supervised by systemd
write_carrier_unit() {
    [[ -f $UNIT_DIR/$CARRIER_UNIT && ${1:-} != force ]] && return 0
    cat > "$UNIT_DIR/$CARRIER_UNIT" <<EOF
[Unit]
Description=SUTAW tunnel carrier %i
After=network-online.target
StartLimitIntervalSec=0
[Service]
ExecStart=/bin/bash $RUN_DIR/carriers/%i/run
Restart=always
RestartSec=2
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
EOF
    chmod 644 "$UNIT_DIR/$CARRIER_UNIT"
    systemctl daemon-reload
}
carrier_unit() { printf 'sutaw-tunnel@%s.service' "$T_IF"; }
stop_carrier() { # IFACE
    [[ $1 =~ ^[A-Za-z0-9-]+$ && -d /run/sutaw-gre/carriers/$1 ]] || return 0
    systemctl stop "sutaw-tunnel@$1.service" >/dev/null 2>&1 || :
    rm -rf "/run/sutaw-gre/carriers/$1"
}
start_carrier() {
    write_carrier_unit
    systemctl reset-failed "$(carrier_unit)" 2>/dev/null || :
    systemctl start "$(carrier_unit)"
}
new_carrier_dir() {
    stop_carrier "$T_IF"
    CDIR=$RUN_DIR/carriers/$T_IF
    mkdir -p "$CDIR"; chmod 700 "$RUN_DIR" "$CDIR"
}
port_taken() { [[ -n $(ss -Hln"${1:0:1}" "sport = :$2" 2>/dev/null) ]]; }

# --- kernel adapter
up_kernel() {
    local -a dev=(type "${P_DEV[$T_TYPE]}") encap=() fou=(gue)
    if [[ -n ${P_ENCAP[$T_TYPE]} ]]; then
        [[ ${P_ENCAP[$T_TYPE]} == gue ]] || fou=(ipproto "${P_PROTO[$T_TYPE]}")
        modprobe fou 2>/dev/null || :
        ip fou del port "$T_UDP" 2>/dev/null || :
        ip fou add port "$T_UDP" "${fou[@]}" || return 1
        mkdir -p "$RUN_DIR/fou"; printf '%s\n' "$T_UDP" > "$RUN_DIR/fou/$T_IF"
        encap=(encap "${P_ENCAP[$T_TYPE]}" encap-sport "$T_UDP" encap-dport "$T_UDP" encap-csum)
    fi
    # Ethernet-like tunnels keep one MAC per end, so a rebuilt interface is not hidden behind a stale neighbour entry.
    local -a mac=()
    [[ ${P_DEV[$T_TYPE]} != @(gretap|vxlan|geneve) ]] || mac=(address "$(printf '02:53:%02x:%02x:%02x:%02x' "${T_PROBE:-0}" $((T_IDX >> 8)) $((T_IDX & 255)) "$([[ $ROLE == iran ]] && echo 1 || echo 2)")")
    case ${P_DEV[$T_TYPE]} in
        gre|gretap)
            dev+=(local "$PUBLIC_IP" remote "$T_REMOTE" ttl 255)
            # A probe may run next to a GRE tunnel between the same two servers; a key tells them apart.
            [[ -z $T_PROBE ]] || dev+=(key "$T_VNI");;
        ipip) dev+=(local "$PUBLIC_IP" remote "$T_REMOTE" ttl 255);;
        # A fixed source port keeps both directions in one UDP flow, which stateful firewalls on the path accept.
        vxlan) dev+=(id "$T_VNI" local "$PUBLIC_IP" remote "$T_REMOTE" ttl 255 dstport "$T_UDP" srcport "$T_UDP" "$((T_UDP+1))" nolearning);;
        geneve) dev+=(id "$T_VNI" remote "$T_REMOTE" ttl 255 dstport "$T_UDP");;
    esac
    ip link add "$T_IF" "${mac[@]}" "${dev[@]}" "${encap[@]}"
}
# --- WireGuard adapter: up_wireguard [ENDPOINT|none] [LISTEN_PORT]
up_wireguard() {
    local endpoint=${1:-$T_REMOTE:$T_UDP} port=${2:-$T_UDP} other=foreign
    [[ $ROLE == foreign ]] && other=iran
    ip link add "$T_IF" type wireguard || return 1
    wg_config "$port" "$endpoint" "$other" | wg setconf "$T_IF" /proc/self/fd/0
}
# The keys reach wg through a pipe, never a file: Ubuntu's AppArmor profile lets wg read files only under /etc/wireguard.
wg_config() { # LISTEN_PORT ENDPOINT|none OTHER_ROLE
    printf '[Interface]\nPrivateKey=%s\nListenPort=%s\n' "$(wg_priv "$ROLE")" "$1"
    printf '[Peer]\nPublicKey=%s\nPresharedKey=%s\nAllowedIPs=0.0.0.0/0\n' "$(wg_pub "$(wg_priv "$3")")" "$(wg_priv psk)"
    [[ $2 == none ]] || printf 'Endpoint=%s\nPersistentKeepalive=15\n' "$2"
}
# --- OpenVPN adapter: TLS with a private CA and tls-crypt, on a tun device that outlives restarts of the process
up_openvpn() {
    local net=${P_NET[$T_TYPE]} side=server proto=udp4 i
    is_dialer && side=client
    [[ $net == tcp ]] && proto=tcp4-$side
    new_carrier_dir
    if [[ $side == server ]] && port_taken "$net" "$T_UDP"; then warn "Port $T_UDP is used by another program."; return 1; fi
    make_certs "$CDIR" "$side" 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    {
        echo '-----BEGIN OpenVPN Static key V1-----'
        for i in 1 2 3 4 5 6 7 8; do derive sutaw-tc "$i" | od -An -v -tx1 | tr -d ' '; done
        echo '-----END OpenVPN Static key V1-----'
    } > "$CDIR/tc.key"
    {
        printf '%s\n' "dev $T_IF" 'dev-type tun' "proto $proto" "tls-$side" "ca $CDIR/ca.crt" "cert $CDIR/leaf.crt" "key $CDIR/leaf.key" \
            "tls-crypt $CDIR/tc.key" 'tls-version-min 1.2' 'data-ciphers AES-256-GCM:CHACHA20-POLY1305' 'data-ciphers-fallback AES-256-GCM' \
            'ifconfig-noexec' 'route-noexec' "tun-mtu $TUN_MTU" 'mssfix 0' 'ping 5' 'ping-restart 20' 'persist-tun' 'persist-key' 'verb 1' \
            'setenv opt disable-dco' 'script-security 1'
        if [[ $side == client ]]; then printf '%s\n' 'remote-cert-tls server' "remote $T_REMOTE $T_UDP" 'nobind' 'connect-retry 2 10'
        else printf '%s\n' 'remote-cert-tls client' 'dh none' "local $PUBLIC_IP" "lport $T_UDP"; fi
    } > "$CDIR/openvpn.conf"
    printf 'exec %s --config %q\n' "$(command -v openvpn)" "$CDIR/openvpn.conf" > "$CDIR/run"
    ip tuntap add dev "$T_IF" mode tun || return 1
    start_carrier
}
# --- WireGuard inside a TLS, WebSocket, QUIC or KCP connection made by GOST
up_carrier() {
    local via=${P_VIA[$T_TYPE]} pass auth dmd='' lmd=''
    pass=$(derive sutaw-relay auth | od -An -v -tx1 | tr -d ' \n')
    auth="\"auth\":{\"username\":\"sutaw\",\"password\":\"$pass\"}"
    new_carrier_dir
    # Both ends derive the SSH host key from the token, so the dialer can pin it.
    if [[ $via == ssh ]]; then
        if is_dialer; then
            dmd=",\"metadata\":{\"hostKey\":\"ssh-ed25519 $(ssh_host_pub)\"}"
        else
            ssh_host_seed | openssl pkey -inform DER -out "$CDIR/host.key" || return 1
            lmd=",\"metadata\":{\"privateKeyFile\":\"$CDIR/host.key\"}"
        fi
    fi
    if is_dialer; then
        make_certs "$CDIR" client 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
        cat > "$CDIR/gost.json" <<EOF
{"log":{"level":"warn"},"services":[{"name":"in","addr":"127.0.0.1:$T_RELAY","handler":{"type":"udp","chain":"c"},
"listener":{"type":"udp","metadata":{"keepalive":true,"ttl":"60s"}},"forwarder":{"nodes":[{"name":"wg","addr":"127.0.0.1:$T_WGPORT"}]}}],
"chains":[{"name":"c","hops":[{"name":"h","nodes":[{"name":"peer","addr":"$T_REMOTE:$T_UDP","connector":{"type":"relay",$auth},
"dialer":{"type":"$via","tls":{"caFile":"$CDIR/ca.crt","secure":true,"serverName":"$T_PEER_IP"}$dmd}}]}]}]}
EOF
    else
        if [[ ${P_NET[$T_TYPE]} != icmp ]] && port_taken "${P_NET[$T_TYPE]}" "$T_UDP"; then warn "Port $T_UDP is used by another program."; return 1; fi
        make_certs "$CDIR" server 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
        # The relay has one fixed destination (the local WireGuard port), so it can never be used as an open proxy.
        cat > "$CDIR/gost.json" <<EOF
{"log":{"level":"warn"},"services":[{"name":"out","addr":"$PUBLIC_IP:$T_UDP","handler":{"type":"relay",$auth},
"listener":{"type":"$via","tls":{"certFile":"$CDIR/leaf.crt","keyFile":"$CDIR/leaf.key"}$lmd},
"forwarder":{"nodes":[{"name":"wg","addr":"127.0.0.1:$T_WGPORT"}]}}]}
EOF
    fi
    printf 'export GOGC=50\nexec %q -C %q\n' "$GOST_BIN" "$CDIR/gost.json" > "$CDIR/run"
    start_carrier || return 1
    if is_dialer; then up_wireguard "127.0.0.1:$T_RELAY" "$T_WGPORT"; else up_wireguard none "$T_WGPORT"; fi
}
ssh_host_seed() { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20'; derive sutaw-ssh host; }
# The public half in the form of an authorized_keys entry: two length-prefixed fields.
ssh_host_pub() {
    { printf '\0\0\0\013ssh-ed25519\0\0\0\040'; ssh_host_seed | openssl pkey -inform DER -pubout -outform DER | tail -c 32; } | base64 -w0
}

# --- DNS adapter (iodine): IP packets inside DNS queries. The listening end answers port 53 of its public address.
# The other end asks that address directly, or, when a delegated domain is set, asks its own resolver.
dns_port_taken() { ss -Hlnu 'sport = :53' 2>/dev/null | awk -v a="$PUBLIC_IP:53" '$4==a || $4=="0.0.0.0:53" || $4=="*:53" {f=1} END {exit !f}'; }
up_dns() {
    local pass domain=${T_DOMAIN:-t.sutaw}
    local -a ns=()
    [[ -n $T_DOMAIN ]] || ns=("$T_REMOTE")
    pass=$(derive sutaw-dns auth | od -An -v -tx1 | tr -d ' \n'); pass=${pass:0:32}
    new_carrier_dir
    # A persistent device stays when the program restarts, so the tunnel address and the firewall rules stay too.
    ip tuntap add dev "$T_IF" mode tun || return 1
    if is_dialer; then
        printf 'export IODINE_PASS=%q\nexec iodine -f -r -d %q' "$pass" "$T_IF"
        printf ' %q' "${ns[@]}" "$domain"; printf '\n'
    else
        if dns_port_taken; then warn 'Port 53 is used by another program.'; return 1; fi
        printf 'export IODINED_PASS=%q\nexec iodined -f -c -l %q -d %q -m %q %q %q\n' "$pass" "$PUBLIC_IP" "$T_IF" "$TUN_MTU" "$T_LOCAL_TUN/30" "$domain"
    fi > "$CDIR/run"
    chmod 600 "$CDIR/run"
    start_carrier
}

# --- lifecycle
make_tunnel() {
    if is_forward "$T_TYPE"; then
        ! "up_${P_KIND[$T_TYPE]}" || return 0
        drop_tunnel "$T_IF" || :
        return 1
    fi
    if "up_${P_KIND[$T_TYPE]}" && ip link set dev "$T_IF" mtu "$TUN_MTU" && ip -4 addr replace "$T_LOCAL_TUN/30" dev "$T_IF" &&
        ip link set dev "$T_IF" up; then
        printf '2\n' > "/proc/sys/net/ipv4/conf/$T_IF/rp_filter"
        # Ethernet types: the address request tells the other side our interface address now, instead of when its
        # cached one expires (about 45 seconds). In the background and without the lock files.
        [[ $T_TYPE != @(gretap|vxlan|geneve) ]] || { ping -c 1 -W 1 -I "$T_IF" "$T_PEER_TUN" >/dev/null 2>&1 8>&- 9>&- & }
        return 0
    fi
    drop_tunnel "$T_IF" || :
    return 1
}
drop_tunnel() { # IFACE
    stop_carrier "$1"
    ip link del "$1" 2>/dev/null || ip tunnel del "$1" 2>/dev/null || :
    if [[ -f $RUN_DIR/fou/$1 ]]; then
        ip fou del port "$(cat "$RUN_DIR/fou/$1")" 2>/dev/null || :
        rm -f "$RUN_DIR/fou/$1"
    fi
    [[ ! -e /sys/class/net/$1 ]]
}
# Rules for the encapsulated packets themselves. They are the only ones that depend on the tunnel type.
tunnel_outer_rules() {
    local net=${P_NET[$T_TYPE]} dir=--dport
    local -a tag=(-m comment --comment "outer-$T_IF") ends=(-i "$WAN_IF" -s "$T_REMOTE" -d "$PUBLIC_IP") match
    case ${P_KIND[$T_TYPE]} in
        backhaul|backpack) bh_firewall; return;;
        reality) reality_firewall; return;;
        faketcp) faketcp_firewall; return;;
    esac
    case $net in
        gre) ipt -I "$C_INPUT" 1 "${ends[@]}" -p 47 "${tag[@]}" -j ACCEPT; return;;
        icmp) ipt -I "$C_INPUT" 1 "${ends[@]}" -p icmp "${tag[@]}" -j ACCEPT; return;;
        dns)
            # With a delegated domain the queries come from resolvers, so the listening end accepts any source.
            if is_dialer; then dir=--sport; fi
            accept_outer -i "$WAN_IF" -d "$PUBLIC_IP" -p udp "$dir" 53 "${tag[@]}"; return;;
        ipip) ipt -I "$C_INPUT" 1 "${ends[@]}" -p 4 "${tag[@]}" -j ACCEPT; return;;
    esac
    if [[ -n ${P_DIAL[$T_TYPE]} ]]; then
        # The listening end answers only the peer.
        if is_dialer; then dir=--sport
        else ipt -I "$C_INPUT" 1 -i "$WAN_IF" -d "$PUBLIC_IP" -p "$net" --dport "$T_UDP" "${tag[@]}" -j DROP; fi
    fi
    match=("${ends[@]}" -p "$net" "$dir" "$T_UDP" "${tag[@]}")
    accept_outer "${match[@]}"
}
accept_outer() { # MATCH...
    ipt -I "$C_INPUT" 1 "$@" -j ACCEPT
    # An "all ports" tunnel must not forward the packets that carry a tunnel.
    if [[ $ROLE == iran ]]; then
        ipt -t mangle -I "$C_MANGLE" 1 "$@" -j RETURN
        ipt -t nat -I "$C_NAT_PRE" 1 "$@" -j RETURN
    fi
}
drop_outer_rules() { # IFACE
    # A counting rule has no target, so its comment can be the end of the line.
    local end="\"?( |\$)"
    del_rules_matching filter "$C_INPUT" "--comment \"?(outer|acct)-$1$end"
    del_rules_matching mangle "$C_MSS_OUT" "--comment \"?acct-$1$end"
    if [[ $ROLE == iran ]]; then
        del_rules_matching mangle "$C_MANGLE" "--comment \"?outer-$1$end"
        del_rules_matching nat "$C_NAT_PRE" "--comment \"?outer-$1$end"
    fi
}
tunnel_ok() {
    local link
    if is_forward "$T_TYPE"; then
        [[ -f $RUN_DIR/carriers/$T_IF/forward && $(systemctl is-active "$(carrier_unit)" 2>/dev/null) == @(active|activating|reloading) ]]
        return
    fi
    link=$(ip -o -d link show dev "$T_IF" 2>/dev/null) || return 1
    case ${P_KIND[$T_TYPE]} in
        kernel) [[ $link == *" ${P_DEV[$T_TYPE]} "*"remote $T_REMOTE "* ]] || return 1
                [[ -z ${P_ENCAP[$T_TYPE]} || $link == *"encap ${P_ENCAP[$T_TYPE]} "* ]] || return 1;;
        openvpn|dns) [[ -d $RUN_DIR/carriers/$T_IF && $link == *" tun "* ]] || return 1;;
        *) [[ $link == *wireguard* ]] || return 1;;
    esac
    ip -o link show dev "$T_IF" | grep -Eq '<[^>]*\bUP\b' || return 1
    ip -o -4 addr show dev "$T_IF" | grep -Fq "$T_LOCAL_TUN/30"
}

# --- requirements
# type_supported TYPE [--installable]: works right now / would work after installing its packages.
type_supported() {
    valid_type "$1" || return 1
    local probe=sgrechk need=${P_DEV[$1]}
    local -a opts=()
    if [[ -n ${P_ENCAP[$1]} ]]; then
        modprobe fou 2>/dev/null || :
        ip fou add port 20999 ipproto 47 2>/dev/null || return 1
        ip fou del port 20999 2>/dev/null || :
    fi
    case ${P_KIND[$1]} in
        openvpn|dns) modprobe tun 2>/dev/null || :; [[ -c /dev/net/tun ]] || return 1;;
        wireguard|carrier|faketcp|frp|rathole|hysteria) need=wireguard;;
        backhaul|backpack|reality) need='';;
    esac
    case $need in
        gre|gretap|ipip) opts=(local 127.0.0.1 remote 127.0.0.2);;
        vxlan) opts=(id 1 dstport 4789);;
        geneve) opts=(id 1 remote 127.0.0.2);;
    esac
    if [[ -n $need ]]; then
        ip link del "$probe" 2>/dev/null || :
        ip link add "$probe" type "$need" "${opts[@]}" 2>/dev/null || return 1
        ip link del "$probe" 2>/dev/null || :
    fi
    [[ ${2:-} == --installable ]] && return 0
    [[ ${P_DEPS[$1]} != *wireguard-tools* ]] || command -v wg >/dev/null || return 1
    [[ ${P_DEPS[$1]} != *openvpn* ]] || command -v openvpn >/dev/null || return 1
    [[ ${P_DEPS[$1]} != *iodine* ]] || { command -v iodine >/dev/null && command -v iodined >/dev/null; } || return 1
    [[ ${P_KIND[$1]} != backhaul ]] || backhaul_program "$1" >/dev/null || return 1
    [[ ${P_KIND[$1]} != backpack ]] || backpack_ok || return 1
    [[ ${P_KIND[$1]} != reality ]] || xray_ok || return 1
    [[ ${P_KIND[$1]} != faketcp ]] || udp2raw_ok || return 1
    [[ ${P_KIND[$1]} != frp ]] || frp_ok || return 1
    [[ ${P_KIND[$1]} != rathole ]] || rathole_ok || return 1
    [[ ${P_KIND[$1]} != hysteria ]] || hysteria_ok || return 1
    ! uses_gost "$1" || gost_ok
}
types_json() {
    local t ready='' later=''
    for t in $TYPES; do
        if type_supported "$t"; then ready+="\"$t\","
        elif type_supported "$t" --installable; then later+="\"$t\","; fi
    done
    printf '{"ready":[%s],"installable":[%s]}\n' "${ready%,}" "${later%,}"
}
apt_install() {
    local -a get=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends "$@")
    log "Installing $*..."
    timeout 180 "${get[@]}" >/dev/null 2>&1 || { timeout 120 apt-get update && timeout 180 "${get[@]}"; } >/dev/null 2>&1
}
gost_ok() {
    local want=${GOST_SHA[$(machine_arch)]:-none}
    [[ -x $GOST_BIN && $(sha256sum "$GOST_BIN" | cut -d' ' -f1) == "$want" ]]
}
# install_pinned NAME BIN URL SHA [FILE]: from our release page or a local .xz / plain file; only the exact pinned build.
install_pinned() (
    name=$1 bin=$2 url=$3 sha=$4 src=${5:-} arch=$(machine_arch)
    [[ -n $sha ]] || die "$name is not available for $arch."
    [[ ! -x $bin || $(sha256sum "$bin" | cut -d' ' -f1) != "$sha" ]] || exit 0
    command -v xz >/dev/null || apt_install xz-utils || die 'xz-utils could not be installed.'
    mkdir -p "$LIB_DIR"; tmp=$(mktemp -d "$LIB_DIR/core.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
    if [[ -z $src ]]; then
        log "Downloading $name..."
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 15 --max-time 240 "$url-$arch.xz" -o "$tmp/core.xz" ||
            die "$name could not be downloaded. Copy its file to this server and run: mdtun core-install ${name,,} FILE"
        src=$tmp/core.xz
    fi
    [[ -f $src ]] || die "No such file: $src"
    xz -dc "$src" > "$tmp/core" 2>/dev/null || cp "$src" "$tmp/core"
    [[ $(sha256sum "$tmp/core" | cut -d' ' -f1) == "$sha" ]] || die "$name checksum does not match; nothing was installed."
    chmod 755 "$tmp/core"; mv -f "$tmp/core" "$bin"
)
install_gost() { install_pinned GOST "$GOST_BIN" "$GOST_URL" "${GOST_SHA[$(machine_arch)]:-}" "${1:-}"; }
# The offline bundle carries the core programs in cores/ next to the script. They pass the same checksum as a download.
import_cores() {
    local dir=$1 core f arch bin sha
    arch=$(machine_arch)
    [[ -d $dir ]] || return 0
    for core in gost backhaul backpack xray udp2raw frps frpc rathole hysteria; do
        f=$dir/$core-linux-$arch.xz
        [[ -f $f ]] || continue
        case $core in
            gost) bin=$GOST_BIN sha=${GOST_SHA[$arch]:-};; backhaul) bin=$BACKHAUL_BIN sha=${BACKHAUL_SHA[$arch]:-};;
            backpack) bin=$BACKPACK_BIN sha=${BACKPACK_SHA[$arch]:-};;
            xray) bin=$XRAY_BIN sha=${XRAY_SHA[$arch]:-};; udp2raw) bin=$UDP2RAW_BIN sha=${UDP2RAW_SHA[$arch]:-};;
            frps) bin=$FRPS_BIN sha=${FRPS_SHA[$arch]:-};; frpc) bin=$FRPC_BIN sha=${FRPC_SHA[$arch]:-};;
            rathole) bin=$RATHOLE_BIN sha=${RATHOLE_SHA[$arch]:-};;
            hysteria) bin=$HYSTERIA_BIN sha=${HYSTERIA_SHA[$arch]:-};;
        esac
        [[ ! -x $bin || $(sha256sum "$bin" | cut -d' ' -f1) != "$sha" ]] || continue
        if "install_$core" "$f"; then ok "Installed $core from the offline bundle."; else warn "The $core file in the bundle was not accepted."; fi
    done
}
# Installs what a tunnel type needs and checks that this kernel supports it.
ensure_type() {
    local t=$1
    valid_type "$t" || die "Invalid tunnel type (one of: $TYPES)"
    type_supported "$t" && return 0
    case ${P_KIND[$t]} in
        backhaul|backpack|reality|faketcp|frp|rathole|hysteria) [[ -n ${BACKHAUL_SHA[$(machine_arch)]:-} ]] || die "${P_NAME[$t]} is not available for $(machine_arch).";;
    esac
    type_supported "$t" --installable || die "This server's kernel does not support ${P_NAME[$t]} tunnels."
    if [[ ${P_DEPS[$t]} == *wireguard-tools* ]] && ! command -v wg >/dev/null; then
        apt_install wireguard-tools && command -v wg >/dev/null || die 'WireGuard tools could not be installed (apt-get install wireguard-tools).'
    fi
    if [[ ${P_DEPS[$t]} == *openvpn* ]] && ! command -v openvpn >/dev/null; then
        apt_install openvpn && command -v openvpn >/dev/null || die 'OpenVPN could not be installed (apt-get install openvpn).'
    fi
    if [[ ${P_DEPS[$t]} == *iodine* ]] && ! command -v iodined >/dev/null; then
        apt_install iodine && command -v iodined >/dev/null || die 'iodine could not be installed (apt-get install iodine).'
        # The package ships a server of its own; tunnels run theirs, and port 53 must stay free.
        systemctl disable --now iodined.service >/dev/null 2>&1 || :
    fi
    if uses_gost "$t"; then install_gost || exit 1; fi
    case ${P_KIND[$t]} in
        backhaul) install_backhaul || exit 1;;
        backpack) install_backpack || exit 1;;
        reality) install_xray || exit 1;;
        faketcp) install_udp2raw || exit 1;;
        frp) install_frp || exit 1;;
        rathole) install_rathole || exit 1;;
        hysteria) install_hysteria || exit 1;;
    esac
    type_supported "$t" || die "${P_NAME[$t]} is not usable on this server."
}

# ---------------------------------------------------------------- probes
# A probe is a second, temporary tunnel of another type next to the running one. It shows whether that type gets
# through, and how fast it is, without touching live traffic.
load_probe() { # ID TYPE
    load_tunnel "$1"
    T_TYPE=$2 T_PROBE=1 T_IF=$PROBE_PREFIX$1 T_MTU=auto T_PORT=''
    tunnel_numbers
    local net=10.$((202 + T_IDX / 256)).$((T_IDX % 256)) mine=${T_LOCAL_TUN##*.}
    T_LOCAL_TUN=$net.$mine T_PEER_TUN=$net.$((3-mine))
}
probe_up() {
    # A command that fails without printing anything would otherwise reach the panel as a bare "refused".
    trap 'warn "probe-up stopped at line $LINENO: $BASH_COMMAND (exit $?)"' ERR
    root; SUTAW_QUIET=1 load_config; lock_runtime
    local id=$1 current
    valid_id "$id" && [[ -f $TUN_DIR/$id.conf && -f $STATE/active ]] || die 'Unknown tunnel id or service stopped.'
    valid_type "${2:-}" || die 'Invalid tunnel type.'
    SUTAW_QUIET=1 load_tunnel "$id"; current=$T_TYPE
    [[ ${P_DEV[$current]} != ipip || ${P_DEV[$2]} != ipip || ! -e /sys/class/net/$T_IF ]] ||
        die 'IPIP types cannot be tested next to a running IPIP tunnel.'
    [[ ${P_KIND[$current]} != dns || ${P_KIND[$2]} != dns || ! -e /sys/class/net/$T_IF ]] ||
        die 'A DNS tunnel cannot be tested next to a running DNS tunnel (both need port 53).'
    SUTAW_QUIET=1 load_probe "$id" "$2"
    ! needs_token "$T_TYPE" || [[ -n $T_AGENT_TOKEN ]] || die 'This tunnel has no token yet; run its join command on the other server once.'
    type_supported "$T_TYPE" || die "${P_NAME[$T_TYPE]} is not ready on this server."
    preflight_global
    probe_clean "$id"
    # What the tools print is the only explanation there is, so it goes into the error the panel shows.
    local log why
    log=$(mktemp)
    if ! { tunnel_preflight && make_tunnel; } 2> "$log"; then
        why=$(grep -v '^[[:space:]]*$' "$log" | tail -n 2 | tr '\n' ' '); cat "$log" >&2; rm -f "$log"
        die "Could not create a ${P_NAME[$T_TYPE]} test tunnel${why:+: ${why% }}"
    fi
    cat "$log" >&2; rm -f "$log"
    tunnel_outer_rules
    is_forward "$T_TYPE" || ipt -I "$C_INPUT" 1 -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -m conntrack ! --ctstate INVALID -j ACCEPT
    printf '%s %s %s\n' "$T_IF" "$T_LOCAL_TUN" "$T_PEER_TUN"
}
probe_clean() { # ID
    local ifc=$PROBE_PREFIX$1
    drop_tunnel "$ifc" || :
    drop_outer_rules "$ifc"
    del_rules_matching filter "$C_INPUT" "-i $ifc "
}
probe_down() { root; SUTAW_QUIET=1 load_config; lock_runtime; valid_id "${1:-}" && probe_clean "$1"; }
