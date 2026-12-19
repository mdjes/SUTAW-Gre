#!/usr/bin/env bash
# SUTAW-Gre v4.0.0 | Multi-tunnel IPv4 GRE manager for Ubuntu/Debian
# One Iran server -> many Foreign servers, per-port routing, live tunnel test, web panel.
set -Eeuo pipefail
umask 077
VERSION="4.1.0"
UPDATE_URL="https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
INSTALL_PATH=/usr/local/sbin/sutaw-gre.sh
CONFIG=/etc/sutaw-gre.conf
CONF_DIR=/etc/sutaw-gre
TUN_DIR=$CONF_DIR/tunnels
PANEL_CONF=$CONF_DIR/panel.conf
LIB_DIR=/usr/local/lib/sutaw-gre
HELPER=$LIB_DIR/sutaw_helper.py
STATE=/var/lib/sutaw-gre
UNIT_DIR=/etc/systemd/system
SERVICE=sutaw-gre.service
HEALTH_SERVICE=sutaw-gre-health.service
TIMER=sutaw-gre-health.timer
PANEL_SERVICE=sutaw-gre-panel.service
AGENT_SERVICE=sutaw-gre-agent.service
AGENT_PORT=7420
MOTHER_NET=10.201
TABLE=52000
PRIORITY=10500
MARK=0x535554
MASK=0xffffffff
TUN_PREFIX=sgre
LEGACY_TUN=SUTAW-Gre
LEGACY_NET=10.200.200
MAX_TUNNELS=199
C_INPUT=SUTAWG_IN
C_FORWARD=SUTAWG_FWD
C_MANGLE=SUTAWG_MPR
C_NAT_PRE=SUTAWG_NPR
C_NAT_POST=SUTAWG_POST
C_MSS_FWD=SUTAWG_MFWD
C_MSS_OUT=SUTAWG_MOUT

if [[ -t 1 ]]; then
    B=$'\e[1m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' D=$'\e[2m' N=$'\e[0m'
else
    B='' R='' G='' Y='' C='' D='' N=''
fi
log() { printf '%s[*]%s %s\n' "$C" "$N" "$*"; }
ok() { printf '%s[+]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[!]%s %s\n' "$Y" "$N" "$*" >&2; }
die() { printf '%s[x]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
root() { [[ $EUID -eq 0 ]] || die 'Run as root.'; }
DEP_CMDS="ip iptables sysctl python3 systemctl ping flock install awk grep base64 openssl curl"
deps() {
    local x missing=''
    for x in $DEP_CMDS; do command -v "$x" >/dev/null || missing+=" $x"; done
    [[ -z $missing ]] && return 0
    # One-command install: fetch prerequisites automatically on Debian/Ubuntu.
    if [[ $EUID -eq 0 ]] && command -v apt-get >/dev/null; then
        log "Installing prerequisites:$missing"
        install_deps >/dev/null 2>&1 || die 'Installing prerequisites failed. Run: apt-get update && apt-get install -y iproute2 iptables iputils-ping python3 curl openssl'
        for x in $DEP_CMDS; do command -v "$x" >/dev/null || die "Missing $x after install."; done
        return 0
    fi
    die "Missing:$missing. Run: bash sutaw-gre.sh deps"
}
SHORTCUT=/usr/local/bin/mdtun
# Copy this script to its fixed place and add the "mdtun" command, so later runs need no download.
self_install() {
    local src
    [[ $EUID -eq 0 ]] || return 0
    src=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || :)
    # First run only; upgrades of an existing install go through deploy (install / upgrade-local / update).
    if [[ ! -f $INSTALL_PATH && -f $src ]] && validate_core "$src"; then
        mkdir -p "$(dirname "$INSTALL_PATH")"
        install -m 0755 "$src" "$INSTALL_PATH.new" && mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    fi
    if [[ -f $INSTALL_PATH && ( ! -L $SHORTCUT || $(readlink "$SHORTCUT") != "$INSTALL_PATH" ) ]]; then
        mkdir -p "$(dirname "$SHORTCUT")"
        ln -sfn "$INSTALL_PATH" "$SHORTCUT"
    fi
    return 0
}
ipt() { iptables -w 10 "$@"; }

# ---------------------------------------------------------------- validation
valid_ip() {
    local ip=${1:-} o
    local -a a
    [[ $ip =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -ra a <<< "$ip"
    for o in "${a[@]}"; do (( o <= 255 )) || return 1; done
    (( a[0] != 0 && a[0] != 127 && a[0] < 224 )) || return 1
    [[ ${a[0]}.${a[1]} != 169.254 ]]
}
valid_port() { [[ ${1:-} =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
valid_ports() {
    local p
    [[ ${1:-} =~ ^[0-9\ ]*$ ]] || return 1
    for p in $1; do valid_port "$p" || return 1; done
}
valid_mtu() { [[ ${1:-} == auto ]] || { [[ ${1:-} =~ ^[1-9][0-9]{2,3}$ ]] && (( 10#$1 >= 576 && 10#$1 <= 9000 )); }; }
valid_name() { [[ ${#1} -le 40 && $1 != *[\'\"\\\$\`\|\;\<\>\&]* && $1 != *[[:cntrl:]]* ]]; }
valid_id() { [[ ${1:-} =~ ^[1-9][0-9]{0,2}$ ]] && (( 10#$1 <= 250 )); }
# Port spec: P (same port), A-B (same-port range), P:Q (Iran P -> Foreign Q). Applies to TCP and UDP.
valid_spec() {
    local s=$1 a b
    if [[ $s =~ ^([0-9]+)[-:]([0-9]+)$ ]]; then
        a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
        valid_port "$a" && valid_port "$b" || return 1
        [[ $s == *:* ]] || (( 10#$a < 10#$b ))
    else
        valid_port "$s"
    fi
}
valid_specs() {
    local s n=0
    [[ ${1:-} == all ]] && return 0
    [[ ${1:-} =~ ^[0-9:\ -]+$ ]] || return 1
    for s in $1; do valid_spec "$s" || return 1; n=$((n+1)); done
    (( n >= 1 && n <= 200 ))
}
# Normalise user input: commas -> spaces, trim, "*"/"ALL" -> all.
norm_specs() {
    local s=${1//,/ }
    s=$(tr -s ' ' <<< "$s"); s=${s# }; s=${s% }
    case ${s,,} in all|'*'|'') printf 'all';; *) printf '%s' "$s";; esac
}
# Prints "lo hi" of the Iran-side range for one spec.
spec_range() {
    local s=$1
    if [[ $s =~ ^([0-9]+)-([0-9]+)$ ]]; then printf '%d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
    elif [[ $s =~ ^([0-9]+):([0-9]+)$ ]]; then printf '%d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[1]}))"
    else printf '%d %d\n' "$((10#$s))" "$((10#$s))"; fi
}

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
        "PEER_TUN=$T_PEER_TUN" "PORTS=$T_PORTS" "MTU=$T_MTU" "ENABLED=$T_ENABLED" "CREATED=$T_CREATED" "TARGET=$T_TARGET" "AGENT_TOKEN=$T_AGENT_TOKEN"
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
        T_ID=1 T_NAME=main T_PORTS=all T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=public T_AGENT_TOKEN=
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
    parse_kv "$1" T_ ID NAME PEER_IP LOCAL_TUN PEER_TUN PORTS MTU ENABLED CREATED TARGET AGENT_TOKEN
}
load_tunnel() {
    local id=$1
    parse_kv "$TUN_DIR/$id.conf" T_ ID NAME PEER_IP LOCAL_TUN PEER_TUN PORTS MTU ENABLED CREATED TARGET AGENT_TOKEN
    T_ID=$id; T_IF=$TUN_PREFIX$id; T_TARGET=${T_TARGET:-tun}
    [[ -z $T_AGENT_TOKEN || $T_AGENT_TOKEN =~ ^[0-9a-f]{64}$ ]] || die "Tunnel $id: invalid AGENT_TOKEN."
    T_MTU=${T_MTU:-auto}; T_ENABLED=${T_ENABLED:-yes}; T_PORTS=${T_PORTS:-all}; T_CREATED=${T_CREATED:-0}
    valid_ip "$T_PEER_IP" && valid_ip "$T_LOCAL_TUN" && valid_ip "$T_PEER_TUN" || die "Tunnel $id: invalid addresses."
    valid_specs "$T_PORTS" && valid_mtu "$T_MTU" && valid_name "$T_NAME" || die "Tunnel $id: invalid ports/MTU/name."
    [[ $T_ENABLED == yes || $T_ENABLED == no ]] || die "Tunnel $id: invalid ENABLED."
    [[ $T_TARGET == tun || $T_TARGET == public ]] || die "Tunnel $id: invalid TARGET."
    # Where Iran sends forwarded traffic. The Foreign tunnel IP (default) makes UDP replies from
    # services bound to 0.0.0.0 leave with the right source address; "public" is the v3 behaviour.
    if [[ $T_TARGET == tun ]]; then T_DEST=$T_PEER_TUN; else T_DEST=$T_PEER_IP; fi
}

# ---------------------------------------------------------------- codes
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
b64url_dec() {
    local s=${1//-/+}
    s=${s//_//}
    while (( ${#s} % 4 )); do s+='='; done
    base64 -d <<< "$s" 2>/dev/null
}
# Join code: SGJ-<base64url("j|iran_ip|foreign_ip|iran_tun|foreign_tun|ports|mtu")>
make_join_code() {
    local iran=$1 foreign=$2 itun=$3 ftun=$4 ports=$5 mtu=$6
    printf 'SGJ-%s' "$(printf 'j|%s|%s|%s|%s|%s|%s' "$iran" "$foreign" "$itun" "$ftun" "$ports" "$mtu" | b64url)"
}
# Sets J_TYPE plus J_* fields. Invite (online) codes: SGI-<base64url("i|iran_ip|panel_port|token|cert_sha256")>.
decode_code() {
    local code=${1// /} body raw
    code=${code//$'\n'/}
    case $code in SGJ-*|SGI-*|SGT-*|SGR-*) body=${code#SG?-};; *) return 1;; esac
    [[ $body =~ ^[A-Za-z0-9_-]{8,1200}$ ]] || return 1
    raw=$(b64url_dec "$body") || return 1
    [[ $raw != *$'\n'* ]] || return 1
    J_TYPE=${raw%%|*}
    case $J_TYPE in
        j) IFS='|' read -r _ J_IRAN J_FOREIGN J_ITUN J_FTUN J_PORTS J_MTU <<< "$raw"
           valid_ip "$J_IRAN" && valid_ip "$J_FOREIGN" && valid_ip "$J_ITUN" && valid_ip "$J_FTUN" &&
               valid_specs "$J_PORTS" && valid_mtu "$J_MTU";;
        i) IFS='|' read -r _ J_IRAN J_PPORT J_TOKEN J_FP <<< "$raw"
           valid_ip "$J_IRAN" && valid_port "$J_PPORT" && [[ $J_TOKEN =~ ^[0-9a-f]{32}$ && $J_FP =~ ^[0-9a-f]{64}$ ]];;
        r) IFS='|' read -r _ J_FOREIGN J_PPORT J_TOKEN J_FP J_PORTS <<< "$raw"
           valid_ip "$J_FOREIGN" && valid_port "$J_PPORT" && [[ $J_TOKEN =~ ^[0-9a-f]{32}$ && $J_FP =~ ^[0-9a-f]{64}$ ]] && valid_specs "$J_PORTS";;
        t) return 0;;
        *) return 1;;
    esac
}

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
    TUN_MTU=$((wan_mtu-24))
    local want=$T_MTU
    [[ $want == auto ]] && want=$MTU
    if [[ $want == auto ]]; then
        if (( TUN_MTU > 1476 )); then TUN_MTU=1476; fi
    elif (( want < TUN_MTU )); then TUN_MTU=$want; fi
    (( TUN_MTU >= 576 )) || { warn "Tunnel $T_ID: underlying MTU too small."; return 1; }
    MSS=$((TUN_MTU-40))
}
make_tunnel() {
    ip tunnel add "$T_IF" mode gre local "$PUBLIC_IP" remote "$T_PEER_IP" ttl 255
    ip link set dev "$T_IF" mtu "$TUN_MTU"
    ip -4 addr add "$T_LOCAL_TUN/30" dev "$T_IF"
    ip link set dev "$T_IF" up
    printf '2\n' > "/proc/sys/net/ipv4/conf/$T_IF/rp_filter"
}
tunnel_input_rules() {
    local proto
    ipt -A "$C_INPUT" -i "$WAN_IF" -p 47 -s "$T_PEER_IP" -d "$PUBLIC_IP" -j ACCEPT
    ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -p icmp -j ACCEPT
    # Replies to connections this server opens over the tunnel (live test, diagnostics).
    ipt -A "$C_INPUT" -i "$T_IF" -s "$T_PEER_TUN" -d "$T_LOCAL_TUN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    # Iran managed by a mother panel: its agent answers only the Foreign tunnel IP (requests are also HMAC-signed).
    if [[ $ROLE == iran && -n $T_AGENT_TOKEN ]]; then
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
        make_tunnel
        tunnel_input_rules
        tunnel_mss_rules
        [[ $ROLE == iran ]] && tunnel_iran_rules
        printf 'up %s\n' "$TUN_MTU" > "$STATE/tunnels/$id"
        up=$((up+1))
        log "Tunnel $id ($T_NAME): $T_IF $T_LOCAL_TUN -> $T_PEER_IP | MTU $TUN_MTU | ports: $T_PORTS"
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
    link=$(ip -4 tunnel show "$T_IF" 2>/dev/null) || return 1
    [[ $link == *"remote $T_PEER_IP"* ]] || return 1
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
    printf '\n%s%-4s %-14s %-16s %-14s %-12s %-22s %s%s\n' "$B" ID NAME PEER TUNNEL-IP STATE LATENCY/LOSS PORTS "$N"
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
        printf '%-4s %-14s %-16s %-14s %-21b %-22s %s\n' "$id" "${T_NAME:0:14}" "$T_PEER_IP" "$T_LOCAL_TUN" "$st" "$lat" "$T_PORTS"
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
        if ping -4 -I "$T_IF" -M do -s "$((mid-28))" -c 2 -W 1 "$T_PEER_TUN" >/dev/null 2>&1; then best=$mid; lo=$((mid+1)); else hi=$((mid-1)); fi
    done
    (( best > 0 )) || die 'No DF probe succeeded; check peer connectivity.'
    ok "Largest successful packet through tunnel $id: $best bytes (interface MTU $hi)."
}

# ---------------------------------------------------------------- deployment
write_units() {
    cat > "$UNIT_DIR/$SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre IPv4 GRE tunnels
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=180
StartLimitBurst=5
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INSTALL_PATH apply
ExecStop=$INSTALL_PATH stop-runtime
TimeoutStartSec=120
TimeoutStopSec=120
[Install]
WantedBy=multi-user.target
EOF
    cat > "$UNIT_DIR/$HEALTH_SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre health check
After=$SERVICE
[Service]
Type=oneshot
ExecStart=$INSTALL_PATH health
TimeoutStartSec=240
EOF
    cat > "$UNIT_DIR/$TIMER" <<EOF
[Unit]
Description=SUTAW-Gre periodic health check
[Timer]
OnBootSec=45s
OnUnitInactiveSec=60s
AccuracySec=5s
Unit=$HEALTH_SERVICE
[Install]
WantedBy=timers.target
EOF
    chmod 644 "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER"
}
write_panel_unit() {
    cat > "$UNIT_DIR/$PANEL_SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre web panel
After=network-online.target $SERVICE
[Service]
ExecStart=/usr/bin/env python3 -I $HELPER panel
Restart=on-failure
RestartSec=3
KillMode=process
[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$UNIT_DIR/$PANEL_SERVICE"
}
write_agent_unit() {
    cat > "$UNIT_DIR/$AGENT_SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre agent (remote management by the mother panel)
After=network-online.target $SERVICE
[Service]
ExecStart=/usr/bin/env python3 -I $HELPER agent
Restart=always
RestartSec=3
KillMode=process
[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$UNIT_DIR/$AGENT_SERVICE"
}
has_agent() {
    [[ -f $CONFIG ]] || return 1
    SUTAW_QUIET=1 load_config
    [[ $ROLE == iran ]] || return 1
    local id
    for id in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$id"; [[ -n $T_AGENT_TOKEN ]] && return 0; done
    return 1
}
validate_core() {
    local candidate=$1
    [[ -f $candidate ]] && grep -Eq '^VERSION="[0-9]+\.[0-9]+\.[0-9]+"$' "$candidate" && grep -q 'SUTAW-Gre' "$candidate" && bash -n "$candidate"
}
# Transaction: back up core, configs, units and helper; apply staged changes; restore everything on failure.
# deploy CANDIDATE [STAGE_DIR]; STAGE_DIR may hold sutaw-gre.conf, tunnels/*.conf and a "remove" list of tunnel ids.
deploy() (
    set -Eeuo pipefail
    root; deps
    # Plain (non-local) variables: this runs in a subshell, and the EXIT trap must still see them.
    candidate=$1 stage=${2:-} backup='' path='' old_active=0 old_enabled=0 old_timer=0 committed=0 stopped=0 id=''

    validate_core "$candidate" || die 'Invalid candidate script.'
    mkdir -p "$STATE" "$(dirname "$INSTALL_PATH")" /run/lock "$LIB_DIR"
    exec 8>/run/lock/sutaw-gre-deploy.lock; flock -w 60 8 || die 'Deployment busy.'
    backup=$(mktemp -d "$STATE/deploy.XXXXXX")
    paths=("$INSTALL_PATH" "$CONFIG" "$HELPER" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER")
    for path in "${paths[@]}"; do if [[ -f $path ]]; then cp -a "$path" "$backup/$(basename "$path")"; fi; done
    if [[ -d $CONF_DIR ]]; then cp -a "$CONF_DIR" "$backup/conf.d"; fi
    cp "$candidate" "$backup/candidate"
    systemctl is-active --quiet "$SERVICE" && old_active=1
    systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && old_enabled=1
    systemctl is-enabled --quiet "$TIMER" 2>/dev/null && old_timer=1
    rollback_deploy() {
        local rc=$? p
        trap - EXIT
        if (( committed == 0 && stopped == 1 )); then
            set +e
            warn 'Deployment failed; restoring previous files and service.'
            systemctl stop "$TIMER" "$HEALTH_SERVICE" "$SERVICE" 2>/dev/null
            # Stop with the NEW stop logic first so new-style runtime is cleaned before the old version restarts.
            "$INSTALL_PATH" stop-runtime >/dev/null 2>&1
            for p in "${paths[@]}"; do
                if [[ -f $backup/$(basename "$p") ]]; then cp -a "$backup/$(basename "$p")" "$p"; else rm -f "$p"; fi
            done
            rm -rf "$CONF_DIR"; if [[ -d $backup/conf.d ]]; then cp -a "$backup/conf.d" "$CONF_DIR"; fi
            systemctl daemon-reload
            (( old_enabled )) && systemctl enable "$SERVICE" >/dev/null 2>&1
            if (( old_active )); then systemctl reset-failed "$SERVICE"; systemctl start "$SERVICE" || warn 'Old service failed to restart; inspect: journalctl -u sutaw-gre'; fi
            (( old_timer )) && systemctl enable --now "$TIMER" >/dev/null 2>&1
            warn "Backup retained: $backup"
        elif (( committed == 1 )); then
            rm -rf "$backup"
        fi
        exit "$rc"
    }
    trap rollback_deploy EXIT
    stopped=1
    systemctl stop "$TIMER" "$HEALTH_SERVICE" 2>/dev/null || :
    if (( old_active )); then systemctl stop "$SERVICE" || :; fi
    install -m 0755 "$backup/candidate" "$INSTALL_PATH.new"
    mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    ln -sfn "$INSTALL_PATH" "$SHORTCUT"
    # Clean any runtime the stop above did not (v2/v3 runtime left up by an in-place file swap).
    "$INSTALL_PATH" stop-runtime >/dev/null
    bash "$INSTALL_PATH" emit-helper > "$HELPER.new"
    chmod 0644 "$HELPER.new"; mv -f "$HELPER.new" "$HELPER"
    if [[ -n $stage ]]; then
        if [[ -f $stage/sutaw-gre.conf ]]; then install -m 0600 "$stage/sutaw-gre.conf" "$CONFIG"; fi
        mkdir -p "$TUN_DIR"; chmod 700 "$CONF_DIR" "$TUN_DIR"
        if [[ -f $stage/remove ]]; then
            while read -r id; do valid_id "$id" && rm -f "$TUN_DIR/$id.conf"; done < "$stage/remove"
        fi
        for path in "$stage"/tunnels/*.conf; do
            [[ -f $path ]] && install -m 0600 "$path" "$TUN_DIR/$(basename "$path")"
        done
    fi
    [[ -f $CONFIG ]] || die 'No configuration; install a role first.'
    "$INSTALL_PATH" check-config
    write_units
    if [[ -f $PANEL_CONF ]]; then write_panel_unit; fi
    if "$INSTALL_PATH" has-agent; then write_agent_unit; else rm -f "$UNIT_DIR/$AGENT_SERVICE"; fi
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    systemctl enable "$SERVICE" >/dev/null 2>&1
    systemctl start "$SERVICE"
    systemctl enable --now "$TIMER" >/dev/null 2>&1
    if [[ -f $UNIT_DIR/$AGENT_SERVICE ]]; then systemctl enable --now "$AGENT_SERVICE" >/dev/null 2>&1 || warn 'Agent failed to start.'
    else systemctl disable --now "$AGENT_SERVICE" >/dev/null 2>&1 || :; fi
    committed=1
    ok 'Deployment complete; tunnels started and health timer enabled.'
)
check_config() {
    root; load_config
    local id lines='' t_all=0 peers='' nets='' lo hi s p
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ " $peers " != *" $T_PEER_IP "* ]] || die "Two tunnels use the same peer $T_PEER_IP."
        [[ $T_PEER_IP != "$PUBLIC_IP" ]] || die "Tunnel $id: peer equals this server."
        [[ " $nets " != *" ${T_LOCAL_TUN%.*} "* ]] || die "Tunnel $id: inner subnet already used."
        peers+=" $T_PEER_IP"; nets+=" ${T_LOCAL_TUN%.*}"
        [[ $ROLE == iran ]] || continue
        if [[ $T_PORTS == all ]]; then
            t_all=$((t_all+1))
        else
            for s in $T_PORTS; do
                read -r lo hi < <(spec_range "$s")
                for p in $SSH_PORT $EXCLUDE_TCP $EXCLUDE_UDP $PANEL_PORT; do
                    (( p < lo || p > hi )) || die "Tunnel $id: port $p is reserved (SSH/panel/excluded)."
                done
                lines+="$lo $hi $id"$'\n'
            done
        fi
    done
    (( t_all <= 1 )) || die 'Only one tunnel can forward "all" ports.'
    if [[ -n $lines ]]; then
        sort -n <<< "${lines%$'\n'}" | awk '{ if (NR>1 && $1<=ph) { printf "Port %s overlaps between tunnel %s and %s\n", $1, pid, $3; exit 1 } if ($2>ph) {ph=$2; pid=$3} }' >&2 ||
            die 'Overlapping ports between tunnels.'
    fi
}
source_file() {
    local src=${BASH_SOURCE[0]}
    [[ -f $src ]] || die 'Save this script to disk before running it (do not use bash <(curl ...)).'
    readlink -f "$src"
}
new_stage() { STAGE=$(mktemp -d); mkdir -p "$STAGE/tunnels"; }
free_tunnel_id() {
    local i used nets
    used=" $(tunnel_ids | tr '\n' ' ') "
    nets=" "
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; nets+="${T_LOCAL_TUN%.*} "; done
    for (( i=1; i<=MAX_TUNNELS; i++ )); do
        [[ $used == *" $i "* || $nets == *" 10.200.$i "* ]] && continue
        printf '%s\n' "$i"; return 0
    done
    die 'No free tunnel slot.'
}
detect_ssh_port() {
    local p=22
    if [[ -n ${SSH_CONNECTION:-} ]]; then p=${SSH_CONNECTION##* }; valid_port "$p" || p=22; fi
    printf '%s' "$p"
}
default_public_ip() {
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1);exit}}'
}
ask() { # ask VAR "prompt" default
    local __v
    read -rp "$2 [$3]: " __v || __v=''
    printf -v "$1" '%s' "${__v:-$3}"
}
confirm() { local a; read -rp "$1 [y/N]: " a || a=''; [[ $a == y || $a == Y ]]; }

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
# stage_new_tunnel PEER PORTS NAME -> writes $STAGE/tunnels/<id>.conf and sets NEW_ID.
stage_new_tunnel() {
    local peer=$1 ports name=${3:-} id i
    ports=$(norm_specs "${2:-all}")
    valid_ip "$peer" || die "Invalid Foreign IPv4: $peer"
    [[ $peer != "$PUBLIC_IP" ]] || die 'Foreign IP cannot be this server.'
    valid_specs "$ports" || die "Invalid ports: $ports (examples: 2050  2080:443  3000-3100  all)"
    valid_name "$name" || die 'Invalid name (max 40 chars, no quotes or shell symbols).'
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ $T_PEER_IP != "$peer" ]] || die "A tunnel to $peer already exists (id $i)."; done
    id=$(free_tunnel_id)
    T_ID=$id T_NAME=${name:-foreign-$id} T_PEER_IP=$peer T_LOCAL_TUN=10.200.$id.1 T_PEER_TUN=10.200.$id.2
    T_PORTS=$ports T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun T_AGENT_TOKEN=
    save_tunnel "$STAGE/tunnels/$id.conf"
    # Validate the combined configuration before touching the live system.
    validate_stage || die 'Tunnel rejected.'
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
    (( check )) && exit 0
    deploy "$INSTALL_PATH" "$STAGE" >&2
    ok "Tunnel $id ports: $ports"
)
# Mother panel (Foreign): add a tunnel to an Iran server that redeemed an invite.
# tunnel-add-managed --peer IP --local-tun A --peer-tun B --ports P --name N --agent-token T
tunnel_add_managed() (
    root; deps; SUTAW_QUIET=1 load_config
    [[ $ROLE == foreign ]] || die 'Managed tunnels are created on the Foreign (mother) server.'
    local peer='' ltun='' ptun='' ports='all' name='' token='' id i existing=''
    while (( $# )); do
        case $1 in
            --peer) peer=$2;; --local-tun) ltun=$2;; --peer-tun) ptun=$2;; --ports) ports=$2;; --name) name=$2;; --agent-token) token=$2;;
            *) die "Unknown option $1";;
        esac
        shift 2
    done
    valid_ip "$peer" && valid_ip "$ltun" && valid_ip "$ptun" && valid_specs "$ports" && valid_name "$name" && [[ $token =~ ^[0-9a-f]{64}$ ]] || die 'Invalid managed tunnel parameters.'
    for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; [[ $T_PEER_IP == "$peer" ]] && existing=$i; done
    id=${existing:-$(free_tunnel_id)}
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    T_ID=$id T_NAME=${name:-iran-$id} T_PEER_IP=$peer T_LOCAL_TUN=$ltun T_PEER_TUN=$ptun T_PORTS=$ports
    T_MTU=auto T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun T_AGENT_TOKEN=$token
    save_tunnel "$STAGE/tunnels/$id.conf"
    validate_stage || die 'Tunnel rejected.'
    deploy "$INSTALL_PATH" "$STAGE" >&2
    printf '%s\n' "$id"
)
used_nets() { local i; for i in $(tunnel_ids); do SUTAW_QUIET=1 load_tunnel "$i"; printf '%s,' "${T_LOCAL_TUN%.*}"; done; }
join_code_for() {
    local id=$1
    SUTAW_QUIET=1 load_tunnel "$id"
    make_join_code "$PUBLIC_IP" "$T_PEER_IP" "$T_LOCAL_TUN" "$T_PEER_TUN" "$T_PORTS" "$T_MTU"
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
    local peer='' ports='' name='' yes=0 code_only=0
    while (( $# )); do
        case $1 in
            --peer) peer=${2:-}; shift 2;; --ports) ports=${2:-}; shift 2;; --name) name=${2:-}; shift 2;;
            --yes|-y) yes=1; shift;; --code-only) code_only=1; yes=1; shift;;
            *) die "Unknown option $1";;
        esac
    done
    [[ -n $peer ]] || ask peer 'Foreign public IPv4' ''
    [[ -n $ports ]] || ask ports 'Ports to forward (e.g. 2050 2080:443 3000-3100, or all)' 'all'
    (( yes )) || [[ -n $name ]] || ask name 'Name' "foreign-$(free_tunnel_id)"
    new_stage; trap 'rm -rf "$STAGE"' EXIT
    stage_new_tunnel "$peer" "$ports" "$name"
    (( yes )) || confirm "Create tunnel $NEW_ID to $peer?" || exit 0
    if (( code_only )); then
        deploy "$INSTALL_PATH" "$STAGE" >&2
        join_code_for "$NEW_ID"; echo
    else
        deploy "$INSTALL_PATH" "$STAGE"
        print_join "$NEW_ID"
    fi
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
    deploy "$INSTALL_PATH" "$STAGE"
    ok "Tunnel $id removed."
)
list_tunnels() {
    local id
    printf '\n%s%-4s %-16s %-16s %-15s %s%s\n' "$B" ID NAME PEER TUNNEL-IP PORTS "$N"
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        printf '%-4s %-16s %-16s %-15s %s%s\n' "$id" "${T_NAME:0:16}" "$T_PEER_IP" "$T_LOCAL_TUN" "$T_PORTS" "$([[ $T_ENABLED == no ]] && echo ' (disabled)')"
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
    T_MTU=$J_MTU T_ENABLED=yes T_CREATED=$(date +%s) T_TARGET=tun T_AGENT_TOKEN=
    save_tunnel "$STAGE/tunnels/$id.conf"
    src=$(source_file)
    deploy "$src" "$STAGE"
    sleep 2
    SUTAW_QUIET=1 load_config; load_tunnel "$id"
    probe_tunnel 4
    if [[ ${PROBE%% *} == reachable ]]; then ok "Connected! Tunnel to Iran $J_IRAN is up (latency $(cut -d' ' -f2 <<< "$PROBE") ms)."
    else warn "Tunnel created but Iran $J_IRAN does not answer yet. Make sure the tunnel exists on Iran and GRE (protocol 47) is not blocked."; fi
    ok 'For a full check run "Live tunnel test" on the Iran server and paste its code here.'
    printf '\n  Open the menu any time by typing:  %s%smdtun%s\n\n' "$B" "$G" "$N"
)
# Iran side of a mother-panel invite (SGR- code): register with the Foreign panel, then build the tunnel.
join_mother() {
    local helper resp itun ftun name token src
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
    read -r itun ftun token name <<< "$resp"
    valid_ip "$itun" && valid_ip "$ftun" && [[ $token =~ ^[0-9a-f]{64}$ ]] || die 'Mother panel returned invalid data.'
    [[ -n $name ]] && valid_name "$name" || name=mother
    SUTAW_QUIET=1 load_tunnel_file "$STAGE/tunnels/$NEW_ID.conf"
    T_LOCAL_TUN=$itun T_PEER_TUN=$ftun T_AGENT_TOKEN=$token T_NAME=$name
    save_tunnel "$STAGE/tunnels/$NEW_ID.conf"
    validate_stage || die 'Tunnel rejected.'
    src=$(source_file)
    deploy "$src" "$STAGE"
    sleep 2
    SUTAW_QUIET=1 load_config; load_tunnel "$NEW_ID"
    probe_tunnel 4
    if [[ ${PROBE%% *} == reachable ]]; then ok "Connected to mother panel server $J_FOREIGN (latency $(cut -d' ' -f2 <<< "$PROBE") ms). Manage it from the panel."
    else warn "Tunnel created but $J_FOREIGN does not answer yet; check that GRE (protocol 47) is not blocked."; fi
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

# ---------------------------------------------------------------- live test
helper_src() { emit_helper | sed "s/__VERSION__/$VERSION/"; }
ensure_helper() {
    if [[ -f $HELPER ]] && grep -q "HELPER_VERSION = \"$VERSION\"" "$HELPER"; then printf '%s' "$HELPER"; return; fi
    mkdir -p "$STATE"
    helper_src > "$STATE/helper.py"; printf '%s' "$STATE/helper.py"
}
live_test() {
    root; deps
    local arg=${1:-} h role='' id
    h=$(ensure_helper)
    if [[ $arg == SGT-* ]]; then exec python3 -I "$h" testclient "$arg"; fi
    if [[ -f $CONFIG ]]; then SUTAW_QUIET=1 load_config; role=$ROLE; fi
    if [[ $role != iran ]]; then
        read -rp 'Paste the test code from the Iran server: ' arg
        [[ $arg == SGT-* ]] || die 'Invalid test code.'
        exec python3 -I "$h" testclient "$arg"
    fi
    id=$(pick_tunnel "$arg")
    exec python3 -I "$h" testserver "$id"
}

# ---------------------------------------------------------------- web panel
panel_install() (
    root; deps; SUTAW_QUIET=1 load_config
    local port user pass base salt hash fp auto=0
    [[ ${1:-} == --auto ]] && auto=1
    if [[ -f $PANEL_CONF ]]; then
        (( auto )) && exit 0
        warn 'Panel already installed; showing its details. Use menu option "Reset panel password" for a new password.'
        panel_info; exit 0
    fi
    port=$((20000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 40000))
    (( auto )) || ask port 'Panel port' "$port"
    valid_port "$port" || die 'Invalid port.'
    [[ $port != "$SSH_PORT" ]] || die 'Port is the SSH port.'
    user=admin
    pass=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 16)
    base=$(head -c 64 /dev/urandom | tr -dc 'a-z0-9' | head -c 10)
    mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=SUTAW-Gre Panel" \
        -addext "subjectAltName=IP:$PUBLIC_IP" -keyout "$CONF_DIR/panel.key" -out "$CONF_DIR/panel.crt" >/dev/null 2>&1 ||
        die 'Certificate generation failed.'
    chmod 600 "$CONF_DIR/panel.key"
    hash=$(PASS=$pass python3 -I -c 'import hashlib,os;s=os.urandom(16);print(s.hex()+"$"+hashlib.pbkdf2_hmac("sha256",os.environ["PASS"].encode(),s,200000).hex())')
    write_kv "$PANEL_CONF" "PORT=$port" "USER=$user" "HASH=$hash" "BASE=$base"
    mkdir -p "$LIB_DIR"; bash "$(source_file)" emit-helper > "$HELPER"; chmod 644 "$HELPER"
    write_panel_unit
    systemctl daemon-reload
    # Restart tunnels so an "all ports" tunnel stops forwarding the panel port.
    if systemctl is-active --quiet "$SERVICE"; then systemctl restart "$SERVICE"; fi
    systemctl enable --now "$PANEL_SERVICE" >/dev/null 2>&1
    sleep 1
    systemctl is-active --quiet "$PANEL_SERVICE" || die 'Panel failed to start; see: journalctl -u sutaw-gre-panel'
    ok 'Web panel installed.'
    printf '%s\n' "$pass" > "$STATE/panel-first-password"; chmod 600 "$STATE/panel-first-password"
    (( auto )) || PANEL_PASS=$pass panel_info
)
panel_info() {
    root; SUTAW_QUIET=1 load_config
    [[ -f $PANEL_CONF ]] || die 'Panel not installed.'
    parse_kv "$PANEL_CONF" P_ PORT USER HASH BASE
    local fp
    fp=$(openssl x509 -in "$CONF_DIR/panel.crt" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
    printf '\n  %sURL:%s      https://%s:%s/%s/\n' "$B" "$N" "$PUBLIC_IP" "$P_PORT" "$P_BASE"
    printf '  %sUser:%s     %s\n' "$B" "$N" "$P_USER"
    if [[ -z ${PANEL_PASS:-} && -f $STATE/panel-first-password ]]; then PANEL_PASS=$(cat "$STATE/panel-first-password"); fi
    if [[ -n ${PANEL_PASS:-} ]]; then printf '  %sPassword:%s %s%s%s  (shown again with: mdtun -> 3; new one: mdtun -> 4)\n' "$B" "$N" "$G" "$PANEL_PASS" "$N"; fi
    printf '  %sTLS:%s      self-signed, SHA-256 %s\n' "$B" "$N" "$fp"
    printf '  %sYour browser will warn about the self-signed certificate; this is expected.%s\n\n' "$D" "$N"
}
panel_passwd() {
    root; [[ -f $PANEL_CONF ]] || die 'Panel not installed.'
    parse_kv "$PANEL_CONF" P_ PORT USER HASH BASE
    local pass hash
    pass=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 16)
    hash=$(PASS=$pass python3 -I -c 'import hashlib,os;s=os.urandom(16);print(s.hex()+"$"+hashlib.pbkdf2_hmac("sha256",os.environ["PASS"].encode(),s,200000).hex())')
    write_kv "$PANEL_CONF" "PORT=$P_PORT" "USER=$P_USER" "HASH=$hash" "BASE=$P_BASE"
    printf '%s\n' "$pass" > "$STATE/panel-first-password"; chmod 600 "$STATE/panel-first-password"
    systemctl restart "$PANEL_SERVICE"
    PANEL_PASS=$pass panel_info
}
panel_remove() {
    root
    systemctl disable --now "$PANEL_SERVICE" 2>/dev/null || :
    rm -f "$UNIT_DIR/$PANEL_SERVICE" "$PANEL_CONF" "$STATE/panel-first-password" "$CONF_DIR/panel.key" "$CONF_DIR/panel.crt" "$CONF_DIR/invites.json"
    systemctl daemon-reload
    if systemctl is-active --quiet "$SERVICE"; then systemctl restart "$SERVICE"; fi
    ok 'Web panel removed.'
}

# ---------------------------------------------------------------- misc commands
update_core() (
    root; deps
    command -v curl >/dev/null || die 'Install curl first.'
    local tmp remote
    tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 120 "$UPDATE_URL?cache=$(date +%s)" -o "$tmp"
    validate_core "$tmp" || die 'Downloaded script validation failed.'
    remote=$(sed -n 's/^VERSION="\([0-9.]*\)"$/\1/p' "$tmp" | head -n1)
    if [[ $(printf '%s\n%s\n' "$VERSION" "$remote" | sort -V | head -n1) != "$VERSION" ]]; then die "Refusing downgrade to $remote."; fi
    if [[ $remote == "$VERSION" ]]; then ok "Already on $VERSION."; exit 0; fi
    warn "Downloaded $remote from GitHub."
    [[ ${1:-} == --yes ]] || confirm 'Install downloaded version?' || exit 0
    deploy "$tmp"
    systemctl --no-block try-restart "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :
)
upgrade_local() {
    deploy "$(source_file)"
    systemctl --no-block try-restart "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :
}
remove_all() {
    root; deps
    [[ ${1:-} == --yes ]] || confirm 'Remove SUTAW-Gre completely (all tunnels, panel, config)?' || return 0
    systemctl disable --now "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :
    systemctl disable --now "$TIMER" 2>/dev/null || :
    systemctl stop "$HEALTH_SERVICE" 2>/dev/null || :
    systemctl stop "$SERVICE" 2>/dev/null || :
    stop_runtime
    systemctl disable "$SERVICE" 2>/dev/null || :
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER" "$UNIT_DIR/$PANEL_SERVICE" "$UNIT_DIR/$AGENT_SERVICE" "$CONFIG" "$INSTALL_PATH" "$SHORTCUT"
    rm -rf "$CONF_DIR" "$LIB_DIR" "$STATE" 2>/dev/null || :
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    ok 'Removed. Shared IPv4 forwarding and unrelated firewall rules were not touched.'
}
install_deps() {
    root
    command -v apt-get >/dev/null || die 'Debian/Ubuntu only.'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y iproute2 iptables iputils-ping python3 curl ca-certificates util-linux openssl
}
banner() {
    printf '\n%s╔══════════════════════════════════════════════╗%s\n' "$C" "$N"
    printf '%s║%s  %sSUTAW-Gre v%-6s%s  Multi-tunnel GRE manager %s║%s\n' "$C" "$N" "$B" "$VERSION" "$N" "$C" "$N"
    printf '%s╚══════════════════════════════════════════════╝%s\n' "$C" "$N"
    if [[ -f $CONFIG ]]; then
        ( SUTAW_QUIET=1 load_config 2>/dev/null && printf '  %s%s%s server | %s | tunnels: %s | service: %s\n' "$B" "$ROLE" "$N" "$PUBLIC_IP" "$(tunnel_ids | wc -l)" "$(systemctl is-active "$SERVICE" 2>/dev/null || :)" ) || :
        if [[ -f $PANEL_CONF ]]; then
            ( SUTAW_QUIET=1 parse_kv "$PANEL_CONF" P_ PORT BASE; SUTAW_QUIET=1 load_config 2>/dev/null; printf '  panel: %shttps://%s:%s/%s/%s\n' "$C" "$PUBLIC_IP" "$P_PORT" "$P_BASE" "$N" ) || :
        fi
    else
        printf '  %snot installed yet - choose 1 (Iran) or 2 (Foreign)%s\n' "$D" "$N"
    fi
}
menu() {
    root
    self_install
    banner
    cat <<EOF

  ${B}Install${N}
   1) Install Iran server
   2) Install Foreign server (mother panel / join)
  ${B}Web panel${N}
   3) Show panel address, user and password
   4) Reset panel password
  ${B}Tunnels${N}
   5) List tunnels / join commands
   6) Add Foreign server (Iran only)
   7) Remove a tunnel
   8) Change ports of a tunnel
  ${B}Diagnostics${N}
   9) Live tunnel test (Iran: get code / Foreign: paste code)
  10) Status
  11) Path MTU test
  ${B}Service${N}
  12) Restart / repair     13) Stop     14) Update from GitHub
  15) Upgrade from this local file     16) Uninstall everything
   0) Exit
EOF
    local choice id p; read -rp 'Select: ' choice || choice=0
    case $choice in
        1) setup_iran;; 2) setup_foreign;;
        3) if [[ -f $PANEL_CONF ]]; then panel_info; else panel_install; fi;;
        4) panel_passwd;;
        5) root; SUTAW_QUIET=1 load_config; list_tunnels; [[ $ROLE == iran ]] && show_join_codes;;
        6) tunnel_add;; 7) tunnel_del;;
        8) SUTAW_QUIET=1 load_config; id=$(pick_tunnel ''); ask p 'New ports (e.g. 2050 2080:443, or all)' ''; tunnel_set_ports "$id" "$p";;
        9) live_test;; 10) status;; 11) probe_mtu;;
        12) systemctl restart "$SERVICE"; status;; 13) systemctl stop "$SERVICE";;
        14) update_core;; 15) upgrade_local;; 16) remove_all;; 0) return 0;;
        *) die 'Invalid option.';;
    esac
}
usage() {
    cat <<EOF
Usage: sutaw-gre.sh [command]
  menu                         interactive menu (default)
  install-iran | install-foreign
  join <code>                  connect this Foreign server using a code from Iran / panel
  tunnel-add [--peer IP] [--ports "2050 2080:443 3000-3100|all"] [--name N] [--yes]
  tunnel-del <id> [--yes]      remove a tunnel
  tunnels | codes [id]         list tunnels / print join commands
  test [id | <code>]           live test: on Iran prints a code, on Foreign paste it
  status | mtu-test [id]
  panel-install | panel-info | panel-passwd | panel-remove
  start | stop | restart | deps | update | upgrade-local | remove | version
EOF
}

emit_helper() {
cat <<'SUTAW_PY_EOF'
#!/usr/bin/env python3
# SUTAW-Gre helper: live tunnel test (server/client), web panel, invite redemption.
HELPER_VERSION = "__VERSION__"

import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import signal
import socket
import ssl
import statistics
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG = os.environ.get("SUTAW_CONFIG", "/etc/sutaw-gre.conf")
CONF_DIR = os.environ.get("SUTAW_CONF_DIR", "/etc/sutaw-gre")
TUN_DIR = os.path.join(CONF_DIR, "tunnels")
PANEL_CONF = os.path.join(CONF_DIR, "panel.conf")
INVITES = os.path.join(CONF_DIR, "invites.json")
STATE = os.environ.get("SUTAW_STATE", "/var/lib/sutaw-gre")
CLI = os.environ.get("SUTAW_CLI", "/usr/local/sbin/sutaw-gre.sh")
UPDATE_URL = "https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
C_INPUT = "SUTAWG_IN"
AGENT_PORT = 7420
MOTHER_NET = "10.201"
TUN_PREFIX = "sgre"

TTY = sys.stdout.isatty()
def _c(code):
    return code if TTY else ""
BOLD, RED, GREEN, YELLOW, CYAN, DIM, RESET = (_c("\033[1m"), _c("\033[31m"), _c("\033[32m"),
                                              _c("\033[33m"), _c("\033[36m"), _c("\033[2m"), _c("\033[0m"))


# ------------------------------------------------------------------ config helpers
def parse_kv(path):
    out = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if not line.strip() or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                    v = v[1:-1]
                out[k] = v
    except OSError:
        pass
    return out


def load_global():
    g = parse_kv(CONFIG)
    role = g.get("ROLE", "")
    pub = g.get("PUBLIC_IP") or (g.get("IRAN_IP") if role == "iran" else g.get("FOREIGN_IP")) or ""
    return {"role": role, "public_ip": pub, "ssh_port": g.get("SSH_PORT", "22"),
            "exclude_tcp": g.get("EXCLUDE_TCP", ""), "exclude_udp": g.get("EXCLUDE_UDP", "")}


def load_tunnels():
    res = []
    if not os.path.isdir(TUN_DIR):
        return res
    for name in os.listdir(TUN_DIR):
        m = re.fullmatch(r"([1-9][0-9]{0,2})\.conf", name)
        if not m:
            continue
        t = parse_kv(os.path.join(TUN_DIR, name))
        tid = int(m.group(1))
        res.append({"id": tid, "name": t.get("NAME", ""), "peer": t.get("PEER_IP", ""),
                    "local_tun": t.get("LOCAL_TUN", ""), "peer_tun": t.get("PEER_TUN", ""),
                    "ports": t.get("PORTS", "all") or "all", "enabled": t.get("ENABLED", "yes") != "no",
                    "created": int(t.get("CREATED", "0") or 0), "iface": f"{TUN_PREFIX}{tid}",
                    "agent_token": t.get("AGENT_TOKEN", "")})
    res.sort(key=lambda x: x["id"])
    return res


def get_tunnel(tid):
    for t in load_tunnels():
        if t["id"] == tid:
            return t
    return None


def panel_port():
    p = parse_kv(PANEL_CONF).get("PORT", "")
    return p if p.isdigit() else ""


def valid_ip(s):
    try:
        a = ipaddress.IPv4Address(s)
    except ValueError:
        return False
    return not (a.is_unspecified or a.is_multicast or a.is_loopback or a.is_link_local)


def b64e(s):
    return base64.urlsafe_b64encode(s.encode()).decode().rstrip("=")


def b64d(s):
    s = s.strip()
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4)).decode()


def iface_addrs():
    out = subprocess.run(["ip", "-o", "-4", "addr", "show"], capture_output=True, text=True).stdout
    res = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 4:
            res[parts[3].split("/")[0]] = parts[1].split("@")[0]
    return res


def read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def ping_stats(target, count=10, interval=0.2, iface=None, timeout=1):
    cmd = ["ping", "-4", "-n", "-q", "-c", str(count), "-i", str(interval), "-W", str(timeout)]
    if iface:
        cmd += ["-I", iface]
    cmd.append(target)
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=count * (interval + timeout) + 5).stdout
    except subprocess.TimeoutExpired:
        out = ""
    loss = re.search(r"([0-9.]+)% packet loss", out)
    rtt = re.search(r"= ([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)", out)
    return {"loss": float(loss.group(1)) if loss else 100.0,
            "min": float(rtt.group(1)) if rtt else None, "avg": float(rtt.group(2)) if rtt else None,
            "max": float(rtt.group(3)) if rtt else None, "jitter": float(rtt.group(4)) if rtt else None}


# ------------------------------------------------------------------ live test protocol
# Code: SGT-<b64("t|iran_ip|iran_tun|foreign_tun|port|token|mode|probe_port|ports")>
def make_test_code(iran, itun, ftun, port, token, mode, probe, ports):
    return "SGT-" + b64e("|".join(["t", iran, itun, ftun, str(port), token, mode, str(probe), ports.replace(" ", ",")]))


def parse_test_code(code):
    code = re.sub(r"\s+", "", code)
    if not code.startswith("SGT-"):
        raise ValueError("not a test code")
    f = b64d(code[4:]).split("|")
    if len(f) != 9 or f[0] != "t":
        raise ValueError("damaged code")
    d = {"iran": f[1], "itun": f[2], "ftun": f[3], "port": int(f[4]), "token": f[5], "mode": f[6],
         "probe": int(f[7]), "ports": f[8].replace(",", " ")}
    if not (valid_ip(d["iran"]) and valid_ip(d["itun"]) and valid_ip(d["ftun"])
            and re.fullmatch(r"[0-9a-f]{32}", d["token"]) and 0 < d["port"] < 65536 and d["mode"] in ("a", "p")):
        raise ValueError("damaged code")
    return d


def recv_line(sock, limit=1 << 20):
    buf = b""
    while not buf.endswith(b"\n"):
        ch = sock.recv(1)
        if not ch:
            break
        buf += ch
        if len(buf) > limit:
            raise ValueError("line too long")
    return buf.decode(errors="replace").strip()


class TestServer:
    def __init__(self, tid, status_file=None, timeout=900, quiet=False):
        self.t = get_tunnel(tid)
        if not self.t:
            die(f"Unknown tunnel {tid}")
        self.g = load_global()
        if self.g["role"] != "iran":
            die("Run the test server on the Iran server.")
        if iface_addrs().get(self.t["local_tun"]) != self.t["iface"]:
            die(f"Tunnel {tid} is not running on this server (start the service first).")
        self.status_file = status_file
        self.timeout = timeout
        self.quiet = quiet
        self.token = secrets.token_hex(16)
        self.done = threading.Event()
        self.result = None
        self.rules = []

    def write_status(self, **kw):
        if not self.status_file:
            return
        data = {"tunnel": self.t["id"], "updated": int(time.time())}
        data.update(kw)
        tmp = self.status_file + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f)
        os.replace(tmp, self.status_file)

    def pick_probe(self):
        reserved = set()
        for x in (self.g["ssh_port"] + " " + self.g["exclude_tcp"] + " " + self.g["exclude_udp"] + " " + panel_port()).split():
            if x.isdigit():
                reserved.add(int(x))
        while True:
            p = 30000 + secrets.randbelow(30000)
            if p not in reserved:
                return p

    def add_rules(self, port):
        for proto in ("tcp", "udp"):
            rule = ["-i", self.t["iface"], "-s", self.t["peer_tun"], "-d", self.t["local_tun"], "-p", proto,
                    "--dport", str(port), "-j", "ACCEPT"]
            r = subprocess.run(["iptables", "-w", "10", "-I", C_INPUT, "1"] + rule, capture_output=True, text=True)
            if r.returncode != 0:
                self.del_rules()
                die("Cannot open the test port (is the tunnel service running?): " + r.stderr.strip())
            self.rules.append(rule)

    def del_rules(self):
        for rule in self.rules:
            subprocess.run(["iptables", "-w", "10", "-D", C_INPUT] + rule, capture_output=True)
        self.rules = []

    def run(self):
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        udp = None
        for _ in range(20):
            tcp.bind((self.t["local_tun"], 0))
            port = tcp.getsockname()[1]
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                udp.bind((self.t["local_tun"], port))
                break
            except OSError:
                udp.close()
                tcp.close()
                tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp.listen(32)
        tcp.settimeout(1)
        self.port = port
        self.add_rules(port)
        mode = "a" if self.t["ports"] == "all" else "p"
        probe = self.pick_probe()
        code = make_test_code(self.g["public_ip"], self.t["local_tun"], self.t["peer_tun"], port, self.token,
                              mode, probe, "" if mode == "a" else self.t["ports"])
        self.code = code
        self.write_status(state="waiting", code=code, started=int(time.time()), expires=int(time.time()) + self.timeout)
        if not self.quiet:
            print(f"\n{BOLD}Live test for tunnel {self.t['id']}{RESET} ({self.t['name']}) -> {self.t['peer']}")
            print(f"Run this on the Foreign server ({self.t['peer']}):\n")
            print(f"  {GREEN}sudo bash sutaw-gre.sh test {code}{RESET}\n")
            print(f"{DIM}Or open the menu there, choose 'Live tunnel test' and paste:{RESET}\n  {code}\n")
            print(f"Waiting for the Foreign server (up to {self.timeout // 60} min, Ctrl+C to cancel)...")
        threading.Thread(target=self.udp_loop, args=(udp,), daemon=True).start()
        deadline = time.time() + self.timeout
        try:
            while not self.done.is_set() and time.time() < deadline:
                try:
                    conn, _ = tcp.accept()
                except socket.timeout:
                    continue
                threading.Thread(target=self.handle, args=(conn,), daemon=True).start()
        finally:
            self.del_rules()
            tcp.close()
        if self.result is None:
            self.write_status(state="expired", code=code)
            if not self.quiet:
                warn("No test result received before timeout.")
            return 1
        self.write_status(state="done", code=code, result=self.result)
        if not self.quiet:
            print_report(self.result, title="Result reported by the Foreign server")
        return 0 if self.result.get("verdict") != "fail" else 2

    def udp_loop(self, udp):
        tok = self.token.encode()
        while not self.done.is_set():
            try:
                data, addr = udp.recvfrom(2048)
            except OSError:
                return
            if data.startswith(tok) and addr[0] == self.t["peer_tun"]:
                udp.sendto(data, addr)

    def handle(self, conn):
        conn.settimeout(120)
        try:
            if recv_line(conn) != "AUTH " + self.token:
                return
            conn.sendall(b"OK\n")
            self.write_status(state="running", code=self.code)
            while True:
                line = recv_line(conn)
                if not line:
                    return
                if line == "PING":
                    conn.sendall(b"PONG\n")
                elif line.startswith("DL "):
                    secs = min(max(float(line[3:]), 1), 15)
                    chunk = os.urandom(65536)
                    end = time.time() + secs
                    while time.time() < end:
                        conn.sendall(chunk)
                    return
                elif line == "UL":
                    total, start = 0, time.time()
                    while True:
                        b = conn.recv(262144)
                        if not b:
                            break
                        total += len(b)
                    conn.sendall(f"RX {total} {time.time() - start:.3f}\n".encode())
                    return
                elif line.startswith("RESULT "):
                    self.result = json.loads(line[7:])
                    conn.sendall(b"BYE\n")
                    self.done.set()
                    return
                else:
                    return
        except (OSError, ValueError):
            pass
        finally:
            conn.close()


class TestClient:
    def __init__(self, code, as_json=False):
        try:
            self.c = parse_test_code(code)
        except Exception:
            die("Invalid or damaged test code. Copy the whole code from the Iran server.")
        self.as_json = as_json
        self.checks = []
        self.metrics = {}

    def step(self, name, status, detail=""):
        self.checks.append({"name": name, "status": status, "detail": detail})
        if not self.as_json:
            icon = {"ok": GREEN + "✔", "warn": YELLOW + "!", "fail": RED + "✘", "skip": DIM + "-"}[status]
            print(f"  {icon}{RESET} {name:<34} {DIM}{detail}{RESET}")

    def connect(self):
        s = socket.create_connection((self.c["itun"], self.c["port"]), timeout=6)
        s.settimeout(20)
        s.sendall(f"AUTH {self.c['token']}\n".encode())
        if recv_line(s) != "OK":
            s.close()
            raise OSError("authentication rejected")
        return s

    def run(self):
        c = self.c
        if not self.as_json:
            print(f"\n{BOLD}SUTAW-Gre live tunnel test{RESET}  Iran {c['iran']}  ({c['ftun']} -> {c['itun']})\n")
        addrs = iface_addrs()
        iface = addrs.get(c["ftun"])
        my_pub = None
        if not iface:
            self.step("Tunnel interface on this server", "fail", f"{c['ftun']} not found; run 'join' with the code from Iran first")
            return self.finish()
        mtu = read_int(f"/sys/class/net/{iface}/mtu") or 1476
        self.step("Tunnel interface on this server", "ok", f"{iface} {c['ftun']} MTU {mtu}")
        self.metrics["iface_mtu"] = mtu
        for ip, ifc in addrs.items():
            if ifc != iface and not ip.startswith("127.") and valid_ip(ip) and not ipaddress.IPv4Address(ip).is_private:
                my_pub = my_pub or ip

        p = ping_stats(c["itun"], count=20, interval=0.2, iface=iface)
        self.metrics.update({"ping_loss": p["loss"], "ping_avg": p["avg"], "ping_jitter": p["jitter"],
                             "ping_min": p["min"], "ping_max": p["max"]})
        if p["avg"] is None:
            self.step("GRE ping (ICMP)", "fail", "no reply - GRE (protocol 47) blocked or tunnel missing on Iran")
        else:
            st = "ok" if p["loss"] <= 2 else "warn"
            self.step("GRE ping (ICMP)", st, f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")

        try:
            ctl = self.connect()
        except OSError as e:
            self.step("TCP through tunnel", "fail", f"cannot reach Iran test service: {e}")
            return self.finish()
        rtts = []
        try:
            for _ in range(20):
                t0 = time.perf_counter()
                ctl.sendall(b"PING\n")
                if recv_line(ctl) != "PONG":
                    break
                rtts.append((time.perf_counter() - t0) * 1000)
        except OSError:
            pass
        if rtts:
            self.metrics["tcp_rtt"] = statistics.mean(rtts)
            self.metrics["tcp_jitter"] = statistics.pstdev(rtts)
            self.step("TCP through tunnel", "ok", f"rtt {self.metrics['tcp_rtt']:.1f} ms  jitter {self.metrics['tcp_jitter']:.1f} ms")
        else:
            self.step("TCP through tunnel", "fail", "no response")
        self.ctl = ctl

        self.udp_test()
        self.mtu_test(iface, mtu)
        self.speed_test()
        self.public_path_test()
        return self.finish()

    def udp_test(self):
        n = 200
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u.settimeout(0.05)
        got, rtts, sent_at = set(), [], {}
        tok = self.c["token"].encode()
        for i in range(n):
            sent_at[i] = time.perf_counter()
            u.sendto(tok + b"%08d" % i, (self.c["itun"], self.c["port"]))
            self._udp_drain(u, tok, got, rtts, sent_at)
            time.sleep(0.004)
        end = time.time() + 1.5
        while time.time() < end and len(got) < n:
            self._udp_drain(u, tok, got, rtts, sent_at)
        u.close()
        loss = 100.0 * (n - len(got)) / n
        self.metrics["udp_loss"] = loss
        self.metrics["udp_rtt"] = statistics.mean(rtts) if rtts else None
        if not got:
            self.step("UDP through tunnel", "fail", "no UDP echo received")
        else:
            self.step("UDP through tunnel", "ok" if loss <= 2 else "warn",
                      f"loss {loss:.1f}%  rtt {self.metrics['udp_rtt']:.1f} ms  ({len(got)}/{n})")

    @staticmethod
    def _udp_drain(u, tok, got, rtts, sent_at):
        while True:
            try:
                data, _ = u.recvfrom(2048)
            except (socket.timeout, BlockingIOError):
                return
            if data.startswith(tok) and len(data) == len(tok) + 8:
                i = int(data[len(tok):])
                if i not in got:
                    got.add(i)
                    rtts.append((time.perf_counter() - sent_at[i]) * 1000)

    def mtu_test(self, iface, mtu):
        lo, hi, best = 576, mtu, 0
        while lo <= hi:
            mid = (lo + hi) // 2
            r = subprocess.run(["ping", "-4", "-n", "-I", iface, "-M", "do", "-s", str(mid - 28), "-c", "1", "-W", "1",
                                self.c["itun"]], capture_output=True)
            if r.returncode == 0:
                best, lo = mid, mid + 1
            else:
                hi = mid - 1
        self.metrics["path_mtu"] = best
        if best == 0:
            self.step("Path MTU", "warn", "DF probes failed (ICMP may be filtered)")
        elif best < mtu:
            self.step("Path MTU", "warn", f"{best} bytes < interface MTU {mtu}; set MTU {best} on both servers")
        else:
            self.step("Path MTU", "ok", f"{best} bytes (full size)")

    def _stream(self, kind, secs, results, idx):
        try:
            s = self.connect()
            if kind == "dl":
                s.sendall(f"DL {secs}\n".encode())
                total, start = 0, None
                while True:
                    b = s.recv(262144)
                    if not b:
                        break
                    if start is None:
                        start = time.perf_counter()
                    total += len(b)
                results[idx] = (total, time.perf_counter() - (start or time.perf_counter()))
            else:
                s.sendall(b"UL\n")
                chunk = os.urandom(65536)
                end = time.time() + secs
                while time.time() < end:
                    s.sendall(chunk)
                s.shutdown(socket.SHUT_WR)
                line = recv_line(s).split()
                results[idx] = (int(line[1]), float(line[2])) if len(line) == 3 and line[0] == "RX" else (0, 1)
            s.close()
        except (OSError, ValueError, IndexError):
            results[idx] = (0, 1)

    def speed(self, kind, secs=5, streams=4):
        results = [None] * streams
        th = [threading.Thread(target=self._stream, args=(kind, secs, results, i)) for i in range(streams)]
        for t in th:
            t.start()
        for t in th:
            t.join(secs + 25)
        total = sum(r[0] for r in results if r)
        dur = max([r[1] for r in results if r and r[0]] or [secs])
        return total * 8 / max(dur, 0.001) / 1e6

    def speed_test(self):
        dl = self.speed("dl")
        ul = self.speed("ul")
        self.metrics["download_mbps"], self.metrics["upload_mbps"] = dl, ul
        for name, v in (("Speed Iran -> Foreign", dl), ("Speed Foreign -> Iran", ul)):
            st = "fail" if v <= 0.05 else ("warn" if v < 5 else "ok")
            self.step(name, st, f"{v:.1f} Mbit/s (4 TCP streams, inside tunnel)")

    def _probe_listen(self, port):
        """Bind TCP+UDP on a foreign port. Returns (tcp, udp) or None if the port is taken by a service."""
        t = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            t.bind(("0.0.0.0", port))
        except OSError:
            t.close()
            return None
        t.listen(4)
        t.settimeout(6)
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            u.bind(("0.0.0.0", port))
            u.settimeout(4)
        except OSError:
            u.close()
            u = None
        return t, u

    def _path_via_listener(self, iran_port, lst):
        t, u = lst
        nonce = secrets.token_hex(8).encode()
        tcp_ok = udp_ok = False
        box = {}

        def acceptor():
            try:
                conn, addr = t.accept()
                conn.settimeout(5)
                box["data"] = conn.recv(64)
                box["src"] = addr[0]
                conn.sendall(b"ACK" + box["data"])
                conn.close()
            except OSError:
                pass
        th = threading.Thread(target=acceptor, daemon=True)
        th.start()
        try:
            s = socket.create_connection((self.c["iran"], iran_port), timeout=6)
            s.settimeout(5)
            s.sendall(nonce)
            tcp_ok = s.recv(64) == b"ACK" + nonce
            s.close()
        except OSError:
            pass
        th.join(7)
        t.close()
        if u:
            try:
                c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                c.sendto(nonce, (self.c["iran"], iran_port))
                data, _ = u.recvfrom(64)
                udp_ok = data == nonce
                c.close()
            except OSError:
                pass
            u.close()
        return tcp_ok, udp_ok

    def public_path_test(self):
        """Real user path: Internet -> Iran public IP:port -> GRE -> this server."""
        c = self.c
        results = []
        if c["mode"] == "a":
            targets = [(c["probe"], c["probe"])]
        else:
            targets = []
            for spec in c["ports"].split():
                m = re.fullmatch(r"(\d+)-(\d+)", spec) or re.fullmatch(r"(\d+)", spec)
                if m:
                    targets.append((int(m.group(1)), int(m.group(1))))
                else:
                    a, b = spec.split(":")
                    targets.append((int(a), int(b)))
            targets = targets[:8]
        any_ok = False
        for iran_port, fport in targets:
            lst = self._probe_listen(fport)
            label = f"Public path {c['iran']}:{iran_port}" + (f" -> :{fport}" if fport != iran_port else "")
            if lst is None:
                try:
                    s = socket.create_connection((c["iran"], iran_port), timeout=6)
                    s.close()
                    any_ok = True
                    self.step(label, "ok", f"reaches your service on port {fport} (TCP)")
                    results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": True, "udp": None, "service": True})
                except OSError as e:
                    self.step(label, "fail", f"service on :{fport} not reachable via Iran ({e.__class__.__name__})")
                    results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": False, "udp": None, "service": True})
                continue
            tcp_ok, udp_ok = self._path_via_listener(iran_port, lst)
            any_ok = any_ok or tcp_ok
            note = "" if c["mode"] == "a" else f"  {DIM if TTY else ''}(no service is listening on :{fport} yet){RESET if TTY else ''}"
            st = "ok" if tcp_ok and udp_ok else ("warn" if tcp_ok or udp_ok else "fail")
            self.step(label, st, f"TCP {'ok' if tcp_ok else 'FAIL'}  UDP {'ok' if udp_ok else 'FAIL'}{note}")
            results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": tcp_ok, "udp": udp_ok, "service": False})
        self.metrics["public_paths"] = results
        self.metrics["public_ok"] = any_ok

    def finish(self):
        fails = [x for x in self.checks if x["status"] == "fail"]
        warns = [x for x in self.checks if x["status"] == "warn"]
        verdict = "fail" if fails else ("warn" if warns else "ok")
        result = {"verdict": verdict, "checks": self.checks, "metrics": self.metrics, "time": int(time.time()),
                  "foreign_tun": self.c["ftun"]}
        ctl = getattr(self, "ctl", None)
        if ctl is not None:
            ctl.close()
            # Fresh connection: the first one may have idled out during the speed/path tests.
            for _ in range(3):
                try:
                    s = self.connect()
                    s.sendall(("RESULT " + json.dumps(result) + "\n").encode())
                    if recv_line(s) == "BYE":
                        s.close()
                        break
                    s.close()
                except (OSError, ValueError):
                    time.sleep(1)
        if self.as_json:
            print(json.dumps(result))
        else:
            print_verdict(result)
        return 0 if verdict != "fail" else 2


def print_report(result, title):
    print(f"\n{BOLD}{title}{RESET}")
    for ch in result.get("checks", []):
        icon = {"ok": GREEN + "✔", "warn": YELLOW + "!", "fail": RED + "✘"}.get(ch["status"], DIM + "-")
        print(f"  {icon}{RESET} {ch['name']:<34} {DIM}{ch.get('detail', '')}{RESET}")
    print_verdict(result)


def print_verdict(result):
    v = result.get("verdict")
    if v == "ok":
        print(f"\n  {GREEN}{BOLD}RESULT: TUNNEL WORKS ✔{RESET}  everything passed.\n")
    elif v == "warn":
        print(f"\n  {YELLOW}{BOLD}RESULT: TUNNEL WORKS, WITH WARNINGS{RESET}  see the '!' lines above.\n")
    else:
        print(f"\n  {RED}{BOLD}RESULT: TUNNEL DOES NOT WORK ✘{RESET}  see the '✘' lines above.\n")


def warn(msg):
    print(f"{YELLOW}[!]{RESET} {msg}", file=sys.stderr)


def die(msg):
    print(f"{RED}[x]{RESET} {msg}", file=sys.stderr)
    sys.exit(1)


# ------------------------------------------------------------------ invite redemption
def pinned_post(host, port, fp, path, obj):
    """POST JSON over TLS to a panel whose certificate SHA-256 is pinned by the invite code."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # verified below by pinned SHA-256 fingerprint from the code
    body = json.dumps(obj).encode()
    with socket.create_connection((host, int(port)), timeout=15) as raw:
        with ctx.wrap_socket(raw) as s:
            der = s.getpeercert(binary_form=True)
            if not hmac.compare_digest(hashlib.sha256(der).hexdigest(), fp):
                die("Panel certificate does not match the code (possible interception). Aborting.")
            s.settimeout(240)
            s.sendall(b"POST " + path.encode() + b" HTTP/1.1\r\nHost: " + host.encode() + b"\r\nContent-Type: application/json\r\n"
                      b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body)
            data = b""
            while True:
                b = s.recv(65536)
                if not b:
                    break
                data += b
    _, _, payload = data.partition(b"\r\n\r\n")
    try:
        res = json.loads(payload.decode())
    except ValueError:
        die("Unexpected response from panel.")
    if not res.get("ok"):
        die("Panel refused: " + str(res.get("error", "unknown error")))
    return res


def redeem_iran(foreign, port, token, fp, my_ip, used):
    """Iran node registers with a master panel on a Foreign server."""
    res = pinned_post(foreign, port, fp, "/api/redeem-node", {"token": token, "ip": my_ip,
                      "used": [x for x in used.split(",") if x]})
    for k in ("itun", "ftun"):
        if not valid_ip(str(res.get(k, ""))):
            die("Master panel returned invalid addresses.")
    if not re.fullmatch(r"[0-9a-f]{64}", str(res.get("agent_token", ""))):
        die("Master panel returned an invalid token.")
    name = re.sub(r"[^\w.\-]", "_", str(res.get("name", "")))[:40] or "master"
    print(res["itun"], res["ftun"], res["agent_token"], name)


def sign(token, ts, nonce, body):
    return hmac.new(bytes.fromhex(token), f"{ts}\n{nonce}\n".encode() + body, hashlib.sha256).hexdigest()


def agent_call(t, cmd, timeout=30, **kw):
    """Master (Foreign) -> Iran node agent, over the tunnel, HMAC-signed with the tunnel's agent token."""
    body = json.dumps(dict(kw, cmd=cmd)).encode()
    ts, nonce = str(int(time.time())), secrets.token_hex(12)
    req = (f"POST /agent HTTP/1.1\r\nHost: {t['peer_tun']}\r\nContent-Type: application/json\r\n"
           f"X-TS: {ts}\r\nX-Nonce: {nonce}\r\nX-Sig: {sign(t['agent_token'], ts, nonce, body)}\r\n"
           f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n").encode() + body
    with socket.create_connection((t["peer_tun"], AGENT_PORT), timeout=8, source_address=(t["local_tun"], 0)) as s:
        s.settimeout(timeout)
        s.sendall(req)
        data = b""
        while True:
            b = s.recv(65536)
            if not b:
                break
            data += b
    _, _, payload = data.partition(b"\r\n\r\n")
    res = json.loads(payload.decode() or "{}")
    if not res.get("ok"):
        raise RuntimeError(res.get("error") or "node refused")
    return res


def cli_run(*args, timeout=240):
    r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout, env=dict(os.environ, TERM="dumb"))
    return r.returncode, r.stdout.strip(), re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + "\n" + r.stderr).strip()


def run_agent():
    """Iran node agent: lets the master panel (on Foreign) read status and manage this node's tunnel to it."""
    nonces = {}
    lock = threading.Lock()

    def later(*args):
        # Changes restart the tunnels (and this very connection), so they run after the reply is sent.
        def go():
            time.sleep(1.5)
            cli_run(*args)
        threading.Thread(target=go, daemon=True).start()

    class AgentHandler(BaseHTTPRequestHandler):
        server_version = "SUTAW-agent"
        sys_version = ""
        timeout = 30

        def log_message(self, fmt, *args):
            pass

        def reply(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            ip = self.client_address[0]
            local = self.connection.getsockname()[0]
            t = next((x for x in load_tunnels() if x["peer_tun"] == ip and x["local_tun"] == local and x["agent_token"]), None)
            n = int(self.headers.get("Content-Length") or 0)
            if t is None or self.path != "/agent" or n > 65536:
                return self.reply(403, {"ok": False, "error": "forbidden"})
            body = self.rfile.read(n)
            ts, nonce, sig = self.headers.get("X-TS", ""), self.headers.get("X-Nonce", ""), self.headers.get("X-Sig", "")
            now = time.time()
            if not ts.isdigit() or abs(now - int(ts)) > 120 or not re.fullmatch(r"[0-9a-f]{24}", nonce) or \
                    not hmac.compare_digest(sign(t["agent_token"], ts, nonce, body), sig):
                return self.reply(403, {"ok": False, "error": "bad signature"})
            with lock:
                for k in [k for k, v in nonces.items() if now - v > 300]:
                    nonces.pop(k)
                if nonce in nonces:
                    return self.reply(403, {"ok": False, "error": "replay"})
                nonces[nonce] = now
            try:
                req = json.loads(body.decode())
                cmd = req.get("cmd")
                if cmd == "status":
                    g = load_global()
                    return self.reply(200, {"ok": True, "version": HELPER_VERSION, "ports": t["ports"], "public_ip": g["public_ip"],
                                            "hostname": socket.gethostname()})
                if cmd == "set_ports":
                    ports = str(req.get("ports", "")).strip()
                    rc, _, msg = cli_run("tunnel-set-ports", str(t["id"]), ports, "--check")
                    if rc != 0:
                        return self.reply(400, {"ok": False, "error": re.sub(r"^Tunnel \d+: ", "", last_error(msg))})
                    later("tunnel-set-ports", str(t["id"]), ports)
                    return self.reply(200, {"ok": True})
                if cmd == "remove":
                    later("tunnel-del", str(t["id"]), "--yes")
                    return self.reply(200, {"ok": True})
                if cmd == "test_start":
                    os.makedirs(os.path.join(STATE, "tests"), exist_ok=True)
                    status = os.path.join(STATE, "tests", f"{t['id']}.json")
                    try:
                        os.unlink(status)
                    except OSError:
                        pass
                    subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testserver", str(t["id"]),
                                      "--status", status, "--quiet", "--timeout", "300"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                    for _ in range(60):
                        try:
                            with open(status) as f:
                                d = json.load(f)
                            if d.get("code"):
                                return self.reply(200, {"ok": True, "code": d["code"]})
                        except (OSError, ValueError):
                            pass
                        time.sleep(0.1)
                    return self.reply(500, {"ok": False, "error": "test service did not start on Iran"})
                return self.reply(400, {"ok": False, "error": "unknown command"})
            except (ValueError, subprocess.TimeoutExpired) as e:
                return self.reply(400, {"ok": False, "error": str(e)})

    class AgentServer(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    srv = AgentServer(("0.0.0.0", AGENT_PORT), AgentHandler)
    print(f"SUTAW-Gre agent listening on :{AGENT_PORT}", flush=True)
    srv.serve_forever()


def redeem(iran, port, token, fp, my_ip):
    res = pinned_post(iran, port, fp, "/api/redeem", {"token": token, "ip": my_ip})
    print(res["code"])


# ------------------------------------------------------------------ web panel
class Panel:
    def __init__(self):
        cfg = parse_kv(PANEL_CONF)
        self.port = int(cfg.get("PORT", "0") or 0)
        self.user = cfg.get("USER", "admin")
        self.hash = cfg.get("HASH", "")
        self.base = "/" + cfg.get("BASE", "") + "/"
        if not self.port or "$" not in self.hash or len(self.base) < 4:
            die("Panel config incomplete; run panel-install.")
        self.sessions = {}
        self.fails = {}
        self.lock = threading.Lock()
        self.cli_lock = threading.Lock()
        self.samples = {}
        self.server_info = {}
        self.remote = {}
        self.cert = os.path.join(CONF_DIR, "panel.crt")
        with open(self.cert) as f:
            self.fp = hashlib.sha256(ssl.PEM_cert_to_DER_cert(f.read())).hexdigest()

    # --- auth
    def check_password(self, user, pw):
        salt, h = self.hash.split("$", 1)
        calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000).hex()
        return hmac.compare_digest(calc, h) and hmac.compare_digest(user, self.user)

    def rate_limited(self, ip):
        now = time.time()
        with self.lock:
            arr = [t for t in self.fails.get(ip, []) if now - t < 300]
            self.fails[ip] = arr
            return len(arr) >= 5

    def note_fail(self, ip):
        with self.lock:
            self.fails.setdefault(ip, []).append(time.time())

    def new_session(self):
        tok = secrets.token_urlsafe(32)
        with self.lock:
            self.sessions[tok] = time.time() + 12 * 3600
        return tok

    def valid_session(self, tok):
        with self.lock:
            exp = self.sessions.get(tok or "")
            if exp and exp > time.time():
                return True
            self.sessions.pop(tok or "", None)
        return False

    # --- CLI
    def cli(self, *args, timeout=240):
        with self.cli_lock:
            r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout,
                               env=dict(os.environ, TERM="dumb"))
        clean = re.sub(r"\x1b\[[0-9;]*m", "", (r.stdout + "\n" + r.stderr)).strip()
        return r.returncode, r.stdout.strip(), clean

    # --- invites
    def load_invites(self):
        try:
            with open(INVITES) as f:
                inv = json.load(f)
        except (OSError, ValueError):
            inv = {}
        now = time.time()
        return {k: v for k, v in inv.items() if v.get("expires", 0) > now}

    def save_invites(self, inv):
        tmp = INVITES + ".tmp"
        with open(tmp, "w") as f:
            json.dump(inv, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, INVITES)

    def invite_code(self, token, item=None):
        g = load_global()
        if g["role"] == "foreign":
            # Master on Foreign: the code is run on an Iran node and carries the port list for it.
            ports = (item or {}).get("ports", "all")
            return "SGR-" + b64e("|".join(["r", g["public_ip"], str(self.port), token, self.fp, ports]))
        return "SGI-" + b64e("|".join(["i", g["public_ip"], str(self.port), token, self.fp]))

    # --- sampler
    def sampler(self):
        prev = {}
        while True:
            try:
                tunnels = load_tunnels()
                now = time.time()
                for t in tunnels:
                    s = self.samples.setdefault(t["id"], {"rtt": deque(maxlen=60), "rx_rate": deque(maxlen=60),
                                                          "tx_rate": deque(maxlen=60), "last_rtt": None, "loss": deque(maxlen=20)})
                    base = f"/sys/class/net/{t['iface']}/statistics/"
                    rx, tx = read_int(base + "rx_bytes"), read_int(base + "tx_bytes")
                    s["rx"], s["tx"] = rx, tx
                    up = rx is not None
                    if up and t["id"] in prev:
                        prx, ptx, pt = prev[t["id"]]
                        dt = max(now - pt, 0.1)
                        s["rx_rate"].append(max(rx - prx, 0) * 8 / dt)
                        s["tx_rate"].append(max(tx - ptx, 0) * 8 / dt)
                    if up:
                        prev[t["id"]] = (rx, tx, now)
                        p = ping_stats(t["peer_tun"], count=1, interval=0.2, iface=t["iface"], timeout=1)
                        s["last_rtt"] = p["avg"]
                        s["rtt"].append(p["avg"])
                        s["loss"].append(0 if p["avg"] is not None else 1)
                    else:
                        prev.pop(t["id"], None)
                        s["last_rtt"] = None
                for tid in list(self.samples):
                    if tid not in {t["id"] for t in tunnels}:
                        self.samples.pop(tid, None)
                self.server_info = self.collect_server()
                if load_global()["role"] == "foreign":
                    self._tick = getattr(self, "_tick", 0) + 1
                    if self._tick % 10 == 1:
                        for t in tunnels:
                            if t["agent_token"] and self.samples.get(t["id"], {}).get("last_rtt") is not None:
                                try:
                                    r = agent_call(t, "status", timeout=5)
                                    self.remote[t["id"]] = {"hostname": r.get("hostname"), "version": r.get("version"), "ports": r.get("ports")}
                                except Exception:
                                    pass
            except Exception as e:  # keep sampling no matter what
                print("sampler:", e, file=sys.stderr)
            time.sleep(3)

    def collect_server(self):
        info = {"hostname": socket.gethostname(), "version": HELPER_VERSION}
        try:
            with open("/proc/uptime") as f:
                info["uptime"] = int(float(f.read().split()[0]))
            with open("/proc/loadavg") as f:
                info["load"] = float(f.read().split()[0])
            mem = {}
            with open("/proc/meminfo") as f:
                for line in f:
                    k, v = line.split(":", 1)
                    mem[k] = int(v.split()[0])
            info["mem_total"] = mem.get("MemTotal", 0) * 1024
            info["mem_used"] = (mem.get("MemTotal", 0) - mem.get("MemAvailable", 0)) * 1024
        except (OSError, ValueError):
            pass
        info["cpus"] = os.cpu_count() or 1
        r = subprocess.run(["systemctl", "is-active", "sutaw-gre.service"], capture_output=True, text=True)
        info["service"] = r.stdout.strip() or "unknown"
        return info

    def state(self):
        g = load_global()
        out = []
        for t in load_tunnels():
            s = self.samples.get(t["id"], {})
            st_file = os.path.join(STATE, "tunnels", str(t["id"]))
            try:
                with open(st_file) as f:
                    rt = f.read().split()[0]
            except (OSError, IndexError):
                rt = "down"
            if not t["enabled"]:
                status = "disabled"
            elif rt == "up" and s.get("rx") is not None:
                status = "online" if s.get("last_rtt") is not None else "no-reply"
            else:
                status = "down"
            loss = s.get("loss") or []
            out.append(dict(t, status=status, rtt=s.get("last_rtt"),
                            rtt_hist=list(s.get("rtt", [])), rx_hist=list(s.get("rx_rate", [])),
                            tx_hist=list(s.get("tx_rate", [])), rx=s.get("rx"), tx=s.get("tx"),
                            loss=(100.0 * sum(loss) / len(loss)) if loss else None,
                            join=self.join_command_for(t, g) if g["role"] == "iran" else None,
                            managed=bool(t["agent_token"]), agent_token=None,
                            remote=self.remote.get(t["id"])))
        inv = [{"token": k[:8], "name": v.get("name", ""), "ports": v.get("ports", "all"),
                "expires": v.get("expires"), "command": self.join_command(self.invite_code(k, v))}
               for k, v in sorted(self.load_invites().items(), key=lambda kv: kv[1].get("created", 0))]
        return {"server": dict(self.server_info, public_ip=g["public_ip"], role=g["role"],
                               ssh_port=g["ssh_port"], panel_port=self.port),
                "tunnels": out, "invites": inv, "now": int(time.time())}

    @staticmethod
    def join_command(code):
        return f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh join {code}"

    def join_command_for(self, t, g):
        raw = "|".join(["j", g["public_ip"], t["peer"], t["local_tun"], t["peer_tun"], t["ports"], "auto"])
        return self.join_command("SGJ-" + b64e(raw))

    def start_test_auto(self, t):
        """Master on Foreign: start the test server on the Iran node through its agent, then run the client here."""
        os.makedirs(os.path.join(STATE, "tests"), exist_ok=True)
        status = os.path.join(STATE, "tests", f"{t['id']}.json")

        def write(**kw):
            kw.update(tunnel=t["id"], updated=int(time.time()), auto=True)
            tmp = status + ".tmp"
            with open(tmp, "w") as f:
                json.dump(kw, f)
            os.replace(tmp, status)

        def run():
            try:
                code = agent_call(t, "test_start", timeout=20)["code"]
                write(state="running")
                r = subprocess.run([sys.executable, "-I", os.path.abspath(__file__), "testclient", code, "--json"],
                                   capture_output=True, text=True, timeout=240)
                lines = [l for l in r.stdout.splitlines() if l.startswith("{")]
                if not lines:
                    raise RuntimeError(r.stderr.strip() or "test client failed")
                write(state="done", result=json.loads(lines[-1]))
            except Exception as e:  # report any failure in the UI
                write(state="error", error=f"Iran node did not respond: {e}")
        write(state="running")
        threading.Thread(target=run, daemon=True).start()
        return {"state": "running", "auto": True}

    def start_test(self, tid):
        t = get_tunnel(tid)
        if load_global()["role"] == "foreign":
            if not t or not t["agent_token"]:
                return {"state": "error", "error": "this tunnel was joined from an Iran panel; run the test from the Iran side"}
            return self.start_test_auto(t)
        os.makedirs(os.path.join(STATE, "tests"), exist_ok=True)
        status = os.path.join(STATE, "tests", f"{tid}.json")
        pidf = status + ".pid"
        try:
            with open(pidf) as f:
                os.kill(int(f.read()), signal.SIGTERM)
            time.sleep(0.3)
        except (OSError, ValueError):
            pass
        try:
            os.unlink(status)
        except OSError:
            pass
        p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testserver", str(tid),
                              "--status", status, "--quiet", "--timeout", "900"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        with open(pidf, "w") as f:
            f.write(str(p.pid))
        for _ in range(50):
            if os.path.exists(status):
                return self.test_status(tid)
            if p.poll() is not None:
                err = re.sub(r"\x1b\[[0-9;]*m", "", p.stderr.read().decode(errors="replace")).strip()
                return {"state": "error", "error": err or "test server failed"}
            time.sleep(0.1)
        return {"state": "error", "error": "test server did not start"}

    def test_status(self, tid):
        try:
            with open(os.path.join(STATE, "tests", f"{tid}.json")) as f:
                d = json.load(f)
        except (OSError, ValueError):
            return {"state": "none"}
        if d.get("code"):
            d["command"] = f"sudo bash sutaw-gre.sh test {d['code']}"
        return d


def run_panel():
    panel = Panel()

    class Handler(BaseHTTPRequestHandler):
        server_version = "SUTAW"
        sys_version = ""
        timeout = 30

        def log_message(self, fmt, *args):
            pass

        def send_json(self, code, obj, extra=None):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.common_headers()
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def common_headers(self):
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Strict-Transport-Security", "max-age=31536000")
            self.send_header("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self'; "
                             "script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")

        def send_static(self, body, ctype):
            data = body.encode()
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "no-cache")
            self.common_headers()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n > 65536:
                raise ValueError("too large")
            raw = self.rfile.read(n) if n else b"{}"
            obj = json.loads(raw.decode() or "{}")
            if not isinstance(obj, dict):
                raise ValueError("bad body")
            return obj

        def session(self):
            for part in (self.headers.get("Cookie") or "").split(";"):
                k, _, v = part.strip().partition("=")
                if k == "sutaw_s":
                    return v
            return None

        def authed(self, mutating=False):
            if not panel.valid_session(self.session()):
                self.send_json(401, {"ok": False, "error": "auth"})
                return False
            if mutating and self.headers.get("X-SUTAW") != "1":
                self.send_json(403, {"ok": False, "error": "csrf"})
                return False
            return True

        def route(self):
            path = self.path.split("?", 1)[0]
            if not path.startswith(panel.base):
                return None
            return "/" + path[len(panel.base):]

        def do_GET(self):
            r = self.route()
            if r is None:
                if self.path.split("?")[0] == panel.base.rstrip("/"):
                    self.send_response(301)
                    self.send_header("Location", panel.base)
                    self.end_headers()
                    return
                return self.send_error(404)
            if r == "/":
                return self.send_static(INDEX_HTML, "text/html; charset=utf-8")
            if r == "/app.js":
                return self.send_static(APP_JS, "application/javascript; charset=utf-8")
            if r == "/app.css":
                return self.send_static(APP_CSS, "text/css; charset=utf-8")
            if r == "/api/session":
                return self.send_json(200, {"ok": panel.valid_session(self.session())})
            if not self.authed():
                return
            if r == "/api/state":
                return self.send_json(200, panel.state())
            m = re.fullmatch(r"/api/tunnels/(\d+)/test", r)
            if m:
                return self.send_json(200, panel.test_status(int(m.group(1))))
            self.send_error(404)

        def do_POST(self):
            ip = self.client_address[0]
            path = self.path.split("?", 1)[0]
            try:
                if path == "/api/redeem":
                    return self.redeem(ip)
                if path == "/api/redeem-node":
                    return self.redeem_node(ip)
                r = self.route()
                if r is None:
                    return self.send_error(404)
                if r == "/api/login":
                    if panel.rate_limited(ip):
                        return self.send_json(429, {"ok": False, "error": "too many attempts, wait 5 minutes"})
                    b = self.body()
                    if panel.check_password(str(b.get("user", "")), str(b.get("password", ""))):
                        tok = panel.new_session()
                        return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s={tok}; Path={panel.base}; HttpOnly; Secure; SameSite=Strict; Max-Age=43200"})
                    panel.note_fail(ip)
                    return self.send_json(403, {"ok": False, "error": "wrong username or password"})
                if not self.authed(mutating=True):
                    return
                if r == "/api/logout":
                    with panel.lock:
                        panel.sessions.pop(self.session() or "", None)
                    return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s=; Path={panel.base}; Max-Age=0"})
                b = self.body()
                if r == "/api/tunnels":
                    peer, ports, name = str(b.get("peer", "")).strip(), str(b.get("ports", "all")).strip() or "all", str(b.get("name", "")).strip()
                    if not valid_ip(peer):
                        return self.send_json(400, {"ok": False, "error": "invalid foreign IP"})
                    rc, out, msg = panel.cli("tunnel-add", "--peer", peer, "--ports", ports, "--name", name, "--code-only")
                    if rc != 0:
                        return self.send_json(400, {"ok": False, "error": last_error(msg)})
                    code = out.splitlines()[-1].strip()
                    return self.send_json(200, {"ok": True, "command": Panel.join_command(code)})
                if r == "/api/invites":
                    ports, name = str(b.get("ports", "all")).strip() or "all", str(b.get("name", "")).strip()
                    if not re.fullmatch(r"all|[0-9:,\- ]{1,600}", ports, re.I) or len(name) > 40 or re.search(r"['\"\\$`|;<>&\x00-\x1f]", name):
                        return self.send_json(400, {"ok": False, "error": "invalid ports or name"})
                    inv = panel.load_invites()
                    tok = secrets.token_hex(16)
                    inv[tok] = {"ports": ports, "name": name, "created": time.time(), "expires": time.time() + 86400}
                    panel.save_invites(inv)
                    return self.send_json(200, {"ok": True, "command": Panel.join_command(panel.invite_code(tok, inv[tok]))})
                m = re.fullmatch(r"/api/tunnels/(\d+)/test", r)
                if m:
                    tid = int(m.group(1))
                    if not get_tunnel(tid):
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    return self.send_json(200, panel.start_test(tid))
                m = re.fullmatch(r"/api/tunnels/(\d+)/ports", r)
                if m:
                    t = get_tunnel(int(m.group(1)))
                    ports = re.sub(r"[,\s]+", " ", str(b.get("ports", "")).strip()) or "all"
                    if not t:
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    if load_global()["role"] == "foreign":
                        if not t["agent_token"]:
                            return self.send_json(400, {"ok": False, "error": "ports of this tunnel are set on the Iran panel"})
                        try:
                            agent_call(t, "set_ports", ports=ports)
                        except Exception as e:
                            return self.send_json(400, {"ok": False, "error": str(e)})
                    rc, _, msg = panel.cli("tunnel-set-ports", str(t["id"]), ports)
                    return self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})
                if r == "/api/service/restart":
                    rc, _, msg = panel.cli("restart")
                    return self.send_json(200 if rc == 0 else 500, {"ok": rc == 0, "error": last_error(msg)})
                self.send_error(404)
            except (ValueError, KeyError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

        def do_DELETE(self):
            r = self.route()
            if r is None:
                return self.send_error(404)
            if not self.authed(mutating=True):
                return
            m = re.fullmatch(r"/api/tunnels/(\d+)", r)
            if m:
                t = get_tunnel(int(m.group(1)))
                if t and t["agent_token"] and load_global()["role"] == "foreign":
                    try:
                        agent_call(t, "remove", timeout=10)
                    except Exception:
                        pass  # node offline: remove locally anyway
                rc, _, msg = panel.cli("tunnel-del", m.group(1), "--yes")
                return self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})
            m = re.fullmatch(r"/api/invites/([0-9a-f]{8})", r)
            if m:
                inv = panel.load_invites()
                inv = {k: v for k, v in inv.items() if not k.startswith(m.group(1))}
                panel.save_invites(inv)
                return self.send_json(200, {"ok": True})
            self.send_error(404)

        def redeem(self, ip):
            if panel.rate_limited(ip):
                return self.send_json(429, {"ok": False, "error": "too many attempts"})
            b = self.body()
            tok, claimed = str(b.get("token", "")), str(b.get("ip", ""))
            inv = panel.load_invites()
            if tok not in inv:
                panel.note_fail(ip)
                return self.send_json(403, {"ok": False, "error": "invalid or expired invite code"})
            if claimed != ip or not valid_ip(ip):
                return self.send_json(400, {"ok": False, "error": f"source address {ip} does not match {claimed} (NAT is not supported)"})
            item = inv.pop(tok)
            panel.save_invites(inv)
            args = ["tunnel-add", "--peer", ip, "--ports", item.get("ports", "all"), "--code-only"]
            if item.get("name"):
                args += ["--name", item["name"]]
            rc, out, msg = panel.cli(*args)
            if rc != 0:
                inv = panel.load_invites()
                inv[tok] = item
                panel.save_invites(inv)
                return self.send_json(400, {"ok": False, "error": last_error(msg)})
            return self.send_json(200, {"ok": True, "code": out.splitlines()[-1].strip()})

    def _redeem_node(self, ip):
        if panel.rate_limited(ip):
            return self.send_json(429, {"ok": False, "error": "too many attempts"})
        if load_global()["role"] != "foreign":
            return self.send_json(400, {"ok": False, "error": "this panel is not a Foreign master"})
        b = self.body()
        tok, claimed = str(b.get("token", "")), str(b.get("ip", ""))
        used = {str(x) for x in (b.get("used") or []) if isinstance(x, str)}
        inv = panel.load_invites()
        if tok not in inv:
            panel.note_fail(ip)
            return self.send_json(403, {"ok": False, "error": "invalid or expired invite code"})
        if claimed != ip or not valid_ip(ip):
            return self.send_json(400, {"ok": False, "error": f"source address {ip} does not match {claimed} (NAT is not supported)"})
        mine = {t["local_tun"].rsplit(".", 1)[0] for t in load_tunnels() if t["peer"] != ip}
        existing = next((t for t in load_tunnels() if t["peer"] == ip), None)
        if existing and existing["local_tun"].rsplit(".", 1)[0] not in used:
            net = existing["local_tun"].rsplit(".", 1)[0]
        else:
            net = next((f"{MOTHER_NET}.{x}" for x in range(1, 255) if f"{MOTHER_NET}.{x}" not in mine | used), None)
        if not net:
            return self.send_json(400, {"ok": False, "error": "no free tunnel subnet"})
        item = inv.pop(tok)
        panel.save_invites(inv)
        agent_token = secrets.token_hex(32)
        name = item.get("name") or ""
        args = ["tunnel-add-managed", "--peer", ip, "--local-tun", net + ".2", "--peer-tun", net + ".1",
                "--ports", item.get("ports", "all"), "--name", name or f"iran-{ip.rsplit('.', 1)[1]}", "--agent-token", agent_token]
        rc, _, msg = panel.cli(*args)
        if rc != 0:
            inv = panel.load_invites()
            inv[tok] = item
            panel.save_invites(inv)
            return self.send_json(400, {"ok": False, "error": last_error(msg)})
        return self.send_json(200, {"ok": True, "itun": net + ".1", "ftun": net + ".2", "agent_token": agent_token,
                                    "name": name or "master"})
    Handler.redeem_node = _redeem_node

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True
        request_queue_size = 64

        def finish_request(self, request, client_address):
            request.settimeout(15)
            try:
                tls = ctx.wrap_socket(request, server_side=True)
            except (OSError, ssl.SSLError):
                return
            try:
                self.RequestHandlerClass(tls, client_address, self)
            finally:
                try:
                    tls.close()
                except OSError:
                    pass

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(panel.cert, os.path.join(CONF_DIR, "panel.key"))
    threading.Thread(target=panel.sampler, daemon=True).start()
    srv = Server(("0.0.0.0", panel.port), Handler)
    print(f"SUTAW-Gre panel listening on :{panel.port}{panel.base}", flush=True)
    srv.serve_forever()


def last_error(msg):
    lines = [l for l in msg.splitlines() if l.strip()]
    errs = [l[3:].strip() for l in lines if l.startswith("[x]") or l.startswith("[!]")]
    # The last line is often a generic "... rejected." summary; the line before it says why.
    specific = [e for e in errs if not re.fullmatch(r"\w+ rejected\.", e)]
    if specific:
        return specific[-1]
    if errs:
        return errs[-1]
    return lines[-1] if lines else ""


INDEX_HTML = r"""<!DOCTYPE html>
<html lang="fa" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>SUTAW-Gre | پنل مدیریت تانل</title>
<link rel="stylesheet" href="app.css">
</head>
<body>
<div class="bg-grid"></div>
<div class="bg-glow"></div>

<section id="login" class="login hidden">
  <form id="login-form" class="login-card" autocomplete="on">
    <div class="brand brand-lg">
      <svg class="logo" viewBox="0 0 48 48" aria-hidden="true"><defs><linearGradient id="lg1" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#818cf8"/><stop offset="1" stop-color="#22d3ee"/></linearGradient></defs><rect x="2" y="2" width="44" height="44" rx="13" fill="url(#lg1)"/><path d="M13 30c0-6 5-8 11-8s11-2 11-8" stroke="#0b1020" stroke-width="3.4" fill="none" stroke-linecap="round"/><circle cx="13" cy="30" r="4" fill="#0b1020"/><circle cx="35" cy="14" r="4" fill="#0b1020"/></svg>
      <div><div class="brand-name">SUTAW<span>-Gre</span></div><div class="brand-sub">مدیریت تانل‌های GRE</div></div>
    </div>
    <label class="field"><span>نام کاربری</span><input id="lu" name="username" autocomplete="username" dir="ltr" required value="admin"></label>
    <label class="field"><span>رمز عبور</span><input id="lp" name="password" type="password" autocomplete="current-password" dir="ltr" required></label>
    <div id="login-err" class="form-err"></div>
    <button class="btn btn-primary btn-block" type="submit" id="login-btn">ورود به پنل</button>
    <p class="muted small center">ارتباط با پنل رمزنگاری‌شده (TLS) است.</p>
  </form>
</section>

<div id="app" class="hidden">
  <header class="topbar">
    <div class="brand">
      <svg class="logo" viewBox="0 0 48 48" aria-hidden="true"><defs><linearGradient id="lg2" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#818cf8"/><stop offset="1" stop-color="#22d3ee"/></linearGradient></defs><rect x="2" y="2" width="44" height="44" rx="13" fill="url(#lg2)"/><path d="M13 30c0-6 5-8 11-8s11-2 11-8" stroke="#0b1020" stroke-width="3.4" fill="none" stroke-linecap="round"/><circle cx="13" cy="30" r="4" fill="#0b1020"/><circle cx="35" cy="14" r="4" fill="#0b1020"/></svg>
      <div><div class="brand-name">SUTAW<span>-Gre</span></div><div class="brand-sub" id="hdr-sub">سرور ایران</div></div>
    </div>
    <div class="topbar-right">
      <span class="pill" id="svc-pill"><i class="dot"></i><span id="svc-text">...</span></span>
      <button class="btn btn-ghost btn-sm" id="restart-btn" title="راه‌اندازی مجدد سرویس">
        <svg viewBox="0 0 24 24" class="ic"><path d="M20 12a8 8 0 1 1-2.34-5.66M20 4v5h-5" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>
        <span class="hide-sm">ری‌استارت</span></button>
      <button class="btn btn-ghost btn-sm" id="logout-btn">
        <svg viewBox="0 0 24 24" class="ic"><path d="M15 17l5-5-5-5M20 12H9M12 21H5a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h7" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>
        <span class="hide-sm">خروج</span></button>
    </div>
  </header>

  <main class="container">
    <section class="stats">
      <div class="stat">
        <div class="stat-label">تانل‌های آنلاین</div>
        <div class="stat-value"><bdi id="st-online">0</bdi><small> / <bdi id="st-total">0</bdi></small></div>
        <div class="stat-foot" id="st-online-foot">—</div>
      </div>
      <div class="stat">
        <div class="stat-label">میانگین تاخیر</div>
        <div class="stat-value"><bdi id="st-rtt">—</bdi><small> ms</small></div>
        <div class="stat-foot">پینگ داخل تانل‌ها</div>
      </div>
      <div class="stat">
        <div class="stat-label">ترافیک لحظه‌ای</div>
        <div class="stat-value stat-traffic"><span class="down">↓ <bdi id="st-rx">0</bdi></span><span class="up">↑ <bdi id="st-tx">0</bdi></span></div>
        <div class="stat-foot">مجموع همه تانل‌ها</div>
      </div>
      <div class="stat">
        <div class="stat-label">سرور</div>
        <div class="stat-value stat-ip"><bdi id="st-ip">—</bdi></div>
        <div class="stat-foot"><span id="st-load">—</span> · <span id="st-mem">—</span> · <span id="st-up">—</span></div>
      </div>
    </section>

    <section class="section-head">
      <div>
        <h2 id="sec-title">نودها و تانل‌ها</h2>
        <p class="muted" id="sec-help">این پنل مستر است. هر سروری که با کد وصل شود یک نود است و پورت‌های انتخاب‌شده از IP ایران به سرور خارج می‌روند.</p>
      </div>
      <button class="btn btn-primary" id="add-btn">
        <svg viewBox="0 0 24 24" class="ic"><path d="M12 5v14M5 12h14" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/></svg>
        <span id="add-btn-text">افزودن سرور خارج</span></button>
    </section>

    <section id="invites" class="invites"></section>
    <section id="tunnels" class="grid"></section>
    <div id="empty" class="empty hidden">
      <div class="empty-icon">
        <svg viewBox="0 0 64 64"><circle cx="16" cy="40" r="7" fill="none" stroke="currentColor" stroke-width="3"/><circle cx="48" cy="24" r="7" fill="none" stroke="currentColor" stroke-width="3"/><path d="M22 37c8-4 12-8 20-10" stroke="currentColor" stroke-width="3" stroke-dasharray="4 5" fill="none"/></svg>
      </div>
      <h3>هنوز نودی وصل نشده</h3>
      <p class="muted">با دکمه + یک کد اتصال بسازید و دستورش را روی سرور دیگر اجرا کنید.</p>
      <button class="btn btn-primary" id="empty-add">+ افزودن اولین نود</button>
    </div>
  </main>
  <button class="fab" id="fab" aria-label="افزودن سرور خارج"><svg viewBox="0 0 24 24"><path d="M12 5v14M5 12h14" stroke="currentColor" stroke-width="2.6" stroke-linecap="round"/></svg></button>
  <footer class="footer muted small">SUTAW-Gre <bdi id="ver"></bdi> · <a href="https://github.com/mdjes/SUTAW-Gre" target="_blank" rel="noopener noreferrer">GitHub</a></footer>
</div>

<!-- Add modal -->
<div class="modal hidden" id="add-modal" role="dialog" aria-modal="true" aria-labelledby="add-title">
  <div class="modal-card">
    <div class="modal-head">
      <h3 id="add-title">افزودن نود</h3>
      <button class="icon-btn" data-close aria-label="بستن">✕</button>
    </div>
    <div id="add-form-wrap">
      <div class="tabs" role="tablist">
        <button class="tab active" data-tab="invite" role="tab">کد اتصال (خودکار)</button>
        <button class="tab" data-tab="ip" role="tab" id="tab-ip">با آی‌پی سرور خارج</button>
      </div>
      <p class="muted small tab-help" id="tab-help-invite">یک دستور می‌گیرید؛ روی سرور خارج اجرا کنید. سرور خارج خودش آی‌پی‌اش را اعلام می‌کند و تانل ساخته می‌شود. اعتبار کد: ۲۴ ساعت، یک‌بار مصرف.</p>
      <p class="muted small tab-help hidden" id="tab-help-ip">تانل همین الان روی ایران ساخته می‌شود؛ دستور را روی سرور خارج اجرا کنید تا طرف دیگر هم وصل شود.</p>
      <form id="add-form">
        <label class="field ip-only hidden"><span>آی‌پی سرور خارج</span><input id="f-peer" dir="ltr" placeholder="1.2.3.4" inputmode="decimal"></label>
        <label class="field"><span>نام (اختیاری)</span><input id="f-name" maxlength="40" placeholder="مثلاً آلمان ۱"></label>
        <div class="field">
          <span>پورت‌ها</span>
          <div class="seg">
            <button type="button" class="seg-btn active" data-pmode="list">پورت‌های مشخص</button>
            <button type="button" class="seg-btn" data-pmode="all">همه پورت‌ها</button>
          </div>
          <input id="f-ports" dir="ltr" placeholder="2050  2080:443  3000-3100">
          <div class="hint">با فاصله یا کاما جدا کنید. <code dir="ltr">2050</code> = همان پورت، <code dir="ltr">2080:443</code> = پورت ۲۰۸۰ ایران به ۴۴۳ خارج، <code dir="ltr">3000-3100</code> = بازه.</div>
          <div class="hint hidden" id="all-hint">همه پورت‌های TCP/UDP ایران (به جز SSH، پنل و پورت‌های استثنا) به این سرور می‌رود. فقط یک تانل می‌تواند این حالت را داشته باشد.</div>
        </div>
        <div id="add-err" class="form-err"></div>
        <div class="modal-actions">
          <button type="button" class="btn btn-ghost" data-close>انصراف</button>
          <button type="submit" class="btn btn-primary" id="add-submit">ساخت کد اتصال</button>
        </div>
      </form>
    </div>
    <div id="add-result" class="hidden">
      <div class="success-mark"><svg viewBox="0 0 24 24"><path d="M5 12.5l4.5 4.5L19 7.5" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/></svg></div>
      <p class="center">این دستور را روی <b id="add-target">سرور خارج</b> (با دسترسی root) اجرا کنید:</p>
      <div class="code-box"><code id="add-cmd" dir="ltr"></code><button class="btn btn-sm btn-primary copy" data-copy="add-cmd">کپی</button></div>
      <p class="muted small center" id="add-note"></p>
      <div class="modal-actions"><button class="btn btn-ghost" data-close>بستن</button></div>
    </div>
  </div>
</div>

<!-- Test modal -->
<div class="modal hidden" id="test-modal" role="dialog" aria-modal="true" aria-labelledby="test-title">
  <div class="modal-card modal-wide">
    <div class="modal-head">
      <h3 id="test-title">تست لحظه‌ای تانل</h3>
      <button class="icon-btn" data-close aria-label="بستن">✕</button>
    </div>
    <div id="test-wait">
      <ol class="steps" id="test-steps">
        <li>سرویس تست روی سرور ایران آماده است.</li>
        <li>این دستور را روی سرور خارج اجرا کنید (یا از منوی اسکریپت گزینه «Live tunnel test» را بزنید و کد را بدهید):</li>
      </ol>
      <div class="code-box" id="test-cmdbox"><code id="test-cmd" dir="ltr"></code><button class="btn btn-sm btn-primary copy" data-copy="test-cmd">کپی</button></div>
      <div class="waiting"><span class="spinner"></span><span id="test-state">در انتظار اجرای تست روی سرور خارج...</span></div>
    </div>
    <div id="test-result" class="hidden">
      <div class="verdict" id="verdict"></div>
      <div class="metrics" id="metrics"></div>
      <ul class="checks" id="checks"></ul>
      <div class="modal-actions"><button class="btn btn-ghost" id="test-again">تست دوباره</button><button class="btn btn-primary" data-close>بستن</button></div>
    </div>
  </div>
</div>

<!-- Code modal -->
<div class="modal hidden" id="code-modal" role="dialog" aria-modal="true" aria-labelledby="code-title">
  <div class="modal-card">
    <div class="modal-head"><h3 id="code-title">دستور اتصال سرور خارج</h3><button class="icon-btn" data-close aria-label="بستن">✕</button></div>
    <p>روی سرور خارج <bdi id="code-peer" class="mono"></bdi> اجرا کنید:</p>
    <div class="code-box"><code id="code-cmd" dir="ltr"></code><button class="btn btn-sm btn-primary copy" data-copy="code-cmd">کپی</button></div>
    <p class="muted small">اجرای دوباره این دستور روی همان سرور امن است و تنظیمات را به‌روز می‌کند.</p>
    <div class="modal-actions"><button class="btn btn-ghost" data-close>بستن</button></div>
  </div>
</div>

<!-- Ports modal -->
<div class="modal hidden" id="ports-modal" role="dialog" aria-modal="true" aria-labelledby="ports-title">
  <div class="modal-card modal-sm">
    <div class="modal-head"><h3 id="ports-title">ویرایش پورت‌ها</h3><button class="icon-btn" data-close aria-label="بستن">✕</button></div>
    <form id="ports-form">
      <label class="field"><span>پورت‌ها</span><input id="p-ports" dir="ltr" placeholder="2050  2080:443  3000-3100  یا all"></label>
      <div class="hint">با ذخیره، تانل‌های سرور ایران چند لحظه دوباره راه‌اندازی می‌شوند.</div>
      <div id="ports-err" class="form-err"></div>
      <div class="modal-actions"><button type="button" class="btn btn-ghost" data-close>انصراف</button><button type="submit" class="btn btn-primary" id="ports-save">ذخیره</button></div>
    </form>
  </div>
</div>

<!-- Confirm modal -->
<div class="modal hidden" id="confirm-modal" role="dialog" aria-modal="true" aria-labelledby="confirm-title">
  <div class="modal-card modal-sm">
    <div class="modal-head"><h3 id="confirm-title">حذف تانل</h3><button class="icon-btn" data-close aria-label="بستن">✕</button></div>
    <p id="confirm-text"></p>
    <div class="modal-actions"><button class="btn btn-ghost" data-close>انصراف</button><button class="btn btn-danger" id="confirm-ok">حذف</button></div>
  </div>
</div>

<div class="toasts" id="toasts" aria-live="polite"></div>
<script src="app.js"></script>
</body>
</html>
"""
APP_CSS = r""":root{
  --bg:#070a14;--bg2:#0c1122;--card:rgba(255,255,255,.035);--card2:rgba(255,255,255,.06);
  --line:rgba(255,255,255,.08);--line2:rgba(255,255,255,.14);
  --text:#e6e9f5;--muted:#8b93b0;--dim:#5d6585;
  --a1:#818cf8;--a2:#22d3ee;--grad:linear-gradient(135deg,#818cf8 0%,#22d3ee 100%);
  --ok:#22c55e;--bad:#f43f5e;--warn:#f59e0b;--off:#64748b;
  --r:18px;--r-sm:12px;
  --shadow:0 20px 60px -20px rgba(0,0,0,.6),0 0 0 1px var(--line);
  --font:"Vazirmatn","Vazir","IRANSans","Segoe UI",Tahoma,system-ui,sans-serif;
  --mono:"JetBrains Mono","SFMono-Regular",Menlo,Consolas,monospace;
}
*{box-sizing:border-box}
html,body{margin:0;min-height:100%}
body{background:var(--bg);color:var(--text);font-family:var(--font);font-size:15px;line-height:1.7;-webkit-font-smoothing:antialiased}
.bg-grid{position:fixed;inset:0;background-image:linear-gradient(var(--line) 1px,transparent 1px),linear-gradient(90deg,var(--line) 1px,transparent 1px);background-size:48px 48px;mask-image:radial-gradient(ellipse at 50% 0%,#000 0%,transparent 70%);opacity:.45;pointer-events:none;z-index:0}
.bg-glow{position:fixed;inset:-20% -10% auto -10%;height:70vh;background:radial-gradient(600px 300px at 75% 10%,rgba(129,140,248,.22),transparent 70%),radial-gradient(500px 260px at 20% 0%,rgba(34,211,238,.16),transparent 70%);pointer-events:none;z-index:0}
.hidden{display:none!important}
a{color:var(--a2);text-decoration:none}
bdi,.mono,code{font-family:var(--mono);direction:ltr;unicode-bidi:isolate}
code{font-size:.86em;background:rgba(255,255,255,.06);border:1px solid var(--line);border-radius:6px;padding:1px 6px}
.muted{color:var(--muted)}.small{font-size:13px}.center{text-align:center}
h2,h3{margin:0;font-weight:800;letter-spacing:-.01em}
h2{font-size:22px}h3{font-size:18px}

/* buttons */
.btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;border:0;border-radius:12px;padding:10px 18px;font:inherit;font-weight:700;color:var(--text);cursor:pointer;transition:transform .15s,box-shadow .2s,background .2s,opacity .2s;white-space:nowrap}
.btn:active{transform:translateY(1px)}
.btn:disabled{opacity:.55;cursor:progress}
.btn-primary{background:var(--grad);color:#0a0f1f;box-shadow:0 8px 28px -8px rgba(99,102,241,.7)}
.btn-primary:hover{box-shadow:0 10px 34px -6px rgba(34,211,238,.6)}
.btn-ghost{background:var(--card2);box-shadow:inset 0 0 0 1px var(--line)}
.btn-ghost:hover{background:rgba(255,255,255,.1)}
.btn-danger{background:linear-gradient(135deg,#fb7185,#e11d48);color:#fff}
.btn-sm{padding:7px 12px;font-size:13px;border-radius:10px}
.btn-block{width:100%;padding:13px}
.ic{width:18px;height:18px}
.icon-btn{background:transparent;border:0;color:var(--muted);font-size:18px;cursor:pointer;width:36px;height:36px;border-radius:10px}
.icon-btn:hover{background:var(--card2);color:var(--text)}

/* login */
.login{position:relative;z-index:1;min-height:100vh;display:grid;place-items:center;padding:24px}
.login-card{width:100%;max-width:400px;background:rgba(12,17,34,.75);backdrop-filter:blur(18px);border-radius:24px;padding:34px 30px;box-shadow:var(--shadow);display:flex;flex-direction:column;gap:16px;animation:rise .5s ease}
@keyframes rise{from{opacity:0;transform:translateY(12px)}to{opacity:1;transform:none}}

/* brand */
.brand{display:flex;align-items:center;gap:12px}
.brand-lg{justify-content:center;margin-bottom:10px}
.logo{width:40px;height:40px;filter:drop-shadow(0 6px 18px rgba(99,102,241,.45))}
.brand-lg .logo{width:52px;height:52px}
.brand-name{white-space:nowrap;font-family:var(--mono);font-weight:800;font-size:19px;direction:ltr;letter-spacing:.02em}
.brand-name span{background:var(--grad);-webkit-background-clip:text;background-clip:text;color:transparent}
.brand-sub{font-size:12px;color:var(--muted);margin-top:-4px}

/* fields */
.field{display:flex;flex-direction:column;gap:6px}
.field>span{font-size:13px;color:var(--muted);font-weight:600}
input{background:rgba(255,255,255,.04);border:1px solid var(--line2);color:var(--text);border-radius:12px;padding:11px 14px;font:inherit;outline:none;transition:border .2s,box-shadow .2s;width:100%}
input:focus{border-color:var(--a1);box-shadow:0 0 0 4px rgba(129,140,248,.18)}
input[dir=ltr]{font-family:var(--mono);text-align:left}
input:disabled{opacity:.4}
.hint{font-size:12.5px;color:var(--dim);line-height:1.9}
.form-err{color:var(--bad);font-size:13px;min-height:1px}

/* topbar */
.topbar{position:sticky;top:0;z-index:5;display:flex;justify-content:space-between;align-items:center;padding:14px 28px;background:rgba(7,10,20,.72);backdrop-filter:blur(14px);border-bottom:1px solid var(--line)}
.topbar-right{display:flex;gap:10px;align-items:center}
.pill{white-space:nowrap;display:inline-flex;align-items:center;gap:8px;padding:6px 12px;border-radius:999px;background:var(--card2);box-shadow:inset 0 0 0 1px var(--line);font-size:13px;font-weight:600}
.dot{width:8px;height:8px;border-radius:50%;background:var(--off);display:inline-block}
.pill.ok .dot,.dot.ok{background:var(--ok);box-shadow:0 0 0 4px rgba(34,197,94,.15),0 0 12px var(--ok);animation:pulse 2s infinite}
.pill.bad .dot,.dot.bad{background:var(--bad);box-shadow:0 0 0 4px rgba(244,63,94,.15)}
.dot.warn{background:var(--warn);box-shadow:0 0 0 4px rgba(245,158,11,.15)}
@keyframes pulse{0%,100%{box-shadow:0 0 0 4px rgba(34,197,94,.15),0 0 10px var(--ok)}50%{box-shadow:0 0 0 7px rgba(34,197,94,.05),0 0 16px var(--ok)}}

.container{position:relative;z-index:1;max-width:1240px;margin:0 auto;padding:28px}

/* stats */
.stats{display:grid;grid-template-columns:repeat(4,1fr);gap:16px}
.stat{background:var(--card);border-radius:var(--r);padding:18px 20px;box-shadow:inset 0 0 0 1px var(--line);position:relative;overflow:hidden}
.stat:before{content:"";position:absolute;inset:0 0 auto 0;height:2px;background:var(--grad);opacity:.6}
.stat-label{color:var(--muted);font-size:13px;font-weight:600}
.stat-value{font-size:28px;font-weight:800;margin-top:4px;line-height:1.3}
.stat-value small{font-size:14px;color:var(--muted);font-weight:600}
.stat-traffic{display:flex;gap:14px;font-size:18px;direction:ltr;justify-content:flex-end}
.stat-ip{font-size:20px}
.down{color:var(--a2)}.up{color:var(--a1)}
.stat-foot{color:var(--dim);font-size:12.5px;margin-top:4px}

.section-head{display:flex;justify-content:space-between;align-items:flex-end;gap:16px;margin:36px 0 18px}
.section-head p{margin:4px 0 0;font-size:13.5px}

/* tunnels */
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(360px,1fr));gap:18px}
.tcard{background:var(--card);border-radius:var(--r);box-shadow:inset 0 0 0 1px var(--line);padding:20px;display:flex;flex-direction:column;gap:14px;transition:transform .2s,box-shadow .2s;animation:rise .35s ease}
.tcard:hover{transform:translateY(-2px);box-shadow:inset 0 0 0 1px var(--line2),0 16px 40px -20px rgba(0,0,0,.6)}
.tcard-head{display:flex;justify-content:space-between;align-items:flex-start;gap:10px}
.tname{font-weight:800;font-size:17px;display:flex;align-items:center;gap:10px}
.tid{font-family:var(--mono);font-size:11px;color:var(--muted);background:var(--card2);padding:2px 8px;border-radius:999px;box-shadow:inset 0 0 0 1px var(--line)}
.tpeer{font-family:var(--mono);color:var(--muted);font-size:13px;direction:ltr;text-align:right}
.status{display:inline-flex;align-items:center;gap:7px;font-size:12.5px;font-weight:700;padding:4px 10px;border-radius:999px;background:var(--card2)}
.status.online{color:var(--ok)}.status.down,.status.no-reply{color:var(--bad)}.status.disabled{color:var(--off)}
.route{display:flex;align-items:center;gap:10px;font-family:var(--mono);font-size:12.5px;color:var(--muted);direction:ltr;background:rgba(0,0,0,.2);border-radius:12px;padding:10px 12px;box-shadow:inset 0 0 0 1px var(--line)}
.route .line{flex:1;height:2px;background:linear-gradient(90deg,var(--a1),var(--a2));border-radius:2px;position:relative;overflow:hidden;opacity:.5}
.tcard.online .route .line{opacity:1}
.tcard.online .route .line:after{content:"";position:absolute;inset:0;width:30%;background:linear-gradient(90deg,transparent,#fff,transparent);animation:flow 1.6s linear infinite}
@keyframes flow{from{transform:translateX(-100%)}to{transform:translateX(400%)}}
.node{display:flex;flex-direction:column;align-items:center;line-height:1.3}
.node b{color:var(--text);font-weight:700}
.node small{font-size:10.5px;color:var(--dim)}
.chips{display:flex;flex-wrap:wrap;gap:6px}
.chip{font-family:var(--mono);font-size:12px;padding:3px 10px;border-radius:999px;background:rgba(129,140,248,.12);color:#c7d2fe;box-shadow:inset 0 0 0 1px rgba(129,140,248,.25);direction:ltr}
.chip.all{background:rgba(34,211,238,.12);color:#a5f3fc;box-shadow:inset 0 0 0 1px rgba(34,211,238,.3)}
.tmetrics{display:grid;grid-template-columns:1.3fr 1fr 1fr;gap:10px;align-items:end}
.m-label{font-size:11.5px;color:var(--dim);font-weight:600}
.m-val{font-family:var(--mono);font-weight:700;font-size:16px;direction:ltr;text-align:right}
.m-val small{font-size:11px;color:var(--muted)}
.spark{width:100%;height:42px;display:block;margin-top:4px}
.tactions{display:flex;gap:8px;border-top:1px solid var(--line);padding-top:14px}
.tactions .btn{flex:1}
.tactions .btn-del{flex:0 0 auto;color:#fda4af}

/* invites */
.invites{display:flex;flex-direction:column;gap:12px;margin-bottom:18px}
.invite{border:1.5px dashed rgba(245,158,11,.45);background:rgba(245,158,11,.05);border-radius:var(--r);padding:14px 18px;display:flex;gap:16px;align-items:center;flex-wrap:wrap}
.invite .grow{flex:1;min-width:220px}
.invite .code-box{margin:6px 0 0}

/* empty */
.empty{text-align:center;padding:60px 20px;background:var(--card);border-radius:var(--r);box-shadow:inset 0 0 0 1px var(--line)}
.empty-icon{width:84px;height:84px;margin:0 auto 12px;color:var(--a1);opacity:.85}
.empty h3{margin-bottom:6px}

/* modal */
.modal{position:fixed;inset:0;z-index:20;background:rgba(3,5,12,.66);backdrop-filter:blur(6px);display:grid;place-items:center;padding:20px;animation:fade .2s ease}
@keyframes fade{from{opacity:0}to{opacity:1}}
.modal-card{width:100%;max-width:540px;max-height:92vh;overflow:auto;background:linear-gradient(180deg,#10162b,#0b1022);border-radius:22px;box-shadow:var(--shadow);padding:22px 24px;animation:rise .25s ease}
.modal-wide{max-width:720px}.modal-sm{max-width:420px}
.modal-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
.modal-actions{display:flex;justify-content:flex-start;gap:10px;margin-top:18px;flex-direction:row-reverse}
#add-form{display:flex;flex-direction:column;gap:14px}
.tabs{display:flex;gap:6px;background:rgba(0,0,0,.25);padding:5px;border-radius:14px;box-shadow:inset 0 0 0 1px var(--line)}
.tab{flex:1;background:transparent;border:0;color:var(--muted);font:inherit;font-weight:700;padding:9px;border-radius:10px;cursor:pointer}
.tab.active{background:var(--card2);color:var(--text);box-shadow:inset 0 0 0 1px var(--line2)}
.tab-help{margin:10px 2px 14px}
.seg{display:inline-flex;gap:4px;background:rgba(0,0,0,.25);padding:4px;border-radius:12px;width:max-content;box-shadow:inset 0 0 0 1px var(--line)}
.seg-btn{background:transparent;border:0;color:var(--muted);font:inherit;font-size:13px;font-weight:700;padding:6px 14px;border-radius:9px;cursor:pointer}
.seg-btn.active{background:var(--grad);color:#0a0f1f}
.code-box{display:flex;align-items:flex-start;gap:10px;background:#05070f;border-radius:14px;padding:12px 12px 12px 14px;box-shadow:inset 0 0 0 1px var(--line2);margin:12px 0;direction:ltr}
.code-box code{flex:1;background:transparent;border:0;padding:0;font-size:12.5px;word-break:break-all;line-height:1.7;color:#a5f3fc;user-select:all}
.success-mark{width:64px;height:64px;margin:4px auto 10px;border-radius:50%;background:rgba(34,197,94,.12);color:var(--ok);display:grid;place-items:center;box-shadow:0 0 0 8px rgba(34,197,94,.06)}
.success-mark svg{width:32px;height:32px}
.steps{margin:0 0 4px;padding-inline-start:20px;color:var(--muted)}
.waiting{display:flex;align-items:center;gap:12px;color:var(--muted);padding:12px 4px}
.spinner{width:20px;height:20px;border-radius:50%;border:2.5px solid var(--line2);border-top-color:var(--a2);animation:spin .8s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}

/* test result */
.verdict{display:flex;align-items:center;gap:14px;padding:16px 18px;border-radius:16px;font-weight:800;font-size:17px}
.verdict .vi{width:44px;height:44px;border-radius:50%;display:grid;place-items:center;font-size:22px;flex:0 0 auto}
.verdict small{display:block;font-weight:500;font-size:13px;color:var(--muted)}
.verdict.ok{background:rgba(34,197,94,.1);box-shadow:inset 0 0 0 1px rgba(34,197,94,.3)}.verdict.ok .vi{background:var(--ok);color:#03140a}
.verdict.warn{background:rgba(245,158,11,.1);box-shadow:inset 0 0 0 1px rgba(245,158,11,.3)}.verdict.warn .vi{background:var(--warn);color:#1a1002}
.verdict.fail{background:rgba(244,63,94,.1);box-shadow:inset 0 0 0 1px rgba(244,63,94,.3)}.verdict.fail .vi{background:var(--bad);color:#fff}
.metrics{display:grid;grid-template-columns:repeat(3,1fr);gap:10px;margin:14px 0}
.metric{background:var(--card);border-radius:14px;padding:12px 14px;box-shadow:inset 0 0 0 1px var(--line)}
.metric .m-val{font-size:20px}
.checks{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:6px}
.checks li{display:flex;gap:10px;align-items:flex-start;padding:9px 12px;border-radius:12px;background:var(--card)}
.checks .ci{width:22px;height:22px;border-radius:50%;display:grid;place-items:center;font-size:12px;font-weight:900;flex:0 0 auto;margin-top:2px}
.checks .ok .ci{background:rgba(34,197,94,.18);color:var(--ok)}
.checks .warn .ci{background:rgba(245,158,11,.18);color:var(--warn)}
.checks .fail .ci{background:rgba(244,63,94,.18);color:var(--bad)}
.checks .cn{font-weight:700}
.checks .cd{font-family:var(--mono);font-size:12px;color:var(--muted);direction:ltr;text-align:right;word-break:break-word}

/* fab, toasts, footer */
.fab{position:fixed;left:24px;bottom:24px;z-index:10;width:58px;height:58px;border-radius:18px;border:0;background:var(--grad);color:#0a0f1f;cursor:pointer;box-shadow:0 14px 40px -10px rgba(99,102,241,.8);display:none;place-items:center}
.fab svg{width:26px;height:26px}
.toasts{position:fixed;bottom:24px;right:24px;z-index:40;display:flex;flex-direction:column;gap:10px}
.toast{background:#121933;border-radius:14px;padding:12px 16px;box-shadow:var(--shadow);font-size:14px;min-width:240px;max-width:380px;border-inline-start:4px solid var(--a2);animation:rise .25s ease}
.toast.err{border-color:var(--bad)}.toast.ok{border-color:var(--ok)}
.footer{position:relative;z-index:1;text-align:center;padding:30px 0 40px}

@media (max-width:980px){.stats{grid-template-columns:repeat(2,1fr)}}
@media (max-width:640px){
  .container{padding:18px}.topbar{padding:12px 16px}.hide-sm{display:none}
  .topbar .brand-sub{display:none}.topbar .logo{width:34px;height:34px}.pill{padding:5px 10px;font-size:12px}
  .stat-traffic{font-size:14px;flex-direction:column;gap:0;align-items:flex-end}
  .stats{grid-template-columns:1fr 1fr;gap:10px}.stat{padding:14px}.stat-value{font-size:22px}
  .grid{grid-template-columns:1fr}.section-head #add-btn{display:none}.fab{display:grid}
  .metrics{grid-template-columns:repeat(2,1fr)}
}
"""
APP_JS = r"""(function () {
  "use strict";
  var $ = function (id) { return document.getElementById(id); };
  var role = "iran", portsTunnel = null;
  var state = null, pollTimer = null, testTimer = null, testTunnel = null, pendingDelete = null, addTab = "invite", portMode = "list";
  var fa = new Intl.NumberFormat("fa-IR");

  function api(method, path, body) {
    var opt = { method: method, headers: { "X-SUTAW": "1" }, credentials: "same-origin" };
    if (body !== undefined) { opt.headers["Content-Type"] = "application/json"; opt.body = JSON.stringify(body); }
    return fetch(path, opt).then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) {
        if (r.status === 401) { showLogin(); throw new Error("نشست منقضی شد؛ دوباره وارد شوید"); }
        if (!r.ok || j.ok === false) throw new Error(j.error || ("خطا " + r.status));
        return j;
      });
    });
  }
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }
  function svgEl(tag, attrs) {
    var e = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (var k in attrs) e.setAttribute(k, attrs[k]);
    return e;
  }
  function toast(msg, kind) {
    var t = el("div", "toast " + (kind || ""), msg);
    $("toasts").appendChild(t);
    setTimeout(function () { t.style.opacity = "0"; t.style.transition = "opacity .4s"; }, 3600);
    setTimeout(function () { t.remove(); }, 4100);
  }
  function rate(bps) {
    if (bps == null) return "—";
    if (bps >= 1e9) return (bps / 1e9).toFixed(2) + " Gb/s";
    if (bps >= 1e6) return (bps / 1e6).toFixed(1) + " Mb/s";
    if (bps >= 1e3) return (bps / 1e3).toFixed(0) + " Kb/s";
    return Math.round(bps) + " b/s";
  }
  function bytes(b) {
    if (b == null) return "—";
    var u = ["B", "KB", "MB", "GB", "TB"], i = 0;
    while (b >= 1024 && i < u.length - 1) { b /= 1024; i++; }
    return b.toFixed(i ? 1 : 0) + " " + u[i];
  }
  function dur(s) {
    if (s == null) return "—";
    var d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60);
    return d ? fa.format(d) + " روز" : h ? fa.format(h) + " ساعت" : fa.format(m) + " دقیقه";
  }
  function last(a) { return a && a.length ? a[a.length - 1] : null; }

  // ---------------- auth
  function showLogin() {
    stopPolling();
    $("app").classList.add("hidden");
    $("login").classList.remove("hidden");
    setTimeout(function () { $("lp").focus(); }, 50);
  }
  function showApp() {
    $("login").classList.add("hidden");
    $("app").classList.remove("hidden");
    refresh();
    stopPolling();
    pollTimer = setInterval(refresh, 3000);
  }
  function stopPolling() { if (pollTimer) clearInterval(pollTimer); pollTimer = null; }

  $("login-form").addEventListener("submit", function (e) {
    e.preventDefault();
    $("login-err").textContent = "";
    $("login-btn").disabled = true;
    fetch("api/login", { method: "POST", headers: { "Content-Type": "application/json" }, credentials: "same-origin",
      body: JSON.stringify({ user: $("lu").value, password: $("lp").value }) })
      .then(function (r) { return r.json().then(function (j) { return { r: r, j: j }; }); })
      .then(function (x) {
        if (!x.r.ok) throw new Error(x.r.status === 429 ? "تلاش‌های زیاد؛ ۵ دقیقه صبر کنید" : "نام کاربری یا رمز عبور اشتباه است");
        $("lp").value = "";
        showApp();
      })
      .catch(function (err) { $("login-err").textContent = err.message; })
      .then(function () { $("login-btn").disabled = false; });
  });
  $("logout-btn").addEventListener("click", function () {
    api("POST", "api/logout", {}).catch(function () {}).then(showLogin);
  });

  // ---------------- rendering
  function refresh() {
    api("GET", "api/state").then(function (s) { state = s; render(); }).catch(function (e) {
      if (!/نشست/.test(e.message)) $("svc-text").textContent = "قطع ارتباط با پنل";
    });
  }

  function applyRole(r) {
    if (r === role && document.body.dataset.role) return;
    role = r; document.body.dataset.role = r;
    var f = r === "foreign";
    $("add-btn-text").textContent = f ? "افزودن سرور ایران (نود)" : "افزودن سرور خارج (نود)";
    $("fab").setAttribute("aria-label", $("add-btn-text").textContent);
    $("tab-ip").classList.toggle("hidden", f);
    $("add-target").textContent = f ? "سرور ایران" : "سرور خارج";
    $("tab-help-invite").textContent = f
      ? "یک دستور می‌گیرید؛ روی سرور ایران اجرا کنید. سرور ایران به‌عنوان نود به این مستر وصل می‌شود و پورت‌های زیر روی آن فعال می‌شود. اعتبار: ۲۴ ساعت، یک‌بار مصرف."
      : "یک دستور می‌گیرید؛ روی سرور خارج اجرا کنید. سرور خارج خودش آی‌پی‌اش را اعلام می‌کند و تانل ساخته می‌شود. اعتبار: ۲۴ ساعت، یک‌بار مصرف.";
    $("sec-help").textContent = f
      ? "این سرور خارج مستر است. هر سرور ایران با کد اتصال نود می‌شود؛ پورت‌ها، تست و حذف از همین‌جا انجام می‌شود."
      : "این سرور ایران مستر است. هر سرور خارج با کد اتصال نود می‌شود و پورت‌های انتخاب‌شده از IP ایران به آن می‌روند.";
  }

  function render() {
    var s = state, srv = s.server || {};
    applyRole(srv.role || "iran");
    var online = s.tunnels.filter(function (t) { return t.status === "online"; });
    $("st-online").textContent = online.length;
    $("st-total").textContent = s.tunnels.length;
    var bad = s.tunnels.filter(function (t) { return t.status === "down" || t.status === "no-reply"; }).length;
    $("st-online-foot").textContent = bad ? fa.format(bad) + " تانل نیاز به بررسی دارد" : (s.tunnels.length ? "همه تانل‌ها سالم‌اند" : "تانلی وجود ندارد");
    var rtts = online.map(function (t) { return t.rtt; }).filter(function (x) { return x != null; });
    $("st-rtt").textContent = rtts.length ? (rtts.reduce(function (a, b) { return a + b; }, 0) / rtts.length).toFixed(1) : "—";
    var rx = 0, tx = 0;
    s.tunnels.forEach(function (t) { rx += last(t.rx_hist) || 0; tx += last(t.tx_hist) || 0; });
    // rx on Iran tunnel = traffic coming back from Foreign (download for users)
    $("st-rx").textContent = rate(rx);
    $("st-tx").textContent = rate(tx);
    $("st-ip").textContent = srv.public_ip || "—";
    $("st-load").textContent = "Load " + (srv.load != null ? srv.load.toFixed(2) : "—");
    $("st-mem").textContent = srv.mem_total ? "RAM " + Math.round(100 * srv.mem_used / srv.mem_total) + "%" : "RAM —";
    $("st-up").textContent = "آپتایم " + dur(srv.uptime);
    $("ver").textContent = "v" + (srv.version || "");
    $("hdr-sub").textContent = (srv.hostname || "") + " · مستر " + (role === "foreign" ? "(خارج)" : "(ایران)");
    var pill = $("svc-pill"), active = srv.service === "active";
    pill.className = "pill " + (active ? "ok" : "bad");
    $("svc-text").textContent = active ? "سرویس فعال" : "سرویس متوقف";

    renderInvites(s.invites || []);
    var grid = $("tunnels");
    var existing = {};
    Array.prototype.forEach.call(grid.children, function (c) { existing[c.dataset.id] = c; });
    var seen = {};
    s.tunnels.forEach(function (t) {
      seen[t.id] = true;
      var card = existing[t.id];
      if (!card) { card = buildCard(t); grid.appendChild(card); }
      updateCard(card, t);
    });
    Object.keys(existing).forEach(function (id) { if (!seen[id]) existing[id].remove(); });
    $("empty").classList.toggle("hidden", s.tunnels.length > 0 || (s.invites || []).length > 0);
  }

  function renderInvites(list) {
    var box = $("invites");
    box.textContent = "";
    list.forEach(function (inv) {
      var d = el("div", "invite");
      var dot = el("span", "dot warn");
      var g = el("div", "grow");
      var title = el("div", null);
      var b = el("b", null, inv.name || "نود جدید");
      title.appendChild(b);
      title.appendChild(document.createTextNode(role === "foreign" ? "  — در انتظار اتصال سرور ایران" : "  — در انتظار اتصال سرور خارج"));
      var ports = el("div", "muted small", "پورت‌ها: ");
      ports.appendChild(el("bdi", null, inv.ports === "all" ? "همه" : inv.ports));
      var cb = el("div", "code-box");
      var code = el("code", null, inv.command); code.dir = "ltr";
      var copy = el("button", "btn btn-sm btn-primary", "کپی");
      copy.addEventListener("click", function () { copyText(inv.command); });
      cb.appendChild(code); cb.appendChild(copy);
      g.appendChild(title); g.appendChild(ports); g.appendChild(cb);
      var cancel = el("button", "btn btn-ghost btn-sm", "لغو دعوت");
      cancel.addEventListener("click", function () {
        api("DELETE", "api/invites/" + inv.token).then(function () { toast("دعوت لغو شد"); refresh(); }).catch(function (e) { toast(e.message, "err"); });
      });
      d.appendChild(dot); d.appendChild(g); d.appendChild(cancel);
      box.appendChild(d);
    });
  }

  function buildCard(t) {
    var c = el("article", "tcard");
    c.dataset.id = t.id;
    c.innerHTML =
      '<div class="tcard-head"><div><div class="tname"><span class="n"></span><span class="tid"></span></div><div class="tpeer"></div></div><span class="status"><i class="dot"></i><span class="st"></span></span></div>' +
      '<div class="route"><div class="node"><b>IRAN</b><small class="r-i"></small></div><div class="line"></div><div class="node"><b>FOREIGN</b><small class="r-f"></small></div></div>' +
      '<div class="chips"></div>' +
      '<div class="tmetrics"><div><div class="m-label">تاخیر</div><div class="m-val"><span class="rtt"></span> <small>ms</small></div><svg class="spark" viewBox="0 0 120 42" preserveAspectRatio="none"></svg></div>' +
      '<div><div class="m-label">↓ دریافت</div><div class="m-val rx"></div><div class="m-label tot-rx"></div></div>' +
      '<div><div class="m-label">↑ ارسال</div><div class="m-val tx"></div><div class="m-label tot-tx"></div></div></div>' +
      '<div class="tactions"><button class="btn btn-ghost btn-sm a-test">تست لحظه‌ای</button><button class="btn btn-ghost btn-sm a-ports">پورت‌ها</button><button class="btn btn-ghost btn-sm a-code">دستور اتصال</button><button class="btn btn-ghost btn-sm btn-del a-del" aria-label="حذف">حذف</button></div>';
    c.querySelector(".a-test").addEventListener("click", function () { startTest(+c.dataset.id); });
    c.querySelector(".a-code").addEventListener("click", function () { showCode(+c.dataset.id); });
    c.querySelector(".a-ports").addEventListener("click", function () { editPorts(+c.dataset.id); });
    c.querySelector(".a-del").addEventListener("click", function () { askDelete(+c.dataset.id); });
    return c;
  }

  var statusText = { online: "آنلاین", "no-reply": "بدون پاسخ", down: "قطع", disabled: "غیرفعال" };
  function updateCard(c, t) {
    c.className = "tcard " + t.status;
    c.querySelector(".n").textContent = t.name || ("تانل " + t.id);
    c.querySelector(".tid").textContent = "#" + t.id + " · " + t.iface;
    var st = c.querySelector(".status");
    st.className = "status " + t.status;
    st.querySelector(".dot").className = "dot " + (t.status === "online" ? "ok" : t.status === "disabled" ? "" : "bad");
    st.querySelector(".st").textContent = statusText[t.status] || t.status;
    var f = role === "foreign";
    c.querySelector(".r-i").textContent = f ? t.peer_tun : t.local_tun;
    c.querySelector(".r-f").textContent = f ? t.local_tun : t.peer_tun;
    c.querySelector(".a-code").classList.toggle("hidden", !t.join);
    c.querySelector(".a-ports").classList.toggle("hidden", f && !t.managed);
    var rem = t.remote && t.remote.hostname ? " · " + t.remote.hostname : "";
    c.querySelector(".tpeer").textContent = t.peer + rem;
    var chips = c.querySelector(".chips");
    var sig = t.ports;
    if (chips.dataset.sig !== sig) {
      chips.dataset.sig = sig;
      chips.textContent = "";
      if (t.ports === "all") chips.appendChild(el("span", "chip all", "ALL PORTS"));
      else t.ports.split(/\s+/).forEach(function (p) { chips.appendChild(el("span", "chip", p.replace(":", " → "))); });
    }
    c.querySelector(".rtt").textContent = t.rtt != null ? t.rtt.toFixed(1) : "—";
    c.querySelector(".rx").textContent = rate(last(t.rx_hist));
    c.querySelector(".tx").textContent = rate(last(t.tx_hist));
    c.querySelector(".tot-rx").textContent = "کل: " + bytes(t.rx);
    c.querySelector(".tot-tx").textContent = "کل: " + bytes(t.tx);
    drawSpark(c.querySelector(".spark"), t.rtt_hist || []);
  }

  function drawSpark(svg, data) {
    svg.textContent = "";
    var vals = data.filter(function (v) { return v != null; });
    if (vals.length < 2) return;
    var max = Math.max.apply(null, vals) * 1.15 || 1, min = Math.min.apply(null, vals) * 0.85;
    var n = data.length, w = 120, h = 42, pts = [];
    data.forEach(function (v, i) {
      if (v == null) return;
      pts.push([(i / (n - 1)) * w, h - 3 - ((v - min) / (max - min || 1)) * (h - 8)]);
    });
    var d = pts.map(function (p, i) { return (i ? "L" : "M") + p[0].toFixed(1) + " " + p[1].toFixed(1); }).join(" ");
    var defs = svgEl("defs", {}), lg = svgEl("linearGradient", { id: "sg" + Math.random().toString(36).slice(2), x1: 0, y1: 0, x2: 0, y2: 1 });
    lg.appendChild(svgEl("stop", { offset: "0", "stop-color": "#22d3ee", "stop-opacity": ".35" }));
    lg.appendChild(svgEl("stop", { offset: "1", "stop-color": "#22d3ee", "stop-opacity": "0" }));
    defs.appendChild(lg); svg.appendChild(defs);
    svg.appendChild(svgEl("path", { d: d + " L" + pts[pts.length - 1][0] + " " + h + " L" + pts[0][0] + " " + h + " Z", fill: "url(#" + lg.id + ")" }));
    svg.appendChild(svgEl("path", { d: d, fill: "none", stroke: "#22d3ee", "stroke-width": "1.8", "vector-effect": "non-scaling-stroke", "stroke-linejoin": "round" }));
  }

  // ---------------- modals
  function openModal(id) { $(id).classList.remove("hidden"); }
  function closeModal(m) {
    m.classList.add("hidden");
    if (m.id === "test-modal" && testTimer) { clearInterval(testTimer); testTimer = null; }
  }
  document.querySelectorAll(".modal").forEach(function (m) {
    m.addEventListener("click", function (e) {
      if (e.target === m || e.target.closest("[data-close]")) closeModal(m);
    });
  });
  document.addEventListener("keydown", function (e) {
    if (e.key === "Escape") document.querySelectorAll(".modal:not(.hidden)").forEach(closeModal);
  });
  document.addEventListener("click", function (e) {
    var b = e.target.closest("[data-copy]");
    if (b) copyText($(b.dataset.copy).textContent);
  });
  function copyText(txt) {
    var done = function () { toast("کپی شد ✓", "ok"); };
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(txt).then(done, function () { fallbackCopy(txt); done(); });
    } else { fallbackCopy(txt); done(); }
  }
  function fallbackCopy(txt) {
    var ta = el("textarea"); ta.value = txt; ta.style.position = "fixed"; ta.style.opacity = "0";
    document.body.appendChild(ta); ta.select();
    try { document.execCommand("copy"); } catch (e) { /* ignore */ }
    ta.remove();
  }

  // add
  function openAdd() {
    $("add-form").reset();
    $("add-err").textContent = "";
    $("add-form-wrap").classList.remove("hidden");
    $("add-result").classList.add("hidden");
    setTab("invite"); setPortMode("list");
    openModal("add-modal");
    setTimeout(function () { $("f-name").focus(); }, 50);
  }
  function setTab(t) {
    addTab = t;
    document.querySelectorAll(".tab").forEach(function (b) { b.classList.toggle("active", b.dataset.tab === t); });
    document.querySelectorAll(".ip-only").forEach(function (x) { x.classList.toggle("hidden", t !== "ip"); });
    $("tab-help-invite").classList.toggle("hidden", t !== "invite");
    $("tab-help-ip").classList.toggle("hidden", t !== "ip");
    $("add-submit").textContent = t === "ip" ? "ساخت تانل و دستور اتصال" : "ساخت کد دعوت";
  }
  function setPortMode(m) {
    portMode = m;
    document.querySelectorAll(".seg-btn").forEach(function (b) { b.classList.toggle("active", b.dataset.pmode === m); });
    $("f-ports").disabled = m === "all";
    $("f-ports").classList.toggle("hidden", m === "all");
    $("all-hint").classList.toggle("hidden", m !== "all");
  }
  document.querySelectorAll(".tab").forEach(function (b) { b.addEventListener("click", function () { setTab(b.dataset.tab); }); });
  document.querySelectorAll(".seg-btn").forEach(function (b) { b.addEventListener("click", function () { setPortMode(b.dataset.pmode); }); });
  $("add-btn").addEventListener("click", openAdd);
  $("fab").addEventListener("click", openAdd);
  $("empty-add").addEventListener("click", openAdd);

  $("add-form").addEventListener("submit", function (e) {
    e.preventDefault();
    var ports = portMode === "all" ? "all" : $("f-ports").value.replace(/[،,]/g, " ").replace(/\s+/g, " ").trim();
    var name = $("f-name").value.trim();
    $("add-err").textContent = "";
    if (portMode === "list" && !/^(\d+(-\d+|:\d+)?)( \d+(-\d+|:\d+)?)*$/.test(ports)) {
      $("add-err").textContent = "پورت‌ها را درست وارد کنید؛ مثال: \u20662050 2080:443 3000-3100\u2069";
      return;
    }
    var req;
    if (addTab === "ip") {
      var peer = $("f-peer").value.trim();
      if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(peer)) { $("add-err").textContent = "آی‌پی سرور خارج معتبر نیست"; return; }
      req = api("POST", "api/tunnels", { peer: peer, ports: ports, name: name });
    } else {
      req = api("POST", "api/invites", { ports: ports, name: name });
    }
    var btn = $("add-submit"), txt = btn.textContent;
    btn.disabled = true; btn.textContent = addTab === "ip" ? "در حال ساخت تانل..." : "در حال ساخت...";
    req.then(function (j) {
      $("add-cmd").textContent = j.command;
      $("add-note").textContent = addTab === "ip"
        ? "تانل روی ایران فعال شد. بعد از اجرای دستور روی خارج، وضعیت تانل اینجا آنلاین می‌شود."
        : "بعد از اجرای دستور، سرور خارج خودکار ثبت می‌شود و تانل در همین صفحه ظاهر می‌شود.";
      $("add-form-wrap").classList.add("hidden");
      $("add-result").classList.remove("hidden");
      refresh();
    }).catch(function (err) { $("add-err").textContent = err.message; })
      .then(function () { btn.disabled = false; btn.textContent = txt; });
  });

  // join code
  function showCode(id) {
    var t = (state.tunnels || []).filter(function (x) { return x.id === id; })[0];
    if (!t) return;
    $("code-peer").textContent = t.peer;
    $("code-cmd").textContent = t.join;
    openModal("code-modal");
  }

  // ports
  function editPorts(id) {
    var t = (state.tunnels || []).filter(function (x) { return x.id === id; })[0];
    if (!t) return;
    portsTunnel = id;
    $("p-ports").value = t.ports;
    $("ports-err").textContent = "";
    openModal("ports-modal");
    setTimeout(function () { $("p-ports").focus(); }, 50);
  }
  $("ports-form").addEventListener("submit", function (e) {
    e.preventDefault();
    var v = $("p-ports").value.replace(/[،,]/g, " ").replace(/\s+/g, " ").trim().toLowerCase() || "all";
    if (v !== "all" && !/^(\d+(-\d+|:\d+)?)( \d+(-\d+|:\d+)?)*$/.test(v)) { $("ports-err").textContent = "فرمت پورت‌ها درست نیست"; return; }
    var b = $("ports-save"); b.disabled = true; b.textContent = "در حال ذخیره...";
    api("POST", "api/tunnels/" + portsTunnel + "/ports", { ports: v }).then(function () {
      toast("پورت‌ها ذخیره شد", "ok"); closeModal($("ports-modal")); setTimeout(refresh, 2500);
    }).catch(function (err) { $("ports-err").textContent = err.message; })
      .then(function () { b.disabled = false; b.textContent = "ذخیره"; });
  });

  // delete
  function askDelete(id) {
    var t = (state.tunnels || []).filter(function (x) { return x.id === id; })[0];
    if (!t) return;
    pendingDelete = id;
    $("confirm-text").textContent = "تانل «" + (t.name || id) + "» به " + t.peer + " حذف شود؟ ترافیک پورت‌های آن دیگر به این سرور خارج نمی‌رود.";
    openModal("confirm-modal");
  }
  $("confirm-ok").addEventListener("click", function () {
    var b = this; b.disabled = true; b.textContent = "در حال حذف...";
    api("DELETE", "api/tunnels/" + pendingDelete).then(function () {
      toast("تانل حذف شد", "ok"); closeModal($("confirm-modal")); refresh();
    }).catch(function (e) { toast(e.message, "err"); })
      .then(function () { b.disabled = false; b.textContent = "حذف"; });
  });

  // restart
  $("restart-btn").addEventListener("click", function () {
    var b = this; b.disabled = true;
    toast("در حال راه‌اندازی مجدد تانل‌ها...");
    api("POST", "api/service/restart", {}).then(function () { toast("سرویس دوباره راه‌اندازی شد", "ok"); refresh(); })
      .catch(function (e) { toast(e.message, "err"); }).then(function () { b.disabled = false; });
  });

  // ---------------- live test
  function startTest(id) {
    testTunnel = id;
    $("test-wait").classList.remove("hidden");
    $("test-result").classList.add("hidden");
    $("test-cmd").textContent = "...";
    var auto = role === "foreign";
    $("test-steps").classList.toggle("hidden", auto);
    $("test-cmdbox").classList.toggle("hidden", auto);
    $("test-state").textContent = auto ? "در حال تست کامل بین دو سرور (حدود ۳۰ ثانیه)..." : "در حال آماده‌سازی سرویس تست روی سرور ایران...";
    openModal("test-modal");
    api("POST", "api/tunnels/" + id + "/test", {}).then(function (d) {
      if (d.state === "error") throw new Error(d.error || "خطا در شروع تست");
      showTestStatus(d);
      if (testTimer) clearInterval(testTimer);
      testTimer = setInterval(function () {
        api("GET", "api/tunnels/" + id + "/test").then(showTestStatus).catch(function () {});
      }, 1500);
    }).catch(function (e) { $("test-state").textContent = e.message; toast(e.message, "err"); });
  }
  $("test-again").addEventListener("click", function () { startTest(testTunnel); });

  function showTestStatus(d) {
    if (d.command) $("test-cmd").textContent = d.command;
    if (d.state === "waiting") $("test-state").textContent = "در انتظار اجرای تست روی سرور خارج...";
    else if (d.state === "running") $("test-state").textContent = d.auto ? "در حال تست پینگ، UDP، MTU، سرعت و مسیر کاربر..." : "سرور خارج وصل شد؛ در حال تست پینگ، UDP، MTU و سرعت...";
    else if (d.state === "error") { $("test-state").textContent = d.error || "خطا در تست"; stopTest(); }
    else if (d.state === "expired" || d.state === "cancelled") { $("test-state").textContent = "زمان تست تمام شد. دوباره امتحان کنید."; stopTest(); }
    else if (d.state === "done" && d.result) { stopTest(); renderResult(d.result); }
  }
  function stopTest() { if (testTimer) clearInterval(testTimer); testTimer = null; }

  var checkFa = [
    [/^Tunnel interface on this server$/, "اینترفیس تانل روی سرور خارج"],
    [/^GRE ping \(ICMP\)$/, "پینگ داخل تانل (GRE)"],
    [/^TCP through tunnel$/, "اتصال TCP داخل تانل"],
    [/^UDP through tunnel$/, "اتصال UDP داخل تانل"],
    [/^Path MTU$/, "MTU مسیر"],
    [/^Speed Iran -> Foreign$/, "سرعت ایران ← خارج"],
    [/^Speed Foreign -> Iran$/, "سرعت خارج ← ایران"],
    [/^Public path (.*)$/, "مسیر واقعی کاربر $1"]
  ];
  function faName(n) {
    for (var i = 0; i < checkFa.length; i++) if (checkFa[i][0].test(n)) return n.replace(checkFa[i][0], checkFa[i][1]);
    return n;
  }
  function metric(label, val, unit) {
    var m = el("div", "metric");
    m.appendChild(el("div", "m-label", label));
    var v = el("div", "m-val", val);
    if (unit) { v.appendChild(document.createTextNode(" ")); v.appendChild(el("small", null, unit)); }
    m.appendChild(v);
    return m;
  }
  function fx(v, d) { return v == null ? "—" : (+v).toFixed(d); }
  function renderResult(r) {
    $("test-wait").classList.add("hidden");
    $("test-result").classList.remove("hidden");
    var v = $("verdict"), k = r.verdict;
    v.className = "verdict " + k; v.textContent = "";
    v.appendChild(el("div", "vi", k === "ok" ? "✓" : k === "warn" ? "!" : "✕"));
    var tx = el("div", null, k === "ok" ? "تانل کاملاً سالم است و کار می‌کند" : k === "warn" ? "تانل کار می‌کند، ولی هشدار دارد" : "تانل کار نمی‌کند");
    tx.appendChild(el("small", null, k === "fail" ? "موارد قرمز زیر علت مشکل را نشان می‌دهند." : "نتیجه تست کامل از سرور خارج دریافت شد."));
    v.appendChild(tx);
    var m = r.metrics || {}, box = $("metrics");
    box.textContent = "";
    box.appendChild(metric("پینگ", fx(m.ping_avg, 1), "ms"));
    box.appendChild(metric("جیتر", fx(m.ping_jitter, 1), "ms"));
    box.appendChild(metric("پکت‌لاس", fx(m.ping_loss, 0), "%"));
    box.appendChild(metric("سرعت ایران ← خارج", fx(m.download_mbps, 1), "Mb/s"));
    box.appendChild(metric("سرعت خارج ← ایران", fx(m.upload_mbps, 1), "Mb/s"));
    box.appendChild(metric("MTU مسیر", m.path_mtu ? String(m.path_mtu) : "—", "bytes"));
    var ul = $("checks"); ul.textContent = "";
    (r.checks || []).forEach(function (c) {
      var li = el("li", c.status);
      li.appendChild(el("span", "ci", c.status === "ok" ? "✓" : c.status === "warn" ? "!" : c.status === "fail" ? "✕" : "–"));
      var b = el("div");
      b.appendChild(el("div", "cn", faName(c.name)));
      b.appendChild(el("div", "cd", c.detail || ""));
      li.appendChild(b);
      ul.appendChild(li);
    });
    refresh();
  }

  // ---------------- boot
  fetch("api/session", { credentials: "same-origin" }).then(function (r) { return r.json(); })
    .then(function (j) { if (j.ok) showApp(); else showLogin(); })
    .catch(showLogin);
})();
"""


def main(argv):
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except (AttributeError, ValueError):
        pass
    if len(argv) < 2:
        die("usage: helper testserver|testclient|panel|redeem")
    cmd = argv[1]
    if cmd == "testserver":
        tid = int(argv[2])
        args = argv[3:]
        status = args[args.index("--status") + 1] if "--status" in args else None
        timeout = int(args[args.index("--timeout") + 1]) if "--timeout" in args else 900
        srv = TestServer(tid, status, timeout, "--quiet" in args)

        def stop(*_):
            srv.del_rules()
            if status:
                srv.write_status(state="cancelled")
            sys.exit(130)
        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        sys.exit(srv.run())
    if cmd == "testclient":
        sys.exit(TestClient(argv[2], "--json" in argv).run())
    if cmd == "redeem":
        redeem(*argv[2:7])
        return
    if cmd == "redeem-iran":
        redeem_iran(*argv[2:8])
        return
    if cmd == "agent":
        run_agent()
        return
    if cmd == "panel":
        run_panel()
        return
    die("unknown helper command")


if __name__ == "__main__":
    main(sys.argv)
SUTAW_PY_EOF
}

main() {
    case ${1:-menu} in
        menu) menu;; apply) apply;; stop-runtime) stop_runtime;; health) health;; status) status;;
        check-config) check_config;; mtu-test) probe_mtu "${2:-}";;
        deps) install_deps;; install-iran) self_install; setup_iran;; install-foreign) self_install; setup_foreign;;
        join) self_install; join_cmd "${2:-}";;
        tunnel-set-ports) tunnel_set_ports "${2:-}" "${3:-}" "${4:-}";;
        tunnel-add-managed) shift; tunnel_add_managed "$@";;
        has-agent) has_agent;;
        tunnel-add) shift; tunnel_add "$@";; tunnel-del) tunnel_del "${2:-}" "${3:-}";;
        tunnels) root; SUTAW_QUIET=1 load_config; list_tunnels;; codes) show_join_codes "${2:-}";;
        join-code) root; SUTAW_QUIET=1 load_config; join_code_for "${2:-}"; echo;;
        test) live_test "${2:-}";;
        panel-install) panel_install "${2:-}";; panel-info) panel_info;; panel-passwd) panel_passwd;; panel-remove) panel_remove;;
        emit-helper) helper_src;;
        upgrade-local) upgrade_local;; update) update_core "${2:-}";; remove) remove_all "${2:-}";;
        start|stop|restart) root; systemctl "$1" "$SERVICE";;
        version|--version|-v) printf '%s\n' "$VERSION";;
        help|--help|-h) usage;;
        *) usage; exit 1;;
    esac
}
[[ ${SUTAW_LIB:-} == 1 ]] || main "$@"
