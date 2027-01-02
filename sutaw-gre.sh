#!/usr/bin/env bash
# SUTAW Tunnel (SUTAW-Gre) | Multi-protocol tunnel manager for Ubuntu/Debian
# Built from src/ by tools/build.py - edit the files there, not this one.
# One Iran server -> many Foreign servers, per-port routing, live tunnel test, web panel.
set -Eeuo pipefail
umask 077
VERSION="6.8.0"
UPDATE_URL="https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
INSTALL_PATH=/usr/local/sbin/sutaw-gre.sh
CONFIG=/etc/sutaw-gre.conf
CONF_DIR=/etc/sutaw-gre
TUN_DIR=$CONF_DIR/tunnels
PANEL_CONF=$CONF_DIR/panel.conf
LIB_DIR=/usr/local/lib/sutaw-gre
HELPER=$LIB_DIR/sutaw_helper.py
BACKUP_DIR=/var/backups/sutaw-gre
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
PROBE_PREFIX=sgpr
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
    [[ -z $src || $src == "$INSTALL_PATH" ]] || import_cores "$(dirname "$src")/cores"
    if [[ -f $INSTALL_PATH && ( ! -L $SHORTCUT || $(readlink "$SHORTCUT") != "$INSTALL_PATH" ) ]]; then
        mkdir -p "$(dirname "$SHORTCUT")"
        ln -sfn "$INSTALL_PATH" "$SHORTCUT"
    fi
    return 0
}
# While RULE_BATCH names a directory, rules are only recorded there and then written in one step.
RULE_BATCH=''
ipt() {
    if [[ -n $RULE_BATCH ]]; then rule_record "$@"; else iptables -w 10 "$@"; fi
}

# Generated from src/protocols.json
TYPES="gre gretap ipip vxlan geneve gre-udp ipip-udp gue wireguard openvpn-udp openvpn-tcp wg-tls wg-wss wg-quic wg-kcp wg-frp wg-frp-ws wg-rathole wg-hy2 wg-hy2-obfs wg-tcp wg-ws wg-h2 wg-grpc wg-ssh wg-ohttp wg-otls wg-phts wg-icmp dns reality wg-fake bh-tcp bh-tcpmux bh-ws bh-wsmux bh-wss bh-wssmux bh-udp bp-stealth bp-wssmux bp-kcp bp-quic"
declare -A P_NAME=([gre]='GRE' [gretap]='GRETAP' [ipip]='IPIP' [vxlan]='VXLAN' [geneve]='GENEVE' [gre-udp]='GRE over UDP' [ipip-udp]='IPIP over UDP' [gue]='GUE' [wireguard]='WireGuard' [openvpn-udp]='OpenVPN UDP' [openvpn-tcp]='OpenVPN TCP' [wg-tls]='WireGuard + TLS' [wg-wss]='WireGuard + WSS' [wg-quic]='WireGuard + QUIC' [wg-kcp]='WireGuard + KCP' [wg-frp]='WireGuard + FRP' [wg-frp-ws]='WireGuard + FRP WebSocket' [wg-rathole]='WireGuard + Rathole' [wg-hy2]='WireGuard + Hysteria 2' [wg-hy2-obfs]='WireGuard + Hysteria 2 (Salamander)' [wg-tcp]='WireGuard + TCP' [wg-ws]='WireGuard + WebSocket' [wg-h2]='WireGuard + HTTP/2' [wg-grpc]='WireGuard + gRPC' [wg-ssh]='WireGuard + SSH' [wg-ohttp]='WireGuard + HTTP obfs' [wg-otls]='WireGuard + TLS obfs' [wg-phts]='WireGuard + HTTPS poll' [wg-icmp]='WireGuard + ICMP' [dns]='DNS (iodine)' [reality]='REALITY' [wg-fake]='WireGuard + FakeTCP' [bh-tcp]='Backhaul TCP' [bh-tcpmux]='Backhaul TCPMUX' [bh-ws]='Backhaul WebSocket' [bh-wsmux]='Backhaul WebSocket Mux' [bh-wss]='Backhaul WebSocket TLS' [bh-wssmux]='Backhaul WebSocket TLS Mux' [bh-udp]='Backhaul UDP' [bp-stealth]='BackPack Stealth' [bp-wssmux]='BackPack WSS Mux' [bp-kcp]='BackPack KCP + FEC' [bp-quic]='BackPack QUIC')
declare -A P_KIND=([gre]='kernel' [gretap]='kernel' [ipip]='kernel' [vxlan]='kernel' [geneve]='kernel' [gre-udp]='kernel' [ipip-udp]='kernel' [gue]='kernel' [wireguard]='wireguard' [openvpn-udp]='openvpn' [openvpn-tcp]='openvpn' [wg-tls]='carrier' [wg-wss]='carrier' [wg-quic]='carrier' [wg-kcp]='carrier' [wg-frp]='frp' [wg-frp-ws]='frp' [wg-rathole]='rathole' [wg-hy2]='hysteria' [wg-hy2-obfs]='hysteria' [wg-tcp]='carrier' [wg-ws]='carrier' [wg-h2]='carrier' [wg-grpc]='carrier' [wg-ssh]='carrier' [wg-ohttp]='carrier' [wg-otls]='carrier' [wg-phts]='carrier' [wg-icmp]='carrier' [dns]='dns' [reality]='reality' [wg-fake]='faketcp' [bh-tcp]='backhaul' [bh-tcpmux]='backhaul' [bh-ws]='backhaul' [bh-wsmux]='backhaul' [bh-wss]='backhaul' [bh-wssmux]='backhaul' [bh-udp]='backhaul' [bp-stealth]='backpack' [bp-wssmux]='backpack' [bp-kcp]='backpack' [bp-quic]='backpack')
declare -A P_DEV=([gre]='gre' [gretap]='gretap' [ipip]='ipip' [vxlan]='vxlan' [geneve]='geneve' [gre-udp]='gre' [ipip-udp]='ipip' [gue]='ipip' [wireguard]='' [openvpn-udp]='' [openvpn-tcp]='' [wg-tls]='' [wg-wss]='' [wg-quic]='' [wg-kcp]='' [wg-frp]='' [wg-frp-ws]='' [wg-rathole]='' [wg-hy2]='' [wg-hy2-obfs]='' [wg-tcp]='' [wg-ws]='' [wg-h2]='' [wg-grpc]='' [wg-ssh]='' [wg-ohttp]='' [wg-otls]='' [wg-phts]='' [wg-icmp]='' [dns]='' [reality]='' [wg-fake]='' [bh-tcp]='' [bh-tcpmux]='' [bh-ws]='' [bh-wsmux]='' [bh-wss]='' [bh-wssmux]='' [bh-udp]='' [bp-stealth]='' [bp-wssmux]='' [bp-kcp]='' [bp-quic]='')
declare -A P_NET=([gre]='gre' [gretap]='gre' [ipip]='ipip' [vxlan]='udp' [geneve]='udp' [gre-udp]='udp' [ipip-udp]='udp' [gue]='udp' [wireguard]='udp' [openvpn-udp]='udp' [openvpn-tcp]='tcp' [wg-tls]='tcp' [wg-wss]='tcp' [wg-quic]='udp' [wg-kcp]='udp' [wg-frp]='tcp' [wg-frp-ws]='tcp' [wg-rathole]='tcp' [wg-hy2]='udp' [wg-hy2-obfs]='udp' [wg-tcp]='tcp' [wg-ws]='tcp' [wg-h2]='tcp' [wg-grpc]='tcp' [wg-ssh]='tcp' [wg-ohttp]='tcp' [wg-otls]='tcp' [wg-phts]='tcp' [wg-icmp]='icmp' [dns]='dns' [reality]='tcp' [wg-fake]='tcp' [bh-tcp]='tcp' [bh-tcpmux]='tcp' [bh-ws]='tcp' [bh-wsmux]='tcp' [bh-wss]='tcp' [bh-wssmux]='tcp' [bh-udp]='udp' [bp-stealth]='tcp' [bp-wssmux]='tcp' [bp-kcp]='udp' [bp-quic]='udp')
declare -A P_OVERHEAD=([gre]='24' [gretap]='38' [ipip]='20' [vxlan]='50' [geneve]='50' [gre-udp]='32' [ipip-udp]='28' [gue]='32' [wireguard]='60' [openvpn-udp]='90' [openvpn-tcp]='90' [wg-tls]='100' [wg-wss]='100' [wg-quic]='100' [wg-kcp]='100' [wg-frp]='100' [wg-frp-ws]='100' [wg-rathole]='100' [wg-hy2]='150' [wg-hy2-obfs]='150' [wg-tcp]='100' [wg-ws]='100' [wg-h2]='100' [wg-grpc]='100' [wg-ssh]='100' [wg-ohttp]='100' [wg-otls]='100' [wg-phts]='100' [wg-icmp]='100' [dns]='370' [reality]='0' [wg-fake]='160' [bh-tcp]='0' [bh-tcpmux]='0' [bh-ws]='0' [bh-wsmux]='0' [bh-wss]='0' [bh-wssmux]='0' [bh-udp]='0' [bp-stealth]='0' [bp-wssmux]='0' [bp-kcp]='0' [bp-quic]='0')
declare -A P_ENCAP=([gre]='' [gretap]='' [ipip]='' [vxlan]='' [geneve]='' [gre-udp]='fou' [ipip-udp]='fou' [gue]='gue' [wireguard]='' [openvpn-udp]='' [openvpn-tcp]='' [wg-tls]='' [wg-wss]='' [wg-quic]='' [wg-kcp]='' [wg-frp]='' [wg-frp-ws]='' [wg-rathole]='' [wg-hy2]='' [wg-hy2-obfs]='' [wg-tcp]='' [wg-ws]='' [wg-h2]='' [wg-grpc]='' [wg-ssh]='' [wg-ohttp]='' [wg-otls]='' [wg-phts]='' [wg-icmp]='' [dns]='' [reality]='' [wg-fake]='' [bh-tcp]='' [bh-tcpmux]='' [bh-ws]='' [bh-wsmux]='' [bh-wss]='' [bh-wssmux]='' [bh-udp]='' [bp-stealth]='' [bp-wssmux]='' [bp-kcp]='' [bp-quic]='')
declare -A P_PROTO=([gre]='' [gretap]='' [ipip]='' [vxlan]='' [geneve]='' [gre-udp]='47' [ipip-udp]='4' [gue]='' [wireguard]='' [openvpn-udp]='' [openvpn-tcp]='' [wg-tls]='' [wg-wss]='' [wg-quic]='' [wg-kcp]='' [wg-frp]='' [wg-frp-ws]='' [wg-rathole]='' [wg-hy2]='' [wg-hy2-obfs]='' [wg-tcp]='' [wg-ws]='' [wg-h2]='' [wg-grpc]='' [wg-ssh]='' [wg-ohttp]='' [wg-otls]='' [wg-phts]='' [wg-icmp]='' [dns]='' [reality]='' [wg-fake]='' [bh-tcp]='' [bh-tcpmux]='' [bh-ws]='' [bh-wsmux]='' [bh-wss]='' [bh-wssmux]='' [bh-udp]='' [bp-stealth]='' [bp-wssmux]='' [bp-kcp]='' [bp-quic]='')
declare -A P_VIA=([gre]='' [gretap]='' [ipip]='' [vxlan]='' [geneve]='' [gre-udp]='' [ipip-udp]='' [gue]='' [wireguard]='' [openvpn-udp]='' [openvpn-tcp]='' [wg-tls]='tls' [wg-wss]='wss' [wg-quic]='quic' [wg-kcp]='kcp' [wg-frp]='tcp' [wg-frp-ws]='websocket' [wg-rathole]='noise' [wg-hy2]='quic' [wg-hy2-obfs]='salamander' [wg-tcp]='tcp' [wg-ws]='ws' [wg-h2]='h2' [wg-grpc]='grpc' [wg-ssh]='ssh' [wg-ohttp]='ohttp' [wg-otls]='otls' [wg-phts]='phts' [wg-icmp]='icmp' [dns]='' [reality]='tcp' [wg-fake]='' [bh-tcp]='tcp' [bh-tcpmux]='tcpmux' [bh-ws]='ws' [bh-wsmux]='wsmux' [bh-wss]='wss' [bh-wssmux]='wssmux' [bh-udp]='udp' [bp-stealth]='stealth' [bp-wssmux]='wssmux' [bp-kcp]='kcp' [bp-quic]='quic')
declare -A P_DIAL=([gre]='' [gretap]='' [ipip]='' [vxlan]='' [geneve]='' [gre-udp]='' [ipip-udp]='' [gue]='' [wireguard]='' [openvpn-udp]='True' [openvpn-tcp]='True' [wg-tls]='True' [wg-wss]='True' [wg-quic]='True' [wg-kcp]='True' [wg-frp]='True' [wg-frp-ws]='True' [wg-rathole]='True' [wg-hy2]='True' [wg-hy2-obfs]='True' [wg-tcp]='True' [wg-ws]='True' [wg-h2]='True' [wg-grpc]='True' [wg-ssh]='True' [wg-ohttp]='True' [wg-otls]='True' [wg-phts]='True' [wg-icmp]='True' [dns]='True' [reality]='' [wg-fake]='True' [bh-tcp]='' [bh-tcpmux]='' [bh-ws]='' [bh-wsmux]='' [bh-wss]='' [bh-wssmux]='' [bh-udp]='' [bp-stealth]='' [bp-wssmux]='' [bp-kcp]='' [bp-quic]='')
declare -A P_DEPS=([gre]='' [gretap]='' [ipip]='' [vxlan]='' [geneve]='' [gre-udp]='' [ipip-udp]='' [gue]='' [wireguard]='wireguard-tools' [openvpn-udp]='openvpn' [openvpn-tcp]='openvpn' [wg-tls]='wireguard-tools gost' [wg-wss]='wireguard-tools gost' [wg-quic]='wireguard-tools gost' [wg-kcp]='wireguard-tools gost' [wg-frp]='wireguard-tools frp' [wg-frp-ws]='wireguard-tools frp' [wg-rathole]='wireguard-tools rathole' [wg-hy2]='wireguard-tools hysteria' [wg-hy2-obfs]='wireguard-tools hysteria' [wg-tcp]='wireguard-tools gost' [wg-ws]='wireguard-tools gost' [wg-h2]='wireguard-tools gost' [wg-grpc]='wireguard-tools gost' [wg-ssh]='wireguard-tools gost' [wg-ohttp]='wireguard-tools gost' [wg-otls]='wireguard-tools gost' [wg-phts]='wireguard-tools gost' [wg-icmp]='wireguard-tools gost' [dns]='iodine' [reality]='' [wg-fake]='wireguard-tools udp2raw' [bh-tcp]='' [bh-tcpmux]='' [bh-ws]='' [bh-wsmux]='' [bh-wss]='' [bh-wssmux]='' [bh-udp]='' [bp-stealth]='' [bp-wssmux]='' [bp-kcp]='' [bp-quic]='')

# Generated from src/backhaul.json
BH_KEYS="pool aggressive retry dial keepalive nodelay heartbeat channel mux_con mux_ver frame recvbuf streambuf"
declare -A BH_TOML=([pool]='connection_pool' [aggressive]='aggressive_pool' [retry]='retry_interval' [dial]='dial_timeout' [keepalive]='keepalive_period' [nodelay]='nodelay' [heartbeat]='heartbeat' [channel]='channel_size' [mux_con]='mux_con' [mux_ver]='mux_version' [frame]='mux_framesize' [recvbuf]='mux_recievebuffer' [streambuf]='mux_streambuffer')
declare -A BH_SIDE=([pool]='client' [aggressive]='client' [retry]='client' [dial]='client' [keepalive]='both' [nodelay]='both' [heartbeat]='server' [channel]='server' [mux_con]='server' [mux_ver]='both' [frame]='both' [recvbuf]='both' [streambuf]='both')
declare -A BH_MIN=([pool]='1' [aggressive]='0' [retry]='1' [dial]='1' [keepalive]='5' [nodelay]='0' [heartbeat]='5' [channel]='128' [mux_con]='1' [mux_ver]='1' [frame]='4096' [recvbuf]='262144' [streambuf]='4096')
declare -A BH_MAX=([pool]='128' [aggressive]='1' [retry]='60' [dial]='60' [keepalive]='600' [nodelay]='1' [heartbeat]='300' [channel]='65536' [mux_con]='256' [mux_ver]='2' [frame]='65535' [recvbuf]='33554432' [streambuf]='16777216')
declare -A BH_DEF=([pool]='8' [aggressive]='0' [retry]='3' [dial]='10' [keepalive]='75' [nodelay]='0' [heartbeat]='40' [channel]='2048' [mux_con]='8' [mux_ver]='1' [frame]='32768' [recvbuf]='4194304' [streambuf]='65536')
declare -A BH_BOOL=([pool]='' [aggressive]='1' [retry]='' [dial]='' [keepalive]='' [nodelay]='1' [heartbeat]='' [channel]='' [mux_con]='' [mux_ver]='' [frame]='' [recvbuf]='' [streambuf]='')
declare -A BH_MUX=([pool]='' [aggressive]='' [retry]='' [dial]='' [keepalive]='' [nodelay]='' [heartbeat]='' [channel]='' [mux_con]='1' [mux_ver]='1' [frame]='1' [recvbuf]='1' [streambuf]='1')
declare -A BH_TCPONLY=([pool]='' [aggressive]='' [retry]='' [dial]='1' [keepalive]='1' [nodelay]='1' [heartbeat]='' [channel]='' [mux_con]='1' [mux_ver]='1' [frame]='1' [recvbuf]='1' [streambuf]='1')
declare -A BH_PROFILE=([balanced]='' [light]='pool=4 mux_con=4 channel=1024 recvbuf=2097152' [speed]='pool=16 recvbuf=8388608 streambuf=1048576' [concurrency]='pool=24 aggressive=1 mux_con=16 channel=4096' [latency]='pool=16 aggressive=1 recvbuf=8388608 streambuf=2097152')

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
valid_type() { [[ " $TYPES " == *" ${1:-} "* && -n ${1:-} ]]; }
valid_dial() { [[ -z ${1:-} || $1 == iran || $1 == foreign ]]; }
# The delegated domain of a DNS tunnel; empty means the listening server is asked directly.
valid_domain() { [[ -z ${1:-} ]] || { [[ ${#1} -le 100 && $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}$ ]]; }; }
valid_token() { [[ ${1:-} =~ ^[0-9a-f]{64}$ ]]; }
# Control channel of a node: master_ip:panel_port:certificate_sha256
valid_ctrl() {
    local ip port
    [[ ${1:-} =~ ^([0-9.]+):([0-9]+):[0-9a-f]{64}$ ]] || return 1
    ip=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    valid_ip "$ip" && valid_port "$port"
}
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

# ---------------------------------------------------------------- codes
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
b64url_dec() {
    local s=${1//-/+}
    s=${s//_//}
    while (( ${#s} % 4 )); do s+='='; done
    base64 -d <<< "$s" 2>/dev/null
}
# v4 join code, still accepted: SGJ-<base64url("j|iran_ip|foreign_ip|iran_tun|foreign_tun|ports|mtu")>
# v5 join code adds the tunnel type and the control channel to the master panel ("-" = empty):
#   SGJ-<base64url("k|iran|foreign|iran_tun|foreign_tun|ports|mtu|type|udp_port|token|panel_port|cert_sha256")>
make_join_code_v5() { printf 'SGJ-%s' "$(local IFS='|'; printf 'k|%s' "$*" | b64url)"; }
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
    J_TTYPE=gre J_UDP='' J_TOKEN='' J_PPORT='' J_FP='' J_DIAL=''
    case $J_TYPE in
        j) IFS='|' read -r _ J_IRAN J_FOREIGN J_ITUN J_FTUN J_PORTS J_MTU <<< "$raw"
           valid_ip "$J_IRAN" && valid_ip "$J_FOREIGN" && valid_ip "$J_ITUN" && valid_ip "$J_FTUN" &&
               valid_specs "$J_PORTS" && valid_mtu "$J_MTU";;
        k) IFS='|' read -r _ J_IRAN J_FOREIGN J_ITUN J_FTUN J_PORTS J_MTU J_TTYPE J_UDP J_TOKEN J_PPORT J_FP J_DIAL <<< "$raw"
           J_TYPE=j
           J_UDP=${J_UDP#-} J_TOKEN=${J_TOKEN#-} J_PPORT=${J_PPORT#-} J_FP=${J_FP#-}
           valid_ip "$J_IRAN" && valid_ip "$J_FOREIGN" && valid_ip "$J_ITUN" && valid_ip "$J_FTUN" &&
               valid_specs "$J_PORTS" && valid_mtu "$J_MTU" && valid_type "$J_TTYPE" && valid_dial "$J_DIAL" &&
               { [[ -z $J_UDP ]] || valid_port "$J_UDP"; } && { [[ -z $J_TOKEN ]] || valid_token "$J_TOKEN"; } &&
               { [[ -z $J_PPORT ]] || valid_ctrl "$J_IRAN:$J_PPORT:$J_FP"; };;
        i) IFS='|' read -r _ J_IRAN J_PPORT J_TOKEN J_FP <<< "$raw"
           valid_ip "$J_IRAN" && valid_port "$J_PPORT" && [[ $J_TOKEN =~ ^[0-9a-f]{32}$ && $J_FP =~ ^[0-9a-f]{64}$ ]];;
        r) IFS='|' read -r _ J_FOREIGN J_PPORT J_TOKEN J_FP J_PORTS <<< "$raw"
           valid_ip "$J_FOREIGN" && valid_port "$J_PPORT" && [[ $J_TOKEN =~ ^[0-9a-f]{32}$ && $J_FP =~ ^[0-9a-f]{64}$ ]] && valid_specs "$J_PORTS";;
        t) return 0;;
        *) return 1;;
    esac
}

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

# ---------------------------------------------------------------- FakeTCP: WireGuard inside udp2raw (github.com/wangyu-/udp2raw, MIT)
# The packets look like a TCP connection to the path, but nothing is retransmitted or reordered: a lost packet stays
# lost, as with UDP. So it crosses a path that blocks UDP without the slowdown of TCP inside TCP.
UDP2RAW_COMMIT=bc148ce0c736450cb52f05475122bad32f230192
UDP2RAW_BIN=$LIB_DIR/udp2raw
UDP2RAW_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/udp2raw-${UDP2RAW_COMMIT:0:7}/udp2raw-linux
declare -A UDP2RAW_SHA=([amd64]='bcd9800830957679ea794c8a9e47a0acce97e305198659975abc1097eb2b684b' [arm64]='4ebce6360e90e91a7ec1e26379b3d82f4d533fcff5943aebd7e4ff1f648a0b62')

udp2raw_ok() {
    local want=${UDP2RAW_SHA[$(machine_arch)]:-none}
    [[ -x $UDP2RAW_BIN && $(sha256sum "$UDP2RAW_BIN" | cut -d' ' -f1) == "$want" ]]
}
install_udp2raw() { install_pinned udp2raw "$UDP2RAW_BIN" "$UDP2RAW_URL" "${UDP2RAW_SHA[$(machine_arch)]:-}" "${1:-}"; }
# The key goes into a root-only file, not onto the command line where every local user could read it.
faketcp_config() {
    local key
    key=$(derive sutaw-faketcp key | od -An -v -tx1 | tr -d ' \n')
    if is_dialer; then printf '%s\n' '-c' "-l 127.0.0.1:$T_RELAY" "-r $T_REMOTE:$T_UDP"
    else printf '%s\n' '-s' "-l $PUBLIC_IP:$T_UDP" "-r 127.0.0.1:$T_WGPORT"; fi
    printf '%s\n' "-k $key" '--raw-mode faketcp' '--cipher-mode aes128cbc' '--auth-mode hmac_sha1' '--fix-gro' '--log-level 3' '--disable-color'
}
up_faketcp() {
    udp2raw_ok || { warn 'udp2raw is not installed.'; return 1; }
    new_carrier_dir
    ! { ! is_dialer && port_taken tcp "$T_UDP"; } || { warn "Port $T_UDP is used by another program."; return 1; }
    faketcp_config > "$CDIR/udp2raw.conf"
    printf 'exec %q --conf-file %q\n' "$UDP2RAW_BIN" "$CDIR/udp2raw.conf" > "$CDIR/run"
    chmod 600 "$CDIR/udp2raw.conf" "$CDIR/run"
    start_carrier || return 1
    if is_dialer; then up_wireguard "127.0.0.1:$T_RELAY" "$T_WGPORT"; else up_wireguard none "$T_WGPORT"; fi
}
# udp2raw reads the packets before the firewall sees them. The kernel must not: it knows of no such connection and
# would answer with a reset. So the packets are dropped here, and on the listening end the port looks filtered.
faketcp_firewall() {
    local dir=--sport out=--dport
    local -a tag=(-m comment --comment "outer-$T_IF") ends=(-i "$WAN_IF" -s "$T_REMOTE" -d "$PUBLIC_IP")
    if ! is_dialer; then dir=--dport out=--sport; fi
    if is_dialer; then ipt -I "$C_INPUT" 1 "${ends[@]}" -p tcp "$dir" "$T_UDP" "${tag[@]}" -j DROP
    else ipt -I "$C_INPUT" 1 -i "$WAN_IF" -d "$PUBLIC_IP" -p tcp "$dir" "$T_UDP" "${tag[@]}" -j DROP; fi
    # An "all ports" tunnel must not forward them either.
    if [[ $ROLE == iran ]]; then
        ipt -t mangle -I "$C_MANGLE" 1 "${ends[@]}" -p tcp "$dir" "$T_UDP" "${tag[@]}" -j RETURN
        ipt -t nat -I "$C_NAT_PRE" 1 "${ends[@]}" -p tcp "$dir" "$T_UDP" "${tag[@]}" -j RETURN
    fi
    ipt -I "$C_INPUT" 1 "${ends[@]}" -p tcp "$dir" "$T_UDP" -m comment --comment "acct-$T_IF"
    ipt -t mangle -I "$C_MSS_OUT" 1 -d "$T_REMOTE" -p tcp "$out" "$T_UDP" -m comment --comment "acct-$T_IF"
}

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

# ---------------------------------------------------------------- REALITY: Xray (github.com/XTLS/Xray-core, MPL-2.0)
# A port forwarder like Backhaul, but the connection between the servers is a TLS 1.3 session that looks like a visit
# to a well-known website: the Foreign server answers anyone else with that site's real certificate. The Iran server
# opens the connection. TCP and UDP both travel inside it.
XRAY_VERSION=26.12.22
# shellcheck disable=SC2034  # read by tools/build-xray.sh
XRAY_COMMIT=cb0b20ee851d7fd68a903756b0c6ae3cd6486349
XRAY_BIN=$LIB_DIR/xray
XRAY_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/xray-$XRAY_VERSION/xray-linux
declare -A XRAY_SHA=([amd64]='dfa6fbc9d02620b4f6e6b27343eb6d71096dd9d4b019de58f10c66e3ff795b4b' [arm64]='6d49d2fe2835c23293b01bed7da4839119c9c4dae8e407e73e00af9cee816839')
# Xray warns against Apple, Microsoft and .ir/.ru/.cn names as the imitated site.
REALITY_SNI=www.nvidia.com

xray_ok() {
    local want=${XRAY_SHA[$(machine_arch)]:-none}
    [[ -x $XRAY_BIN && $(sha256sum "$XRAY_BIN" | cut -d' ' -f1) == "$want" ]]
}
install_xray() { install_pinned Xray "$XRAY_BIN" "$XRAY_URL" "${XRAY_SHA[$(machine_arch)]:-}" "${1:-}"; }

# Everything secret comes from the tunnel token, which both ends already share. Xray takes X25519 keys in URL-safe base64.
reality_private() { derive sutaw-reality key | b64url; }
reality_public() { wg_pub "$(derive sutaw-reality key | base64 -w0)" | tr '+/' '-_' | tr -d '=\n'; }
reality_uuid() {
    local h
    h=$(derive sutaw-reality id | od -An -v -tx1 | tr -d ' \n')
    printf '%s-%s-4%s-8%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
}
reality_short_id() { local h; h=$(derive sutaw-reality short | od -An -v -tx1 | tr -d ' \n'); printf '%s\n' "${h:0:16}"; }

reality_forward_in() { # LISTEN_IP PORT TARGET_PORT
    printf '{"listen":"%s","port":%s,"protocol":"tunnel","settings":{"address":"127.0.0.1","port":%s,"network":"tcp,udp"}},' "$1" "$2" "$3"
}
reality_config() { # [hide]: secrets replaced, for showing
    local sni=${T_DOMAIN:-$REALITY_SNI} uuid priv pub sid lp tp in=''
    if [[ ${1:-} == hide ]]; then uuid='[hidden]' priv='[hidden]' pub='[hidden]' sid='[hidden]'
    else uuid=$(reality_uuid) priv=$(reality_private) pub=$(reality_public) sid=$(reality_short_id); fi
    if [[ $ROLE == iran ]]; then
        if [[ -z $T_PROBE ]]; then
            while read -r lp tp; do in+=$(reality_forward_in "$PUBLIC_IP" "$lp" "$tp"); done < <(bh_ports)
        fi
        in+=$(reality_forward_in 127.0.0.1 "$T_BHP" "$T_BHE")
        cat <<EOF
{"log":{"loglevel":"warning"},"inbounds":[${in%,}],
"outbounds":[{"protocol":"vless","settings":{"address":"$T_REMOTE","port":$T_UDP,"id":"$uuid","encryption":"none","flow":"xtls-rprx-vision-udp443"},
"streamSettings":{"network":"raw","security":"reality","realitySettings":{"serverName":"$sni","password":"$pub","shortId":"$sid","fingerprint":"chrome"}}}]}
EOF
    else
        # Only this server's own services can be reached through the tunnel.
        cat <<EOF
{"log":{"loglevel":"warning"},
"inbounds":[{"listen":"$PUBLIC_IP","port":$T_UDP,"protocol":"vless","settings":{"clients":[{"id":"$uuid","flow":"xtls-rprx-vision"}],"decryption":"none"},
"streamSettings":{"network":"raw","security":"reality","realitySettings":{"target":"$sni:443","serverNames":["$sni"],"privateKey":"$priv","shortIds":["$sid"]}}}],
"outbounds":[{"protocol":"freedom","settings":{"firewall":[{"action":"allow","network":"tcp,udp","ip":["127.0.0.1/32"]},{"action":"block"}]}}]}
EOF
    fi
}
up_reality() {
    local lp tp proto
    xray_ok || { warn 'The Xray core is not installed.'; return 1; }
    [[ -n $T_PROBE ]] || bh_ports >/dev/null || { warn "REALITY needs a list of ports (at most $BACKHAUL_MAX_PORTS), not \"all\"."; return 1; }
    new_carrier_dir
    if [[ $ROLE == iran ]]; then
        if [[ -z $T_PROBE ]]; then
            while read -r lp tp; do
                for proto in tcp udp; do
                    ! port_taken "$proto" "$lp" || { warn "Port $lp ($proto) is already used by a program on this server."; return 1; }
                done
            done < <(bh_ports)
        fi
    else
        # A service that only listens on loopback (a forward target, say) does not stand in the way.
        ! ss -Hlnt "sport = :$T_UDP" 2>/dev/null | awk '{print $4}' | grep -qE "^(0\.0\.0\.0|\*|\[::\]|${PUBLIC_IP//./\\.}):" ||
            { warn "Port $T_UDP is used by another program."; return 1; }
    fi
    reality_config > "$CDIR/xray.json"
    {
        # The Foreign end also answers the health and speed checks that arrive through the tunnel.
        [[ $ROLE == iran ]] || printf 'python3 -I %q bhecho %s &\n' "$HELPER" "$T_BHE"
        printf 'export GOGC=50\nexec %q run -c %q\n' "$XRAY_BIN" "$CDIR/xray.json"
    } > "$CDIR/run"
    chmod 600 "$CDIR/run" "$CDIR/xray.json"
    printf '%s %s tcp\n' "$ROLE" "$T_BHP" > "$CDIR/forward"
    start_carrier
}
reality_firewall() {
    local lp tp proto dir=--sport out=--dport
    local -a tag=(-m comment --comment "outer-$T_IF") ends=(-i "$WAN_IF" -s "$T_REMOTE" -d "$PUBLIC_IP")
    if [[ $ROLE != iran ]]; then
        # Open to everyone on purpose: a probe from elsewhere gets the real website, which is the disguise.
        dir=--dport out=--sport
        accept_outer -i "$WAN_IF" -d "$PUBLIC_IP" -p tcp --dport "$T_UDP" "${tag[@]}"
    else
        accept_outer "${ends[@]}" -p tcp --sport "$T_UDP" "${tag[@]}"
        if [[ -z $T_PROBE ]]; then
            while read -r lp tp; do
                for proto in tcp udp; do accept_outer -i "$WAN_IF" -d "$PUBLIC_IP" -p "$proto" --dport "$lp" "${tag[@]}"; done
            done < <(bh_ports)
        fi
    fi
    ipt -I "$C_INPUT" 1 "${ends[@]}" -p tcp "$dir" "$T_UDP" -m comment --comment "acct-$T_IF"
    ipt -t mangle -I "$C_MSS_OUT" 1 -d "$T_REMOTE" -p tcp "$out" "$T_UDP" -m comment --comment "acct-$T_IF"
}

# ---------------------------------------------------------------- BackPack core (github.com/AminMGMT/BackPack, AGPL-3.0)
# Based on BackPack by Amin Mohammadi (AminMGMT). Only its tunnel engine is used (`backpack -c FILE`): no menu, no
# web panel, no updater, no sysctl tuning. Like Backhaul it forwards ports: Iran listens, Foreign dials in.
BACKPACK_VERSION=2.2.0
BACKPACK_COMMIT=01256adbb7d218b1de40f5e3cca0905a45aaeacb
BACKPACK_RELEASE=backpack-$BACKPACK_VERSION
BACKPACK_BIN=$LIB_DIR/backpack
BACKPACK_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/$BACKPACK_RELEASE/backpack-linux
declare -A BACKPACK_SHA=([amd64]='aa95ea3b2f71667868b41fb4af295a13e21d673cd26e61fd13d3d421cca4fc76' [arm64]='34451106e57db7ad2f721e1d9d804c51d4e72312b617f2b41c7e863bc1f06fd6')

backpack_ok() {
    local want=${BACKPACK_SHA[$(machine_arch)]:-none}
    [[ -x $BACKPACK_BIN && $(sha256sum "$BACKPACK_BIN" | cut -d' ' -f1) == "$want" ]]
}
install_backpack() { install_pinned BackPack "$BACKPACK_BIN" "$BACKPACK_URL" "${BACKPACK_SHA[$(machine_arch)]:-}" "${1:-}"; }
bp_token() { derive sutaw-backpack token | od -An -v -tx1 | tr -d ' \n'; }

# The config file of this end. The Iran end is BackPack's "server" (it listens), the Foreign end its "client".
bp_config() { # TOKEN CERT_DIR
    local via=${P_VIA[$T_TYPE]} lp tp list=''
    if [[ $ROLE == iran ]]; then printf '[server]\nbind_addr = "%s:%s"\n' "$PUBLIC_IP" "$T_UDP"
    else printf '[client]\nremote_addr = "%s:%s"\nconnection_pool = 8\nretry_interval = 3\n' "$T_REMOTE" "$T_UDP"; fi
    printf 'transport = "%s"\ntoken = "%s"\n' "$via" "$1"
    # Both ends must prove the token, so it is never sent to a server that does not know it. BackPack would
    # otherwise raise kernel buffers by itself and can open a web page of its own.
    printf '%s\n' 'peer_auth = "required"' 'nodelay = true' 'log_level = "info"' 'skip_optz = true' 'sniffer = false' 'web_port = 0'
    [[ $via != *mux ]] || printf '%s\n' 'mux_version = 2'
    [[ $ROLE == iran ]] || return 0
    printf '%s\n' 'port_protocol = "both"'
    [[ $via != wss* ]] || printf 'tls_cert = "%s"\ntls_key = "%s"\n' "$2/leaf.crt" "$2/leaf.key"
    if [[ -z $T_PROBE ]]; then
        while read -r lp tp; do list+="\"$PUBLIC_IP:$lp=127.0.0.1:$tp\", "; done < <(bh_ports)
    fi
    printf 'ports = [%s"127.0.0.1:%s=127.0.0.1:%s"]\n' "$list" "$T_BHP" "$T_BHE"
}
up_backpack() {
    local via=${P_VIA[$T_TYPE]} token lp tp proto
    backpack_ok || { warn 'The BackPack core is not installed (mdtun core-install backpack).'; return 1; }
    [[ -n $T_PROBE ]] || bh_ports >/dev/null || { warn "BackPack needs a list of ports (at most $BACKHAUL_MAX_PORTS), not \"all\"."; return 1; }
    new_carrier_dir
    token=$(bp_token)
    if [[ $ROLE == iran ]]; then
        # Say which port is taken; the engine only logs it.
        ! port_taken "${P_NET[$T_TYPE]}" "$T_UDP" || { warn "Port $T_UDP is used by another program."; return 1; }
        if [[ -z $T_PROBE ]]; then
            while read -r lp tp; do
                for proto in tcp udp; do
                    ! port_taken "$proto" "$lp" || { warn "Port $lp ($proto) is already used by a program on this server."; return 1; }
                done
            done < <(bh_ports)
        fi
        [[ $via != wss* ]] || bh_cert "$CDIR" 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    fi
    # One file name per tunnel: the engine names its control socket after it.
    bp_config "$token" "$CDIR" > "$CDIR/$T_IF.toml"
    {
        [[ $ROLE == iran ]] || printf 'python3 -I %q bhecho %s &\n' "$HELPER" "$T_BHE"
        printf 'exec > >(exec sed -u "s/%s/[token]/g") 2>&1\n' "$token"
        printf 'exec %q -c %q\n' "$BACKPACK_BIN" "$CDIR/$T_IF.toml"
    } > "$CDIR/run"
    chmod 600 "$CDIR/run" "$CDIR/$T_IF.toml"
    printf '%s %s tcp\n' "$ROLE" "$T_BHP" > "$CDIR/forward"
    start_carrier
}

# --- Hysteria 2 adapter: WireGuard's UDP packets inside Hysteria's QUIC connection. The listening end runs the server,
# with an access list that lets the client reach this tunnel's WireGuard port on 127.0.0.1 and nothing else; the
# dialing end forwards its local relay port to it. The -obfs type adds Salamander, which makes the packets look random
# instead of like QUIC. Hysteria (MIT, https://github.com/apernet/hysteria) is built unchanged from upstream source by
# tools/build-hysteria.sh.
HYSTERIA_VERSION=2.14.1 HYSTERIA_COMMIT=9e099131c474a699d2c310bab676d0d717c497f0
HYSTERIA_RELEASE=hysteria-$HYSTERIA_VERSION
HYSTERIA_BIN=$LIB_DIR/hysteria
HYSTERIA_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/$HYSTERIA_RELEASE/hysteria-linux
declare -A HYSTERIA_SHA=([amd64]=6c6bf944df239a3a135a67d93c3a9426bb21a9f99237ec50c5420dd216b8febf [arm64]=cd9263e1e4593ca0c42ac4e12a29bc86f01f68797eb5d3a389ddcae071165291)

hysteria_ok() { binary_ok "$HYSTERIA_BIN" "${HYSTERIA_SHA[$(machine_arch)]:-}"; }
install_hysteria() { install_pinned hysteria "$HYSTERIA_BIN" "$HYSTERIA_URL" "${HYSTERIA_SHA[$(machine_arch)]:-}" "${1:-}"; }
hysteria_secret() { derive sutaw-hysteria "$1" | od -An -v -tx1 | tr -d ' \n'; }

# hysteria_config PASSWORD OBFS_PASSWORD|'' DIR: what this end runs with.
hysteria_config() {
    if is_dialer; then
        cat <<CONF
server: "$T_REMOTE:$T_UDP"
auth: "$1"
tls:
  sni: "$T_PEER_IP"
  ca: "$3/ca.crt"
lazy: true
udpForwarding:
  - listen: "127.0.0.1:$T_RELAY"
    remote: "127.0.0.1:$T_WGPORT"
    timeout: 120s
quic:
  maxIdleTimeout: 15s
  keepAlivePeriod: 5s
CONF
    else
        cat <<CONF
listen: "$PUBLIC_IP:$T_UDP"
tls:
  cert: "$3/leaf.crt"
  key: "$3/leaf.key"
auth:
  type: password
  password: "$1"
ignoreClientBandwidth: true
udpIdleTimeout: 120s
acl:
  inline:
    - direct(127.0.0.1, udp/$T_WGPORT)
    - reject(all)
quic:
  maxIdleTimeout: 15s
CONF
    fi
    [[ -z $2 ]] || cat <<CONF
obfs:
  type: salamander
  salamander:
    password: "$2"
CONF
}
up_hysteria() {
    local mode=server obfs=''
    new_carrier_dir
    if is_dialer; then
        mode=client
        make_certs "$CDIR" client 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    else
        if port_taken udp "$T_UDP"; then warn "Port $T_UDP is used by another program."; return 1; fi
        # Hysteria's client greets like a browser, which does not accept an Ed25519 certificate.
        make_certs "$CDIR" server p256 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    fi
    [[ ${P_VIA[$T_TYPE]} != salamander ]] || obfs=$(hysteria_secret obfs)
    hysteria_config "$(hysteria_secret auth)" "$obfs" "$CDIR" > "$CDIR/hysteria.yaml"
    # Hysteria asks its makers' server for new versions unless told not to.
    printf 'export HYSTERIA_DISABLE_UPDATE_CHECK=1 HYSTERIA_LOG_LEVEL=warn GOGC=50\nexec %q %s -c %q\n' "$HYSTERIA_BIN" "$mode" "$CDIR/hysteria.yaml" > "$CDIR/run"
    start_carrier || return 1
    if is_dialer; then up_wireguard "127.0.0.1:$T_RELAY" "$T_WGPORT"; else up_wireguard none "$T_WGPORT"; fi
}

# --- FRP and Rathole adapters: WireGuard's one UDP port carried over their TCP connection. Both are reverse proxies:
# the listening end receives WireGuard's packets on 127.0.0.1 and hands them to the dialing end's WireGuard. The
# listening end offers that one local port and nothing else, and only to a client holding the tunnel's secret.
# FRP (https://github.com/fatedier/frp) and rathole (https://github.com/rapiz1/rathole) are Apache-2.0 and are built
# unchanged from upstream source by tools/build-frp.sh and tools/build-rathole.sh.
FRP_VERSION=0.73.0 FRP_COMMIT=cf5e44eaebc896deb346bee2f5f5413f929ac9fb
FRP_RELEASE=frp-$FRP_VERSION
FRPS_BIN=$LIB_DIR/frps FRPC_BIN=$LIB_DIR/frpc
FRP_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/$FRP_RELEASE
declare -A FRPS_SHA=([amd64]=f08300ff53c0288c5f6b64099d09b7f9cde7d75f1fee3d0db85ee90644d2b5d4 [arm64]=eef1a1ae5e2dfde76fc1ec6932a781190bbb317f9d7c1873ddbfb00692931e05)
declare -A FRPC_SHA=([amd64]=67f52fcfe1825fc3d3a73fbc2c12b16f66e50e57e09f23533d39702d031610a4 [arm64]=7c216cb94c12ed529ee6d00de828a1d280dabe527bd79f1e10581e709df5ab88)
RATHOLE_VERSION=0.5.0 RATHOLE_COMMIT=a292f7ed5402f840415fc6a53827da2f34337856
RATHOLE_RELEASE=rathole-${RATHOLE_COMMIT:0:7}
RATHOLE_BIN=$LIB_DIR/rathole
RATHOLE_URL=https://github.com/mdjes/SUTAW-Gre/releases/download/$RATHOLE_RELEASE/rathole-linux
declare -A RATHOLE_SHA=([amd64]=1233264805000cb58d0c35975d57ff5b0449bb85428815534f635b0d6cf102a1 [arm64]=1a3f5717bc242553d4539b510b4691e396e6173a02303445b7ca7312d85cdeb6)

binary_ok() { [[ -x $1 && $(sha256sum "$1" | cut -d' ' -f1) == "${2:-none}" ]]; }
frp_ok() { binary_ok "$FRPS_BIN" "${FRPS_SHA[$(machine_arch)]:-}" && binary_ok "$FRPC_BIN" "${FRPC_SHA[$(machine_arch)]:-}"; }
rathole_ok() { binary_ok "$RATHOLE_BIN" "${RATHOLE_SHA[$(machine_arch)]:-}"; }
install_frps() { install_pinned frps "$FRPS_BIN" "$FRP_URL/frps-linux" "${FRPS_SHA[$(machine_arch)]:-}" "${1:-}"; }
install_frpc() { install_pinned frpc "$FRPC_BIN" "$FRP_URL/frpc-linux" "${FRPC_SHA[$(machine_arch)]:-}" "${1:-}"; }
install_rathole() { install_pinned rathole "$RATHOLE_BIN" "$RATHOLE_URL" "${RATHOLE_SHA[$(machine_arch)]:-}" "${1:-}"; }
# FRP is two programs. A local file is whichever of them its checksum says it is.
install_frp() {
    local file=${1:-} sum
    if [[ -z $file ]]; then install_frps && install_frpc; return; fi
    [[ -f $file ]] || die "No such file: $file"
    sum=$( { xz -dc "$file" 2>/dev/null || cat "$file"; } | sha256sum | cut -d' ' -f1)
    if [[ $sum == "${FRPC_SHA[$(machine_arch)]:-}" ]]; then install_frpc "$file"; else install_frps "$file"; fi
}

reverse_secret() { derive "sutaw-$1" auth | od -An -v -tx1 | tr -d ' \n'; }
rathole_private() { derive sutaw-rathole noise | base64 -w0; }

# frp_config SECRET DIR: what this end runs with.
frp_config() {
    if is_dialer; then
        cat <<CONF
serverAddr = "$T_REMOTE"
serverPort = $T_UDP
loginFailExit = false
[auth]
method = "token"
token = "$1"
additionalScopes = ["HeartBeats", "NewWorkConns"]
[transport]
protocol = "${P_VIA[$T_TYPE]}"
wireProtocol = "v2"
tcpMuxKeepaliveInterval = 10
[transport.tls]
enable = true
trustedCaFile = "$2/ca.crt"
serverName = "$T_PEER_IP"
[log]
level = "warn"
[[proxies]]
name = "wg"
type = "udp"
localIP = "127.0.0.1"
localPort = $T_WGPORT
remotePort = $T_RELAY
CONF
    else
        cat <<CONF
bindAddr = "$PUBLIC_IP"
bindPort = $T_UDP
proxyBindAddr = "127.0.0.1"
allowPorts = [{ single = $T_RELAY }]
maxPortsPerClient = 1
[auth]
method = "token"
token = "$1"
additionalScopes = ["HeartBeats", "NewWorkConns"]
[transport]
tcpMuxKeepaliveInterval = 10
[transport.tls]
force = true
certFile = "$2/leaf.crt"
keyFile = "$2/leaf.key"
[log]
level = "warn"
CONF
    fi
}
# rathole_config SECRET PRIVATE_KEY PUBLIC_KEY
rathole_config() {
    if is_dialer; then
        cat <<CONF
[client]
remote_addr = "$T_REMOTE:$T_UDP"
retry_interval = 2
[client.transport]
type = "noise"
[client.transport.noise]
remote_public_key = "$3"
[client.services.wg]
type = "udp"
token = "$1"
local_addr = "127.0.0.1:$T_WGPORT"
CONF
    else
        cat <<CONF
[server]
bind_addr = "$PUBLIC_IP:$T_UDP"
[server.transport]
type = "noise"
[server.transport.noise]
local_private_key = "$2"
[server.services.wg]
type = "udp"
token = "$1"
bind_addr = "127.0.0.1:$T_RELAY"
CONF
    fi
}
# The listening end's watch over its carrier, run next to it. WireGuard there sends first, and keeps an old session
# for two minutes after the dialing end is rebuilt unless data goes unanswered, so it pings across the tunnel. If
# nothing at all comes back for a minute, the carrier is stuck (rathole does not reopen a lost data connection, and
# its client can stop forwarding to a port that was briefly closed) and is restarted.
reverse_watch() {
    printf '(last= quiet=0; while sleep 5; do ping -n -q -c 1 -W 2 -I %q %q >/dev/null 2>&1\n' "$T_IF" "$T_PEER_TUN"
    printf 'rx=$(wg show %q transfer | cut -f2); if [[ $rx != "$last" ]]; then last=$rx quiet=0; elif (( ++quiet >= 10 )); then kill $$; exit; fi; done) &\n' "$T_IF"
}
# reverse_start COMMAND...: write the carrier's script from COMMAND's output, start it and bring WireGuard up.
reverse_start() {
    { is_dialer || reverse_watch; "$@"; } > "$CDIR/run"
    # Only the listening end sends first: the carrier takes its packets to the dialing end. That end's WireGuard is
    # listening before its carrier starts, so no packet meets a closed port.
    if is_dialer; then up_wireguard none "$T_WGPORT" && ip link set dev "$T_IF" up && start_carrier
    else start_carrier && up_wireguard "127.0.0.1:$T_RELAY" "$T_WGPORT"; fi
}
up_frp() {
    local bin
    new_carrier_dir
    if is_dialer; then
        bin=$FRPC_BIN
        make_certs "$CDIR" client 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    else
        bin=$FRPS_BIN
        if port_taken tcp "$T_UDP"; then warn "Port $T_UDP is used by another program."; return 1; fi
        make_certs "$CDIR" server 2> "$CDIR/openssl.log" || { warn 'Certificate generation failed.'; return 1; }
    fi
    frp_config "$(reverse_secret frp)" "$CDIR" > "$CDIR/frp.toml"
    chmod 600 "$CDIR/frp.toml"
    # frpc would take a proxy from the environment; the tunnel dials the other server itself.
    reverse_start printf 'unset http_proxy HTTP_PROXY\nexport GOGC=50\nexec %q -c %q\n' "$bin" "$CDIR/frp.toml"
}
up_rathole() {
    local key
    new_carrier_dir
    if ! is_dialer && port_taken tcp "$T_UDP"; then warn "Port $T_UDP is used by another program."; return 1; fi
    # Both ends derive the server's Noise key from the tunnel's secret, so the dialing end can pin it.
    key=$(rathole_private)
    rathole_config "$(reverse_secret rathole)" "$key" "$(wg_pub "$key")" > "$CDIR/rathole.toml"
    chmod 600 "$CDIR/rathole.toml"
    reverse_start printf 'export RUST_LOG=warn\nexec %q %q\n' "$RATHOLE_BIN" "$CDIR/rathole.toml"
}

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

# ---------------------------------------------------------------- deployment
write_units() {
    cat > "$UNIT_DIR/$SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre tunnels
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
Description=SUTAW-Gre agent (connects this node to the master panel)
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
    local id
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        if [[ -n $T_CTRL ]] || tunnel_agent_managed; then return 0; fi
    done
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
    candidate=$1 stage=${2:-} backup='' path='' old_active=0 old_enabled=0 old_timer=0 committed=0 stopped=0 live=0 id=''

    validate_core "$candidate" || die 'Invalid candidate script.'
    mkdir -p "$STATE" "$(dirname "$INSTALL_PATH")" /run/lock "$LIB_DIR"
    exec 8>/run/lock/sutaw-gre-deploy.lock; flock -w 60 8 || die 'Deployment busy.'
    backup=$(mktemp -d "$STATE/deploy.XXXXXX")
    paths=("$INSTALL_PATH" "$CONFIG" "$HELPER" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER")
    for path in "${paths[@]}"; do if [[ -f $path ]]; then cp -a "$path" "$backup/$(basename "$path")"; fi; done
    if [[ -d $CONF_DIR ]]; then cp -a "$CONF_DIR" "$backup/conf.d"; fi
    cp "$candidate" "$backup/candidate"
    # Another version: keep the old script and configs (one copy per version) so it can be put back by hand.
    if [[ -f $INSTALL_PATH ]]; then
        old=$(bash "$INSTALL_PATH" version 2>/dev/null || :)
        if [[ $old =~ ^[0-9.]+$ && $old != "$(bash "$backup/candidate" version)" ]]; then
            keep=$BACKUP_DIR/v$old
            (umask 077; mkdir -p "$keep"; cp -a "$INSTALL_PATH" "$keep/sutaw-gre.sh"
             if [[ -f $CONFIG ]]; then cp -a "$CONFIG" "$keep/"; fi; if [[ -d $CONF_DIR ]]; then cp -a "$CONF_DIR" "$keep/"; fi)
            log "Previous version and settings saved in $keep"
        fi
    fi
    systemctl is-active --quiet "$SERVICE" && old_active=1
    systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && old_enabled=1
    systemctl is-enabled --quiet "$TIMER" 2>/dev/null && old_timer=1
    rollback_deploy() {
        local rc=$? p
        trap - EXIT
        if (( committed == 0 && stopped == 1 )); then
            set +e
            warn 'Deployment failed; restoring previous files and service.'
            systemctl stop "$TIMER" "$HEALTH_SERVICE" 2>/dev/null
            if (( live == 0 )); then
                systemctl stop "$SERVICE" 2>/dev/null
                # Stop with the NEW stop logic first so new-style runtime is cleaned before the old version restarts.
                "$INSTALL_PATH" stop-runtime >/dev/null 2>&1
            fi
            for p in "${paths[@]}"; do
                if [[ -f $backup/$(basename "$p") ]]; then cp -a "$backup/$(basename "$p")" "$p"; else rm -f "$p"; fi
            done
            rm -rf "$CONF_DIR"; if [[ -d $backup/conf.d ]]; then cp -a "$backup/conf.d" "$CONF_DIR"; fi
            systemctl daemon-reload
            (( old_enabled )) && systemctl enable "$SERVICE" >/dev/null 2>&1
            if (( live )); then
                "$INSTALL_PATH" reconcile >/dev/null 2>&1 || systemctl restart "$SERVICE" || warn 'Old service failed to restart; inspect: journalctl -u sutaw-gre'
            elif (( old_active )); then systemctl reset-failed "$SERVICE"; systemctl start "$SERVICE" || warn 'Old service failed to restart; inspect: journalctl -u sutaw-gre'; fi
            (( old_timer )) && systemctl enable --now "$TIMER" >/dev/null 2>&1
            warn "Backup retained: $backup"
        elif (( committed == 1 )); then
            rm -rf "$backup"
        fi
        exit "$rc"
    }
    # Only tunnel settings change (same script, same server settings): the service keeps running and only the
    # changed tunnels are rebuilt.
    if [[ -n $stage ]] && (( old_active )) && [[ -f $STATE/active && -d $STATE/links ]] && cmp -s "$backup/candidate" "$INSTALL_PATH" &&
        { [[ ! -f $stage/sutaw-gre.conf ]] || cmp -s "$stage/sutaw-gre.conf" "$CONFIG"; }; then live=1; fi
    if [[ -f $CONFIG && $live == 0 ]]; then bash "$backup/candidate" cores-refresh || :; fi
    trap rollback_deploy EXIT
    stopped=1
    systemctl stop "$TIMER" "$HEALTH_SERVICE" 2>/dev/null || :
    if (( old_active && ! live )); then systemctl stop "$SERVICE" || :; fi
    install -m 0755 "$backup/candidate" "$INSTALL_PATH.new"
    mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    ln -sfn "$INSTALL_PATH" "$SHORTCUT"
    # Clean any runtime the stop above did not (v2/v3 runtime left up by an in-place file swap).
    (( live )) || "$INSTALL_PATH" stop-runtime >/dev/null
    bash "$INSTALL_PATH" emit-helper > "$HELPER.new"
    helper_changed=0
    cmp -s "$HELPER.new" "$HELPER" || helper_changed=1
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
    if [[ -f $UNIT_DIR/$CARRIER_UNIT ]]; then write_carrier_unit force; fi
    if [[ -f $PANEL_CONF ]]; then write_panel_unit; fi
    if "$INSTALL_PATH" has-agent; then write_agent_unit; else rm -f "$UNIT_DIR/$AGENT_SERVICE"; fi
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    systemctl enable "$SERVICE" >/dev/null 2>&1
    if (( live )); then "$INSTALL_PATH" reconcile; else systemctl start "$SERVICE"; fi
    systemctl enable --now "$TIMER" >/dev/null 2>&1
    if [[ -f $UNIT_DIR/$AGENT_SERVICE ]]; then systemctl enable --now "$AGENT_SERVICE" >/dev/null 2>&1 || warn 'Agent failed to start.'
    else systemctl disable --now "$AGENT_SERVICE" >/dev/null 2>&1 || :; fi
    committed=1
    # Running panel/agent keep the old code until restarted. --no-block: this deploy may be their own child.
    if (( helper_changed )); then systemctl --no-block try-restart "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :; fi
    if (( live )); then ok 'Saved. Only the changed tunnels were restarted.'
    else ok 'Deployment complete; tunnels started and health timer enabled.'; fi
)
check_config() {
    root; load_config
    local id lines='' t_all=0 peers='' nets='' raw='' lo hi s p
    for id in $(tunnel_ids); do
        load_tunnel "$id"
        [[ " $peers " != *" $T_PEER_IP "* ]] || die "Two tunnels use the same peer $T_PEER_IP."
        [[ $T_PEER_IP != "$PUBLIC_IP" ]] || die "Tunnel $id: peer equals this server."
        [[ " $nets " != *" ${T_LOCAL_TUN%.*} "* ]] || die "Tunnel $id: inner subnet already used."
        peers+=" $T_PEER_IP"; nets+=" ${T_LOCAL_TUN%.*}"
        [[ $T_VIA != "$PUBLIC_IP" ]] || die "Tunnel $id: the relay cannot be this server."
        # GRE and IPIP have no port, so two of them cannot share one relay address.
        if [[ -n $T_VIA && ${P_NET[$T_TYPE]} == @(gre|ipip) ]]; then
            [[ " $raw " != *" $T_VIA "* ]] || die "Tunnel $id: only one ${P_NAME[$T_TYPE]} tunnel can use the relay $T_VIA."
            raw+=" $T_VIA"
        fi
        [[ $ROLE == iran ]] || continue
        if is_forward "$T_TYPE"; then
            bh_ports >/dev/null || die "Tunnel $id: ${P_NAME[$T_TYPE]} needs a list of ports (at most $BACKHAUL_MAX_PORTS), not \"all\"."
            [[ " $SSH_PORT $EXCLUDE_TCP $PANEL_PORT " != *" $T_UDP "* ]] || die "Tunnel $id: tunnel port $T_UDP is reserved (SSH/panel/excluded)."
            lines+="$T_UDP $T_UDP $id"$'\n'
        fi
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

# ---------------------------------------------------------------- relay: this server only passes tunnels on
# Iran -> relay -> Foreign, and relays can be chained. Nothing is decrypted or stored here: addresses are rewritten,
# and only for the two servers named in each entry. A = the side towards Iran, B = the side towards Foreign.
RELAY_DIR=$CONF_DIR/relay
RELAY_SERVICE=sutaw-gre-relay.service
RELAY_CHECK=sutaw-gre-relay-check.service
RELAY_TIMER=sutaw-gre-relay-check.timer
C_R_PRE=SUTAWG_RPRE
C_R_POST=SUTAWG_RPOST
C_R_FWD=SUTAWG_RFWD

# SGV-<base64url("v|a|b|ports|panel_port|dns")>; ports: the tunnel port and the one protocol tests use, comma separated.
relay_decode() {
    local code=${1//[[:space:]]/} raw kind
    [[ $code =~ ^SGV-[A-Za-z0-9_-]{8,400}$ ]] || return 1
    raw=$(b64url_dec "${code#SGV-}") || return 1
    [[ $raw != *$'\n'* ]] || return 1
    IFS='|' read -r kind R_A R_B R_PORT R_PANEL R_DNS <<< "$raw"
    [[ $kind == v ]] && relay_valid
}
relay_valid() {
    local p
    R_PANEL=${R_PANEL#-}
    [[ $R_PORT =~ ^[0-9]+(,[0-9]+){0,3}$ ]] || return 1
    for p in ${R_PORT//,/ }; do valid_port "$p" || return 1; done
    valid_ip "$R_A" && valid_ip "$R_B" && [[ $R_A != "$R_B" ]] &&
        { [[ -z $R_PANEL ]] || valid_port "$R_PANEL"; } && [[ $R_DNS == yes || $R_DNS == no ]]
}
ports_overlap() { # LIST LIST
    local p
    for p in ${1//,/ }; do [[ ",$2," != *",$p,"* ]] || return 0; done
    return 1
}
relay_ids() {
    local f
    [[ -d $RELAY_DIR ]] || return 0
    for f in "$RELAY_DIR"/*.conf; do
        [[ -f $f ]] || continue
        f=${f##*/}; f=${f%.conf}
        if valid_id "$f"; then printf '%s\n' "$f"; fi
    done | sort -n
}
load_relay() {
    parse_kv "$RELAY_DIR/$1.conf" R_ A B ME PORT PANEL DNS
    relay_valid && valid_ip "$R_ME" || die "Relay entry $1 is not valid."
}
relay_clear() {
    remove_chain nat PREROUTING "$C_R_PRE" || :
    remove_chain nat POSTROUTING "$C_R_POST" || :
    remove_chain filter FORWARD "$C_R_FWD" || :
}
relay_dnat() { # FROM ME TO MATCH...
    local from=$1 me=$2 to=$3
    shift 3
    ipt -t nat -A "$C_R_PRE" -s "$from" -d "$me" "$@" -j DNAT --to-destination "$to"
}
relay_apply() {
    root
    relay_clear
    [[ -n $(relay_ids) ]] || return 0
    [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || sysctl -w net.ipv4.ip_forward=1 >/dev/null
    ipt -t nat -N "$C_R_PRE"; ipt -t nat -N "$C_R_POST"; ipt -N "$C_R_FWD"
    local id from to proto port other raw pairs=' '
    for id in $(relay_ids); do
        load_relay "$id"
        # GRE, IPIP and ping carry no port, so one address can pass them to one server only: the first entry gets them.
        raw=yes
        for other in $pairs; do
            [[ $other == "$R_A,$R_B" ]] || [[ ${other%,*} != "$R_A" && ${other#*,} != "$R_B" ]] || raw=no
        done
        # A second entry for the same two servers adds only its own ports.
        [[ $pairs != *" $R_A,$R_B "* ]] || raw=dup
        pairs+="$R_A,$R_B "
        for from in "$R_A" "$R_B"; do
            to=$R_B; [[ $from == "$R_A" ]] || to=$R_A
            for port in ${R_PORT//,/ }; do
                for proto in tcp udp; do relay_dnat "$from" "$R_ME" "$to" -p "$proto" --dport "$port"; done
            done
            [[ $R_DNS != yes ]] || relay_dnat "$from" "$R_ME" "$to" -p udp --dport 53
            if [[ $raw == yes ]]; then
                relay_dnat "$from" "$R_ME" "$to" -p 47
                relay_dnat "$from" "$R_ME" "$to" -p 4
                relay_dnat "$from" "$R_ME" "$to" -p icmp --icmp-type echo-request
            fi
            [[ $raw != dup ]] || continue
            ipt -t nat -A "$C_R_POST" -s "$from" -d "$to" -m conntrack --ctstate DNAT -j SNAT --to-source "$R_ME"
            ipt -A "$C_R_FWD" -s "$from" -d "$to" -j ACCEPT
        done
        # The other server reaches the panel the same way, so it can still be managed when the direct path is blocked.
        [[ -z $R_PANEL ]] || relay_dnat "$R_B" "$R_ME" "$R_A" -p tcp --dport "$R_PANEL"
    done
    ipt -t nat -I PREROUTING 1 -j "$C_R_PRE"
    ipt -t nat -I POSTROUTING 1 -j "$C_R_POST"
    ipt -I FORWARD 1 -j "$C_R_FWD"
}
relay_check() {
    root
    [[ -n $(relay_ids) ]] || return 0
    if ipt -t nat -C PREROUTING -j "$C_R_PRE" 2>/dev/null && ipt -t nat -C POSTROUTING -j "$C_R_POST" 2>/dev/null &&
        ipt -C FORWARD -j "$C_R_FWD" 2>/dev/null && [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]; then return 0; fi
    warn 'Relay rules are missing; adding them again.'
    relay_apply
}
write_relay_units() {
    cat > "$UNIT_DIR/$RELAY_SERVICE" <<EOF
[Unit]
Description=SUTAW Tunnel relay
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INSTALL_PATH relay-apply
ExecStop=$INSTALL_PATH relay-stop
[Install]
WantedBy=multi-user.target
EOF
    cat > "$UNIT_DIR/$RELAY_CHECK" <<EOF
[Unit]
Description=SUTAW Tunnel relay check
[Service]
Type=oneshot
ExecStart=$INSTALL_PATH relay-check
EOF
    cat > "$UNIT_DIR/$RELAY_TIMER" <<EOF
[Unit]
Description=SUTAW Tunnel relay periodic check
[Timer]
OnBootSec=1min
OnUnitInactiveSec=60s
Unit=$RELAY_CHECK
[Install]
WantedBy=timers.target
EOF
    chmod 644 "$UNIT_DIR/$RELAY_SERVICE" "$UNIT_DIR/$RELAY_CHECK" "$UNIT_DIR/$RELAY_TIMER"
}
relay_add() (
    root; deps; self_install
    local id new='' me ssh a b port panel dns p
    relay_decode "${1:-}" || die 'Invalid relay code. Copy the whole command from the panel.'
    a=$R_A b=$R_B port=$R_PORT panel=$R_PANEL dns=$R_DNS
    me=$(default_public_ip)
    valid_ip "$me" || die 'Could not find the public IPv4 of this server.'
    [[ $me != "$a" && $me != "$b" ]] || die 'Run this on the relay server, not on one of the two tunnel servers.'
    ssh=$(detect_ssh_port)
    for p in ${port//,/ } $panel; do [[ $p != "$ssh" && $p != 22 ]] || die "Port $p of this tunnel is the SSH port of this server."; done
    for id in $(relay_ids); do
        load_relay "$id"
        if ports_overlap "$R_PORT" "$port" && [[ $R_A == "$a" || $R_B == "$b" ]]; then
            [[ $R_A == "$a" && $R_B == "$b" ]] || die "Port $port is already relayed for other servers (entry $id)."
            new=$id
        fi
    done
    if [[ -z $new ]]; then
        for (( id=1; id<=250; id++ )); do [[ -e $RELAY_DIR/$id.conf ]] || { new=$id; break; }; done
    fi
    [[ -n $new ]] || die 'Too many relay entries.'
    write_kv "$RELAY_DIR/$new.conf" "A=$a" "B=$b" "ME=$me" "PORT=$port" "PANEL=$panel" "DNS=$dns"
    chmod 700 "$RELAY_DIR"
    write_relay_units
    systemctl daemon-reload
    systemctl enable "$RELAY_SERVICE" >/dev/null 2>&1
    systemctl restart "$RELAY_SERVICE" || die 'The relay rules could not be added; see: journalctl -u sutaw-gre-relay'
    systemctl enable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
    ok "Relay $new is on: $a <-> $me <-> $b (port $port${panel:+, panel port $panel})."
    log 'Now press "apply" for this route in the panel.'
)
relay_remove() (
    root; deps
    valid_id "${1:-}" && [[ -f $RELAY_DIR/$1.conf ]] || die 'Unknown relay entry (see: mdtun relay-list).'
    rm -f "${RELAY_DIR:?}/${1:?}.conf"
    if [[ -n $(relay_ids) ]]; then systemctl restart "$RELAY_SERVICE"
    else
        systemctl disable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
        systemctl disable --now "$RELAY_SERVICE" >/dev/null 2>&1 || :
        relay_clear
    fi
    ok "Relay entry $1 removed."
)
relay_list() {
    root
    local id
    [[ -n $(relay_ids) ]] || { warn 'This server relays nothing.'; return 0; }
    printf '%s%-4s %-16s %-16s %-7s %s%s\n' "$B" ID 'IRAN SIDE' 'FOREIGN SIDE' PORT 'PANEL PORT' "$N"
    for id in $(relay_ids); do
        load_relay "$id"
        printf '%-4s %-16s %-16s %-7s %s\n' "$id" "$R_A" "$R_B" "$R_PORT" "${R_PANEL:--}"
    done
}
remove_relay() {
    [[ -d $RELAY_DIR ]] || return 0
    systemctl disable --now "$RELAY_TIMER" >/dev/null 2>&1 || :
    systemctl disable --now "$RELAY_SERVICE" >/dev/null 2>&1 || :
    relay_clear
    rm -f "${UNIT_DIR:?}/${RELAY_SERVICE:?}" "${UNIT_DIR:?}/${RELAY_CHECK:?}" "${UNIT_DIR:?}/${RELAY_TIMER:?}"
    rm -rf "${CONF_DIR:?}/relay"
}
# via OTHER_SERVER_IP RELAY_IP|none: for the server whose panel link is also blocked.
via_cmd() (
    root; SUTAW_QUIET=1 load_config
    local id found=''
    valid_ip "${1:-}" || die 'Use: mdtun via OTHER_SERVER_IP RELAY_IP|none'
    for id in $(tunnel_ids); do
        SUTAW_QUIET=1 load_tunnel "$id"
        [[ $T_PEER_IP != "$1" ]] || found=$id
    done
    [[ -n $found ]] || die "No tunnel to $1 on this server."
    tunnel_set "$found" --via "${2:-}"
)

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
    local port user pass base hash auto=0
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
    user='admin'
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
    # New rules, so that an "all ports" tunnel stops forwarding the panel port.
    if systemctl is-active --quiet "$SERVICE"; then "$INSTALL_PATH" reconcile || systemctl restart "$SERVICE"; fi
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
    local name=''
    if openssl x509 -in "$CONF_DIR/web/cert.pem" -noout -checkend 0 >/dev/null 2>&1; then name=$(cat "$CONF_DIR/web/name" 2>/dev/null); fi
    printf '\n  %sURL:%s      https://%s:%s/%s/\n' "$B" "$N" "${name:-$PUBLIC_IP}" "$P_PORT" "$P_BASE"
    printf '  %sUser:%s     %s\n' "$B" "$N" "$P_USER"
    if [[ -z ${PANEL_PASS:-} && -f $STATE/panel-first-password ]]; then PANEL_PASS=$(cat "$STATE/panel-first-password"); fi
    if [[ -n ${PANEL_PASS:-} ]]; then printf '  %sPassword:%s %s%s%s  (shown again with: mdtun -> 3; new one: mdtun -> 4)\n' "$B" "$N" "$G" "$PANEL_PASS" "$N"; fi
    if [[ -n $name ]]; then printf '  %sTLS:%s      trusted certificate for %s\n\n' "$B" "$N" "$name"; return 0; fi
    printf '  %sTLS:%s      self-signed, SHA-256 %s\n' "$B" "$N" "$fp"
    printf '  %sYour browser will warn about the self-signed certificate. To remove the warning: mdtun -> 18%s\n\n' "$D" "$N"
}
# Trusted certificate from Let's Encrypt, for the public IP or a domain that points to it. Needs port 80 or 443 for a few seconds.
panel_cert() {
    root; [[ -f $PANEL_CONF ]] || die 'Panel not installed.'
    warn "The address is sent to Let's Encrypt and appears in public certificate logs; the secret panel path does not."
    python3 -I "$HELPER" webcert "${1:-}" || die 'No certificate was installed; the panel keeps working as before.'
    ok 'Trusted certificate installed; it renews itself while the panel runs.'; panel_info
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
    rm -f "$UNIT_DIR/$PANEL_SERVICE" "$PANEL_CONF" "$STATE/panel-first-password" "$CONF_DIR/panel.key" "$CONF_DIR/panel.crt" "$CONF_DIR/invites.json"; rm -rf "$CONF_DIR/web"
    systemctl daemon-reload
    if systemctl is-active --quiet "$SERVICE"; then "$INSTALL_PATH" reconcile || systemctl restart "$SERVICE"; fi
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
    if relay_only; then install_relay_script "$tmp"; else deploy "$tmp"; fi
)
upgrade_local() {
    local src
    src=$(source_file)
    [[ $src == "$INSTALL_PATH" ]] || import_cores "$(dirname "$src")/cores"
    if relay_only; then install_relay_script "$src"; else deploy "$src"; fi
}
# A server that only relays has no tunnel settings, so an update just replaces the script and re-adds the rules.
relay_only() { [[ ! -f $CONFIG && -n $(relay_ids) ]]; }
install_relay_script() {
    root; validate_core "$1" || die 'Invalid script.'
    install -m 0755 "$1" "$INSTALL_PATH.new"; mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    systemctl restart "$RELAY_SERVICE"
    ok "Relay updated to $(bash "$INSTALL_PATH" version)."
}
remove_all() {
    root; deps
    [[ ${1:-} == --yes ]] || confirm 'Remove SUTAW-Gre completely (all tunnels, panel, config)?' || return 0
    systemctl disable --now "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || :
    systemctl disable --now "$TIMER" 2>/dev/null || :
    systemctl stop "$HEALTH_SERVICE" 2>/dev/null || :
    systemctl stop "$SERVICE" 2>/dev/null || :
    stop_runtime
    remove_relay
    systemctl disable "$SERVICE" 2>/dev/null || :
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER" "$UNIT_DIR/$PANEL_SERVICE" "$UNIT_DIR/$AGENT_SERVICE" "$UNIT_DIR/$CARRIER_UNIT" "$CONFIG" "$INSTALL_PATH" "$SHORTCUT"
    rm -rf "$CONF_DIR" "$LIB_DIR" "$STATE" 2>/dev/null || :
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    ok 'Removed. Shared IPv4 forwarding and unrelated firewall rules were not touched.'
}
install_deps() {
    root
    command -v apt-get >/dev/null || die 'Debian/Ubuntu only.'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y iproute2 kmod iptables iputils-ping python3 curl ca-certificates util-linux openssl
}
banner() {
    printf '\n%s╔══════════════════════════════════════════════╗%s\n' "$C" "$N"
    printf '%s║%s  %sSUTAW Tunnel v%-6s%s  by MDJE              %s║%s\n' "$C" "$N" "$B" "$VERSION" "$N" "$C" "$N"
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
   4) Reset panel password            18) Remove the browser certificate warning
  ${B}Tunnels${N}
   5) List tunnels / join commands
   6) Add Foreign server (Iran only)
   7) Remove a tunnel
   8) Change ports of a tunnel        17) Change tunnel type
  ${B}Relay${N} (run on a third server that only passes a tunnel on)
  19) Add a relay (paste the code from the panel)   20) List / remove relays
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
        18) SUTAW_QUIET=1 load_config; ask p 'Domain that points to this server (empty: use the IP)' ''; panel_cert "$p";;
        5) root; SUTAW_QUIET=1 load_config; list_tunnels; [[ $ROLE == iran ]] && show_join_codes;;
        6) tunnel_add;; 7) tunnel_del;;
        8) SUTAW_QUIET=1 load_config; id=$(pick_tunnel ''); ask p 'New ports (e.g. 2050 2080:443, or all)' ''; tunnel_set_ports "$id" "$p";;
        17) SUTAW_QUIET=1 load_config; id=$(pick_tunnel ''); ask p "New type ($TYPES)" vxlan
            tunnel_set "$id" --type "$p"; warn 'The other server must use the same type (automatic when it is linked to the panel).';;
        9) live_test;; 10) status;; 11) probe_mtu;;
        19) ask p 'Relay code' ''; relay_add "$p";;
        20) relay_list; ask id 'Entry to remove (empty: none)' ''; [[ -z $id ]] || relay_remove "$id";;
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
  tunnel-add [--peer IP] [--ports "2050 2080:443 3000-3100|all"] [--name N]
             [--type T] [--udp-port P] [--yes]
  tunnel-set <id> [--type T] [--udp-port P] [--dial iran|foreign] [--domain D] [--mtu M] [--name N]
  types                        tunnel types and whether this server can run them
  type-install <type>          install what a tunnel type needs
  carrier-install [file]       install GOST (the wg-* carried types), also from a local file
  core-install <core> [file]   install gost, backhaul, backpack, xray, udp2raw, wireguard, openvpn or iodine (the first five also from a file)
  core-remove <core>           remove gost, backhaul, backpack, xray or udp2raw when no tunnel uses it
  tunnel-config <id>           show the Backhaul or REALITY config of a tunnel (secrets hidden)
  tunnel-enable <id> yes|no    resume / pause a tunnel
  tunnel-del <id> [--yes]      remove a tunnel
  tunnels | codes [id]         list tunnels / print join commands
  test [id | <code>]           live test: on Iran prints a code, on Foreign paste it
  status | mtu-test [id]
  tunnel-set <id> --share "2 3:2"|none --lb rr|source|standby   share this tunnel's ports with other servers
  relay-add <code> | relay-list | relay-remove <id>    this server as a relay
  via <other_server_ip> <relay_ip|none>                  reach the other server through a relay
  panel-install | panel-info | panel-passwd | panel-cert [domain] | panel-remove
  start | stop | restart | deps | update | upgrade-local | remove | version
EOF
}
show_types() {
    root
    local t st
    for t in $TYPES; do
        if type_supported "$t"; then st="${G}ready${N}"; elif type_supported "$t" --installable; then st="${Y}needs: ${P_DEPS[$t]}${N}"; else st="${D}not supported by this kernel${N}"; fi
        printf '  %-12s %-18s %s\n' "$t" "${P_NAME[$t]}" "$st"
    done
}

emit_helper() {
cat <<'SUTAW_PY_EOF'
#!/usr/bin/env python3
# SUTAW-Gre helper: live tunnel test, web panel with monitoring, node agent, invite redemption.
# Built from src/helper and src/web by tools/build.py.
HELPER_VERSION = "__VERSION__"

import base64
import email.message
import email.utils
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import signal
import smtplib
import socket
import sqlite3
import ssl
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG = os.environ.get("SUTAW_CONFIG", "/etc/sutaw-gre.conf")
CONF_DIR = os.environ.get("SUTAW_CONF_DIR", "/etc/sutaw-gre")
TUN_DIR = os.path.join(CONF_DIR, "tunnels")
PANEL_CONF = os.path.join(CONF_DIR, "panel.conf")
SETTINGS = os.path.join(CONF_DIR, "settings.json")
INVITES = os.path.join(CONF_DIR, "invites.json")
STATE = os.environ.get("SUTAW_STATE", "/var/lib/sutaw-gre")
CLI = os.environ.get("SUTAW_CLI", "/usr/local/sbin/sutaw-gre.sh")
RUN_DIR = os.environ.get("SUTAW_RUN", "/run/sutaw-gre")
UPDATE_URL = "https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
C_INPUT = "SUTAWG_IN"
AGENT_PORT = 7420
MOTHER_NET = "10.201"
TUN_PREFIX = "sgre"
PROBE_PREFIX = "sgpr"
TG_API = os.environ.get("SUTAW_TG_API", "https://api.telegram.org")
def is_forward(ttype):
    """Backhaul, BackPack and REALITY types forward ports themselves: no interface, no tunnel addresses, panel on Iran only."""
    return PROTOCOLS.get(ttype, {}).get("kind") in ("backhaul", "backpack", "reality")


# The delegated domain of a DNS tunnel (the shell checks the same pattern).
DOMAIN_RE = re.compile(r"([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}")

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
                    "agent_token": t.get("AGENT_TOKEN", ""), "ctrl": t.get("CTRL", ""),
                    "type": t.get("TYPE", "") or "gre", "udp_port": t.get("PORT", ""), "dial": t.get("DIAL", "") or "iran", "domain": t.get("DOMAIN", ""), "tune": t.get("TUNE", ""), "via": t.get("VIA", ""), "share": t.get("SHARE", ""), "lb": t.get("LB", "") or "rr", "allow": t.get("ALLOW", ""), "block": t.get("BLOCK", ""), "mtu": t.get("MTU", "") or "auto"})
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


def forward_info(iface):
    """(role, probe port, "tcp" or "udp") of a port-forwarding (Backhaul or REALITY) tunnel, else None. Written by the CLI."""
    try:
        with open(f"{RUN_DIR}/carriers/{iface}/forward") as f:
            role, port, proto = f.read().split()
        return role, int(port), proto
    except (OSError, ValueError):
        return None


def echo_stats(info, count, interval, timeout):
    """Round trips through a forwarding tunnel, in the shape of ping_stats. Only the Iran end can send them."""
    role, port, proto = info
    times = []
    if role == "iran":
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM if proto == "udp" else socket.SOCK_STREAM) as s:
                s.settimeout(max(timeout, 2))
                s.connect(("127.0.0.1", port))
                if proto == "tcp":
                    s.sendall(b"E")
                # The first exchange also pays for setting the connection up, so it is not counted.
                for i in range(count + 1):
                    msg = b"%08d" % i
                    start = time.monotonic()
                    s.send(msg)
                    got = b""
                    while msg not in got:
                        b = s.recv(64)
                        if not b:
                            raise OSError("closed")
                        got += b
                    if i:
                        times.append((time.monotonic() - start) * 1000)
                        time.sleep(interval)
                    s.settimeout(timeout)
        except OSError:
            pass
    avg = sum(times) / len(times) if times else None
    return {"loss": 100.0 * (count - len(times)) / count, "min": min(times) if times else None, "avg": avg,
            "max": max(times) if times else None,
            "jitter": (sum(abs(x - avg) for x in times) / len(times)) if times else None}


def ping_stats(target, count=10, interval=0.2, iface=None, timeout=1):
    forward = forward_info(iface) if iface else None
    if forward:   # no tunnel address to ping: measured through the tunnel's own probe port
        return echo_stats(forward, count, interval, timeout)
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


def iface_counters(iface):
    base = f"/sys/class/net/{iface}/statistics/"
    if not os.path.exists(base) and forward_info(iface):
        return acct_counters(iface)
    return {k: read_int(base + k) for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets")}


def acct_counters(iface):
    """Traffic of a forwarding tunnel, from the counting rules on its port (they reset when the tunnel restarts)."""
    out = {"rx_bytes": 0, "tx_bytes": 0, "rx_packets": 0, "tx_packets": 0}
    for table, chain, way in (("filter", C_INPUT, "rx"), ("mangle", "SUTAWG_MOUT", "tx")):
        try:
            rows = subprocess.run(["iptables", "-w", "10", "-t", table, "-nvxL", chain], capture_output=True, text=True, timeout=20).stdout
        except (OSError, subprocess.TimeoutExpired):
            continue
        for row in rows.splitlines():
            if f"/* acct-{iface} */" in row:
                packets, size = row.split()[:2]
                out[way + "_packets"] += int(packets)
                out[way + "_bytes"] += int(size)
    return out


def listening_ports(loopback=False):
    """Ports with a service reachable from outside. A forwarding tunnel dials 127.0.0.1, so it counts those too."""
    out = {"tcp": set(), "udp": set()}
    for proto in ("tcp", "udp"):
        for fam in ("", "6"):
            try:
                with open(f"/proc/net/{proto}{fam}") as f:
                    rows = f.read().splitlines()[1:]
            except OSError:
                continue
            for row in rows:
                p = row.split()
                addr, port = p[1].split(":")
                if p[3] != ("0A" if proto == "tcp" else "07"):
                    continue
                if not loopback and ((not fam and addr.endswith("7F")) or addr == "00000000000000000000000001000000"):
                    continue
                out[proto].add(int(port, 16))
    return {k: sorted(v) for k, v in out.items()}


def port_targets(ports):
    """[(iran_port, foreign_port)] of a port spec; a range is represented by its first port."""
    res = []
    for s in ([] if ports == "all" else ports.split()):
        m = re.fullmatch(r"(\d+)(?:([-:])(\d+))?", s)
        if m:
            a = int(m.group(1))
            res.append((a, int(m.group(3)) if m.group(2) == ":" else a))
    return res


def write_json(path, obj):
    tmp = f"{path}.{os.getpid()}.{threading.get_ident()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, path)


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


PROTOCOLS = {p["id"]: p for p in json.loads(r"""[{"id": "gre", "name": "GRE", "kind": "kernel", "dev": "gre", "net": "gre", "overhead": 24, "enc": false, "group": "kernel", "level": "stable", "deps": "", "fit": "کم‌ترین سربار و بیشترین سرعت، وقتی مسیر پروتکل ۴۷ را عبور می‌دهد.", "limit": "رمزنگاری ندارد و روی بعضی مسیرها فیلتر است."}, {"id": "gretap", "name": "GRETAP", "kind": "kernel", "dev": "gretap", "net": "gre", "overhead": 38, "enc": false, "group": "kernel", "level": "stable", "deps": "", "fit": "GRE در لایه‌ی ۲؛ برای مسیرهایی که GRE معمولی را بد مدیریت می‌کنند.", "limit": "همان پروتکل ۴۷ است؛ اگر GRE فیلتر باشد این هم وصل نمی‌شود."}, {"id": "ipip", "name": "IPIP", "kind": "kernel", "dev": "ipip", "net": "ipip", "overhead": 20, "enc": false, "group": "kernel", "level": "stable", "deps": "", "fit": "سبک‌ترین تانل؛ وقتی GRE بسته است ولی پروتکل ۴ باز است.", "limit": "رمزنگاری ندارد و بعضی دیتاسنترها پروتکل ۴ را عبور نمی‌دهند."}, {"id": "vxlan", "name": "VXLAN", "kind": "kernel", "dev": "vxlan", "net": "udp", "overhead": 50, "enc": false, "group": "kernel", "level": "stable", "deps": "", "fit": "تانل کرنلی روی UDP با یک جریان ثابت؛ انتخاب اول وقتی GRE بسته است.", "limit": "رمزنگاری ندارد و به باز بودن UDP نیاز دارد."}, {"id": "geneve", "name": "GENEVE", "kind": "kernel", "dev": "geneve", "net": "udp", "overhead": 50, "enc": false, "group": "kernel", "level": "stable", "deps": "", "fit": "جایگزین VXLAN با سربرگ متفاوت.", "limit": "رمزنگاری ندارد؛ پورت مبدأ آن متغیر است و بعضی فایروال‌ها نمی‌پذیرند."}, {"id": "gre-udp", "name": "GRE over UDP", "kind": "kernel", "dev": "gre", "net": "udp", "overhead": 32, "enc": false, "group": "kernel", "level": "stable", "deps": "", "encap": "fou", "proto": "47", "fit": "GRE روی مسیری که فقط UDP را عبور می‌دهد (FOU).", "limit": "رمزنگاری ندارد و ماژول fou کرنل را لازم دارد."}, {"id": "ipip-udp", "name": "IPIP over UDP", "kind": "kernel", "dev": "ipip", "net": "udp", "overhead": 28, "enc": false, "group": "kernel", "level": "stable", "deps": "", "encap": "fou", "proto": "4", "fit": "کم‌سربارترین تانل روی UDP (FOU).", "limit": "رمزنگاری ندارد و ماژول fou کرنل را لازم دارد."}, {"id": "gue", "name": "GUE", "kind": "kernel", "dev": "ipip", "net": "udp", "overhead": 32, "enc": false, "group": "kernel", "level": "stable", "deps": "", "encap": "gue", "fit": "تانل UDP با سربرگ GUE؛ جایگزین FOU.", "limit": "رمزنگاری ندارد و ماژول fou کرنل را لازم دارد."}, {"id": "wireguard", "name": "WireGuard", "kind": "wireguard", "net": "udp", "overhead": 60, "enc": true, "group": "encrypted", "level": "stable", "deps": "wireguard-tools", "fit": "تعادل خوب سرعت و امنیت؛ رمزنگاری داخل کرنل انجام می‌شود.", "limit": "الگوی ترافیک آن شناخته‌شده است و ممکن است در مسیر فیلتر شود."}, {"id": "openvpn-udp", "name": "OpenVPN UDP", "kind": "openvpn", "net": "udp", "overhead": 90, "enc": true, "group": "encrypted", "level": "stable", "deps": "openvpn", "dial": true, "fit": "رمزنگاری TLS با پوشش tls-crypt؛ وقتی WireGuard فیلتر است.", "limit": "در فضای کاربر اجرا می‌شود و CPU بیشتری می‌گیرد."}, {"id": "openvpn-tcp", "name": "OpenVPN TCP", "kind": "openvpn", "net": "tcp", "overhead": 90, "enc": true, "group": "encrypted", "level": "stable", "deps": "openvpn", "dial": true, "fit": "وقتی فقط TCP عبور می‌کند.", "limit": "TCP داخل TCP روی مسیری که بسته گم می‌کند کند می‌شود."}, {"id": "wg-tls", "name": "WireGuard + TLS", "kind": "carrier", "via": "tls", "net": "tcp", "overhead": 100, "enc": true, "group": "carrier", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "WireGuard داخل یک اتصال TLS با GOST؛ برای مسیرهایی که UDP بسته است.", "limit": "روی TCP است و با گم شدن بسته افت سرعت دارد."}, {"id": "wg-wss", "name": "WireGuard + WSS", "kind": "carrier", "via": "wss", "net": "tcp", "overhead": 100, "enc": true, "group": "carrier", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "WireGuard داخل وب‌سوکت امن؛ برای مسیرهایی که فقط ترافیک وب را عبور می‌دهند.", "limit": "سربار و مصرف CPU بیشتر از TLS ساده."}, {"id": "wg-quic", "name": "WireGuard + QUIC", "kind": "carrier", "via": "quic", "net": "udp", "overhead": 100, "enc": true, "group": "carrier", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "WireGuard داخل QUIC؛ برای مسیرهای پرتأخیر.", "limit": "به باز بودن UDP نیاز دارد و CPU زیادی می‌گیرد."}, {"id": "wg-kcp", "name": "WireGuard + KCP", "kind": "carrier", "via": "kcp", "net": "udp", "overhead": 100, "enc": true, "group": "carrier", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "انتقال مقاوم KCP برای مسیرهایی که بسته زیاد گم می‌شود.", "limit": "پهنای باند اضافه مصرف می‌کند."}, {"id": "wg-frp", "name": "WireGuard + FRP", "kind": "frp", "via": "tcp", "net": "tcp", "overhead": 100, "enc": true, "group": "reverse", "level": "beta", "deps": "wireguard-tools frp", "dial": true, "fit": "WireGuard داخل اتصال TLS ابزار FRP؛ برای مسیرهایی که UDP بسته است.", "limit": "روی TCP است و با گم شدن بسته افت سرعت دارد."}, {"id": "wg-frp-ws", "name": "WireGuard + FRP WebSocket", "kind": "frp", "via": "websocket", "net": "tcp", "overhead": 100, "enc": true, "group": "reverse", "level": "beta", "deps": "wireguard-tools frp", "dial": true, "fit": "FRP با ظاهر وب‌سوکت؛ وقتی فقط ترافیک وب عبور می‌کند.", "limit": "آدرس وب‌سوکت آن مخصوص FRP و قابل شناسایی است."}, {"id": "wg-rathole", "name": "WireGuard + Rathole", "kind": "rathole", "via": "noise", "net": "tcp", "overhead": 100, "enc": true, "group": "reverse", "level": "beta", "deps": "wireguard-tools rathole", "dial": true, "fit": "WireGuard داخل Rathole با رمز Noise؛ سبک و بدون دست‌دادن TLS که شناسایی شود.", "limit": "روی TCP است و با گم شدن بسته افت سرعت دارد."}, {"id": "wg-hy2", "name": "WireGuard + Hysteria 2", "kind": "hysteria", "via": "quic", "net": "udp", "overhead": 150, "enc": true, "group": "hysteria", "level": "beta", "deps": "wireguard-tools hysteria", "dial": true, "fit": "WireGuard داخل QUIC با Hysteria 2؛ برای مسیرهای پرتأخیر یا با بسته‌ی گمشده.", "limit": "روی UDP است؛ اگر مسیر UDP را ببندد وصل نمی‌شود."}, {"id": "wg-hy2-obfs", "name": "WireGuard + Hysteria 2 (Salamander)", "kind": "hysteria", "via": "salamander", "net": "udp", "overhead": 150, "enc": true, "group": "hysteria", "level": "beta", "deps": "wireguard-tools hysteria", "dial": true, "fit": "مثل Hysteria 2، ولی بسته‌ها شبیه داده‌ی تصادفی‌اند نه QUIC؛ برای مسیرهایی که QUIC را می‌بندند.", "limit": "اگر مسیر کل UDP را ببندد کمکی نمی‌کند."}, {"id": "wg-tcp", "name": "WireGuard + TCP", "kind": "carrier", "via": "tcp", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "ساده‌ترین راه روی TCP با کمترین سربار، وقتی UDP بسته است.", "limit": "لایه‌ی پوشاننده ندارد و فیلتر هوشمند می‌تواند WireGuard را داخل آن تشخیص دهد."}, {"id": "wg-ws", "name": "WireGuard + WebSocket", "kind": "carrier", "via": "ws", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "شبیه ترافیک وب ساده (HTTP). برای مسیرهایی که فقط وب باز است؛ پورت 80 را امتحان کنید.", "limit": "رمز TLS ندارد، پس محتوای وب‌سوکت قابل بررسی است."}, {"id": "wg-h2", "name": "WireGuard + HTTP/2", "kind": "carrier", "via": "h2", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "داخل HTTP/2 روی TLS؛ شبیه سایت‌های امروزی. پورت 443 را امتحان کنید.", "limit": "روی TCP است و با گم شدن بسته افت سرعت دارد."}, {"id": "wg-grpc", "name": "WireGuard + gRPC", "kind": "carrier", "via": "grpc", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "شبیه ارتباط سرویس‌های ابری (gRPC) روی TLS.", "limit": "سربار بیشتری از TLS ساده دارد."}, {"id": "wg-ssh", "name": "WireGuard + SSH", "kind": "carrier", "via": "ssh", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "داخل یک اتصال SSH، که معمولاً برای مدیریت سرورها باز می‌ماند.", "limit": "از TCP ساده کندتر است و پورت SSH خود سرور را نمی‌توان به آن داد."}, {"id": "wg-ohttp", "name": "WireGuard + HTTP obfs", "kind": "carrier", "via": "ohttp", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "ابتدای اتصال را شبیه یک درخواست HTTP می‌کند؛ سبک‌تر از وب‌سوکت.", "limit": "فقط ظاهر ساده‌ای دارد و بازرسی عمیق آن را می‌شناسد."}, {"id": "wg-otls", "name": "WireGuard + TLS obfs", "kind": "carrier", "via": "otls", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "ظاهر دست‌دادن TLS بدون گواهی؛ وقتی TLS واقعی مسدود یا دستکاری می‌شود.", "limit": "TLS واقعی نیست و بازرسی دقیق آن را می‌شناسد."}, {"id": "wg-phts", "name": "WireGuard + HTTPS poll", "kind": "carrier", "via": "phts", "net": "tcp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "فقط درخواست‌های معمولی HTTPS، بدون Upgrade؛ وقتی وب‌سوکت و HTTP/2 بسته‌اند.", "limit": "سربار و تاخیر بیشتری دارد."}, {"id": "wg-icmp", "name": "WireGuard + ICMP", "kind": "carrier", "via": "icmp", "net": "icmp", "overhead": 100, "enc": true, "group": "emergency", "level": "beta", "deps": "wireguard-tools gost", "dial": true, "fit": "داخل بسته‌های پینگ؛ وقتی TCP و UDP بسته‌اند ولی پینگ می‌رسد.", "limit": "کندتر است و بعضی دیتاسنترها ICMP را محدود می‌کنند."}, {"id": "dns", "name": "DNS (iodine)", "kind": "dns", "net": "dns", "overhead": 370, "enc": false, "group": "emergency", "level": "beta", "deps": "iodine", "dial": true, "fit": "آخرین راه: داده داخل پرس‌وجوی DNS می‌رود. با دامنه‌ای که NS آن سرور خارج است، از DNS داخلی هم رد می‌شود.", "limit": "بسیار کند و بدون رمزنگاری است. پورت 53 سرور شنونده باید آزاد و از بیرون باز باشد."}, {"id": "reality", "name": "REALITY", "kind": "reality", "via": "tcp", "net": "tcp", "overhead": 0, "enc": true, "group": "stealth", "level": "beta", "deps": "", "fit": "اتصال دو سرور شبیه بازدید HTTPS از یک سایت معروف دیده می‌شود؛ برای مسیرهایی که تانل‌ها را شناسایی و می‌بندند. TCP و UDP هر دو رد می‌شوند.", "limit": "پورت‌فوروارد است و آی‌پی داخلی نمی‌سازد. سرور خارج باید به سایت پوششی دسترسی داشته باشد. پورت 443 طبیعی‌تر است."}, {"id": "wg-fake", "name": "WireGuard + FakeTCP", "kind": "faketcp", "net": "tcp", "overhead": 160, "enc": true, "group": "stealth", "level": "beta", "deps": "wireguard-tools udp2raw", "dial": true, "fit": "وقتی UDP بسته است: بسته‌ها شبیه TCP دیده می‌شوند ولی مثل UDP رفتار می‌کنند، پس کندی TCP داخل TCP را ندارد.", "limit": "فایروال‌هایی که حالت اتصال TCP را دقیق دنبال می‌کنند ممکن است آن را ببندند."}, {"id": "bh-tcp", "name": "Backhaul TCP", "kind": "backhaul", "via": "tcp", "net": "tcp", "overhead": 0, "enc": false, "group": "backhaul", "level": "beta", "deps": "", "fit": "پورت‌فوروارد مستقیم با بیشترین سادگی؛ تنها حالت Backhaul که TCP و UDP را با هم می‌برد.", "limit": "رمزنگاری ندارد و TUN/آی‌پی داخلی نمی‌سازد."}, {"id": "bh-tcpmux", "name": "Backhaul TCPMUX", "kind": "backhaul", "via": "tcpmux", "net": "tcp", "overhead": 0, "enc": false, "group": "backhaul", "level": "beta", "deps": "", "fit": "تعداد زیاد اتصال کوتاه؛ چند Stream روی هر اتصال.", "limit": "فقط TCP. رمزنگاری ندارد."}, {"id": "bh-ws", "name": "Backhaul WebSocket", "kind": "backhaul", "via": "ws", "net": "tcp", "overhead": 0, "enc": false, "group": "backhaul", "level": "beta", "deps": "", "fit": "وقتی فقط ترافیک شبیه وب رد می‌شود.", "limit": "فقط TCP. رمزنگاری ندارد."}, {"id": "bh-wsmux", "name": "Backhaul WebSocket Mux", "kind": "backhaul", "via": "wsmux", "net": "tcp", "overhead": 0, "enc": false, "group": "backhaul", "level": "beta", "deps": "", "fit": "WebSocket برای اتصال‌های زیاد.", "limit": "فقط TCP. رمزنگاری ندارد."}, {"id": "bh-wss", "name": "Backhaul WebSocket TLS", "kind": "backhaul", "via": "wss", "net": "tcp", "overhead": 0, "enc": true, "group": "backhaul", "level": "beta", "deps": "", "fit": "WebSocket داخل TLS.", "limit": "فقط TCP. کلید سرور ایران بررسی می‌شود؛ هر دو سرور را آپدیت کنید (اول ایران)."}, {"id": "bh-wssmux", "name": "Backhaul WebSocket TLS Mux", "kind": "backhaul", "via": "wssmux", "net": "tcp", "overhead": 0, "enc": true, "group": "backhaul", "level": "beta", "deps": "", "fit": "WebSocket داخل TLS برای اتصال‌های زیاد.", "limit": "فقط TCP. کلید سرور ایران بررسی می‌شود؛ هر دو سرور را آپدیت کنید (اول ایران)."}, {"id": "bh-udp", "name": "Backhaul UDP", "kind": "backhaul", "via": "udp", "net": "udp", "overhead": 0, "enc": false, "group": "backhaul", "level": "beta", "deps": "", "fit": "فقط برای سرویس‌های UDP، وقتی مسیر UDP باز است.", "limit": "فقط UDP. رمزنگاری ندارد."}, {"id": "bp-stealth", "name": "BackPack Stealth", "kind": "backpack", "via": "stealth", "net": "tcp", "overhead": 0, "enc": true, "group": "backpack", "level": "beta", "deps": "", "fit": "TCP با رمزنگاری Noise بدون امضای قابل تشخیص؛ TCP و UDP هر دو رد می‌شوند.", "limit": "پورت‌فوروارد است و آی‌پی داخلی نمی‌سازد. هر دو سرور باید 6.4 یا تازه‌تر باشند."}, {"id": "bp-wssmux", "name": "BackPack WSS Mux", "kind": "backpack", "via": "wssmux", "net": "tcp", "overhead": 0, "enc": true, "group": "backpack", "level": "beta", "deps": "", "fit": "داخل TLS و وب‌سوکت با اثر انگشت مرورگر؛ اتصال‌های زیاد روی چند اتصال.", "limit": "پورت‌فوروارد است و آی‌پی داخلی نمی‌سازد. هر دو سرور باید 6.4 یا تازه‌تر باشند."}, {"id": "bp-kcp", "name": "BackPack KCP + FEC", "kind": "backpack", "via": "kcp", "net": "udp", "overhead": 0, "enc": true, "group": "backpack", "level": "beta", "deps": "", "fit": "برای مسیر پرتلفات: بسته‌ی گم‌شده بدون ارسال دوباره ترمیم می‌شود.", "limit": "پورت‌فوروارد است. روی UDP کار می‌کند؛ اگر مسیر UDP را می‌بندد وصل نمی‌شود."}, {"id": "bp-quic", "name": "BackPack QUIC", "kind": "backpack", "via": "quic", "net": "udp", "overhead": 0, "enc": true, "group": "backpack", "level": "beta", "deps": "", "fit": "QUIC با TLS 1.3؛ روی مسیری که UDP باز است.", "limit": "پورت‌فوروارد است. روی UDP کار می‌کند؛ اگر مسیر UDP را می‌بندد وصل نمی‌شود."}]""")}
TYPES = tuple(PROTOCOLS)
BACKHAUL = json.loads(r"""{"params": [{"key": "pool", "toml": "connection_pool", "side": "client", "mux": false, "tcp_only": false, "min": 1, "max": 128, "def": 8, "name": "Connection Pool", "help": "اتصال‌های آماده از سرور خارج. خود Backhaul در شلوغی آن را بیشتر می‌کند."}, {"key": "aggressive", "toml": "aggressive_pool", "side": "client", "mux": false, "tcp_only": false, "min": 0, "max": 1, "def": 0, "bool": true, "name": "Aggressive Pool", "help": "Pool زودتر و بیشتر بزرگ می‌شود."}, {"key": "retry", "toml": "retry_interval", "side": "client", "mux": false, "tcp_only": false, "min": 1, "max": 60, "def": 3, "name": "Retry Interval (ثانیه)", "help": "فاصله‌ی تلاش دوباره برای وصل شدن."}, {"key": "dial", "toml": "dial_timeout", "side": "client", "mux": false, "tcp_only": true, "min": 1, "max": 60, "def": 10, "name": "Dial Timeout (ثانیه)", "help": "مهلت برقراری هر اتصال."}, {"key": "keepalive", "toml": "keepalive_period", "side": "both", "mux": false, "tcp_only": true, "min": 5, "max": 600, "def": 75, "name": "TCP KeepAlive (ثانیه)", "help": "فاصله‌ی بررسی زنده بودن اتصال."}, {"key": "nodelay", "toml": "nodelay", "side": "both", "mux": false, "tcp_only": true, "min": 0, "max": 1, "def": 0, "bool": true, "name": "TCP_NODELAY", "help": "بسته‌های کوچک بدون مکث فرستاده می‌شوند."}, {"key": "heartbeat", "toml": "heartbeat", "side": "server", "mux": false, "tcp_only": false, "min": 5, "max": 300, "def": 40, "name": "Heartbeat (ثانیه)", "help": "ضربان کانال کنترل."}, {"key": "channel", "toml": "channel_size", "side": "server", "mux": false, "tcp_only": false, "min": 128, "max": 65536, "def": 2048, "name": "Channel Size", "help": "اتصال‌هایی که می‌توانند هم‌زمان منتظر بمانند."}, {"key": "mux_con", "toml": "mux_con", "side": "server", "mux": true, "tcp_only": true, "min": 1, "max": 256, "def": 8, "name": "Mux Concurrency", "help": "حداکثر Stream روی هر اتصال. عدد بزرگ یعنی گم شدن یک بسته، Streamهای بیشتری را معطل می‌کند."}, {"key": "mux_ver", "toml": "mux_version", "side": "both", "mux": true, "tcp_only": true, "min": 1, "max": 2, "def": 1, "name": "Mux Version", "help": "نسخه‌ی SMUX."}, {"key": "frame", "toml": "mux_framesize", "side": "both", "mux": true, "tcp_only": true, "min": 4096, "max": 65535, "def": 32768, "name": "Mux Frame Size", "help": "اندازه‌ی هر قاب (بایت)."}, {"key": "recvbuf", "toml": "mux_recievebuffer", "side": "both", "mux": true, "tcp_only": true, "min": 262144, "max": 33554432, "def": 4194304, "name": "Mux Receive Buffer", "help": "حافظه‌ی دریافت هر اتصال (بایت)."}, {"key": "streambuf", "toml": "mux_streambuffer", "side": "both", "mux": true, "tcp_only": true, "min": 4096, "max": 16777216, "def": 65536, "name": "Mux Stream Buffer", "help": "حافظه‌ی هر Stream (بایت). روی مسیر دور، عدد بزرگ‌تر سرعت هر اتصال را بیشتر می‌کند."}], "profiles": [{"id": "balanced", "name": "متعادل", "fit": "مقادیر پیش‌فرض خود Backhaul.", "set": {}}, {"id": "light", "name": "سبک", "fit": "VPS کوچک؛ حافظه و اتصال کمتر.", "set": {"pool": 4, "mux_con": 4, "channel": 1024, "recvbuf": 2097152}}, {"id": "speed", "name": "سرعت بالا", "fit": "سرور قوی و پهنای باند زیاد.", "set": {"pool": 16, "recvbuf": 8388608, "streambuf": 1048576}}, {"id": "concurrency", "name": "کاربر زیاد", "fit": "اتصال هم‌زمان زیاد.", "set": {"pool": 24, "aggressive": 1, "mux_con": 16, "channel": 4096}}, {"id": "latency", "name": "مسیر دور", "fit": "تأخیر زیاد؛ Buffer بزرگ‌تر و حافظه‌ی بیشتر.", "set": {"pool": 16, "aggressive": 1, "recvbuf": 8388608, "streambuf": 2097152}}]}""")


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
                    "--dport", str(port), "-m", "comment", "--comment", "sutaw-test", "-j", "ACCEPT"]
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
        if self.as_json:
            print(json.dumps({"step": self.checks[-1]}), flush=True)
        else:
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
            self.step("Tunnel ping (ICMP)", "fail", "no reply through the tunnel")
        else:
            st = "ok" if p["loss"] <= 2 else "warn"
            self.step("Tunnel ping (ICMP)", st, f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")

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
        """Real user path: Internet -> Iran public IP:port -> tunnel -> this server."""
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


def engine_connected(name, folder="/run/backpack"):
    """What a BackPack engine says about its control connection, asked on its local status socket."""
    try:
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(3)
            sock.connect(f"{folder}/{name}.sock")
            sock.sendall(b'{"op":"status"}\n')
            with sock.makefile("rb") as f:
                answer = json.loads(f.readline())
        return bool(answer["ok"] and answer["body"]["connected"])
    except (OSError, ValueError, KeyError, TypeError):
        return False


def warn(msg):
    print(f"{YELLOW}[!]{RESET} {msg}", file=sys.stderr)


def die(msg):
    print(f"{RED}[x]{RESET} {msg}", file=sys.stderr)
    sys.exit(1)


# ------------------------------------------------------------------ invite redemption
def pinned_request(host, port, fp, path, obj, headers=None, timeout=240, connect_timeout=15, ca=None):
    """POST JSON over TLS to a panel whose certificate SHA-256 is pinned by the join code. Raises on any failure."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # verified below by pinned SHA-256 fingerprint from the code
    body = json.dumps(obj).encode()
    extra = "".join(f"{k}: {v}\r\n" for k, v in (headers(body) if headers else {}).items())
    with socket.create_connection((host, int(port)), timeout=connect_timeout) as raw:
        with ctx.wrap_socket(raw) as s:
            if not hmac.compare_digest(hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest(), fp):
                raise RuntimeError("Panel certificate does not match the code (possible interception).")
            s.settimeout(timeout)
            s.sendall(f"POST {path} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\n{extra}"
                      f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)
            data = b""
            while True:
                b = s.recv(65536)
                if not b:
                    break
                data += b
    try:
        res = json.loads(data.partition(b"\r\n\r\n")[2].decode())
    except ValueError:
        raise RuntimeError("Unexpected response from panel.") from None
    if not res.get("ok"):
        raise RuntimeError("Panel refused: " + str(res.get("error", "unknown error")))
    return res


def pinned_post(host, port, fp, path, obj):
    try:
        return pinned_request(host, port, fp, path, obj)
    except (OSError, RuntimeError) as e:
        die(str(e))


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
    ttype = res.get("type") if res.get("type") in TYPES else "gre"
    udp = str(res.get("udp_port") or "")
    print(res["itun"], res["ftun"], res["agent_token"], name, ttype, udp if udp.isdigit() else "")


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
        raise RuntimeError(res.get("error") or "سرور مقابل بدون توضیح رد کرد")
    return res


def cli_run(*args, timeout=240):
    r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout, env=dict(os.environ, TERM="dumb"))
    msg = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + "\n" + r.stderr).strip()
    if r.returncode and not msg:
        msg = f"[x] {args[0]} failed with exit code {r.returncode} and printed nothing"
    return r.returncode, r.stdout.strip(), msg


def telegram_send(token, chat, text, timeout=10):
    data = urllib.parse.urlencode({"chat_id": chat, "text": text, "disable_web_page_preview": "true"}).encode()
    try:
        with urllib.request.urlopen(f"{TG_API}/bot{token}/sendMessage", data, timeout=timeout) as r:
            return bool(json.load(r).get("ok"))
    except urllib.error.HTTPError as e:
        # Telegram answered: a wrong token or chat id is a settings mistake, not a network problem.
        try:
            why = json.load(e).get("description", "")
        except ValueError:
            why = ""
        raise ValueError(f"Telegram: {why or e.code}") from None


def spawn_cli(*args):
    """Start a CLI action that may restart this very service, detached from it."""
    subprocess.Popen([CLI] + list(args), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def supported_types():
    """(usable now, usable after installing packages)"""
    try:
        d = json.loads(subprocess.run([CLI, "types-json"], capture_output=True, text=True, timeout=60).stdout)
        return [x for x in TYPES if x in d["ready"]], [x for x in TYPES if x in d["installable"]]
    except (ValueError, KeyError, OSError, subprocess.TimeoutExpired):
        return [], []


def run_test_client(code, on_update, on_start=None):
    """Run the live-test client and report each finished step: on_update(steps, result, error)."""
    steps, result = [], None
    p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testclient", code, "--json"],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if on_start:
        on_start(p)
    killer = threading.Timer(240, p.kill)
    killer.start()
    try:
        for line in p.stdout:
            if not line.startswith("{"):
                continue
            d = json.loads(line)
            if "step" in d:
                steps.append(d["step"])
                on_update(steps, None, None)
            else:
                result = d
        err = re.sub(r"\x1b\[[0-9;]*m", "", p.stderr.read()).strip()
        p.wait()
    finally:
        killer.cancel()
    on_update(steps, result, None if result else (err or "test client stopped"))


class Node:
    """Node side: keeps an outbound HTTPS link to the master panel for every tunnel that has a control address.

    The link does not run through the tunnel, so a blocked tunnel can still be diagnosed and repaired.
    """
    HOLD = 12

    def __init__(self):
        self.lock = threading.Lock()
        self.threads = {}
        self.tests, self.test_procs = {}, {}
        self.jobs = {}
        self.probes = {}
        self.sys, self.sys_at, self.cpu = {}, 0, None
        self.types, self.installable = supported_types()

    def handle(self, t, req):
        cmd = req.get("cmd")
        role = load_global()["role"]
        if cmd == "status":
            return {"version": HELPER_VERSION, "ports": t["ports"], "public_ip": load_global()["public_ip"],
                    "hostname": socket.gethostname()}
        if cmd == "set_ports":
            ports = str(req.get("ports", "")).strip()
            rc, _, msg = cli_run("tunnel-set-ports", str(t["id"]), ports, "--check")
            if rc != 0:
                raise ValueError(re.sub(r"^Tunnel \d+: ", "", last_error(msg)))
            self.later("tunnel-set-ports", str(t["id"]), ports)
            return {}
        if cmd == "set_ctrl":
            rc, _, msg = cli_run("tunnel-set", str(t["id"]), "--ctrl", str(req.get("ctrl", "")))
            if rc != 0:
                raise ValueError(last_error(msg))
            return {}
        if cmd == "repair":
            self.later("tunnel-set", str(t["id"]), "--mtu", t["mtu"])
            return {}
        if cmd == "prepare":
            self.prepare(t["id"], [x for x in req.get("types") or [] if x in TYPES])
            return {}
        if cmd == "probe_up":
            self.probe_down(t)
            rc, _, msg = cli_run("probe-up", str(t["id"]), str(req.get("type", "")), timeout=60)
            if rc != 0:
                raise ValueError(last_error(msg))
            if not is_forward(req.get("type")):   # a forwarding tunnel brings its own
                self.probes[t["id"]] = ProbeServer(probe_net(t)[0])
            return {}
        if cmd == "probe_down":
            self.probe_down(t)
            return {}
        if cmd == "nettool":
            return run_nettool(str(req.get("tool", "")), req.get("host"), int(req.get("port") or 0))
        if cmd == "remove":
            self.later("tunnel-del", str(t["id"]), "--yes")
            return {}
        if cmd == "update":
            spawn_cli("update", "--yes")
            return {}
        if cmd == "acme":
            code, head, data = acme_http("HEAD" if req.get("method") == "HEAD" else "POST" if req.get("body") else "GET", str(req.get("url", "")), str(req["body"]).encode() if req.get("body") else None)
            return {"code": code, "headers": head, "data": base64.b64encode(data).decode()}
        if cmd == "telegram":
            return {"sent": telegram_send(str(req.get("token", "")), str(req.get("chat", "")), str(req.get("text", ""))[:3500])}
        if cmd == "test_start" and role == "iran":
            return {"code": start_test_server(t["id"])}
        if cmd == "test_run" and role == "foreign":
            code = str(req.get("code", ""))
            if parse_test_code(code)["itun"] != t["peer_tun"]:
                raise ValueError("test code is for another tunnel")
            with self.lock:
                # The panel runs one test at a time, so a running one was left behind by a panel restart.
                old = self.test_procs.pop(t["id"], None)
                if old:
                    old.kill()
                self.tests[t["id"]] = {"state": "running", "steps": [], "code": code}
            threading.Thread(target=self.run_test, args=(t["id"], code), daemon=True).start()
            return {}
        raise ValueError("unknown command")

    @staticmethod
    def later(*args):
        # Changes restart the tunnel (possibly this very connection), so they run after the reply is sent.
        def go():
            time.sleep(1.5)
            cli_run(*args)
        threading.Thread(target=go, daemon=True).start()

    def probe_down(self, t):
        srv = self.probes.pop(t["id"], None)
        if srv:
            srv.close()
        cli_run("probe-down", str(t["id"]), timeout=60)

    def prepare(self, tid, types):
        """Install what the given types need. Takes minutes on a slow mirror, so the master follows it in the reports."""
        job = self.jobs.get(tid)
        if job and job["state"] == "running":
            return
        job = self.jobs[tid] = {"state": "running", "errors": {}}

        def go():
            for x in types:
                try:
                    rc, _, msg = cli_run("type-install", x, timeout=900)
                    if rc != 0:
                        job["errors"][x] = last_error(msg)
                except Exception as e:
                    job["errors"][x] = str(e)
            self.types, self.installable = supported_types()
            job["state"] = "done"
        threading.Thread(target=go, daemon=True).start()

    def system(self):
        if time.time() - self.sys_at > 10:
            now = cpu_times()
            self.sys = dict(system_info(), cpu=cpu_percent(self.cpu, now))
            self.cpu, self.sys_at = now, time.time()
        return self.sys

    def run_test(self, tid, code):
        def update(steps, result, error):
            state = "done" if result else "error" if error else "running"
            with self.lock:
                if self.tests.get(tid, {}).get("code") == code:    # not replaced by a newer test
                    self.tests[tid] = {"state": state, "steps": list(steps), "result": result, "error": error, "code": code}

        def started(p):
            with self.lock:
                if self.tests.get(tid, {}).get("code") == code:
                    self.test_procs[tid] = p
                else:
                    p.kill()
        try:
            run_test_client(code, update, started)
        except Exception as e:
            update([], None, str(e))

    def report(self, t):
        c = iface_counters(t["iface"])
        test = self.tests.get(t["id"])
        return {"version": HELPER_VERSION, "hostname": socket.gethostname(), "types": self.types, "installable": self.installable,
                "sys": self.system(), "job": self.jobs.get(t["id"]), "dial": t["dial"], "domain": t["domain"], "tune": t["tune"], "via": t["via"],
                "type": t["type"], "udp_port": t["udp_port"], "mtu": t["mtu"], "ports": t["ports"],
                "iface": c["rx_bytes"] is not None, "counters": c, "iface_mtu": read_int(f"/sys/class/net/{t['iface']}/mtu"),
                "listen": listening_ports(is_forward(t["type"])) if load_global()["role"] == "foreign" else None,
                "test": {k: v for k, v in test.items() if k != "code"} if test else None}

    def reconcile(self, t, want, memo):
        """The master's settings win: bring this end to the same type, UDP port and MTU."""
        args = []
        if want.get("type") in TYPES and want["type"] != t["type"]:
            args += ["--type", want["type"]]
        if str(want.get("udp_port", "")) != t["udp_port"]:
            args += ["--udp-port", str(want.get("udp_port", ""))]
        if want.get("dial") in ("iran", "foreign") and want["dial"] != t["dial"]:
            args += ["--dial", want["dial"]]
        if "domain" in want and str(want["domain"]) != t["domain"]:
            args += ["--domain", str(want["domain"])]
        if "tune" in want and str(want["tune"]) != t["tune"]:
            args += ["--tune", str(want["tune"])]
        via = want.get("via")
        if via is not None and via != t["via"] and (via == "" or valid_ip(str(via))):
            args += ["--via", str(via) or "none"]
        if want.get("mtu") and want["mtu"] != t["mtu"]:
            args += ["--mtu", str(want["mtu"])]
        key = json.dumps(args)
        if not args or (memo.get("key") == key and time.time() < memo.get("retry", 0)):
            return
        rc, _, msg = cli_run("tunnel-set", str(t["id"]), *args)
        memo.update(key=key, retry=time.time() + 60, error=None if rc == 0 else last_error(msg))

    def loop(self, tid):
        results, memo = [], {}
        path = 0
        while True:
            t = get_tunnel(tid)
            if not t or not t["ctrl"] or not t["agent_token"]:
                return
            host, port, fp = t["ctrl"].split(":")
            body = dict(self.report(t), results=results, error=memo.get("error"))
            running = (body["test"] or {}).get("state") == "running"
            body["hold"] = 0 if running else self.HOLD

            def headers(raw):
                nonce = secrets.token_hex(12)
                return {"X-Key": node_key(t["agent_token"]), "X-Nonce": nonce, "X-Sig": sign(t["agent_token"], "0", nonce, raw)}
            # The panel through the relay when there is one, else directly, else through the tunnel: whichever answers.
            paths = ([t["via"]] if t["via"] else []) + [host, t["peer_tun"]]
            try:
                res = pinned_request(paths[path % len(paths)], port, fp, "/api/node/poll", body, headers,
                                     timeout=self.HOLD + 15, connect_timeout=8)
            except (OSError, RuntimeError, ValueError):
                path += 1
                time.sleep(4)
                continue
            if body["test"] and body["test"]["state"] != "running" and self.tests.get(tid, {}).get("state") != "running":
                self.tests.pop(tid, None)  # delivered
            results = []
            for req in res.get("cmds") or []:
                try:
                    results.append(dict(self.handle(t, req), id=req.get("id"), ok=True))
                except Exception as e:
                    results.append({"id": req.get("id"), "ok": False, "error": str(e) or type(e).__name__})
            self.reconcile(get_tunnel(tid) or t, res.get("want") or {}, memo)
            if running:
                time.sleep(1)

    def run(self):
        while True:
            for t in load_tunnels():
                th = self.threads.get(t["id"])
                if t["ctrl"] and t["agent_token"] and not (th and th.is_alive()):
                    th = threading.Thread(target=self.guarded, args=(t["id"],), daemon=True)
                    self.threads[t["id"]] = th
                    th.start()
            time.sleep(5)

    def guarded(self, tid):
        try:
            self.loop(tid)
        except Exception as e:  # restarted by run()
            print(f"link {tid}: {e}", file=sys.stderr)


def node_key(token):
    return hashlib.sha256(b"sutaw-key|" + token.encode()).hexdigest()[:24]


def start_test_server(tid, timeout=300):
    """Start the live-test server for one tunnel (Iran side) and return its code."""
    os.makedirs(os.path.join(STATE, "tests"), exist_ok=True)
    status = os.path.join(STATE, "tests", f"{tid}.json")
    pidf = status + ".pid"
    try:
        with open(pidf) as f:
            pid = int(f.read())
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            if b"testserver" in f.read():
                os.kill(pid, signal.SIGTERM)
                time.sleep(0.3)
    except (OSError, ValueError):
        pass
    try:
        os.unlink(status)
    except OSError:
        pass
    p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testserver", str(tid), "--status", status,
                          "--quiet", "--timeout", str(timeout)],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
    threading.Thread(target=p.wait, daemon=True).start()
    with open(pidf, "w") as f:
        f.write(str(p.pid))
    for _ in range(80):
        code = read_json(status, {}).get("code")
        if code:
            return code
        if p.poll() is not None:
            err = re.sub(r"\x1b\[[0-9;]*m", "", p.stderr.read().decode(errors="replace")).strip()
            raise RuntimeError(err or "test server failed")
        time.sleep(0.1)
    raise RuntimeError("test server did not start")


def run_agent():
    """Node agent: link to the master panel, plus (on Iran) the v4.1 in-tunnel endpoint for a master not yet upgraded."""
    node = Node()
    if load_global()["role"] != "iran":
        print("SUTAW-Gre node agent running", flush=True)
        node.run()
        return
    threading.Thread(target=node.run, daemon=True).start()
    nonces = {}
    lock = threading.Lock()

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
                return self.reply(200, dict(node.handle(t, json.loads(body.decode())), ok=True))
            except Exception as e:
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


# ------------------------------------------------------------------ history database
class Store:
    """Traffic, latency and event history of the master panel."""

    def __init__(self, path=None):
        os.makedirs(STATE, exist_ok=True)
        path = path or os.path.join(STATE, "panel.db")
        self.lock = threading.RLock()
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        if path != ":memory:":
            os.chmod(path, 0o600)
        self.db.executescript("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS minute(tid INT, t INT, n INT, ok INT, rtt REAL, rx INT, tx INT, PRIMARY KEY(tid, t)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS hour(tid INT, t INT, rx INT, tx INT, PRIMARY KEY(tid, t)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS counters(tid INT PRIMARY KEY, rx INT, tx INT, created INT);
            CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY, t INT, end INT, tid INT, name TEXT, kind TEXT, level TEXT,
                                              title TEXT, detail TEXT);
            CREATE TABLE IF NOT EXISTS incidents(eid INTEGER PRIMARY KEY, data TEXT);
            CREATE TABLE IF NOT EXISTS benches(id INTEGER PRIMARY KEY, t INT, tid INT, data TEXT);
            CREATE TABLE IF NOT EXISTS audit(id INTEGER PRIMARY KEY, t INT, user TEXT, ip TEXT, action TEXT, status INT);
            CREATE TABLE IF NOT EXISTS tests(id INTEGER PRIMARY KEY, t INT, tid INT, verdict TEXT, data TEXT);
        """)

    def q(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchall()

    def run(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).lastrowid

    def add_minute(self, tid, minute, n, ok, rtt, rx, tx):
        self.run("INSERT INTO minute VALUES(?,?,?,?,?,?,?) ON CONFLICT(tid,t) DO UPDATE SET n=n+excluded.n, ok=ok+excluded.ok, "
                 "rtt=COALESCE(excluded.rtt,rtt), rx=rx+excluded.rx, tx=tx+excluded.tx", tid, minute, n, ok, rtt, rx, tx)
        self.run("INSERT INTO hour VALUES(?,?,?,?) ON CONFLICT(tid,t) DO UPDATE SET rx=rx+excluded.rx, tx=tx+excluded.tx",
                 tid, minute - minute % 3600, rx, tx)

    def prune(self, now):
        self.run("DELETE FROM minute WHERE t<?", now - 8 * 86400)
        self.run("DELETE FROM hour WHERE t<?", now - 400 * 86400)
        self.run("DELETE FROM events WHERE id NOT IN (SELECT id FROM events ORDER BY id DESC LIMIT 2000)")
        self.run("DELETE FROM incidents WHERE eid NOT IN (SELECT id FROM events)")
        self.run("DELETE FROM audit WHERE id NOT IN (SELECT id FROM audit ORDER BY id DESC LIMIT 5000)")
        self.run("DELETE FROM tests WHERE id NOT IN (SELECT id FROM tests ORDER BY id DESC LIMIT 200)")

    def forget(self, tid):
        for table in ("minute", "hour", "counters", "tests", "benches"):
            self.run(f"DELETE FROM {table} WHERE tid=?", tid)
        self.run("UPDATE events SET tid=NULL, end=COALESCE(end, ?) WHERE tid=?", int(time.time()), tid)

    def event(self, t, kind, level, title, detail="", open_=False):
        now = int(time.time())
        return self.run("INSERT INTO events(t,end,tid,name,kind,level,title,detail) VALUES(?,?,?,?,?,?,?,?)", now,
                        None if open_ else now, t["id"] if t else None, (t["name"] or f"#{t['id']}") if t else "", kind, level, title, detail)

    def events(self, limit=200, tid=None):
        rows = self.q("SELECT id,t,end,tid,name,kind,level,title,detail FROM events WHERE (? IS NULL OR tid=?) ORDER BY id DESC LIMIT ?",
                      tid, tid, limit)
        return [dict(zip(("id", "t", "end", "tid", "name", "kind", "level", "title", "detail"), r)) for r in rows]

    # --- incidents: what is known about one outage, kept next to its event. A separate table, so an older version ignores it.
    INCIDENT = ("SELECT e.id,e.t,e.end,e.tid,e.name,e.kind,e.level,e.title,e.detail,i.data FROM events e LEFT JOIN incidents i ON i.eid=e.id "
                "WHERE (e.kind IN ('down','loss') OR (e.kind='service' AND e.level='warn'))")

    @staticmethod
    def incident_row(row):
        r = dict(zip(("id", "t", "end", "tid", "name", "kind", "level", "title", "detail"), row))
        r.update(json.loads(row[9]) if row[9] else {})
        return r

    def note_incident(self, eid, action=None, **known):
        """Add what was found out, or one thing that was done, to the incident of an event."""
        with self.lock:
            row = self.db.execute("SELECT data FROM incidents WHERE eid=?", (eid,)).fetchone()
            data = json.loads(row[0]) if row else {}
            data.update(known)
            if action:
                done = data.setdefault("actions", [])
                if done and done[-1]["text"] == action:   # a repair is retried every two minutes: counted, not listed again
                    done[-1].update(last=int(time.time()), n=done[-1].get("n", 1) + 1)
                else:
                    done.append({"t": int(time.time()), "text": action})
                    del done[1:-39]                        # the first step and the latest ones
            self.db.execute("INSERT OR REPLACE INTO incidents(eid,data) VALUES(?,?)", (eid, json.dumps(data, ensure_ascii=False)))

    def incidents(self, limit=200):
        return [self.incident_row(r) for r in self.q(self.INCIDENT + " ORDER BY e.t DESC, e.id DESC LIMIT ?", limit)]

    def incident(self, eid):
        rows = self.q(self.INCIDENT + " AND e.id=?", eid)
        return self.incident_row(rows[0]) if rows else None

    def around(self, tid, start, end):
        """The recorded minutes from before an incident to after it, in at most about 90 steps. None when nothing is kept."""
        now = int(time.time())
        first, last = start - 20 * 60, min((end or now) + 10 * 60, now)
        step = 60 * max(1, -(-(last - first) // (90 * 60)))
        first -= first % step
        got = {b: v for b, *v in self.q("SELECT (t-?)/?, SUM(n), SUM(ok), AVG(rtt), SUM(rx), SUM(tx) FROM minute WHERE tid=? AND t>=? AND t<=? GROUP BY 1",
                                        first, step, tid, first, last)}
        if not got:
            return None
        points = []
        for i in range((last - first) // step + 1):
            n, ok, rtt, rx, tx = got.get(i) or (None, None, None, None, None)
            points.append({"t": first + i * step, "up": 100.0 * ok / n if n else None, "rtt": rtt, "rx": rx, "tx": tx})
        return {"step": step, "points": points}

    def add_audit(self, user, ip, action, status):
        self.run("INSERT INTO audit(t,user,ip,action,status) VALUES(?,?,?,?,?)", int(time.time()), user, ip, action, status)

    def audit(self, limit=200):
        return [dict(zip(("id", "t", "user", "ip", "action", "status"), r)) for r in self.q("SELECT id,t,user,ip,action,status FROM audit ORDER BY id DESC LIMIT ?", limit)]

    def uptime(self, tid, since):
        n, ok = self.q("SELECT SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=?", tid, int(since))[0]
        return 100.0 * ok / n if n else None

    def strip(self, tid, now, hours=24, buckets=48):
        """Availability per half hour, oldest first; None where the panel was not recording."""
        size = hours * 3600 // buckets
        start = now - now % size - (buckets - 1) * size
        got = {b: 100.0 * ok / n for b, n, ok in self.q(
            "SELECT (t-?)/?, SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=? GROUP BY 1", start, size, tid, start) if n}
        return [{"t": start + i * size, "up": got.get(i)} for i in range(buckets)]

    def usage(self, tid, since):
        rx, tx = self.q("SELECT COALESCE(SUM(rx),0), COALESCE(SUM(tx),0) FROM hour WHERE tid=? AND t>=?", tid, int(since))[0]
        return {"rx": rx, "tx": tx}

    def history(self, tid, rng):
        # Buckets follow the server's local midnight so "a day" means the same as on the server clock.
        now = int(time.time())
        hours, size = {"24h": (24, 3600), "7d": (168, 21600), "30d": (720, 86400)}[rng]
        off = time.localtime(now).tm_gmtoff if size > 3600 else 0
        last = (now + off) - (now + off) % size - off
        start = last - hours * 3600 + size
        sel = "SELECT (t-?)/?, SUM(rx), SUM(tx) FROM hour WHERE t>=? AND (? IS NULL OR tid=?) GROUP BY 1"
        got = {b: (rx, tx) for b, rx, tx in self.q(sel, start, size, start, tid, tid)}
        traffic = [{"t": start + i * size, "rx": got.get(i, (0, 0))[0], "tx": got.get(i, (0, 0))[1]} for i in range(hours * 3600 // size)]
        lat = []
        if tid is not None:
            span, step = (86400, 600) if rng == "24h" else (7 * 86400, 3600)
            s0 = now - now % step - span + step
            rows = {b: (rtt, n, ok) for b, rtt, n, ok in self.q(
                "SELECT (t-?)/?, AVG(rtt), SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=? GROUP BY 1", s0, step, tid, s0)}
            for i in range(span // step):
                r = rows.get(i)
                lat.append({"t": s0 + i * step, "rtt": r[0] if r else None, "loss": 100.0 * (r[1] - r[2]) / r[1] if r and r[1] else None})
        return {"traffic": traffic, "latency": lat, "bucket": size}

    def add_test(self, tid, result):
        self.run("INSERT INTO tests(t,tid,verdict,data) VALUES(?,?,?,?)", int(time.time()), tid, result.get("verdict"),
                 json.dumps(result.get("metrics") or {}))

    def add_bench(self, tid, results):
        self.run("INSERT INTO benches(t,tid,data) VALUES(?,?,?)", int(time.time()), tid, json.dumps(results))
        self.run("DELETE FROM benches WHERE tid=? AND id NOT IN (SELECT id FROM benches WHERE tid=? ORDER BY id DESC LIMIT 60)", tid, tid)

    def benches(self, tid):
        return [{"t": t, "results": json.loads(d)} for t, d in self.q("SELECT t,data FROM benches WHERE tid=? ORDER BY id DESC LIMIT 60", tid)]

    def measured(self, tid, days=14):
        """The newest result of every tunnel type, each with its time; types may have been tested one by one."""
        out = {}
        for run in self.benches(tid):
            if run["t"] > time.time() - days * 86400:
                for r in run["results"]:
                    out.setdefault(r["type"], dict(r, t=run["t"]))
        return list(out.values())

    def usual_rtt(self, tid, now):
        """Median latency of the last day, used to notice when it rises."""
        v = [r for (r,) in self.q("SELECT rtt FROM minute WHERE tid=? AND t>=? AND rtt IS NOT NULL", tid, now - 86400)]
        return statistics.median(v) if len(v) >= 30 else None

    def tests(self, tid):
        return [{"t": t, "verdict": v, "metrics": json.loads(d)} for t, v, d in
                self.q("SELECT t,verdict,data FROM tests WHERE tid=? ORDER BY id DESC LIMIT 12", tid)]


# ------------------------------------------------------------------ probes: measure another tunnel type next to the live one
PROBE_PORT = 7421
PROBE_MAX_BYTES = 64 << 20
POLICIES = {  # weight of speed, latency, stability
    "balanced": (0.4, 0.25, 0.35), "speed": (0.75, 0.05, 0.2), "latency": (0.1, 0.65, 0.25), "stability": (0.1, 0.1, 0.8), "secure": (0.4, 0.25, 0.35)}


def probe_net(t):
    """Inner addresses (this end, other end) of a tunnel's probe; the same rule as load_probe in the CLI."""
    _, b, c, d = (int(x) for x in t["local_tun"].split("."))
    idx = c + (256 if b == 201 else 0)
    net = f"10.{202 + idx // 256}.{idx % 256}"
    return f"{net}.{d}", f"{net}.{3 - d}"


class ProbeServer:
    """Counts or sends bytes for the speed test of one probe. Bound to the probe address, which only the peer can reach.

    A forwarding tunnel runs one for good on its Foreign end (idle=None), where it also echoes the health checks.
    """

    def __init__(self, addr, port=PROBE_PORT, idle=120):
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((addr, port))
        self.sock.listen(32)
        self.sock.settimeout(idle)
        threading.Thread(target=self.run, daemon=True).start()

    def close(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)  # wakes the thread waiting in accept, which frees the port
        except OSError:
            pass
        self.sock.close()

    def run(self):
        try:
            while True:
                c, _ = self.sock.accept()
                threading.Thread(target=self.serve, args=(c,), daemon=True).start()
        except OSError:
            self.sock.close()

    @staticmethod
    def serve(c):
        with c:
            try:
                c.settimeout(20)
                kind = c.recv(1)
                if kind == b"E":
                    while (b := c.recv(4096)):
                        c.sendall(b)
                elif kind == b"D":
                    pump_send(c, 12)
                elif kind == b"U":
                    pump_recv(c, 20)
                elif kind == b"V":   # the same, for paths that close both ways at once (port forwarding)
                    pump_recv(c, 20, until=b"\x01")
            except OSError:
                pass


def pump_send(sock, secs, mark=None):
    """Send until the time or the byte limit is reached; the end is a half-close, or `mark` on a forwarded path."""
    block, sent, end = b"\0" * 65536, 0, time.time() + secs
    while time.time() < end and sent < PROBE_MAX_BYTES:
        sock.sendall(block)
        sent += len(block)
    if mark:
        sock.sendall(mark)
    else:
        sock.shutdown(socket.SHUT_WR)
    return sent


def pump_recv(sock, secs, until=None):
    """Receive until the other end stops (or sends `until`); returns bits per second."""
    got, start, last, end = 0, None, None, time.time() + secs
    while time.time() < end:
        b = sock.recv(262144)
        if not b:
            break
        last = time.time()
        start = start or last
        got += len(b)
        if until and until in b:
            break
    span = (last - start) if start else 0
    bps = got * 8 / span if span > 0.02 else None
    try:
        sock.sendall(json.dumps({"bps": bps}).encode())
    except OSError:
        pass
    return bps


def echo_server(port):
    """The Foreign end of a forwarding tunnel: speed tests and echoes on TCP, echoes on UDP. Loopback only."""
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.bind(("127.0.0.1", port))
    server = ProbeServer("127.0.0.1", port, idle=None)
    try:
        while True:
            data, who = udp.recvfrom(2048)
            udp.sendto(data, who)
    finally:
        server.close()


def probe_speed(addr, kind, secs, port=PROBE_PORT):
    """Measured by the receiving end. kind D: other end -> here, U (V through a forwarder): here -> other end."""
    with socket.create_connection((addr, port), timeout=8) as s:
        s.settimeout(secs + 15)
        s.sendall(kind.encode())
        if kind == "D":
            got, start, end = 0, None, time.time() + secs + 1
            while time.time() < end:
                b = s.recv(262144)
                if not b:
                    break
                start = start or time.time()
                got += len(b)
            span = time.time() - start if start else 0
            return got * 8 / span if span > 0.02 else None
        pump_send(s, secs, b"\x01" if kind == "V" else None)
        return json.loads(s.recv(200).decode() or "{}").get("bps")


def cpu_times():
    try:
        with open("/proc/stat") as f:
            v = [int(x) for x in f.readline().split()[1:9]]
        return sum(v), v[3] + v[4]
    except (OSError, ValueError, IndexError):
        return None


def cpu_percent(a, b):
    if not a or not b or b[0] <= a[0]:
        return None
    return 100.0 * (1 - (b[1] - a[1]) / (b[0] - a[0]))


def system_info():
    """Load, memory, disk and connection tracking of this server."""
    info = {"hostname": socket.gethostname(), "version": HELPER_VERSION, "cpus": os.cpu_count() or 1, "kernel": os.uname().release, "arch": os.uname().machine}
    try:
        info["os"] = parse_kv("/etc/os-release").get("PRETTY_NAME", "")
        with open("/proc/uptime") as f:
            info["uptime"] = int(float(f.read().split()[0]))
        with open("/proc/loadavg") as f:
            info["load"] = float(f.read().split()[0])
        with open("/proc/meminfo") as f:
            mem = {k: int(v.split()[0]) for k, v in (line.split(":", 1) for line in f)}
        info["mem_total"] = mem.get("MemTotal", 0) * 1024
        info["mem_used"] = (mem.get("MemTotal", 0) - mem.get("MemAvailable", 0)) * 1024
        d = os.statvfs("/")
        info["disk"] = 100.0 * (d.f_blocks - d.f_bavail) / (d.f_blocks or 1)
    except (OSError, ValueError, IndexError):
        pass
    used, top = read_int("/proc/sys/net/netfilter/nf_conntrack_count"), read_int("/proc/sys/net/netfilter/nf_conntrack_max")
    if used is not None and top:
        info["conntrack"], info["conntrack_max"] = used, top
    return info


def forward_connections(t):
    """Open TCP connections on the forwarded ports of a forwarding tunnel (Iran end)."""
    ports = set()
    for spec in ([] if t["ports"] == "all" else t["ports"].split()):
        m = re.fullmatch(r"(\d+)(?:([-:])(\d+))?", spec)
        if m:
            ports.update(range(int(m.group(1)), int(m.group(3)) + 1) if m.group(2) == "-" else [int(m.group(1))])
    try:
        rows = subprocess.run(["ss", "-Htn", "state", "established"], capture_output=True, text=True, timeout=10).stdout.splitlines()
        return sum(int(row.split()[2].rsplit(":", 1)[1]) in ports for row in rows)
    except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
        return 0


def tunnel_connections(tunnels):
    """Tracked connections per tunnel id, or None when the kernel does not list them. These are connections, not users."""
    if not os.path.exists("/proc/net/nf_conntrack"):
        return None
    res = {}
    for t in tunnels:
        a, b = re.escape(t["local_tun"]), re.escape(t["peer_tun"])
        r = subprocess.run(["grep", "-cE", f"src=({a} dst={b}|{b} dst={a}) ", "/proc/net/nf_conntrack"], capture_output=True, text=True)
        # Our own pings add one or two entries.
        res[t["id"]] = forward_connections(t) if forward_info(t["iface"]) else int(r.stdout.strip() or 0)
    return res


def rank(results, policy):
    """Order measured types by a policy. Adds a 0-100 score to every result that connected."""
    ws, wl, wt = POLICIES.get(policy, POLICIES["balanced"])
    good = [r for r in results if r["ok"] and (policy != "secure" or PROTOCOLS[r["type"]]["enc"])]

    def speed(r):
        return min(r["down"], r["up"]) if r.get("down") and r.get("up") else None
    top = max([speed(r) or 0 for r in good] or [0])
    fast = min([r["rtt"] for r in good if r["rtt"]] or [1])
    for r in results:
        r["score"] = None
    for r in good:
        stable = max(0.0, 1 - (r["loss"] or 0) / 20 - (r["jitter"] or 0) / 60)
        sp = (speed(r) or 0) / top if top else 1
        # A few milliseconds more on a long path are not a real difference.
        r["score"] = round(100 * (ws * sp + wl * min(1, (fast + 5) / (r["rtt"] + 5)) + wt * stable))
    return sorted(good, key=lambda r: -r["score"])


# ------------------------------------------------------------------ accounts, roles, two-step login, API tokens
ACCESS = os.path.join(CONF_DIR, "access.json")
ROLES = ("viewer", "operator", "admin", "owner")   # each role can do everything the ones before it can
SESSION_HOURS, SESSION_IDLE = 12, 2 * 3600
REMEMBER_DAYS, REMEMBER_MOST = 30, 10    # "remember me": how long, and how many devices per account
SCRYPT = (2 ** 15, 8, 1)
hash_lock = threading.Lock()    # one scrypt (32 MB) at a time, so many logins cannot use up a small server


def hash_password(pw):
    n, r, p = SCRYPT
    salt = os.urandom(16)
    with hash_lock:
        return f"scrypt${n}${r}${p}${salt.hex()}$" + hashlib.scrypt(pw.encode(), salt=salt, n=n, r=r, p=p, maxmem=2 ** 26, dklen=32).hex()


def verify_password(pw, stored):
    """Accepts scrypt and the PBKDF2 hashes ("salt$hash") of older versions and of `mdtun` password resets."""
    f = stored.split("$")
    try:
        if f[0] == "scrypt":
            with hash_lock:
                calc = hashlib.scrypt(pw.encode(), salt=bytes.fromhex(f[4]), n=int(f[1]), r=int(f[2]), p=int(f[3]), maxmem=2 ** 26, dklen=32)
        else:
            calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(f[0]), 200000)
        return hmac.compare_digest(calc.hex(), f[-1])
    except (ValueError, IndexError):
        return False


def totp(secret, counter):
    """RFC 6238 with the defaults of every authenticator app: SHA-1, 30 seconds, 6 digits."""
    mac = hmac.new(base64.b32decode(secret), counter.to_bytes(8, "big"), hashlib.sha1).digest()
    at = mac[-1] & 15
    return f"{(int.from_bytes(mac[at:at + 4], 'big') & 0x7fffffff) % 1000000:06d}"


def digest(s):
    return hashlib.sha256(s.encode()).hexdigest()


class Access:
    """Who may use the panel. The owner account lives in panel.conf (so `mdtun` can reset it); the rest in access.json."""

    def __init__(self, user, hash_):
        self.lock = threading.RLock()
        self.owner, self.owner_hash = user, hash_
        self.sessions, self.pending, self.fails = {}, {}, {}
        self.dummy = hash_password(secrets.token_hex(8))
        d = self.data = read_json(ACCESS, {})
        for k in ("users", "tokens", "owner", "remembered"):
            if not isinstance(d.get(k), dict):
                d[k] = {}
        if d["owner"].get("for") != digest(hash_):
            # The password was reset on the server itself: that also turns two-step login off, for a lost phone.
            d["owner"] = {"for": digest(hash_)}
            self.save()
        # Keys are hashes of the cookie value, so nothing on disk can be used to sign in.
        self.sessions = {k: v for k, v in d["remembered"].items() if isinstance(v, dict) and {"user", "ip", "agent", "created", "seen", "pw"} <= set(v)}

    def save(self):
        os.makedirs(CONF_DIR, exist_ok=True)
        write_json(ACCESS, self.data)

    # --- accounts
    def account(self, name):
        """{role, hash, totp...} of a user name, or None."""
        if name == self.owner:
            return dict(self.data["owner"], role="owner", hash=self.owner_hash)
        u = self.data["users"].get(name)
        return dict(u) if u else None

    def record(self, name):
        return self.data["owner"] if name == self.owner else self.data["users"][name]

    def users(self):
        with self.lock:
            return [{"name": n, "role": self.account(n)["role"], "totp": bool(self.account(n).get("totp")), "last": self.account(n).get("last")}
                    for n in [self.owner] + sorted(self.data["users"])]

    def add_user(self, name, role, pw):
        if not re.fullmatch(r"[A-Za-z0-9_.@-]{3,32}", name):
            raise ValueError("نام کاربری ۳ تا ۳۲ حرف انگلیسی باشد")
        if role not in ROLES[:3]:
            raise ValueError("سطح دسترسی درست نیست")
        check_strength(pw)
        new = hash_password(pw)
        with self.lock:
            if self.account(name):
                raise ValueError("این نام کاربری وجود دارد")
            self.data["users"][name] = {"role": role, "hash": new, "created": int(time.time())}
            self.save()

    def change_user(self, name, role=None, pw=None, reset_totp=False):
        new = None
        if pw:
            check_strength(pw)
            new = hash_password(pw)
        with self.lock:
            u = self.data["users"].get(name)
            if not u:
                raise ValueError("این کاربر پیدا نشد")
            if role is not None:
                if role not in ROLES[:3]:
                    raise ValueError("سطح دسترسی درست نیست")
                u["role"] = role
            if new:
                u["hash"] = new
            if reset_totp:
                u.pop("totp", None)
                u.pop("codes", None)
            self.save()
            self.end_sessions(name)

    def delete_user(self, name):
        with self.lock:
            if not self.data["users"].pop(name, None):
                raise ValueError("این کاربر پیدا نشد")
            for k in [k for k, t in self.data["tokens"].items() if t.get("by") == name]:
                self.data["tokens"].pop(k)
            self.save()
            self.end_sessions(name)

    # --- login
    def limited(self, key, most=5):
        now = time.time()
        with self.lock:
            arr = self.fails[key] = [t for t in self.fails.get(key, []) if now - t < 300]
            if not arr:
                del self.fails[key]
            return len(arr) >= most

    def failed(self, *keys):
        with self.lock:
            for k in keys:
                self.fails.setdefault(k, []).append(time.time())

    def check(self, name, pw):
        """The account when name and password match. Takes the same time for unknown names."""
        with self.lock:
            a = self.account(name)
        good = verify_password(pw, a["hash"] if a else self.dummy)
        return a if a and good else None

    def check_code(self, name, code):
        """A current app code, each usable once, or an unused recovery code."""
        code = re.sub(r"[\s-]", "", str(code)).lower()
        with self.lock:
            r = self.record(name)
            if re.fullmatch(r"\d{6}", code):
                now = int(time.time()) // 30
                for c in (now - 1, now, now + 1):
                    if c > r.get("totp_used", 0) and hmac.compare_digest(totp(r["totp"], c), code):
                        r["totp_used"] = c
                        self.save()
                        return True
            elif digest(code) in r.get("codes", []):
                r["codes"].remove(digest(code))
                self.save()
                return True
        return False

    def start_totp(self, name):
        secret = base64.b32encode(os.urandom(20)).decode()
        with self.lock:
            self.pending[name] = (secret, time.time() + 900)
        label = urllib.parse.quote(f"SUTAW Tunnel:{name}@{socket.gethostname()}")
        return {"secret": secret, "uri": f"otpauth://totp/{label}?secret={secret}&issuer=SUTAW%20Tunnel"}

    def finish_totp(self, name, code):
        with self.lock:
            secret, until = self.pending.get(name, (None, 0))
            now = int(time.time()) // 30
            used = next((c for c in (now - 1, now, now + 1) if secret and until > time.time() and hmac.compare_digest(totp(secret, c), str(code).strip())), None)
            if used is None:
                raise ValueError("کد درست نیست. ساعت گوشی و سرور باید دقیق باشد")
            codes = [secrets.token_hex(5) for _ in range(8)]
            self.pending.pop(name)
            self.record(name).update(totp=secret, totp_used=used, codes=[digest(c) for c in codes])
            self.save()
            return [c[:5] + "-" + c[5:] for c in codes]

    def stop_totp(self, name):
        with self.lock:
            for k in ("totp", "totp_used", "codes"):
                self.record(name).pop(k, None)
            self.save()

    # --- sessions: kept in memory, except the "remember me" ones, which survive a restart of the panel
    def new_session(self, name, ip, agent, remember=False):
        tok, now = secrets.token_urlsafe(32), time.time()
        with self.lock:
            s = {"user": name, "ip": ip, "agent": agent[:160], "created": now, "seen": now, "pw": digest(self.account(name)["hash"])}
            self.sessions[digest(tok)] = s
            if remember:
                kept = self.data["remembered"]
                kept[digest(tok)] = s
                for k in sorted((k for k, v in kept.items() if v["user"] == name), key=lambda k: -kept[k]["seen"])[REMEMBER_MOST:]:
                    self.drop(k)
            self.record(name)["last"] = int(now)
            self.save()
        return tok

    def session(self, tok):
        now, key = time.time(), digest(tok or "")
        with self.lock:
            s = self.sessions.get(key)
            if not s:
                return None
            a, kept = self.account(s["user"]), key in self.data["remembered"]
            # A changed password, here or on the server, ends every session made with the old one.
            if not a or digest(a["hash"]) != s["pw"] or now - s["created"] > (REMEMBER_DAYS * 86400 if kept else SESSION_HOURS * 3600) \
                    or (not kept and now - s["seen"] > SESSION_IDLE):
                if self.drop(key):
                    self.save()
                return None
            s["seen"] = now
            return {"name": s["user"], "role": a["role"], "via": "session"}

    def drop(self, key):
        """Forget one session; True when it was a remembered one and the file has to be written."""
        self.sessions.pop(key, None)
        return self.data["remembered"].pop(key, None) is not None

    def logout(self, tok):
        with self.lock:
            if self.drop(digest(tok or "")):
                self.save()

    def list_sessions(self, name, everyone, current):
        now = digest(current or "")
        with self.lock:
            return [{"id": k[:12], "user": s["user"], "ip": s["ip"], "agent": s["agent"], "created": int(s["created"]), "seen": int(s["seen"]),
                     "current": k == now, "remembered": k in self.data["remembered"]}
                    for k, s in sorted(self.sessions.items(), key=lambda x: -x[1]["seen"]) if everyone or s["user"] == name]

    def end_sessions(self, name, sid=None, keep=None, everyone=False):
        keep = digest(keep) if keep else None
        with self.lock:
            kept = [self.drop(k) for k in [k for k, s in self.sessions.items() if (everyone or s["user"] == name) and (sid is None or k[:12] == sid) and k != keep]]
            if any(kept):
                self.save()

    # --- API tokens; only their hash is stored
    def add_token(self, by, name, role, days):
        name = str(name).strip()[:40]
        if not name or role not in ROLES[:3] or not 1 <= days <= 3650:
            raise ValueError("نام، سطح دسترسی و مدت اعتبار توکن را درست وارد کنید")
        tok = "sutaw_" + secrets.token_urlsafe(32)
        with self.lock:
            self.data["tokens"][digest(tok)] = {"name": name, "role": role, "by": by, "created": int(time.time()), "expires": int(time.time() + days * 86400)}
            self.save()
        return tok

    def token(self, tok):
        with self.lock:
            t = self.data["tokens"].get(digest(tok))
            if not t or t["expires"] < time.time():
                return None
            owner = self.account(t["by"]) if t["by"] != self.owner else {"role": "owner"}
            if not owner:
                return None
            t["used"] = int(time.time())    # saved with the next change; exact times are not worth a disk write per call
            # A token never outranks the person who made it.
            return {"name": "api:" + t["name"], "role": min(t["role"], owner["role"], key=ROLES.index), "via": "token", "key": digest(tok)[:12]}

    def tokens(self):
        with self.lock:
            return [dict({k: t.get(k) for k in ("name", "role", "by", "created", "expires", "used")}, id=k[:12]) for k, t in sorted(self.data["tokens"].items(), key=lambda x: -x[1]["created"])]

    def delete_token(self, tid):
        with self.lock:
            hit = [k for k in self.data["tokens"] if k[:12] == tid]
            for k in hit:
                self.data["tokens"].pop(k)
            self.save()
            return bool(hit)


def check_strength(pw):
    if len(pw) < 10 or len(set(pw)) < 5:
        raise ValueError("رمز حداقل ۱۰ حرف و متنوع باشد")


def allows(role, need):
    return ROLES.index(role) >= ROLES.index(need)


# What each request needs; the first matching line decides. Anything not listed needs the owner.
RULES = [(m, re.compile(p), role) for m, p, role in (
    ("POST", r"/api/(logout|me/.*|account)", "viewer"),
    ("DELETE", r"/api/me/.*", "viewer"),
    ("GET", r"/api/(state|me|protocols|events|incidents(/\d+)?|history|metrics|health|openapi\.json|server|nodes|cores|tunnels(/.*)?)", "viewer"),
    ("GET", r"/api/(alerts|invites)", "admin"),
    ("GET", r"/api/(audit|users|tokens|backups|backup)(/.*)?", "owner"),
    ("POST", r"/api/tunnels/\d+/(test|benchmark|benchmark_stop|mtu|type|tune|via|enable|heal)", "operator"),
    ("POST", r"/api/(service/restart|nettool)", "operator"),
    ("POST", r"/api/update/check", "operator"),
    ("POST", r"/api/(cores|tunnels(/\d+/(ports|settings|update|share|acl))?|invites|telegram(/test)?|update|alerts(/.*)?)", "admin"),
    ("DELETE", r"/api/(tunnels/\d+|invites/\w+|alerts/.*)", "admin"),
)]


def needed_role(method, path):
    return next((role for m, rx, role in RULES if m == method and rx.fullmatch(path)), "owner")


# ------------------------------------------------------------------ alert channels
LEVELS = ("info", "warning", "critical")
# kind: (level, name in the panel)
ALERTS = {
    "down": ("critical", "قطع شدن تانل"), "up": ("info", "وصل شدن دوباره‌ی تانل"), "failover": ("warning", "تغییر خودکار به پشتیبان"), "failback": ("info", "برگشت به پروتکل اصلی"),
    "loss": ("warning", "گم شدن زیاد بسته‌ها"), "latency": ("warning", "تاخیر زیاد"), "node_down": ("warning", "قطع ارتباط نود با پنل"), "node_up": ("info", "وصل شدن نود به پنل"),
    "cpu": ("warning", "پر شدن پردازنده"), "memory": ("warning", "پر شدن حافظه"), "service": ("warning", "خاموش شدن سرویس پشت پورت"), "quota": ("warning", "سقف ترافیک"),
    "login": ("warning", "ورود ناموفق تکراری"), "update": ("info", "نسخه‌ی جدید"), "backup": ("warning", "خطای پشتیبان‌گیری"), "cert": ("warning", "نزدیک شدن انقضای گواهی پنل"),
    "heal": ("critical", "به بن‌بست خوردن خودترمیمی")}
ALERT_DEFAULTS = {"muted": [], "cooldown": 10, "remind": 0, "quiet": False, "quiet_from": 0, "quiet_to": 7, "cpu": 90, "memory": 90, "loss": 20, "latency": 0}
# type: {field: (pattern, secret)}
CHANNELS = {
    "email": {"host": (r"[\w.-]{1,200}", False), "port": (r"\d{1,5}", False), "security": (r"ssl|starttls|none", False), "user": (r"[^\r\n]{0,200}", False),
              "password": (r"[^\r\n]{0,300}", True), "from": (r"[^\s<>@,]+@[^\s<>@,]+", False), "to": (r"[^\s<>@,]+@[^\s<>@,]+(,[^\s<>@,]+@[^\s<>@,]+){0,9}", False)},
    "discord": {"url": (r"https://(discord|discordapp)\.com/api/webhooks/\d+/[\w-]+", True)},
    "ntfy": {"url": (r"https?://[\w.-]+(:\d+)?/[\w-]{1,64}", False), "token": (r"[\w.-]{0,200}", True)},
    "webhook": {"url": (r"https?://[^\s\"'<>]{3,500}", True), "secret": (r"[^\r\n]{0,200}", True)},
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):
        return None


def post_out(url, data, headers, timeout=12):
    """POST to an address an admin entered. This server itself and link-local (cloud metadata) addresses are refused."""
    host = urllib.parse.urlsplit(url).hostname or ""
    try:
        addrs = {ipaddress.ip_address(x[4][0]) for x in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)}
    except (OSError, ValueError):
        raise OSError(f"{host}: name not found") from None
    if any((a.is_loopback or a.is_link_local or a.is_unspecified or a.is_multicast) for a in addrs) and not os.environ.get("SUTAW_LAB"):
        raise ValueError("این آدرس مجاز نیست")
    req = urllib.request.Request(url, data, dict({"User-Agent": "SUTAW-Tunnel"}, **headers))
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=timeout) as r:
            r.read(1000)
    except urllib.error.HTTPError as e:
        raise ValueError(f"{host}: HTTP {e.code}") from None


def send_email(c, subject, text):
    msg = email.message.EmailMessage()
    msg["Subject"], msg["From"], msg["To"], msg["Date"] = subject, c["from"], c["to"], email.utils.formatdate()
    msg.set_content(text)
    tls = ssl.create_default_context()
    if c["security"] == "ssl":
        s = smtplib.SMTP_SSL(c["host"], int(c["port"]), timeout=15, context=tls)
    else:
        s = smtplib.SMTP(c["host"], int(c["port"]), timeout=15)
    try:
        if c["security"] == "starttls":
            s.starttls(context=tls)
        if c.get("user"):
            if c["security"] == "none":
                raise ValueError("رمز ایمیل بدون TLS فرستاده نمی‌شود؛ ssl یا starttls را انتخاب کنید")
            s.login(c["user"], c.get("password", ""))
        s.send_message(msg)
    except smtplib.SMTPResponseException as e:
        raise ValueError(f"SMTP {e.smtp_code}: {e.smtp_error.decode(errors='replace')[:200] if isinstance(e.smtp_error, bytes) else e.smtp_error}") from None
    except (smtplib.SMTPRecipientsRefused, smtplib.SMTPNotSupportedError) as e:
        raise ValueError(f"SMTP: {str(e)[:200]}") from None
    finally:
        s.close()


def deliver(ch, a):
    """Send one alert {kind, level, title, text, tunnel, time, server}. OSError means: try again later."""
    c, body = ch["config"], f"{a['title']}\n{a['text']}".strip() + f"\n\n{a['server']}"
    js = {"Content-Type": "application/json"}
    if ch["type"] == "email":
        send_email(c, f"[{a['server']}] {a['title']}", body)
    elif ch["type"] == "discord":
        post_out(c["url"], json.dumps({"content": body[:1900], "allowed_mentions": {"parse": []}}).encode(), js)
    elif ch["type"] == "ntfy":
        head = {"Title": base64_header(a["title"]), "Priority": {"critical": "5", "warning": "4"}.get(a["level"], "3")}
        if c.get("token"):
            head["Authorization"] = "Bearer " + c["token"]
        post_out(c["url"], f"{a['text']}\n{a['server']}".strip().encode(), head)
    elif ch["type"] == "webhook":
        raw = json.dumps(a, ensure_ascii=False).encode()
        head = dict(js)
        if c.get("secret"):
            head["X-SUTAW-Signature"] = "sha256=" + hmac.new(c["secret"].encode(), raw, hashlib.sha256).hexdigest()
        post_out(c["url"], raw, head)


def base64_header(s):
    return "=?UTF-8?B?" + base64.b64encode(s.encode()).decode() + "?="


def clean_channel(b, old=None):
    """A validated channel from a form. Secret fields left empty keep their saved value."""
    kind = old["type"] if old else b.get("type")
    if kind not in CHANNELS:
        raise ValueError("نوع کانال درست نیست")
    given = b.get("config") if isinstance(b.get("config"), dict) else {}
    cfg = {}
    for k, (rx, secret) in CHANNELS[kind].items():
        v = str(given.get(k, "")).strip()
        if secret and not v and old:
            v = old["config"].get(k, "")
        if not re.fullmatch(rx, v):
            raise ValueError(f"مقدار «{k}» درست نیست")
        cfg[k] = v
    if kind == "email" and not 1 <= int(cfg["port"]) <= 65535:
        raise ValueError("مقدار «port» درست نیست")
    level = b.get("level", "info")
    return {"id": old["id"] if old else secrets.token_hex(4), "type": kind, "name": str(b.get("name", "")).strip()[:40] or kind, "enabled": bool(b.get("enabled", True)),
            "level": level if level in LEVELS else "info", "config": cfg}


def show_channel(ch):
    """A channel without its secrets, for the panel and the API."""
    spec = CHANNELS[ch["type"]]
    return dict(ch, config={k: ("" if spec[k][1] else v) for k, v in ch["config"].items()}, saved=[k for k, v in ch["config"].items() if spec[k][1] and v])


def clean_rules(b):
    r = dict(ALERT_DEFAULTS)
    r["muted"] = [k for k in ALERTS if k in (b.get("muted") or [])]
    r["quiet"] = bool(b.get("quiet"))
    for k, lo, hi in (("cooldown", 0, 1440), ("remind", 0, 1440), ("quiet_from", 0, 23), ("quiet_to", 0, 23), ("cpu", 0, 100), ("memory", 0, 100), ("loss", 0, 100), ("latency", 0, 10000)):
        v = float(b.get(k, r[k]) or 0)
        if not lo <= v <= hi:
            raise ValueError(f"مقدار «{k}» درست نیست")
        r[k] = int(v)
    return r


class Alerts:
    """Decides what is sent, when and where. Every alert is also an event in the panel, whatever is decided here."""

    def __init__(self, mon):
        self.mon, self.queue, self.ev, self.lock = mon, deque(), threading.Event(), threading.Lock()
        self.sent, self.skipped, self.told, self.bad = {}, {}, set(), {}

    def rules(self):
        return dict(ALERT_DEFAULTS, **self.mon.settings.get().get("alerts", {}))

    def channels(self):
        return self.mon.settings.get().get("channels", [])

    def add(self, kind, title, text="", t=None, key=None):
        r, now, tid = self.rules(), time.time(), t["id"] if t else 0
        level = ALERTS[kind][0]
        with self.lock:
            if kind in r["muted"]:
                return
            pair = {"up": "down", "node_up": "node_down"}.get(kind)
            if pair:
                # "It is back" only makes sense to someone who was told that it was gone.
                if (pair, tid) not in self.told:
                    return
                self.told.discard((pair, tid))
            else:
                k = (kind, tid, key)
                if key != "remind" and now - self.sent.get(k, 0) < r["cooldown"] * 60:
                    self.skipped[k] = self.skipped.get(k, 0) + 1
                    return
                self.sent[k] = now
                if kind in ("down", "node_down"):
                    self.told.add((kind, tid))
                n = self.skipped.pop(k, 0)
                if n:
                    text = f"{text}\n({n} هشدار مشابه در این فاصله فرستاده نشد)".strip()
            self.queue.append({"kind": kind, "level": level, "title": title, "text": text, "tunnel": t["name"] if t else None, "time": int(now),
                               "server": self.mon.settings.get()["telegram"].get("label") or socket.gethostname(), "_left": None, "_tries": 0})
        self.ev.set()

    def quiet_now(self, r):
        h, a, b = time.localtime().tm_hour, r["quiet_from"], r["quiet_to"]
        return r["quiet"] and a != b and (a <= h < b if a < b else h >= a or h < b)

    def targets(self, a):
        out = [c["id"] for c in self.channels() if c["enabled"] and LEVELS.index(a["level"]) >= LEVELS.index(c["level"])]
        return out + (["telegram"] if self.mon.settings.get()["telegram"].get("enabled") else [])

    def send_pending(self):
        r = self.rules()
        for a in list(self.queue):
            if a["level"] != "critical" and self.quiet_now(r):
                continue    # kept until the quiet hours are over
            if a["_left"] is None:
                a["_left"] = self.targets(a)
            public = {k: v for k, v in a.items() if k[0] != "_"}
            for cid in list(a["_left"]):
                ch = next((c for c in self.channels() if c["id"] == cid), None)
                try:
                    if cid == "telegram":
                        done = self.mon.telegram(f"{'🔴' if a['level'] == 'critical' else '⚠️' if a['level'] == 'warning' else '✅'} {a['title']}\n{a['text']}".strip())
                        if not done:
                            raise OSError("تلگرام در دسترس نیست")
                    elif ch:
                        deliver(ch, public)
                    self.bad.pop(cid, None)
                    a["_left"].remove(cid)
                except OSError as e:
                    self.bad[cid] = {"error": str(e)[:200], "time": int(time.time())}
                except Exception as e:  # a wrong setting; trying again cannot help
                    self.bad[cid] = {"error": str(e)[:200], "time": int(time.time())}
                    a["_left"].remove(cid)
            a["_tries"] += 1
            if not a["_left"] or a["_tries"] > 20:
                self.queue.remove(a)

    def loop(self):
        while True:
            self.ev.wait(30)
            self.ev.clear()
            try:
                self.send_pending()
            except Exception as e:
                print("alerts:", repr(e), file=sys.stderr)

    # --- thresholds, looked at every 15 seconds
    def over(self, key, value, limit, need=8):
        """True once when a value stayed over its limit for `need` checks; rearmed after it dropped clearly."""
        s = self.sent_over = getattr(self, "sent_over", {})
        n, told = s.get(key, (0, False))
        if not limit or value is None or value < limit * 0.9:
            s[key] = (0, False)
            return False
        n = n + 1 if value >= limit else n
        s[key] = (n, told or n >= need)
        return n >= need and not told

    def check(self, tunnels, info):
        r, mon = self.rules(), self.mon
        if self.over("cpu", info.get("cpu"), r["cpu"]):
            self.add("cpu", f"پردازنده‌ی سرور {info['cpu']:.0f}٪ پر است", "چند دقیقه است که پایین نیامده.")
        mem = 100 * info["mem_used"] / info["mem_total"] if info.get("mem_total") else None
        if self.over("memory", mem, r["memory"]):
            self.add("memory", f"حافظه‌ی سرور {mem:.0f}٪ پر است")
        for t in tunnels:
            s, tid = mon.st(t["id"]), t["id"]
            # Right after an outage the window still holds its missed pings; that is the outage, not packet loss.
            loss = mon.loss(s) if s["up"] and time.time() - (s["since"] or 0) >= s["rtt"].maxlen * PING_EVERY else None
            if self.over(("loss", tid), loss, r["loss"]):
                self.add("loss", f"تانل «{t['name']}»: {loss:.0f}٪ بسته‌ها گم می‌شود", TYPE_NAMES[t["type"]], t)
                mon.store.event(t, "loss", "warn", f"{loss:.0f}٪ بسته‌ها گم می‌شود", "بیشتر از حدی که در هشدارها تعیین شده است.")
            if self.over(("latency", tid), s["last_rtt"] if s["up"] else None, r["latency"]):
                self.add("latency", f"تانل «{t['name']}»: تاخیر {s['last_rtt']:.0f} میلی‌ثانیه است", TYPE_NAMES[t["type"]], t)
            if mon.managed(t):
                fresh, was = mon.links.fresh(tid), s.get("node_seen")
                if was and not fresh:
                    self.add("node_down", f"نود «{t['name']}» دیگر به پنل وصل نیست", "اگر تانل هنوز کار می‌کند، فقط مدیریت از راه دور قطع است.", t)
                elif fresh and was is False:
                    self.add("node_up", f"نود «{t['name']}» دوباره به پنل وصل شد", "", t)
                if fresh or was:
                    s["node_seen"] = fresh
            if r["remind"] and s["up"] is False and s["since"]:
                n = int((time.time() - s["since"]) // (r["remind"] * 60))
                if n > s.get("reminded", 0):
                    self.add("down", f"تانل «{t['name']}» هنوز قطع است", f"مدت قطعی: {fmt_dur(time.time() - s['since'])}", t, key="remind")
                s["reminded"] = n
            elif s["up"]:
                s["reminded"] = 0


# ------------------------------------------------------------------ monitoring, diagnosis, failover
TYPE_NAMES = {k: p["name"] for k, p in PROTOCOLS.items()}
# Order in which backups are tried when the user did not choose one: kernel types first, then encrypted, then carried in TCP.
FAILOVER_ORDER = ("vxlan", "gre-udp", "wireguard", "gre", "openvpn-udp", "ipip", "openvpn-tcp", "wg-fake", "wg-tls", "wg-wss", "geneve", "gue", "ipip-udp", "gretap", "wg-quic", "wg-kcp", "wg-hy2", "wg-hy2-obfs",
                  "wg-h2", "wg-grpc", "wg-tcp", "wg-rathole", "wg-frp", "wg-ws", "wg-frp-ws", "wg-ssh", "wg-phts", "wg-otls", "wg-ohttp", "wg-icmp", "dns",
                  "reality", "bp-stealth", "bp-wssmux", "bp-kcp", "bp-quic", "bh-tcp", "bh-tcpmux", "bh-wsmux", "bh-wssmux", "bh-ws", "bh-wss", "bh-udp")
BACKOFF = (120, 300, 600, 1200, 1800)   # wait after each failover round in which nothing connected
FAILBACK_EVERY, FAILBACK_NEED = int(os.environ.get("SUTAW_FAILBACK_EVERY", "300")), 3  # the first choice must pass this many checks in a row before going back
DEGRADED_FOR = 180                      # seconds of heavy loss before a better type is looked for
PING_EVERY = 3
DOWN_AFTER = 4          # failed pings in a row before a tunnel counts as down
FAILOVER_AFTER = 20     # seconds down before the tunnel type is changed automatically
REBUILD_LIMIT, REBUILD_WINDOW = 3, 900   # automatic rebuilds of one tunnel, per this many seconds
REBUILD_WAIT = 25         # how long a rebuilt tunnel gets to answer before another type is tried
SWITCH_WINDOW = 3600      # "max_switches" automatic type changes per this many seconds
LINK_FRESH = 40         # a node that reported within this many seconds is connected to the panel


def proto_label(t):
    net = PROTOCOLS[t["type"]]["net"]
    if net in ("gre", "ipip"):
        return f"{TYPE_NAMES[t['type']]} (پروتکل {'47' if net == 'gre' else '4'})"
    if net in ("icmp", "dns"):
        return f"{TYPE_NAMES[t['type']]} ({'ICMP' if net == 'icmp' else 'UDP 53'})"
    return f"{TYPE_NAMES[t['type']]} ({net.upper()} {udp_port(t)})"


def udp_port(t):
    if t["udp_port"]:
        return int(t["udp_port"])
    b, c = (int(x) for x in t["local_tun"].split(".")[1:3])
    return 21000 + c + (256 if b == 201 else 0)


def newer_version(a, b):
    return [int(x) for x in re.findall(r"\d+", a)[:3]] > [int(x) for x in re.findall(r"\d+", b)[:3]]


def fmt_dur(sec):
    sec = int(sec)
    if sec < 60:
        return f"{sec} ثانیه"
    if sec < 3600:
        return f"{sec // 60} دقیقه"
    return f"{sec // 3600} ساعت و {sec % 3600 // 60} دقیقه"


class Links:
    """Master side of the node links: latest report per tunnel, command queue and results."""

    def __init__(self):
        self.cond = threading.Condition()
        self.items = {}

    def item(self, tid):
        return self.items.setdefault(tid, {"at": 0, "seq": 0, "report": None, "queue": [], "results": {}, "nudge": False, "nonces": deque(maxlen=200)})

    def fresh(self, tid):
        with self.cond:
            it = self.items.get(tid)
            return bool(it and time.time() - it["at"] < LINK_FRESH)

    def report(self, tid):
        with self.cond:
            it = self.items.get(tid)
            return dict(it["report"]) if it and it["report"] else None

    def forget(self, tid):
        with self.cond:
            self.items.pop(tid, None)

    def poll(self, tid, body, nonce, want):
        """Handle one node request; waits up to body['hold'] seconds for something to send."""
        with self.cond:
            it = self.item(tid)
            if nonce in it["nonces"]:
                raise ValueError("replay")
            it["nonces"].append(nonce)
            for r in body.get("results") or []:
                if isinstance(r, dict) and r.get("id") in it["results"]:
                    it["results"][r["id"]] = r
            it["report"], it["at"], it["seq"] = body, time.time(), it["seq"] + 1
            self.cond.notify_all()
            seq = it["seq"]
            end = time.time() + min(max(float(body.get("hold") or 0), 0), 15)
            while not it["queue"] and not it["nudge"] and it["seq"] == seq and time.time() < end:
                self.cond.wait(end - time.time())
            it["at"] = time.time()
            it["nudge"] = False
            cmds, it["queue"] = it["queue"], []
        return {"ok": True, "cmds": cmds, "want": want()}

    def nudge(self, tid):
        with self.cond:
            self.item(tid)["nudge"] = True
            self.cond.notify_all()

    def next_report(self, tid, timeout=10):
        """Ask the node for a new report and wait for it."""
        with self.cond:
            it = self.item(tid)
            seq = it["seq"]
            it["nudge"] = True
            self.cond.notify_all()
            self.cond.wait_for(lambda: it["seq"] > seq, timeout)
            return dict(it["report"]) if it["seq"] > seq else None

    def call(self, tid, cmd, timeout=20, **kw):
        rid = secrets.token_hex(8)
        with self.cond:
            it = self.item(tid)
            it["results"][rid] = None
            it["queue"].append(dict(kw, cmd=cmd, id=rid))
            self.cond.notify_all()
            try:
                if not self.cond.wait_for(lambda: it["results"][rid] is not None, timeout):
                    it["queue"] = [c for c in it["queue"] if c["id"] != rid]
                    raise RuntimeError("نود در زمان مقرر پاسخ نداد")
                res = it["results"][rid]
            finally:
                it["results"].pop(rid, None)
        if not res.get("ok"):
            raise RuntimeError(res.get("error") or "سرور مقابل بدون توضیح رد کرد")
        return res


class Settings:
    def __init__(self):
        self.lock = threading.Lock()

    def get(self):
        s = read_json(SETTINGS, {})
        s.setdefault("telegram", {})
        s.setdefault("tunnels", {})
        return s

    def tunnel(self, tid):
        return dict({"failover": True, "failback": True, "policy": "balanced", "order": [], "primary": "", "degrade_loss": 20, "max_switches": 4,
                     "quota_gb": 0, "quota_action": "notify"}, **self.get()["tunnels"].get(str(tid), {}))

    def update(self, fn):
        with self.lock:
            s = self.get()
            fn(s)
            os.makedirs(CONF_DIR, exist_ok=True)
            write_json(SETTINGS, s)

    def set_tunnel(self, tid, **kw):
        self.update(lambda s: s["tunnels"].setdefault(str(tid), {}).update(kw))


class Monitor:
    def __init__(self, panel):
        self.panel = panel
        self.store = Store()
        self.links = Links()
        self.settings = Settings()
        self.s = {}
        self.server_info = {}
        self.local_types, self.local_installable = None, []
        self.cpu = None
        self.benches, self.bench_lock = {}, threading.Lock()
        self.conns = None
        self.latest = {"version": None, "checked": 0}
        self.switch_lock = threading.Lock()
        self.pool = ThreadPoolExecutor(max_workers=16)
        self.alerts = Alerts(self)
        # Outages left open by a previous run are closed or reopened by what the pings show now.
        self.open_events = {tid: eid for eid, tid in self.store.q("SELECT id,tid FROM events WHERE end IS NULL AND kind='down'")}
        self.closed_events = {}   # tid -> (event, time): a repair can still report after the tunnel answered again
        for x in self.store.incidents(200):   # a port that was still silent before a restart stays the same incident
            if x["kind"] == "service" and x["end"] is None and x["tid"] is not None and "port" in x:
                self.st(x["tid"])["svc"][x["port"]] = {"up": False, "bad": 4, "eid": x["id"]}
        self.alerts.told.update(("down", tid) for tid in self.open_events)

    # --- node access
    def managed(self, t):
        """True when this panel is the master of the tunnel (not a node of another panel)."""
        return bool(t["agent_token"]) and not t["ctrl"] and not (
            load_global()["role"] == "iran" and t["local_tun"].startswith(MOTHER_NET + "."))

    def legacy(self, t):
        return load_global()["role"] == "foreign" and self.managed(t) and not self.links.fresh(t["id"])

    def node_call(self, t, cmd, timeout=20, **kw):
        if self.links.fresh(t["id"]):
            return self.links.call(t["id"], cmd, timeout, **kw)
        if self.legacy(t):
            return agent_call(t, cmd, timeout, **kw)
        raise RuntimeError("سرور مقابل به پنل وصل نیست")

    def want(self, tid):
        t = get_tunnel(tid) or {}
        want = {"type": t.get("type"), "udp_port": t.get("udp_port", ""), "mtu": t.get("mtu"), "dial": t.get("dial"), "domain": t.get("domain", ""),
                "tune": t.get("tune", "")}
        # Only once a route was chosen here: one set by hand on the other server is left alone.
        hops = self.settings.tunnel(tid).get("hops")
        if hops is not None:
            want["via"] = hops[-1] if hops else ""
        return want

    def hops(self, t):
        """The relays of a tunnel, from this server towards the other one."""
        h = self.settings.tunnel(t["id"]).get("hops")
        return h if h is not None else [t["via"]] if t.get("via") else []

    def apply_via(self, t, hops):
        """Route a tunnel through relays, or straight again. With a linked node a route that does not answer is undone."""
        s, tid = self.st(t["id"]), t["id"]
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        linked = self.links.fresh(tid)
        if linked and newer_version("6.0.0", (self.links.report(tid) or {}).get("version") or "0"):
            raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
        before = self.hops(t)
        route = " ← ".join(hops) if hops else "مستقیم"

        def use(h):
            self.settings.set_tunnel(tid, hops=h)
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--via", h[0] if h else "none")
            if rc != 0:
                raise RuntimeError(last_error(msg))
            self.links.nudge(tid)
        if not linked:
            try:
                use(hops)
            except RuntimeError as e:
                self.settings.set_tunnel(tid, hops=before)
                raise ValueError(str(e)) from None
            self.store.event(t, "route", "info", f"مسیر این سرور: {route}", "سرور مقابل باید با دستور mdtun via هماهنگ شود.")
            return False
        was_up = s["up"]
        s["busy"] = "switch"

        def go():
            with self.switch_lock:
                try:
                    self.set_op(tid, "switch", "در حال تغییر مسیر روی دو سرور...")
                    # The other server gets the new route first; it keeps reaching the panel over the public path.
                    self.settings.set_tunnel(tid, hops=hops)
                    self.links.nudge(tid)
                    self.links.next_report(tid)
                    use(hops)
                    if self.answers(t, 40):
                        self.set_op(tid, "switch", f"مسیر تانل: {route}", True, True)
                        self.store.event(t, "route", "ok", f"مسیر تانل عوض شد: {route}")
                    elif was_up:
                        use(before)
                        self.set_op(tid, "switch", "مسیر تازه جواب نداد؛ به مسیر قبلی برگشت. دستور رله را اجرا کرده‌اید؟", True, False)
                        self.store.event(t, "route", "warn", f"مسیر {route} جواب نداد", "تنظیم به مسیر قبلی برگشت.")
                    else:
                        self.set_op(tid, "switch", "مسیر تازه هم جواب نداد", True, False)
                except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
                    self.settings.set_tunnel(tid, hops=before)
                    self.set_op(tid, "switch", str(e), True, False)
                finally:
                    s["busy"] = None
        threading.Thread(target=go, daemon=True).start()
        return True

    # --- sampling
    def st(self, tid):
        return self.s.setdefault(tid, {
            "rtt": deque(maxlen=80), "rx_rate": deque(maxlen=80), "tx_rate": deque(maxlen=80), "loss": deque(maxlen=20),
            "last_rtt": None, "fails": 0, "oks": 0, "up": None, "since": None, "prev": None, "busy": None, "op": None, "diag": None,
            "min": None, "acc": [0, 0, 0.0, 0, 0], "next_failover": 0, "next_diag": 0, "rounds": 0, "bad_since": None, "next_improve": 0, "next_back": 0, "back_ok": 0, "base": None, "svc": {}, "rx": None, "tx": None,
            "rebuilt": False, "rebuilds": deque(), "switches": deque(), "limit_told": False, "mtu_bad": False})

    def sample(self, t):
        s, now = self.st(t["id"]), time.time()
        c = iface_counters(t["iface"])
        rx, tx = c["rx_bytes"], c["tx_bytes"]
        s["rx"], s["tx"] = rx, tx
        drx = dtx = 0
        if rx is not None:
            if s["prev"] is None:
                row = self.store.q("SELECT rx,tx FROM counters WHERE tid=?", t["id"])
                s["prev"] = (row[0][0], row[0][1], None) if row else (rx, tx, None)
            prx, ptx, pt = s["prev"]
            # The interface is recreated on every change, which resets its counters.
            drx, dtx = (rx - prx if rx >= prx else rx), (tx - ptx if tx >= ptx else tx)
            if pt:
                s["rx_rate"].append(drx * 8 / max(now - pt, 0.1))
                s["tx_rate"].append(dtx * 8 / max(now - pt, 0.1))
            s["prev"] = (rx, tx, now)
        rtt = ping_stats(t["peer_tun"], count=1, iface=t["iface"], timeout=1)["avg"] if rx is not None else None
        s["last_rtt"] = rtt
        s["rtt"].append(rtt)
        s["loss"].append(0 if rtt is not None else 1)
        self.account(t, s, int(now), rtt, drx, dtx)
        if rtt is not None:
            s["oks"], s["fails"] = s["oks"] + 1, 0
        else:
            s["fails"], s["oks"] = s["fails"] + 1, 0
        if s["oks"] >= 2 and s["up"] is not True:
            self.on_up(t, s)
        elif s["fails"] >= DOWN_AFTER and s["up"] is not False and s["busy"] not in ("switch", "mtu"):
            self.on_down(t, s)

    def account(self, t, s, now, rtt, drx, dtx):
        minute = now - now % 60
        if s["min"] is not None and s["min"] != minute:
            n, ok, rsum, arx, atx = s["acc"]
            self.store.add_minute(t["id"], s["min"], n, ok, rsum / ok if ok else None, arx, atx)
            if s["prev"]:
                self.store.run("INSERT OR REPLACE INTO counters(tid,rx,tx,created) VALUES(?,?,?,?)", t["id"], s["prev"][0], s["prev"][1], t["created"])
            s["acc"] = [0, 0, 0.0, 0, 0]
        s["min"] = minute
        a = s["acc"]
        a[0] += 1
        if rtt is not None:
            a[1] += 1
            a[2] += rtt
        a[3] += drx
        a[4] += dtx

    def on_up(self, t, s):
        was_known = s["up"] is not None
        s["up"], s["since"], s["diag"], s["rebuilt"] = True, time.time(), None, False
        self.pool_refresh()
        eid = self.open_events.pop(t["id"], None)
        if eid:
            self.closed_events[t["id"]] = (eid, time.time())
            start = self.store.q("SELECT t FROM events WHERE id=?", eid)[0][0]
            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
            was = (self.store.incident(eid) or {}).get("type")
            self.store.note_incident(eid, recovery=f"تانل با تغییر نوع به {TYPE_NAMES[t['type']]} دوباره وصل شد" if was and was != t["type"]
                                     else "تانل با همان نوع دوباره وصل شد")
            self.alerts.add("up", f"تانل «{t['name']}» دوباره وصل شد", f"مدت قطعی: {fmt_dur(time.time() - start)}\nنوع تانل: {TYPE_NAMES[t['type']]}", t)
        elif not was_known and not self.store.q("SELECT 1 FROM minute WHERE tid=? LIMIT 1", t["id"]):
            self.store.event(t, "up", "ok", "تانل برای اولین بار وصل شد", proto_label(t))

    def on_down(self, t, s):
        s["up"], s["since"] = False, time.time() - s["fails"] * PING_EVERY
        self.pool_refresh()
        s["next_diag"] = 0
        if t["id"] not in self.open_events:
            self.open_events[t["id"]] = self.store.event(t, "down", "bad", "تانل قطع شد", "در حال پیدا کردن علت...", open_=True)
            self.store.run("UPDATE events SET t=? WHERE id=?", int(s["since"]), self.open_events[t["id"]])
            self.store.note_incident(self.open_events[t["id"]], type=t["type"], peer=t["peer"], via=t.get("via") or "",
                                     here=load_global()["role"])
            s["announce"] = True
        else:
            s["since"] = self.store.q("SELECT t FROM events WHERE id=?", self.open_events[t["id"]])[0][0]

    def note(self, tid, action):
        """Record what was done about the outage that is open, or that ended a moment ago."""
        eid = self.open_events.get(tid)
        if not eid:
            eid, at = self.closed_events.get(tid, (None, 0))
            if time.time() - at > 90:
                return
        if eid:
            self.store.note_incident(eid, action=action)

    def pool_refresh(self):
        """A server stopped or started answering: shared ports move at once, without waiting for the health timer."""
        if load_global()["role"] == "iran" and any(t.get("share") for t in load_tunnels()):
            threading.Thread(target=lambda: self.panel.cli("pool-refresh"), daemon=True).start()

    # --- diagnosis
    def diagnose(self, t):
        """Find out why a tunnel does not answer. Returns {code, title, hint}."""
        d = self.find_cause(t)
        if t["via"] and d["code"] not in ("local_down", "no_internet"):
            d["hint"] += f" این تانل از رله‌ی {t['via']} می‌گذرد: روشن بودن رله و دستور mdtun relay-list روی آن را هم بررسی کنید."
        return d

    @staticmethod
    def resources():
        """Load and firewall table of this server at the moment of the outage."""
        facts = [f"بار پردازنده‌ی این سرور: {os.getloadavg()[0]:.1f} روی {os.cpu_count()} هسته"]
        used, limit = (read_int("/proc/sys/net/netfilter/" + x) for x in ("nf_conntrack_count", "nf_conntrack_max"))
        if used is not None and limit:
            facts.append(f"جدول اتصال‌های فایروال (conntrack) {100 * used / limit:.0f}٪ پر است")
        return facts

    def find_cause(self, t):
        here, there = ("ایران", "خارج") if load_global()["role"] == "iran" else ("خارج", "ایران")
        proto = proto_label(t)
        facts = self.resources()

        def res(code, title, hint, sure="likely"):
            # sure: "yes" when the cause itself was observed, "likely" when it is the best reading of what was measured.
            return {"code": code, "title": title, "hint": hint, "sure": sure, "facts": facts, "at": int(time.time())}
        before = iface_counters(t["iface"])
        if before["rx_packets"] is None:
            facts.append("رابط تانل روی این سرور وجود ندارد")
            return res("local_down", f"تانل روی همین سرور ({here}) بالا نیست",
                       "پنل سعی می‌کند آن را دوباره بسازد. اگر درست نشد، سرویس را از تنظیمات ری‌استارت کنید.", "yes")
        facts.append("رابط تانل روی این سرور بالا است")
        if self.links.fresh(t["id"]):
            facts.append(f"سرور {there} روشن است و به پنل گزارش می‌دهد")
            a = self.links.next_report(t["id"])
            if a and not a.get("iface"):
                facts.append(f"سرور {there} گزارش داد رابط تانلش وجود ندارد")
                return res("node_iface_down", f"تانل روی سرور {there} بالا نیست", "سرور مقابل روشن و به پنل وصل است؛ دستور ساخت دوباره‌ی تانل برایش فرستاده شد.", "yes")
            if a and a.get("type") != t["type"]:
                why = f" خطای نود: {a['error']}" if a.get("error") else ""
                facts.append(f"نوع تانل این سرور: {TYPE_NAMES[t['type']]}، سرور {there}: {TYPE_NAMES.get(a.get('type'), '?')}")
                return res("type_mismatch", "نوع تانل در دو سرور یکی نیست",
                           f"این سرور {TYPE_NAMES[t['type']]} و سرور {there} {TYPE_NAMES.get(a.get('type'), '?')} است؛ نود باید خودکار هماهنگ شود.{why}", "yes")
            if a and is_forward(t["type"]):
                facts.append("داده‌ی آزمایشی از داخل تانل رد نشد")
                return res("forward_blocked", f"داده‌ای بین {there} و {here} روی {proto} رد نمی‌شود",
                           f"سرور {there} باید به پورت {udp_port(t)} سرور {here} وصل شود. یا این پورت در مسیر فیلتر است، یا فایروال دیتاسنتر آن را بسته است.")
            if a:
                # Both ends keep sending; each end's receive counter shows which direction gets through.
                before = iface_counters(t["iface"])
                end = time.time() + 9
                while time.time() < end:
                    ping_stats(t["peer_tun"], count=5, interval=0.2, iface=t["iface"])
                    time.sleep(1)
                b = self.links.next_report(t["id"])
                after = iface_counters(t["iface"])
                if b and b.get("iface") and after["rx_packets"] is not None:
                    arrived = (b["counters"].get("rx_packets") or 0) - (a["counters"].get("rx_packets") or 0)
                    returned = after["rx_packets"] - (before["rx_packets"] or 0)
                    facts.append(f"در چند ثانیه پینگ داخل تانل، {max(arrived, 0)} بسته به سرور {there} رسید و {max(returned, 0)} بسته برگشت")
                    if arrived <= 2:
                        return res("forward_blocked", f"بسته‌های {proto} از {here} به {there} نمی‌رسند",
                                   "هر دو سرور روشن‌اند، پس احتمالاً این پروتکل در مسیر فیلتر شده یا فایروالی جلوی آن است. ری‌استارت معمولاً کمکی نمی‌کند؛ نوع تانل را عوض کنید.")
                    if returned <= 2:
                        return res("return_blocked", f"جواب‌های {proto} از {there} به {here} برنمی‌گردند",
                                   f"بسته‌ها به سرور {there} می‌رسند ولی مسیر برگشت بسته است. نوع تانل باید عوض شود.")
                    return res("icmp_only", "بسته‌ها رد و بدل می‌شوند ولی پینگ داخل تانل جواب ندارد", f"فایروال سرور {there} را بررسی کنید.")
                facts.append("اندازه‌گیری دوم کامل نشد")
                return res("unknown", "علت قطعی مشخص نشد",
                           f"سرور {there} بار اول جواب داد ولی اندازه‌گیری کامل نشد. پنل دو دقیقه‌ی دیگر دوباره بررسی می‌کند.", "unknown")
        else:
            facts.append(f"سرور {there} الان به پنل گزارش نمی‌دهد")
        pub = ping_stats(t["peer"], count=4, interval=0.3)
        facts.append(f"پینگ آی‌پی {t['peer']} بیرون از تانل جواب نداد" if pub["avg"] is None
                     else f"پینگ آی‌پی {t['peer']} بیرون از تانل: {pub['avg']:.0f} میلی‌ثانیه")
        if pub["avg"] is None:
            # Pings abroad are often filtered; another live tunnel or node proves that this server is online.
            online = any(x["id"] != t["id"] and (self.st(x["id"])["up"] or self.links.fresh(x["id"])) for x in load_tunnels())
            net = [1] if online else list(self.pool.map(lambda h: ping_stats(h, count=2, interval=0.3)["avg"], ("1.1.1.1", "8.8.8.8", "4.2.2.4")))
            facts.append("تانل یا سرور دیگری از همین سرور وصل است، پس اینترنت آن کار می‌کند" if online else
                         "پینگ 1.1.1.1 و 8.8.8.8 و 4.2.2.4 هم جواب نداد" if not any(x is not None for x in net) else "پینگ مقصدهای دیگر اینترنت جواب داد")
            if not any(x is not None for x in net):
                return res("no_internet", f"اینترنت بین‌الملل سرور {here} احتمالاً قطع است",
                           "نه سرور مقابل به پینگ جواب می‌دهد و نه هیچ مقصد خارجی دیگر. به احتمال زیاد مشکل از دیتاسنتر یا اینترنت کشور است، نه از تانل.")
            return res("peer_unreachable", f"سرور {there} ({t['peer']}) در دسترس نیست",
                       "این سرور اینترنت دارد ولی آی‌پی مقابل جواب نمی‌دهد: سرور خاموش است، آی‌پی فیلتر شده، یا پینگ آن بسته است.")
        why = ("سرور به پنل گزارش می‌داد ولی دیگر وصل نیست؛ احتمالاً سرویس تانل روی آن متوقف شده یا سرور ری‌استارت شده است."
               if self.links.report(t["id"]) else
               "برای تشخیص دقیق و تغییر خودکار نوع تانل، دستور اتصال این تانل را یک بار روی سرور مقابل اجرا کنید.")
        return res("peer_silent", f"سرور {there} روشن است ولی تانل {proto} جواب نمی‌دهد", "یا این پروتکل در مسیر فیلتر شده یا سرویس تانل روی آن سرور متوقف است. " + why, "unknown")

    # --- limits: a path that keeps failing must not turn into a restart loop or an endless switching of types
    def allowance(self, t, kind):
        """(automatic actions of this kind left now, when the next one is free again or 0)."""
        s = self.st(t["id"])
        limit, window = (REBUILD_LIMIT, REBUILD_WINDOW) if kind == "rebuilds" else (self.settings.tunnel(t["id"])["max_switches"], SWITCH_WINDOW)
        done = s[kind]
        while done and done[0] <= time.time() - window:
            done.popleft()
        return max(0, limit - len(done)), int(done[-limit] + window) if len(done) >= limit > 0 else 0

    def may_rebuild(self, t):
        if not self.allowance(t, "rebuilds")[0]:
            self.note(t["id"], "ساخت دوباره‌ی خودکار موقتاً متوقف است؛ در ۱۵ دقیقه چند بار انجام شده")
            return False
        self.st(t["id"])["rebuilds"].append(time.time())
        return True

    def limit_reached(self, t):
        """True, and says so once, when the type of this tunnel may not be changed automatically for a while."""
        s = self.st(t["id"])
        left, again = self.allowance(t, "switches")
        if left:
            s["limit_told"] = False
            return False
        s["next_failover"] = max(s["next_failover"], again)
        if not s["limit_told"]:
            s["limit_told"] = True
            text = f"در یک ساعت گذشته چند بار عوض شده است. تا {fmt_dur(max(60, again - time.time()))} دیگر خودکار عوض نمی‌شود."
            self.set_op(t["id"], "failover", "تغییر خودکار موقتاً متوقف شد تا تانل پشت سر هم عوض نشود", True, False)
            self.note(t["id"], "تغییر خودکار موقتاً متوقف شد تا تانل پشت سر هم عوض نشود")
            self.store.event(t, "heal", "warn", "تغییر خودکار موقتاً متوقف شد", text)
            self.alerts.add("heal", f"تانل «{t['name']}»: تغییر خودکار موقتاً متوقف شد", text, t)
        return True

    def reset_healing(self, tid):
        """The user acted, or asked for another try: earlier automatic attempts no longer count."""
        s = self.st(tid)
        s["switches"].clear()
        s["rebuilds"].clear()
        s.update(rounds=0, next_failover=0, next_diag=0, next_back=0, next_improve=0, rebuilt=False, limit_told=False)

    def recover_same(self, t, s):
        """Level 2: once per outage the same tunnel is built again before anything about it is changed.
        True when nothing more should be done: it answers, or something else took over."""
        if s["rebuilt"]:
            return False
        wait = FAILOVER_AFTER - (time.time() - (s["since"] or 0))
        if wait > 0:
            time.sleep(wait)
        now_t = get_tunnel(t["id"])
        if s["up"] is not False or s["busy"] != "diag" or not now_t or now_t["type"] != t["type"]:
            return True
        if not self.may_rebuild(t):
            return False
        s["rebuilt"] = True
        self.note(t["id"], "همین تانل دوباره ساخته شد، بدون تغییر نوع")
        try:
            self.node_call(t, "repair")
        except (RuntimeError, OSError, ValueError):
            pass   # the other server cannot be reached: this end is rebuilt alone
        self.panel.cli("tunnel-set", str(t["id"]), "--mtu", t["mtu"])
        if self.answers(t, REBUILD_WAIT):
            self.note(t["id"], "تانل بعد از ساخت دوباره جواب داد")
            return True
        self.note(t["id"], "ساخت دوباره‌ی همین تانل کافی نبود")
        return False

    def handle_down(self, t):
        """Runs in its own thread while a tunnel is down: diagnose, tell the user, repair or switch type."""
        s = self.st(t["id"])
        try:
            d = self.diagnose(t)
            if s["up"] is not False:
                return
            s["diag"] = d
            eid = self.open_events.get(t["id"])
            if eid:
                old = (self.store.incident(eid) or {}).get("code")
                self.store.run("UPDATE events SET title=?, detail=? WHERE id=?", d["title"], d["hint"], eid)
                self.store.note_incident(eid, action=f"تشخیص تازه: {d['title']}" if old and old != d["code"] else None,
                                         code=d["code"], sure=d["sure"], facts=d["facts"])
            if s.pop("announce", False):
                self.alerts.add("down", f"تانل «{t['name']}» قطع شد", f"{d['title']}\n{d['hint']}", t)
            switch = d["code"] in ("forward_blocked", "return_blocked", "icmp_only")
            if (switch or d["code"] in ("peer_silent", "unknown")) and self.recover_same(t, s):
                return
            if d["code"] == "local_down":
                if self.may_rebuild(t):
                    rc = self.panel.cli("tunnel-set", str(t["id"]), "--mtu", t["mtu"])[0]
                    self.note(t["id"], "ساخت دوباره‌ی تانل روی این سرور اجرا شد" if rc == 0 else "ساخت دوباره‌ی تانل روی این سرور ناموفق بود")
            elif d["code"] == "node_iface_down":
                if self.may_rebuild(t):
                    self.note(t["id"], "دستور ساخت دوباره‌ی تانل برای سرور مقابل فرستاده شد")
                    self.node_call(t, "repair")
            elif switch and not self.settings.tunnel(t["id"])["failover"]:
                self.note(t["id"], "تغییر خودکار نوع برای این تانل خاموش است")
            elif switch and time.time() >= s["next_failover"]:
                wait = FAILOVER_AFTER - (time.time() - (s["since"] or 0))
                if wait > 0:
                    time.sleep(wait)
                now_t = get_tunnel(t["id"])
                if s["up"] is False and s["busy"] == "diag" and now_t and now_t["type"] == t["type"]:
                    self.failover(t)
        except Exception as e:
            print("handle_down:", e, file=sys.stderr)
        finally:
            s["next_diag"] = time.time() + 120
            if s["busy"] == "diag":
                s["busy"] = None

    # --- tunnel type
    def types_here(self):
        if self.local_types is None:
            self.local_types, self.local_installable = supported_types()
        return self.local_types

    def apply_type(self, t, ttype, port, wait=35, dial=None, domain=None):
        """Switch both ends and wait for a ping. Returns True when the tunnel answers."""
        extra = [] if domain is None else ["--domain", domain]
        rc, _, msg = self.panel.cli("tunnel-set", str(t["id"]), "--type", ttype, "--udp-port", str(port or ""), "--dial", dial or t["dial"], *extra)
        if rc != 0:
            raise RuntimeError(last_error(msg))
        self.links.nudge(t["id"])
        return self.answers(t, wait)

    def answers(self, t, wait):
        end = time.time() + wait
        while time.time() < end:
            if ping_stats(t["peer_tun"], count=2, interval=0.3, iface=t["iface"])["avg"] is not None:
                return True
            time.sleep(1)
        return False

    def set_op(self, tid, kind, text, done=False, ok=None):
        self.st(tid)["op"] = {"kind": kind, "text": text, "done": done, "ok": ok, "at": int(time.time())}

    # --- probes, failover, failback
    def probe(self, t, ttype, speed_secs=0, wait=14):
        """Bring up a second tunnel of another type on both ends, measure it and remove it. The live tunnel is not touched."""
        tid, here = t["id"], load_global()["role"]
        local, peer = probe_net(t)
        iface = f"{PROBE_PREFIX}{tid}"
        r = {"type": ttype, "ok": False, "rtt": None, "jitter": None, "loss": None, "down": None, "up": None, "setup": None, "cpu": None, "error": None}
        start = time.time()
        if is_forward(ttype) and here != "iran":
            return dict(r, error="تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
        try:
            self.node_call(t, "probe_up", 75, type=ttype)
            rc, _, msg = self.panel.cli("probe-up", str(tid), ttype, timeout=75)
            if rc != 0:
                raise RuntimeError(last_error(msg))
            end = time.time() + wait
            while ping_stats(peer, count=1, iface=iface)["avg"] is None:
                if time.time() > end:
                    r["error"] = "no answer"
                    return r
            r["setup"] = round(time.time() - start, 1)
            p = ping_stats(peer, count=20, interval=0.1, iface=iface)
            r.update(ok=p["avg"] is not None, rtt=p["avg"], jitter=p["jitter"], loss=p["loss"])
            if speed_secs and r["ok"]:
                cpu = cpu_times()
                forward = forward_info(iface)
                to = (peer,) if not forward else ("127.0.0.1",)
                port = forward[1] if forward else PROBE_PORT
                a, b = None, None
                if not forward or forward[2] == "tcp":   # a UDP-only forward has no stream to measure
                    a, b = (probe_speed(to[0], kind, speed_secs, port) for kind in ("D", "V" if forward else "U"))
                r["cpu"] = cpu_percent(cpu, cpu_times())
                # "down" is always Foreign -> Iran, the direction users download in.
                r["down"], r["up"] = (a, b) if here == "iran" else (b, a)
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as e:
            r["error"] = str(e)
        finally:
            self.panel.cli("probe-down", str(tid), timeout=60)
            try:
                self.node_call(t, "probe_down", 30)
            except (RuntimeError, OSError, ValueError):
                pass  # the node removes an abandoned probe by itself
        return r

    def ready_types(self, tid):
        node = (self.links.report(tid) or {}).get("types") or []
        return [x for x in TYPES if x in node and x in self.types_here()]

    def candidates(self, t):
        """Backup types to try, best first."""
        cfg, ready = self.settings.tunnel(t["id"]), self.ready_types(t["id"])
        order = [x for x in cfg["order"] if x in PROTOCOLS] or list(FAILOVER_ORDER)
        if load_global()["role"] != "iran" or t["ports"] == "all":
            order = [x for x in order if not is_forward(x)]
        elif not cfg["order"]:
            # Of the port forwarders, REALITY, bh-tcp and BackPack keep forwarding UDP; dropping it is for the user to decide.
            order = [x for x in order if not is_forward(x) or x in ("reality", "bh-tcp") or PROTOCOLS[x]["kind"] == "backpack"]
        if not cfg["order"]:
            # Another kind of packet gets past a filter; the same kind usually does not.
            order.sort(key=lambda x: PROTOCOLS[x]["net"] == PROTOCOLS[t["type"]]["net"] == "gre")
            # A recent comparison on this very path says more than the general order.
            best = [r["type"] for r in rank(self.store.measured(t["id"]), cfg["policy"])]
            order = [x for x in best if x in order] + [x for x in order if x not in best]
            if cfg["policy"] == "secure":
                order = [x for x in order if PROTOCOLS[x]["enc"]]
        return [x for x in order if x != t["type"] and x in ready]

    @staticmethod
    def can_probe(t, ttype):
        return not (PROTOCOLS[t["type"]].get("dev") == "ipip" == PROTOCOLS[ttype].get("dev"))

    def change_to(self, t, ttype, kind, why, port=""):
        """Switch both ends; go back to the previous type when the new one does not answer."""
        tid, old = t["id"], TYPE_NAMES[t["type"]]
        self.st(tid)["switches"].append(time.time())
        self.set_op(tid, kind, f"در حال تغییر از {old} به {TYPE_NAMES[ttype]}...")
        if self.apply_type(t, ttype, port):
            self.set_op(tid, kind, f"تانل با {TYPE_NAMES[ttype]} وصل است", True, True)
            self.store.event(t, kind, "ok", f"نوع تانل خودکار از {old} به {TYPE_NAMES[ttype]} عوض شد", why)
            self.alerts.add(kind, f"نوع تانل «{t['name']}» خودکار از {old} به {TYPE_NAMES[ttype]} عوض شد", why, t)
            return True
        self.apply_type(t, t["type"], t["udp_port"], wait=5)
        return False

    def failover(self, t):
        s, tid = self.st(t["id"]), t["id"]
        cfg = self.settings.tunnel(tid)
        with self.switch_lock:
            s["busy"] = "switch"
            try:
                for ttype in self.candidates(t):
                    if s["up"]:
                        return self.set_op(tid, "failover", "تانل خودش دوباره وصل شد", True, True)
                    if self.limit_reached(t):
                        return
                    self.set_op(tid, "failover", f"در حال آزمایش {TYPE_NAMES[ttype]} در کنار {TYPE_NAMES[t['type']]}...")
                    if self.can_probe(t, ttype):
                        r = self.probe(t, ttype)
                        if not r["ok"] or r["loss"] > 30:
                            self.note(tid, f"{TYPE_NAMES[ttype]} در کنار تانل آزمایش شد و جواب قابل قبولی نداد")
                            continue
                    try:
                        changed = self.change_to(t, ttype, "failover", "تانل قبلی قطع بود؛ مسیر تازه قبل از تغییر آزمایش شد.")
                    except RuntimeError as e:   # refused here, for example a port that is taken: try the next one
                        print(f"failover to {ttype}: {e}", file=sys.stderr)
                        self.note(tid, f"تغییر به {TYPE_NAMES[ttype]} انجام نشد")
                        continue
                    self.note(tid, f"نوع تانل به {TYPE_NAMES[ttype]} عوض شد" if changed else f"{TYPE_NAMES[ttype]} وصل نشد و تنظیم قبلی برگشت")
                    if changed:
                        s["rounds"], s["next_back"], s["back_ok"] = 0, time.time() + FAILBACK_EVERY, 0
                        # A first choice that fails again soon after going back must prove itself for longer next time.
                        again = time.time() - cfg.get("back_at", 0) < 6 * 3600
                        self.settings.set_tunnel(tid, primary=cfg["primary"] or t["type"], back_need=min(48, cfg.get("back_need", FAILBACK_NEED) * 3) if again else FAILBACK_NEED)
                        return
                wait = BACKOFF[min(s["rounds"], len(BACKOFF) - 1)]
                s["rounds"] += 1
                s["next_failover"] = time.time() + wait
                self.set_op(tid, "failover", "هیچ مسیر پشتیبانی جواب نداد", True, False)
                self.note(tid, "هیچ مسیر پشتیبانی جواب نداد؛ بعداً دوباره آزمایش می‌شود")
                if s["rounds"] == 1:
                    self.store.event(t, "failover", "bad", "هیچ مسیر پشتیبانی جواب نداد", f"همه‌ی نوع‌های آماده آزمایش شدند. تلاش بعدی {fmt_dur(wait)} دیگر است.")
                    self.alerts.add("heal", f"تانل «{t['name']}»: هیچ مسیر قابل دسترسی پیدا نشد", "همه‌ی نوع‌های آماده آزمایش شدند و هیچ‌کدام جواب نداد.", t)
            finally:
                s["busy"] = None

    def background(self, kind, t, fn):
        s = self.st(t["id"])
        if s["busy"]:
            return
        s["busy"] = kind

        def go():
            try:
                fn()
            except Exception as e:
                print(f"{kind}:", repr(e), file=sys.stderr)
            finally:
                s["busy"] = None
        threading.Thread(target=go, daemon=True).start()

    def look_after(self, t):
        """For a tunnel that is up: return to the first choice once it works again, or leave a type that loses packets."""
        s, cfg, now = self.st(t["id"]), self.settings.tunnel(t["id"]), time.time()
        if s["up"] is not True or s["busy"] or not self.managed(t) or not self.links.fresh(t["id"]):
            return
        first = cfg["primary"]
        if cfg["failback"] and first in PROTOCOLS and first != t["type"] and now >= s["next_back"] and self.can_probe(t, first):
            s["next_back"] = now + FAILBACK_EVERY
            if self.limit_reached(t):
                return

            def back():
                r = self.probe(t, first)
                s["back_ok"] = s["back_ok"] + 1 if r["ok"] and r["loss"] <= 5 else 0
                if s["back_ok"] >= cfg.get("back_need", FAILBACK_NEED):
                    s["back_ok"] = 0
                    self.settings.set_tunnel(t["id"], back_at=time.time())
                    self.change_to(t, first, "failback", "انتخاب اول چند بار پشت سر هم آزمایش شد و دوباره سالم است.", cfg.get("primary_port", ""))
            return self.background("probe", t, back)
        loss = self.loss(s, 40)
        if loss is None or loss < cfg["degrade_loss"] or not cfg["failover"]:
            s["bad_since"] = None
            return
        s["bad_since"] = s["bad_since"] or now
        if now - s["bad_since"] < DEGRADED_FOR or now < s["next_improve"]:
            return
        s["next_improve"] = now + 1800
        if self.limit_reached(t):
            return

        def improve():
            for ttype in [x for x in self.candidates(t) if self.can_probe(t, x)][:4]:
                r = self.probe(t, ttype)
                if r["ok"] and r["loss"] <= min(5, loss / 3):
                    if self.change_to(t, ttype, "failover", f"تانل قبلی {loss:.0f}٪ بسته‌ها را گم می‌کرد."):
                        self.settings.set_tunnel(t["id"], primary=cfg["primary"] or t["type"])
                        s["next_back"] = time.time() + FAILBACK_EVERY
                        return
            self.store.event(t, "loss", "warn", f"تانل {loss:.0f}٪ بسته‌ها را گم می‌کند", "نوع‌های پشتیبان هم بهتر نبودند؛ مشکل از خود مسیر است.")
        self.background("probe", t, improve)

    def check_mtu(self, t):
        """Small pings get through while full-size packets do not: pages half load and downloads stall."""
        s = self.st(t["id"])
        if s["up"] is not True or s["busy"] or is_forward(t["type"]):
            return
        size = read_int(f"/sys/class/net/{t['iface']}/mtu")
        if not size:
            return

        def full():
            return subprocess.run(["ping", "-4", "-n", "-q", "-I", t["iface"], "-M", "do", "-s", str(size - 28), "-c", "4", "-i", "0.3", "-W", "1",
                                   t["peer_tun"]], capture_output=True).returncode == 0
        passes = full() or full()
        if passes:
            s["mtu_bad"] = False
        # Only a tunnel that still carries small packets has a size problem; otherwise it is simply down.
        elif not s["mtu_bad"] and s["up"] is True and ping_stats(t["peer_tun"], count=3, interval=0.3, iface=t["iface"])["avg"] is not None:
            s["mtu_bad"] = True
            title, hint = "بسته‌های بزرگ از تانل رد نمی‌شوند", "بعضی سایت‌ها و دانلودها گیر می‌کنند. در «پیکربندی» تانل «تنظیم خودکار MTU» را بزنید."
            eid = self.store.event(t, "loss", "warn", title, hint)
            self.store.note_incident(eid, code="mtu_blackhole", sure="yes", type=t["type"],
                                     facts=[f"پینگ کوچک داخل تانل جواب می‌دهد ولی بسته‌ی {size} بایتی رد نمی‌شود"])
            self.alerts.add("loss", f"تانل «{t['name']}»: {title}", hint, t)

    # --- health score
    @staticmethod
    def loss(s, n=80):
        last = list(s["rtt"])[-n:]
        return 100.0 * sum(x is None for x in last) / len(last) if len(last) >= 10 else None

    def health(self, t):
        """0-100 from measured values; every deduction is listed, so the number can be explained."""
        s = self.st(t["id"])
        if s["up"] is not True:
            return {"score": 0 if s["up"] is False else None, "parts": []}
        rtts = [x for x in s["rtt"] if x is not None]
        loss = self.loss(s)
        parts = []

        def take(key, value, points):
            if points >= 1:
                parts.append({"key": key, "value": round(value, 1), "points": round(points)})
        if loss:
            take("loss", loss, min(60, loss * 3))
        if len(rtts) > 5:
            jitter = statistics.mean(abs(a - b) for a, b in zip(rtts, rtts[1:]))
            take("jitter", jitter, min(15, max(0, jitter - 5) * 0.75))
            if s["base"]:
                now = statistics.median(rtts)
                take("rtt", now, min(20, max(0, now / s["base"] - 1.3) * 25))
        if s["mtu_bad"]:
            take("mtu", 1, 25)
        down = [x for x in self.services(t) or [] if not x["up"]]
        take("service", len(down), min(30, 15 * len(down)))
        i = self.server_info
        if i.get("conntrack_max") and i["conntrack"] / i["conntrack_max"] > 0.8:
            take("conntrack", 100 * i["conntrack"] / i["conntrack_max"], 20)
        if (i.get("cpu") or 0) > 90:
            take("cpu", i["cpu"], 15)
        return {"score": max(1, 100 - sum(p["points"] for p in parts)), "parts": parts}

    # --- benchmark
    def prepare(self, t, types):
        """Install what the types need on both ends; returns {type: error} for what could not be installed."""
        here, node = [x for x in types if x not in self.types_here()], self.links.report(t["id"]) or {}
        errors, there = {}, [x for x in types if x not in (node.get("types") or [])]
        if there:
            self.node_call(t, "prepare", types=there)
        for x in here:
            rc, _, msg = self.panel.cli("type-install", x, timeout=900)
            if rc != 0:
                errors[x] = last_error(msg)
        if here:
            self.local_types = None
        end = time.time() + 900
        while there and time.time() < end:
            job = (self.links.next_report(t["id"]) or {}).get("job")
            if job and job["state"] == "done":
                errors.update({k: "سرور مقابل: " + v for k, v in job["errors"].items()})
                break
            time.sleep(1)
        return errors

    def benchmark(self, t, types, secs):
        tid, s = t["id"], self.st(t["id"])
        if not self.links.fresh(tid):
            raise ValueError("برای مقایسه، سرور مقابل باید به پنل وصل باشد؛ دستور اتصال را یک بار روی آن اجرا کنید")
        with self.bench_lock:
            job = self.benches.get(tid)
            if job and job["state"] == "running" and not job["stop"]:
                # Another type was picked while one is being measured: it waits for its turn.
                job["types"].extend(x for x in types if x not in job["types"][len(job["results"]):])
                return job
            if s["busy"] or (job and job["state"] == "running"):
                raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
            job = self.benches[tid] = {"state": "running", "now": None, "stage": "install", "types": list(types), "results": [], "at": int(time.time()), "stop": False}

        def following():
            with self.bench_lock:
                if job["stop"] or s["up"] is False:
                    job["error"] = "متوقف شد" if job["stop"] else "تانل اصلی وسط آزمایش قطع شد"
                elif len(job["results"]) < len(job["types"]):
                    return job["types"][len(job["results"])]
                job.update(state="done", now=None)

        def go():
            try:
                while (x := following()):
                    job.update(now=x, stage="install")
                    empty = {"type": x, "ok": False, "rtt": None, "jitter": None, "loss": None, "down": None, "up": None, "setup": None, "cpu": None}
                    if not self.can_probe(t, x):
                        r = dict(empty, error="کنار تانل IPIP فعلی قابل آزمایش نیست")
                    else:
                        error = self.prepare(t, [x]).get(x)
                        job["stage"] = "test"
                        r = dict(empty, error=error) if error else self.probe(t, x, secs)
                    job["results"].append(r)
            except Exception as e:
                job["error"] = str(e)
            finally:
                with self.bench_lock:
                    job.update(state="done", now=None)
                if job["results"]:
                    self.store.add_bench(tid, job["results"])
        self.background("bench", t, go)
        return job

    def apply_tune(self, t, tune):
        """New Backhaul settings on both ends; the old ones come back when the tunnel no longer answers."""
        s, tid = self.st(t["id"]), t["id"]
        if PROTOCOLS[t["type"]]["kind"] != "backhaul":
            raise ValueError("این تنظیمات فقط برای تانل‌های Backhaul است")
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        was_up, linked = s["up"], self.links.fresh(tid)
        s["busy"] = "switch"
        try:
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--tune", tune)
            if rc != 0:
                raise ValueError(last_error(msg))
            if not linked:
                return False
            self.links.nudge(tid)
            end = time.time() + 40
            while time.time() < end:
                if ping_stats(t["peer_tun"], count=1, iface=t["iface"])["avg"] is not None:
                    self.store.event(t, "switch", "info", "تنظیمات Backhaul عوض شد", tune or "پیش‌فرض")
                    return True
                time.sleep(2)
            if was_up:
                self.panel.cli("tunnel-set", str(tid), "--tune", t["tune"])
                self.links.nudge(tid)
                raise ValueError("با تنظیمات تازه تانل جواب نداد؛ تنظیمات قبلی برگشت")
            return True
        finally:
            s["busy"] = None

    def switch_type(self, t, ttype, port, dial=None, domain=None):
        """Change requested by the user. With a linked node a switch that does not answer is rolled back."""
        s, tid = self.st(t["id"]), t["id"]
        linked = self.links.fresh(tid)
        rep = self.links.report(tid) or {}
        if ttype not in TYPES:
            raise ValueError("نوع تانل درست نیست")
        if linked and rep.get("types") and ttype not in rep["types"] + (rep.get("installable") or []):
            if newer_version(HELPER_VERSION, rep.get("version") or "0"):
                raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
            raise ValueError(f"سرور مقابل از {TYPE_NAMES[ttype]} پشتیبانی نمی‌کند")
        if ttype not in self.types_here() + self.local_installable:
            raise ValueError(f"کرنل این سرور از {TYPE_NAMES[ttype]} پشتیبانی نمی‌کند")
        if port and not (str(port).isdigit() and 0 < int(port) < 65536):
            raise ValueError("شماره‌ی پورت درست نیست")
        if is_forward(ttype):
            if load_global()["role"] != "iran":
                raise ValueError("تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
            if t["ports"] == "all":
                raise ValueError("تانل‌های پورت‌فوروارد «همه‌ی پورت‌ها» ندارند؛ اول در تنظیمات تانل فهرست پورت‌ها را بنویسید")
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        self.settings.set_tunnel(tid, primary=ttype, primary_port=str(port or ""))
        self.reset_healing(tid)
        extra = [] if domain is None else ["--domain", domain]
        if not linked:
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--type", ttype, "--udp-port", str(port or ""), "--dial", dial or t["dial"], *extra)
            if rc != 0:
                raise ValueError(last_error(msg))
            self.store.event(t, "switch", "info", f"نوع تانل روی این سرور {TYPE_NAMES[ttype]} شد", "سرور مقابل باید با دستور اتصال هماهنگ شود.")
            return False
        was_up = s["up"]
        s["busy"] = "switch"

        def go():
            with self.switch_lock:
                try:
                    if ttype not in self.ready_types(tid):
                        self.set_op(tid, "switch", f"در حال نصب نیازهای {TYPE_NAMES[ttype]} روی دو سرور...")
                        err = self.prepare(t, [ttype]).get(ttype)
                        if err:
                            raise RuntimeError(err)
                    self.set_op(tid, "switch", f"در حال تغییر هر دو سرور به {TYPE_NAMES[ttype]}...")
                    if self.apply_type(t, ttype, port, dial=dial, domain=domain):
                        self.set_op(tid, "switch", f"تانل با {TYPE_NAMES[ttype]} وصل است", True, True)
                        self.store.event(t, "switch", "ok", f"نوع تانل به {TYPE_NAMES[ttype]} تغییر کرد")
                    elif was_up:
                        self.apply_type(t, t["type"], t["udp_port"])
                        self.settings.set_tunnel(tid, primary=t["type"], primary_port=t["udp_port"])
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} وصل نشد؛ به {TYPE_NAMES[t['type']]} برگشت", True, False)
                        self.store.event(t, "switch", "warn", f"{TYPE_NAMES[ttype]} وصل نشد", f"تنظیم به {TYPE_NAMES[t['type']]} برگشت.")
                    else:
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} هم جواب نداد", True, False)
                except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
                    self.settings.set_tunnel(tid, primary=t["type"], primary_port=t["udp_port"])
                    self.set_op(tid, "switch", str(e), True, False)
                finally:
                    s["busy"] = None
        threading.Thread(target=go, daemon=True).start()
        return True

    # --- MTU
    def tune_mtu(self, t):
        s, tid = self.st(t["id"]), t["id"]
        if s["up"] is not True or s["busy"]:
            raise ValueError("تانل باید آنلاین باشد")
        s["busy"] = "mtu"

        def probe():
            hi = read_int(f"/sys/class/net/{t['iface']}/mtu") or 1400
            top, lo, best = hi, 576, 0
            while lo <= hi:
                mid = (lo + hi) // 2
                ok = subprocess.run(["ping", "-4", "-n", "-I", t["iface"], "-M", "do", "-s", str(mid - 28), "-c", "2", "-i", "0.2",
                                     "-W", "1", t["peer_tun"]], capture_output=True).returncode == 0
                if ok:
                    best, lo = mid, mid + 1
                else:
                    hi = mid - 1
            return best, top

        def go():
            try:
                self.set_op(tid, "mtu", "در حال اندازه‌گیری بزرگ‌ترین بسته‌ی سالم...")
                if t["mtu"] != "auto":
                    self.apply_mtu(tid, "auto")
                best, top = probe()
                if not best:
                    if t["mtu"] != "auto":
                        self.apply_mtu(tid, t["mtu"])
                    return self.set_op(tid, "mtu", "اندازه‌گیری جواب نداد؛ MTU تغییر نکرد", True, False)
                if best < top:
                    self.apply_mtu(tid, str(best))
                    text = f"MTU از {top} به {best} تغییر کرد"
                    self.store.event(t, "mtu", "info", text)
                else:
                    text = f"MTU فعلی ({top}) بهترین مقدار است"
                self.set_op(tid, "mtu", text, True, True)
            except Exception as e:
                self.set_op(tid, "mtu", str(e), True, False)
            finally:
                s["busy"] = None
        threading.Thread(target=go, daemon=True).start()

    def apply_mtu(self, tid, mtu):
        rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--mtu", mtu)
        if rc != 0:
            raise RuntimeError(last_error(msg))
        self.links.nudge(tid)
        t = get_tunnel(tid)
        for _ in range(20):
            if ping_stats(t["peer_tun"], count=1, iface=t["iface"])["avg"] is not None:
                return
            time.sleep(1)

    # --- quota, services, updates
    @staticmethod
    def month_start():
        n = time.localtime()
        return int(time.mktime((n.tm_year, n.tm_mon, 1, 0, 0, 0, 0, 0, -1)))

    def check_quota(self, t):
        cfg, month = self.settings.tunnel(t["id"]), time.strftime("%Y%m")
        u = self.store.usage(t["id"], self.month_start())
        self.st(t["id"])["month"] = u
        if cfg.get("quota_paused") and (cfg["quota_paused"] != month or not cfg["quota_gb"]):
            self.settings.set_tunnel(t["id"], quota_paused=None)
            if not t["enabled"]:
                self.panel.cli("tunnel-enable", str(t["id"]), "yes")
                self.store.event(t, "quota", "ok", "تانل دوباره فعال شد", "ماه جدید شروع شد یا سقف ترافیک برداشته شد.")
            return
        if not cfg["quota_gb"]:
            return
        pct = 100.0 * (u["rx"] + u["tx"]) / (cfg["quota_gb"] * 1e9)
        level = 100 if pct >= 100 else 80 if pct >= 80 else 0
        told = cfg.get("quota_told") or ["", 0]
        if level and (told[0] != month or told[1] < level):
            self.settings.set_tunnel(t["id"], quota_told=[month, level])
            title = f"{level}٪ سقف ترافیک ماهانه مصرف شد"
            self.store.event(t, "quota", "bad" if level == 100 else "warn", title, f"سقف: {cfg['quota_gb']:g} GB")
            self.alerts.add("quota", f"تانل «{t['name']}»: {title}", f"سقف: {cfg['quota_gb']:g} GB", t, key=level)
        if level == 100 and cfg["quota_action"] == "pause" and t["enabled"]:
            self.settings.set_tunnel(t["id"], quota_paused=month)
            self.panel.cli("tunnel-enable", str(t["id"]), "no")
            self.store.event(t, "quota", "bad", "تانل به خاطر پر شدن سقف ترافیک متوقف شد", "اول ماه بعد خودکار فعال می‌شود.")

    def services(self, t):
        """State of the services behind the forwarded ports on the Foreign server."""
        if load_global()["role"] == "foreign":
            listen = self.listen_here
        else:
            listen = (self.links.report(t["id"]) or {}).get("listen") if self.links.fresh(t["id"]) else None
        if not listen:
            return None
        tcp, udp = set(listen.get("tcp") or []), set(listen.get("udp") or [])
        return [{"iran": a, "foreign": b, "up": b in tcp or b in udp} for a, b in port_targets(t["ports"])[:40]]

    listen_here = None

    def close_service(self, old, why):
        if old.get("eid"):
            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), old["eid"])
            self.store.note_incident(old.pop("eid"), recovery=why)

    def check_services(self, t):
        test = self.panel.tests.get(t["id"])
        if test and time.time() - test["started"] < 120:
            return  # the live test opens unused ports for a moment
        sv = self.services(t)
        mem = self.st(t["id"])["svc"]
        for x in sv or []:
            old = mem.setdefault(x["foreign"], {"up": x["up"], "bad": 0})
            old["bad"] = 0 if x["up"] else old["bad"] + 1
            if old["up"] and old["bad"] >= 4:
                old["up"] = False
                old["eid"] = self.store.event(t, "service", "warn", f"سرویس پورت {x['foreign']} روی سرور خارج بالا نیست", "تانل را جدا بررسی کنید؛ خود برنامه (مثلاً xray) گوش نمی‌دهد.", open_=True)
                self.store.note_incident(old["eid"], port=x["foreign"], type=t["type"], peer=t["peer"], via=t.get("via") or "",
                                         here=load_global()["role"], code="service", sure="yes",
                                         facts=[f"چند بررسی پشت سر هم: هیچ برنامه‌ای روی پورت {x['foreign']} سرور خارج گوش نمی‌داد"])
                self.alerts.add("service", f"تانل «{t['name']}»: سرویس پورت {x['foreign']} روی سرور خارج متوقف شده است", "", t, key=x["foreign"])
            elif not old["up"] and x["up"]:
                old["up"] = True
                self.store.event(t, "service", "ok", f"سرویس پورت {x['foreign']} دوباره بالا آمد")
                self.close_service(old, "برنامه دوباره روی این پورت گوش می‌دهد")
        if sv is not None:
            for port in [p for p in mem if p not in {x["foreign"] for x in sv}]:
                self.close_service(mem.pop(port), "این پورت از تنظیمات تانل حذف شد")

    def check_update(self):
        self.latest["checked"] = time.time()
        try:
            with urllib.request.urlopen(f"{UPDATE_URL}?c={int(time.time())}", timeout=20) as r:
                m = re.search(rb'^VERSION="(\d+\.\d+\.\d+)"', r.read(8192), re.M)
            if m:
                self.latest["version"] = m.group(1).decode()
            return True
        except (OSError, ValueError):
            return False

    # --- notifications
    def telegram(self, text, wait=False):
        cfg = self.settings.get()["telegram"]
        if not cfg.get("token") or not cfg.get("chat") or not (cfg.get("enabled") or wait):
            return False
        text = f"{text}\n\n— {cfg.get('label') or socket.gethostname()}"
        try:
            if telegram_send(cfg["token"], cfg["chat"], text):
                return True
        except ValueError:
            raise
        except OSError:
            pass
        # Telegram is usually blocked in Iran: let a Foreign node that is linked to the panel send it.
        if load_global()["role"] == "iran":
            for t in load_tunnels():
                if self.links.fresh(t["id"]):
                    try:
                        return bool(self.links.call(t["id"], "telegram", 25, token=cfg["token"], chat=cfg["chat"], text=text).get("sent"))
                    except RuntimeError as e:
                        if "Telegram:" in str(e):
                            raise ValueError(str(e)) from None
        return False

    # --- main loops
    def run(self):
        threading.Thread(target=self.alerts.loop, daemon=True).start()
        threading.Thread(target=self.slow_loop, daemon=True).start()
        while True:
            start = time.time()
            try:
                tunnels = load_tunnels()
                active = [t for t in tunnels if t["enabled"]]
                list(self.pool.map(self.safe_sample, active))
                for t in active:
                    s = self.st(t["id"])
                    if s["up"] is False and not s["busy"] and time.time() >= s["next_diag"]:
                        s["busy"] = "diag"
                        threading.Thread(target=self.handle_down, args=(t,), daemon=True).start()
                ids = {t["id"] for t in tunnels}
                for t in tunnels:
                    if not t["enabled"]:
                        s = self.st(t["id"])
                        s.update(up=None, last_rtt=None, diag=None, fails=0, oks=0, prev=None, since=None)
                        for old in s["svc"].values():
                            self.close_service(old, "تانل متوقف شد، نه اینکه دوباره وصل شده باشد")
                        s["svc"].clear()
                        eid = self.open_events.pop(t["id"], None)
                        if eid:
                            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
                            self.store.note_incident(eid, recovery="تانل متوقف شد، نه اینکه دوباره وصل شده باشد")
                for tid in [x for x in self.s if x not in ids]:
                    self.s.pop(tid)
            except Exception as e:  # keep sampling no matter what
                print("monitor:", repr(e), file=sys.stderr)
            time.sleep(max(0.5, PING_EVERY - (time.time() - start)))

    def safe_sample(self, t):
        try:
            self.sample(t)
        except Exception as e:
            print("sample:", repr(e), file=sys.stderr)

    def slow_loop(self):
        tick = 0
        while True:
            try:
                role = load_global()["role"]
                self.server_info = self.collect_server()
                self.conns = tunnel_connections([t for t in load_tunnels() if t["enabled"]])
                if self.local_types is None:
                    self.types_here()
                self.listen_here = listening_ports() if role == "foreign" else None
                now = int(time.time())
                for t in load_tunnels():
                    s = self.st(t["id"])
                    if tick % 2 == 0:
                        self.check_quota(t)
                        s["strip"] = self.store.strip(t["id"], now)
                        s["up24"] = self.store.uptime(t["id"], now - 86400)
                        s["up7"] = self.store.uptime(t["id"], now - 7 * 86400)
                    self.check_services(t)
                    if tick % 40 == 0:
                        s["base"] = self.store.usual_rtt(t["id"], now)
                    if tick % 40 == 4 and t["enabled"]:
                        self.pool.submit(self.check_mtu, t)
                    self.look_after(t)
                    if self.legacy(t) and s["up"]:
                        self.adopt(t)
                if tick % 60 == 0:
                    self.store.prune(now)
                self.alerts.check([t for t in load_tunnels() if t["enabled"]], self.server_info)
                self.panel.backups.tick()
                self.pool.submit(self.panel.web.tick, lambda title, text="": self.alerts.add("cert", title, text))
                if tick % 240 == 1 and subprocess.run(["openssl", "x509", "-in", self.panel.cert, "-noout", "-checkend", str(21 * 86400)], capture_output=True).returncode == 1:
                    self.alerts.add("cert", "گواهی پنل کمتر از ۲۱ روز دیگر منقضی می‌شود")
                v = self.latest["version"]
                if v and v != self.settings.get().get("told_version") and newer_version(v, HELPER_VERSION):
                    self.settings.update(lambda s: s.update(told_version=v))
                    self.alerts.add("update", f"نسخه‌ی {v} آماده است", "از تنظیمات پنل آپدیت کنید.")
                if now - self.latest["checked"] > 6 * 3600:
                    self.pool.submit(self.check_update)  # may hang on a filtered network
            except Exception as e:
                print("slow loop:", repr(e), file=sys.stderr)
            tick += 1
            time.sleep(15)

    def adopt(self, t):
        """A v4.1 Iran node that was upgraded to v5 gets the address of this panel, so it can open its own link."""
        try:
            r = agent_call(t, "status", timeout=5)
        except Exception:
            return
        self.st(t["id"])["legacy"] = {"hostname": r.get("hostname"), "version": r.get("version")}
        if int(str(r.get("version", "0")).split(".")[0] or 0) >= 5:
            g = load_global()
            agent_call(t, "set_ctrl", timeout=20, ctrl=f"{g['public_ip']}:{self.panel.port}:{self.panel.fp}")

    def collect_server(self):
        now = cpu_times()
        info = dict(system_info(), cpu=cpu_percent(self.cpu, now))
        self.cpu = now
        r = subprocess.run(["systemctl", "is-active", "sutaw-gre.service"], capture_output=True, text=True)
        info["service"] = r.stdout.strip() or "unknown"
        return info


# ------------------------------------------------------------------ scheduled, encrypted and remote backups
BACKUP_DIR = os.environ.get("SUTAW_BACKUPS", "/var/backups/sutaw-gre/auto")
BACKUP_DEFAULTS = {"auto": True, "hour": 4, "keep": 14, "passphrase": "", "s3": {}}
BACKUP_NAME = r"sutaw-\d{8}-\d{6}-(auto|manual|before-restore)(\.enc)?\.json"
KDF_ROUNDS = 600000


def openssl_crypt(data, passphrase, decrypt=False):
    # The passphrase goes through the environment: command lines are visible to other users, this is not.
    r = subprocess.run(["openssl", "enc", "-aes-256-cbc", "-pbkdf2", "-iter", str(KDF_ROUNDS), "-pass", "env:SUTAW_PASS"] + (["-d"] if decrypt else ["-salt"]),
                       input=data, capture_output=True, env=dict(os.environ, SUTAW_PASS=passphrase))
    if r.returncode:
        raise ValueError("رمز فایل پشتیبان درست نیست" if decrypt else "رمزنگاری پشتیبان انجام نشد")
    return r.stdout


def seal(obj, passphrase):
    """AES-256-CBC by openssl, then HMAC-SHA256 with a separately derived key, so a changed file is refused."""
    data, salt = openssl_crypt(json.dumps(obj, ensure_ascii=False).encode(), passphrase), os.urandom(16)
    key = hashlib.pbkdf2_hmac("sha256", passphrase.encode(), salt, KDF_ROUNDS)
    return {"app": "SUTAW-Gre", "encrypted": 1, "salt": salt.hex(), "mac": hmac.new(key, data, hashlib.sha256).hexdigest(), "data": base64.b64encode(data).decode()}


def unseal(obj, passphrase):
    if not isinstance(obj, dict) or not obj.get("encrypted"):
        return obj
    if not passphrase:
        raise ValueError("این فایل رمزدار است؛ رمز آن را وارد کنید")
    try:
        data = base64.b64decode(obj["data"], validate=True)
        key = hashlib.pbkdf2_hmac("sha256", passphrase.encode(), bytes.fromhex(obj["salt"]), KDF_ROUNDS)
        good = hmac.compare_digest(hmac.new(key, data, hashlib.sha256).hexdigest(), str(obj["mac"]))
    except (KeyError, ValueError, TypeError):
        raise ValueError("فایل پشتیبان خراب است") from None
    if not good:
        raise ValueError("رمز فایل پشتیبان درست نیست یا فایل تغییر کرده است")
    return json.loads(openssl_crypt(data, passphrase, decrypt=True))


def s3_sign(method, url, region, key, secret, payload, now, extra=None):
    """AWS Signature Version 4 headers for one request."""
    u = urllib.parse.urlsplit(url)
    stamp, day, sha = time.strftime("%Y%m%dT%H%M%SZ", now), time.strftime("%Y%m%d", now), hashlib.sha256(payload).hexdigest()
    head = dict({"host": u.netloc, "x-amz-content-sha256": sha, "x-amz-date": stamp}, **(extra or {}))
    names = ";".join(sorted(head))
    canon = "\n".join([method, u.path or "/", u.query, "".join(f"{k}:{head[k]}\n" for k in sorted(head)), names, sha])
    scope = f"{day}/{region}/s3/aws4_request"
    k = ("AWS4" + secret).encode()
    for part in (day, region, "s3", "aws4_request"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    sig = hmac.new(k, "\n".join(["AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(canon.encode()).hexdigest()]).encode(), hashlib.sha256).hexdigest()
    head["authorization"] = f"AWS4-HMAC-SHA256 Credential={key}/{scope},SignedHeaders={names},Signature={sig}"
    head.pop("host")
    return head


def s3_put(c, name, payload):
    url = f"{c['endpoint'].rstrip('/')}/{urllib.parse.quote(c['bucket'])}/{urllib.parse.quote((c.get('prefix') or '') + name)}"
    req = urllib.request.Request(url, payload, s3_sign("PUT", url, c.get("region") or "us-east-1", c["key"], c["secret"], payload, time.gmtime()), method="PUT")
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=60) as r:
            r.read(1000)
    except urllib.error.HTTPError as e:
        m = re.search(rb"<Code>([^<]+)</Code>", e.read(2000))
        raise ValueError(f"S3: {m.group(1).decode() if m else e.code}") from None


class Backups:
    def __init__(self, panel):
        self.panel, self.lock, self.last = panel, threading.Lock(), None

    def config(self):
        return dict(BACKUP_DEFAULTS, **self.panel.mon.settings.get().get("backups", {}))

    def show(self):
        c = self.config()
        s3 = c["s3"] or {}
        return {"auto": c["auto"], "hour": c["hour"], "keep": c["keep"], "encrypted": bool(c["passphrase"]), "last": self.last, "files": self.files(),
                "s3": dict({k: s3.get(k, "") for k in ("endpoint", "region", "bucket", "prefix", "key")}, enabled=bool(s3.get("enabled")), has_secret=bool(s3.get("secret")))}

    def save_config(self, b):
        old, s3 = self.config(), b.get("s3") if isinstance(b.get("s3"), dict) else {}
        hour, keep, pw = int(b.get("hour", 4)), int(b.get("keep", 14)), str(b.get("passphrase", ""))
        if not 0 <= hour <= 23 or not 1 <= keep <= 365:
            raise ValueError("ساعت یا تعداد نگه‌داری درست نیست")
        if pw and len(pw) < 12:
            raise ValueError("رمز پشتیبان حداقل ۱۲ حرف باشد")
        new = {k: str(s3.get(k, "")).strip() for k in ("endpoint", "region", "bucket", "prefix", "key")}
        new.update(enabled=bool(s3.get("enabled")), secret=str(s3.get("secret", "")).strip() or (old["s3"] or {}).get("secret", ""))
        if new["enabled"]:
            if not re.fullmatch(r"https?://[\w.-]+(:\d+)?/?", new["endpoint"]) or not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", new["bucket"]) \
                    or not re.fullmatch(r"[\w./-]{0,100}", new["prefix"]) or not re.fullmatch(r"[\w-]{0,40}", new["region"]) or not new["key"] or not new["secret"]:
                raise ValueError("تنظیمات S3 کامل یا درست نیست")
            if not (pw or (old["passphrase"] and not b.get("clear_passphrase"))):
                raise ValueError("برای فرستادن پشتیبان به بیرون از سرور، اول رمز پشتیبان را تعیین کنید")
        cfg = {"auto": bool(b.get("auto")), "hour": hour, "keep": keep, "passphrase": "" if b.get("clear_passphrase") else pw or old["passphrase"], "s3": new}
        self.panel.mon.settings.update(lambda s: s.update(backups=cfg))

    def files(self):
        try:
            names = [n for n in os.listdir(BACKUP_DIR) if re.fullmatch(BACKUP_NAME, n)]
        except OSError:
            return []
        out = []
        for n in sorted(names, reverse=True):
            st = os.stat(os.path.join(BACKUP_DIR, n))
            out.append({"name": n, "time": int(st.st_mtime), "size": st.st_size, "encrypted": ".enc." in n, "kind": re.fullmatch(BACKUP_NAME, n).group(1)})
        return out

    def read(self, name):
        if not re.fullmatch(BACKUP_NAME, name):
            raise ValueError("این پشتیبان پیدا نشد")
        try:
            with open(os.path.join(BACKUP_DIR, name), "rb") as f:
                return f.read()
        except OSError:
            raise ValueError("این پشتیبان پیدا نشد") from None

    def delete(self, name):
        self.read(name)
        os.unlink(os.path.join(BACKUP_DIR, name))

    def make(self, kind):
        """Write one backup, send it to S3 when that is on, and drop the oldest automatic ones."""
        with self.lock:
            c = self.config()
            obj = self.panel.backup()
            if c["passphrase"]:
                obj = seal(obj, c["passphrase"])
            raw = json.dumps(obj, ensure_ascii=False).encode()
            os.makedirs(BACKUP_DIR, mode=0o700, exist_ok=True)
            name = f"sutaw-{time.strftime('%Y%m%d-%H%M%S')}-{kind}{'.enc' if c['passphrase'] else ''}.json"
            write_json(os.path.join(BACKUP_DIR, name), obj)
            for f in [f for f in self.files() if f["kind"] == kind][c["keep"]:]:
                os.unlink(os.path.join(BACKUP_DIR, f["name"]))
            self.last = {"time": int(time.time()), "name": name, "ok": True, "remote": None, "error": ""}
            if c["s3"] and c["s3"].get("enabled"):
                try:
                    s3_put(c["s3"], name, raw)
                    self.last["remote"] = True
                except (OSError, ValueError) as e:
                    self.last.update(ok=False, remote=False, error=str(e)[:200])
            return self.last

    def tick(self):
        """Called every 15 seconds: one automatic backup a day, after the chosen hour."""
        c, n = self.config(), time.localtime()
        today = time.strftime("%Y%m%d", n)
        if not c["auto"] or n.tm_hour < c["hour"] or getattr(self, "day", "") == today or not load_tunnels():
            return
        self.day = today
        if any(f["kind"] == "auto" and f["name"].startswith(f"sutaw-{today}-") for f in self.files()):
            return
        try:
            r = self.make("auto")
            err = r["error"]
        except (OSError, ValueError) as e:
            err = str(e)[:200]
            self.last = {"time": int(time.time()), "name": None, "ok": False, "remote": None, "error": err}
        if err:
            self.panel.mon.store.event(None, "backup", "warn", "پشتیبان‌گیری خودکار کامل نشد", err)
            self.panel.mon.alerts.add("backup", "پشتیبان‌گیری خودکار کامل نشد", err)

    def preview(self, b):
        """What a restore would change, without changing anything."""
        check_backup(b)
        now = self.panel.backup()
        old, new, out = now["tunnels"], b["tunnels"], []
        for tid in sorted(set(old) | set(new), key=int):
            a, z = old.get(tid), new.get(tid)
            # Keys are compared but never shown.
            diff = [] if not a or not z else [{"key": k, "from": "" if k == "AGENT_TOKEN" else a.get(k, ""), "to": "" if k == "AGENT_TOKEN" else z.get(k, "")}
                                              for k in sorted(set(a) | set(z)) if a.get(k, "") != z.get(k, "")]
            src = z or a
            out.append({"id": int(tid), "name": src.get("NAME", ""), "peer": src.get("PEER_IP", ""), "change": "add" if not a else "remove" if not z else "edit" if diff else "same", "fields": diff})
        warn = []
        g = load_global()
        if b.get("public_ip") != g["public_ip"]:
            warn.append(f"این پشتیبان از سروری با آی‌پی {b.get('public_ip')} گرفته شده است؛ سرورهای مقابل باید دوباره وصل شوند.")
        if tuple(int(x) for x in re.findall(r"\d+", str(b.get("version", "0")))[:3]) > tuple(int(x) for x in re.findall(r"\d+", HELPER_VERSION)[:3]):
            warn.append(f"این پشتیبان از نسخه‌ی جدیدتر {b.get('version')} است؛ اول این سرور را آپدیت کنید.")
        keep = {g["ssh_port"], str(self.panel.port)}
        for z in new.values():
            for p, _ in port_targets(z.get("PORTS", "all") or "all"):
                if str(p) in keep:
                    warn.append(f"پورت {p} برای SSH یا پنل رزرو است و بازیابی رد می‌شود.")
        return {"tunnels": out, "warnings": warn, "created": b.get("created"), "version": b.get("version"), "settings": isinstance(b.get("settings"), dict)}


def check_backup(b):
    if b.get("app") != "SUTAW-Gre" or b.get("format") != 1 or not isinstance(b.get("tunnels"), dict):
        raise ValueError("این فایل پشتیبان SUTAW نیست")
    if b.get("role") != load_global()["role"]:
        raise ValueError("این پشتیبان برای سرور ایران است، نه خارج" if b.get("role") == "iran" else "این پشتیبان برای سرور خارج است، نه ایران")
    for tid, conf in b["tunnels"].items():
        if not re.fullmatch(r"[1-9][0-9]{0,2}", str(tid)) or not isinstance(conf, dict):
            raise ValueError("فایل پشتیبان خراب است")
        for k, v in conf.items():
            if not re.fullmatch(r"[A-Z_]{1,20}", str(k)) or re.search(r"['\x00-\x1f]", str(v)):
                raise ValueError("فایل پشتیبان خراب است")


# ------------------------------------------------------------------ trusted certificate of the panel (ACME, RFC 8555 and 8738)
# Nodes pin the self-signed certificate made at install time, so that one always stays. Browsers get the trusted one:
# they send ALPN or a server name in the TLS hello, and nodes send neither.
ACME_URL = os.environ.get("SUTAW_ACME", "https://acme-v02.api.letsencrypt.org/directory")
WEB_DIR = os.path.join(CONF_DIR, "web")


def openssl(*args, data=None):
    r = subprocess.run(["openssl", *args], input=data, capture_output=True, timeout=60)
    if r.returncode:
        raise ValueError("openssl: " + (r.stderr.decode(errors="replace").strip().splitlines() or ["failed"])[-1][:200])
    return r.stdout


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def is_ip(name):
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def write_private(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.replace(path + ".new", path)


def wants_trusted(hello):
    """True for a ClientHello with ALPN or a server name; None while it is incomplete."""
    if len(hello) < 5:
        return None
    if hello[0] != 22:
        return False
    if len(hello) < 5 + int.from_bytes(hello[3:5], "big"):
        return None
    try:
        p = 5 + 4 + 2 + 32
        p += 1 + hello[p]
        p += 2 + int.from_bytes(hello[p:p + 2], "big")
        p += 1 + hello[p]
        end = p + 2 + int.from_bytes(hello[p:p + 2], "big")
        p += 2
        while p + 4 <= min(end, len(hello)):
            kind, size = int.from_bytes(hello[p:p + 2], "big"), int.from_bytes(hello[p + 2:p + 4], "big")
            if kind in (0, 16):
                return True
            p += 4 + size
    except IndexError:
        pass
    return False


def peek_hello(sock, wait=5):
    end = time.time() + wait
    while time.time() < end:
        got = sock.recv(18000, socket.MSG_PEEK)
        r = wants_trusted(got) if got else False
        if r is not None:
            return r
        time.sleep(0.02)
    return False


def acme_http(method, url, body=None):
    """One request to the certificate authority: (status, headers, body). Also runs on a node for a panel that cannot reach it."""
    if url != ACME_URL and urllib.parse.urlsplit(url)[:2] != urllib.parse.urlsplit(ACME_URL)[:2]:
        raise ValueError("not an address of the certificate authority")
    req = urllib.request.Request(url, body, {"User-Agent": "sutaw-tunnel/" + HELPER_VERSION, **({"Content-Type": "application/jose+json"} if body else {})}, method=method)
    ctx = ssl.create_default_context(cafile=os.environ.get("SUTAW_ACME_CA"))
    try:
        r = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=ctx)).open(req, timeout=20)
    except urllib.error.HTTPError as e:
        r = e
    with r:
        return r.status, {k.lower(): v for k, v in r.headers.items() if k.lower() in ("replay-nonce", "location", "retry-after")}, r.read(200000)


class Acme:
    def __init__(self, send):
        self.send, self.nonce, self.kid = send, None, None
        self.key = os.path.join(WEB_DIR, "account.key")
        if not os.path.exists(self.key):
            write_private(self.key, openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"))
        pub = openssl("pkey", "-in", self.key, "-pubout", "-outform", "DER")[-64:]
        self.jwk = {"crv": "P-256", "kty": "EC", "x": b64u(pub[:32]), "y": b64u(pub[32:])}
        self.thumb = b64u(hashlib.sha256(json.dumps(self.jwk, sort_keys=True, separators=(",", ":")).encode()).digest())
        self.dir = json.loads(self.send("GET", ACME_URL)[2])

    def sign(self, data):
        der = openssl("dgst", "-sha256", "-sign", self.key, data=data)   # SEQUENCE of two INTEGERs
        n = 4 + der[3]
        return b"".join(int.from_bytes(x, "big").to_bytes(32, "big") for x in (der[4:n], der[n + 2:n + 2 + der[n + 1]]))

    def post(self, url, obj, raw=False):
        for attempt in range(6):
            if not self.nonce:
                self.nonce = self.send("HEAD", self.dir["newNonce"])[1]["replay-nonce"]
            head = {"alg": "ES256", "nonce": self.nonce, "url": url, **({"kid": self.kid} if self.kid else {"jwk": self.jwk})}
            p, b = b64u(json.dumps(head).encode()), b64u(json.dumps(obj).encode()) if obj is not None else ""
            code, h, data = self.send("POST", url, json.dumps({"protected": p, "payload": b, "signature": b64u(self.sign(f"{p}.{b}".encode()))}).encode())
            self.nonce = h.get("replay-nonce")
            if code < 400:
                return h, data if raw else json.loads(data or b"{}")
            try:
                err = json.loads(data)
            except ValueError:
                err = {}
            if err.get("type", "").endswith(":badNonce") and attempt < 5:
                continue
            raise ValueError("مرجع گواهی درخواست را رد کرد: " + str(err.get("detail") or code)[:300])

    def wait(self, url, until, secs=90):
        end = time.time() + secs
        while True:
            o = self.post(url, None)[1]
            if o.get("status") in until:
                return o
            if o.get("status") == "invalid":
                err = next((c["error"] for c in o.get("challenges", []) if c.get("error")), o.get("error") or {})
                raise ValueError("مرجع گواهی نتوانست از بیرون به این سرور برسد: " + str(err.get("detail") or "")[:300])
            if time.time() > end:
                raise ValueError("مرجع گواهی به‌موقع جواب نداد")
            time.sleep(2)

    def issue(self, name, method, step):
        """(chain, key) in PEM for one IP address or domain."""
        ip = is_ip(name)
        self.kid = self.post(self.dir["newAccount"], {"termsOfServiceAgreed": True})[0]["location"]
        profiles = self.dir.get("meta", {}).get("profiles") or {}
        if ip and "shortlived" not in profiles:
            raise ValueError("این مرجع برای آی‌پی گواهی نمی‌دهد")
        h, order = self.post(self.dir["newOrder"], {"identifiers": [{"type": "ip" if ip else "dns", "value": name}], **({"profile": "shortlived"} if ip else {})})
        url = h["location"]
        for a in order["authorizations"]:
            auth = self.post(a, None)[1]
            if auth["status"] == "valid":
                continue
            ch = next((c for c in auth["challenges"] if c["type"] == method), None)
            if not ch:
                raise ValueError("این مرجع روش بررسی لازم را ندارد")
            step("مرجع گواهی در حال بررسی این سرور از بیرون است")
            with Answer(method, name, ch["token"], ch["token"] + "." + self.thumb):
                self.post(ch["url"], {})
                self.wait(a, ("valid",))
        step("در حال گرفتن گواهی")
        with tempfile.TemporaryDirectory() as d:
            key = openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256")
            write_private(d + "/k", key)
            csr = openssl("req", "-new", "-key", d + "/k", "-subj", "/", "-addext", f"subjectAltName={'IP' if ip else 'DNS'}:{name}", "-outform", "DER")
        self.post(order["finalize"], {"csr": b64u(csr)})
        order = self.wait(url, ("valid",))
        return self.post(order["certificate"], None, raw=True)[1], key


class Answer:
    """Proves control of this server for as long as the block runs: a file on port 80 or a TLS answer on port 443."""

    def __init__(self, method, name, token, proof):
        self.port = 80 if method == "http-01" else 443
        ctx = None
        if method == "http-01":
            class H(BaseHTTPRequestHandler):
                timeout = 10

                def do_GET(self):
                    good = self.path == "/.well-known/acme-challenge/" + token
                    self.send_response(200 if good else 404)
                    self.end_headers()
                    self.wfile.write(proof.encode() if good else b"")

                def log_message(self, *a):
                    pass
        else:
            class H(BaseHTTPRequestHandler):
                timeout = 10

                def handle(self):
                    pass
            with tempfile.TemporaryDirectory() as d:
                openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "2", "-subj", "/CN=acme", "-keyout", d + "/k", "-out", d + "/c",
                        "-addext", f"subjectAltName={'IP' if is_ip(name) else 'DNS'}:{name}", "-addext", "1.3.6.1.5.5.7.1.31=critical,DER:0420" + hashlib.sha256(proof.encode()).hexdigest())
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.load_cert_chain(d + "/c", d + "/k")
                ctx.set_alpn_protocols(["acme-tls/1"])

        class S(ThreadingHTTPServer):
            daemon_threads = True

            def finish_request(self, request, addr):
                request.settimeout(10)
                try:
                    H(ctx.wrap_socket(request, server_side=True) if ctx else request, addr, self)
                except OSError:
                    pass
        self.srv = S(("0.0.0.0", self.port), H)

    def __enter__(self):
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def __exit__(self, *a):
        self.srv.shutdown()
        self.srv.server_close()


def port_free(port):
    """Nothing listens on the port and no tunnel forwards it."""
    if load_global()["role"] == "iran":
        for t in load_tunnels():
            if t["enabled"] and (t["ports"] == "all" or any(int(x.split(":")[0].split("-")[0]) <= port <= int(x.split(":")[0].split("-")[-1]) for x in t["ports"].split())):
                return False
    try:
        with socket.socket() as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", port))
        return True
    except OSError:
        return False


class WebCert:
    def __init__(self, relay=None):
        self.relay, self.job, self.ctx, self.stamp, self.lock = relay, None, None, None, threading.Lock()
        self.crt, self.key, self.conf = (os.path.join(WEB_DIR, x) for x in ("cert.pem", "key.pem", "web.json"))

    def state(self):
        try:
            with open(self.conf) as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def save(self, **kw):
        write_private(self.conf, json.dumps(dict(self.state(), **kw)).encode())

    def context(self):
        """TLS context with the trusted certificate, or None when there is none or it has expired."""
        try:
            stamp = os.stat(self.crt).st_mtime_ns
        except OSError:
            self.ctx = None
            return None
        with self.lock:
            if stamp != self.stamp:
                self.stamp, self.ctx = stamp, None
                try:
                    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                    c.minimum_version = ssl.TLSVersion.TLSv1_2
                    c.load_cert_chain(self.crt, self.key)
                    c.set_alpn_protocols(["http/1.1"])
                    self.ctx, self.ends = c, self.dates()[1]
                except (OSError, ValueError) as e:
                    print("trusted certificate not usable:", e, flush=True)
            return self.ctx if self.ctx and self.ends > time.time() else None

    def dates(self, path=None):
        out = openssl("x509", "-in", path or self.crt, "-noout", "-dates").decode()
        return [int(ssl.cert_time_to_seconds(x.partition("=")[2].strip())) for x in out.splitlines()[:2]]

    def brief(self):
        """For the dashboard: whether browsers get a trusted certificate, and why not."""
        s, j = self.state(), self.job
        return {"active": bool(self.context()), "busy": bool(j and j["state"] == "running"), "auto": s.get("auto") is not False, "error": s.get("error")}

    def show(self):
        s, j = self.state(), self.job
        out = {"active": bool(self.context()), "name": s.get("name"), "kind": s.get("kind"), "error": s.get("error"), "job": dict(j) if j else None, "ip": load_global()["public_ip"],
               "auto": s.get("auto") is not False}
        if out["active"]:
            out["ends"] = self.ends
        return out

    def send(self, method, url, body=None):
        try:
            return acme_http(method, url, body)
        except OSError as e:
            r = self.relay and self.relay(method, url, body)
            if r:
                return r
            raise ValueError(f"این سرور به مرجع گواهی (Let's Encrypt) نمی‌رسد: {e}") from None

    def issue(self, name):
        """Get a certificate now; raises ValueError with a reason the user can act on."""
        name = (name or "").strip().lower().rstrip(".") or load_global()["public_ip"]
        if is_ip(name):
            if name != load_global()["public_ip"] or not (ipaddress.ip_address(name).is_global or os.environ.get("SUTAW_LAB")):
                raise ValueError("گواهی آی‌پی فقط برای آی‌پی عمومی همین سرور گرفته می‌شود")
        elif not re.fullmatch(r"(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}", name):
            raise ValueError("نام دامنه درست نیست")
        method = "http-01" if port_free(80) else "tls-alpn-01" if port_free(443) else None
        if not method:
            raise ValueError("برای گرفتن گواهی، پورت 80 یا 443 این سرور باید چند ثانیه آزاد باشد. الان هر دو دست تانل یا برنامه‌ی دیگری است")
        step = lambda text: self.job is not None and self.job.update(step=text)  # noqa: E731
        try:
            step("در حال تماس با Let's Encrypt")
            chain, key = Acme(self.send).issue(name, method, step)
            self.install(chain, key, name, "acme")
        except (KeyError, IndexError, json.JSONDecodeError) as e:
            raise ValueError(f"جواب مرجع گواهی قابل فهم نبود: {e!r}") from None
        except OSError as e:
            raise ValueError(str(e)) from None

    def install(self, chain, key, name, kind):
        with tempfile.TemporaryDirectory() as d:
            write_private(d + "/c", chain)
            write_private(d + "/k", key)
            try:
                ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(d + "/c", d + "/k", password=lambda: "")
            except (OSError, ValueError):
                raise ValueError("گواهی و کلید خوانا نیستند یا به هم نمی‌خورند") from None
            if self.dates(d + "/c")[1] < time.time():
                raise ValueError("این گواهی منقضی شده است")
        # Key first: a reader that sees the new certificate must find its key.
        write_private(self.key, key)
        write_private(self.crt, chain)
        write_private(os.path.join(WEB_DIR, "name"), name.encode())
        self.save(name=name, kind=kind, error=None, tried=int(time.time()), tries=0, auto=True)
        if kind == "custom":
            self.job = None

    def claim(self):
        """Mark that a certificate is being fetched; False when one already is."""
        with self.lock:
            if self.job and self.job["state"] == "running":
                return False
            self.job = {"state": "running", "step": "", "error": None}
            return True

    def run(self, name):
        try:
            self.issue(name)
            self.job.update(state="done")
        except Exception as e:
            self.job.update(state="done", error=str(e))
            self.save(error=str(e))
        return self.job["error"]

    def start(self, name):
        if not self.claim():
            raise ValueError("گرفتن گواهی در حال انجام است")
        threading.Thread(target=self.run, args=(name,), daemon=True).start()

    def remove(self):
        for f in (self.crt, self.key, self.conf, os.path.join(WEB_DIR, "name")):
            try:
                os.unlink(f)
            except OSError:
                pass
        self.save(auto=False)    # removed on purpose: do not fetch another one by itself
        self.job = None

    def automatic(self, s, alert):
        """The panel gets a certificate for its own address without being asked, until the user removes it."""
        ip = load_global()["public_ip"]
        if s.get("auto") is False or not is_ip(ip) or not (ipaddress.ip_address(ip).is_global or os.environ.get("SUTAW_LAB")):
            return
        # At once the first time, then after 1, 2, 4, 8 and every 12 hours: the authority limits failed tries.
        n = s.get("tries", 0)
        if n and time.time() - s.get("tried", 0) < min(3600 * 2 ** (n - 1), 12 * 3600):
            return
        if not self.claim():
            return
        self.save(tried=int(time.time()), tries=n + 1)
        error = self.run(ip)
        if error and not n:
            alert("گواهی معتبر پنل گرفته نشد", error)

    def tick(self, alert):
        """Get the first certificate, and renew when a third of the lifetime is left; a failed try is repeated after 4 hours."""
        s = self.state()
        if not s.get("name"):
            return self.automatic(s, alert)
        a, b = self.dates()
        left = b - time.time()
        if s["kind"] != "acme":
            if left < 14 * 86400:
                alert(f"گواهی {s['name']} {'منقضی شده است' if left < 0 else 'کمتر از ۱۴ روز دیگر منقضی می‌شود'}")
        elif left < (b - a) / 3 and time.time() - s.get("tried", 0) > 4 * 3600 and not (self.job and self.job["state"] == "running"):
            self.save(tried=int(time.time()))
            try:
                self.issue(s["name"])
            except ValueError as e:
                self.save(error=str(e))
                alert(f"تمدید گواهی {s['name']} نشد", str(e))


# ------------------------------------------------------------------ REST API v1 (same handlers as the panel, under /api/v1/)
TOKEN_RATE = 120    # requests per minute and token
ERROR_CODES = {400: "bad_request", 401: "unauthorized", 403: "forbidden", 404: "not_found", 409: "conflict", 429: "rate_limited", 500: "internal", 504: "timeout"}


def page(items, query, sortable):
    """{items, total, limit, offset} with ?limit, ?offset and ?sort=field or -field."""
    try:
        limit, offset = int(query.get("limit", 50)), int(query.get("offset", 0))
    except ValueError:
        raise ValueError("limit and offset must be numbers") from None
    if not 1 <= limit <= 200 or offset < 0:
        raise ValueError("limit must be 1-200 and offset 0 or more")
    key = query.get("sort")
    if key:
        if key.lstrip("-") not in sortable:
            raise ValueError("sort must be one of: " + ", ".join(sortable))
        k = key.lstrip("-")
        some = sorted((x for x in items if x.get(k) is not None), key=lambda x: x[k], reverse=key[0] == "-")
        items = some + [x for x in items if x.get(k) is None]
    return {"items": items[offset:offset + limit], "total": len(items), "limit": limit, "offset": offset}


def prometheus(tunnels, sv):
    out = []

    def metric(name, kind, text, rows):
        rows = [(lab, v) for lab, v in rows if v is not None]
        if rows:
            out.extend([f"# HELP sutaw_{name} {text}", f"# TYPE sutaw_{name} {kind}"])
            out.extend(f"sutaw_{name}{{{','.join(chr(44).join([f'{k}={json.dumps(str(x), ensure_ascii=False)}']) for k, x in lab.items())}}} {v}" if lab else f"sutaw_{name} {v}" for lab, v in rows)
    lab = {t["id"]: {"id": t["id"], "tunnel": t["name"], "type": t["type"]} for t in tunnels}

    def per(fn):
        return [(lab[t["id"]], fn(t)) for t in tunnels]
    metric("tunnel_up", "gauge", "1 when the tunnel answers", per(lambda t: None if t["status"] in ("disabled", "checking") else int(t["status"] == "online")))
    metric("tunnel_health_score", "gauge", "Health score 0-100", per(lambda t: t["health"]["score"]))
    metric("tunnel_rtt_ms", "gauge", "Last ping time through the tunnel", per(lambda t: t["rtt"]))
    metric("tunnel_loss_percent", "gauge", "Lost pings in the last minute", per(lambda t: t["loss"]))
    metric("tunnel_receive_bytes_total", "counter", "Bytes received on the tunnel interface", per(lambda t: t["rx"]))
    metric("tunnel_transmit_bytes_total", "counter", "Bytes sent on the tunnel interface", per(lambda t: t["tx"]))
    metric("tunnel_connections", "gauge", "Tracked connections through the tunnel", per(lambda t: t["conns"]))
    metric("node_connected", "gauge", "1 when the other server reports to this panel", per(lambda t: int(t["link"]["up"])))
    metric("server_cpu_percent", "gauge", "CPU use of the panel server", [({}, sv.get("cpu"))])
    metric("server_memory_used_bytes", "gauge", "Memory in use", [({}, sv.get("mem_used"))])
    metric("server_memory_total_bytes", "gauge", "Memory installed", [({}, sv.get("mem_total"))])
    metric("server_conntrack_entries", "gauge", "Tracked connections on the server", [({}, sv.get("conntrack"))])
    metric("info", "gauge", "Installed version", [({"version": HELPER_VERSION, "role": sv["role"]}, 1)])
    return "\n".join(out) + "\n"


# (method, path, summary, {body field: (type, text)})
API_DOC = (
    ("GET", "health", "Short status for uptime checks", None), ("GET", "server", "The panel server", None), ("GET", "nodes", "Servers on the other side", None),
    ("GET", "protocols", "Tunnel types", None), ("GET", "metrics", "Prometheus metrics (text)", None),
    ("GET", "tunnels", "Tunnels. Filters: status, type, q", None), ("GET", "tunnels/{id}", "One tunnel", None),
    ("POST", "tunnels", "Add a tunnel (Iran panel). Returns the command to run on the other server", {"peer": ("string", "IPv4 of the other server"), "ports": ("string", "for example: 2050 2080:443"), "name": ("string", ""), "type": ("string", "tunnel type id")}),
    ("POST", "invites", "One-time join command for a new server", {"ports": ("string", ""), "name": ("string", ""), "type": ("string", "")}),
    ("DELETE", "tunnels/{id}", "Delete a tunnel on both servers", None), ("POST", "tunnels/{id}/enable", "Start or stop a tunnel", {"on": ("boolean", "")}),
    ("POST", "tunnels/{id}/heal", "Forget earlier automatic attempts on a tunnel and try again now", None),
    ("POST", "tunnels/{id}/ports", "Replace the forwarded ports", {"ports": ("string", "")}),
    ("POST", "tunnels/{id}/type", "Change the tunnel type on both servers", {"type": ("string", ""), "port": ("string", "tunnel port, empty for the default"), "dial": ("string", "iran or foreign"), "domain": ("string", "DNS type only: delegated domain, empty for direct")}),
    ("POST", "tunnels/{id}/test", "Start the full test; read the result with GET", None), ("GET", "tunnels/{id}/test", "State and result of the last test", None),
    ("POST", "tunnels/{id}/tune", "Change Backhaul settings on both servers", {"tune": ("string", "for example: profile=speed,pool=32; empty for the defaults")}),
    ("POST", "tunnels/{id}/via", "Route a tunnel through relay servers; preview returns the command for each relay", {"hops": ("array", "relay IPv4s from this server outwards, empty for direct"), "preview": ("boolean", "")}),
    ("POST", "tunnels/{id}/share", "Share the ports of a tunnel with other tunnels (load balancing or standby)", {"members": ("array", "{id, weight} of each tunnel taking part"), "mode": ("string", "rr, source or standby")}),
    ("POST", "tunnels/{id}/acl", "Restrict who may use the forwarded ports (new connections only); preview returns the firewall rules", {"allow": ("array", "IPv4 addresses or ranges; empty for everyone"), "block": ("array", "IPv4 addresses or ranges"), "preview": ("boolean", "")}),
    ("POST", "nettool", "Ping, TCP, DNS, traceroute or MTU test from this server or from the other end of a tunnel", {"tool": ("string", "ping, tcp, dns, trace or mtu"), "host": ("string", "IP or host name"), "port": ("integer", "for tcp"), "tunnel": ("integer", "run on the other server of this tunnel")}),
    ("GET", "tunnels/{id}/config", "The Backhaul or REALITY config this server runs, secrets hidden", None),
    ("GET", "cores", "The programs tunnel types run on: version, integrity, memory, tunnels using them", None),
    ("POST", "cores", "Install or remove a core on this server", {"action": ("string", "install or remove"), "core": ("string", "gost, backhaul, backpack, xray, udp2raw, frp, rathole, hysteria, wireguard, openvpn or iodine")}),
    ("POST", "tunnels/{id}/benchmark", "Compare tunnel types on the real path", {"types": ("array", "tunnel type ids"), "secs": ("integer", "1-10")}),
    ("GET", "tunnels/{id}/benchmark", "Running and past comparisons", None), ("GET", "tunnels/{id}/history", "Traffic and latency. range: 24h, 7d, 30d", None),
    ("GET", "events", "Events. Filters: kind, level, tunnel", None),
    ("GET", "incidents", "Outages and faults with what was measured and done", None), ("GET", "incidents/{id}", "One incident with the recorded minutes around it", None),
    ("GET", "alerts", "Alert rules and channels, without secrets", None), ("GET", "backups", "Backups on this server (owner)", None), ("POST", "backups", "Make a backup now (owner)", None),
)


def openapi(base):
    paths = {}
    for method, path, text, fields in API_DOC:
        op = {"summary": text, "description": f"Needs role: {needed_role(method, '/api/' + path.replace('{id}', '1'))}", "responses": {"200": {"description": "OK"}, "default": {
            "description": "Error", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}}}}
        params = [{"name": "id", "in": "path", "required": True, "schema": {"type": "integer"}}] if "{id}" in path else []
        if method == "GET" and path in ("tunnels", "nodes", "events"):
            params += [{"name": n, "in": "query", "schema": {"type": "string" if n == "sort" else "integer"}} for n in ("limit", "offset", "sort")]
        if method == "POST":
            params.append({"name": "Idempotency-Key", "in": "header", "schema": {"type": "string"}})
        if params:
            op["parameters"] = params
        if fields:
            op["requestBody"] = {"content": {"application/json": {"schema": {"type": "object", "properties": {
                k: dict({"type": v[0]}, **({"items": {"type": "string"}} if v[0] == "array" else {}), **({"description": v[1]} if v[1] else {})) for k, v in fields.items()}}}}}
        paths.setdefault("/" + path, {})[method.lower()] = op
    return {"openapi": "3.0.3", "info": {"title": "SUTAW Tunnel API", "version": "1"}, "servers": [{"url": base + "api/v1"}], "security": [{"token": []}], "paths": paths,
            "components": {"securitySchemes": {"token": {"type": "http", "scheme": "bearer"}}, "schemas": {"Error": {"type": "object", "properties": {
                "error": {"type": "object", "properties": {"code": {"type": "string"}, "message": {"type": "string"}}}}}}}}


# ------------------------------------------------------------------ network tools (no shell, checked arguments only)
HOSTNAME_RE = re.compile(r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*")
NETTOOLS = ("ping", "tcp", "dns", "trace", "mtu")
nettool_lock = threading.Lock()


def tool_host(value):
    """An IP address or a host name. Never something a program could read as an option."""
    value = str(value or "").strip()
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        if len(value) <= 253 and HOSTNAME_RE.fullmatch(value) and not value.replace(".", "").isdigit():
            return value
    raise ValueError("یک آی‌پی یا نام دامنه‌ی درست وارد کنید")


def ping_once(host, extra, wait=1):
    try:
        p = subprocess.run(["ping", "-n", "-c", "1", "-W", str(wait), *extra, host], capture_output=True, text=True, timeout=wait + 3,
                           env=dict(os.environ, LC_ALL="C"))
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 1, ""


def tool_ping(host, port):
    try:
        p = subprocess.run(["ping", "-n", "-c", "10", "-i", "0.25", "-W", "2", host], capture_output=True, text=True, timeout=20, env=dict(os.environ, LC_ALL="C"))
    except subprocess.TimeoutExpired:
        return False, ["پاسخی نرسید."], "در دسترس نیست"
    lines = [x for x in (p.stdout + p.stderr).splitlines() if x.strip()]
    m = re.search(r"(\d+)% packet loss", p.stdout)
    rtt = re.search(r"= [\d.]+/([\d.]+)/[\d.]+/([\d.]+) ms", p.stdout)
    loss = int(m.group(1)) if m else 100
    summary = f"{loss}٪ از بسته‌ها گم شد" + (f"، میانگین {rtt.group(1)} ms، نوسان {rtt.group(2)} ms" if rtt else "")
    return loss < 100, lines, summary


def tool_tcp(host, port):
    lines, times = [], []
    for i in range(1, 4):
        start = time.monotonic()
        try:
            socket.create_connection((host, port), timeout=4).close()
            times.append((time.monotonic() - start) * 1000)
            lines.append(f"{i}: connected in {times[-1]:.0f} ms")
        except OSError as e:
            lines.append(f"{i}: {e.strerror or type(e).__name__}")
    if times:
        return True, lines, f"پورت {port} باز است، {len(times)} از ۳ اتصال برقرار شد، میانگین {sum(times) / len(times):.0f} ms"
    return False, lines, f"به پورت {port} وصل نشد"


def tool_dns(host, port):
    start = time.monotonic()
    try:
        found = sorted({a[4][0] for a in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)})
    except OSError as e:
        return False, [str(e)], "نام پیدا نشد"
    return True, found, f"{len(found)} آدرس در {(time.monotonic() - start) * 1000:.0f} ms"


def tool_trace(host, port):
    """ICMP echo with a growing TTL. Routers that do not answer show as *."""
    lines, silent, end = [], 0, time.monotonic() + 22
    for ttl in range(1, 25):
        start = time.monotonic()
        code, out = ping_once(host, ["-t", str(ttl)])
        ms = (time.monotonic() - start) * 1000
        hop = re.search(r"From ([0-9a-fA-F.:]+?):? icmp_seq=\d+ Time", out) or re.search(r"bytes from ([0-9a-fA-F.:]+?):? icmp_seq", out)
        lines.append(f"{ttl:>2}  {hop.group(1)}  ~{ms:.0f} ms" if hop else f"{ttl:>2}  *")
        if code == 0:
            return True, lines, f"مقصد بعد از {ttl} گام جواب داد"
        silent = 0 if hop else silent + 1
        if silent >= 6 or time.monotonic() > end:
            break
    return False, lines, "مسیر تا مقصد کامل نشد (بعضی مسیریاب‌ها ICMP را جواب نمی‌دهند)"


def tool_mtu(host, port):
    """The largest packet that arrives whole, found by halving between two sizes."""
    v6 = ":" in host
    extra = 48 if v6 else 28
    fits = lambda size: ping_once(host, ["-M", "do", "-s", str(size - extra)], wait=2)[0] == 0
    low, high, lines = 576 if not v6 else 1280, 1500, []
    if not fits(low):
        return False, [f"{low}: no reply"], "حتی بسته‌ی کوچک جواب نداد؛ اول Ping را امتحان کنید"
    while low < high:
        mid = (low + high + 1) // 2
        ok = fits(mid)
        lines.append(f"{mid}: {'OK' if ok else 'no reply'}")
        low, high = (mid, high) if ok else (low, mid - 1)
    return True, lines, f"بزرگ‌ترین بسته‌ای که سالم می‌رسد: {low} بایت"


def run_nettool(tool, host, port=0):
    if tool not in NETTOOLS:
        raise ValueError("ابزار ناشناخته است")
    host = tool_host(host)
    if tool == "tcp" and not (isinstance(port, int) and 1 <= port <= 65535):
        raise ValueError("شماره‌ی پورت درست نیست")
    if not nettool_lock.acquire(blocking=False):
        raise ValueError("ابزار دیگری در حال اجراست؛ چند ثانیه بعد دوباره بزنید")
    try:
        passed, lines, summary = {"ping": tool_ping, "tcp": tool_tcp, "dns": tool_dns, "trace": tool_trace, "mtu": tool_mtu}[tool](host, port)
    finally:
        nettool_lock.release()
    return {"passed": passed, "lines": lines[-40:], "summary": summary}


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
        self.access = Access(self.user, self.hash)
        self.replies, self.calls = {}, {}  # answers by Idempotency-Key, and recent calls per API token
        self.lock = threading.Lock()
        self.cli_lock = threading.Lock()
        self.install_lock = threading.Lock()
        self.invite_lock = threading.Lock()  # one code must never register two servers
        self.tests = {}
        self.cert = os.path.join(CONF_DIR, "panel.crt")
        with open(self.cert) as f:
            self.fp = hashlib.sha256(ssl.PEM_cert_to_DER_cert(f.read())).hexdigest()
        self.mon = Monitor(self)
        self.backups = Backups(self)
        self.web = WebCert(self.acme_by_node)

    def acme_by_node(self, method, url, body):
        """The certificate authority is not reachable from here: let a linked Foreign node pass the (signed) request on."""
        for t in load_tunnels():
            if self.mon.links.fresh(t["id"]):
                try:
                    r = self.mon.links.call(t["id"], "acme", 30, method=method, url=url, body=body.decode() if body else None)
                    return r["code"], r["headers"], base64.b64decode(r["data"])
                except (RuntimeError, KeyError, ValueError):
                    continue
        return None

    # --- auth
    def rate_limited(self, ip):
        return self.access.limited(ip)

    def note_fail(self, ip):
        self.access.failed(ip)

    def login(self, ip, b):
        """(status, answer, account name)"""
        a, name = self.access, str(b.get("user", ""))[:64]
        if a.limited(ip) or a.limited("user:" + name, 20):
            return 429, {"ok": False, "error": "too many attempts, wait 5 minutes"}, None
        acc, why = a.check(name, str(b.get("password", ""))[:256]), "wrong username or password"
        if acc and acc.get("totp"):
            if not b.get("code"):
                return 403, {"ok": False, "error": "otp"}, None
            if not a.check_code(name, b["code"]):
                acc, why = None, "otp wrong"
        if acc:
            if not acc["hash"].startswith("scrypt$"):
                self.set_password(name, str(b["password"]))  # same password, stronger hash
            return 200, {"ok": True}, name
        a.failed(ip, "user:" + name)
        self.mon.store.add_audit(name, ip, "POST login", 403)
        if a.limited(ip):
            self.mon.alerts.add("login", "چند ورود ناموفق به پنل", f"از آی‌پی {ip} با نام کاربری «{name}»", key=ip)
        return 403, {"ok": False, "error": why}, None

    def set_password(self, name, pw, new_name=None):
        a, new = self.access, hash_password(pw)
        if name != a.owner:
            with a.lock:
                a.data["users"][name]["hash"] = new
                a.save()
            return
        cfg = parse_kv(PANEL_CONF)
        cfg.update(USER=new_name or name, HASH=new)
        tmp = PANEL_CONF + ".tmp"
        with a.lock:
            # Written first: if we stop half way, the next start only sees an unknown hash and asks for no second step.
            a.data["owner"]["for"] = digest(new)
            a.save()
            with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                f.writelines(f"{k}='{v}'\n" for k, v in cfg.items())
            os.replace(tmp, PANEL_CONF)
            self.user = a.owner = cfg["USER"]
            self.hash = a.owner_hash = new

    # --- CLI
    # Installing can take many minutes (downloads, apt), so it waits in a line of its own and never holds up a
    # failover or any other change. Commands that only read need no line; the script has its own locks for the rest.
    INSTALLS = ("type-install", "core-install", "carrier-install")
    READS = ("cores-json", "tunnel-config", "acl-preview")

    def cli_line(self, command):
        if command in self.INSTALLS:
            return self.install_lock
        return threading.Lock() if command in self.READS else self.cli_lock

    def cli(self, *args, timeout=240):
        with self.cli_line(args[0]):
            r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout,
                               env=dict(os.environ, TERM="dumb"))
        clean = re.sub(r"\x1b\[[0-9;]*m", "", (r.stdout + "\n" + r.stderr)).strip()
        if r.returncode and not clean:
            clean = f"[x] {args[0]} failed with exit code {r.returncode} and printed nothing"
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

    # --- state for the UI
    def state(self, role="owner"):
        admin = allows(role, "admin")
        g, mon = load_global(), self.mon
        out = []
        for t in load_tunnels():
            s = mon.st(t["id"])
            link, rep = mon.links.fresh(t["id"]), mon.links.report(t["id"]) or {}
            if not t["enabled"]:
                status = "disabled"
            elif s["busy"] == "switch":
                status = "switching"
            elif s["rx"] is None:
                status = "down"
            elif s["up"] is None:
                status = "checking"
            else:
                status = "online" if s["up"] else "no-reply"
            loss = s["loss"]
            cfg = mon.settings.tunnel(t["id"])
            legacy = s.get("legacy") or {}
            item = {k: v for k, v in t.items() if k not in ("agent_token", "ctrl")}
            item.update(
                status=status, since=s["since"], rtt=s["last_rtt"], rtt_hist=list(s["rtt"]), rx_hist=list(s["rx_rate"]), tx_hist=list(s["tx_rate"]),
                rx=s["rx"], tx=s["tx"], loss=(100.0 * sum(loss) / len(loss)) if loss else None, diag=s["diag"] if status in ("no-reply", "down") else None,
                op=s["op"] if s["op"] and (not s["op"]["done"] or time.time() - s["op"]["at"] < 90) else None,
                strip=s.get("strip") or [], up24=s.get("up24"), up7=s.get("up7"), month=s.get("month"), port=udp_port(t),
                iface_mtu=read_int(f"/sys/class/net/{t['iface']}/mtu"), services=mon.services(t),
                managed=mon.managed(t), node_of_other=bool(t["ctrl"]), hops=mon.hops(t), share_active=pool_active(t),
                join=self.join_command_for(t) if admin and g["role"] == "iran" and mon.managed(t) else None  # holds the tunnel key
               ,
                link={"up": link, "hostname": rep.get("hostname") or legacy.get("hostname"), "version": rep.get("version") or legacy.get("version"),
                      "types": rep.get("types"), "installable": rep.get("installable"), "sys": rep.get("sys"), "error": rep.get("error"), "legacy": not link and bool(legacy)},
                health=mon.health(t) if t["enabled"] else {"score": None, "parts": []}, conns=(mon.conns or {}).get(t["id"]) if mon.conns is not None else None,
                test=self.test_brief(t["id"]), busy=s["busy"], primary=cfg["primary"] or t["type"], backups=mon.candidates(t)[:6] if link else [],
                settings={k: cfg[k] for k in ("failover", "failback", "policy", "order", "degrade_loss", "max_switches", "quota_gb", "quota_action")},
                heal={"switches": cfg["max_switches"] - mon.allowance(t, "switches")[0], "until": int(s["next_failover"]) if s["up"] is False and s["next_failover"] > time.time() else 0}, quota_paused=bool(cfg.get("quota_paused")))
            out.append(item)
        inv = [{"token": k[:8], "name": v.get("name", ""), "ports": v.get("ports", "all"), "type": v.get("type", "gre"),
                "expires": v.get("expires"), "command": self.join_command(self.invite_code(k, v))}
               for k, v in sorted(self.load_invites().items() if admin else (), key=lambda kv: kv[1].get("created", 0))]
        tg = mon.settings.get()["telegram"]
        return {"server": dict(mon.server_info, public_ip=g["public_ip"], role=g["role"], ssh_port=g["ssh_port"], panel_port=self.port, cert=self.web.brief(),
                               user=self.user, latest=mon.latest["version"], types=mon.local_types, installable=mon.local_installable),
                "backhaul": BACKHAUL,
                "telegram": {"enabled": bool(tg.get("enabled")), "chat": tg.get("chat", "") if admin else "", "has_token": bool(tg.get("token")), "label": tg.get("label", "")},
                "tunnels": out, "invites": inv, "now": int(time.time())}

    @staticmethod
    def join_command(code):
        return f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh join {code}"

    def join_command_for(self, t):
        raw = "|".join(["k", load_global()["public_ip"], t["peer"], t["local_tun"], t["peer_tun"], t["ports"], t["mtu"], t["type"],
                        t["udp_port"] or "-", t["agent_token"] or "-", str(self.port), self.fp])
        return self.join_command("SGJ-" + b64e(raw))

    def relay_commands(self, t, hops):
        """One command per relay. Each knows only its neighbour towards Iran and towards the Foreign server."""
        chain = [load_global()["public_ip"]] + hops + [t["peer"]]
        default = udp_port(dict(t, udp_port=""))
        # The second port is the one protocol tests use next to the running tunnel.
        ports = f"{udp_port(t)},{default + 3000}"
        out = []
        for i, relay in enumerate(hops, 1):
            raw = "|".join(["v", chain[i - 1], chain[i + 1], ports, str(self.port), "yes" if t["type"] == "dns" else "no"])
            out.append({"server": relay, "command": f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh relay-add SGV-{b64e(raw)}"})
        return out

    # --- live test, always started and shown in the panel
    def start_test(self, t):
        tid, role = t["id"], load_global()["role"]
        cur = self.tests.get(tid)
        if cur and cur["state"] == "running" and time.time() - cur["started"] < 260:
            return cur
        job = self.tests[tid] = {"state": "running", "kind": "full", "steps": [], "started": time.time(), "result": None, "error": None}
        linked = self.mon.links.fresh(tid)

        def quick():
            job["kind"] = "quick"
            self.quick_test(t, job)

        def full_from_iran():
            code = start_test_server(tid)
            self.mon.links.call(tid, "test_run", 25, code=code)
            end = time.time() + 240
            while time.time() < end:
                rep = (self.mon.links.report(tid) or {}).get("test")
                if rep:
                    job["steps"] = rep.get("steps") or []
                    if rep.get("state") == "done" and rep.get("result"):
                        job["result"] = rep["result"]
                        return
                    if rep.get("state") == "error":
                        raise RuntimeError(rep.get("error") or "test failed")
                if not self.mon.links.fresh(tid):
                    raise RuntimeError("ارتباط سرور مقابل با پنل وسط تست قطع شد")
                time.sleep(0.5)
            raise RuntimeError("تست بیش از حد طول کشید")

        def full_from_foreign():
            code = self.mon.node_call(t, "test_start", 20)["code"]

            def update(steps, result, error):
                job["steps"] = list(steps)
                if result:
                    job["result"] = result
                if error:
                    raise RuntimeError(error)
            run_test_client(code, update)

        def run():
            try:
                if is_forward(t["type"]):
                    job["kind"] = "quick"
                    self.forward_test(t, job)
                elif role == "iran" and linked:
                    full_from_iran()
                elif role == "foreign" and self.mon.managed(t) and (linked or self.mon.st(tid)["up"]):
                    full_from_foreign()
                else:
                    quick()
                if job["result"] and job["result"].get("verdict") == "fail" and self.mon.st(tid)["up"] is not True and job["kind"] == "full":
                    job["diag"] = self.mon.diagnose(t)
                if job["result"]:
                    self.mon.store.add_test(tid, job["result"])
                job["state"] = "done"
            except Exception as e:  # report any failure in the UI
                job.update(state="error", error=str(e) or e.__class__.__name__)
        threading.Thread(target=run, daemon=True).start()
        return job

    def quick_test(self, t, job):
        """One-sided checks for a tunnel whose other end is not linked to the panel yet."""
        steps, metrics = job["steps"], {}

        def step(name, status, detail=""):
            steps.append({"name": name, "status": status, "detail": detail})
        mtu = read_int(f"/sys/class/net/{t['iface']}/mtu")
        step("Tunnel interface on this server", "ok" if mtu else "fail", f"{t['iface']} MTU {mtu}" if mtu else "interface is missing")
        pub = ping_stats(t["peer"], count=5)
        step("Other server (public IP)", "ok" if pub["avg"] is not None else "warn",
             f"avg {pub['avg']:.1f} ms  loss {pub['loss']:.0f}%" if pub["avg"] is not None else f"{t['peer']} does not answer ping")
        if mtu:
            p = ping_stats(t["peer_tun"], count=15, iface=t["iface"])
            metrics.update(ping_avg=p["avg"], ping_jitter=p["jitter"], ping_loss=p["loss"])
            if p["avg"] is None:
                step("Tunnel ping (ICMP)", "fail", "no reply through the tunnel")
            else:
                step("Tunnel ping (ICMP)", "ok" if p["loss"] <= 2 else "warn", f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")
                big = subprocess.run(["ping", "-4", "-n", "-I", t["iface"], "-M", "do", "-s", str(mtu - 28), "-c", "3", "-i", "0.3", "-W", "1", t["peer_tun"]],
                                     capture_output=True).returncode == 0
                metrics["path_mtu"] = mtu if big else None
                step("Path MTU", "ok" if big else "warn", f"{mtu} bytes (full size)" if big else f"packets of {mtu} bytes do not pass; use MTU tuning")
        bad = [x["status"] for x in steps]
        verdict = "fail" if "fail" in bad else "warn" if "warn" in bad else "ok"
        if verdict == "fail":
            job["diag"] = self.mon.diagnose(t)
        job["result"] = {"verdict": verdict, "checks": steps, "metrics": metrics, "time": int(time.time())}

    def forward_test(self, t, job):
        """A port-forwarding tunnel has no tunnel addresses: everything is measured through its own probe port."""
        steps, metrics = job["steps"], {}

        def step(name, status, detail=""):
            steps.append({"name": name, "status": status, "detail": detail})
        info = forward_info(t["iface"])
        step(PROTOCOLS[t["type"]]["name"] + " on this server", "ok" if info else "fail", "running" if info else "not running")
        pub = ping_stats(t["peer"], count=5)
        step("Other server (public IP)", "ok" if pub["avg"] is not None else "warn",
             f"avg {pub['avg']:.1f} ms  loss {pub['loss']:.0f}%" if pub["avg"] is not None else f"{t['peer']} does not answer ping")
        if info:
            p = ping_stats(None, count=15, iface=t["iface"])
            metrics.update(ping_avg=p["avg"], ping_jitter=p["jitter"], ping_loss=p["loss"])
            step("Round trip through the tunnel", "fail" if p["avg"] is None else "ok" if p["loss"] <= 2 else "warn",
                 "no answer through the tunnel" if p["avg"] is None else f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")
            if p["avg"] is not None and info[2] == "tcp":
                for key, kind, name in (("down", "D", "Download (Foreign to Iran)"), ("up", "V", "Upload (Iran to Foreign)")):
                    try:
                        bps = probe_speed("127.0.0.1", kind, 3, info[1])
                    except (OSError, ValueError):
                        bps = None
                    metrics[key] = bps
                    step(name, "ok" if bps else "warn", f"{bps / 1e6:.1f} Mb/s" if bps else "could not be measured")
        bad = [x["status"] for x in steps]
        verdict = "fail" if "fail" in bad else "warn" if "warn" in bad else "ok"
        if verdict == "fail":
            job["diag"] = self.mon.diagnose(t)
        job["result"] = {"verdict": verdict, "checks": steps, "metrics": metrics, "time": int(time.time())}

    def test_brief(self, tid):
        j = self.tests.get(tid)
        return j and {"state": j["state"], "verdict": (j["result"] or {}).get("verdict"), "at": int(j["started"])}

    def test_status(self, tid):
        j = self.tests.get(tid)
        if not j:
            return {"state": "none"}
        return dict(j, elapsed=int(time.time() - j["started"]))

    # --- backup
    def backup(self):
        g = load_global()
        return {"app": "SUTAW-Gre", "format": 1, "version": HELPER_VERSION, "created": int(time.time()), "role": g["role"], "public_ip": g["public_ip"],
                "tunnels": {str(t["id"]): parse_kv(os.path.join(TUN_DIR, f"{t['id']}.conf")) for t in load_tunnels()},
                "settings": {k: v for k, v in self.mon.settings.get().items() if k != "backups"}}  # not its own passphrase

    def restore(self, b):
        check_backup(b)
        self.backups.make("before-restore")
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, "tunnels"))
            for tid, conf in b["tunnels"].items():
                with open(os.path.join(d, "tunnels", f"{tid}.conf"), "w") as f:
                    f.writelines(f"{k}='{v}'\n" for k, v in conf.items())
            rc, _, msg = self.cli("restore-dir", d)
        if rc != 0:
            raise ValueError(last_error(msg))
        st = b.get("settings")
        if isinstance(st, dict) and isinstance(st.get("telegram", {}), dict) and isinstance(st.get("tunnels", {}), dict):
            new = {"telegram": st.get("telegram", {}), "tunnels": st.get("tunnels", {})}
            try:
                if isinstance(st.get("alerts"), dict):
                    new["alerts"] = clean_rules(st["alerts"])
                if isinstance(st.get("channels"), list):
                    new["channels"] = [clean_channel(c) for c in st["channels"][:20]]
            except (ValueError, TypeError, AttributeError):
                new.pop("channels", None)
            self.mon.settings.update(lambda s: s.update(new))
        self.mon.store.event(None, "restore", "info", "تنظیمات از فایل پشتیبان برگردانده شد", f"{len(b['tunnels'])} تانل")


def run_panel():
    panel = Panel()

    class Handler(BaseHTTPRequestHandler):
        server_version = "SUTAW"
        sys_version = ""
        timeout = 30
        raw = None

        def log_message(self, fmt, *args):
            pass

        who, v1, action, idem = None, False, None, None

        def send_json(self, code, obj, extra=None):
            if self.raw is None and 0 < int(self.headers.get("Content-Length") or 0) <= 65536:
                # Refused before the body was read: closing now would reset the connection and hide the answer.
                self.rfile.read(int(self.headers["Content-Length"]))
            if self.action and self.who:
                panel.mon.store.add_audit(self.who["name"], self.client_address[0], self.action, code)
                self.action = None
            if self.v1 and code >= 400:
                obj = {"error": {"code": ERROR_CODES.get(code, "error"), "message": str(obj.get("error") or "")}}
            if self.idem:
                with panel.lock:
                    panel.replies[self.idem] = (time.time(), code, json.loads(json.dumps(obj))) if code < 500 else None
                self.idem = None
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

        def send_static(self, name):
            ctype, data = ASSETS[name]
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "max-age=604800" if name.endswith(".woff2") else "no-cache")
            self.common_headers()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self, limit=65536):
            n = int(self.headers.get("Content-Length") or 0)
            if not 0 <= n <= limit:
                raise ValueError("too large")
            self.raw = raw = self.rfile.read(n) if n else b"{}"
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

        def authorize(self, method, r):
            """Session or API token, then the role this request needs. Sends the refusal itself."""
            ip, bearer = self.client_address[0], self.headers.get("Authorization") or ""
            if bearer.startswith("Bearer "):
                if panel.access.limited("token:" + ip, 30):
                    return self.send_json(429, {"ok": False, "error": "too many attempts"})
                who = panel.access.token(bearer[7:].strip())
                if not who:
                    panel.access.failed("token:" + ip)
                    return self.send_json(401, {"ok": False, "error": "invalid or expired token"})
                now = time.time()
                with panel.lock:
                    calls = panel.calls.setdefault(who["key"], deque())
                    while calls and now - calls[0] > 60:
                        calls.popleft()
                    calls.append(now)
                    if len(calls) > TOKEN_RATE:
                        calls.pop()
                        return self.send_json(429, {"ok": False, "error": f"more than {TOKEN_RATE} requests per minute"}, {"Retry-After": "10"})
            else:
                who = panel.access.session(self.session())
                if not who:
                    return self.send_json(401, {"ok": False, "error": "auth"})
                if method != "GET" and self.headers.get("X-SUTAW") != "1":
                    return self.send_json(403, {"ok": False, "error": "csrf"})
            self.who = who
            if method != "GET":
                self.action = f"{method} {r[5:]}"
            if who["via"] == "token" and re.match(r"/api/(me|account|users|tokens|logout)(/|$)", r):
                return self.send_json(403, {"ok": False, "error": "accounts cannot be managed with a token"})
            if not allows(who["role"], needed_role(method, r)):
                return self.send_json(403, {"ok": False, "error": "forbidden"})
            key = self.headers.get("Idempotency-Key", "")
            if method == "POST" and key:
                if not re.fullmatch(r"[\w-]{8,80}", key):
                    return self.send_json(400, {"ok": False, "error": "Idempotency-Key must be 8-80 letters, digits, - or _"})
                k, now = (who["name"], r, key), time.time()
                with panel.lock:
                    panel.replies = {a: b for a, b in panel.replies.items() if b and now - b[0] < 86400}
                    old = panel.replies.get(k)
                    if not old:
                        panel.replies[k] = (now, 409, {"ok": False, "error": "the first request with this key is still running"})
                if old:
                    return self.send_json(old[1], old[2], {"Idempotent-Replay": "true"})
                self.idem = k
            return True

        def route(self):
            self.who, self.v1, self.action, self.idem = None, False, None, None
            path = self.path.split("?", 1)[0]
            if not path.startswith(panel.base):
                return None
            r = "/" + path[len(panel.base):]
            if r.startswith("/api/v1/"):
                self.v1, r = True, "/api/" + r[8:]
            return r

        def do_GET(self):
            r = self.route()
            if r is None:
                if self.path.split("?")[0] == panel.base.rstrip("/"):
                    self.send_response(301)
                    self.send_header("Location", panel.base)
                    self.end_headers()
                    return
                return self.send_error(404)
            if r == "/" or r[1:] in ASSETS:
                return self.send_static(r[1:] or "index.html")
            if r == "/api/session":
                return self.send_json(200, {"ok": bool(panel.access.session(self.session()))})
            if not self.authorize("GET", r):
                return
            query = dict(urllib.parse.parse_qsl(self.path.partition("?")[2]))
            try:
                return self.get(r, query)
            except ValueError as e:
                return self.send_json(400, {"ok": False, "error": str(e)})

        def get(self, r, query):
            role, a = self.who["role"], panel.access
            if r == "/api/state":
                return self.send_json(200, panel.state(role))
            if r == "/api/me":
                acc = a.account(self.who["name"])
                return self.send_json(200, {"user": self.who["name"], "role": role, "totp": bool(acc.get("totp")), "codes_left": len(acc.get("codes", [])),
                                            "sessions": a.list_sessions(self.who["name"], role == "owner", self.session())})
            if r == "/api/users":
                return self.send_json(200, {"users": a.users()})
            if r == "/api/tokens":
                return self.send_json(200, {"tokens": a.tokens()})
            if r == "/api/cert":
                return self.send_json(200, panel.web.show())
            if r == "/api/audit":
                return self.send_json(200, {"audit": panel.mon.store.audit(300)})
            if r == "/api/alerts":
                al = panel.mon.alerts
                return self.send_json(200, {"rules": al.rules(), "kinds": [{"id": k, "level": v[0], "name": v[1]} for k, v in ALERTS.items()],
                                            "channels": [dict(show_channel(c), problem=al.bad.get(c["id"])) for c in al.channels()], "telegram_problem": al.bad.get("telegram")})
            if r == "/api/backups":
                return self.send_json(200, panel.backups.show())
            m = re.fullmatch(r"/api/backups/([\w.-]+)", r)
            if m:
                return self.send_bytes(panel.backups.read(m.group(1)), "application/json", {"Content-Disposition": f'attachment; filename="{m.group(1)}"'})
            if r in ("/api/tunnels", "/api/nodes", "/api/server", "/api/health", "/api/metrics", "/api/openapi.json") or re.fullmatch(r"/api/tunnels/\d+", r):
                return self.api_get(r, query)
            m = re.fullmatch(r"/api/tunnels/(\d+)/test", r)
            if m:
                return self.send_json(200, panel.test_status(int(m.group(1))))
            m = re.fullmatch(r"/api/(?:tunnels/(\d+)/)?history", r)
            if m:
                rng = query.get("range") if query.get("range") in ("24h", "7d", "30d") else "24h"
                tid = int(m.group(1)) if m.group(1) else None
                return self.send_json(200, dict(panel.mon.store.history(tid, rng), tests=panel.mon.store.tests(tid) if tid else []))
            m = re.fullmatch(r"/api/tunnels/(\d+)/benchmark", r)
            if m:
                tid = int(m.group(1))
                policy = query.get("policy") if query.get("policy") in POLICIES else panel.mon.settings.tunnel(tid)["policy"]
                job, past, latest = panel.mon.benches.get(tid), panel.mon.store.benches(tid), {r["type"]: r for r in panel.mon.store.measured(tid)}
                job = dict(job, results=[dict(x, t=job["at"]) for x in job["results"]], types=list(job["types"])) if job else None
                if job:
                    latest.update({r["type"]: r for r in job["results"]} if job["state"] == "running" else {})
                latest = [dict(r) for r in latest.values()]
                for results in [latest] + [run["results"] for run in past]:
                    rank(results, policy)
                return self.send_json(200, {"job": job, "latest": latest, "history": past, "policy": policy})
            if r == "/api/cores":
                rc, out, msg = panel.cli("cores-json")
                if rc != 0:
                    raise ValueError(last_error(msg))
                return self.send_json(200, {"cores": json.loads(out)})
            m = re.fullmatch(r"/api/tunnels/(\d+)/config", r)
            if m:
                rc, out, msg = panel.cli("tunnel-config", m.group(1))
                if rc != 0:
                    raise ValueError(last_error(msg))
                return self.send_json(200, {"config": out + "\n"})
            if r == "/api/protocols":
                return self.send_json(200, {"protocols": list(PROTOCOLS.values())})
            if r == "/api/events":
                ev = panel.mon.store.events(2000 if self.v1 else 300)
                if not self.v1:
                    return self.send_json(200, {"events": ev})
                ev = [e for e in ev if all(str(e[k]) == query[q] for q, k in (("kind", "kind"), ("level", "level"), ("tunnel", "tid")) if q in query)]
                return self.send_json(200, page(ev, query, ("id", "t", "name", "kind", "level")))
            if r == "/api/incidents":
                return self.send_json(200, {"incidents": panel.mon.store.incidents()})
            m = re.fullmatch(r"/api/incidents/(\d+)", r)
            if m:
                x = panel.mon.store.incident(int(m.group(1)))
                if not x:
                    return self.send_json(404, {"ok": False, "error": "not found"})
                around = panel.mon.store.around(x["tid"], x["t"], x["end"]) if x["tid"] is not None else None
                return self.send_json(200, {"incident": x, "around": around})
            if r == "/api/backup":
                return self.send_json(200, panel.backup(), {"Content-Disposition": f'attachment; filename="sutaw-backup-{time.strftime("%Y%m%d-%H%M")}.json"'})
            self.send_json(404, {"ok": False, "error": "not found"})

        def api_get(self, r, query):
            st = panel.state("viewer")
            sv = st["server"]
            slim = [{k: v for k, v in t.items() if k not in ("rtt_hist", "rx_hist", "tx_hist", "strip", "join", "op", "busy")} |
                    {"rx_rate": (t["rx_hist"] or [None])[-1], "tx_rate": (t["tx_hist"] or [None])[-1]} for t in st["tunnels"]]
            if r == "/api/health":
                down = [t["id"] for t in slim if t["status"] in ("down", "no-reply")]
                return self.send_json(200, {"status": "degraded" if down or sv.get("service") != "active" else "ok", "service": sv.get("service"), "tunnels_down": down, "version": HELPER_VERSION})
            if r == "/api/server":
                return self.send_json(200, sv)
            if r == "/api/nodes":
                nodes = [{"id": t["id"], "name": t["name"], "ip": t["peer"], "connected": t["link"]["up"], "version": t["link"]["version"], "system": t["link"]["sys"]} for t in slim]
                return self.send_json(200, page(nodes, query, ("id", "name", "ip", "version")))
            if r == "/api/metrics":
                return self.send_bytes(prometheus(slim, sv).encode(), "text/plain; version=0.0.4; charset=utf-8")
            if r == "/api/openapi.json":
                return self.send_json(200, openapi(panel.base))
            if r == "/api/tunnels":
                slim = [t for t in slim if all(t[k] == query[k] for k in ("status", "type") if k in query) and query.get("q", "").lower() in f"{t['name']} {t['peer']} {t['ports']}".lower()]
                return self.send_json(200, page(slim, query, ("id", "name", "status", "type", "rtt", "loss")))
            t = next((t for t in slim if t["id"] == int(r.rsplit("/", 1)[1])), None)
            return self.send_json(200, t) if t else self.send_json(404, {"ok": False, "error": "unknown tunnel"})

        def send_bytes(self, data, ctype, extra=None):
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.common_headers()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            ip = self.client_address[0]
            path = self.path.split("?", 1)[0]
            try:
                if path == "/api/redeem":
                    with panel.invite_lock:
                        return self.redeem(ip)
                if path == "/api/node/poll":
                    return self.node_poll()
                if path == "/api/redeem-node":
                    with panel.invite_lock:
                        return self.redeem_node(ip)
                r = self.route()
                if r is None:
                    return self.send_error(404)
                if r == "/api/login":
                    self.sent = self.body()
                    code, answer, name = panel.login(ip, self.sent)
                    if not name:
                        return self.send_json(code, answer)
                    remember = self.sent.get("remember") is True
                    tok = panel.access.new_session(name, ip, self.headers.get("User-Agent", ""), remember)
                    panel.mon.store.add_audit(name, ip, "POST login", 200)
                    # Without "remember me" the cookie goes away when the browser is closed.
                    age = f"; Max-Age={REMEMBER_DAYS * 86400}" if remember else ""
                    return self.send_json(200, answer, {"Set-Cookie": f"sutaw_s={tok}; Path={panel.base}; HttpOnly; Secure; SameSite=Strict{age}"})
                if not self.authorize("POST", r):
                    return
                if r == "/api/logout":
                    panel.access.logout(self.session())
                    return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s=; Path={panel.base}; Max-Age=0"})
                if r == "/api/restore":
                    b = self.body(2 << 20)
                    panel.restore(self.backup_of(b))
                    return self.send_json(200, {"ok": True})
                if r == "/api/backups/preview":
                    return self.send_json(200, panel.backups.preview(self.backup_of(self.body(2 << 20))))
                b = self.body()
                if self.manage(r, b, ip):
                    return
                ttype = b.get("type", "gre")
                if is_forward(ttype) and load_global()["role"] != "iran":
                    raise ValueError("تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
                if ttype not in TYPES:
                    raise ValueError("invalid tunnel type")
                if r == "/api/tunnels":
                    peer, ports, name = str(b.get("peer", "")).strip(), str(b.get("ports", "all")).strip() or "all", str(b.get("name", "")).strip()
                    if not valid_ip(peer):
                        return self.send_json(400, {"ok": False, "error": "invalid foreign IP"})
                    rc, out, msg = panel.cli("tunnel-add", "--peer", peer, "--ports", ports, "--name", name, "--type", ttype, "--code-only")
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
                    inv[tok] = {"ports": ports, "name": name, "type": ttype, "created": time.time(), "expires": time.time() + 86400}
                    panel.save_invites(inv)
                    return self.send_json(200, {"ok": True, "command": Panel.join_command(panel.invite_code(tok, inv[tok]))})
                m = re.fullmatch(r"/api/tunnels/(\d+)/(\w+)", r)
                if m:
                    t = get_tunnel(int(m.group(1)))
                    if not t:
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    return self.tunnel_action(t, m.group(2), b)
                if r == "/api/nettool":
                    port = b.get("port") or 0
                    if not isinstance(port, int):
                        raise ValueError("شماره‌ی پورت درست نیست")
                    if not b.get("tunnel"):
                        return self.send_json(200, dict(run_nettool(str(b.get("tool", "")), b.get("host"), port), ok=True))
                    t = get_tunnel(int(b["tunnel"]))
                    if not t:
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    tool_host(b.get("host"))
                    try:
                        res = panel.mon.node_call(t, "nettool", timeout=45, tool=str(b.get("tool", "")), host=str(b.get("host", "")).strip(), port=port)
                    except RuntimeError as e:
                        if str(e) == "unknown command":
                            raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
                        raise
                    return self.send_json(200, {"ok": True, "passed": bool(res.get("passed")), "summary": str(res.get("summary", ""))[:300], "lines": [str(x)[:300] for x in (res.get("lines") or [])[:40]]})
                if r == "/api/cores":
                    action, core = b.get("action"), b.get("core")
                    if action not in ("install", "remove") or core not in ("gost", "backhaul", "backpack", "xray", "udp2raw", "frp", "rathole", "hysteria", "wireguard", "openvpn", "iodine"):
                        raise ValueError("درخواست درست نیست")
                    rc, _, msg = panel.cli("core-" + action, core, timeout=900)
                    if rc != 0:
                        raise ValueError(last_error(msg))
                    panel.mon.local_types = None
                    panel.mon.types_here()
                    return self.send_json(200, {"ok": True})
                if r == "/api/telegram":
                    return self.save_telegram(b)
                if r == "/api/telegram/test":
                    if not panel.mon.telegram("✅ پیام آزمایشی پنل SUTAW-Gre", wait=True):
                        raise ValueError("پیام ارسال نشد. تلگرام از این سرور باز نیست و هیچ سرور خارجی هم به پنل وصل نیست.")
                    return self.send_json(200, {"ok": True})
                if r == "/api/update/check":
                    if not panel.mon.check_update():
                        raise ValueError("گیت‌هاب از این سرور در دسترس نیست")
                    return self.send_json(200, {"ok": True, "latest": panel.mon.latest["version"]})
                if r == "/api/update":
                    spawn_cli("update", "--yes")
                    return self.send_json(200, {"ok": True})
                if r == "/api/service/restart":
                    rc, _, msg = panel.cli("restart")
                    return self.send_json(200 if rc == 0 else 500, {"ok": rc == 0, "error": last_error(msg)})
                self.send_json(404, {"ok": False, "error": "not found"})
            except (ValueError, KeyError, RuntimeError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

        @staticmethod
        def backup_of(b):
            """A backup from an uploaded file ({file, passphrase} or the bare file) or one kept on this server ({name, passphrase})."""
            if b.get("app"):
                return b
            pw = str(b.get("passphrase", ""))
            if b.get("name"):
                obj = json.loads(panel.backups.read(str(b["name"])))
                return unseal(obj, pw or panel.backups.config()["passphrase"])
            obj = unseal(b.get("file"), pw)
            if not isinstance(obj, dict):
                raise ValueError("فایل پشتیبان خراب است")
            return obj

        def manage(self, r, b, ip):
            """Accounts, tokens, alerts and backups. True when the request was answered."""
            a, mon, me = panel.access, panel.mon, self.who["name"]

            def own_password():
                if a.limited(ip) or not a.check(me, str(b.get("current", ""))[:256]):
                    a.failed(ip)
                    raise ValueError("رمز فعلی درست نیست")
            out = {"ok": True}
            if r == "/api/account":
                own_password()
                user, new = str(b.get("user", "")).strip() or me, str(b.get("new", ""))
                if user != me and (me != a.owner or not re.fullmatch(r"[A-Za-z0-9_.@-]{3,32}", user) or a.account(user)):
                    raise ValueError("نام کاربری درست یا آزاد نیست")
                check_strength(new)
                panel.set_password(me, new, user)
                a.end_sessions(me)
                if me == a.owner or user == a.owner:
                    try:
                        os.unlink(os.path.join(STATE, "panel-first-password"))
                    except OSError:
                        pass
            elif r == "/api/me/totp/start":
                own_password()
                out.update(a.start_totp(me))
            elif r == "/api/me/totp/confirm":
                out["codes"] = a.finish_totp(me, b.get("code", ""))
                a.end_sessions(me, keep=self.session())
            elif r == "/api/me/totp/stop":
                own_password()
                a.stop_totp(me)
            elif r == "/api/users":
                a.add_user(str(b.get("name", "")).strip(), b.get("role"), str(b.get("password", "")))
            elif re.fullmatch(r"/api/users/[\w.@-]{3,32}", r):
                a.change_user(r.rsplit("/", 1)[1], b.get("role"), str(b.get("password") or "") or None, bool(b.get("reset_totp")))
            elif r == "/api/tokens":
                out["token"] = a.add_token(me, b.get("name", ""), b.get("role"), int(b.get("days") or 0))
            elif r == "/api/alerts":
                rules = clean_rules(b)
                mon.settings.update(lambda s: s.update(alerts=rules))
            elif r == "/api/alerts/channels" or re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}", r):
                cid = r.rsplit("/", 1)[1]
                old = next((c for c in mon.alerts.channels() if c["id"] == cid), None)
                if cid != "channels" and not old:
                    raise ValueError("این کانال پیدا نشد")
                ch = clean_channel(b, old)
                if not old and len(mon.alerts.channels()) >= 20:
                    raise ValueError("حداکثر ۲۰ کانال")
                mon.settings.update(lambda s: s.update(channels=[ch if c["id"] == ch["id"] else c for c in s.get("channels", [])] + ([] if old else [ch])))
                mon.alerts.bad.pop(ch["id"], None)
                out["id"] = ch["id"]
            elif re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}/test", r):
                ch = next((c for c in mon.alerts.channels() if c["id"] == r.split("/")[4]), None)
                if not ch:
                    raise ValueError("این کانال پیدا نشد")
                try:
                    deliver(ch, {"kind": "test", "level": "info", "title": "پیام آزمایشی SUTAW Tunnel", "text": "اگر این را می‌بینید، این کانال کار می‌کند.", "tunnel": None,
                                 "time": int(time.time()), "server": mon.settings.get()["telegram"].get("label") or socket.gethostname()})
                except OSError as e:
                    raise ValueError(f"ارسال نشد: {e}") from None
                mon.alerts.bad.pop(ch["id"], None)
            elif r == "/api/backups":
                out.update(panel.backups.make("manual"))
                out["ok"] = True
            elif r == "/api/cert/issue":
                panel.web.start(str(b.get("name", ""))[:253])
            elif r == "/api/cert/custom":
                chain = str(b.get("cert", "")).strip().encode() + b"\n"
                names = re.findall(r"(?:DNS|IP Address):([^,\s]+)", openssl("x509", "-noout", "-ext", "subjectAltName", data=chain).decode())
                if not names:
                    raise ValueError("گواهی نام دامنه یا آی‌پی ندارد")
                panel.web.install(chain, str(b.get("key", "")).strip().encode() + b"\n", names[0], "custom")
            elif r == "/api/cert/remove":
                panel.web.remove()
            elif r == "/api/backups/config":
                panel.backups.save_config(b)
            else:
                return False
            self.send_json(200, out)
            return True

        def node_poll(self):
            b = self.body()
            key = self.headers.get("X-Key", "")
            nonce, sig = self.headers.get("X-Nonce", ""), self.headers.get("X-Sig", "")
            t = next((x for x in load_tunnels() if panel.mon.managed(x) and hmac.compare_digest(node_key(x["agent_token"]), key)), None)
            # Node clocks are often wrong, so there is no timestamp; TLS with the pinned certificate prevents replay.
            if not t or not re.fullmatch(r"[0-9a-f]{24}", nonce) or not hmac.compare_digest(sign(t["agent_token"], "0", nonce, self.raw), sig):
                return self.send_json(403, {"ok": False, "error": "unknown node"})
            if not panel.mon.links.fresh(t["id"]):
                panel.mon.st(t["id"])["next_diag"] = 0  # a node that just connected can explain a running outage
            self.send_json(200, panel.mon.links.poll(t["id"], clean_report(b), nonce, lambda: panel.mon.want(t["id"])))

        def tunnel_action(self, t, action, b):
            mon, tid = panel.mon, t["id"]
            if action == "test":
                return self.send_json(200, panel.start_test(t))
            if t["ctrl"]:
                raise ValueError("این تانل از پنل سرور مستر مدیریت می‌شود")
            if action == "ports":
                ports = re.sub(r"[,\s]+", " ", str(b.get("ports", "")).strip()) or "all"
                if load_global()["role"] == "foreign":
                    if not t["agent_token"]:
                        raise ValueError("پورت‌های این تانل روی سرور ایران تنظیم می‌شوند")
                    mon.node_call(t, "set_ports", ports=ports)
                rc, _, msg = panel.cli("tunnel-set-ports", str(tid), ports)
            elif action == "type":
                if b.get("dial") not in (None, "iran", "foreign"):
                    raise ValueError("جهت اتصال درست نیست")
                domain = b.get("domain")
                if domain is not None and not (isinstance(domain, str) and (domain == "" or (len(domain) <= 100 and DOMAIN_RE.fullmatch(domain)))):
                    raise ValueError("دامنه درست نیست")
                linked = mon.switch_type(t, b.get("type"), b.get("port") or "", b.get("dial"), domain)
                return self.send_json(200, {"ok": True, "linked": linked, "command": None if linked or load_global()["role"] != "iran" else
                                            panel.join_command_for(get_tunnel(tid))})
            elif action == "share":
                if load_global()["role"] != "iran":
                    raise ValueError("توزیع بار روی سرور ایران تنظیم می‌شود")
                members, mode = b.get("members"), b.get("mode")
                ids = {x["id"] for x in load_tunnels()}
                if mode not in ("rr", "source", "standby") or not isinstance(members, list) or len(members) > 15 or not all(
                        isinstance(m, dict) and m.get("id") in ids and isinstance(m.get("weight", 1), int) and 1 <= m.get("weight", 1) <= 10 for m in members):
                    raise ValueError("تنظیم توزیع بار درست نیست")
                share = " ".join(str(m["id"]) if m.get("weight", 1) == 1 else f"{m['id']}:{m['weight']}" for m in members)
                if not any(m["id"] != tid for m in members):
                    share = ""
                rc, _, msg = panel.cli("tunnel-set", str(tid), "--share", share or "none", "--lb", mode)
                if rc == 0:
                    mon.store.event(t, "share", "info", "توزیع بار تنظیم شد" if share else "توزیع بار خاموش شد", share)
            elif action == "acl":
                if load_global()["role"] != "iran":
                    raise ValueError("محدودیت آی‌پی روی سرور ایران تنظیم می‌شود")
                allow, block = clean_cidrs(b.get("allow")), clean_cidrs(b.get("block"))
                if b.get("preview"):
                    rc, out, msg = panel.cli("acl-preview", str(tid), allow, block)
                    if rc != 0:
                        raise ValueError(last_error(msg))
                    return self.send_json(200, {"ok": True, "rules": out.splitlines()[:300]})
                rc, _, msg = panel.cli("tunnel-set", str(tid), "--allow", allow or "none", "--block", block or "none")
                if rc == 0:
                    mon.store.event(t, "acl", "info", "محدودیت آی‌پی پورت‌ها تغییر کرد", f"allow: {len(allow.split())}, block: {len(block.split())}")
            elif action == "via":
                if load_global()["role"] != "iran":
                    raise ValueError("رله فقط وقتی پنل روی سرور ایران است")
                hops = b.get("hops")
                if not (isinstance(hops, list) and len(hops) <= 3 and all(isinstance(x, str) and valid_ip(x) for x in hops) and len(set(hops)) == len(hops)) \
                        or any(x in (load_global()["public_ip"], t["peer"]) for x in hops):
                    raise ValueError("آدرس رله درست نیست: IPv4 یک سرور سوم، حداکثر سه رله پشت هم")
                if b.get("preview"):
                    return self.send_json(200, {"ok": True, "commands": panel.relay_commands(t, hops)})
                linked = mon.apply_via(t, hops)
                manual = None if linked else f"sudo mdtun via {load_global()['public_ip']} {hops[-1] if hops else 'none'}"
                return self.send_json(200, {"ok": True, "linked": linked, "command": manual})
            elif action == "tune":
                tune = str(b.get("tune", ""))
                if len(tune) > 400 or not re.fullmatch(r"([a-z_]+=[a-z0-9]+(,[a-z_]+=[a-z0-9]+)*)?", tune):
                    raise ValueError("تنظیمات درست نیست")
                return self.send_json(200, {"ok": True, "linked": mon.apply_tune(t, tune)})
            elif action == "benchmark":
                types = [x for x in TYPES if x in (b.get("types") or [])]
                if not types:
                    raise ValueError("حداقل یک نوع تانل انتخاب کنید")
                mon.benchmark(t, types, min(10, max(1, int(b.get("secs") or 3))))
                rc, msg = 0, ""
            elif action == "heal":
                mon.reset_healing(tid)
                rc, msg = 0, ""
            elif action == "benchmark_stop":
                (mon.benches.get(tid) or {})["stop"] = True
                rc, msg = 0, ""
            elif action == "mtu":
                mon.tune_mtu(t)
                rc, msg = 0, ""
            elif action == "enable":
                mon.settings.set_tunnel(tid, quota_paused=None)
                rc, _, msg = panel.cli("tunnel-enable", str(tid), "yes" if b.get("on") else "no")
                if rc == 0:
                    mon.store.event(t, "pause", "info", "تانل دستی فعال شد" if b.get("on") else "تانل دستی متوقف شد")
            elif action == "settings":
                quota = float(b.get("quota_gb") or 0)
                if not 0 <= quota <= 1e6 or b.get("quota_action") not in ("notify", "pause"):
                    raise ValueError("سقف ترافیک درست نیست")
                order = [x for x in (b.get("order") or []) if x in PROTOCOLS]
                policy, degrade = b.get("policy", "balanced"), float(b.get("degrade_loss") or 20)
                switches = int(b.get("max_switches") or 4)
                if policy not in POLICIES or not 5 <= degrade <= 90 or not 1 <= switches <= 20:
                    raise ValueError("تنظیم مسیر پشتیبان درست نیست")
                name = str(b.get("name", "")).strip()
                rc, msg = 0, ""
                if name and name != t["name"]:
                    rc, _, msg = panel.cli("tunnel-set", str(tid), "--name", name)
                if rc == 0:
                    mon.settings.set_tunnel(tid, failover=bool(b.get("failover")), failback=bool(b.get("failback", True)), policy=policy,
                                            order=list(dict.fromkeys(order)), degrade_loss=degrade, max_switches=switches, quota_gb=quota, quota_action=b["quota_action"], quota_told=None)
            elif action == "update":
                mon.node_call(t, "update")
                rc, msg = 0, ""
            else:
                return self.send_json(404, {"ok": False, "error": "not found"})
            self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})

        def save_telegram(self, b):
            token, chat = str(b.get("token", "")).strip(), str(b.get("chat", "")).strip()
            label = str(b.get("label", "")).strip()[:40]
            if token and not re.fullmatch(r"\d{5,20}:[\w-]{20,80}", token):
                raise ValueError("توکن ربات درست نیست")
            if chat and not re.fullmatch(r"-?\d{3,20}|@\w{4,40}", chat):
                raise ValueError("شناسه چت درست نیست؛ عدد یا @channel باشد")

            def change(s):
                s["telegram"].update(chat=chat, label=label, enabled=bool(b.get("enabled")))
                if token:
                    s["telegram"]["token"] = token
            panel.mon.settings.update(change)
            self.send_json(200, {"ok": True})

        def do_DELETE(self):
            r = self.route()
            if r is None:
                return self.send_error(404)
            if not self.authorize("DELETE", r):
                return
            try:
                self.delete(r)
            except (ValueError, RuntimeError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

        def delete(self, r):
            a, me, last = panel.access, self.who["name"], r.rsplit("/", 1)[1]
            if re.fullmatch(r"/api/me/sessions/[0-9a-f]{12}", r):
                a.end_sessions(me, sid=last, everyone=self.who["role"] == "owner")
                return self.send_json(200, {"ok": True})
            if r == "/api/me/sessions":
                a.end_sessions(me, keep=self.session())
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/users/[\w.@-]{3,32}", r):
                a.delete_user(last)
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/tokens/[0-9a-f]{12}", r):
                return self.send_json(200, {"ok": True}) if a.delete_token(last) else self.send_json(404, {"ok": False, "error": "unknown token"})
            if re.fullmatch(r"/api/backups/[\w.-]+", r):
                panel.backups.delete(last)
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}", r):
                panel.mon.settings.update(lambda s: s.update(channels=[c for c in s.get("channels", []) if c["id"] != last]))
                return self.send_json(200, {"ok": True})
            m = re.fullmatch(r"/api/tunnels/(\d+)", r)
            if m:
                t = get_tunnel(int(m.group(1)))
                if t and panel.mon.managed(t):
                    try:
                        panel.mon.node_call(t, "remove", timeout=10)
                    except Exception:
                        pass  # node offline: remove locally anyway
                rc, _, msg = panel.cli("tunnel-del", m.group(1), "--yes")
                if rc == 0 and t:
                    panel.mon.store.event(t, "delete", "info", "تانل حذف شد", t["peer"])
                    panel.mon.store.forget(t["id"])
                    panel.mon.links.forget(t["id"])
                    panel.mon.open_events.pop(t["id"], None)
                    panel.mon.settings.update(lambda s: s["tunnels"].pop(str(t["id"]), None))
                return self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})
            m = re.fullmatch(r"/api/invites/([0-9a-f]{8})", r)
            if m:
                inv = panel.load_invites()
                inv = {k: v for k, v in inv.items() if not k.startswith(m.group(1))}
                panel.save_invites(inv)
                return self.send_json(200, {"ok": True})
            self.send_json(404, {"ok": False, "error": "not found"})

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
            args = ["tunnel-add", "--peer", ip, "--ports", item.get("ports", "all"), "--type", item.get("type", "gre"), "--code-only"]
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
                "--ports", item.get("ports", "all"), "--name", name or f"iran-{ip.rsplit('.', 1)[1]}", "--agent-token", agent_token, "--type", item.get("type", "gre")]
        rc, _, msg = panel.cli(*args)
        if rc != 0:
            inv = panel.load_invites()
            inv[tok] = item
            panel.save_invites(inv)
            return self.send_json(400, {"ok": False, "error": last_error(msg)})
        return self.send_json(200, {"ok": True, "itun": net + ".1", "ftun": net + ".2", "agent_token": agent_token,
                                    "name": name or "master", "type": item.get("type", "gre"), "udp_port": ""})
    Handler.redeem_node = _redeem_node

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True
        request_queue_size = 64

        def handle_error(self, request, client_address):
            if not isinstance(sys.exc_info()[1], OSError):  # a closed browser tab is not worth a traceback
                super().handle_error(request, client_address)

        def finish_request(self, request, client_address):
            request.settimeout(15)
            try:
                tls = ((peek_hello(request) and panel.web.context()) or ctx).wrap_socket(request, server_side=True)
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
    panel.cli("ensure-tokens")
    threading.Thread(target=panel.mon.run, daemon=True).start()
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


SYS_KEYS = ("hostname", "version", "cpus", "kernel", "arch", "os", "uptime", "load", "mem_total", "mem_used", "disk", "conntrack", "conntrack_max", "cpu")


def clean_cidrs(value):
    """A list of IPv4 addresses and ranges from the browser, as the space separated form the CLI takes."""
    if value is None:
        return ""
    if not isinstance(value, list) or len(value) > 64 or not all(isinstance(x, str) for x in value):
        raise ValueError("حداکثر ۶۴ آدرس در هر فهرست")
    res = []
    for item in value:
        m = re.fullmatch(r"([0-9.]+)(?:/([0-9]{1,2}))?", item.strip())
        if not m or not valid_ip(m.group(1)) or not 1 <= int(m.group(2) or 32) <= 32:
            raise ValueError("آدرس درست نیست: " + item[:40])
        res.append(item.strip())
    return " ".join(res)


def pool_active(t):
    """The tunnels that get new connections of a shared tunnel right now."""
    if not t.get("share"):
        return []
    try:
        with open(os.path.join(STATE, f"pool-{t['id']}")) as f:
            return [int(x) for x in f.read().split() if x.isdigit()]
    except OSError:
        return []


def clean_report(b):
    """Keep only the expected fields and types of a node report; it is shown in the panel."""
    def text(v, n=80):
        return str(v)[:n] if v is not None else None
    c = b.get("counters") if isinstance(b.get("counters"), dict) else {}
    lst = b.get("listen") if isinstance(b.get("listen"), dict) else None
    test = b.get("test") if isinstance(b.get("test"), dict) else None
    if test:
        res = test.get("result") if isinstance(test.get("result"), dict) else None
        steps = [{"name": text(x.get("name"), 120), "status": x.get("status") if x.get("status") in ("ok", "warn", "fail") else "skip",
                  "detail": text(x.get("detail"), 300)} for x in (test.get("steps") or [])[:60] if isinstance(x, dict)]
        if res:
            m = res.get("metrics") if isinstance(res.get("metrics"), dict) else {}
            res = {"verdict": res.get("verdict") if res.get("verdict") in ("ok", "warn", "fail") else "fail", "checks": steps,
                   "metrics": {str(k)[:30]: v for k, v in m.items() if v is None or isinstance(v, (int, float))}, "time": int(time.time())}
        test = {"state": test.get("state"), "steps": steps, "result": res, "error": text(test.get("error"), 300)}
    sysinfo = b.get("sys") if isinstance(b.get("sys"), dict) else {}
    job = b.get("job") if isinstance(b.get("job"), dict) else None
    if job:
        err = job.get("errors") if isinstance(job.get("errors"), dict) else {}
        job = {"state": "running" if job.get("state") == "running" else "done", "errors": {k: text(v, 300) for k, v in err.items() if k in TYPES}}
    return {"installable": [x for x in TYPES if x in (b.get("installable") or [])], "job": job,
            "sys": {k: text(v, 120) if isinstance(v, str) else v for k, v in sysinfo.items() if k in SYS_KEYS and isinstance(v, (str, int, float))},
            "version": text(b.get("version"), 20), "hostname": text(b.get("hostname")), "via": text(b.get("via"), 20), "types": [x for x in TYPES if x in (b.get("types") or [])],
            "type": b.get("type") if b.get("type") in TYPES else None, "iface": bool(b.get("iface")), "error": text(b.get("error"), 300),
            "counters": {k: c.get(k) if isinstance(c.get(k), int) else None for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets")},
            "listen": {k: [p for p in (lst.get(k) or [])[:3000] if isinstance(p, int)] for k in ("tcp", "udp")} if lst else None,
            "test": test, "results": b.get("results") if isinstance(b.get("results"), list) else [], "hold": b.get("hold") if isinstance(b.get("hold"), (int, float)) else 0}


# ------------------------------------------------------------------ web assets (src/web)
ASSETS = {
    "index.html": ("text/html; charset=utf-8", r"""<!DOCTYPE html>
<html lang="fa" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark light">
<title>SUTAW Tunnel</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 viewBox=%270 0 40 40%27%3E%3Crect width=%2740%27 height=%2740%27 rx=%279%27 fill=%27%23111a29%27/%3E%3Cpath d=%27M8 27c7 0 7-14 12-14s5 14 12 14%27 fill=%27none%27 stroke=%27%2338bdf8%27 stroke-width=%273.2%27 stroke-linecap=%27round%27/%3E%3Cpath d=%27M8 27h24%27 stroke=%27%23818cf8%27 stroke-width=%273.2%27 stroke-linecap=%27round%27/%3E%3C/svg%3E">
<meta name="theme-color" content="#090e17">
<link rel="manifest" href="manifest.webmanifest">
<link rel="apple-touch-icon" href="apple-touch-icon.png">
<link rel="stylesheet" href="app.css">
</head>
<body>
<svg class="hidden">
  <symbol id="logo" viewBox="0 0 40 40"><path class="l1" d="M5 29c9 0 8-18 15-18s6 18 15 18"/><path class="l2" d="M5 29h30"/></symbol>
  <symbol id="i-home" viewBox="0 0 24 24"><path d="M4 4h7v7H4zM13 4h7v4h-7zM13 11h7v9h-7zM4 14h7v6H4z"/></symbol>
  <symbol id="i-tunnels" viewBox="0 0 24 24"><path d="M3 8h13M12 4l4 4-4 4M21 16H8M12 12l-4 4 4 4"/></symbol>
  <symbol id="i-nodes" viewBox="0 0 24 24"><path d="M4 4h16v6H4zM4 14h16v6H4zM8 7h.01M8 17h.01"/></symbol>
  <symbol id="i-topology" viewBox="0 0 24 24"><path d="M12 8.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM5 20.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM19 20.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM11 8.3l-4.6 7.5M13 8.3l4.6 7.5"/></symbol>
  <symbol id="i-bench" viewBox="0 0 24 24"><path d="M4 18a8.5 8.5 0 1 1 16 0M12 15l4-5"/></symbol>
  <symbol id="i-incidents" viewBox="0 0 24 24"><path d="M12 3.5 22 20H2zM12 10v4.5M12 17.5v.01"/></symbol>
  <symbol id="i-events" viewBox="0 0 24 24"><path d="M12 7v5l3 2M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0z"/></symbol>
  <symbol id="i-usage" viewBox="0 0 24 24"><path d="M5 20V11M12 20V4M19 20v-6"/></symbol>
  <symbol id="i-settings" viewBox="0 0 24 24"><path d="M4 7h9M17 7h3M4 17h3M11 17h9M15 9.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM9 19.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5z"/></symbol>
  <symbol id="i-tools" viewBox="0 0 24 24"><path d="M14.5 6.5a4 4 0 0 1-5 5L5 16a2.1 2.1 0 0 0 3 3l4.5-4.5a4 4 0 0 0 5-5l-2.7 2.7-2.8-.7-.7-2.8z"/></symbol>
  <symbol id="i-cores" viewBox="0 0 24 24"><path d="M7 7h10v10H7zM10 10h4v4h-4zM9 3v4M15 3v4M9 17v4M15 17v4M3 9h4M3 15h4M17 9h4M17 15h4"/></symbol>
  <symbol id="i-plus" viewBox="0 0 24 24"><path d="M12 5v14M5 12h14"/></symbol>
  <symbol id="i-more" viewBox="0 0 24 24"><path d="M5 12h.01M12 12h.01M19 12h.01"/></symbol>
  <symbol id="i-out" viewBox="0 0 24 24"><path d="M15 17l5-5-5-5M20 12H9M12 21H5a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h7"/></symbol>
  <symbol id="i-theme" viewBox="0 0 24 24"><path d="M12 3a9 9 0 1 0 9 9 7 7 0 0 1-9-9z"/></symbol>
  <symbol id="i-bell" viewBox="0 0 24 24"><path d="M6 16V11a6 6 0 1 1 12 0v5l2 2H4zM10 21h4"/></symbol>
  <symbol id="i-search" viewBox="0 0 24 24"><path d="M10.5 17a6.5 6.5 0 1 0 0-13 6.5 6.5 0 0 0 0 13zM20 20l-4.8-4.8"/></symbol>
  <symbol id="i-side" viewBox="0 0 24 24"><path d="M4 5h16v14H4zM15 5v14"/></symbol>
  <symbol id="i-cards" viewBox="0 0 24 24"><path d="M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z"/></symbol>
  <symbol id="i-rows" viewBox="0 0 24 24"><path d="M4 6h16M4 12h16M4 18h16"/></symbol>
  <symbol id="i-up" viewBox="0 0 24 24"><path d="M6 15l6-6 6 6"/></symbol>
  <symbol id="i-down" viewBox="0 0 24 24"><path d="M6 9l6 6 6-6"/></symbol>
  <symbol id="i-fit" viewBox="0 0 24 24"><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/></symbol>
  <symbol id="i-server" viewBox="0 0 24 24"><path d="M4 4h16v7H4zM4 13h16v7H4zM8 7.5h.01M8 16.5h.01"/></symbol>
  <symbol id="i-pulse" viewBox="0 0 24 24"><path d="M3 12h4l2-6 4 12 2-6h6"/></symbol>
  <symbol id="i-shield" viewBox="0 0 24 24"><path d="M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6zM9 12l2 2 4-4"/></symbol>
  <symbol id="i-swap" viewBox="0 0 24 24"><path d="M4 8h14M15 5l3 3-3 3M20 16H6M9 13l-3 3 3 3"/></symbol>
  <symbol id="i-lock" viewBox="0 0 24 24"><path d="M6 11h12v9H6zM8.5 11V8a3.5 3.5 0 0 1 7 0v3"/></symbol>
  <symbol id="i-close" viewBox="0 0 24 24"><path d="M6 6l12 12M18 6L6 18"/></symbol>
</svg>

<section id="login" class="login hidden">
  <div class="login-art">
    <div class="brand"><svg class="logo" aria-hidden="true"><use href="#logo"/></svg><b>SUTAW <span>Tunnel</span></b></div>
    <h2>تانل‌های شما، همیشه زیر نظر</h2>
    <div class="route online" aria-hidden="true">
      <div class="end"><span class="node-ic"><svg class="ic"><use href="#i-server"/></svg></span><span><b>ایران</b></span></div>
      <div class="wire"><div class="flow"><i class="lane up"></i><i class="lane down back"></i></div><span class="via"><svg class="ic"><use href="#i-lock"/></svg><bdi class="ltr">SUTAW</bdi></span></div>
      <div class="end"><span class="node-ic"><svg class="ic"><use href="#i-server"/></svg></span><span><b>خارج</b></span></div>
    </div>
    <ul>
      <li><svg class="ic" aria-hidden="true"><use href="#i-pulse"/></svg><span>قطعی را همراه با علتش می‌بینید.</span></li>
      <li><svg class="ic" aria-hidden="true"><use href="#i-swap"/></svg><span>اگر پروتکلی بسته شود، پنل پروتکل دیگری را جایگزین می‌کند.</span></li>
      <li><svg class="ic" aria-hidden="true"><use href="#i-shield"/></svg><span>ورود دومرحله‌ای، سطح دسترسی و گواهی معتبر.</span></li>
    </ul>
  </div>
  <div class="login-side">
    <form id="login-form" class="login-card">
      <div class="brand"><svg class="logo" aria-hidden="true"><use href="#logo"/></svg><b>SUTAW <span>Tunnel</span></b></div>
      <h1>ورود به پنل</h1>
      <label class="field"><span>نام کاربری</span><input id="lu" name="username" autocomplete="username" dir="ltr" required value="admin"></label>
      <label class="field"><span>رمز عبور</span><span class="pass"><input id="lp" name="password" type="password" autocomplete="current-password" dir="ltr" required><button type="button" id="lp-show" aria-pressed="false">نمایش</button></span></label>
      <label class="field hidden" id="lc-box"><span>کد برنامه‌ی گوشی یا کد بازیابی</span><input id="lc" name="code" autocomplete="one-time-code" dir="ltr" maxlength="16"></label>
      <label class="check"><input id="lr" type="checkbox" checked><span>مرا به خاطر بسپار <small class="hint">۳۰ روز روی این دستگاه</small></span></label>
      <div id="login-err" class="form-err" role="alert"></div>
      <button class="btn primary block" type="submit" id="login-btn">ورود</button>
      <button class="btn quiet block" type="button" data-lang></button>
      <p class="hint">رمز را فراموش کرده‌اید؟ روی سرور <code dir="ltr">mdtun</code> را بزنید و گزینه‌ی ۳ یا ۴ را انتخاب کنید.</p>
    </form>
  </div>
</section>

<div id="app" class="shell hidden">
  <aside class="side">
    <div class="brand"><svg class="logo" aria-hidden="true"><use href="#logo"/></svg><b>SUTAW <span>Tunnel</span></b></div>
    <nav id="nav" aria-label="بخش‌های پنل"></nav>
    <div class="side-foot" id="side-server"></div>
  </aside>
  <div class="page">
    <header class="top">
      <button class="btn quiet icon wide-only" id="side-btn" aria-label="جمع کردن منو"><svg class="ic"><use href="#i-side"/></svg></button>
      <svg class="logo narrow-only" aria-hidden="true"><use href="#logo"/></svg>
      <div class="crumbs" id="crumbs"></div>
      <button class="find" id="find-btn"><svg class="ic"><use href="#i-search"/></svg><span>جستجو و فرمان</span><kbd>Ctrl K</kbd></button>
      <button class="btn quiet icon" id="bell-btn" aria-label="اعلان‌ها"><svg class="ic"><use href="#i-bell"/></svg><i id="bell-n" class="hidden"></i></button>
      <button class="btn quiet icon lang" type="button" data-lang></button>
      <button class="btn quiet icon" id="theme-btn" aria-label="تغییر حالت روشن و تاریک"><svg class="ic"><use href="#i-theme"/></svg></button>
      <button class="btn quiet icon wide-only" id="logout-btn" aria-label="خروج از پنل"><svg class="ic"><use href="#i-out"/></svg></button>
    </header>
    <div id="stale" class="stale hidden" role="status"></div>
    <main id="view" tabindex="-1"></main>
  </div>
  <nav id="tabs" class="tabs" aria-label="منوی پایین"></nav>
</div>

<div id="modal" class="modal hidden" role="dialog" aria-modal="true" aria-labelledby="modal-title">
  <div class="modal-card">
    <div class="modal-head"><h2 id="modal-title"></h2><button class="btn quiet icon" id="modal-close" aria-label="بستن"><svg class="ic"><use href="#i-close"/></svg></button></div>
    <div id="modal-body"></div>
  </div>
</div>
<div id="tip" class="tip hidden"></div>
<div class="toasts" id="toasts" aria-live="polite"></div>
<script src="app.js"></script>
</body>
</html>
""".encode()),
    "app.css": ("text/css; charset=utf-8", r"""@font-face{font-family:"Vazirmatn";src:url("vazirmatn.woff2") format("woff2");font-weight:100 900;font-display:swap}
:root{
  color-scheme:dark;
  --bg:#080d16;--side:#0b111d;--surface:#101928;--surface2:#142134;--sunken:#182439;--line:#1e2b42;--line2:#33455f;
  --text:#f1f5f9;--muted:#94a3b8;
  --accent:#38bdf8;--on-accent:#04202f;--accent-wash:#102a40;--second:#818cf8;--second-wash:#1c2146;
  --ok:#34d399;--ok-wash:#0e2a29;--warn:#fbbf24;--warn-wash:#2b2516;--bad:#f87171;--bad-wash:#2f1b26;
  --bar-ok:#2aa87a;--bar-warn:#d9a21f;--bar-bad:#e35b5b;--bar-none:#26344a;
  --s1:#338ced;--s2:#e76624;--grid:#1a2639;
  --shadow:0 1px 2px rgba(0,0,0,.3),0 12px 28px -20px rgba(0,0,0,.75);
  --r:14px;--font:"Vazirmatn",Tahoma,system-ui,sans-serif;--mono:ui-monospace,"SF Mono",Menlo,Consolas,monospace;
}
:root[data-theme="light"]{
  color-scheme:light;
  --bg:#f3f5f9;--side:#fff;--surface:#fff;--surface2:#f7f9fc;--sunken:#edf1f6;--line:#dfe5ee;--line2:#bfcad8;
  --text:#0f1a2a;--muted:#526173;
  --accent:#0872a8;--on-accent:#fff;--accent-wash:#e2f1fa;--second:#5a63d8;--second-wash:#ecedfc;
  --ok:#0c7a52;--ok-wash:#e0f4eb;--warn:#8f5b00;--warn-wash:#fbf1d9;--bad:#c02b37;--bad-wash:#fce9ea;
  --bar-ok:#2fa56a;--bar-warn:#e0a021;--bar-bad:#d8434f;--bar-none:#d5dde6;
  --s1:#257de0;--s2:#f47230;--grid:#e8edf3;
  --shadow:0 1px 2px rgba(15,26,42,.06),0 12px 28px -22px rgba(15,26,42,.35)}
*{box-sizing:border-box}
html{scrollbar-color:var(--line2) transparent}
body{margin:0;background:var(--bg);color:var(--text);font:400 14px/1.75 var(--font)}
.hidden{display:none!important}
h1,h2,h3,p{margin:0}
h1{font-size:23px;font-weight:750;line-height:1.5;letter-spacing:-.01em}
h2{font-size:15px;font-weight:700}
h3{font-size:14px;font-weight:650}
a{color:var(--accent)}
b{font-weight:650}
code,.mono{font-family:var(--mono);font-size:.92em;direction:ltr;unicode-bidi:isolate}
.ltr{direction:ltr;unicode-bidi:isolate}
.hint{color:var(--muted);font-size:12.5px}
.ic{width:18px;height:18px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round;flex:none}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
#view:focus{outline:0}
.narrow-only{display:none!important}

.btn{display:inline-flex;align-items:center;justify-content:center;gap:7px;min-height:36px;padding:4px 15px;border:1px solid var(--line2);border-radius:10px;background:var(--surface);color:var(--text);font:inherit;font-weight:600;cursor:pointer;white-space:nowrap;text-decoration:none}
.btn:hover{background:var(--sunken)}
.btn:disabled{opacity:.5;cursor:default}
.btn{transition:background-color .15s,border-color .15s,filter .15s}
.btn.primary{background:linear-gradient(180deg,#4cc6fb,var(--accent));border-color:transparent;color:var(--on-accent);box-shadow:0 6px 16px -8px var(--accent)}
.btn.primary:hover{filter:brightness(1.07)}
:root[data-theme="light"] .btn.primary{background:var(--accent)}
.btn.quiet{border-color:transparent;background:transparent;color:var(--muted);padding:4px 9px}
.btn.quiet:hover{background:var(--sunken);color:var(--text)}
.btn.icon{width:36px;padding:0;flex:none}
.btn.danger{color:var(--bad)}
.btn.block{width:100%}
.link{font-size:13px;font-weight:600;text-decoration:none}.link:hover{text-decoration:underline}

.field{display:grid;gap:5px;min-width:0}
.field>span{font-weight:600;font-size:13px}
input,select{width:100%;min-height:40px;padding:5px 12px;border:1px solid var(--line2);border-radius:10px;background:var(--bg);color:var(--text);font:inherit}
select{appearance:none;padding-inline-end:30px;background-repeat:no-repeat;background-position:left 9px center;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='14' height='14' fill='none' stroke='%237f8ea3' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M3 5l4 4 4-4'/%3E%3C/svg%3E")}
html[dir=ltr] select{background-position:right 9px center}
input:focus,select:focus,textarea:focus{border-color:var(--accent);outline:3px solid var(--accent-wash);outline-offset:0}
input[dir=ltr]{font-family:var(--mono);font-size:13px;text-align:left}
input::placeholder{font-family:var(--font);color:var(--muted);opacity:.75}
input[type=checkbox]{width:17px;min-height:17px;height:17px;margin:0;accent-color:var(--accent);flex:none}
.check{display:flex;gap:10px;align-items:flex-start;cursor:pointer}
.check input{margin-top:4px}
.form{display:grid;gap:16px}
.form-row{display:grid;grid-template-columns:1fr 1fr;gap:14px}
.form-err{color:var(--bad)}
.form-err:empty{display:none}
.actions{display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.actions.spread{justify-content:space-between}
.actions select{width:auto}

.login{min-height:100vh;display:grid;grid-template-columns:minmax(0,1.15fr) minmax(0,1fr)}
.login-art{display:grid;align-content:center;gap:26px;padding:48px clamp(28px,5vw,80px);background:radial-gradient(900px 500px at 20% 10%,var(--accent-wash),transparent 70%),radial-gradient(700px 500px at 90% 100%,var(--second-wash),transparent 70%),var(--side);border-inline-end:1px solid var(--line)}
.login-art .brand{justify-content:flex-end;font-size:20px}
.login-art h2{font-size:clamp(24px,2.6vw,34px);font-weight:800;line-height:1.55}
.login-art p{color:var(--muted);max-width:46ch}
.login-art ul{list-style:none;margin:0;padding:0;display:grid;gap:12px}
.login-art li{display:flex;gap:12px;align-items:center}
.login-art li .ic{width:34px;height:34px;padding:8px;border-radius:10px;background:var(--surface);border:1px solid var(--line);color:var(--accent)}
.login-side{display:grid;place-items:center;padding:28px 20px}
.login-card{width:min(380px,100%);display:grid;gap:18px;background:var(--surface);border:1px solid var(--line);border-radius:20px;padding:32px 28px;box-shadow:var(--shadow)}
.login-card .brand{display:none}
.login-card h1{font-size:21px}
.pass{position:relative;display:block}.pass input{padding-right:64px}
.pass button{position:absolute;right:4px;top:4px;bottom:4px;border:0;border-radius:7px;background:var(--sunken);color:var(--muted);font:600 12px var(--font);padding:0 10px;cursor:pointer}
.brand{display:flex;align-items:center;gap:10px;font-size:15.5px;direction:ltr}
.brand b{letter-spacing:.02em}.brand span{color:var(--muted);font-weight:500}
.login .brand{justify-content:center;font-size:19px}
.logo{width:34px;height:34px;padding:4px;border-radius:10px;background:var(--accent-wash);fill:none;stroke-width:3.4;stroke-linecap:round;flex:none}
.logo .l1,#logo .l1{stroke:var(--accent)}#logo .l2{stroke:var(--second)}

.shell{display:grid;grid-template-columns:232px minmax(0,1fr);min-height:100vh}
.side{position:sticky;top:0;height:100vh;overflow:auto;display:flex;flex-direction:column;gap:14px;padding:14px 12px;background:var(--side);border-inline-end:1px solid var(--line)}
.side .brand{padding:3px 8px;justify-content:flex-end}
.side nav h4{margin:14px 10px 4px;font-size:11.5px;font-weight:600;color:var(--muted)}
.side nav a{position:relative;display:flex;align-items:center;gap:11px;min-height:40px;padding:0 12px;margin:2px 0;border-radius:10px;color:var(--muted);text-decoration:none;font-weight:600;transition:background-color .15s,color .15s}
.side nav a:hover{background:var(--surface);color:var(--text)}
.side nav a[aria-current]{background:linear-gradient(90deg,transparent,var(--accent-wash));color:var(--text)}
.side nav a[aria-current] .ic{color:var(--accent)}
.side nav a[aria-current]:before{content:"";position:absolute;inset-block:9px;inset-inline-start:-2px;width:3px;border-radius:3px;background:var(--accent)}
:root[dir=ltr] .side nav a[aria-current],html[dir=ltr] .side nav a[aria-current]{background:linear-gradient(270deg,transparent,var(--accent-wash))}
.side-foot{margin-top:auto;display:grid;justify-items:start;gap:2px;font-size:12.5px;padding:12px;border:1px solid var(--line);border-radius:12px;background:var(--surface)}
.slim{grid-template-columns:62px minmax(0,1fr)}
.slim .side nav a span,.slim .side .brand b,.slim .side-foot{display:none}
.slim .side nav h4{font-size:0;margin:8px 6px;border-top:1px solid var(--line)}
.slim .side nav a{justify-content:center;padding:0}.slim .side .brand{justify-content:center;padding:3px 0}

.page{min-width:0}
.top{position:sticky;top:0;z-index:9;display:flex;align-items:center;gap:6px;height:60px;padding:0 22px;background:color-mix(in srgb,var(--bg) 88%,transparent);backdrop-filter:blur(8px);border-bottom:1px solid var(--line)}
.crumbs{flex:1;display:flex;gap:8px;min-width:0;white-space:nowrap;overflow:hidden;color:var(--muted)}
.crumbs a{color:inherit;text-decoration:none}.crumbs a:hover{color:var(--text)}.crumbs b{color:var(--text);overflow:hidden;text-overflow:ellipsis}.crumbs i{font-style:normal;opacity:.5}
.find{display:flex;align-items:center;gap:9px;width:270px;height:38px;padding:0 12px;border:1px solid var(--line);border-radius:10px;background:var(--surface);color:var(--muted);font:inherit;font-size:13px;cursor:pointer}
.find:hover{border-color:var(--line2)}.find span{flex:1;text-align:start}
kbd{font:11px var(--mono);border:1px solid var(--line2);border-radius:4px;padding:0 5px;direction:ltr}
#bell-btn{position:relative}
#bell-n{position:absolute;top:2px;inset-inline-end:1px;min-width:16px;height:16px;border-radius:8px;background:var(--bar-bad);color:#fff;font:600 10px/16px var(--font);text-align:center;padding:0 4px;direction:ltr}
.stale{background:var(--warn-wash);color:var(--warn);padding:8px 24px;font-weight:600}
main{padding:24px 26px 64px;max-width:2240px;width:100%;box-sizing:border-box;margin:0 auto;display:grid;grid-template-columns:minmax(0,1fr);gap:16px;align-content:start}
.page-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px}
.tabs{display:none}

.modal{position:fixed;inset:0;z-index:20;background:rgba(3,7,13,.72);backdrop-filter:blur(3px);display:grid;place-items:center;padding:16px}
.modal-card{width:min(640px,100%);max-height:92vh;overflow:auto;background:var(--surface);border:1px solid var(--line);border-radius:18px;padding:18px 22px 22px;box-shadow:0 30px 80px -30px rgba(0,0,0,.7)}
.modal-card.wide{width:min(1000px,100%)}
.modal-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
#modal-body{display:grid;grid-template-columns:minmax(0,1fr);gap:14px}
.toasts{position:fixed;bottom:22px;inset-inline-start:22px;z-index:30;display:grid;gap:8px}
.toast{background:var(--text);color:var(--bg);padding:9px 16px;border-radius:9px;max-width:380px}
.toast.err{background:var(--bad);color:var(--bg)}
.tip{position:fixed;z-index:25;pointer-events:none;background:var(--sunken);border:1px solid var(--line2);border-radius:8px;padding:7px 11px;font-size:12.5px;max-width:260px}
.tip b{display:block}
.tip div{display:flex;align-items:center;gap:7px}
.key{width:10px;height:10px;border-radius:3px;flex:none}.key.s1{background:var(--s1)}.key.s2{background:var(--s2)}
.key.ok{background:var(--bar-ok)}.key.warn{background:var(--bar-warn)}.key.bad{background:var(--bar-bad)}.key.none{background:var(--line2)}
.pal{display:grid;gap:2px}
.pal button,.more a,.more button{display:flex;align-items:center;gap:12px;min-height:42px;padding:0 12px;border:0;border-radius:8px;background:none;color:inherit;font:inherit;text-align:start;text-decoration:none;cursor:pointer}
.pal button{justify-content:space-between}.pal small{color:var(--muted);direction:ltr;unicode-bidi:plaintext}
.pal button:hover,.pal button[aria-selected=true]{background:var(--sunken)}
.more{display:grid}.more a,.more button{min-height:50px}

@media (min-width:1900px){body{font-size:15px}main{padding:28px 36px 72px;gap:20px}.find{width:340px}}
@media (max-width:1180px) and (min-width:861px){
  .shell{grid-template-columns:62px minmax(0,1fr)}
  .side nav a span,.side .brand b,.side-foot{display:none}
  .side nav h4{font-size:0;margin:8px 6px;border-top:1px solid var(--line)}
  .side nav a{justify-content:center;padding:0}.side .brand{justify-content:center;padding:3px 0}
  #side-btn{display:none}
}
@media (max-width:980px){
  .login{grid-template-columns:minmax(0,1fr)}.login-art{display:none}.login-card .brand{display:flex}
}
@media (max-width:860px){
  .wide-only{display:none!important}.narrow-only{display:inline-flex!important}
  .shell,.slim{display:block}.side{display:none}
  .top{padding:0 12px;height:54px;gap:4px}
  .top .logo{width:26px;height:26px;margin-inline-end:6px}
  .find{width:40px;padding:0;justify-content:center;border:0;background:none}.find span,.find kbd{display:none}
  .btn{min-height:42px}.btn.icon{width:42px}input,select{min-height:44px;font-size:16px}input[dir=ltr]{font-size:15px}
  main{padding:16px 14px calc(96px + env(safe-area-inset-bottom));gap:14px}
  .tabs{position:fixed;z-index:10;bottom:0;inset-inline:0;display:grid;grid-template-columns:repeat(5,1fr);background:var(--side);border-top:1px solid var(--line);padding:4px 6px calc(4px + env(safe-area-inset-bottom))}
  .tabs a,.tabs button{display:flex;flex-direction:column;align-items:center;justify-content:center;gap:1px;min-height:52px;border:0;background:none;color:var(--muted);font:600 11.5px/1.6 var(--font);text-decoration:none;cursor:pointer}
  .tabs .ic{width:21px;height:21px}
  .tabs [aria-current],.tabs .on{color:var(--accent)}
  .modal{place-items:end stretch;padding:0}
  .modal-card{width:100%;max-height:90vh;border-radius:16px 16px 0 0;border-width:1px 0 0;padding:14px 16px calc(20px + env(safe-area-inset-bottom))}
  .toasts{bottom:84px;inset-inline:14px}
}
@media (max-width:640px){.form-row{grid-template-columns:minmax(0,1fr)}}
@media (prefers-reduced-motion:no-preference){
  .spin{animation:spin 1s linear infinite}@keyframes spin{to{transform:rotate(360deg)}}
  .flow .lane{animation:flow var(--dur,1.6s) linear infinite}.flow .lane.back{animation-direction:reverse}@keyframes flow{from{background-position-x:0}to{background-position-x:24px}}
  #view>*{animation:rise .28s ease-out both}@keyframes rise{from{opacity:0;transform:translateY(6px)}}
}

.card{background:var(--surface);border:1px solid var(--line);border-radius:var(--r);box-shadow:var(--shadow);padding:18px 20px;display:grid;grid-template-columns:minmax(0,1fr);gap:14px;align-content:start;min-width:0}
.card.flush{padding:0;overflow:hidden}
.card-head{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px 12px}
.cols{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:16px;align-items:start}
.cols.wide-left{grid-template-columns:minmax(0,1.9fr) minmax(0,1fr)}
.cols.three{grid-template-columns:repeat(auto-fit,minmax(min(100%,320px),1fr))}
.v-home .cols{align-items:stretch}
.stack{display:grid;grid-template-columns:minmax(0,1fr);gap:16px;min-width:0}
.grow{flex:1}
.empty{color:var(--muted);text-align:center;justify-items:center;padding:34px 12px}
.badge{font-size:12px;font-weight:600;color:var(--muted);border:1px solid var(--line2);border-radius:6px;padding:0 8px;white-space:nowrap}
.tag-ok{color:var(--ok)}.tag-bad{color:var(--bad)}.tag-warn{color:var(--warn)}

/* headline numbers: one strip */
.figures{display:grid;grid-template-columns:repeat(6,minmax(0,1fr));background:var(--line);border:1px solid var(--line);border-radius:var(--r);box-shadow:var(--shadow);gap:1px;overflow:hidden}
.figures.three{grid-template-columns:repeat(3,minmax(0,1fr))}
.figures.four{grid-template-columns:repeat(4,minmax(0,1fr))}
.fig{background:var(--surface);padding:12px 16px;min-width:0}
.fig span,.fig small{display:block;color:var(--muted);font-size:12.5px;overflow:hidden;text-overflow:ellipsis}
.fig b{display:block;font-size:20px;font-weight:700;line-height:1.55;white-space:nowrap}
.fig.bad small{color:var(--bad)}.fig.warn small{color:var(--warn)}

.notice{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center;border-radius:12px;border:1px solid color-mix(in srgb,var(--bad) 30%,transparent);padding:12px 16px;background:var(--bad-wash)}
.notice.info{border-color:color-mix(in srgb,var(--accent) 30%,transparent)}.notice.warn{border-color:color-mix(in srgb,var(--warn) 30%,transparent)}.notice.ok{border-color:color-mix(in srgb,var(--ok) 30%,transparent)}
.notice.info{background:var(--accent-wash)}.notice.warn{background:var(--warn-wash)}.notice.ok{background:var(--ok-wash)}
.notice>div:first-child{flex:1 1 260px}
.notice h3{color:var(--bad)}.notice.info h3{color:var(--accent)}.notice.warn h3{color:var(--warn)}.notice.ok h3{color:var(--ok)}

.state{display:inline-flex;align-items:center;gap:6px;font-weight:600;font-size:13px;white-space:nowrap}
.state:before{content:"";width:8px;height:8px;border-radius:50%;background:currentColor}
.state.online{color:var(--ok)}.state.degraded{color:var(--warn)}.state.no-reply,.state.down{color:var(--bad)}.state.disabled,.state.checking{color:var(--muted)}.state.switching{color:var(--accent)}
.state.disabled:before{background:none;border:2px solid currentColor}
.proto{display:inline-flex;align-items:center;gap:5px;font-size:13px;font-weight:550;white-space:nowrap}
.proto .ic{width:14px;height:14px;color:var(--second)}
.row .proto{background:var(--second-wash);border-radius:6px;padding:0 8px}

.ring{width:38px;height:38px;flex:none}.ring.big{width:54px;height:54px}.ring.huge{width:92px;height:92px}
.ring circle{fill:none;stroke-width:3.5;stroke:var(--sunken)}.ring .fill{stroke-linecap:round}
.ring.ok .fill{stroke:var(--bar-ok)}.ring.warn .fill{stroke:var(--bar-warn)}.ring.bad .fill{stroke:var(--bar-bad)}.ring.none .fill{stroke:none}
.ring text{font:650 12px var(--font);fill:var(--text)}
.health{display:flex;align-items:center;gap:18px}
.why{display:flex;justify-content:space-between;gap:12px;padding:3px 0}.why b{color:var(--warn)}

.tgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,400px),1fr));gap:16px}
.tun-head{display:flex;align-items:center;gap:10px}
.tun{position:relative;overflow:hidden;transition:border-color .15s,transform .15s}.tun:hover{border-color:var(--line2);transform:translateY(-1px)}
.tun:before{content:"";position:absolute;inset-inline:0;top:0;height:3px;background:var(--bar-none)}.tun.online:before{background:var(--bar-ok)}.tun.degraded:before{background:var(--bar-warn)}.tun.no-reply:before,.tun.down:before{background:var(--bar-bad)}.tun.switching:before{background:var(--accent)}
.tun-name{flex:1;font-size:15.5px;font-weight:700;color:inherit;text-decoration:none;overflow-wrap:anywhere}.tun-name:hover{text-decoration:underline;text-underline-offset:5px}
.tun-sub{color:var(--muted);font-size:13px;display:flex;flex-wrap:wrap;align-items:center;gap:2px 12px}
.tun-title{display:flex;align-items:center;gap:14px;min-width:0}
.tun-foot{display:flex;flex-wrap:wrap;justify-content:space-between;gap:4px 14px;color:var(--muted);font-size:12.5px}
.route{direction:ltr;--tone:var(--line2);display:grid;grid-template-columns:auto minmax(60px,1fr) auto;align-items:center;gap:10px;font-size:12px}
.route.online{--tone:var(--bar-ok)}.route.degraded{--tone:var(--bar-warn)}.route.no-reply,.route.down{--tone:var(--bar-bad)}.route.switching{--tone:var(--accent)}
.route .end{display:flex;align-items:center;gap:9px;line-height:1.45;min-width:0}.route .end b{display:block;font-size:13px}.route .end:last-child{flex-direction:row-reverse;text-align:right}.route .mono{color:var(--muted);font-size:11.5px}
.node-ic{display:grid;place-items:center;width:38px;height:38px;flex:none;border-radius:11px;background:var(--sunken);border:1.5px solid var(--tone);color:var(--text)}
.wire{position:relative;height:36px;display:grid;place-items:center;min-width:0}
.flow{position:absolute;inset:0;display:grid;align-content:center;gap:9px}
.lane{display:block;height:3px;border-radius:3px;background:repeating-linear-gradient(90deg,var(--c) 0 10px,transparent 10px 24px) 0 0/24px 100%}
.lane.up{--c:var(--s2)}.lane.down{--c:var(--s1)}
.route:not(.online):not(.degraded) .lane{animation:none;--c:var(--tone)}
.route.no-reply .lane,.route.down .lane{opacity:.75}
.wire .via{position:relative;display:inline-flex;align-items:center;gap:6px;max-width:100%;background:var(--surface);border:1px solid var(--line2);border-radius:999px;padding:1px 12px;font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.wire .via .ic{width:13px;height:13px;color:var(--second)}

/* the first thing on the dashboard: is everything all right, and where does it run */
.hero{--tone:var(--bar-none);display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.35fr);border:1px solid var(--line);border-radius:18px;background:var(--surface);box-shadow:var(--shadow);overflow:hidden}
.hero.ok{--tone:var(--bar-ok)}.hero.warn{--tone:var(--bar-warn)}.hero.bad{--tone:var(--bar-bad)}.hero.idle{--tone:var(--accent)}
.hero-sum{display:grid;gap:20px;align-content:center;padding:24px 26px;background:radial-gradient(420px 260px at 85% 0,color-mix(in srgb,var(--tone) 18%,transparent),transparent 75%);border-inline-end:1px solid var(--line)}
.hero-title{display:flex;align-items:center;gap:20px}.hero-title h2{font-size:22px;font-weight:800;line-height:1.6}
.pills{display:flex;flex-wrap:wrap;gap:10px}
.pill{display:grid;min-width:104px;flex:1;padding:8px 14px;border-radius:12px;background:var(--surface2);border:1px solid var(--line);color:var(--muted);font-size:12px}
.pill b{color:var(--text);font-size:16px}
.hero-map{display:grid;gap:10px;align-content:center;padding:18px 20px;min-width:0;background-image:radial-gradient(var(--grid) 1px,transparent 1.4px);background-size:18px 18px}
.leg-row{display:grid;gap:10px;padding:12px 14px;border-radius:14px;border:1px solid var(--line);background:var(--surface);color:inherit;text-decoration:none;transition:border-color .15s}
.leg-row:hover{border-color:var(--accent)}
.leg-head{display:flex;align-items:center;gap:10px}.leg-head b{font-size:14.5px}

.kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:16px}
.kpi{--c:var(--accent);position:relative;display:grid;grid-template-columns:auto minmax(0,1fr);gap:4px 12px;padding:16px 18px 40px;border:1px solid var(--line);border-radius:var(--r);background:var(--surface);box-shadow:var(--shadow);overflow:hidden}
.kpi.s1{--c:var(--s1)}.kpi.s2{--c:var(--s2)}.kpi.sec{--c:var(--second)}
.kpi-ic{display:grid;place-items:center;width:38px;height:38px;border-radius:11px;color:var(--c);background:color-mix(in srgb,var(--c) 14%,transparent)}
.kpi-l,.kpi small{display:block;color:var(--muted);font-size:12.5px}.kpi b{display:block;font-size:22px;font-weight:800;line-height:1.5;white-space:nowrap}
.spark{position:absolute;inset-inline:0;bottom:0;width:100%;height:34px;direction:ltr}
.spark .edge{fill:none;stroke:var(--c);stroke-width:1.6;vector-effect:non-scaling-stroke}.spark .area{fill:var(--c);opacity:.12}

.nums{display:grid;grid-template-columns:repeat(auto-fit,minmax(104px,1fr));gap:10px 16px}.tun .nums{grid-template-columns:repeat(3,minmax(0,1fr))}
.m{min-width:0}.m span,.m small{display:block;font-size:12px;color:var(--muted)}.m b{white-space:nowrap}
.strip{direction:ltr;display:flex;gap:2px;height:20px;min-width:0}
.strip i{flex:1;border-radius:2px;background:var(--bar-none)}
.strip i.ok{background:var(--bar-ok)}.strip i.warn{background:var(--bar-warn)}.strip i.bad{background:var(--bar-bad)}.strip i:hover{opacity:.7}

.rows{display:grid}
.row{display:grid;grid-template-columns:38px minmax(0,1.6fr) repeat(3,minmax(76px,.7fr));align-items:center;gap:14px;padding:9px 0;border-top:1px solid var(--line);color:inherit;text-decoration:none}
.row:hover .row-main b{text-decoration:underline;text-underline-offset:4px}
.row-main b{display:block}.row-main span{margin-inline-end:10px}

.filters{display:flex;gap:10px}.filters input{flex:1;min-width:0}.filters select{width:auto;min-width:150px}
.bulk{display:flex;flex-wrap:wrap;align-items:center;gap:10px;padding:10px 16px;border:1px solid var(--accent);border-radius:var(--r);background:var(--accent-wash)}
.fab{position:fixed;z-index:8;bottom:calc(80px + env(safe-area-inset-bottom));inset-inline-end:16px;width:54px;height:54px;border:0;border-radius:16px;background:var(--accent);color:var(--on-accent);align-items:center;justify-content:center;cursor:pointer}
.fab .ic{width:24px;height:24px}

.cmd{direction:ltr;display:flex;gap:10px;align-items:flex-start;background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:9px 11px}
.cmd code{flex:1;min-width:0;overflow-wrap:anywhere;font-size:12px;line-height:1.65;max-height:110px;overflow:auto;user-select:all}
.cmd .btn{min-height:30px;padding:1px 12px;font-size:13px}

.subtabs{display:flex;gap:2px;overflow-x:auto;border-bottom:1px solid var(--line);scrollbar-width:none}
.subtabs a{padding:7px 14px;color:var(--muted);text-decoration:none;font-weight:600;white-space:nowrap;border-bottom:2px solid transparent}
.subtabs a:hover{color:var(--text)}.subtabs a[aria-current]{color:var(--text);border-color:var(--accent)}

.picker{display:grid;gap:14px}
.pick-group{display:grid;gap:7px}.pick-title{display:flex;flex-wrap:wrap;gap:0 10px;align-items:baseline}.pick-title span{color:var(--muted);font-size:12.5px}
.chips{display:flex;flex-wrap:wrap;gap:8px}
.chip{display:inline-flex;align-items:center;gap:6px;min-height:36px;padding:3px 13px;border:1px solid var(--line2);border-radius:999px;background:none;color:inherit;font:inherit;font-weight:550;cursor:pointer}
.chip:hover{border-color:var(--accent)}
.pick-bar{display:flex;flex-wrap:wrap;gap:10px}.pick-bar input{flex:1 1 200px;width:auto}
.dot{width:7px;height:7px;border-radius:50%;background:var(--bar-none);flex:none}.dot.ok{background:var(--bar-ok)}.dot.install{background:var(--bar-warn)}
.picker{container-type:inline-size}
.pk{display:grid;grid-template-columns:minmax(0,1fr);gap:14px;align-items:start}
.pk-list{position:relative;max-height:46vh;overflow:auto;overscroll-behavior:contain;border:1px solid var(--line);border-radius:12px;background:var(--sunken);padding:0 10px 12px}
.pk-group .pick-title{position:sticky;top:0;z-index:1;background:var(--sunken);padding:10px 2px 7px}.pk-none{padding:14px 4px}
.pk-items{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,232px),1fr));gap:6px}
.pitem{display:grid;grid-template-columns:auto minmax(0,1fr) auto auto;align-items:center;gap:9px;min-height:44px;padding:6px 12px;border:1px solid var(--line);border-radius:10px;background:var(--surface);color:inherit;font:inherit;text-align:start;cursor:pointer;transition:border-color .15s,background-color .15s}
.pitem:hover:not(:disabled){border-color:var(--accent)}
.pitem[aria-pressed=true]{border-color:var(--accent);background:var(--accent-wash);box-shadow:inset 0 0 0 1px var(--accent)}
.pitem:disabled{opacity:.42;cursor:default}
.pi-name{display:flex;align-items:center;gap:6px;min-width:0;font-weight:700;font-size:13px}.pi-name .ic{width:13px;height:13px;color:var(--second);flex:none}.pi-name span{direction:ltr;line-height:1.4;overflow-wrap:anywhere}
.pi-net{color:var(--muted);font-size:11.5px}.pi-res{font-size:12px;font-weight:700;white-space:nowrap}.pi-res:empty{display:none}
.pk-detail{display:grid;grid-template-columns:minmax(0,1fr);gap:14px;min-width:0;padding:16px 18px;border-radius:12px;background:var(--sunken)}
.pk-info{display:grid;grid-template-columns:minmax(0,1fr);gap:10px}
.pk-head{display:flex;flex-wrap:wrap;align-items:center;gap:8px}.pk-head h3{display:flex;align-items:center;gap:8px;font-size:18px}
.pk-state{display:inline-flex;align-items:center;gap:6px;color:var(--muted);font-size:12.5px}
.pk-detail .facts{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.pk-detail .facts>div{padding:5px 12px;border-radius:10px;border:1px solid var(--line);background:var(--surface)}.pk-detail .facts dt{font-size:11.5px}.pk-detail .facts dd{font-size:13px;font-weight:650}
.pk-test{display:flex;flex-wrap:wrap;align-items:center;gap:8px 20px;padding:10px 12px;border-radius:10px;border:1px solid var(--line);background:var(--surface)}
.pk-form{display:grid;grid-template-columns:minmax(0,1fr);gap:12px;padding-top:14px;border-top:1px solid var(--line)}
.pk-form .form-row{grid-template-columns:repeat(auto-fit,minmax(min(100%,190px),1fr))}.pk-form .btn.primary{flex:1 1 200px;min-height:44px}
.pk-legend{display:flex;flex-wrap:wrap;align-items:center;gap:6px;margin-top:8px}.pk-legend .dot.install{margin-inline-start:14px}
@container (min-width:760px){.pk{grid-template-columns:minmax(0,1.45fr) minmax(320px,1fr)}.pk-list{max-height:max(480px,calc(100vh - 250px))}}
.facts{margin:0;display:grid;grid-template-columns:auto minmax(0,1fr);gap:5px 18px}.facts dt{color:var(--muted)}.facts dd{margin:0;overflow-wrap:anywhere}
.wizard{list-style:none;margin:0;padding:0 0 4px;display:flex;justify-content:space-between;gap:6px;font-size:12.5px;color:var(--muted)}
.wizard li{display:flex;align-items:center;gap:6px;white-space:nowrap}.wizard i{width:22px;height:22px;border-radius:50%;border:1px solid var(--line2);display:grid;place-items:center;font-style:normal}
.wizard .now{color:var(--text);font-weight:650}.wizard .now i{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}.wizard .done i{border-color:var(--ok);color:var(--ok)}
.order{list-style:none;margin:0;padding:0;display:grid}
.order li{display:flex;align-items:center;gap:10px;min-height:40px;border-bottom:1px solid var(--line)}.order li>i{font-style:normal;color:var(--muted);width:16px}
.line{display:flex;justify-content:space-between;gap:12px;border-top:1px solid var(--line);padding-top:10px}

.steps{list-style:none;margin:0;padding:0}
.steps li{display:grid;grid-template-columns:22px minmax(0,1fr);gap:10px;padding:8px 0;border-bottom:1px solid var(--line)}.steps li:last-child{border:0}
.mark{width:20px;height:20px;border-radius:50%;display:grid;place-items:center;font-size:12px;font-weight:800;margin-top:2px}
.mark.ok{background:var(--ok-wash);color:var(--ok)}.mark.warn{background:var(--warn-wash);color:var(--warn)}.mark.fail{background:var(--bad-wash);color:var(--bad)}.mark.skip{background:var(--sunken);color:var(--muted)}
.mark.run{border:2.5px solid var(--line2);border-top-color:var(--accent)}
.steps small{display:block;color:var(--muted);direction:ltr;text-align:right;font-size:12.5px;overflow-wrap:anywhere}

.chart{position:relative;direction:ltr;width:100%}.chart svg{display:block;width:100%;overflow:visible}
.chart text{font:11px var(--font);fill:var(--muted)}
.hit{fill:transparent}.hit:hover{fill:var(--text);fill-opacity:.06}.hit.flat:hover{fill-opacity:0}
.legend{display:flex;gap:16px;font-size:12.5px}.legend.wrap{flex-wrap:wrap}.legend span{display:flex;align-items:center;gap:6px}
.seg{display:inline-flex;border:1px solid var(--line2);border-radius:8px;overflow:hidden;flex:none}
.seg button{display:grid;place-items:center;border:0;background:none;color:var(--muted);font:inherit;font-size:13px;font-weight:600;padding:3px 12px;min-height:34px;cursor:pointer}
.seg button+button{border-inline-start:1px solid var(--line2)}.seg button[aria-pressed=true]{background:var(--accent-wash);color:var(--accent)}
table{width:100%;border-collapse:collapse;font-size:13.5px}
th{text-align:start;color:var(--muted);font-weight:600;font-size:12.5px;white-space:nowrap}
th,td{padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}
.grid td{vertical-align:middle}.grid th{background:var(--sunken)}.grid tbody tr:hover{background:var(--sunken)}.grid tr:last-child td{border:0}.grid a{color:inherit;text-decoration:none}.grid .off{opacity:.75}
td.n{font-variant-numeric:tabular-nums;white-space:nowrap}
.scroll{overflow-x:auto}
.meter{height:6px;border-radius:3px;background:var(--sunken);overflow:hidden}.meter i{display:block;height:100%;background:var(--accent)}
.meter.warn i{background:var(--bar-warn)}.meter.bad i{background:var(--bar-bad)}
.gauges{display:grid;grid-template-columns:1fr 1fr;gap:12px 20px}.gauge{display:grid;gap:4px;font-size:13px}.gauge>div:first-child{display:flex;justify-content:space-between;gap:8px}

.mini-topo{direction:ltr}.topo{display:block;width:100%;height:210px}
.topo text{font:12px var(--font);fill:var(--muted)}.topo .strong{font-weight:650;fill:var(--text)}
.topo .node rect{fill:var(--sunken);stroke:var(--line2)}.topo .master rect{stroke:var(--accent);stroke-width:1.6}
.topo .tagbox{fill:var(--surface);stroke:var(--line)}.topo .wide{stroke:transparent;stroke-width:22}
.topo-card{position:relative}.topo-wrap{direction:ltr;touch-action:none;cursor:grab}.topo-wrap .topo{height:max(420px,calc(100vh - 230px))}
.topo-wrap .edge,.topo-wrap .node{cursor:pointer}.topo-wrap .edge:hover .tagbox,.topo-wrap .node:hover rect{stroke:var(--accent)}
.topo-tools{position:absolute;top:12px;inset-inline-start:12px;display:grid;gap:6px}.topo-card:fullscreen .topo{height:100vh}

.inc{display:grid;grid-template-columns:minmax(320px,440px) minmax(0,1fr);gap:16px;align-items:start}
.inc-list{max-height:calc(100vh - 260px);min-height:180px;overflow:auto;gap:0}
.inc-item{display:grid;grid-template-columns:10px minmax(0,1fr);gap:12px;padding:12px 16px;border-bottom:1px solid var(--line);color:inherit;text-decoration:none}
.inc-item:last-child{border-bottom:0}.inc-item:hover{background:var(--surface2)}.inc-item[aria-current]{background:var(--accent-wash)}
.inc-item>i{width:9px;height:9px;border-radius:50%;margin-top:8px;background:var(--bar-ok)}.inc-item.down>i{background:var(--bar-bad)}.inc-item.degraded>i{background:var(--bar-warn)}
.inc-item div{display:grid;min-width:0}.inc-item span{overflow-wrap:anywhere}.inc-item small{color:var(--muted);font-size:12px}
.inc-nums .m b{white-space:normal}.inc-side .seg{justify-self:start}
.inc-back{display:none}.stack.tight{gap:8px}.span{direction:ltr;display:flex;justify-content:space-between;color:var(--muted);font-size:12px}.strip.around{height:30px}
.inc-facts{margin:0;padding-inline-start:18px;display:grid;gap:6px}
.events{list-style:none;margin:0;padding:0}
.events li{display:grid;grid-template-columns:10px minmax(0,1fr) auto;gap:12px;padding:11px 0;border-bottom:1px solid var(--line)}.events li:last-child{border:0}
.events i{width:9px;height:9px;border-radius:50%;margin-top:8px;background:var(--bar-none)}
.events .bad i{background:var(--bar-bad)}.events .warn i{background:var(--bar-warn)}.events .ok i{background:var(--bar-ok)}.events .info i{background:var(--accent)}
.events time{color:var(--muted);font-size:12.5px;white-space:nowrap}.events p{color:var(--muted)}
.events.small li{padding:7px 0}.events.small h3{font-weight:550;font-size:13.5px}

.form-row{align-items:start}
textarea{width:100%;padding:9px 12px;border:1px solid var(--line2);border-radius:8px;background:var(--bg);color:var(--text);font:12px/1.5 ui-monospace,Consolas,monospace;resize:vertical}
details summary{cursor:pointer;color:var(--muted)}details[open] summary{margin-bottom:12px}
.form-row.three{grid-template-columns:repeat(3,minmax(0,1fr))}
.pres{display:flex;flex-wrap:wrap;align-items:center;gap:6px 10px}.pres small{color:var(--muted);font-size:12px}
.bench-bar{grid-template-columns:repeat(3,minmax(0,1fr)) auto;align-items:end}.bench-bar>.notice{grid-column:1/-1}.bench-bar>.empty{grid-column:1/-1}.bench-bar .btn{min-height:42px}
.bsum{display:grid;grid-template-columns:minmax(0,2.8fr) repeat(3,minmax(0,1fr));gap:16px}
.bcard{display:grid;gap:4px;align-content:center;min-width:0;padding:16px 20px;border:1px solid var(--line);border-radius:var(--r);background:var(--surface);box-shadow:var(--shadow)}
.bcard.lead{display:flex;flex-wrap:wrap;align-items:center;gap:18px}.bcard .grow{display:grid;gap:2px;min-width:160px}
.bcard b.big{font-size:24px;line-height:1.4}.bcard .spin{width:30px;height:30px}
.bench-tools{flex-wrap:wrap;align-items:center}.bench-tools input{flex:1 1 220px}
.card.flush.bench-card{overflow:clip}
.btable{width:100%;border-collapse:separate;border-spacing:0}
.btable th{position:sticky;top:60px;z-index:2;padding:11px 12px;text-align:start;white-space:nowrap;background:var(--surface);border-bottom:1px solid var(--line2);color:var(--muted);font-size:12px;font-weight:600}
.btable th .key{display:inline-block;margin-inline-end:6px}
.btable td{padding:9px 12px;border-bottom:1px solid var(--line);vertical-align:middle;white-space:nowrap}
.btable tbody tr:last-child td{border-bottom:0}
.btable tbody tr:hover td{background:var(--surface2)}
.btable tbody tr.active td{background:var(--accent-wash)}
.btable tr.off td{opacity:.5}
.btable .c-name{width:21%;white-space:normal}.btable .c-down,.btable .c-up{width:17%;min-width:118px}
.bname{display:flex;align-items:center;gap:12px}.bname b{display:flex;align-items:center;gap:6px}.bname b .ic{width:13px;height:13px;color:var(--second)}.bname small{display:flex;flex-wrap:wrap;gap:0 10px;color:var(--muted);font-size:12px}
.bcell{display:grid;gap:4px}.bcell .track{display:flex;height:6px;border-radius:3px;background:var(--sunken)}.bcell i{display:block;border-radius:3px}.bcell i.a{background:var(--s1)}.bcell i.b{background:var(--s2)}
.btable .c-when{color:var(--muted);font-size:12px}
.btable .c-msg{white-space:normal;color:var(--muted)}.btable .c-msg .spin{display:inline-block;margin-inline-end:8px;vertical-align:middle}.btable .c-msg.idle{font-size:12.5px;opacity:.7}
.btable .c-act>div{display:flex;justify-content:flex-end;gap:6px}.btable .c-act .btn{min-width:78px}.btn.use{border-color:var(--accent);color:var(--accent)}
.btn.small{min-height:30px;padding:1px 13px;font-size:13px}.testline{display:inline-flex;align-items:center;gap:10px;white-space:nowrap}.testline a{font-weight:600;text-decoration:none}
.chan{display:flex;flex-wrap:wrap;align-items:center;gap:10px 16px;padding:10px 0;border-top:1px solid var(--line)}
.checks{display:grid;grid-template-columns:repeat(auto-fill,minmax(190px,1fr));gap:6px 14px}
.tall{max-height:420px;overflow:auto}.qr-row{display:flex;flex-wrap:wrap;gap:18px;align-items:center}.qr{width:190px;height:190px;border-radius:8px;flex:none}.qr-row .stack{flex:1 1 200px}
.cmd code{white-space:pre-wrap}.tag-none{color:var(--muted)}
@media (max-width:1240px){.figures{grid-template-columns:repeat(3,minmax(0,1fr))}.kpis{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media (max-width:1180px){.hero{grid-template-columns:minmax(0,1fr)}.hero-sum{border-inline-end:0;border-bottom:1px solid var(--line)}}
@media (max-width:1060px){.cols,.cols.wide-left{grid-template-columns:minmax(0,1fr)}}
@media (max-width:1060px){.inc{grid-template-columns:minmax(0,1fr)}.inc-list{max-height:none}.inc .inc-side+.stack{display:none}.inc.one .inc-side{display:none}.inc.one .inc-side+.stack{display:grid}.inc.one .inc-back{display:block}.inc:not(.one) .inc-item[aria-current]{background:none}}
@media (max-width:860px){.chip{min-height:42px}.pitem{min-height:48px}.filters{flex-wrap:wrap}.filters input{flex-basis:100%}.filters select{flex:1;min-width:0}.seg button{min-height:40px}.bench-tools .seg{flex:1 1 100%}.bench-tools .seg button{flex:1}}
@media (max-width:640px){
  .kpis{gap:10px}.kpi{grid-template-columns:minmax(0,1fr);padding:12px 13px 36px}.kpi-ic{width:32px;height:32px}.kpi b{font-size:18px}
  .hero-sum{padding:18px 16px}.hero-map{padding:12px}.hero-title{gap:14px}.hero-title h2{font-size:18px}.pill{min-width:90px;padding:6px 10px}.pill b{font-size:14px}
  .route{gap:6px}.route .node-ic{display:none}.wire .via{padding:1px 8px;font-size:11.5px}
  .figures{grid-template-columns:1fr 1fr}.figures.four{grid-template-columns:1fr 1fr}.figures.three{grid-template-columns:repeat(3,minmax(0,1fr))}.fig{padding:10px 13px}.fig b{font-size:17px}
  .card{padding:14px}.card.flush{padding:0}.nums{grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}.m b{font-size:13.5px}
  .row{grid-template-columns:38px minmax(0,1fr) auto}.row .m:nth-child(n+4){display:none}
  .wizard span{display:none}.wizard .now span{display:inline}
  .tun-head .state{order:3}.strip{gap:1px}
  .events li{grid-template-columns:10px minmax(0,1fr)}.events time{grid-column:2}
  .form-row.three{grid-template-columns:minmax(0,1fr)}
  .testline .btn.small{min-height:40px}
  table.cards,table.cards tbody,table.cards tr,table.cards td{display:block}
  table.cards thead{display:none}
  table.cards tr{padding:12px 0;border-bottom:1px solid var(--line)}table.cards tr:last-child{border:0}
  table.cards td{border:0;padding:3px 0;white-space:normal}
  table.cards td[data-label]{display:flex;justify-content:space-between;align-items:baseline;gap:12px}
  table.cards td[data-label]::before{content:attr(data-label);color:var(--muted);font-size:12.5px}
  table.cards td.act:empty{display:none}table.cards td .btn{width:100%;min-height:40px;margin-top:6px}
}
@media (max-width:1100px){
  .bsum{grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}.bcard.lead{grid-column:1/-1}.bcard{padding:12px 14px}.bcard b.big{font-size:20px}
  .btable,.btable tbody{display:block}.btable thead{display:none}
  .btable tr{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px 12px;align-items:center;padding:14px;border-bottom:1px solid var(--line)}
  .btable tbody tr:last-child{border:0}
  .btable tbody tr.active{background:var(--accent-wash)}
  .btable tbody tr td{display:block;width:auto;min-width:0;padding:0;border:0;background:none}
  .btable td[data-label]::before{content:attr(data-label);display:block;color:var(--muted);font-size:11.5px}
  .btable tbody tr .c-name{grid-column:1/4;width:auto}
  .btable tbody tr .c-act{grid-column:4;grid-row:1}.btable .c-act>div{flex-direction:column}.btable .c-act .btn{width:100%;min-width:0;min-height:40px}
  .btable tbody tr .c-down,.btable tbody tr .c-up{grid-column:span 2;width:auto;min-width:0}
  .btable tbody tr .c-msg{grid-column:1/-1}.btable tbody tr .c-msg.idle,.btable tbody tr .c-when{display:none}
}
@media (max-width:860px){.bench-bar{grid-template-columns:minmax(0,1fr)}.btable .c-act .btn{min-height:44px}}
.field.off{opacity:.55}.grid-fields{display:grid;gap:12px;grid-template-columns:repeat(auto-fill,minmax(190px,1fr))}
pre.code{direction:ltr;text-align:left;margin:0;padding:12px;border:1px solid var(--line);border-radius:8px;overflow:auto;max-height:55vh;font-size:12px;line-height:1.6;white-space:pre-wrap;overflow-wrap:anywhere}
.share-list{display:grid}.share-row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:8px 0;border-bottom:1px solid var(--line)}
input.short{width:76px;flex:none}
pre.output{direction:ltr;text-align:left;background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:10px 12px;max-height:340px;overflow:auto;font-size:12px;line-height:1.7;white-space:pre-wrap;overflow-wrap:anywhere}
.btn.lang{font-weight:650;font-size:13px}
""".encode()),
    "app.js": ("application/javascript; charset=utf-8", r"""(function () {
"use strict";
const EN = {"در یک ساعت گذشته چند بار عوض شده است. تا {} دیگر خودکار عوض نمی‌شود.":"It has been changed several times in the last hour. No automatic change for another {}.","تغییر خودکار موقتاً متوقف شد تا تانل پشت سر هم عوض نشود":"Automatic changes are paused so the tunnel does not keep switching","تغییر خودکار موقتاً متوقف شد":"Automatic changes paused","تانل «{}»: تغییر خودکار موقتاً متوقف شد":"Tunnel “{}”: automatic changes paused","ساخت دوباره‌ی خودکار موقتاً متوقف است؛ در ۱۵ دقیقه چند بار انجام شده":"Automatic rebuilding is paused; it ran several times in 15 minutes","همین تانل دوباره ساخته شد، بدون تغییر نوع":"The same tunnel was built again, without changing its type","تانل بعد از ساخت دوباره جواب داد":"The tunnel answered after being rebuilt","ساخت دوباره‌ی همین تانل کافی نبود":"Rebuilding the same tunnel was not enough","تانل «{}»: هیچ مسیر قابل دسترسی پیدا نشد":"Tunnel “{}”: no reachable path found","همه‌ی نوع‌های آماده آزمایش شدند و هیچ‌کدام جواب نداد.":"Every ready type was tested and none answered.","بسته‌های بزرگ از تانل رد نمی‌شوند":"Large packets do not get through the tunnel","بعضی سایت‌ها و دانلودها گیر می‌کنند. در «پیکربندی» تانل «تنظیم خودکار MTU» را بزنید.":"Some sites and downloads stall. Press “Tune MTU automatically” in the tunnel's settings.","پینگ کوچک داخل تانل جواب می‌دهد ولی بسته‌ی {} بایتی رد نمی‌شود":"Small pings answer inside the tunnel, but a {}-byte packet does not get through","به بن‌بست خوردن خودترمیمی":"Self-healing stuck","بسته‌ی بزرگ رد نمی‌شود":"Large packets do not get through","خودترمیمی":"Self-healing","حداکثر تغییر خودکار در یک ساعت":"Most automatic changes per hour","وقتی تانل قطع شود، اول همان تانل دوباره ساخته می‌شود؛ اگر کافی نبود پشتیبان‌ها آزمایش می‌شوند؛ اگر هیچ‌کدام جواب نداد، خبرتان می‌کند.":"When the tunnel goes down, the same tunnel is rebuilt first; if that is not enough, backups are tested; if none answers, you are told.","تغییر خودکار در یک ساعت گذشته":"Automatic changes in the last hour","تلاش خودکار بعدی:":"Next automatic try:","دیگر":"from now","الان دوباره امتحان کن":"Try again now","دوباره امتحان می‌شود":"Trying again","({} قطع)":"({} down)","(همین تانل)":"(this tunnel)","+ {}":"+ {}",". تمدید خودکار ندارد.":". It does not renew itself.",". خودش تمدید می‌شود.":". It renews itself.","45.0.2.2 یا example.com":"45.0.2.2 or example.com","Backhaul (هفت ترنسپورت)":"Backhaul (seven transports)","Backhaul Premium (UTCPMUX، UWSMUX، TCPTUN، FAKETCPTUN) سورس عمومی ندارد و پشتیبانی نمی‌شود.":"Backhaul Premium (UTCPMUX, UWSMUX, TCPTUN, FAKETCPTUN) has no public source and is not supported.","Backhaul «همه‌ی پورت‌ها» ندارد؛ اول در تنظیمات تانل فهرست پورت‌ها را بنویسید":"Backhaul has no \"all ports\"; first write the port list in the tunnel settings","Backhaul فقط وقتی پنل روی سرور ایران است":"Backhaul works only when the panel is on the Iran server","این پروتکل فهرست پورت می‌خواهد؛ «all» ندارد.":"This protocol needs a port list; it has no \"all\".","تانل‌ها وصل‌اند، ولی باید بررسی شوند":"Tunnels are up, but something needs a look","Dial Timeout (ثانیه)":"Dial Timeout (seconds)","GRE در لایه‌ی ۲؛ برای مسیرهایی که GRE معمولی را بد مدیریت می‌کنند.":"GRE at layer 2; for paths that handle plain GRE badly.","GRE روی مسیری که فقط UDP را عبور می‌دهد (FOU).":"GRE over a path that only passes UDP (FOU).","Heartbeat (ثانیه)":"Heartbeat (seconds)","MTU از {} به {} تغییر کرد":"MTU changed from {} to {}","MTU فعلی":"Current MTU","MTU فعلی ({}) بهترین مقدار است":"The current MTU ({}) is the best value","OpenVPN نصب نشد؛ دستور apt-get install openvpn را روی سرور بزنید":"OpenVPN was not installed; run apt-get install openvpn on the server","Pool زودتر و بیشتر بزرگ می‌شود.":"The pool grows sooner and further.","Retry Interval (ثانیه)":"Retry Interval (seconds)","SHA-256 تأیید شد":"SHA-256 verified","SHA-256 نمی‌خواند":"SHA-256 does not match","TCP KeepAlive (ثانیه)":"TCP KeepAlive (seconds)","TCP داخل TCP روی مسیری که بسته گم می‌کند کند می‌شود.":"TCP inside TCP gets slow on a path that drops packets.","TLS واقعی نیست و بازرسی دقیق آن را می‌شناسد.":"It is not real TLS, and careful inspection recognises it.","VPS کوچک؛ حافظه و اتصال کمتر.":"Small VPS; less memory and fewer connections.","WebSocket برای اتصال‌های زیاد.":"WebSocket for many connections.","WebSocket داخل TLS برای اتصال‌های زیاد.":"WebSocket inside TLS for many connections.","WebSocket داخل TLS.":"WebSocket inside TLS.","WireGuard داخل QUIC؛ برای مسیرهای پرتأخیر.":"WireGuard inside QUIC; for high-latency paths.","WireGuard داخل TLS، وب‌سوکت و بقیه":"WireGuard inside TLS, WebSocket and the others","WireGuard داخل وب‌سوکت امن؛ برای مسیرهایی که فقط ترافیک وب را عبور می‌دهند.":"WireGuard inside a secure WebSocket; for paths that only pass web traffic.","WireGuard داخل یک اتصال TLS با GOST؛ برای مسیرهایی که UDP بسته است.":"WireGuard inside a TLS connection made by GOST; for paths where UDP is blocked.","WireGuard و انواع wg":"WireGuard and the wg types","WireGuard که GOST آن را حمل می‌کند":"WireGuard carried by GOST","{} ({} هشدار مشابه در این فاصله فرستاده نشد)":"{} ({} similar alerts were not sent in this time)","{} (پروتکل {})":"{} (protocol {})","{} آدرس در {} ms":"{} addresses in {} ms","{} تا {}":"{} to {}","{} تانل":"{} tunnels","{} تانل انتخاب شده":"{} tunnels selected","{} ثانیه":"{} s","{} ثانیه پیش":"{} s ago","{} دارای اختلال":"{} degraded","{} دقیقه":"{} min","{} روز":"{} d","{} ساعت و {} دقیقه":"{} h {} min","{} ساعت{}":"{} h{}","{} قطع":"{} down","{} هم جواب نداد":"{} did not answer either","{} وصل نشد":"{} did not connect","{} وصل نشد؛ به {} برگشت":"{} did not connect; back to {}","{} پیش":"{} ago","{}: عددی بین {} و {}":"{}: a number from {} to {}","{}:۰۰":"{}:00","{}، {}":"{}, {}","{}، از {}":"{}, since {}","{}، در انتظار اتصال":"{}, waiting for a connection","{}٪ از بسته‌ها گم شد":"{}% of packets lost","{}٪ بسته‌ها گم می‌شود":"{}% of packets are lost","{}٪ سقف ترافیک ماهانه مصرف شد":"{}% of the monthly traffic limit used","،":",","، آخرین نسخه:":", latest version:","، اعتبار تا":", valid until","، تا":", until","، خاموش":", off","، میانگین {} ms، نوسان {} ms":", average {} ms, jitter {} ms","، نسخه‌ی":", version","، نسخه‌ی جدید:":", new version:","، پورت‌ها:":", ports:","؛ روی سرور مقابل هم پاک می‌شود.":"; it is removed on the other server too.","آخرین ارسال ناموفق بود: {}":"The last send failed: {}","آخرین استفاده":"Last used","آخرین راه: داده داخل پرس‌وجوی DNS می‌رود. با دامنه‌ای که NS آن سرور خارج است، از DNS داخلی هم رد می‌شود.":"The last resort: data travels inside DNS queries. With a domain whose NS is the Foreign server, it also passes through the local DNS.","آخرین رویدادها":"Latest events","آخرین فعالیت":"Last activity","آخرین ورود":"Last sign-in","آخرین پشتیبان کامل نشد":"The last backup did not finish","آدرس":"URL","آدرس درست نیست:":"Invalid address:","آدرس رله درست نیست: IPv4 یک سرور سوم، حداکثر سه رله پشت هم":"Invalid relay address: the IPv4 of a third server, at most three relays in a row","آدرس سرویس":"Service URL","آدرس موضوع":"Topic URL","آدرس وب‌هوک":"Webhook URL","آدرس پایه:":"Base URL:","آدرس‌های یک نام دامنه":"Addresses of a domain name","آزمایشی":"Experimental","آماده":"Ready","آماده نیست":"Not ready","آپتایم ۲۴ ساعت":"24-hour uptime","آپتایم ۷ روز":"7-day uptime","آپدیت این سرور":"Update this server","آپدیت به {}":"Update to {}","آپدیت سرور مقابل":"Update the other server","آپدیت شروع شد؛ پنل حدود یک دقیقه‌ی دیگر دوباره باز می‌شود":"Update started; the panel opens again in about a minute","آپدیت هست":"update available","آیا یک پورت باز است و چقدر طول می‌کشد":"Whether a port is open and how long it takes","آی‌پی":"IP","آی‌پی رله را بنویسید؛ حداکثر سه رله با فاصله از هم":"Enter the relay IP; at most three relays, separated by spaces","آی‌پی سرور خارج (اختیاری)":"Foreign server IP (optional)","آی‌پی سرور خارج معتبر نیست":"The Foreign server IP is not valid","آی‌پی سرور رله":"Relay server IP","ابتدای اتصال را شبیه یک درخواست HTTP می‌کند؛ سبک‌تر از وب‌سوکت.":"Makes the start of the connection look like an HTTP request; lighter than WebSocket.","ابزار":"Tool","ابزار WireGuard نصب نشد؛ دستور apt-get install wireguard-tools را روی سرور بزنید":"The WireGuard tools were not installed; run apt-get install wireguard-tools on the server","ابزار دیگری در حال اجراست؛ چند ثانیه بعد دوباره بزنید":"Another tool is running; try again in a few seconds","ابزار شبکه":"Network tools","ابزار ناشناخته است":"Unknown tool","اتصال":"Connection","اتصال TCP داخل تانل":"TCP connection inside the tunnel","اتصال UDP داخل تانل":"UDP connection inside the tunnel","اتصال همه‌ی تانل‌ها چند ثانیه قطع می‌شود.":"All tunnels drop for a few seconds.","اتصال هم‌زمان زیاد.":"Many connections at the same time.","اتصال‌ها":"Connections","اتصال‌های آماده از سرور خارج. خود Backhaul در شلوغی آن را بیشتر می‌کند.":"Connections kept ready by the Foreign server. Backhaul itself adds more when busy.","اتصال‌های تازه الان به:":"New connections now go to:","اتصال‌های فعال":"Active connections","اتصال‌هایی که می‌توانند هم‌زمان منتظر بمانند.":"Connections that may wait at the same time.","اجرا":"Run","اجرا کنید:":"run:","اجرا کنید؛ تانل همین‌جا ظاهر می‌شود.":"server; the tunnel appears here.","اجرای تست کامل":"Run the full test","اجرای دوباره‌اش امن است: سرور را آپدیت و به پنل وصل می‌کند. پورت‌ها و نام تانل عوض نمی‌شوند.":"Running it again is safe: it updates the server and connects it to the panel. Ports and the tunnel name do not change.","ادامه":"Continue","ارتباط با پنل برقرار نشد.":"Could not reach the panel.","ارتباط با پنل قطع است":"The connection to the panel is lost","ارتباط با پنل قطع است؛ اطلاعات این صفحه مال {} است.":"The connection to the panel is lost; this page shows data from {}.","ارتباط سرور مقابل با پنل وسط تست قطع شد":"The other server lost the panel during the test","ارسال":"Upload","ارسال نشد: {}":"Not sent: {}","ارسال پیام آزمایشی":"Send a test message","از":"of","از TCP ساده کندتر است و پورت SSH خود سرور را نمی‌توان به آن داد.":"Slower than plain TCP, and the server's own SSH port cannot be used for it.","از آی‌پی {} با نام کاربری «{}»":"From IP {} with user name \"{}\"","از اندازه‌گیری‌های چند دقیقه‌ی گذشته حساب می‌شود.":"Calculated from the measurements of the last few minutes.","از تنظیمات پنل آپدیت کنید.":"Update from the panel settings.","از مخزن سیستم‌عامل":"From the system repository","از کجا":"From","استفاده":"Usage","اضافه می‌شود":"Will be added","اضطراری":"Emergency","اعتبار":"Validity","اعتبار تا":"Valid until","اعلانی نیست.":"No notifications.","اعلان‌ها":"Notifications","اعمال":"Apply","اعمال روی هر دو سرور":"Apply on both servers","افزودن":"Add","افزودن سرور":"Add server","افزودن سرور {}":"Add a {} server","افزودن پروتکل به فهرست...":"Add a protocol to the list...","افزودن پشتیبان":"Add backup","افزودن کاربر":"Add user","الگوی ترافیک آن شناخته‌شده است و ممکن است در مسیر فیلتر شود.":"Its traffic pattern is well known and may be filtered on the path.","امتیاز سلامت":"Health score","امتیاز سلامت {}":"Health score {}","امروز {}":"Today {}","امنیت":"Security","امنیت اتصال":"Connection security","انتخاب {}":"Select {}","انتخاب اول چند بار پشت سر هم آزمایش شد و دوباره سالم است.":"The first choice was tested several times in a row and is healthy again.","انتقال":"Transport","انتقال مقاوم KCP برای مسیرهایی که بسته زیاد گم می‌شود.":"The loss-tolerant KCP transport, for paths that drop many packets.","انجام شد":"Done","اندازه":"Size","اندازه‌گیری جواب نداد؛ MTU تغییر نکرد":"Measuring failed; the MTU was not changed","اندازه‌گیری شروع شد":"Measuring started","اندازه‌گیری‌شده":"Measured","اندازه‌ی بسته (MTU)":"Packet size (MTU)","اندازه‌ی بسته و نسخه":"Packet size and version","اندازه‌ی هر قاب (بایت).":"Size of each frame (bytes).","انصراف":"Cancel","اول آی‌پی رله را بنویسید":"Enter the relay IP first","اول دستور اتصال را یک بار روی سرور مقابل اجرا کنید":"First run the join command once on the other server","اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید":"Update the other server from the \"Nodes\" page first","اول ماه بعد خودکار فعال می‌شود.":"It is enabled again on the first of next month.","اول یک سرور اضافه کنید.":"Add a server first.","اولویت انتخاب":"Selection priority","اپراتور":"Operator","اگر اسکن نشد، این کلید را دستی وارد کنید:":"If you cannot scan it, type this key:","اگر این را می‌بینید، این کانال کار می‌کند.":"If you see this, this channel works.","اگر تانل هنوز کار می‌کند، فقط مدیریت از راه دور قطع است.":"If the tunnel still works, only remote management is lost.","اگر تلگرام از ایران بسته باشد، پیام از سرور خارجِ وصل به پنل فرستاده می‌شود.":"If Telegram is blocked from Iran, the message is sent from a Foreign server connected to the panel.","اگر خالی باشد، سرور هنگام اجرای دستور خودش معرفی می‌شود.":"If empty, the server introduces itself when it runs the command.","اگر مسیر ایران به خارج بسته است ولی هر دو به یک سرور سوم وصل می‌شوند، تانل را از آن رد کنید. رله چیزی را باز نمی‌کند و ذخیره نمی‌کند.":"If the path from Iran to Foreign is blocked but both can reach a third server, pass the tunnel through it. The relay opens and stores nothing.","اگر مسیر پروتکل فعلی بسته شد، عوضش کن":"If the current protocol's path is blocked, replace it","اگر هشدار هنوز هست، صفحه را ببندید و دوباره باز کنید.":"If the warning is still there, close the page and open it again.","ایران":"Iran","ایران به خارج":"Iran to Foreign","ایران به خارج وصل شود":"Iran connects to Foreign","ایران ←":"Iran ←","ایمیل":"Email","این آدرس مجاز نیست":"This address is not allowed","این آدرس‌ها هیچ‌وقت وصل نمی‌شوند.":"These addresses can never connect.","این بررسی حدود ۱۵ ثانیه طول می‌کشد.":"This check takes about 15 seconds.","این تانل از رله‌ی {} می‌گذرد: روشن بودن رله و دستور mdtun relay-list روی آن را هم بررسی کنید.":"This tunnel goes through relay {}: also check that the relay is on, with mdtun relay-list on it.","این تانل از پنل سرور مستر مدیریت می‌شود":"This tunnel is managed from the master server's panel","این تانل از پنل سرور مستر مدیریت می‌شود.":"This tunnel is managed from the master server's panel.","این تست فقط از همین سرور انجام شد. برای تست سرعت، UDP و مسیر کاربر، دستور اتصال را یک بار روی سرور مقابل اجرا کنید.":"This test ran from this server only. For speed, UDP and the user path, run the join command once on the other server.","این تنظیمات فقط برای تانل‌های Backhaul است":"These settings are only for Backhaul tunnels","این دستور را روی سرور {} با دسترسی root اجرا کنید:":"Run this command on the {} server as root:","این سرور":"This server","این سرور (پنل)":"This server (panel)","این سرور {} و سرور {} {} است؛ نود باید خودکار هماهنگ شود.{}":"This server is {} and server {} is {}; the node should follow automatically.{}","این سرور اینترنت دارد ولی آی‌پی مقابل جواب نمی‌دهد: سرور خاموش است، آی‌پی فیلتر شده، یا پینگ آن بسته است.":"This server has internet but the other IP does not answer: the server is off, the IP is filtered, or its ping is blocked.","این سرور باید چند ثانیه از اینترنت در دسترس و آزاد باشد. آدرس سرور در فهرست عمومی گواهی‌ها ثبت می‌شود؛ مسیر مخفی پنل نه.":"must be free and reachable from the internet for a few seconds. The server address is listed in the public certificate logs; the panel's secret path is not.","این سرور به مرجع گواهی (Let's Encrypt) نمی‌رسد: {}":"This server cannot reach the certificate authority (Let's Encrypt): {}","این سرور به پنل گزارش نمی‌دهد":"This server does not report to the panel","این فایل از روی سرور پاک می‌شود.":"This file is removed from the server.","این فایل رمزدار است؛ رمز آن را وارد کنید":"This file is encrypted; enter its password","این فایل پشتیبان SUTAW نیست":"This is not a SUTAW backup file","این فایل پشتیبان نیست":"This file is not a backup","این فهرست مربوط به همین سرور است. نسخه‌ی GOST، Backhaul، BackPack، Xray، udp2raw، FRP، rathole و Hysteria ثابت است و فقط فایلی با همان SHA-256 پذیرفته می‌شود. نصب بدون اینترنت گیت‌هاب: فایل را روی سرور کپی کنید و":"This list is for this server only. The GOST, Backhaul, BackPack, Xray, udp2raw, FRP, rathole and Hysteria versions are fixed and only a file with the same SHA-256 is accepted. Installing without GitHub access: copy the file to the server and run","این ماه":"This month","این ماه، به تفکیک تانل":"This month, by tunnel","این مرجع برای آی‌پی گواهی نمی‌دهد":"This authority does not issue certificates for IPs","این مرجع روش بررسی لازم را ندارد":"This authority does not offer the needed check","این نام کاربری وجود دارد":"This user name exists","این وضعیت از":"In this state since","این پشتیبان از سروری با آی‌پی {} گرفته شده است؛ سرورهای مقابل باید دوباره وصل شوند.":"This backup was taken from a server with IP {}; the other servers must be connected again.","این پشتیبان از نسخه‌ی جدیدتر {} است؛ اول این سرور را آپدیت کنید.":"This backup is from a newer version {}; update this server first.","این پشتیبان برای سرور ایران است، نه خارج":"This backup is for an Iran server, not a Foreign one","این پشتیبان برای سرور خارج است، نه ایران":"This backup is for a Foreign server, not an Iran one","این پشتیبان پیدا نشد":"This backup was not found","این پورت برای SSH، پنل یا استثناها رزرو است: {}":"This port is reserved for SSH, the panel or the exclusions: {}","این کاربر پیدا نشد":"This user was not found","این کانال پیدا نشد":"This channel was not found","این کد فقط برای همان سرور است و اجرای دوباره‌اش امن است.":"This code is only for that server, and running it again is safe.","این کدهای بازیابی را همین حالا جای امن نگه دارید؛ دیگر نشان داده نمی‌شوند. اگر گوشی گم شد، هر کد یک بار به جای کد برنامه کار می‌کند.":"Keep these recovery codes somewhere safe now; they are not shown again. If you lose your phone, each code works once instead of the app code.","این گواهی منقضی شده است":"This certificate has expired","اینترنت بین‌الملل سرور {} احتمالاً قطع است":"The {} server's international internet is probably down","با تنظیمات تازه تانل جواب نداد؛ تنظیمات قبلی برگشت":"The tunnel did not answer with the new settings; the old ones are back","با دسترسی root اجرا کنید:":"run as root:","با ذخیره، همه‌ی تانل‌ها چند لحظه دوباره راه‌اندازی می‌شوند.":"Saving restarts all tunnels for a moment.","با ساختن تانل، تانل‌های دیگر چند ثانیه دوباره راه‌اندازی می‌شوند.":"Creating a tunnel restarts the other tunnels for a few seconds.","با فاصله جدا کنید:":"Separate with spaces:","با هر سرویس سازگار با S3 کار می‌کند. رمز فایل‌ها باید روشن باشد.":"Works with any S3-compatible service. File encryption must be on.","با هشدار":"With warnings","با همین سرور":"Including this server","با وصل شدن اولین سرور، ترافیک اینجا می‌آید.":"Traffic appears here once the first server connects.","بار پردازنده":"CPU load","بازه،":"a range,","بازگشت":"Return","بازیابی":"Recovery","بازیابی از فایل":"Restore from file","بازیابی شد":"Restored","باطل کردن":"Revoke","باطل کردن توکن":"Revoke token","بالاتر":"Move up","باکت":"Bucket","بخشی از سیستم‌عامل":"Part of the operating system","بخش‌های تانل":"Tunnel sections","بخش‌های تنظیمات":"Settings sections","بخش‌های پنل":"Panel sections","بدترین سلامت اول":"Worst health first","بدون تغییر":"Unchanged","بدون رمز":"No password","بدون رمزنگاری":"No encryption","بدون سقف":"No limit","بدون قطعی":"No outages","بدون پاسخ":"No reply","بدون پشتیبان":"No backup","بدون گزارش":"Not reporting","بر اساس آی‌پی کاربر":"By user IP","برای":"For","برای UDP معنی ندارد":"Not meaningful for UDP","برای این آی‌پی از قبل تانل وجود دارد":"A tunnel for this IP already exists","برای این کار یک تانل دیگر به سرور خارج دوم بسازید.":"For this, create another tunnel to a second Foreign server.","برای تست، دستور اتصال را یک بار روی آن اجرا کنید.":"To test, run the join command once on it.","برای تشخیص دقیق و تغییر خودکار نوع تانل، دستور اتصال این تانل را یک بار روی سرور مقابل اجرا کنید.":"For an exact diagnosis and automatic switching, run this tunnel's join command once on the other server.","برای فرستادن پشتیبان به بیرون از سرور، اول رمز پشتیبان را تعیین کنید":"To send backups off this server, set a backup password first","برای مقایسه، سرور مقابل باید به پنل وصل باشد؛ دستور اتصال را یک بار روی آن اجرا کنید":"To compare, the other server must be connected to the panel; run the join command once on it","برای وقتی که مسیرهای معمول فیلتر شده‌اند":"For when the usual routes are filtered","برای گرفتن گواهی، پورت 80 یا 443 این سرور باید چند ثانیه آزاد باشد. الان هر دو دست تانل یا برنامه‌ی دیگری است":"To get a certificate, port 80 or 443 of this server must be free for a few seconds. Both are now held by the tunnel or another program","بررسی":"Review","بررسی دوباره":"Check again","بررسی شد":"Checked","بررسی نسخه‌ی جدید":"Check for a new version","بررسی و رفع":"Diagnose and fix","برنامه و رمز":"Schedule and password","برنامه‌ای که از «{}» استفاده می‌کند دیگر به پنل دسترسی ندارد.":"The program that uses \"{}\" will lose access to the panel.","برنامه‌ای گوش نمی‌دهد":"No program is listening","برگشت به مسیر مستقیم":"Back to the direct route","برگشت به پروتکل اصلی":"Return to the primary protocol","برگشت به گواهی خودامضا":"Back to the self-signed certificate","بزرگ‌تر":"Zoom in","بزرگ‌ترین بسته‌ای که سالم می‌رسد":"The largest packet that arrives whole","بزرگ‌ترین بسته‌ای که سالم می‌رسد: {} بایت":"Largest packet that arrives whole: {} bytes","بسازید، یک پیام به آن بدهید و شناسه‌ی خودتان را از":", send it a message and get your id from","بستن":"Close","بسته به تنظیمات":"Depends on settings","بسته‌ها به سرور {} می‌رسند ولی مسیر برگشت بسته است. نوع تانل باید عوض شود.":"Packets reach the {} server but the way back is blocked. The tunnel type must be changed.","بسته‌ها رد و بدل می‌شوند ولی پینگ داخل تانل جواب ندارد":"Packets flow but ping inside the tunnel gets no answer","بسته‌های {} از {} به {} نمی‌رسند":"{} packets do not get from {} to {}","بسته‌های کوچک بدون مکث فرستاده می‌شوند.":"Small packets are sent without delay.","بسیار کند و بدون رمزنگاری است. پورت 53 سرور شنونده باید آزاد و از بیرون باز باشد.":"Very slow and not encrypted. Port 53 of the listening server must be free and open from outside.","بعد از ذخیره، این کاربر باید دوباره وارد شود.":"After saving, this user has to sign in again.","بعد از رمز، کد برنامه‌ی گوشی هم پرسیده می‌شود. کد بازیابی باقی‌مانده:":"After the password, the code from your phone app is also asked. Recovery codes left:","بعداً با یک کلیک عوض می‌شود، و اگر این پروتکل در مسیر بسته شود پنل خودش پروتکل دیگری را آزمایش و جایگزین می‌کند.":"You can change it later with one click, and if this protocol gets blocked the panel tests another one and switches by itself.","بله":"Yes","به ایران":"To Iran","به باز بودن UDP نیاز دارد و CPU زیادی می‌گیرد.":"Needs UDP to be open and uses a lot of CPU.","به ترتیب نام":"By name","به جز تلگرام، کانالی ساخته نشده است.":"No channel other than Telegram yet.","به خارج":"To Foreign","به پورت {} وصل نشد":"Could not connect to port {}","بگیرید.":".","بیشتر":"More","بیشتر از حدی که در هشدارها تعیین شده است.":"Above the limit set in the alerts.","بیشترین تاخیر اول":"Highest latency first","بیشترین سرعت":"Maximum speed","بیشترین سرعت، بدون رمزنگاری":"Fastest, not encrypted","بیشترین پایداری":"Maximum stability","بیننده":"Viewer","بیننده فقط می‌بیند. اپراتور تست و توقف و تغییر پروتکل هم دارد. مدیر تانل و پورت و هشدار را هم مدیریت می‌کند. کاربران، توکن‌ها و پشتیبان فقط با مالک است.":"A viewer only looks. An operator can also test, stop and change protocols. An admin also manages tunnels, ports and alerts. Users, tokens and backups belong to the owner only.","تأخیر زیاد؛ Buffer بزرگ‌تر و حافظه‌ی بیشتر.":"High latency; bigger buffers and more memory.","تأخیر، نوسان و گم شدن بسته (ده بسته)":"Delay, jitter and packet loss (ten packets)","تأیید":"Confirm","تا":"to","تاخیر":"Latency","تاخیر بیشتر از (ms)":"Latency above (ms)","تاخیر بیشتر از معمول":"Latency above normal","تاخیر زیاد":"High latency","تاخیر ۷ روز گذشته":"Latency over the last 7 days","تانل":"Tunnel","تانل UDP با سربرگ GUE؛ جایگزین FOU.":"A UDP tunnel with a GUE header; an alternative to FOU.","تانل {}":"Tunnel {}","تانل {}٪ بسته‌ها را گم می‌کند":"The tunnel loses {}% of packets","تانل «{}» دوباره وصل شد":"Tunnel \"{}\" is up again","تانل «{}» قطع شد":"Tunnel \"{}\" went down","تانل «{}» هنوز قطع است":"Tunnel \"{}\" is still down","تانل «{}» و تاریخچه‌اش حذف می‌شود{}":"Tunnel \"{}\" and its history will be deleted{}","تانل «{}»: {}":"Tunnel \"{}\": {}","تانل «{}»: {}٪ بسته‌ها گم می‌شود":"Tunnel \"{}\": {}% of packets are lost","تانل «{}»: تاخیر {} میلی‌ثانیه است":"Tunnel \"{}\": latency is {} ms","تانل «{}»: سرویس پورت {} روی سرور خارج متوقف شده است":"Tunnel \"{}\": the service of port {} on the Foreign server stopped","تانل اصلی وسط آزمایش قطع شد":"The main tunnel dropped during the test","تانل با {} وصل است":"The tunnel is connected to {}","تانل باید آنلاین باشد":"The tunnel must be online","تانل برای اولین بار وصل شد":"The tunnel connected for the first time","تانل به خاطر پر شدن سقف ترافیک متوقف شد":"The tunnel was stopped because the traffic limit is reached","تانل جواب نمی‌دهد.":"The tunnel does not answer.","تانل جواب نمی‌دهد؛ در حال پیدا کردن علت...":"The tunnel does not answer; looking for the cause...","تانل حذف شد":"Tunnel deleted","تانل خودش دوباره وصل شد":"The tunnel reconnected by itself","تانل دستی فعال شد":"Tunnel enabled by hand","تانل دستی متوقف شد":"Tunnel stopped by hand","تانل دوباره فعال شد":"The tunnel is enabled again","تانل دیگر از رله عبور نمی‌کند.":"The tunnel no longer goes through a relay.","تانل را جدا بررسی کنید؛ خود برنامه (مثلاً xray) گوش نمی‌دهد.":"Check the tunnel separately; the program itself (for example xray) is not listening.","تانل را متوقف کن":"Stop the tunnel","تانل روی سرور {} بالا نیست":"The tunnel is not up on the {} server","تانل روی سرور ساخته شده":"Tunnel created on the server","تانل روی همین سرور ({}) بالا نیست":"The tunnel is not up on this server ({})","تانل سالم است":"The tunnel is healthy","تانل فعال شد":"Tunnel enabled","تانل قبلی {}٪ بسته‌ها را گم می‌کرد.":"The previous tunnel lost {}% of packets.","تانل قبلی قطع بود؛ مسیر تازه قبل از تغییر آزمایش شد.":"The previous tunnel was down; the new route was tested before switching.","تانل قطع شد":"The tunnel went down","تانل کار می‌کند، ولی موارد زرد را ببینید":"The tunnel works, but look at the yellow items","تانل کار نمی‌کند":"The tunnel does not work","تانل کرنلی روی UDP با یک جریان ثابت؛ انتخاب اول وقتی GRE بسته است.":"A kernel tunnel over UDP with one steady flow; the first choice when GRE is blocked.","تانلی با این فیلتر پیدا نشد.":"No tunnel matches this filter.","تانلی وجود ندارد.":"There are no tunnels.","تانل‌ها":"Tunnels","تانل‌ها فعال شدند":"Tunnels enabled","تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند. اگر تانل جواب ندهد، تنظیمات قبلی برمی‌گردد.":"Tunnels restart for a few seconds. If the tunnel does not answer, the previous settings come back.","تانل‌ها، پورت‌ها، کلیدهای تانل و تنظیمات هشدار داخل فایل است. کاربران، رمزها و توکن‌های پنل داخلش نیست.":"The file holds tunnels, ports, tunnel keys and alert settings. Panel users, passwords and tokens are not in it.","تانل‌های سالم":"Healthy tunnels","تحلیل":"Analysis","ترافیک":"Traffic","ترافیک زنده":"Live traffic","ترافیک لحظه‌ای":"Current traffic","ترافیک و تاخیر":"Traffic and latency","ترافیک پورت‌های این تانل تا فعال کردن دوباره قطع می‌شود.":"Traffic on this tunnel's ports stops until you enable it again.","ترافیک پورت‌های این تانل‌ها تا فعال کردن دوباره قطع می‌شود.":"Traffic on these tunnels' ports stops until you enable them again.","ترتیب":"Sort","ترتیب آزمایش در قطعی":"Order of tests during an outage","ترتیب پشتیبان‌ها":"Backup order","تست":"Test","تست {}":"Test {}","تست با هشدار":"Passed with warnings","تست بیش از حد طول کشید":"The test took too long","تست تانل":"Tunnel test","تست تک‌تک پروتکل‌ها":"Test protocols one by one","تست دوباره":"Test again","تست سالم":"Test passed","تست ناموفق":"Test failed","تست همه ({})":"Test all ({})","تست و آماده‌سازی":"Test and prepare","تست پروتکل‌ها":"Protocol tests","تست پروتکل‌ها روی {}":"Test protocols on {}","تست کامل":"Full test","تست کامل {}":"Full test of {}","تست کامل نشد":"The test did not finish","تست کامل، پیدا کردن دقیق علت قطعی، مقایسه‌ی پروتکل‌ها و تغییر خودکار به این ارتباط نیاز دارند.":"The full test, finding the exact cause of an outage, comparing protocols and automatic switching need this link.","تست‌های قبلی":"Earlier tests","تعادل خوب سرعت و امنیت؛ رمزنگاری داخل کرنل انجام می‌شود.":"A good balance of speed and security; encryption is done in the kernel.","تعداد اتصال، نه کاربر":"Connections, not users","تعداد زیاد اتصال کوتاه؛ چند Stream روی هر اتصال.":"Many short connections; several streams on each connection.","تعداد نگه‌داری":"Number to keep","تغییر این بخش سطح دسترسی مدیر می‌خواهد.":"Changing this part needs the admin role.","تغییر به {}":"Change to {}","تغییر حالت روشن و تاریک":"Switch light and dark","تغییر خودکار":"Automatic switch","تغییر خودکار به مسیر پشتیبان":"Automatic switch to a backup route","تغییر خودکار به پشتیبان":"Automatic switch to a backup","تغییر خودکار در ۷ روز":"Automatic switches in 7 days","تغییر رمز":"Change password","تغییر می‌کند":"Will change","تغییر پروتکل":"Change protocol","تلاش زیاد بود؛ ۵ دقیقه صبر کنید.":"Too many attempts; wait 5 minutes.","تلگرام در دسترس نیست":"Telegram is not reachable","تمام شده":"Expired","تمام‌صفحه":"Full screen","تمدید گواهی {} نشد":"Renewing the certificate {} failed","تنظیم":"Setting","تنظیم Prometheus:":"Prometheus settings:","تنظیم به {} برگشت.":"The setting went back to {}.","تنظیم به مسیر قبلی برگشت.":"The setting went back to the previous route.","تنظیم توزیع بار درست نیست":"The load balancing setting is not valid","تنظیم خودکار MTU":"Set MTU automatically","تنظیم مسیر پشتیبان درست نیست":"The backup route setting is not valid","تنظیمات":"Settings","تنظیمات Backhaul":"Backhaul settings","تنظیمات Backhaul عوض شد":"Backhaul settings changed","تنظیمات S3 کامل یا درست نیست":"The S3 settings are incomplete or wrong","تنظیمات از فایل پشتیبان برگردانده شد":"Settings restored from a backup file","تنظیمات درست نیست":"The settings are not valid","تنظیمات پیشرفته":"Advanced settings","توزیع بار":"Load balancing","توزیع بار تنظیم شد":"Load balancing set","توزیع بار خاموش شد":"Load balancing turned off","توزیع بار روی سرور ایران تنظیم می‌شود":"Load balancing is set on the Iran server","توزیع بار و سرور پشتیبان":"Load balancing and backup server","توقف":"Stop","توقف {} تانل":"Stop {} tunnels","توقف تانل":"Stop tunnel","توپولوژی":"Topology","توپولوژی شبکه":"Network topology","توکن (اختیاری)":"Token (optional)","توکن تازه":"New token","توکن ربات":"Bot token","توکن ربات درست نیست":"The bot token is not valid","توکن‌ها":"Tokens","ثبت نشده":"No data","جایگزین VXLAN با سربرگ متفاوت.":"An alternative to VXLAN with a different header.","جدول":"Table","جدول اتصال‌ها":"Connection table","جستجو":"Search","جستجو در تانل‌ها":"Search tunnels","جستجو در رویدادها":"Search events","جستجو و فرمان":"Search and commands","جمع کردن منو":"Collapse menu","جهت اتصال درست نیست":"The connection direction is not valid","جواب مرجع گواهی قابل فهم نبود: {}":"The certificate authority's answer could not be understood: {}","جواب نداد؛ این پروتکل در مسیر باز نیست":"No answer; this protocol is blocked on the path","جواب‌های {} از {} به {} برنمی‌گردند":"{} replies do not come back from {} to {}","جیتر":"Jitter","حافظه":"Memory","حافظه بیشتر از (٪)":"Memory above (%)","حافظه‌ی دریافت هر اتصال (بایت).":"Receive memory of each connection (bytes).","حافظه‌ی سرور {}٪ پر است":"The server's memory is {}% full","حافظه‌ی هر Stream (بایت). روی مسیر دور، عدد بزرگ‌تر سرعت هر اتصال را بیشتر می‌کند.":"Memory of each stream (bytes). On a long path a larger number makes each connection faster.","حتی اگر رمز لو برود، بدون گوشی شما نمی‌شود وارد شد. با Google Authenticator، Aegis و برنامه‌های مشابه کار می‌کند.":"Even if the password leaks, nobody can sign in without your phone. Works with Google Authenticator, Aegis and similar apps.","حتی بسته‌ی کوچک جواب نداد؛ اول Ping را امتحان کنید":"Even a small packet got no answer; try Ping first","حد گم شدن بسته برای تغییر (٪)":"Packet loss limit for switching (%)","حداقل یک تانل دیگر را انتخاب کنید":"Select at least one other tunnel","حداقل یک نوع تانل انتخاب کنید":"Select at least one tunnel type","حداکثر Stream روی هر اتصال. عدد بزرگ یعنی گم شدن یک بسته، Streamهای بیشتری را معطل می‌کند.":"Most streams per connection. A large number means one lost packet holds back more streams.","حداکثر ۲۰ کانال":"At most 20 channels","حداکثر ۶۴ آدرس در هر فهرست":"At most 64 addresses per list","حذف":"Delete","حذف {}":"Delete {}","حذف از فهرست":"Remove from list","حذف تانل":"Delete tunnel","حذف فایل":"Delete file","حذف می‌شود":"Will be removed","حذف پشتیبان":"Delete backup","حذف کاربر":"Delete user","حذف کانال":"Delete channel","خارج":"Foreign","خارج به ایران":"Foreign to Iran","خارج به ایران وصل شود":"Foreign connects to Iran","خالی بماند، گواهی برای آی‌پی همین سرور گرفته می‌شود. دامنه باید به همین آی‌پی وصل باشد.":"Leave empty to get a certificate for this server's IP. A domain must point to this IP.","خالی یعنی همه. در هر خط یک آی‌پی یا بازه.":"Empty means everyone. One IP or range per line.","خالی: مستقیم از پورت 53 سرور مقابل. با دامنه: رکورد NS آن باید به سرور شنونده اشاره کند.":"Empty: directly to port 53 of the other server. With a domain: its NS record must point to the listening server.","خاموش":"Off","خاموش شدن سرویس پشت پورت":"The service behind a port stops","خاموش کردن":"Turn off","خاموش کردن توزیع بار":"Turn off load balancing","خاموش کردن ورود دومرحله‌ای (گوشی گم شده)":"Turn off two-step login (lost phone)","خاموش کن":"Turn off","خانه‌ی خالی یعنی مقدار پروفایل. فقط پارامترهایی که این ترنسپورت می‌خواند فعال‌اند.":"An empty box means the profile value. Only the parameters this transport reads are enabled.","خروج":"Sign out","خروج از بقیه‌ی دستگاه‌های من":"Sign out my other devices","خروج از پنل":"Sign out of the panel","خروجی CSV":"Export CSV","خطا":"Error","خطا {}":"Error {}","خطای ناشناخته":"Unknown error","خطای نود: {}":"Node error: {}","خطای پشتیبان‌گیری":"Backup error","خودامضا":"Self-signed","خودکار":"Automatic","خودکار: پنل بر اساس اولویت بالا و آخرین مقایسه انتخاب می‌کند.":"Automatic: the panel chooses from the priority above and the last comparison.","خیر":"No","داخل HTTP/2 روی TLS؛ شبیه سایت‌های امروزی. پورت 443 را امتحان کنید.":"Inside HTTP/2 over TLS, like today's websites. Try port 443.","داخل TLS، وب‌سوکت، QUIC و KCP":"Inside TLS, WebSocket, QUIC and KCP","داخل بسته‌های پینگ؛ وقتی TCP و UDP بسته‌اند ولی پینگ می‌رسد.":"Inside ping packets; when TCP and UDP are blocked but ping gets through.","داخل یک اتصال SSH، که معمولاً برای مدیریت سرورها باز می‌ماند.":"Inside an SSH connection, which is usually left open for managing servers.","داده‌ای بین {} و {} روی {} رد نمی‌شود":"No data passes between {} and {} on {}","داده‌ای نیست":"No data","داده‌ها در مسیر رمز می‌شوند":"Data is encrypted on the way","دارای اختلال":"Degraded","دارد":"Yes","داشبورد":"Dashboard","دامنه (اختیاری)":"Domain (optional)","دامنه درست نیست":"The domain is not valid","دامنه‌ی DNS (اختیاری)":"DNS domain (optional)","دانلود":"Download","در این بازه ترافیکی ثبت نشده است.":"No traffic was recorded in this period.","در حال آزمایش {} در کنار {}...":"Testing {} beside {}...","در حال آماده کردن دو سرور...":"Preparing both servers...","در حال اجرا… (حداکثر حدود نیم دقیقه)":"Running… (up to about half a minute)","در حال اندازه‌گیری بزرگ‌ترین بسته‌ی سالم...":"Measuring the largest packet that gets through...","در حال بررسی":"Checking","در حال بررسی مرحله‌ی بعد...":"Checking the next step...","در حال بررسی هسته‌ها…":"Checking the cores…","در حال بررسی یا تغییر":"Checking or changing","در حال تست...":"Testing...","در حال تغییر":"Changing","در حال تغییر از {} به {}...":"Changing from {} to {}...","در حال تغییر مسیر روی دو سرور...":"Changing the route on both servers...","در حال تغییر هر دو سرور به {}...":"Changing both servers to {}...","در حال تماس با Let's Encrypt":"Contacting Let's Encrypt","در حال شروع":"Starting","در حال نصب نیازهای {} روی دو سرور...":"Installing what {} needs on both servers...","در حال پیدا کردن علت...":"Looking for the cause...","در حال گرفتن گواهی":"Getting the certificate","در دسترس بودن سرور مقابل":"Other server reachable","در دسترس نیست":"Unreachable","در صف":"Queued","در فضای کاربر اجرا می‌شود و CPU بیشتری می‌گیرد.":"Runs in user space and uses more CPU.","در هر جهت.":"in each direction.","درخواست درست نیست":"Invalid request","دریافت":"Download","دریافت و ارسال":"Download and upload","دسترسی":"Access","دستور آپدیت فرستاده شد":"Update command sent","دستور اتصال":"Join command","دستور اتصال را بسازید و روی سرور":"Create a join command and run it on the","دستور اتصال سرور خارج":"Foreign server join command","دستی":"Manual","دعوت لغو شد":"Invitation revoked","دوباره":"again","دوباره وارد شوید":"Sign in again","دومرحله‌ای":"Two-step","دیسک":"Disk","دیسکورد":"Discord","دیگر به «{}» هشداری فرستاده نمی‌شود.":"No more alerts will be sent to \"{}\".","ذخیره":"Save","ذخیره شد":"Saved","ذخیره شده":"Saved","ذخیره شده؛ برای تغییر وارد کنید":"Saved; type to change","ذخیره‌ی پورت‌ها":"Save ports","را بزنید و گزینه‌ی ۳ یا ۴ را انتخاب کنید.":"run it and choose option 3 or 4.","را بزنید.":".","را بزنید؛ اگر وصل نشد، با «افزودن سرور» یک دستور اتصال تازه بسازید و آنجا اجرا کنید.":"; if it does not connect, create a new join command with \"Add server\" and run it there.","رابط شبکه":"Network interface","ربات را از":"Create a bot with","رتبه‌بندی بر اساس":"Ranked by","رد شد":"Refused","رفتن به تغییر پروتکل":"Go to change protocol","رله فقط وقتی پنل روی سرور ایران است":"Relays work only when the panel is on the Iran server","رمز":"Password","رمز (حداقل ۱۰ حرف)":"Password (at least 10 characters)","رمز TLS ندارد، پس محتوای وب‌سوکت قابل بررسی است.":"No TLS encryption, so the WebSocket content can be inspected.","رمز ایمیل بدون TLS فرستاده نمی‌شود؛ ssl یا starttls را انتخاب کنید":"The email password is not sent without TLS; choose ssl or starttls","رمز جدید":"New password","رمز جدید (حداقل ۱۰ حرف)":"New password (at least 10 characters)","رمز حداقل ۱۰ حرف و متنوع باشد":"The password needs at least 10 characters with some variety","رمز را بردار و فایل‌های بعدی را بدون رمز ذخیره کن":"Remove the password and save later files without one","رمز را جای دیگری هم نگه دارید. اگر این سرور از دست برود، فایل رمزدار بدون آن باز نمی‌شود.":"Keep the password somewhere else too. If this server is lost, an encrypted file cannot be opened without it.","رمز را فراموش کرده‌اید؟ روی سرور":"Forgot the password? On the server","رمز عبور":"Password","رمز عوض شد؛ دوباره وارد شوید":"Password changed; sign in again","رمز فایل پشتیبان":"Backup file password","رمز فایل پشتیبان درست نیست":"The backup password is wrong","رمز فایل پشتیبان درست نیست یا فایل تغییر کرده است":"The backup password is wrong or the file was changed","رمز فایل‌ها (حداقل ۱۲ حرف)":"File password (at least 12 characters)","رمز فعلی":"Current password","رمز فعلی درست نیست":"The current password is wrong","رمز ورود":"Password","رمز پشتیبان حداقل ۱۲ حرف باشد":"The backup password needs at least 12 characters","رمزدار":"Encrypted","رمزنگاری":"Encryption","رمزنگاری TLS با پوشش tls-crypt؛ وقتی WireGuard فیلتر است.":"TLS encryption with a tls-crypt cover; when WireGuard is filtered.","رمزنگاری ندارد و TUN/آی‌پی داخلی نمی‌سازد.":"No encryption, and no TUN or inner IP.","رمزنگاری ندارد و بعضی دیتاسنترها پروتکل ۴ را عبور نمی‌دهند.":"No encryption, and some data centres drop protocol 4.","رمزنگاری ندارد و به باز بودن UDP نیاز دارد.":"No encryption, and needs UDP to be open.","رمزنگاری ندارد و روی بعضی مسیرها فیلتر است.":"No encryption, and filtered on some paths.","رمزنگاری ندارد و ماژول fou کرنل را لازم دارد.":"No encryption, and needs the kernel's fou module.","رمزنگاری ندارد؛ پورت مبدأ آن متغیر است و بعضی فایروال‌ها نمی‌پذیرند.":"No encryption; its source port changes and some firewalls refuse it.","رمزنگاری پشتیبان انجام نشد":"Encrypting the backup failed","رمزنگاری‌شده":"Encrypted","روش":"Method","روشن":"On","روشن از":"Up since","روشن کردن":"Turn on","روی TCP است و با گم شدن بسته افت سرعت دارد.":"It runs over TCP and slows down when packets are lost.","روی رله‌ی":"On relay","روی سرور":"On server","روی سرور ایران":"On the Iran server, press","روی سرور خارج اجرا کنید":"Run on the Foreign server","روی سرور مقابل خودکار نصب می‌شود":"Installed automatically on the other server","روی هر خط یا سرور بزنید؛ سرورها را بکشید تا جابه‌جا شوند.":"Click a line or server; drag servers to move them.","روی پشتیبان کار می‌کند و بازگشت خودکار خاموش است.":"Running on a backup, and automatic return is off.","روی پشتیبان کار می‌کند؛ پروتکل اصلی مرتب آزمایش می‌شود.":"Running on a backup; the primary protocol is tested regularly.","رویدادها":"Events","رویدادهای این تانل":"Events of this tunnel","رویدادی با این فیلتر پیدا نشد.":"No event matches this filter.","رویدادی ثبت نشده است.":"No events recorded.","ری‌استارت":"Restart","ری‌استارت تانل‌ها":"Restart the tunnels","ری‌استارت همه‌ی تانل‌ها":"Restart all tunnels","زمان":"Time","زمان اتصال":"Connect time","ساخت توکن":"Create token","ساخت دستور اتصال":"Create join command","ساخته نشده":"Not created","ساخته‌ی MDJE":"Made by MDJE","ساده‌ترین راه روی TCP با کمترین سربار، وقتی UDP بسته است.":"The simplest way over TCP with the least overhead, when UDP is blocked.","ساعت (به وقت سرور)":"Hour (server time)","ساعت سکوت":"Quiet hours","ساعت یا تعداد نگه‌داری درست نیست":"The hour or the number to keep is not valid","سالم":"Healthy","سبک":"Light","سبک‌ترین تانل؛ وقتی GRE بسته است ولی پروتکل ۴ باز است.":"The lightest tunnel; when GRE is blocked but protocol 4 is open.","سربار بیشتری از TLS ساده دارد.":"More overhead than plain TLS.","سربار هر بسته":"Overhead per packet","سربار و تاخیر بیشتری دارد.":"More overhead and latency.","سربار و مصرف CPU بیشتر از TLS ساده.":"More overhead and CPU than plain TLS.","سرعت از ایران به خارج":"Speed from Iran to Foreign","سرعت از خارج به ایران":"Speed from Foreign to Iran","سرعت بالا":"High speed","سرعت به ایران":"Speed to Iran","سرعت لحظه‌ای":"Speed now","سرور SMTP":"SMTP server","سرور {}":"Server {}","سرور {} ({}) در دسترس نیست":"Server {} ({}) is not reachable","سرور {} باید به پورت {} سرور {} وصل شود. یا این پورت در مسیر فیلتر است، یا فایروال دیتاسنتر آن را بسته است.":"The {} server must connect to port {} of the {} server. Either this port is filtered on the path or the data centre firewall blocks it.","سرور {} روشن است ولی تانل {} جواب نمی‌دهد":"The {} server is on but tunnel {} does not answer","سرور به پنل گزارش می‌داد ولی دیگر وصل نیست؛ احتمالاً سرویس تانل روی آن متوقف شده یا سرور ری‌استارت شده است.":"The server used to report to the panel but no longer does; its tunnel service has probably stopped or the server restarted.","سرور جدید":"New server","سرور خارج به پنل وصل نیست، پس مسیر آن را خودتان تنظیم کنید:":"The Foreign server is not connected to the panel, so set its route yourself:","سرور خارج به پنل وصل نیست؛ بعد از این باید یک دستور هم روی آن اجرا کنید.":"The Foreign server is not connected to the panel; after this you must run one command on it too.","سرور قوی و پهنای باند زیاد.":"Strong server and plenty of bandwidth.","سرور مقابل از {} پشتیبانی نمی‌کند":"The other server does not support {}","سرور مقابل باید با دستور mdtun via هماهنگ شود.":"Bring the other server in line with mdtun via.","سرور مقابل باید با دستور اتصال هماهنگ شود.":"Bring the other server in line with the join command.","سرور مقابل بدون توضیح رد کرد":"The other server refused without an explanation","سرور مقابل به پنل وصل نیست":"The other server is not connected to the panel","سرور مقابل به پنل وصل نیست، پس تغییر خودکار ممکن نیست.":"The other server is not connected to the panel, so automatic switching is not possible.","سرور مقابل به پنل وصل نیست؛ بعد از تغییر باید دستور اتصال را روی آن هم اجرا کنید و تا آن موقع تانل قطع است.":"The other server is not connected to the panel; after the change you must run the join command on it too, and the tunnel is down until then.","سرور مقابل به پنل وصل نیست؛ تنظیمات آن طرف عوض نمی‌شود و تانل ممکن است قطع شود.":"The other server is not connected to the panel; its settings do not change and the tunnel may go down.","سرور مقابل روشن و به پنل وصل است؛ دستور ساخت دوباره‌ی تانل برایش فرستاده شد.":"The other server is on and connected to the panel; it was told to create the tunnel again.","سرور مقابل پشتیبانی نمی‌کند":"The other server does not support it","سرور مقابل:":"Other server:","سرور مقابلِ {}":"Other server of {}","سرورها":"Servers","سرورهای مقابل را از صفحه‌ی «نودها» آپدیت کنید.":"Update the other servers from the \"Nodes\" page.","سرویس":"Service","سرویس تانل":"Tunnel service","سرویس خاموش":"Service not listening","سرویس فعال":"Service active","سرویس متوقف":"Service stopped","سرویس مقصد":"Target service","سرویس پورت {} دوباره بالا آمد":"The service of port {} is running again","سرویس پورت {} روی سرور خارج بالا نیست":"The service of port {} on the Foreign server is not running","سطح دسترسی":"Access level","سطح دسترسی درست نیست":"The access level is not valid","سطح دسترسی شما برای این کار کافی نیست":"Your access level does not allow this","سقف":"Limit","سقف ترافیک":"Traffic limit","سقف ترافیک درست نیست":"The traffic limit is not valid","سقف ماهانه (GB)":"Monthly limit (GB)","سقف: {} GB":"Limit: {} GB","سلامت":"Health","سلامت شبکه":"Network health","سهم":"Weight","سورس":"Source","سیستم":"System","سیستم‌عامل":"Operating system","شبکه":"Network","شبیه ارتباط سرویس‌های ابری (gRPC) روی TLS.":"Looks like cloud service traffic (gRPC) over TLS.","شبیه ترافیک وب ساده (HTTP). برای مسیرهایی که فقط وب باز است؛ پورت 80 را امتحان کنید.":"Looks like plain web traffic (HTTP). For paths where only the web is open; try port 80.","شروع تست":"Start test","شروع‌کننده‌ی اتصال":"Side that opens the connection","شماره‌ی پورت درست نیست":"The port number is not valid","شناسه چت درست نیست؛ عدد یا @channel باشد":"The chat id is not valid; use a number or @channel","شناسه‌ی چت":"Chat id","صفحه":"Page","صفر یعنی بدون یادآوری":"0 means no reminder","صفر یعنی خاموش":"0 means off","ضربان کانال کنترل.":"Heartbeat of the control channel.","ظاهر دست‌دادن TLS بدون گواهی؛ وقتی TLS واقعی مسدود یا دستکاری می‌شود.":"Looks like a TLS handshake without a certificate; when real TLS is blocked or tampered with.","عبور TCP و UDP":"Carries TCP and UDP","عبور از رله":"Through relay","عدد کنار هر سرور سهم آن است. سروری که جواب ندهد تا برگشتنش کنار گذاشته می‌شود؛ اتصال‌های باز روی همان سرور قبلی می‌مانند.":"The number beside each server is its weight. A server that does not answer is left out until it returns; open connections stay on the server they started on.","علت قطعی، تغییر پروتکل، سقف ترافیک و خاموش شدن سرویس‌ها هم ارسال می‌شود.":"The cause of an outage, protocol changes, traffic limits and stopped services are sent too.","عملیات دیگری در حال انجام است؛ چند ثانیه دیگر دوباره بزنید":"Another operation is running; try again in a few seconds","عملیات دیگری روی این تانل در حال انجام است":"Another operation is running on this tunnel","عمومی":"General","عیب‌یابی":"Diagnostics","فاصله‌ی بررسی زنده بودن اتصال.":"How often a connection is checked.","فاصله‌ی تلاش دوباره برای وصل شدن.":"Wait before trying to connect again.","فاصله‌ی هشدار تکراری (دقیقه)":"Gap between repeated alerts (minutes)","فایروال سرور {} را بررسی کنید.":"Check the {} server's firewall.","فایل GOST از گیت‌هاب دانلود نشد. فایل را روی سرور کپی کنید و دستور mdtun carrier-install را با مسیر فایل بزنید":"The GOST file could not be downloaded from GitHub. Copy the file to the server and run mdtun carrier-install with its path","فایل این هسته از این سرور پاک می‌شود؛ هر وقت لازم باشد دوباره نصب می‌شود.":"This core's file is removed from this server; it is installed again when needed.","فایل روی سرور ذخیره شد، ولی ارسال به بیرون نشد: {}":"The file was saved on the server, but sending it out failed: {}","فایل پشتیبان خراب است":"The backup file is damaged","فایل کانفیگ این سرور":"Config file of this server","فرستاده شد":"Sent","فرستنده":"Sender","فرمان":"Command","فرمت پورت‌ها درست نیست":"The port format is not valid","فرمت پورت‌ها درست نیست.":"The port format is not valid.","فعال":"Active","فعال کردن":"Enable","فقط TCP":"TCP only","فقط TCP. کلید سرور ایران بررسی می‌شود؛ هر دو سرور را آپدیت کنید (اول ایران).":"TCP only. The Iran server's key is verified; update both servers (Iran first).","فقط TCP. رمزنگاری ندارد.":"TCP only. No encryption.","فقط UDP":"UDP only","فقط UDP. رمزنگاری ندارد.":"UDP only. No encryption.","فقط آدرس‌های فهرست می‌توانند اتصال تازه به پورت‌های این تانل باز کنند. SSH و پنل تغییری نمی‌کنند.":"Only the listed addresses can open new connections to this tunnel's ports. SSH and the panel are not changed.","فقط این آدرس‌ها":"Only these addresses","فقط برای ترنسپورت‌های Mux":"Only for Mux transports","فقط برای سرویس‌های UDP، وقتی مسیر UDP باز است.":"Only for UDP services, when the UDP path is open.","فقط خبر بده":"Only notify","فقط درخواست‌های معمولی HTTPS، بدون Upgrade؛ وقتی وب‌سوکت و HTTP/2 بسته‌اند.":"Only ordinary HTTPS requests, no Upgrade; when WebSocket and HTTP/2 are blocked.","فقط رمزنگاری‌شده":"Encrypted only","فقط روی اتصال‌های تازه به پورت‌های همین تانل اثر دارد؛ اتصال‌های باز، SSH و پنل دست نمی‌خورند.":"Applies only to new connections to this tunnel's ports; open connections, SSH and the panel are not touched.","فقط ظاهر ساده‌ای دارد و بازرسی عمیق آن را می‌شناسد.":"Only a simple disguise; deep inspection recognises it.","فقط قطعی‌ها":"Outages only","فقط قطعی‌ها فرستاده می‌شوند؛ بقیه بعد از پایان سکوت می‌رسند. به ساعت سرور.":"Only outages are sent; the rest arrive after the quiet time. In server time.","فقط وقتی پنل روی سرور ایران است":"Only when the panel is on the Iran server","فقط یک تانل می‌تواند «همه‌ی پورت‌ها» را بفرستد":"Only one tunnel can forward \"all ports\"","فهرست هسته‌ها خوانده نشد: {}":"Could not read the core list: {}","فهرست پورت می‌خواهد؛ «همه‌ی پورت‌ها» ندارد":"Needs a port list; \"all ports\" is not possible","قبل":"Before","قبل از بازیابی":"Before restore","قبل از بازیابی، از وضعیت فعلی یک پشتیبان گرفته می‌شود. تانل‌ها چند ثانیه قطع می‌شوند.":"The current state is backed up before restoring. Tunnels drop for a few seconds.","قبلی":"Back","قطع":"Down","قطع ارتباط نود با پنل":"A node loses the panel","قطع از":"Down since","قطع از پنل":"Disconnected from the panel","قطع شدن تانل":"A tunnel goes down","قطع و وصل شدن تانل‌ها را خبر بده":"Report tunnels going down and coming back","قطعی":"Outage","قطعی در ۷ روز":"Outages in 7 days","قواعد":"Rules","لایه‌ی پوشاننده ندارد و فیلتر هوشمند می‌تواند WireGuard را داخل آن تشخیص دهد.":"It has no cover layer, and a smart filter can recognise WireGuard inside it.","لغو":"Revoke","لغو انتخاب":"Clear selection","مالک":"Owner","مانیتورینگ":"Monitoring","ماه جدید شروع شد یا سقف ترافیک برداشته شد.":"A new month started or the traffic limit was removed.","ماه میلادی":"Calendar month","متصل به پنل":"Connected to the panel","متعادل":"Balanced","متوقف":"Stopped","متوقف شد":"Stopped","متوقف یا نامشخص":"Stopped or unknown","مثلاً Grafana":"e.g. Grafana","مثلاً تهران ۱":"e.g. Tehran 1","مثلاً فنلاند":"e.g. Finland","مجموع":"Total","مجموع زمان قطعی":"Total downtime","مجوز و سورس":"License and source","محدود کردن پورت‌ها":"Restrict the ports","محدودیت آی‌پی":"IP restrictions","محدودیت آی‌پی روی سرور ایران تنظیم می‌شود":"IP restrictions are set on the Iran server","محدودیت آی‌پی پورت‌ها تغییر کرد":"Port IP restrictions changed","مدت تست سرعت در هر جهت":"Speed test length in each direction","مدت قطعی: {}":"Outage length: {}","مدت قطعی: {} نوع تانل: {}":"Outage length: {} Tunnel type: {}","مدیر":"Admin","مدیریت از پنل مستر":"Managed by the master panel","مرجع گواهی به‌موقع جواب نداد":"The certificate authority did not answer in time","مرجع گواهی در حال بررسی این سرور از بیرون است":"The certificate authority is checking this server from outside","مرجع گواهی درخواست را رد کرد:":"The certificate authority refused the request:","مرجع گواهی نتوانست از بیرون به این سرور برسد:":"The certificate authority could not reach this server from outside:","مرورگر":"Browser","مرورگر به گواهی خودامضا هشدار «Your connection is not private» می‌دهد. با گواهی رایگان Let's Encrypt این هشدار برداشته می‌شود.":"Browsers warn \"Your connection is not private\" for a self-signed certificate. A free Let's Encrypt certificate removes the warning.","مستر · ایران":"Master · Iran","مستر · خارج":"Master · Foreign","مستقیم":"Direct","مستقیم، بدون رله":"Direct, no relay","مستندات OpenAPI":"OpenAPI document","مسدود":"Blocked","مسیر {} جواب نداد":"The {} route did not answer","مسیر اتصال":"Connection route","مسیر این سرور: {}":"This server's route: {}","مسیر تا مقصد کامل نشد (بعضی مسیریاب‌ها ICMP را جواب نمی‌دهند)":"The route to the destination is incomplete (some routers do not answer ICMP)","مسیر تازه جواب نداد؛ به مسیر قبلی برگشت. دستور رله را اجرا کرده‌اید؟":"The new route did not answer; back to the previous route. Did you run the relay command?","مسیر تازه هم جواب نداد":"The new route did not answer either","مسیر تانل عوض شد: {}":"Tunnel route changed: {}","مسیر تانل: {}":"Tunnel route: {}","مسیر دور":"Long path","مسیر مستقیم":"Direct route","مسیر واقعی کاربر ⁦$1⁩":"Real user path ⁦$1⁩","مسیر واقعی کاربر ⁦{}⁩":"Real user path ⁦{}⁩","مسیر پشتیبان":"Failover","مسیریابی":"Traceroute","مسیریاب‌های بین راه (Traceroute)":"Routers on the way (Traceroute)","مصرف این ماه":"Used this month","مصرف این ماه میلادی:":"Used this calendar month:","معتبر":"Trusted","مقادیر پیش‌فرض خود Backhaul.":"Backhaul's own default values.","مقدار «port» درست نیست":"The \"port\" value is not valid","مقدار «{}» درست نیست":"The value of \"{}\" is not valid","مقصد":"Destination","مقصد بعد از {} گام جواب داد":"The destination answered after {} hops","مقصد را وارد کنید":"Enter a destination","منتظر اتصال سرور {}...":"Waiting for the {} server to connect...","منطقه":"Region","منقضی شده است":"Expired","منوی پایین":"Bottom menu","مهلت برقراری هر اتصال.":"Time allowed for each connection.","میانگین تانل‌های روشن":"Average of running tunnels","نام":"Name","نام تانل، آی‌پی، صفحه یا فرمان":"Tunnel name, IP, page or command","نام دامنه درست نیست":"The domain name is not valid","نام سرور {}":"Server name {}","نام سرور در پیام":"Server name in messages","نام معتبر نیست (حداکثر ۴۰ حرف، بدون علامت خاص)":"Invalid name (at most 40 characters, no special symbols)","نام میزبان":"Host name","نام و سقف ترافیک":"Name and traffic limit","نام پیدا نشد":"Name not found","نام کاربری":"User name","نام کاربری درست یا آزاد نیست":"The user name is not valid or is taken","نام کاربری یا رمز عبور درست نیست.":"Wrong user name or password.","نام کاربری ۳ تا ۳۲ حرف انگلیسی باشد":"The user name is 3 to 32 English letters","نام، آی‌پی، پورت یا پروتکل":"Name, IP, port or protocol","نام، سطح دسترسی و مدت اعتبار توکن را درست وارد کنید":"Enter a valid name, access level and lifetime for the token","نامشخص":"Unknown","ناموفق":"Failed","نتیجه":"Result","نتیجه‌ی هر پروتکل تا ۱۴ روز نگه داشته می‌شود و ترتیب پشتیبان‌های خودکار از همین نتیجه‌ها ساخته می‌شود.":"Each protocol's result is kept for 14 days, and the order of automatic backups is built from these results.","ندارد":"No","نزدیک شدن انقضای گواهی پنل":"Panel certificate about to expire","نسخه":"Version","نسخه‌ی SMUX.":"SMUX version.","نسخه‌ی {} آماده است":"Version {} is available","نسخه‌ی جدید":"New version","نسخه‌ی سرور مقابل":"Version on the other server","نسخه‌ی نصب‌شده:":"Installed version:","نصب":"Install","نصب شد":"Installed","نصب نیست":"Not installed","نصب گواهی":"Install certificate","نقشه‌ی سرورها و تانل‌ها":"Map of servers and tunnels","نمای کامل":"Full view","نمای کلی":"Overview","نمودار":"Chart","نمودار تاخیر":"Latency chart","نمودار ترافیک":"Traffic chart","نمونه، فهرست تانل‌های قطع:":"Example, list of tunnels that are down:","نه سرور مقابل به پینگ جواب می‌دهد و نه هیچ مقصد خارجی دیگر. به احتمال زیاد مشکل از دیتاسنتر یا اینترنت کشور است، نه از تانل.":"Neither the other server nor any other outside address answers ping. The problem is most likely the data centre or the country's internet, not the tunnel.","نوبتی":"Round robin","نود «{}» دوباره به پنل وصل شد":"Node \"{}\" connected to the panel again","نود «{}» دیگر به پنل وصل نیست":"Node \"{}\" is no longer connected to the panel","نود · {}":"Node · {}","نود به پنل وصل نیست":"The node is not connected to the panel","نود در زمان مقرر پاسخ نداد":"The node did not answer in time","نودها":"Nodes","نودهای متصل":"Connected nodes","نوسان":"Jitter","نوسان تاخیر":"Latency jitter","نوع":"Type","نوع تانل «{}» خودکار از {} به {} عوض شد":"Tunnel \"{}\" switched from {} to {} automatically","نوع تانل به {} تغییر کرد":"The tunnel type changed to {}","نوع تانل خودکار از {} به {} عوض شد":"The tunnel type switched from {} to {} automatically","نوع تانل در دو سرور یکی نیست":"The tunnel type differs between the two servers","نوع تانل درست نیست":"The tunnel type is not valid","نوع تانل روی این سرور {} شد":"The tunnel type on this server is now {}","نوع رویداد":"Event type","نوع نمایش":"View","نوع کانال درست نیست":"The channel type is not valid","نوع‌های پشتیبان هم بهتر نبودند؛ مشکل از خود مسیر است.":"The backup types were no better either; the problem is the path itself.","نگه داشتم":"I saved them","نیازهایش خودکار نصب می‌شود":"Its requirements are installed automatically","هر اتصال تازه به سرور بعدی می‌رود.":"Each new connection goes to the next server.","هر دو":"Both","هر دو سرور با هم تغییر می‌کنند و اتصال چند ثانیه قطع می‌شود. اگر پروتکل جدید جواب ندهد، خودکار به قبلی برمی‌گردد.":"Both servers change together and the connection drops for a few seconds. If the new protocol does not answer, it goes back to the previous one by itself.","هر دو سرور مسیر را عوض می‌کنند. اگر تانل جواب ندهد، خودکار به مسیر قبلی برمی‌گردد.":"Both servers change the route. If the tunnel does not answer, it returns to the previous route by itself.","هر روز خودکار پشتیبان بگیر":"Back up automatically every day","هر ورود و هر تغییری که از پنل یا API انجام شده است.":"Every sign-in and every change made from the panel or the API.","هر پروتکل جدا و به صورت یک تانل موقت بین همین دو سرور تست می‌شود و تانل اصلی قطع نمی‌شود. تست سرعت از پهنای باند استفاده می‌کند: حداکثر حدود":"Each protocol is tested separately as a temporary tunnel between these two servers, and the main tunnel is not interrupted. The speed test uses bandwidth: at most about","هر پشتیبان اول جدا آزمایش می‌شود و تا جواب ندهد تانل فعلی دست نمی‌خورد.":"Each backup is tested separately first; the current tunnel is not touched until it answers.","هر کاربر همیشه به همان سرور می‌رود.":"Each user always goes to the same server.","هر ۵ دقیقه آزمایش می‌شود و بعد از چند بار موفق پشت سر هم برمی‌گردد.":"It is tested every 5 minutes and comes back after several successes in a row.","هسته":"Core","هسته و معماری":"Kernel and architecture","هسته‌ها":"Cores","هشدار تلگرام":"Telegram alerts","هشدارها":"Alerts","هشدارها و قطعی‌ها":"Warnings and outages","همان پروتکل ۴۷ است؛ اگر GRE فیلتر باشد این هم وصل نمی‌شود.":"It is the same protocol 47; if GRE is filtered this will not connect either.","همان پورت":"Same port","همان پورت،":"same port,","همه":"All","همه به این سرور می‌روند؛ فقط وقتی جواب ندهد به بقیه.":"All go to this server; only when it does not answer, to the others.","همه، به جز SSH و پنل":"All, except SSH and the panel","همه‌ی تانل‌ها":"All tunnels","همه‌ی ترنسپورت‌های Backhaul روی TCP یا UDP خام هستند و پروفایل «مسیر پرتلفات» ندارند؛ روی مسیر پرتلفات WireGuard + KCP را تست کنید.":"All Backhaul transports run on plain TCP or UDP and have no \"lossy path\" profile; on a lossy path test WireGuard + KCP.","همه‌ی خبرها":"All news","همه‌ی رویدادها":"All events","همه‌ی نوع‌های آماده آزمایش شدند. تلاش بعدی {} دیگر است.":"All ready types were tested. Next try in {}.","همه‌ی وضعیت‌ها":"All states","همه‌ی پورت‌ها":"All ports","همه‌ی پورت‌ها.":"all ports.","همین حالا":"Just now","همین حالا فعال است":"Active now","همین حالا کپی کنید؛ دیگر نشان داده نمی‌شود.":"Copy it now; it is not shown again.","همین دستگاه":"This device","هنوز تست نشده":"Not tested yet","هنوز توکنی ساخته نشده است.":"No token yet.","هنوز داده‌ی کافی نیست.":"Not enough data yet.","هنوز رویدادی ثبت نشده است.":"No events yet.","هنوز رویدادی ثبت نشده است. قطع و وصل شدن تانل‌ها اینجا می‌آید.":"No events yet. Tunnels going down and coming back appear here.","هنوز سروری وصل نشده":"No server connected yet","هنوز سروری وصل نشده است.":"No server connected yet.","هنوز قطع است، از {} پیش":"Still down, since {} ago","هنوز نتیجه‌ای نیست":"No result yet","هنوز پشتیبانی نیست.":"No backup yet.","هنگام اتصال مشخص می‌شود":"Set when it connects","هیچ مسیر پشتیبانی جواب نداد":"No backup route answered","هیچ مشکلی اندازه‌گیری نشده است.":"No problem measured.","هیچ پشتیبانی روی هر دو سرور آماده نیست.":"No backup is ready on both servers.","و {} دقیقه":"and {} min","وب‌هوک":"Webhook","ورود":"Sign in","ورود دومرحله‌ای":"Two-step login","ورود دومرحله‌ای خاموش شد":"Two-step login turned off","ورود دومرحله‌ای روشن شد":"Two-step login turned on","ورود ناموفق تکراری":"Repeated failed sign-ins","ورودهای فعال":"Active sign-ins","ورودهای فعال همه‌ی کاربران":"Active sign-ins of all users","وصل":"Up","وصل از":"Up since","وصل شد":"Connected","وصل شدن دوباره‌ی تانل":"A tunnel comes back","وصل شدن نود به پنل":"A node connects to the panel","وصل:":"Up:","وضعیت":"Status","وضعیت ۲۴ ساعت گذشته":"Last 24 hours","وقتی این سرور به پنل وصل شود، منابع و نسخه‌اش اینجا می‌آید.":"When this server connects to the panel, its resources and version appear here.","وقتی دستور اجرا شود، همین‌جا وصل شدنش را می‌بینید.":"When the command runs, you will see it connect here.","وقتی فقط TCP عبور می‌کند.":"When only TCP gets through.","وقتی فقط ترافیک شبیه وب رد می‌شود.":"When only web-like traffic gets through.","وقتی پر شد":"When it is reached","وقتی پروتکل اصلی درست شد، برگرد":"Go back when the primary protocol works again","ویرایش":"Edit","ویرایش {}":"Edit {}","ویرایش پورت‌ها":"Edit ports","پاسخی نرسید.":"No answer.","پایین‌تر":"Move down","پر شدن جدول اتصال‌ها":"Connection table filling up","پر شدن حافظه":"Memory filling up","پر شدن پردازنده":"CPU filling up","پرترافیک‌ترین اول":"Busiest first","پردازنده":"CPU","پردازنده بیشتر از (٪)":"CPU above (%)","پردازنده‌ی سرور {}٪ پر است":"The server's CPU is {}% busy","پردازنده‌ی پر":"Processor busy","پروتکل":"Protocol","پروتکل اصلی":"Primary protocol","پروتکل تانل":"Tunnel protocol","پروتکل فعلی":"Current protocol","پروتکل‌های کرنل":"Kernel protocols","پروتکل‌هایی که نصب نشده‌اند در این فهرست نیستند. با تست هرکدام، نیازهایشان نصب می‌شود.":"Protocols that are not installed are not in this list. Testing one installs what it needs.","پروفایل":"Profile","پروفایل ({})":"Profile ({})","پشتیبان":"Backup","پشتیبان آماده: {}":"Backup ready: {}","پشتیبان بعدی":"Next backup","پشتیبان ساخته شد":"Backup created","پشتیبان‌های این سرور":"Backups on this server","پشتیبان‌گیری":"Back up now","پشتیبان‌گیری خودکار کامل نشد":"The automatic backup did not finish","پنل را از این به بعد با این آدرس باز کنید:":"From now on open the panel at this address:","پنل سعی می‌کند آن را دوباره بسازد. اگر درست نشد، سرویس را از تنظیمات ری‌استارت کنید.":"The panel tries to create it again. If that does not help, restart the service from the settings.","پنل مثل قبل کار می‌کند.":"The panel keeps working as before.","پهنای باند اضافه مصرف می‌کند.":"Uses extra bandwidth.","پورت":"Port","پورت SSH":"SSH port","پورت SSH، پورت پنل و پورت‌های استثنا هیچ‌وقت فوروارد نمی‌شوند.":"The SSH port, the panel port and excluded ports are never forwarded.","پورت TCP":"TCP port","پورت {} باز است، {} از ۳ اتصال برقرار شد، میانگین {} ms":"Port {} is open, {} of 3 connections succeeded, average {} ms","پورت {} برای SSH یا پنل رزرو است و بازیابی رد می‌شود.":"Port {} is reserved for SSH or the panel and the restore is refused.","پورت با تانل دیگری تداخل دارد: {}":"The port overlaps another tunnel: {}","پورت تانل":"Tunnel port","پورت را برنامه‌ی دیگری گرفته است: {}":"Another program is using the port: {}","پورت روی ایران":"Port on Iran","پورت روی خارج":"Port on Foreign","پورت پنل":"Panel port","پورت ۲۰۸۰ ایران به ۴۴۳ خارج،":"Iran port 2080 to Foreign 443,","پورت‌فوروارد با Multiplexing؛ آی‌پی داخلی و TUN ندارد":"Port forwarding with multiplexing; no inner IP and no TUN","پورت‌فوروارد مستقیم با بیشترین سادگی؛ تنها حالت Backhaul که TCP و UDP را با هم می‌برد.":"Direct port forwarding at its simplest; the only Backhaul mode that carries TCP and UDP together.","پورت‌ها":"Ports","پورت‌ها دوباره فقط به همین سرور می‌روند.":"The ports go to this server only again.","پورت‌ها ذخیره شد":"Ports saved","پورت‌ها را وارد کنید، یا all برای همه.":"Enter ports, or all for every port.","پورت‌ها:":"Ports:","پورت‌های {}":"Ports of {}","پورت‌های این تانل بین سرورهای انتخاب‌شده پخش می‌شوند. سرویس شما باید روی همه‌ی آن‌ها روی همین پورت‌ها اجرا شود. تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند.":"This tunnel's ports are spread over the selected servers. Your service must run on all of them on the same ports. Tunnels restart for a few seconds.","پورت‌های این تانل را بین چند سرور خارج پخش کنید، یا یک سرور را پشتیبان بگذارید.":"Spread this tunnel's ports over several Foreign servers, or set one server as a backup.","پورت‌های این تانل روی سرور ایران تنظیم می‌شوند":"This tunnel's ports are set on the Iran server","پورت‌های فوروارد شده":"Forwarded ports","پورت‌هایی که از ایران به خارج می‌روند":"Ports that go from Iran to Foreign","پوشه":"Folder","پکت‌لاس":"Packet loss","پیام آزمایشی":"Test message","پیام آزمایشی SUTAW Tunnel":"SUTAW Tunnel test message","پیام ارسال شد":"Message sent","پیام ارسال نشد. تلگرام از این سرور باز نیست و هیچ سرور خارجی هم به پنل وصل نیست.":"The message was not sent. Telegram is not reachable from this server and no Foreign server is connected to the panel.","پیشنهاد:":"Suggestion:","پیش‌فرض":"Default","پیش‌نمایش بازیابی":"Restore preview","پیش‌نمایش قوانین":"Preview rules","پینگ":"Ping","پینگ داخل تانل":"Ping inside the tunnel","پینگ، TCP، UDP، اندازه‌ی بسته، سرعت دو طرف و مسیر واقعی کاربر را بررسی می‌کند. حدود ۳۰ ثانیه طول می‌کشد و همین‌جا نتیجه می‌دهد.":"Checks ping, TCP, UDP, packet size, speed in both directions and the real user path. Takes about 30 seconds and shows the result here.","پیکربندی":"Configuration","چند دقیقه است که پایین نیامده.":"It has not come down for several minutes.","چند ورود ناموفق به پنل":"Several failed sign-ins to the panel","چیدمان خودکار":"Auto layout","چیزی پیدا نشد.":"Nothing found.","کار":"Action","کاربر":"User","کاربر «{}» و توکن‌هایی که ساخته حذف می‌شوند.":"User \"{}\" and the tokens they made will be deleted.","کاربر تازه":"New user","کاربر زیاد":"Many users","کاربر ساخته شد":"User created","کاربران":"Users","کارت":"Cards","کانال‌ها":"Channels","کانفیگ Backhaul (توکن پنهان است)":"Backhaul config (token hidden)","کد QR":"QR code","کد برنامه‌ی گوشی یا کد بازیابی":"Phone app code or recovery code","کد درست نیست. ساعت گوشی و سرور باید دقیق باشد":"Wrong code. The clocks of the phone and the server must be right","کد دومرحله‌ای درست نیست یا قبلاً استفاده شده است.":"The two-step code is wrong or already used.","کد را با برنامه‌ی گوشی اسکن کنید":"Scan the code with your phone app","کد یک‌بار مصرف است و ۲۴ ساعت اعتبار دارد.":"The code works once and expires in 24 hours.","کد ۶ رقمی برنامه":"6-digit code from the app","کدام خبرها فرستاده شود":"Which news to send","کدام هشدارها":"Which alerts","کرنل":"Kernel","کرنل این آمار را نمی‌دهد":"The kernel does not report this","کرنل این سرور از {} پشتیبانی نمی‌کند":"This server's kernel does not support {}","کرنل این سرور از این نوع تانل پشتیبانی نمی‌کند":"This server's kernel does not support this tunnel type","کرنل این سرور پشتیبانی نمی‌کند":"This server's kernel does not support it","کرنل لینوکس":"Linux kernel","کلید امضا (اختیاری)":"Signing key (optional)","کلید خصوصی":"Private key","کمتر از ۱۴ روز دیگر منقضی می‌شود":"Expires in less than 14 days","کمترین تاخیر":"Lowest latency","کم‌ترین سربار و بیشترین سرعت، وقتی مسیر پروتکل ۴۷ را عبور می‌دهد.":"The least overhead and the most speed, when the path lets protocol 47 through.","کم‌سربارترین تانل روی UDP (FOU).":"The lowest-overhead tunnel over UDP (FOU).","کنار تانل IPIP فعلی قابل آزمایش نیست":"Cannot be tested beside the current IPIP tunnel","کندتر است و بعضی دیتاسنترها ICMP را محدود می‌کنند.":"Slower, and some data centres limit ICMP.","کوچک‌تر":"Zoom out","کپی":"Copy","کپی شد":"Copied","گرفتن دوباره":"Get it again","گرفتن گواهی":"Get a certificate","گرفتن گواهی در حال انجام است":"A certificate request is already running","گزارش کارها":"Activity log","گم شدن":"Loss","گم شدن بسته":"Packet loss","گم شدن بسته (۱ دقیقه)":"Packet loss (1 min)","گم شدن بسته بیشتر از (٪)":"Packet loss above (%)","گم شدن زیاد بسته‌ها":"Heavy packet loss","گواهی {} {}":"Certificate {} {}","گواهی آی‌پی فقط برای آی‌پی عمومی همین سرور گرفته می‌شود":"An IP certificate can only be issued for this server's public IP","گواهی خودم را دارم":"I have my own certificate","گواهی نام دامنه یا آی‌پی ندارد":"The certificate has no domain name or IP","گواهی نصب شد":"Certificate installed","گواهی و کلید خوانا نیستند یا به هم نمی‌خورند":"The certificate and key are unreadable or do not match","گواهی پنل":"Panel certificate","گواهی پنل خودامضا است؛ گزینه‌ی -k بررسی آن را کنار می‌گذارد. هر توکن تا ۱۲۰ درخواست در دقیقه مجاز است.":"The panel certificate is self-signed; -k skips checking it. Each token may make 120 requests a minute.","گواهی پنل کمتر از ۲۱ روز دیگر منقضی می‌شود":"The panel certificate expires in less than 21 days","گواهی کامل (fullchain)":"Full certificate (fullchain)","گواهی گرفته نشد":"The certificate was not issued","گوش می‌دهد":"Listening","گیت‌هاب از این سرور در دسترس نیست":"GitHub is not reachable from this server","گیرنده‌ها، با کاما":"Recipients, comma separated","یا":"or","یا این پروتکل در مسیر فیلتر شده یا سرویس تانل روی آن سرور متوقف است.":"Either this protocol is filtered on the path or the tunnel service on that server stopped.","یادآوری قطعی هر چند دقیقه":"Remind about an outage every N minutes","یک آی‌پی یا نام دامنه‌ی درست وارد کنید":"Enter a valid IP or domain name","یک بار روی سرور خارج اجرا کنید:":"Run this once on the Foreign server:","یک سال":"One year","یک نسخه به فضای S3 هم بفرست":"Also send a copy to S3 storage","یکپارچگی":"Integrity","۱ ثانیه":"1 second","۱) دستور رله‌ها":"1) Relay command","۱۰ ثانیه":"10 seconds","۲) اعمال مسیر":"2) Apply the route","۲۴ ساعت":"24 hours","۳ ثانیه":"3 seconds","۳۰ روز":"30 days","۶ ثانیه":"6 seconds","۷ روز":"7 days","۹۰ روز":"90 days","✅ پیام آزمایشی پنل SUTAW-Gre":"✅ SUTAW-Gre panel test message","تانل‌های پورت‌فوروارد «همه‌ی پورت‌ها» ندارند؛ اول در تنظیمات تانل فهرست پورت‌ها را بنویسید":"Port-forwarding tunnels have no “all ports”; list the ports in the tunnel settings first","تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است":"Port-forwarding tunnels need the panel on the Iran server","اتصال دو سرور شبیه بازدید HTTPS از یک سایت معروف دیده می‌شود؛ برای مسیرهایی که تانل‌ها را شناسایی و می‌بندند. TCP و UDP هر دو رد می‌شوند.":"The link between the servers looks like an HTTPS visit to a well-known site; for paths that recognise and block tunnels. Carries both TCP and UDP.","پورت‌فوروارد است و آی‌پی داخلی نمی‌سازد. سرور خارج باید به سایت پوششی دسترسی داشته باشد. پورت 443 طبیعی‌تر است.":"A port forwarder: it creates no tunnel IP. The Foreign server must be able to reach the cover site. Port 443 looks most natural.","وقتی UDP بسته است: بسته‌ها شبیه TCP دیده می‌شوند ولی مثل UDP رفتار می‌کنند، پس کندی TCP داخل TCP را ندارد.":"For when UDP is blocked: packets look like TCP but behave like UDP, so there is no TCP-over-TCP slowdown.","فایروال‌هایی که حالت اتصال TCP را دقیق دنبال می‌کنند ممکن است آن را ببندند.":"Firewalls that track TCP connection state strictly may block it.","استتار":"Stealth","ترافیک شبیه چیز دیگری دیده می‌شود":"Traffic looks like something else","سایت پوششی (SNI)":"Cover site (SNI)","اتصال دو سرور شبیه بازدید از این سایت دیده می‌شود. خالی: www.nvidia.com":"The link between the servers looks like a visit to this site. Empty: www.nvidia.com","پورت 443 طبیعی‌تر است، اگر روی سرور خارج آزاد باشد. خالی: پورت خودکار.":"Port 443 looks most natural, if it is free on the Foreign server. Empty: automatic port.","مرا به خاطر بسپار":"Remember me","۳۰ روز روی این دستگاه":"30 days on this device","به خاطر سپرده شده":"Remembered","گواهی معتبر پنل گرفته نشد":"The panel could not get a trusted certificate","اگر پروتکلی بسته شود، پنل پروتکل دیگری را جایگزین می‌کند.":"If a protocol gets blocked, the panel swaps in another one.","تانل‌های شما، همیشه زیر نظر":"Your tunnels, always in sight","قطعی را همراه با علتش می‌بینید.":"You see outages together with their cause.","نمایش":"Show","پنهان":"Hide","ورود به پنل":"Sign in","ورود دومرحله‌ای، سطح دسترسی و گواهی معتبر.":"Two-step login, roles and a trusted certificate.","امتیاز سلامت تانل‌های روشن":"Health score of the running tunnels","با وصل شدن تانل، سلامت آن اینجا می‌آید.":"Once a tunnel connects, its health shows here.","تاخیر میانگین":"Average latency","{} تانل دارای اختلال است":"{} tunnels are degraded","تانل {} دارای اختلال است":"Tunnel {} is degraded","{} تانل قطع است":"{} tunnels are down","تانل {} قطع است":"Tunnel {} is down","جستجوی پروتکل":"Search protocols","در حال بررسی تانل‌ها":"Checking the tunnels","دستور اتصال را بسازید و روی سرور دیگر اجرا کنید.":"Create the join command and run it on the other server.","مرورگر هنوز برای این پنل هشدار امنیتی می‌دهد":"Your browser still shows a security warning for this panel","ناسازگار":"Not supported","همه‌چیز سالم است":"Everything is fine","همه‌ی تانل‌ها (":"All tunnels (","همه‌ی تانل‌ها متوقف‌اند":"All tunnels are stopped","هنوز سروری وصل نیست":"No server connected yet","پروتکلی با این جستجو پیدا نشد.":"No protocol matches this search.","پنل تا چند دقیقه‌ی دیگر خودش گواهی معتبر می‌گیرد.":"The panel will get a trusted certificate by itself within a few minutes.","پنل خودش برای گرفتن این گواهی تلاش می‌کند؛ با دکمه‌ی زیر همین حالا هم می‌شود.":"The panel tries to get this certificate by itself; the button below does it right now.","پنل در حال گرفتن گواهی معتبر است. حدود یک دقیقه بعد صفحه را ببندید و دوباره باز کنید.":"The panel is getting a trusted certificate. Close the page and open it again in about a minute.","گرفتن خودکار خاموش است چون گواهی را حذف کرده‌اید. با گرفتن دوباره روشن می‌شود.":"Automatic fetching is off because you removed the certificate. Getting one again turns it back on.","گرفتن گواهی معتبر نشد:":"Could not get a trusted certificate:","گواهی معتبر حذف شده است و خودکار گرفته نمی‌شود.":"The trusted certificate was removed and is not fetched automatically.","نصب می‌شود":"Will be installed","تانل‌های روشن":"Running tunnels","بهترین اول":"Best first","سریع‌ترین به ایران":"Fastest to Iran","سریع‌ترین به خارج":"Fastest to Foreign","به ترتیب دسته":"By group","دسته":"Group","همه‌ی دسته‌ها":"All groups","جواب داده":"Working","هر پروتکل به صورت یک تانل موقت بین همین دو سرور تست می‌شود و تانل اصلی قطع نمی‌شود. تست سرعت در هر جهت حداکثر حدود":"Each protocol is tested as a temporary tunnel between the same two servers; the main tunnel stays up. A speed test uses at most about","پهنای باند مصرف می‌کند. نتیجه‌ها تا ۱۴ روز نگه داشته می‌شوند و ترتیب پشتیبان‌های خودکار از همین‌ها ساخته می‌شود.":"of bandwidth in each direction. Results are kept for 14 days and set the order of the automatic backups.","امتیاز بر اساس":"Score by","پیشنهاد برای این مسیر":"Recommended for this path","، به خارج":", to Foreign","، تاخیر":", latency","استفاده از این پروتکل":"Use this protocol","«تست همه» را بزنید تا بهترین پروتکل این مسیر پیشنهاد شود.":"Press \"Test all\" to get a recommendation for this path.","تست‌شده":"Tested","آخرین تست":"Last test","پروتکلی با این فیلتر پیدا نشد.":"No protocol matches this filter.","روی این مسیر هنوز تست نشده است.":"Not tested on this path yet.","در آخرین تست جواب نداد":"Did not answer in the last test","موقع اولین استفاده نصب می‌شود":"Installed on first use","انتخاب":"Select","پورت‌فوروارد رمزنگاری‌شده؛ بر پایه‌ی BackPack از AminMGMT":"Encrypted port forwarding, based on BackPack by AminMGMT","BackPack (چهار ترنسپورت رمزنگاری‌شده)":"BackPack (four encrypted transports)","TCP با رمزنگاری Noise بدون امضای قابل تشخیص؛ TCP و UDP هر دو رد می‌شوند.":"TCP with Noise encryption and no recognisable signature; carries TCP and UDP.","پورت‌فوروارد است و آی‌پی داخلی نمی‌سازد. هر دو سرور باید 6.4 یا تازه‌تر باشند.":"Port forwarding only, no tunnel addresses. Both servers need 6.4 or newer.","داخل TLS و وب‌سوکت با اثر انگشت مرورگر؛ اتصال‌های زیاد روی چند اتصال.":"Inside TLS and WebSocket with a browser fingerprint; many connections over a few.","برای مسیر پرتلفات: بسته‌ی گم‌شده بدون ارسال دوباره ترمیم می‌شود.":"For lossy paths: a lost packet is repaired without sending it again.","پورت‌فوروارد است. روی UDP کار می‌کند؛ اگر مسیر UDP را می‌بندد وصل نمی‌شود.":"Port forwarding only. Runs over UDP; it cannot connect where the path blocks UDP.","QUIC با TLS 1.3؛ روی مسیری که UDP باز است.":"QUIC with TLS 1.3, for paths where UDP is open.","{} در کنار تانل آزمایش شد و جواب قابل قبولی نداد":"{} was tested beside the tunnel and did not answer well enough","{} وصل نشد و تنظیم قبلی برگشت":"{} did not connect and the previous setting was restored","اندازه‌گیری دوم کامل نشد":"The second measurement did not finish","این پورت از تنظیمات تانل حذف شد":"This port was removed from the tunnel's settings","بار پردازنده‌ی این سرور: {} روی {} هسته":"CPU load on this server: {} on {} cores","برنامه دوباره روی این پورت گوش می‌دهد":"A program is listening on this port again","تانل با تغییر نوع به {} دوباره وصل شد":"The tunnel came back after changing type to {}","تانل با همان نوع دوباره وصل شد":"The tunnel came back with the same type","تانل متوقف شد، نه اینکه دوباره وصل شده باشد":"The tunnel was stopped; it did not reconnect","تانل یا سرور دیگری از همین سرور وصل است، پس اینترنت آن کار می‌کند":"Another tunnel or server is connected from here, so this server's internet works","تشخیص تازه: {}":"New diagnosis: {}","تغییر به {} انجام نشد":"Changing to {} was not carried out","تغییر خودکار نوع برای این تانل خاموش است":"Automatic type change is off for this tunnel","جدول اتصال‌های فایروال (conntrack) {}٪ پر است":"The firewall connection table (conntrack) is {}% full","داده‌ی آزمایشی از داخل تانل رد نشد":"Test data did not get through the tunnel","در چند ثانیه پینگ داخل تانل، {} بسته به سرور {} رسید و {} بسته برگشت":"In a few seconds of pings inside the tunnel, {} packets reached the {} server and {} came back","دستور ساخت دوباره‌ی تانل برای سرور مقابل فرستاده شد":"The other server was told to rebuild the tunnel","رابط تانل روی این سرور بالا است":"The tunnel interface on this server is up","رابط تانل روی این سرور وجود ندارد":"The tunnel interface is missing on this server","ساخت دوباره‌ی تانل روی این سرور اجرا شد":"The tunnel was rebuilt on this server","ساخت دوباره‌ی تانل روی این سرور ناموفق بود":"Rebuilding the tunnel on this server failed","سرور {} الان به پنل گزارش نمی‌دهد":"The {} server is not reporting to the panel now","سرور {} بار اول جواب داد ولی اندازه‌گیری کامل نشد. پنل دو دقیقه‌ی دیگر دوباره بررسی می‌کند.":"The {} server answered once but the measurement did not finish. The panel checks again in two minutes.","سرور {} روشن است و به پنل گزارش می‌دهد":"The {} server is on and reporting to the panel","سرور {} گزارش داد رابط تانلش وجود ندارد":"The {} server reported that its tunnel interface is missing","علت قطعی مشخص نشد":"The cause could not be determined","نوع تانل این سرور: {}، سرور {}: {}":"Tunnel type on this server: {}, on the {} server: {}","نوع تانل به {} عوض شد":"The tunnel type was changed to {}","هر دو سرور روشن‌اند، پس احتمالاً این پروتکل در مسیر فیلتر شده یا فایروالی جلوی آن است. ری‌استارت معمولاً کمکی نمی‌کند؛ نوع تانل را عوض کنید.":"Both servers are on, so this protocol is probably filtered on the path or blocked by a firewall. A restart usually does not help; change the tunnel type.","هیچ مسیر پشتیبانی جواب نداد؛ بعداً دوباره آزمایش می‌شود":"No backup path answered; they will be tested again later","پینگ 1.1.1.1 و 8.8.8.8 و 4.2.2.4 هم جواب نداد":"Pings to 1.1.1.1, 8.8.8.8 and 4.2.2.4 got no answer either","پینگ آی‌پی {} بیرون از تانل جواب نداد":"A ping to {} outside the tunnel got no answer","پینگ آی‌پی {} بیرون از تانل: {} میلی‌ثانیه":"Ping to {} outside the tunnel: {} ms","پینگ مقصدهای دیگر اینترنت جواب داد":"Pings to other internet hosts were answered","چند بررسی پشت سر هم: هیچ برنامه‌ای روی پورت {} سرور خارج گوش نمی‌داد":"Several checks in a row: nothing was listening on port {} of the Foreign server","جزئیات قطعی":"Outage details","علت مشخص است":"Cause known","علت احتمالی":"Probable cause","علت نامشخص":"Cause unknown","ثبت شد":"Recorded","رفع شد":"Resolved","در جریان":"Ongoing","تانل حذف شده":"Deleted tunnel","وضعیت اتصال پیش و پس از قطعی":"Connection before and after the outage","نیمه‌وصل":"Partly connected","قبل، هنگام و بعد":"Before, during and after","برای این بازه داده‌ای نگه داشته نشده است. داده‌ی دقیقه‌ای ۸ روز می‌ماند.":"No data is kept for this period. Minute data stays for 8 days.","افت کیفیت ثبت شد":"A loss of quality was recorded","مشکل شروع شد":"The problem started","بار)":"times)","← رله":"→ relay","باز کردن تانل":"Open tunnel","دانلود گزارش":"Download report","علت و پیشنهاد":"Cause and advice","شواهد":"Evidence","برای این مورد شواهدی ثبت نشده است. شواهد از این نسخه به بعد ثبت می‌شود.":"No evidence was recorded for this one. Evidence is recorded from this version on.","روند رویداد":"What happened","قطعی‌ها و اختلال‌ها":"Outages and faults","بازگشت به فهرست":"Back to the list","میانگین زمان بازیابی":"Average recovery time","موردی با این فیلتر نیست.":"Nothing matches this filter.","هنوز هیچ قطعی یا اختلالی ثبت نشده است.":"No outage or fault has been recorded yet.","قطعی‌ها":"Outages","اختلال":"Fault","شروع":"Start","پایان":"End","مدت":"Duration","مسیر":"Path","نوع تانل":"Tunnel type","FRP و Rathole":"FRP and Rathole","WireGuard داخل QUIC با Hysteria 2":"WireGuard inside QUIC with Hysteria 2","WireGuard داخل QUIC با Hysteria 2؛ برای مسیرهای پرتأخیر یا با بسته‌ی گمشده.":"WireGuard inside QUIC with Hysteria 2; for slow or lossy paths.","روی UDP است؛ اگر مسیر UDP را ببندد وصل نمی‌شود.":"Runs over UDP; it cannot connect if the path blocks UDP.","مثل Hysteria 2، ولی بسته‌ها شبیه داده‌ی تصادفی‌اند نه QUIC؛ برای مسیرهایی که QUIC را می‌بندند.":"Like Hysteria 2, but the packets look like random data instead of QUIC; for paths that block QUIC.","اگر مسیر کل UDP را ببندد کمکی نمی‌کند.":"No help if the path blocks all UDP.","WireGuard که یک تانل معکوس آن را حمل می‌کند":"WireGuard carried by a reverse tunnel","WireGuard داخل اتصال TLS ابزار FRP؛ برای مسیرهایی که UDP بسته است.":"WireGuard inside FRP's TLS connection; for paths where UDP is blocked.","FRP با ظاهر وب‌سوکت؛ وقتی فقط ترافیک وب عبور می‌کند.":"FRP that looks like a WebSocket; for when only web traffic gets through.","آدرس وب‌سوکت آن مخصوص FRP و قابل شناسایی است.":"Its WebSocket address is specific to FRP and can be recognised.","WireGuard داخل Rathole با رمز Noise؛ سبک و بدون دست‌دادن TLS که شناسایی شود.":"WireGuard inside Rathole with Noise encryption; light, with no TLS handshake to recognise."};
// ---------------- language. Persian is what the code says; English (EN, built from src/web/en.json) is put over it.
// Everything the page shows passes the observer below, including messages that come from the server.
const LANG = (() => { try { return localStorage.getItem("sutaw.lang") === "en" ? "en" : "fa"; } catch (e) { return "fa"; } })();
const LOCALE = LANG === "fa" ? "fa-IR" : "en-GB";
const FA_RE = /[\u0600-\u06FF]/;
const squeeze = (s) => s.replace(/\s+/g, " ").trim();
// Keys with {} are sentences with values in them; the longest fixed text is tried first.
const EN_PATTERNS = LANG === "fa" ? [] : Object.keys(EN).filter((k) => k.includes("{}"))
  .sort((a, b) => b.replace(/\{\}/g, "").length - a.replace(/\{\}/g, "").length)
  .map((k) => ({ re: new RegExp("^" + k.split("{}").map((p) => p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("([\\s\\S]*?)") + "$"), en: EN[k] }));
const translated = new Map();
function tr(s, depth = 0) {
  if (LANG === "fa" || typeof s !== "string" || !FA_RE.test(s)) return s;
  const core = squeeze(s);
  let out = translated.get(core);
  if (out === undefined) {
    out = EN[core];
    if (out === undefined && depth < 3) {
      for (const p of EN_PATTERNS) {
        const m = p.re.exec(core);
        if (!m) continue;
        let i = 0;
        out = p.en.replace(/\{\}/g, () => tr(m[++i] || "", depth + 1));
        break;
      }
    }
    // Several messages joined into one line.
    if (out === undefined && depth < 3) {
      const parts = core.split(/( · |، |(?<=\.) )/);
      if (parts.length > 1) out = parts.map((x, i) => (i % 2 ? (x === "، " ? ", " : x) : tr(x, depth + 1))).join("");
    }
    if (out === undefined) out = core;
    if (translated.size < 4000) translated.set(core, out);
  }
  return (/^\s/.test(s) ? " " : "") + out + (/\s$/.test(s) ? " " : "");
}
const ATTRS = ["placeholder", "title", "aria-label", "data-label"];
function translateNode(n) {
  if (n.nodeType === 3) { const t = tr(n.nodeValue); if (t !== n.nodeValue) n.nodeValue = t; return; }
  if (n.nodeType !== 1 || n.tagName === "SCRIPT" || n.tagName === "STYLE" || n.tagName === "TEXTAREA") return;
  for (const a of ATTRS) { const v = n.getAttribute(a); if (v && FA_RE.test(v)) n.setAttribute(a, tr(v)); }
  n.childNodes.forEach(translateNode);
}
if (LANG !== "fa") {
  document.documentElement.lang = "en";
  document.documentElement.dir = "ltr";
  new MutationObserver((list) => {
    for (const m of list) {
      if (m.type === "childList") m.addedNodes.forEach(translateNode);
      else if (m.type === "characterData") translateNode(m.target);
      else { const v = m.target.getAttribute(m.attributeName); if (v && FA_RE.test(v)) m.target.setAttribute(m.attributeName, tr(v)); }
    }
  }).observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ATTRS });
  translateNode(document.documentElement);
}
function setLang(lang) {
  try { localStorage.setItem("sutaw.lang", lang); } catch (e) { return; }
  location.reload();
}

// ---------------- helpers
const $ = (id) => document.getElementById(id);
const fa = new Intl.NumberFormat(LOCALE);
const S = { state: null, timer: null, view: "", proto: {}, seen: 0 };

// h("div.card", {onclick}, child, "text") - text is always inserted as text, never as HTML.
function h(spec, props, ...kids) {
  const [tag, ...cls] = spec.split(".");
  const e = document.createElement(tag || "div");
  if (cls.length) e.className = cls.join(" ");
  for (const k in props || {}) {
    const v = props[k];
    if (v == null || v === false) continue;
    if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (k in e && k !== "list" && typeof v !== "string") e[k] = v;
    else e.setAttribute(k, v === true ? "" : v);
  }
  add(e, kids);
  return e;
}
function add(e, kids) {
  for (const k of kids.flat(Infinity)) if (k != null && k !== false) e.append(k instanceof Node ? k : document.createTextNode(k));
  return e;
}
function svg(tag, attrs, ...kids) {
  const e = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const k in attrs) if (attrs[k] != null) e.setAttribute(k, attrs[k]);
  return add(e, kids);
}
const icon = (n) => { const s = svg("svg", { class: "ic" }); s.append(svg("use", { href: "#i-" + n })); return s; };
// Rebuild a part of the page only when the data it shows has changed.
function slot(node, data, build) {
  const sig = JSON.stringify(data);
  if (node._sig === sig) return;
  node._sig = sig;
  node.replaceChildren();
  add(node, [build()]);
}

const errors = [
  [/^forbidden$/, () => "سطح دسترسی شما برای این کار کافی نیست"],
  [/overlaps between tunnel/, (m) => "پورت با تانل دیگری تداخل دارد: " + m],
  [/is reserved \(SSH/, (m) => "این پورت برای SSH، پنل یا استثناها رزرو است: " + m],
  [/already exists/, () => "برای این آی‌پی از قبل تانل وجود دارد"],
  [/Only one tunnel can forward/, () => "فقط یک تانل می‌تواند «همه‌ی پورت‌ها» را بفرستد"],
  [/Invalid ports|invalid ports/, () => "فرمت پورت‌ها درست نیست"],
  [/Invalid Foreign IPv4|invalid foreign IP/, () => "آی‌پی سرور خارج معتبر نیست"],
  [/kernel does not support/, () => "کرنل این سرور از این نوع تانل پشتیبانی نمی‌کند"],
  [/GOST could not be downloaded/, () => "فایل GOST از گیت‌هاب دانلود نشد. فایل را روی سرور کپی کنید و دستور mdtun carrier-install را با مسیر فایل بزنید"],
  [/OpenVPN could not be installed/, () => "OpenVPN نصب نشد؛ دستور apt-get install openvpn را روی سرور بزنید"],
  [/^no answer$/, () => "جواب نداد؛ این پروتکل در مسیر باز نیست"],
  [/Port (\d+) is used/, (m) => "پورت را برنامه‌ی دیگری گرفته است: " + m],
  [/WireGuard tools could not/, () => "ابزار WireGuard نصب نشد؛ دستور apt-get install wireguard-tools را روی سرور بزنید"],
  [/has no token yet/, () => "اول دستور اتصال را یک بار روی سرور مقابل اجرا کنید"],
  [/Another SUTAW|Deployment busy/, () => "عملیات دیگری در حال انجام است؛ چند ثانیه دیگر دوباره بزنید"],
  [/Invalid name/, () => "نام معتبر نیست (حداکثر ۴۰ حرف، بدون علامت خاص)"]
];
function trErr(m) {
  for (const [re, f] of errors) if (re.test(m)) return f(m);
  return m || "خطای ناشناخته";
}
async function api(method, path, body) {
  const opt = { method, headers: { "X-SUTAW": "1" }, credentials: "same-origin" };
  if (body !== undefined) { opt.headers["Content-Type"] = "application/json"; opt.body = JSON.stringify(body); }
  let r;
  try { r = await fetch("api/" + path, opt); } catch (e) { throw Object.assign(new Error("ارتباط با پنل قطع است"), { net: true }); }
  const j = await r.json().catch(() => ({}));
  if (r.status === 401) { showLogin(); throw Object.assign(new Error("دوباره وارد شوید"), { auth: true }); }
  if (!r.ok || j.ok === false) throw new Error(trErr(j.error || "خطا " + r.status));
  return j;
}
function toast(msg, kind) {
  const t = h("div.toast" + (kind ? "." + kind : ""), null, msg);
  $("toasts").append(t);
  setTimeout(() => t.remove(), kind === "err" ? 7000 : 3500);
}
// Runs an action from a button: disables it, shows errors, refreshes.
async function act(btn, fn, done) {
  btn.disabled = true;
  try { const r = await fn(); if (done) toast(done); await refresh(); return r; }
  catch (e) { toast(e.message, "err"); }
  finally { btn.disabled = false; }
}
const button = (label, cls, fn) => h("button.btn" + (cls ? "." + cls : ""), { type: "button", onclick: (e) => fn(e.currentTarget) }, label);
const ltr = (t) => h("bdi.ltr", null, t);
const mono = (t) => h("bdi.mono", null, t);

function rate(b) {
  if (b == null) return "—";
  if (b >= 1e9) return (b / 1e9).toFixed(2) + " Gb/s";
  if (b >= 1e6) return (b / 1e6).toFixed(1) + " Mb/s";
  if (b >= 1e3) return (b / 1e3).toFixed(b < 1e4 ? 1 : 0) + " Kb/s";
  return Math.round(b) + " b/s";
}
// Decimal units, like the traffic quotas of hosting providers.
function bytes(b) {
  if (b == null) return "—";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0;
  while (b >= 1000 && i < 4) { b /= 1000; i++; }
  return (i && b < 100 ? b.toFixed(1) : Math.round(b)) + " " + u[i];
}
function dur(s) {
  s = Math.max(0, Math.round(s));
  if (s < 60) return fa.format(s) + " ثانیه";
  if (s < 3600) return fa.format(Math.floor(s / 60)) + " دقیقه";
  if (s < 86400) return fa.format(Math.floor(s / 3600)) + " ساعت" + (s % 3600 >= 60 ? " و " + fa.format(Math.floor(s % 3600 / 60)) + " دقیقه" : "");
  return fa.format(Math.floor(s / 86400)) + " روز";
}
const fmtTime = new Intl.DateTimeFormat(LOCALE, { hour: "2-digit", minute: "2-digit" });
const fmtDay = new Intl.DateTimeFormat(LOCALE, { day: "numeric", month: "long" });
const fmtShort = new Intl.DateTimeFormat(LOCALE, { day: "numeric", month: "numeric" });
const when = (t) => { const d = new Date(t * 1000); return d.toDateString() === new Date().toDateString() ? "امروز " + fmtTime.format(d) : fmtDay.format(d) + "، " + fmtTime.format(d); };
const newer = (a, b) => { const x = String(a || 0).split("."), y = String(b || 0).split("."); for (let i = 0; i < 3; i++) if (+(x[i] || 0) !== +(y[i] || 0)) return +(x[i] || 0) > +(y[i] || 0); return false; };
const last = (a) => (a && a.length ? a[a.length - 1] : null);
const pct = (v) => v == null ? "—" : (v >= 99.995 ? "100" : v.toFixed(v > 99 ? 2 : 1)) + "%";

function copyText(txt) {
  const fallback = () => {
    const ta = h("textarea"); ta.value = txt; ta.style.cssText = "position:fixed;opacity:0";
    document.body.append(ta); ta.select(); document.execCommand("copy"); ta.remove();
  };
  (navigator.clipboard ? navigator.clipboard.writeText(txt).catch(fallback) : Promise.resolve(fallback())).then(() => toast("کپی شد"));
}
const cmdBox = (txt) => h("div.cmd", null, h("code", null, txt), button("کپی", "primary", () => copyText(txt)));

// ---------------- modal
let modalFocus = null;
function openModal(title, ...body) {
  modalFocus = document.activeElement;
  $("modal-title").textContent = title;
  $("modal-body").replaceChildren();
  $("modal").querySelector(".modal-card").classList.remove("wide");
  add($("modal-body"), body);
  $("modal").classList.remove("hidden");
  const f = $("modal-body").querySelector("input,select,button");
  (f || $("modal-close")).focus();
}
function closeModal() { $("modal").classList.add("hidden"); if (modalFocus) modalFocus.focus(); }
$("modal-close").addEventListener("click", closeModal);
$("modal").addEventListener("mousedown", (e) => { if (e.target === $("modal")) closeModal(); });
document.addEventListener("keydown", (e) => {
  if ($("modal").classList.contains("hidden")) return;
  if (e.key === "Escape") closeModal();
  if (e.key === "Tab") {
    const f = [...$("modal").querySelectorAll("button,input,select,a")].filter((x) => !x.disabled && x.offsetParent);
    if (e.shiftKey && document.activeElement === f[0]) { e.preventDefault(); f[f.length - 1].focus(); }
    else if (!e.shiftKey && document.activeElement === f[f.length - 1]) { e.preventDefault(); f[0].focus(); }
  }
});
function confirmBox(title, text, label, fn) {
  const ok = button(label, "primary", async (b) => { if (await act(b, async () => { await fn(); return true; })) closeModal(); });
  openModal(title, h("div.form", null, h("p", null, text), h("div.actions", null, ok, button("انصراف", "", closeModal))));
  ok.focus();
}

// ---------------- tooltip
function tip(node, build) {
  node.addEventListener("pointermove", (e) => {
    const t = $("tip");
    t.replaceChildren(); add(t, [build()]);
    t.classList.remove("hidden");
    t.style.left = Math.max(8, Math.min(e.clientX + 14, innerWidth - t.offsetWidth - 8)) + "px";
    t.style.top = Math.max(8, e.clientY - t.offsetHeight - 12) + "px";
  });
  node.addEventListener("pointerleave", () => $("tip").classList.add("hidden"));
}
// Small per-browser choices: theme, table view, positions. Never secrets.
function pref(key, value) {
  try { if (value === undefined) return localStorage.getItem("sutaw." + key); localStorage.setItem("sutaw." + key, value); } catch (e) { /* private mode */ }
  return null;
}

// ---------------- charts (time always runs left to right)
function niceMax(v) {
  if (!(v > 0)) return 1;
  const p = Math.pow(10, Math.floor(Math.log10(v)));
  for (const m of [1, 2, 2.5, 5, 10]) if (v <= m * p) return m * p;
}
function axis(root, w, H, pad, max, fmt) {
  for (let i = 0; i <= 2; i++) {
    const y = pad.t + (H - pad.t - pad.b) * (1 - i / 2);
    root.append(svg("line", { x1: pad.l, x2: w, y1: y, y2: y, stroke: "var(--grid)" }),
      svg("text", { x: pad.l - 8, y: y + 4, "text-anchor": "end" }, fmt(max * i / 2)));
  }
}
function bucketLabel(t, size) {
  const d = new Date(t * 1000);
  return size >= 86400 ? fmtDay.format(d) : size > 3600 ? fmtDay.format(d) + "، از " + fmtTime.format(d) : fmtTime.format(d);
}
// Stacked columns: received + sent per bucket.
function trafficChart(box, data, size) {
  const draw = () => {
    const w = box.clientWidth; if (!w) return;
    const H = 220, pad = { l: 58, t: 10, b: 26 }, max = niceMax(Math.max(...data.map((d) => d.rx + d.tx)));
    const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "نمودار ترافیک" });
    axis(root, w, H, pad, max, bytes);
    const step = (w - pad.l) / data.length, bw = Math.min(24, step * 0.66), base = H - pad.b, k = (base - pad.t) / max;
    const every = Math.ceil(data.length / (w < 560 ? 4 : 8));
    data.forEach((d, i) => {
      const x = pad.l + i * step, bx = x + (step - bw) / 2;
      const col = (y0, hgt, color, round) => {
        if (hgt < 0.5) return;
        const r = round ? Math.min(4, hgt, bw / 2) : 0;
        root.append(svg("path", { fill: color, d: `M${bx} ${y0}v${-(hgt - r)}q0 ${-r} ${r} ${-r}h${bw - 2 * r}q${r} 0 ${r} ${r}v${hgt - r}z` }));
      };
      const a = d.rx * k, b = d.tx * k, gap = a > 3 && b > 3 ? 2 : 0;
      col(base, a, "var(--s1)", b < 0.5); col(base - a - gap, Math.max(0, b - gap), "var(--s2)", true);
      if ((data.length - 1 - i) % every === 0)
        root.append(svg("text", { x: x + step / 2, y: H - 8, "text-anchor": "middle" }, size >= 21600 ? fmtShort.format(new Date(d.t * 1000)) : fmtTime.format(new Date(d.t * 1000))));
      const hit = svg("rect", { class: "hit", x, y: pad.t, width: step, height: base - pad.t });
      tip(hit, () => [h("b", null, bucketLabel(d.t, size)), h("div", null, h("i.key.s1"), "دریافت ", ltr(bytes(d.rx))), h("div", null, h("i.key.s2"), "ارسال ", ltr(bytes(d.tx)))]);
      root.append(hit);
    });
    box.replaceChildren(root);
  };
  watchSize(box, draw);
}
function latencyChart(box, data) {
  const draw = () => {
    const w = box.clientWidth; if (!w) return;
    const H = 180, pad = { l: 58, t: 12, b: 26 }, vals = data.map((d) => d.rtt).filter((v) => v != null), max = niceMax(Math.max(...vals) * 1.1);
    const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "نمودار تاخیر" });
    axis(root, w, H, pad, max, (v) => +v.toFixed(1) + " ms");
    const step = (w - pad.l) / data.length, base = H - pad.b, X = (i) => pad.l + (i + 0.5) * step, Y = (v) => base - v / max * (base - pad.t);
    let d = "", open = false;
    data.forEach((p, i) => {
      if (p.rtt == null) { open = false; return; }
      const alone = !open && (i === data.length - 1 || data[i + 1].rtt == null);
      d += (open ? "L" : "M") + X(i).toFixed(1) + " " + Y(p.rtt).toFixed(1) + (alone ? "h0.01" : "");
      open = true;
    });
    root.append(svg("path", { d, fill: "none", stroke: "var(--s1)", "stroke-width": 2, "stroke-linecap": "round", "stroke-linejoin": "round" }));
    const every = Math.ceil(data.length / (w < 560 ? 4 : 8));
    data.forEach((p, i) => {
      if ((data.length - 1 - i) % every === 0)
        root.append(svg("text", { x: X(i), y: H - 8, "text-anchor": "middle" }, (data.length > 150 ? fmtShort : fmtTime).format(new Date(p.t * 1000))));
      const hit = svg("rect", { class: "hit", x: pad.l + i * step, y: pad.t, width: step, height: base - pad.t });
      tip(hit, () => [h("b", null, when(p.t)), h("div", null, "تاخیر ", ltr(p.rtt == null ? "بدون پاسخ" : p.rtt.toFixed(1) + " ms")), h("div", null, "پکت‌لاس ", ltr(p.loss == null ? "—" : p.loss.toFixed(1) + "%"))]);
      root.append(hit);
    });
    box.replaceChildren(root);
  };
  watchSize(box, draw);
}
function watchSize(box, draw) {
  if (box._ro) box._ro.disconnect();
  let w = 0;
  box._ro = new ResizeObserver(() => { if (box.clientWidth !== w) { w = box.clientWidth; draw(); } });
  box._ro.observe(box);
}
function strip(data) {
  const e = h("div.strip", { role: "img", "aria-label": "وضعیت ۲۴ ساعت گذشته" });
  for (const b of data) {
    const c = b.up == null ? "" : b.up >= 99 ? ".ok" : b.up >= 80 ? ".warn" : ".bad";
    const i = h("i" + c);
    tip(i, () => [h("b", null, when(b.t) + " تا " + fmtTime.format(new Date((b.t + 1800) * 1000))), b.up == null ? "ثبت نشده" : ["وصل: ", ltr(pct(b.up))]]);
    e.append(i);
  }
  return e;
}
function segmented(options, value, onpick) {
  const e = h("div.seg", { role: "group" });
  for (const [v, label] of options) e.append(h("button", { type: "button", "aria-pressed": String(v === value), onclick: (ev) => {
    e.querySelectorAll("button").forEach((b) => b.setAttribute("aria-pressed", String(b === ev.currentTarget))); onpick(v);
  } }, label));
  return e;
}
// Traffic card shared by the usage page and the tunnel page.
function historyCard(title, path, withLatency) {
  let rng = "24h", table = false, data = null;
  const body = h("div.stack"), card = h("section.card", null, h("div.card-head", null, h("h2", null, title),
    segmented([["24h", "۲۴ ساعت"], ["7d", "۷ روز"], ["30d", "۳۰ روز"]], rng, (v) => { rng = v; load(); })), body);
  const draw = () => {
    const sum = data.traffic.reduce((a, d) => ({ rx: a.rx + d.rx, tx: a.tx + d.tx }), { rx: 0, tx: 0 });
    body.replaceChildren();
    const box = h("div.chart");
    add(body, [h("div.card-head", null, h("div.legend", null, h("span", null, h("i.key.s1"), "دریافت ", ltr(bytes(sum.rx))), h("span", null, h("i.key.s2"), "ارسال ", ltr(bytes(sum.tx)))),
      button(table ? "نمودار" : "جدول", "quiet", () => { table = !table; draw(); }))]);
    if (table) add(body, [h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "دریافت", "ارسال"].map((x) => h("th", null, x)))),
      h("tbody", null, data.traffic.slice().reverse().map((d) => h("tr", null, h("td", null, bucketLabel(d.t, data.bucket)), h("td.n", null, ltr(bytes(d.rx))), h("td.n", null, ltr(bytes(d.tx))))))))]);
    else if (sum.rx + sum.tx === 0) add(body, [h("div.empty", null, "در این بازه ترافیکی ثبت نشده است.")]);
    else { add(body, [box]); trafficChart(box, data.traffic, data.bucket); }
    if (withLatency && !table && data.latency.some((d) => d.rtt != null)) {
      const l = h("div.chart"); add(body, [h("h3", null, rng === "24h" ? "تاخیر" : "تاخیر ۷ روز گذشته"), l]); latencyChart(l, data.latency);
    }
  };
  async function load() { try { data = await api("GET", path + "?range=" + rng); draw(); if (card.onhistory) card.onhistory(data); } catch (e) { if (!e.auth) body.textContent = e.message; } }
  card.reload = load; load();
  return card;
}

// ---------------- shared parts
const STATUS = { online: "سالم", degraded: "دارای اختلال", "no-reply": "قطع", down: "ساخته نشده", disabled: "متوقف", checking: "در حال بررسی", switching: "در حال تغییر" };
const P = (id) => S.proto[id] || { id, name: id, net: "", enc: false, group: "kernel", level: "stable", fit: "", limit: "", deps: "", overhead: 0 };
const GROUPS = [["kernel", "کرنل", "بیشترین سرعت، بدون رمزنگاری"], ["encrypted", "رمزنگاری‌شده", "داده‌ها در مسیر رمز می‌شوند"], ["carrier", "داخل TLS، وب‌سوکت، QUIC و KCP", "WireGuard که GOST آن را حمل می‌کند"], ["reverse", "FRP و Rathole", "WireGuard که یک تانل معکوس آن را حمل می‌کند"], ["hysteria", "Hysteria 2", "WireGuard داخل QUIC با Hysteria 2"], ["stealth", "استتار", "ترافیک شبیه چیز دیگری دیده می‌شود"], ["emergency", "اضطراری", "برای وقتی که مسیرهای معمول فیلتر شده‌اند"], ["backhaul", "Backhaul", "پورت‌فوروارد با Multiplexing؛ آی‌پی داخلی و TUN ندارد"], ["backpack", "BackPack", "پورت‌فوروارد رمزنگاری‌شده؛ بر پایه‌ی BackPack از AminMGMT"]];
const POLICY = { balanced: "متعادل", speed: "بیشترین سرعت", latency: "کمترین تاخیر", stability: "بیشترین پایداری", secure: "فقط رمزنگاری‌شده" };
const netLabel = (p) => ({ gre: "IP 47", ipip: "IP 4", udp: "UDP", tcp: "TCP", icmp: "ICMP", dns: "DNS 53" })[p.net] || "";
const isIran = () => S.state.server.role === "iran";
const otherSide = () => isIran() ? "خارج" : "ایران";
// What the signed-in person may do; the server checks it again.
const ROLE = { viewer: "بیننده", operator: "اپراتور", admin: "مدیر", owner: "مالک" };
const can = (role) => Object.keys(ROLE).indexOf(S.me ? S.me.role : "viewer") >= Object.keys(ROLE).indexOf(role);
const tname = (t) => t.name || "تانل " + fa.format(t.id);
const isDown = (t) => t.status === "no-reply" || t.status === "down";
// What the measurements say, on top of the plain up/down state.
const look = (t) => t.status === "online" && t.health.score != null && t.health.score < 70 ? "degraded" : t.status;
const stateTag = (t) => h("span.state." + look(t), null, STATUS[look(t)]);
const ms = (v) => v == null ? "—" : (v < 10 ? v.toFixed(1) : Math.round(v)) + " ms";
const metric = (label, v, sub) => h("div.m", null, h("span", null, label), h("b", null, ltr(v)), sub ? h("small", null, sub) : null);
const panelCard = (title, side, ...body) => h("section.card", null, h("div.card-head", null, h("h2", null, title), side || null), body);
const pageHead = (title, ...acts) => h("div.page-head", null, h("h1", null, title), acts.length ? h("div.actions", null, acts) : null);
const protoTag = (id) => h("span.proto", null, P(id).enc ? icon("lock") : null, ltr(P(id).name));

function ring(score, size) {
  const r = 15.5, c = 2 * Math.PI * r, cls = score == null ? "none" : score >= 85 ? "ok" : score >= 60 ? "warn" : "bad";
  const e = svg("svg", { class: "ring " + cls + (size ? " " + size : ""), viewBox: "0 0 40 40", role: "img", "aria-label": "امتیاز سلامت " + (score == null ? "نامشخص" : score) },
    svg("circle", { cx: 20, cy: 20, r, class: "back" }), !score ? null : svg("circle", { cx: 20, cy: 20, r, class: "fill", "stroke-dasharray": c * (score || 0) / 100 + " " + c, transform: "rotate(-90 20 20)" }),
    svg("text", { x: 20, y: 24.3, "text-anchor": "middle" }, score == null ? "—" : String(score)));
  return e;
}
const PART = { loss: ["گم شدن بسته", "%"], jitter: ["نوسان تاخیر", " ms"], rtt: ["تاخیر بیشتر از معمول", " ms"], service: ["سرویس خاموش", ""], conntrack: ["پر شدن جدول اتصال‌ها", "%"], cpu: ["پردازنده‌ی پر", "%"], mtu: ["بسته‌ی بزرگ رد نمی‌شود", ""] };
const healthWhy = (t) => t.health.parts.length ? t.health.parts.map((p) => h("div.why", null, h("span", null, PART[p.key][0], " ", p.key === "mtu" ? null : ltr(p.value + PART[p.key][1])), h("b", null, ltr("−" + p.points))))
  : [h("p.hint", null, t.health.score == null ? "هنوز داده‌ی کافی نیست." : t.health.score === 0 ? "تانل جواب نمی‌دهد." : "هیچ مشکلی اندازه‌گیری نشده است.")];

const isForward = (id) => ["backhaul", "backpack", "reality"].includes(P(id).kind);
// One direction of the wire. The dashes run faster the more traffic there is.
function lane(cls, bits) {
  const i = h("i.lane." + cls);
  i.style.setProperty("--dur", Math.max(0.45, Math.min(2.8, 3 - Math.log10(Math.max(10, bits || 0)) / 3)).toFixed(2) + "s");
  return i;
}
// The two servers and the tunnel between them, drawn with Iran on the left.
function route(t) {
  let iran = isIran() ? t.local_tun : t.peer_tun, out = isIran() ? t.peer_tun : t.local_tun;
  if (isForward(t.type)) { iran = "پورت‌ها"; out = "127.0.0.1"; }   // no tunnel addresses: the ports are forwarded directly
  const toOut = last(isIran() ? t.tx_hist : t.rx_hist), toIran = last(isIran() ? t.rx_hist : t.tx_hist);
  const end = (name, addr) => h("div.end", null, h("span.node-ic", null, icon("server")), h("span", null, h("b", null, name), mono(addr)));
  return h("div.route." + look(t), null, end("ایران", iran), h("div.wire", null, h("div.flow", { "aria-hidden": "true" }, lane("up", toOut), lane("down.back", toIran)),
    h("span.via", null, P(t.type).enc ? icon("lock") : null, ltr(P(t.type).name))), end("خارج", out));
}
// Start the full test of one tunnel and show how it ended, without leaving the list.
function testButton(t) {
  const x = t.test, run = x && x.state === "running";
  const b = button(run ? "در حال تست..." : "تست", "small", (e) => act(e, () => api("POST", "tunnels/" + t.id + "/test", {}))); b.disabled = run || !t.enabled || !can("operator"); b.setAttribute("aria-label", "تست " + tname(t));
  const v = !x || run ? null : x.state === "error" ? ["bad", "تست کامل نشد"] : { ok: ["ok", "تست سالم"], warn: ["warn", "تست با هشدار"], fail: ["bad", "تست ناموفق"] }[x.verdict];
  return h("span.testline", null, b, run ? h("span.mark.run.spin") : v ? h("a.tag-" + v[0], { href: "#/t/" + t.id + "/diag", title: when(x.at) }, v[1]) : null);
}
function spark(a, cls) {
  const v = a.filter((x) => x != null).slice(-40), max = Math.max(1, ...v), n = Math.max(1, v.length - 1);
  const d = v.map((y, i) => (i ? "L" : "M") + (i / n * 100).toFixed(1) + " " + (30 - y / max * 26).toFixed(1)).join("") || "M0 30h100";
  return svg("svg", { class: "spark " + (cls || ""), viewBox: "0 0 100 32", preserveAspectRatio: "none", "aria-hidden": "true" },
    svg("path", { class: "area", d: d + "L100 32L0 32Z" }), svg("path", { class: "edge", d }));
}
function problem(t, compact) {
  const acts = [];
  if (t.op) return h("div.notice." + (t.op.done ? (t.op.ok ? "ok" : "warn") : "info"), null, h("div", null, h("h3", null, trErr(t.op.text))));
  if (!isDown(t)) return null;
  if (!compact && t.managed && !t.link.up && t.join) acts.push(button("دستور اتصال", "", () => joinModal(t)));
  if (compact) acts.push(h("a.btn", { href: "#/t/" + t.id }, "بررسی و رفع"));
  const d = t.diag;
  return h("div.notice", null, h("div", null, h("h3", null, compact ? tname(t) + ": " : "", d ? d.title : "تانل جواب نمی‌دهد؛ در حال پیدا کردن علت..."),
    h("p", null, d ? d.hint : "این بررسی حدود ۱۵ ثانیه طول می‌کشد.")), acts.length ? h("div.actions", null, acts) : null);
}
// Live throughput of the last minutes, received and sent.
function liveChart(box, rx, tx) {
  const w = box.clientWidth; if (!w) return;
  const H = 190, pad = { l: 64, t: 10, b: 12 }, n = Math.max(rx.length, tx.length, 2), max = niceMax(Math.max(1000, ...rx, ...tx));
  const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "سرعت لحظه‌ای" });
  axis(root, w, H, pad, max, rate);
  const X = (i, len) => pad.l + (i + n - len) / (n - 1) * (w - pad.l - 4), Y = (v) => H - pad.b - v / max * (H - pad.t - pad.b);
  for (const [a, c] of [[rx, "var(--s1)"], [tx, "var(--s2)"]]) {
    if (!a.length) continue;
    const d = a.map((v, i) => (i ? "L" : "M") + X(i, a.length).toFixed(1) + " " + Y(v).toFixed(1)).join("");
    root.append(svg("path", { d: d + `L${X(a.length - 1, a.length).toFixed(1)} ${H - pad.b}L${X(0, a.length).toFixed(1)} ${H - pad.b}Z`, fill: c, "fill-opacity": 0.12 }),
      svg("path", { d, fill: "none", stroke: c, "stroke-width": 2, "stroke-linejoin": "round" }));
  }
  const hit = svg("rect", { class: "hit flat", x: pad.l, y: 0, width: Math.max(0, w - pad.l), height: H });
  let at = 0;
  hit.addEventListener("pointermove", (e) => { const b = hit.getBoundingClientRect(); at = Math.round((e.clientX - b.left) / b.width * (n - 1)); }, true);
  tip(hit, () => { const i = (a) => a[at - (n - a.length)]; return [h("b", null, at >= n - 1 ? "همین حالا" : fa.format((n - 1 - at) * 3) + " ثانیه پیش"), h("div", null, h("i.key.s1"), "دریافت ", ltr(rate(i(rx)))), h("div", null, h("i.key.s2"), "ارسال ", ltr(rate(i(tx))))]; });
  root.append(hit);
  box.replaceChildren(root);
}
const liveLegend = (rx, tx) => h("div.legend", null, h("span", null, h("i.key.s1"), "دریافت ", ltr(rate(rx))), h("span", null, h("i.key.s2"), "ارسال ", ltr(rate(tx))));
const sumSeries = (ts, k) => { const n = Math.max(0, ...ts.map((t) => t[k].length)), out = Array(n).fill(0); for (const t of ts) t[k].forEach((v, i) => { out[i + n - t[k].length] += v; }); return out; };
function save(name, type, text) {
  const a = h("a", { href: URL.createObjectURL(new Blob([text], { type })), download: name });
  document.body.append(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
}
const csv = (rows) => "\ufeff" + rows.map((r) => r.map((c) => '"' + String(c == null ? "" : c).replace(/^([=+\-@])/, "'$1").replace(/"/g, '""') + '"').join(",")).join("\r\n");

// ---------------- protocol picker
function support(id, link, ports) {
  const sv = S.state.server, here = (sv.types || []).includes(id), later = (sv.installable || []).includes(id);
  if (isForward(id) && !isIran()) return ["no", "فقط وقتی پنل روی سرور ایران است"];
  if (isForward(id) && ports === "all") return ["no", "فهرست پورت می‌خواهد؛ «همه‌ی پورت‌ها» ندارد"];
  if (sv.types && !here && !later) return ["no", "کرنل این سرور پشتیبانی نمی‌کند"];
  if (link && link.up && link.types) {
    if (!link.types.includes(id) && !(link.installable || []).includes(id)) return ["no", link.version && link.version !== sv.version ? "اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید" : "سرور مقابل پشتیبانی نمی‌کند"];
    if (!link.types.includes(id)) return ["install", "روی سرور مقابل خودکار نصب می‌شود"];
  }
  return sv.types && !here ? ["install", "نیازهایش خودکار نصب می‌شود"] : ["ok", "آماده"];
}
const wantsDomain = (p) => p.net === "dns" || p.kind === "reality";
const carries = (p) => p.kind !== "backhaul" || p.via === "tcp" ? "هر دو" : p.via === "udp" ? "فقط UDP" : "فقط TCP";
// Change the protocol of a tunnel on both servers, after saying what will happen.
function switchType(t, type, opts) {
  confirmBox("تغییر به " + P(type).name, t.link.up ? "هر دو سرور با هم تغییر می‌کنند و اتصال چند ثانیه قطع می‌شود. اگر پروتکل جدید جواب ندهد، خودکار به قبلی برمی‌گردد."
    : "سرور مقابل به پنل وصل نیست؛ بعد از تغییر باید دستور اتصال را روی آن هم اجرا کنید و تا آن موقع تانل قطع است.", "تغییر پروتکل", async () => {
    const r = await api("POST", "tunnels/" + t.id + "/type", Object.assign({ type, port: "", dial: t.dial }, opts));
    if (r.command) setTimeout(() => joinModal(Object.assign({}, t, { join: r.command })), 50);
  });
}
// The list of protocols beside the details of the chosen one. opts.results adds the last test of each
// on this path; opts.footer is shown under the details (the apply button and its fields).
function protoPicker(value, link, onpick, ports, opts) {
  const o = opts || {}, e = h("div.picker"), info = h("div.pk-info"), none = h("p.hint.pk-none.hidden", null, "پروتکلی با این جستجو پیدا نشد.");
  let only = "all", results = o.results || {};
  e.value = value;
  const draw = () => {
    const p = P(e.value), s = support(e.value, link, ports), r = results[e.value];
    info.replaceChildren(); add(info, [h("div.pk-head", null, h("h3", null, p.enc ? icon("lock") : null, ltr(p.name)), p.level === "beta" ? h("span.badge", null, "آزمایشی") : null, h("span.grow"), h("span.pk-state", null, h("span.dot." + s[0]), s[1])),
      h("p", null, p.fit), h("p.hint", null, p.limit),
      h("dl.facts", null, [["انتقال", ltr(netLabel(p) || "—")], ["رمزنگاری", p.enc ? "دارد" : "ندارد"], ["عبور TCP و UDP", carries(p)], ["سربار هر بسته", ["backhaul", "backpack", "reality"].includes(p.kind) ? "بسته به تنظیمات" : ltr("~" + p.overhead + " B")]].map(([a, b]) => h("div", null, h("dt", null, a), h("dd", null, b)))),
      !o.results ? null : h("div.pk-test", null, !r ? h("span.hint", null, "روی این مسیر هنوز تست نشده است.")
        : r.ok ? [ring(r.score), metric("به ایران", rate(r.down)), metric("به خارج", rate(r.up)), metric("تاخیر", ms(r.rtt)), h("small.hint", null, when(r.t))]
          : [h("span.tag-bad", null, "در آخرین تست جواب نداد"), h("span", null, trErr(r.error)), h("small.hint", null, when(r.t))])]);
  };
  // Beside each name: how fast it was on this path, or that it did not answer.
  const mark = (b) => {
    const r = results[b.dataset.id], box = b.querySelector(".pi-res");
    box.replaceChildren(); box.className = "pi-res" + (r ? r.ok ? " tag-ok" : " tag-bad" : "");
    if (r) add(box, [r.ok ? ltr(rate(Math.max(r.down || 0, r.up || 0))) : "ناموفق"]);
  };
  const filter = () => {
    const q = search.value.trim().toLowerCase();
    let shown = 0;
    for (const g of groups) {
      let n = 0;
      for (const b of g.querySelectorAll(".pitem")) {
        const p = P(b.dataset.id);
        const hit = (!q || [p.name, p.id, netLabel(p), p.fit].join(" ").toLowerCase().includes(q))
          && (only === "all" || (only === "worked" ? !!(results[p.id] && results[p.id].ok) : only === "ready" ? b.dataset.s === "ok" : only === "tcp" ? p.net === "tcp" : p.enc));
        b.classList.toggle("hidden", !hit); if (hit) n++;
      }
      g.classList.toggle("hidden", !n); shown += n;
    }
    none.classList.toggle("hidden", !!shown);
  };
  const search = h("input", { type: "search", placeholder: "جستجوی پروتکل", "aria-label": "جستجوی پروتکل", oninput: filter, onkeydown: (ev) => { if (ev.key === "Enter") ev.preventDefault(); } });
  const groups = GROUPS.map(([g, title, sub]) => h("div.pk-group", null, h("div.pick-title", null, h("b", null, title), h("span", null, sub)), h("div.pk-items", null, Object.values(S.proto).filter((p) => p.group === g).map((p) => {
    const [s, why] = support(p.id, link, ports);
    return h("button.pitem", { type: "button", disabled: s === "no", "aria-pressed": String(p.id === value), "data-id": p.id, "data-s": s, title: why, onclick: () => {
      e.value = p.id; e.querySelectorAll(".pitem").forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.id === p.id))); draw(); if (onpick) onpick(p.id);
    } }, h("span.dot." + s), h("span.pi-name", null, p.enc ? icon("lock") : null, h("span", null, ltr(p.name))), h("span.pi-net", null, netLabel(p) ? ltr(netLabel(p)) : null), h("span.pi-res"));
  }))));
  const list = h("div.pk-list", null, groups, none);
  add(e, [h("div.pick-bar", null, search, segmented([["all", "همه"], o.results ? ["worked", "جواب داده"] : null, ["ready", "آماده"], ["tcp", "TCP"], ["enc", "رمزدار"]].filter(Boolean), only, (v) => { only = v; filter(); })),
    h("div.pk", null, list, h("div.pk-detail", null, info, o.footer || null)),
    h("p.pk-legend.hint", null, h("span.dot.ok"), "آماده", h("span.dot.install"), "موقع اولین استفاده نصب می‌شود")]);
  e.setResults = (r) => { results = r; e.querySelectorAll(".pitem").forEach(mark); draw(); filter(); };
  e.querySelectorAll(".pitem").forEach(mark);
  draw();
  // Open the list at the chosen protocol.
  requestAnimationFrame(() => { const on = list.querySelector("[aria-pressed=true]"); if (on && on.offsetTop > list.clientHeight - 60) list.scrollTop = on.offsetTop - list.clientHeight / 2; });
  return e;
}

// ---------------- add a server, step by step
const PORTS_RE = /^(\d+(-\d+|:\d+)?)( \d+(-\d+|:\d+)?)*$/;
const normPorts = (v) => v.replace(/[،,]/g, " ").replace(/\s+/g, " ").trim().toLowerCase();
const PORT_HINT = ["با فاصله جدا کنید: ", mono("2050"), " همان پورت، ", mono("2080:443"), " پورت ۲۰۸۰ ایران به ۴۴۳ خارج، ", mono("3000-3100"), " بازه، ", mono("all"), " همه‌ی پورت‌ها."];
function addModal() {
  const iran = isIran(), known = new Set(S.state.tunnels.map((t) => t.id));
  const d = { name: "", peer: "", type: ["gre", "vxlan"].concat(Object.keys(S.proto)).find((k) => support(k)[0] !== "no") || "gre", ports: "" };
  let step = 0, created = null, timer = null;
  const titles = ["سرورها", "پروتکل", "پورت‌ها", "بررسی", "اتصال"], box = h("div.form");
  const head = () => h("ol.wizard", null, titles.map((t, i) => h("li" + (i < step ? ".done" : i === step ? ".now" : ""), i === step ? { "aria-current": "step" } : null, h("i", null, i < step ? "✓" : fa.format(i + 1)), h("span", null, t))));
  const err = h("div.form-err", { role: "alert" });
  const show = (body, next, label) => {
    err.textContent = "";
    const ok = h("button.btn.primary", { type: "submit" }, label || "ادامه");
    const form = h("form.form", { onsubmit: async (e) => { e.preventDefault(); err.textContent = ""; ok.disabled = true; try { await next(); } catch (x) { err.textContent = x.message; } finally { ok.disabled = false; } } }, body, err,
      h("div.actions.spread", null, step ? button("قبلی", "", () => { step--; draw(); }) : h("span"), ok));
    box.replaceChildren(head(), form);
    const f = form.querySelector("input"); if (f) f.focus();
  };
  const draw = () => {
    const card = box.closest(".modal-card"); if (card) card.classList.toggle("wide", step === 1);
    if (step === 0) {
      const name = h("input", { maxlength: "40", value: d.name, placeholder: iran ? "مثلاً فنلاند" : "مثلاً تهران ۱" }), ip = h("input", { dir: "ltr", value: d.peer, placeholder: "65.109.0.0" });
      show([h("label.field", null, h("span", null, "نام سرور " + otherSide()), name), iran ? h("label.field", null, h("span", null, "آی‌پی سرور خارج (اختیاری)"), ip, h("small.hint", null, "اگر خالی باشد، سرور هنگام اجرای دستور خودش معرفی می‌شود.")) : null],
        () => { d.name = name.value.trim(); d.peer = ip.value.trim(); step++; draw(); });
    } else if (step === 1) {
      const pick = protoPicker(d.type, null, (k) => { d.type = k; });
      show([pick, h("p.hint", null, "بعداً با یک کلیک عوض می‌شود، و اگر این پروتکل در مسیر بسته شود پنل خودش پروتکل دیگری را آزمایش و جایگزین می‌کند.")], () => { step++; draw(); });
    } else if (step === 2) {
      const ports = h("input", { dir: "ltr", value: d.ports, placeholder: "2050 2080:443" });
      show([h("label.field", null, h("span", null, "پورت‌هایی که از ایران به خارج می‌روند"), ports), h("p.hint", null, PORT_HINT)], () => {
        const p = normPorts(ports.value);
        if (p !== "all" && !PORTS_RE.test(p)) throw new Error(p ? "فرمت پورت‌ها درست نیست." : "پورت‌ها را وارد کنید، یا all برای همه.");
        if (p === "all" && isForward(d.type)) throw new Error("این پروتکل فهرست پورت می‌خواهد؛ «all» ندارد.");
        d.ports = p; step++; draw();
      });
    } else if (step === 3) {
      show([h("dl.facts", null, [["نام", d.name || "خودکار"], ["سرور " + otherSide(), d.peer ? mono(d.peer) : "هنگام اتصال مشخص می‌شود"], ["پروتکل", ltr(P(d.type).name)], ["پورت‌ها", d.ports === "all" ? "همه، به جز SSH و پنل" : mono(d.ports)]].map(([a, b]) => [h("dt", null, a), h("dd", null, b)])),
        d.peer ? h("p.hint", null, "با ساختن تانل، تانل‌های دیگر چند ثانیه دوباره راه‌اندازی می‌شوند.") : null], async () => {
        const body = { name: d.name, ports: d.ports, type: d.type };
        created = d.peer ? await api("POST", "tunnels", Object.assign(body, { peer: d.peer })) : await api("POST", "invites", body);
        step++; draw(); refresh();
      }, "ساخت دستور اتصال");
    } else {
      const live = h("div.notice.info", null, h("div", null, h("h3", null, "منتظر اتصال سرور " + otherSide() + "..."), h("p", null, "وقتی دستور اجرا شود، همین‌جا وصل شدنش را می‌بینید.")));
      box.replaceChildren(head(), h("p", null, "این دستور را روی سرور " + otherSide() + " با دسترسی root اجرا کنید:"), cmdBox(created.command),
        h("p.hint", null, d.peer ? "این کد فقط برای همان سرور است و اجرای دوباره‌اش امن است." : "کد یک‌بار مصرف است و ۲۴ ساعت اعتبار دارد."), live, h("div.actions", null, button("بستن", "", closeModal)));
      timer = setInterval(() => {
        if ($("modal").classList.contains("hidden") || !box.isConnected) return clearInterval(timer);
        const t = S.state && S.state.tunnels.find((x) => d.peer ? x.peer === d.peer : !known.has(x.id));
        if (!t || t.status !== "online") return;
        clearInterval(timer);
        live.className = "notice ok"; live.replaceChildren(h("div", null, h("h3", null, "وصل شد"), h("p", null, "تاخیر ", ltr(ms(t.rtt)))), h("div.actions", null, button("اجرای تست کامل", "primary", () => { closeModal(); location.hash = "#/t/" + t.id + "/diag"; Tunnel.autotest = true; })));
      }, 1000);
    }
  };
  openModal("افزودن سرور " + otherSide(), box); draw();
}
function joinModal(t) {
  openModal("دستور اتصال سرور خارج", h("div.form", null, h("p", null, "روی سرور ", mono(t.peer), " با دسترسی root اجرا کنید:"), cmdBox(t.join),
    h("p.hint", null, "اجرای دوباره‌اش امن است: سرور را آپدیت و به پنل وصل می‌کند. پورت‌ها و نام تانل عوض نمی‌شوند.")));
}

// ---------------- QR code (ISO 18004, byte mode, level L, versions 1-10) for the two-step login secret, drawn locally
function qrMatrix(text) {
  const data = [...new TextEncoder().encode(text)], EC = [7, 10, 15, 20, 26, 18, 20, 24, 30, 18], BL = [1, 1, 1, 1, 1, 2, 2, 2, 2, 4], ALL = [26, 44, 70, 100, 134, 172, 196, 242, 292, 346];
  const v = ALL.findIndex((n, i) => n - EC[i] * BL[i] >= data.length + (i > 8 ? 3 : 2)) + 1;
  if (!v) throw new Error("too long");
  const ec = EC[v - 1], nb = BL[v - 1], room = ALL[v - 1] - ec * nb, size = 17 + 4 * v;
  let bits = "0100" + data.length.toString(2).padStart(v > 9 ? 16 : 8, "0") + data.map((b) => b.toString(2).padStart(8, "0")).join("");
  bits += "0".repeat(Math.min(4, room * 8 - bits.length)); bits += "0".repeat((8 - bits.length % 8) % 8);
  const words = bits.match(/.{8}/g).map((b) => parseInt(b, 2)); for (let i = 0; words.length < room; i++) words.push(i % 2 ? 17 : 236);
  // Reed-Solomon over GF(256)
  const exp = [], log = []; for (let i = 0, x = 1; i < 255; i++) { exp[i] = x; log[x] = i; x = x << 1 ^ (x > 127 ? 0x11d : 0); }
  const mul = (a, b) => a && b ? exp[(log[a] + log[b]) % 255] : 0;
  let gen = [1]; for (let i = 0; i < ec; i++) { const g = [...gen, 0]; gen.forEach((c, j) => { g[j + 1] ^= mul(c, exp[i]); }); gen = g; }
  const blocks = [], short = Math.floor(room / nb), long = room % nb;
  for (let i = 0, at = 0; i < nb; i++) {
    const d = words.slice(at, at += short + (i >= nb - long ? 1 : 0)), rem = [...d, ...Array(ec).fill(0)];
    for (let j = 0; j < d.length; j++) { const f = rem[j]; if (f) gen.forEach((c, k) => { rem[j + k] ^= mul(c, f); }); }
    blocks.push([d, rem.slice(d.length)]);
  }
  const out = []; for (let i = 0; i <= short; i++) for (const b of blocks) if (i < b[0].length) out.push(b[0][i]);
  for (let i = 0; i < ec; i++) for (const b of blocks) out.push(b[1][i]);
  const m = Array.from({ length: size }, () => Array(size).fill(null)), put = (y, x, on) => { if (y >= 0 && x >= 0 && y < size && x < size) m[y][x] = on ? 1 : 0; };
  for (const [cy, cx] of [[3, 3], [3, size - 4], [size - 4, 3]]) for (let y = -4; y < 5; y++) for (let x = -4; x < 5; x++) { const r = Math.max(Math.abs(y), Math.abs(x)); put(cy + y, cx + x, r !== 2 && r !== 4); }
  const al = v < 2 ? [] : v < 7 ? [6, 10 + 4 * v] : [6, 8 + 2 * v, 10 + 4 * v];
  for (const cy of al) for (const cx of al) if (m[cy][cx] === null) for (let y = -2; y < 3; y++) for (let x = -2; x < 3; x++) put(cy + y, cx + x, Math.max(Math.abs(y), Math.abs(x)) !== 1);
  for (let i = 8; i < size - 8; i++) { m[6][i] = m[i][6] = (i + 1) % 2; }
  const bch = (d, poly, n) => { let r = d << n; const top = poly.toString(2).length; while (r.toString(2).length >= top) r ^= poly << r.toString(2).length - top; return d << n | r; };
  const fmt = bch(8, 0x537, 10) ^ 0x5412;  // level L, mask 0
  for (let i = 0; i < 15; i++) {
    const b = fmt >> i & 1;
    put(i < 6 ? i : i < 8 ? i + 1 : size - 15 + i, 8, b); put(8, i < 8 ? size - 1 - i : i < 9 ? 7 : 14 - i, b);
  }
  m[size - 8][8] = 1;
  if (v > 6) { const ver = bch(v, 0x1f25, 12); for (let i = 0; i < 18; i++) { const a = Math.floor(i / 3), b = size - 11 + i % 3; m[a][b] = m[b][a] = ver >> i & 1; } }
  const stream = out.map((b) => b.toString(2).padStart(8, "0")).join(""); let at = 0;
  for (let x = size - 1, up = true; x > 0; x -= 2, up = !up) { if (x === 6) x--; for (let i = 0; i < size; i++) { const y = up ? size - 1 - i : i; for (const c of [x, x - 1]) if (m[y][c] === null) m[y][c] = +(stream[at++] || 0) ^ ((y + c) % 2 ? 0 : 1); } }
  return m;
}
function qrSvg(text) {
  const m = qrMatrix(text), n = m.length + 8;
  return svg("svg", { class: "qr", viewBox: `0 0 ${n} ${n}`, role: "img", "aria-label": "کد QR" }, svg("rect", { width: n, height: n, fill: "#fff" }), svg("path", { fill: "#000", d: m.flatMap((r, y) => r.map((on, x) => on ? `M${x + 4} ${y + 4}h1v1h-1z` : "")).join("") }));
}

// ---------------- dashboard
const avgSeries = (ts, k) => { const n = Math.max(0, ...ts.map((t) => t[k].length)); return Array.from({ length: n }, (_, i) => { const v = ts.map((t) => t[k][i - n + t[k].length]).filter((x) => x != null); return v.length ? v.reduce((a, b) => a + b, 0) / v.length : null; }); };
// The browser warning of a self-signed certificate, and what the panel is doing about it.
function certNotice(c) {
  if (!c || c.active || !can("owner")) return [];
  return [h("div.notice.warn", null, h("div", null, h("h3", null, "مرورگر هنوز برای این پنل هشدار امنیتی می‌دهد"),
    h("p", null, c.busy ? "پنل در حال گرفتن گواهی معتبر است. حدود یک دقیقه بعد صفحه را ببندید و دوباره باز کنید."
      : c.error ? ["گرفتن گواهی معتبر نشد: ", c.error] : !c.auto ? "گواهی معتبر حذف شده است و خودکار گرفته نمی‌شود." : "پنل تا چند دقیقه‌ی دیگر خودش گواهی معتبر می‌گیرد.")),
    h("div.actions", null, h("a.btn", { href: "#/settings/security" }, "گواهی پنل")))];
}
const Home = {
  title: "داشبورد",
  build(root) {
    for (const k of ["cert", "warn", "inv"]) this[k] = h("div.stack");
    this.hero = h("section.hero"); this.kpis = h("div.kpis");
    this.chart = h("div.chart"); this.leg = h("div"); this.top = h("section.card"); this.ev = h("section.card");
    add(root, [pageHead("داشبورد", h("a.btn.wide-only", { href: "#/topology" }, icon("topology"), "توپولوژی"), can("admin") && h("button.btn.primary.wide-only", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")),
      this.cert, this.warn, this.inv, this.hero, this.kpis,
      h("section.card", null, h("div.card-head", null, h("h2", null, "ترافیک زنده"), this.leg), this.chart),
      h("div.cols.wide-left", null, this.top, this.ev)]);
    this.next = 0;
  },
  update(s) {
    const ts = s.tunnels, used = ts.filter((t) => t.enabled), bad = used.filter(isDown), weak = ts.filter((t) => look(t) === "degraded"), wait = used.filter((t) => t.status === "checking" || t.status === "switching");
    const scores = used.filter((t) => t.health.score != null).map((t) => t.health.score), score = scores.length ? Math.round(scores.reduce((a, b) => a + b, 0) / scores.length) : null;
    const rx = sumSeries(ts, "rx_hist"), tx = sumSeries(ts, "tx_hist"), rtt = avgSeries(used, "rtt_hist");
    const conns = ts.every((t) => t.conns == null) ? null : ts.reduce((a, t) => a + (t.conns || 0), 0), month = ts.reduce((a, t) => a + (t.month ? t.month.rx + t.month.tx : 0), 0);
    const ups = used.map((t) => t.up24).filter((v) => v != null), up = ups.length ? ups.reduce((a, b) => a + b, 0) / ups.length : null;
    // Connected is not the same as healthy: name the worst measured problem instead of claiming all is well.
    const issue = used.filter((t) => t.health.parts.length && t.health.score < 85).sort((a, b) => a.health.score - b.health.score)[0], why = issue && issue.health.parts.slice().sort((a, b) => b.points - a.points)[0];
    const state = bad.length ? "bad" : weak.length ? "warn" : !used.length || wait.length ? "idle" : issue ? "warn" : "ok";
    const title = bad.length ? (bad.length === 1 ? "تانل " + tname(bad[0]) + " قطع است" : fa.format(bad.length) + " تانل قطع است")
      : weak.length ? (weak.length === 1 ? "تانل " + tname(weak[0]) + " دارای اختلال است" : fa.format(weak.length) + " تانل دارای اختلال است")
        : !ts.length ? "هنوز سروری وصل نیست" : !used.length ? "همه‌ی تانل‌ها متوقف‌اند" : wait.length ? "در حال بررسی تانل‌ها" : issue ? "تانل‌ها وصل‌اند، ولی باید بررسی شوند" : "همه‌چیز سالم است";
    const shown = ts.slice().sort((a, b) => (isDown(b) - isDown(a)) || (last(b.rx_hist) || 0) + (last(b.tx_hist) || 0) - (last(a.rx_hist) || 0) - (last(a.tx_hist) || 0)).slice(0, 3);
    this.hero.className = "hero " + state;
    slot(this.hero, [title, why && [why.key, why.value], score, shown.map((t) => [t.id, t.name, look(t), t.type, Math.round(t.rtt * 10), Math.round(Math.log10(10 + (last(t.rx_hist) || 0))), Math.round(Math.log10(10 + (last(t.tx_hist) || 0)))]), conns, Math.round(month / 1e7), up && up.toFixed(1), used.length], () => [
      h("div.hero-sum", null, h("div.hero-title", null, ring(score, "huge"), h("div", null, h("h2", null, title), h("p.hint", null, score == null ? "با وصل شدن تانل، سلامت آن اینجا می‌آید." : issue && !bad.length && !weak.length ? [tname(issue), ": ", PART[why.key][0], " ", ltr(why.value + PART[why.key][1])] : "امتیاز سلامت تانل‌های روشن"))),
        h("div.pills", null, [["آپتایم ۲۴ ساعت", pct(up)], ["اتصال‌های فعال", conns == null ? "—" : conns.toLocaleString("en-US")], ["مصرف این ماه", bytes(month)]].map(([l, v]) => h("span.pill", null, l, h("b", null, ltr(v)))))),
      h("div.hero-map", null, shown.length ? [shown.map((t) => h("a.leg-row", { href: "#/t/" + t.id }, h("div.leg-head", null, h("b", null, tname(t)), stateTag(t), h("span.grow"), h("span.hint", null, "تاخیر ", ltr(ms(t.rtt)))), route(t))),
        ts.length > shown.length ? h("a.link", { href: "#/tunnels" }, "همه‌ی تانل‌ها (", fa.format(ts.length), ")") : null]
        : h("div.empty", null, h("p", null, "دستور اتصال را بسازید و روی سرور دیگر اجرا کنید."), can("admin") && button("افزودن سرور " + otherSide(), "primary", addModal)))]);
    const kpi = (cls, ic, label, value, sub, series) => h("div.kpi." + cls, null, h("span.kpi-ic", null, icon(ic)), h("div", null, h("span.kpi-l", null, label), h("b", null, ltr(value)), h("small", null, sub)), series ? spark(series) : null);
    slot(this.kpis, [rx.slice(-40), tx.slice(-40), rtt.slice(-40).map((v) => v && Math.round(v * 10)), ts.filter((t) => t.link.up).length, ts.length], () => [
      kpi("s1", "down", "دریافت", rate(last(rx)), "همه‌ی تانل‌ها", rx), kpi("s2", "up", "ارسال", rate(last(tx)), "همه‌ی تانل‌ها", tx),
      kpi("acc", "pulse", "تاخیر میانگین", ms(last(rtt)), "تانل‌های روشن", rtt),
      kpi("sec", "server", "نودهای متصل", ts.filter((t) => t.link.up).length + 1 + " / " + (ts.length + 1), "با همین سرور", null)]);
    slot(this.cert, s.server.cert || null, () => certNotice(s.server.cert)); this.cert.classList.toggle("hidden", !this.cert.childNodes.length);
    slot(this.warn, ts.map((t) => [t.status, t.diag, t.op, t.name]), () => ts.map((t) => problem(t, true)).filter(Boolean));
    this.warn.classList.toggle("hidden", !this.warn.childNodes.length);
    slot(this.inv, s.invites, () => s.invites.map(inviteCard)); this.inv.classList.toggle("hidden", !s.invites.length);
    this.leg.replaceChildren(liveLegend(last(rx), last(tx)));
    if (ts.length) liveChart(this.chart, rx, tx); else this.chart.replaceChildren(h("div.empty", null, "با وصل شدن اولین سرور، ترافیک اینجا می‌آید."));
    const order = ts.slice().sort((a, b) => (last(b.rx_hist) || 0) + (last(b.tx_hist) || 0) - (last(a.rx_hist) || 0) - (last(a.tx_hist) || 0)).slice(0, 6);
    slot(this.top, order.map((t) => [t.id, t.name, look(t), t.type, t.rtt, last(t.rx_hist), last(t.tx_hist), t.health.score]), () => [h("div.card-head", null, h("h2", null, "تانل‌ها"), h("a.link", { href: "#/tunnels" }, "همه‌ی تانل‌ها")),
      order.length ? h("div.rows", null, order.map((t) => h("a.row", { href: "#/t/" + t.id }, ring(t.health.score), h("div.row-main", null, h("b", null, tname(t)), h("span", null, stateTag(t), protoTag(t.type))),
        metric("تاخیر", ms(t.rtt)), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist)))))) : h("div.empty", null, "هنوز سروری وصل نشده است.")]);
    slot(this.ev, (S.events || []).slice(0, 6).map((e) => [e.id, e.end, e.title]), () => [h("div.card-head", null, h("h2", null, "آخرین رویدادها"), h("a.link", { href: "#/events" }, "همه")), (S.events || []).length ? eventList(S.events.slice(0, 6), true) : h("div.empty", null, "هنوز رویدادی ثبت نشده است.")]);
  }
};
function inviteCard(inv) {
  return h("div.card", null, h("div.card-head", null, h("div", null, h("h3", null, (inv.name || "سرور جدید") + "، در انتظار اتصال"), h("p.hint", null, "پروتکل ", ltr(P(inv.type).name), "، پورت‌ها: ", inv.ports === "all" ? "همه" : mono(inv.ports), "، اعتبار تا ", when(inv.expires))),
    button("لغو", "quiet", (b) => act(b, () => api("DELETE", "invites/" + inv.token), "دعوت لغو شد"))), cmdBox(inv.command));
}

// ---------------- tunnels
const Tunnels = {
  title: "تانل‌ها",
  build(root) {
    this.f = { q: "", st: "all", sort: "name", view: pref("tview") || "cards" }; this.sel = new Set();
    const redraw = () => { this.list._sig = null; this.update(S.state); };
    const q = h("input", { type: "search", placeholder: "نام، آی‌پی، پورت یا پروتکل", "aria-label": "جستجو در تانل‌ها", oninput: () => { this.f.q = q.value.trim().toLowerCase(); redraw(); } });
    const st = h("select", { "aria-label": "وضعیت", onchange: () => { this.f.st = st.value; redraw(); } }, [["all", "همه‌ی وضعیت‌ها"], ["online", "سالم"], ["bad", "قطع"], ["degraded", "دارای اختلال"], ["disabled", "متوقف"]].map(([v, l]) => h("option", { value: v }, l)));
    const so = h("select", { "aria-label": "ترتیب", onchange: () => { this.f.sort = so.value; redraw(); } }, [["name", "به ترتیب نام"], ["health", "بدترین سلامت اول"], ["rtt", "بیشترین تاخیر اول"], ["traffic", "پرترافیک‌ترین اول"]].map(([v, l]) => h("option", { value: v }, l)));
    const mode = h("div.seg.wide-only", { role: "group", "aria-label": "نوع نمایش" }, [["cards", "cards", "کارت"], ["table", "rows", "جدول"]].map(([v, i, l]) => h("button", { type: "button", "aria-label": l, "aria-pressed": String(this.f.view === v), onclick: (e) => {
      this.f.view = v; pref("tview", v); mode.querySelectorAll("button").forEach((b) => b.setAttribute("aria-pressed", String(b === e.currentTarget))); redraw(); } }, icon(i))));
    this.bulk = h("div.bulk.hidden"); this.list = h("div.stack"); this.inv = h("div.stack");
    add(root, [pageHead("تانل‌ها", button("خروجی CSV", "", () => this.export()), can("admin") && h("button.btn.primary.wide-only", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), h("div.filters", null, q, st, so, mode), this.bulk, this.inv, this.list,
      can("admin") && h("button.fab.narrow-only", { type: "button", "aria-label": "افزودن سرور", onclick: addModal }, icon("plus"))]);
  },
  rows(s) {
    const f = this.f, load = (t) => (last(t.rx_hist) || 0) + (last(t.tx_hist) || 0);
    return s.tunnels.filter((t) => (!f.q || [t.name, t.peer, t.ports, P(t.type).name, t.link.hostname].join(" ").toLowerCase().includes(f.q)) && (f.st === "all" || (f.st === "bad" ? isDown(t) : look(t) === f.st)))
      .sort(f.sort === "health" ? (a, b) => (a.health.score ?? 101) - (b.health.score ?? 101) : f.sort === "rtt" ? (a, b) => (b.rtt || 0) - (a.rtt || 0) : f.sort === "traffic" ? (a, b) => load(b) - load(a) : (a, b) => tname(a).localeCompare(tname(b), "fa"));
  },
  update(s) {
    slot(this.inv, s.invites, () => s.invites.map(inviteCard)); this.inv.classList.toggle("hidden", !s.invites.length);
    for (const id of this.sel) if (!s.tunnels.some((t) => t.id === id)) this.sel.delete(id);
    const ts = this.rows(s), table = this.f.view === "table" && innerWidth > 860;
    this.drawBulk();
    if (this.list.contains(document.activeElement) && this.list._sig && document.activeElement.type !== "checkbox") return;
    slot(this.list, [table, [...this.sel], ts.map((t) => [t.id, t.name, look(t), t.type, t.rtt, t.loss, last(t.rx_hist), last(t.tx_hist), t.health.score, t.conns, t.up24, t.op, t.diag, t.month, t.ports, t.backups, t.test])], () => {
      if (!s.tunnels.length) return s.invites.length ? [] : h("div.card.empty", null, h("h2", null, "هنوز سروری وصل نشده"), h("p", null, "دستور اتصال را بسازید و روی سرور ", otherSide(), " اجرا کنید؛ تانل همین‌جا ظاهر می‌شود."), can("admin") && button("افزودن سرور", "primary", addModal));
      if (!ts.length) return h("div.card.empty", null, "تانلی با این فیلتر پیدا نشد.");
      const pick = (t) => can("operator") && h("input", { type: "checkbox", checked: this.sel.has(t.id), "aria-label": "انتخاب " + tname(t), onchange: (e) => { if (e.target.checked) this.sel.add(t.id); else this.sel.delete(t.id); this.drawBulk(); } });
      if (table) return h("div.card.flush", null, h("div.scroll", null, h("table.grid", null, h("thead", null, h("tr", null, ["", "تانل", "وضعیت", "سلامت", "پروتکل", "تاخیر", "گم شدن", "دریافت", "ارسال", "اتصال", "۲۴ ساعت", "تست"].map((x) => h("th", null, x)))),
        h("tbody", null, ts.map((t) => h("tr", null, h("td", null, pick(t)), h("td", null, h("a", { href: "#/t/" + t.id }, h("b", null, tname(t))), h("div.hint", null, mono(t.peer))), h("td", null, stateTag(t)), h("td", null, ring(t.health.score)), h("td", null, protoTag(t.type)),
          [ms(t.rtt), t.loss == null ? "—" : t.loss.toFixed(0) + "%", rate(last(t.rx_hist)), rate(last(t.tx_hist)), t.conns == null ? "—" : t.conns, pct(t.up24)].map((v) => h("td.n", null, ltr(v))), h("td", null, testButton(t))))))));
      return h("div.tgrid", null, ts.map((t) => h("article.card.tun." + look(t), null, h("div.tun-head", null, pick(t), h("a.tun-name", { href: "#/t/" + t.id }, tname(t)), stateTag(t), ring(t.health.score)), route(t),
        h("div.nums", null, metric("تاخیر", ms(t.rtt)), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist))), metric("اتصال‌ها", t.conns == null ? "—" : t.conns), metric("این ماه", t.month ? bytes(t.month.rx + t.month.tx) : "—"), metric("آپتایم ۲۴ ساعت", pct(t.up24))),
        strip(t.strip), h("div.tun-foot", null, h("span", null, "پورت‌ها: ", t.ports === "all" ? "همه" : mono(t.ports.length > 34 ? t.ports.slice(0, 34) + "…" : t.ports)), h("span", null, t.node_of_other ? "مدیریت از پنل مستر" : t.link.up ? (t.backups.length ? "پشتیبان آماده: " + fa.format(t.backups.length) : "بدون پشتیبان") : "نود به پنل وصل نیست"), testButton(t)), problem(t))));
    });
  },
  drawBulk() {
    const n = this.sel.size;
    this.bulk.classList.toggle("hidden", !n);
    slot(this.bulk, [...this.sel], () => {
      const each = (body, text) => (b) => act(b, async () => { for (const id of [...this.sel]) await api("POST", "tunnels/" + id + "/enable", body); this.sel.clear(); this.list._sig = null; }, text);
      return [h("b", null, fa.format(n) + " تانل انتخاب شده"), button("فعال کردن", "", each({ on: true }, "تانل‌ها فعال شدند")), button("توقف", "", () => confirmBox("توقف " + fa.format(n) + " تانل", "ترافیک پورت‌های این تانل‌ها تا فعال کردن دوباره قطع می‌شود.", "توقف", async () => {
        for (const id of [...this.sel]) await api("POST", "tunnels/" + id + "/enable", { on: false }); this.sel.clear(); this.list._sig = null; })), button("لغو انتخاب", "quiet", () => { this.sel.clear(); this.list._sig = null; this.update(S.state); })];
    });
  },
  export() {
    save("sutaw-tunnels.csv", "text/csv", csv([["id", "name", "protocol", "status", "health", "peer", "ports", "rtt_ms", "loss_percent", "connections", "month_rx_bytes", "month_tx_bytes", "uptime_24h_percent"]].concat(
      this.rows(S.state).map((t) => [t.id, t.name, t.type, look(t), t.health.score, t.peer, t.ports, t.rtt, t.loss, t.conns, t.month && t.month.rx, t.month && t.month.tx, t.up24]))));
  }
};

// ---------------- one tunnel, in tabs
const CHECKS = [
  [/^Tunnel interface on this server$/, "تانل روی سرور ساخته شده"], [/^Tunnel ping \(ICMP\)$|^GRE ping \(ICMP\)$/, "پینگ داخل تانل"],
  [/^TCP through tunnel$/, "اتصال TCP داخل تانل"], [/^UDP through tunnel$/, "اتصال UDP داخل تانل"], [/^Path MTU$/, "اندازه‌ی بسته (MTU)"],
  [/^Speed Iran -> Foreign$/, "سرعت از ایران به خارج"], [/^Speed Foreign -> Iran$/, "سرعت از خارج به ایران"],
  [/^Other server \(public IP\)$/, "در دسترس بودن سرور مقابل"], [/^Public path (.*)$/, "مسیر واقعی کاربر \u2066$1\u2069"]];
const checkName = (n) => { for (const [re, t] of CHECKS) if (re.test(n)) return n.replace(re, t); return n; };
const num = (l, v, u) => v == null ? null : h("div", null, h("span.hint", null, l), h("div", null, h("b", null, ltr(v + (u ? " " + u : "")))));

const TABS = [["", "نمای کلی"], ["config", "پیکربندی"], ["ports", "پورت‌ها"], ["monitor", "مانیتورینگ"], ["failover", "مسیر پشتیبان"], ["diag", "عیب‌یابی"], ["log", "رویدادها"]];

const Tunnel = {
  title: "تانل",
  build(root, id, tab) {
    this.id = id; this.tab = TABS.some((x) => x[0] === tab) ? tab : ""; this.test = null; this.pastCard = null; this.hist = null; this.boxes = {};
    this.head = h("div"); this.alert = h("div"); this.body = h("div.stack");
    this.nav = h("nav.subtabs", { "aria-label": "بخش‌های تانل" }, TABS.map(([k, l]) => h("a", { href: "#/t/" + id + (k ? "/" + k : ""), "aria-current": k === this.tab ? "page" : null }, l)));
    add(root, [this.head, this.alert, this.nav, this.body]);
    this["build_" + (this.tab || "overview")](id);
    const on = this.nav.querySelector("[aria-current]"); if (on) on.scrollIntoView({ block: "nearest", inline: "center" });
  },
  box(name, cls) { const b = this.boxes[name] = h(cls || "section.card"); return b; },
  destroy() { clearTimeout(this.testTimer); this.id = null; },
  update(s) {
    const t = s.tunnels.find((x) => x.id === this.id);
    if (!t) { location.hash = "#/tunnels"; return; }
    this.t = t;
    crumb([["تانل‌ها", "#/tunnels"], [tname(t)]]);
    slot(this.head, [t.name, look(t), t.peer, t.link.hostname, t.enabled, t.managed, t.health.score, t.type], () => h("div.page-head", null,
      h("div.tun-title", null, ring(t.health.score, "big"), h("div", null, h("h1", null, tname(t)), h("div.tun-sub", null, stateTag(t), protoTag(t.type), mono(t.peer), t.link.hostname ? mono(t.link.hostname) : null))),
      h("div.actions", null, can("operator") && h("a.btn.primary", { href: "#/t/" + t.id + "/diag", onclick: () => { Tunnel.autotest = true; if (this.tab === "diag") this.startTest(); } }, "تست کامل"), t.node_of_other || !can("operator") ? null : [
        button(t.enabled ? "توقف" : "فعال کردن", "", (b) => t.enabled ? confirmBox("توقف تانل", "ترافیک پورت‌های این تانل تا فعال کردن دوباره قطع می‌شود.", "توقف تانل", () => api("POST", "tunnels/" + t.id + "/enable", { on: false }))
          : act(b, () => api("POST", "tunnels/" + t.id + "/enable", { on: true }), "تانل فعال شد")),
        can("admin") && button("حذف", "danger", () => confirmBox("حذف تانل", "تانل «" + t.name + "» و تاریخچه‌اش حذف می‌شود" + (t.link.up ? "؛ روی سرور مقابل هم پاک می‌شود." : "."), "حذف تانل", async () => { await api("DELETE", "tunnels/" + t.id); location.hash = "#/tunnels"; }))])));
    const p = problem(t);
    slot(this.alert, [t.op, t.status, t.diag, t.link.up], () => p);
    this.alert.classList.toggle("hidden", !p);
    this["update_" + (this.tab || "overview")](t, s);
  },

  // --- overview
  build_overview() {
    add(this.body, [this.box("link"), this.box("live"), h("div.cols.wide-left", null, h("section.card", null, h("div.card-head", null, h("h2", null, "ترافیک زنده"), this.leg = h("div")), this.chart = h("div.chart")), this.box("health"))]);
  },
  update_overview(t) {
    const needs = t.managed && !t.link.up, b = this.boxes;
    slot(b.link, [needs, t.join], () => [h("h2", null, "این سرور به پنل گزارش نمی‌دهد"), h("p", null, "تست کامل، پیدا کردن دقیق علت قطعی، مقایسه‌ی پروتکل‌ها و تغییر خودکار به این ارتباط نیاز دارند."),
      t.join ? [h("p", null, "یک بار روی سرور خارج اجرا کنید:"), cmdBox(t.join)] : h("p", null, "روی سرور ایران ", mono("sudo sutaw-gre.sh update"), " را بزنید؛ اگر وصل نشد، با «افزودن سرور» یک دستور اتصال تازه بسازید و آنجا اجرا کنید.")]);
    b.link.classList.toggle("hidden", !needs);
    slot(b.live, [t.rtt, t.loss, t.strip, t.up7, t.type, look(t), t.iface_mtu, t.conns, t.since && Math.floor((S.state.now - t.since) / 60), t.month], () => [route(t), h("div.nums", null, metric("تاخیر", ms(t.rtt)), metric("گم شدن بسته (۱ دقیقه)", t.loss == null ? "—" : t.loss.toFixed(0) + "%"),
      metric("اتصال‌های فعال", t.conns == null ? "—" : t.conns), metric("مصرف این ماه", t.month ? bytes(t.month.rx + t.month.tx) : "—"), metric("آپتایم ۲۴ ساعت", pct(t.up24)), metric("آپتایم ۷ روز", pct(t.up7)),
      h("div.m", null, h("span", null, isDown(t) ? "قطع از" : t.status === "online" ? "وصل از" : "این وضعیت از"), h("b", null, t.since ? dur(S.state.now - t.since) + " پیش" : "—"))), strip(t.strip)]);
    slot(b.health, [t.health, t.settings.failover, t.backups], () => [h("h2", null, "امتیاز سلامت"), h("div.health", null, ring(t.health.score, "huge"), h("div.grow", null, healthWhy(t))),
      h("p.hint", null, "از اندازه‌گیری‌های چند دقیقه‌ی گذشته حساب می‌شود."), h("div.line", null, h("span", null, "پشتیبان بعدی"), t.settings.failover ? t.backups.length ? protoTag(t.backups[0]) : h("span.tag-warn", null, "آماده نیست") : h("span.hint", null, "خاموش"))]);
    this.leg.replaceChildren(liveLegend(last(t.rx_hist), last(t.tx_hist))); liveChart(this.chart, t.rx_hist, t.tx_hist);
  },

  // --- configuration
  build_config(id) {
    add(this.body, [this.box("type"), h("div.cols.three", null, this.box("set"), this.box("route"), this.box("mtu")), this.box("bh")]);
    // The last test of each protocol on this path, shown beside its name.
    this.results = {}; this.picker = null;
    api("GET", "tunnels/" + id + "/benchmark").then((d) => { this.results = Object.fromEntries(d.latest.map((r) => [r.type, r])); if (this.picker) this.picker.setResults(this.results); }).catch(() => {});
  },
  update_config(t) {
    const b = this.boxes, sv = S.state.server, ro = [h("h2", null, "پیکربندی"), h("p", null, "این تانل از پنل سرور مستر مدیریت می‌شود.")];
    slot(b.type, [t.type, t.udp_port, t.port, t.dial, t.domain, t.ports, t.link.types, t.link.installable, sv.types, t.busy, t.link.up, t.node_of_other], () => {
      if (t.node_of_other) return ro;
      let pick = null;
      const port = h("input", { dir: "ltr", inputmode: "numeric", value: t.udp_port }), dial = h("select", null, h("option", { value: "iran" }, "ایران به خارج وصل شود"), h("option", { value: "foreign" }, "خارج به ایران وصل شود"));
      dial.value = t.dial;
      const domain = h("input", { dir: "ltr", value: t.domain || "", placeholder: "t.example.com", autocomplete: "off" });
      const domLabel = h("span"), domHint = h("small.hint"), domF = h("label.field", null, domLabel, domain, domHint);
      const portHint = h("small.hint"), portF = h("label.field", null, h("span", null, "پورت تانل"), port, portHint), dialF = h("label.field", null, h("span", null, "شروع‌کننده‌ی اتصال"), dial), extra = h("div.form-row", null, portF, dialF, domF);
      const ok = button("اعمال روی هر دو سرور", "primary", () => switchType(t, pick.value, { port: port.value.trim(), dial: dial.value, domain: wantsDomain(P(pick.value)) ? domain.value.trim() : undefined }));
      const plain = String(21000 + (+t.local_tun.split(".")[2]) + (t.local_tun.startsWith("10.201.") ? 256 : 0));
      const sync = () => { const p = P(pick.value), sni = p.kind === "reality"; portF.classList.toggle("hidden", !(p.net === "udp" || p.net === "tcp")); dialF.classList.toggle("hidden", !p.dial); domF.classList.toggle("hidden", !wantsDomain(p)); extra.classList.toggle("hidden", [portF, dialF, domF].every((x) => x.classList.contains("hidden")));
        domLabel.textContent = tr(sni ? "سایت پوششی (SNI)" : "دامنه‌ی DNS (اختیاری)"); domain.placeholder = sni ? "www.nvidia.com" : "t.example.com";
        domHint.textContent = tr(sni ? "اتصال دو سرور شبیه بازدید از این سایت دیده می‌شود. خالی: www.nvidia.com" : "خالی: مستقیم از پورت 53 سرور مقابل. با دامنه: رکورد NS آن باید به سرور شنونده اشاره کند.");
        domain.value = pick.value === t.type ? t.domain || "" : "";
        port.value = pick.value === t.type ? t.udp_port : ""; port.placeholder = plain;
        portHint.textContent = tr(sni ? "پورت 443 طبیعی‌تر است، اگر روی سرور خارج آزاد باشد. خالی: پورت خودکار." : ""); };
      pick = this.picker = protoPicker(t.type, t.link, () => sync(), t.ports, { results: this.results, footer: h("div.pk-form", null, extra, h("div.actions", null, ok, h("a.btn", { href: "#/bench/" + t.id }, "تست تک‌تک پروتکل‌ها"))) });
      sync();
      if (t.busy || !can("operator")) ok.disabled = true;
      return [h("h2", null, "پروتکل تانل"), pick];
    });
    b.route.classList.toggle("hidden", t.node_of_other || sv.role !== "iran");
    if (!b.route.contains(document.activeElement) && !b.route.querySelector(".cmd")) slot(b.route, [t.hops, t.busy, t.link.up], () => routeCard(t));
    b.bh.classList.toggle("hidden", P(t.type).kind !== "backhaul");
    b.mtu.classList.toggle("hidden", isForward(t.type));
    if (P(t.type).kind === "backhaul" && !b.bh.contains(document.activeElement)) slot(b.bh, [t.type, t.tune, t.busy, t.node_of_other], () => t.node_of_other ? ro : backhaulSettings(t));
    if (!b.set.contains(document.activeElement)) slot(b.set, [t.settings, t.month, t.name, t.node_of_other], () => t.node_of_other ? ro : can("admin") ? this.settings(t) : [h("h2", null, "نام و سقف ترافیک"), h("p", null, "تغییر این بخش سطح دسترسی مدیر می‌خواهد.")]);
    slot(b.mtu, [t.mtu, t.iface_mtu, t.node_of_other, t.status, t.link.version, sv.version], () => [h("h2", null, "اندازه‌ی بسته و نسخه"), h("dl.facts", null, [["MTU فعلی", ltr(t.iface_mtu || "—")], ["تنظیم", t.mtu === "auto" ? "خودکار" : "اندازه‌گیری‌شده"], ["رابط شبکه", mono(t.iface)], ["نسخه‌ی سرور مقابل", ltr(t.link.version || "—")]].map(([a, x]) => [h("dt", null, a), h("dd", null, x)])),
      t.node_of_other ? null : h("div.actions", null, h("button.btn", { type: "button", disabled: t.status !== "online" || !can("operator"), onclick: (e) => act(e.currentTarget, () => api("POST", "tunnels/" + t.id + "/mtu", {}), "اندازه‌گیری شروع شد") }, "تنظیم خودکار MTU"),
        t.link.up && newer(sv.version, t.link.version) ? button("آپدیت سرور مقابل", "", (x) => act(x, () => api("POST", "tunnels/" + t.id + "/update", {}), "دستور آپدیت فرستاده شد")) : null)]);
  },
  saveSettings(t, change) {
    const c = t.settings;
    return api("POST", "tunnels/" + t.id + "/settings", Object.assign({ name: t.name, failover: c.failover, failback: c.failback, policy: c.policy, order: c.order, degrade_loss: c.degrade_loss, max_switches: c.max_switches, quota_gb: c.quota_gb, quota_action: c.quota_action }, change));
  },
  settings(t) {
    const c = t.settings, used = t.month ? t.month.rx + t.month.tx : 0, share = c.quota_gb ? Math.min(100, used / c.quota_gb / 1e7) : 0;
    const name = h("input", { maxlength: "40", value: t.name }), quota = h("input", { dir: "ltr", inputmode: "decimal", placeholder: "بدون سقف", value: c.quota_gb ? String(c.quota_gb) : "" });
    const action = h("select", null, h("option", { value: "notify" }, "فقط خبر بده"), h("option", { value: "pause" }, "تانل را متوقف کن")), ok = h("button.btn.primary", { type: "submit" }, "ذخیره");
    action.value = c.quota_action;
    return [h("h2", null, "نام و سقف ترافیک"), h("form.form", { onsubmit: (e) => { e.preventDefault(); ok.focus(); act(ok, async () => {
      await this.saveSettings(this.t, { name: name.value.trim(), quota_gb: parseFloat(quota.value.replace(/[^\d.]/g, "")) || 0, quota_action: action.value }); ok.blur(); this.boxes.set._sig = null; }, "ذخیره شد"); } },
      h("label.field", null, h("span", null, "نام"), name), h("div.form-row", null, h("label.field", null, h("span", null, "سقف ماهانه (GB)"), quota), h("label.field", null, h("span", null, "وقتی پر شد"), action)),
      h("div", null, c.quota_gb ? meter(share) : null, h("p.hint", null, "مصرف این ماه میلادی: ", ltr(bytes(used)), c.quota_gb ? [" از ", ltr(c.quota_gb + " GB")] : null)), h("div.actions", null, ok))];
  },

  // --- ports
  build_ports() { add(this.body, [this.box("ports"), this.box("share"), this.box("acl")]); },
  update_ports(t) {
    const b = this.boxes.share, hide = t.node_of_other || S.state.server.role !== "iran" || isForward(t.type);
    b.classList.toggle("hidden", hide);
    if (!hide && !b.contains(document.activeElement)) slot(b, [t.share, t.lb, t.share_active, S.state.tunnels.map((x) => [x.id, x.name, x.type])], () => shareCard(t));
    const acl = this.boxes.acl, noAcl = t.node_of_other || S.state.server.role !== "iran";
    acl.classList.toggle("hidden", noAcl);
    if (!noAcl && !acl.contains(document.activeElement)) slot(acl, [t.allow, t.block], () => aclCard(t));
    slot(this.boxes.ports, [t.ports, t.services, t.node_of_other, t.link.up], () => {
      const map = Object.fromEntries((t.services || []).map((x) => [x.iran, x]));
      const rows = t.ports === "all" ? [["همه‌ی پورت‌ها", "همان پورت", null]] : t.ports.split(" ").map((p) => [p.split(":")[0], p.split(":")[1] || p, map[parseInt(p, 10)]]);
      return [h("div.card-head", null, h("h2", null, "پورت‌های فوروارد شده"), t.node_of_other || !can("admin") ? null : button("ویرایش پورت‌ها", "", () => this.editPorts(t))), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["پورت روی ایران", "پورت روی خارج", "پروتکل", "سرویس مقصد"].map((x) => h("th", null, x)))),
        h("tbody", null, rows.map(([a, b, x]) => h("tr", null, h("td", null, t.ports === "all" ? a : mono(a)), h("td", null, t.ports === "all" ? b : mono(b)), h("td", null, ltr(!isForward(t.type) || P(t.type).via === "tcp" ? "TCP + UDP" : P(t.type).via === "udp" ? "UDP" : "TCP")), h("td", null, x ? h("span." + (x.up ? "tag-ok" : "tag-bad"), null, x.up ? "گوش می‌دهد" : "برنامه‌ای گوش نمی‌دهد") : h("span.hint", null, "نامشخص"))))))),
        h("p.hint", null, "پورت SSH، پورت پنل و پورت‌های استثنا هیچ‌وقت فوروارد نمی‌شوند.")];
    });
  },
  editPorts(t) {
    const inp = h("input", { dir: "ltr", value: t.ports }), err = h("div.form-err", { role: "alert" }), ok = h("button.btn.primary", { type: "submit" }, "ذخیره‌ی پورت‌ها");
    openModal("پورت‌های " + t.name, h("form.form", { onsubmit: async (e) => {
      e.preventDefault(); const v = normPorts(inp.value);
      if (v !== "all" && !PORTS_RE.test(v)) { err.textContent = "فرمت پورت‌ها درست نیست."; return; }
      ok.disabled = true;
      try { await api("POST", "tunnels/" + t.id + "/ports", { ports: v }); closeModal(); toast("پورت‌ها ذخیره شد"); refresh(); } catch (x) { err.textContent = x.message; } finally { ok.disabled = false; }
    } }, h("label.field", null, h("span", null, "پورت‌ها"), inp), h("p.hint", null, PORT_HINT), h("p.hint", null, "با ذخیره، همه‌ی تانل‌ها چند لحظه دوباره راه‌اندازی می‌شوند."), err, h("div.actions", null, ok)));
  },


  // --- monitoring
  build_monitor(id) { this.hist = historyCard("ترافیک و تاخیر", "tunnels/" + id + "/history", true); add(this.body, [this.hist]); },
  update_monitor() {},

  // --- failover
  build_failover() { add(this.body, [h("div.cols.wide-left", null, this.box("fo"), this.box("plan"))]); },
  update_failover(t) {
    const b = this.boxes, ready = Object.keys(S.proto).filter((k) => k !== t.type && support(k, t.link, t.ports)[0] !== "no");
    if (!b.fo.contains(document.activeElement)) slot(b.fo, [t.settings, t.type, t.node_of_other, ready], () => {
      if (!can("admin")) return h("p", null, "تغییر این بخش سطح دسترسی مدیر می‌خواهد.");
      if (t.node_of_other) return h("p", null, "این تانل از پنل سرور مستر مدیریت می‌شود.");
      const c = t.settings, order = c.order.slice(), list = h("ol.order"), fo = h("input", { type: "checkbox", checked: c.failover }), fb = h("input", { type: "checkbox", checked: c.failback });
      const policy = h("select", null, Object.entries(POLICY).map(([v, l]) => h("option", { value: v }, l))), loss = h("input", { type: "number", min: "5", max: "90", dir: "ltr", value: String(c.degrade_loss) }), most = h("input", { type: "number", min: "1", max: "20", dir: "ltr", value: String(c.max_switches) }), ok = h("button.btn.primary", { type: "submit" }, "ذخیره");
      policy.value = c.policy;
      const addSel = h("select", { "aria-label": "افزودن پشتیبان", onchange: () => { if (addSel.value) { order.push(addSel.value); draw(); } } });
      const draw = () => {
        list.replaceChildren(...order.map((k, i) => h("li", null, h("i", null, fa.format(i + 1)), protoTag(k), h("span.grow"), h("button.btn.quiet.icon", { type: "button", disabled: !i, "aria-label": "بالاتر", onclick: () => { order.splice(i - 1, 0, order.splice(i, 1)[0]); draw(); } }, icon("up")),
          h("button.btn.quiet.icon", { type: "button", disabled: i === order.length - 1, "aria-label": "پایین‌تر", onclick: () => { order.splice(i + 1, 0, order.splice(i, 1)[0]); draw(); } }, icon("down")), h("button.btn.quiet.icon", { type: "button", "aria-label": "حذف از فهرست", onclick: () => { order.splice(i, 1); draw(); } }, icon("close")))));
        if (!order.length) list.append(h("li.hint", null, "خودکار: پنل بر اساس اولویت بالا و آخرین مقایسه انتخاب می‌کند."));
        addSel.replaceChildren(h("option", { value: "" }, "افزودن پروتکل به فهرست..."), ...ready.filter((k) => !order.includes(k)).map((k) => h("option", { value: k }, P(k).name)));
      };
      draw();
      return [h("h2", null, "تغییر خودکار به مسیر پشتیبان"), h("form.form", { onsubmit: (e) => { e.preventDefault(); ok.focus(); act(ok, async () => {
        await this.saveSettings(this.t, { failover: fo.checked, failback: fb.checked, policy: policy.value, order, degrade_loss: +loss.value || 20, max_switches: +most.value || 4 }); ok.blur(); b.fo._sig = null; }, "ذخیره شد"); } },
        h("label.check", null, fo, h("span", null, h("b", null, "اگر مسیر پروتکل فعلی بسته شد، عوضش کن"), h("div.hint", null, "هر پشتیبان اول جدا آزمایش می‌شود و تا جواب ندهد تانل فعلی دست نمی‌خورد."))),
        h("label.check", null, fb, h("span", null, h("b", null, "وقتی پروتکل اصلی درست شد، برگرد"), h("div.hint", null, "هر ۵ دقیقه آزمایش می‌شود و بعد از چند بار موفق پشت سر هم برمی‌گردد."))),
        h("div.form-row", null, h("label.field", null, h("span", null, "اولویت انتخاب"), policy), h("label.field", null, h("span", null, "حد گم شدن بسته برای تغییر (٪)"), loss), h("label.field", null, h("span", null, "حداکثر تغییر خودکار در یک ساعت"), most)),
        h("p.hint", null, "وقتی تانل قطع شود، اول همان تانل دوباره ساخته می‌شود؛ اگر کافی نبود پشتیبان‌ها آزمایش می‌شوند؛ اگر هیچ‌کدام جواب نداد، خبرتان می‌کند."),
        h("div.field", null, h("span", null, "ترتیب پشتیبان‌ها"), list, addSel), h("div.actions", null, ok))];
    });
    slot(b.plan, [t.type, t.primary, t.backups, t.settings.failover, t.settings.failback, t.link.up, t.heal.switches, t.settings.max_switches, t.heal.until && Math.ceil((t.heal.until - S.state.now) / 60)], () => [h("h2", null, "وضعیت"), h("dl.facts", null, [["پروتکل فعلی", protoTag(t.type)], ["پروتکل اصلی", protoTag(t.primary)], ["تغییر خودکار در یک ساعت گذشته", ltr(t.heal.switches + " / " + t.settings.max_switches)]].map(([a, x]) => [h("dt", null, a), h("dd", null, x)])),
      t.heal.until ? h("div.notice.warn", null, h("div", null, h("p", null, "تلاش خودکار بعدی: ", dur(Math.max(60, t.heal.until - S.state.now)), " دیگر")), can("operator") ? h("div.actions", null, button("الان دوباره امتحان کن", "small", (x) => act(x, () => api("POST", "tunnels/" + t.id + "/heal", {}), "دوباره امتحان می‌شود"))) : null) : null,
      t.primary !== t.type ? h("p.tag-warn", null, t.settings.failback ? "روی پشتیبان کار می‌کند؛ پروتکل اصلی مرتب آزمایش می‌شود." : "روی پشتیبان کار می‌کند و بازگشت خودکار خاموش است.") : null, h("h3", null, "ترتیب آزمایش در قطعی"),
      !t.link.up ? h("p.tag-warn", null, "سرور مقابل به پنل وصل نیست، پس تغییر خودکار ممکن نیست.") : t.backups.length ? h("ol.order", null, t.backups.map((k, i) => h("li", null, h("i", null, fa.format(i + 1)), protoTag(k)))) : h("p.tag-warn", null, "هیچ پشتیبانی روی هر دو سرور آماده نیست."),
      h("p.hint", null, "پروتکل‌هایی که نصب نشده‌اند در این فهرست نیستند. با تست هرکدام، نیازهایشان نصب می‌شود."), h("a.btn", { href: "#/bench/" + t.id }, "تست و آماده‌سازی")]);
  },

  // --- diagnostics
  build_diag(id) {
    this.testBox = h("section.card"); this.pastCard = h("section.card.hidden");
    add(this.body, [this.testBox, this.pastCard]);
    this.pollTest().then(() => { if (Tunnel.autotest && this.id === id) { Tunnel.autotest = false; this.startTest(); } });
    this.loadPast();
  },
  update_diag() {},
  async loadPast() { const id = this.id; try { const d = await api("GET", "tunnels/" + id + "/history?range=24h"); if (this.id === id && this.pastCard) this.renderPast(d.tests); } catch (e) { /* shown on the next visit */ } },

  // --- events
  build_log() { add(this.body, [this.box("log")]); },
  update_log(t) {
    const ev = (S.events || []).filter((e) => e.tid === t.id);
    slot(this.boxes.log, ev.map((e) => [e.id, e.end, e.title, e.detail]), () => [h("h2", null, "رویدادهای این تانل"), ev.length ? eventList(ev) : h("div.empty", null, "رویدادی ثبت نشده است.")]);
  },

  // ---------------- test, inside the page
  async startTest() {
    try { this.testSig = null; this.renderTest(await api("POST", "tunnels/" + this.id + "/test", {})); this.pollTest(); }
    catch (e) { toast(e.message, "err"); }
  },
  async pollTest() {
    clearTimeout(this.testTimer);
    const id = this.id;
    let d;
    try { d = await api("GET", "tunnels/" + id + "/test"); } catch (e) { d = this.test || { state: "none" }; }
    if (this.id !== id) return;
    const was = this.test && this.test.state;
    this.renderTest(d);
    if (d.state === "running") this.testTimer = setTimeout(() => this.pollTest(), 1000);
    else if (was === "running" && this.pastCard) this.loadPast();
  },
  renderTest(d) {
    this.test = d;
    const sig = [d.state, d.kind, d.steps, d.result, d.error, d.diag];
    slot(this.testBox, sig, () => {
      const head = (b) => h("div.card-head", null, h("h2", null, "تست تانل"), b || null);
      if (d.state === "none") return [head(button("شروع تست", "", () => this.startTest())), h("p.muted", null, "پینگ، TCP، UDP، اندازه‌ی بسته، سرعت دو طرف و مسیر واقعی کاربر را بررسی می‌کند. حدود ۳۰ ثانیه طول می‌کشد و همین‌جا نتیجه می‌دهد.")];
      const marks = { ok: "✓", warn: "!", fail: "×", skip: "–" };
      const steps = h("ol.steps", null, (d.steps || []).map((x) => h("li", null, h("span.mark." + x.status, { "aria-label": x.status }, marks[x.status]), h("div", null, checkName(x.name), h("small", null, x.detail)))),
        d.state === "running" ? h("li", null, h("span.mark.run.spin"), h("div.muted", null, "در حال بررسی مرحله‌ی بعد...")) : null);
      if (d.state === "running") return [head(), steps];
      const again = button("تست دوباره", "", () => this.startTest());
      if (d.state === "error") return [head(again), h("div.notice", null, h("div", null, h("h3", null, "تست کامل نشد"), h("p", null, trErr(d.error)))), d.steps.length ? steps : null];
      const r = d.result, m = r.metrics || {}, v = r.verdict, f = (x, n) => x == null ? null : x.toFixed(n);
      const msg = { ok: "تانل سالم است", warn: "تانل کار می‌کند، ولی موارد زرد را ببینید", fail: "تانل کار نمی‌کند" }[v];
      return [head(again), h("div.notice." + (v === "fail" ? "bad" : v), null, h("div", null, h("h3", null, d.diag ? d.diag.title : msg), d.diag ? h("p", null, d.diag.hint) :
        d.kind === "quick" ? h("p", null, "این تست فقط از همین سرور انجام شد. برای تست سرعت، UDP و مسیر کاربر، دستور اتصال را یک بار روی سرور مقابل اجرا کنید.") : null)),
        h("div.nums", null, num("پینگ", f(m.ping_avg, 1), "ms"), num("جیتر", f(m.ping_jitter, 1), "ms"), num("پکت‌لاس", f(m.ping_loss, 0), "%"), num("ایران به خارج", f(m.download_mbps, 1), "Mb/s"), num("خارج به ایران", f(m.upload_mbps, 1), "Mb/s")), steps];
    });
  },
  renderPast(list) {
    this.pastCard.classList.toggle("hidden", !list.length);
    const w = { ok: ["سالم", "tag-ok"], warn: ["با هشدار", "tag-warn"], fail: ["ناموفق", "tag-bad"] };
    slot(this.pastCard, list, () => [h("h2", null, "تست‌های قبلی"), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "نتیجه", "پینگ", "سرعت به ایران"].map((x) => h("th", null, x)))),
      h("tbody", null, list.map((x) => h("tr", null, h("td", null, when(x.t)), h("td." + w[x.verdict][1], null, w[x.verdict][0]), h("td.n", null, ltr(x.metrics.ping_avg == null ? "—" : x.metrics.ping_avg.toFixed(1) + " ms")),
        h("td.n", null, ltr(x.metrics.upload_mbps == null ? "—" : x.metrics.upload_mbps.toFixed(0) + " Mb/s")))))))]);
  }
};

// ---------------- Backhaul settings of one tunnel (the same string is applied to both ends)
const parseTune = (s) => Object.fromEntries((s || "").split(",").filter(Boolean).map((x) => x.split("=")));
function backhaulSettings(t) {
  const B = S.state.backhaul, via = P(t.type).via, cur = parseTune(t.tune);
  const why = (p) => p.mux && !via.endsWith("mux") ? "فقط برای ترنسپورت‌های Mux" : p.tcp_only && via === "udp" ? "برای UDP معنی ندارد" : "";
  const profile = h("select", null, B.profiles.map((x) => h("option", { value: x.id }, x.name)));
  profile.value = cur.profile || "balanced";
  const fit = h("small.hint"), preset = () => B.profiles.find((x) => x.id === profile.value);
  const fields = B.params.map((p) => {
    const no = why(p), input = p.bool
      ? h("select", { dir: "ltr" }, h("option", { value: "" }, "پروفایل"), h("option", { value: "1" }, "on"), h("option", { value: "0" }, "off"))
      : h("input", { dir: "ltr", inputmode: "numeric" });
    input.value = cur[p.key] == null ? "" : cur[p.key];
    input.disabled = !!no;
    return { p, no, input, node: h("label.field" + (no ? ".off" : ""), { title: p.help }, h("span", null, p.name), input, h("small.hint", null, no || p.help)) };
  });
  const sync = () => {
    fit.textContent = preset().fit;
    for (const f of fields) {
      const v = preset().set[f.p.key] == null ? f.p.def : preset().set[f.p.key];
      if (f.p.bool) f.input.options[0].textContent = "پروفایل (" + (v ? "on" : "off") + ")"; else f.input.placeholder = String(v);
    }
  };
  profile.addEventListener("change", sync); sync();
  const tune = () => {
    const out = profile.value === "balanced" ? [] : ["profile=" + profile.value];
    for (const f of fields) {
      const v = f.input.value.trim();
      if (f.no || v === "") continue;
      if (!/^\d+$/.test(v) || +v < f.p.min || +v > f.p.max) throw new Error(f.p.name + ": عددی بین " + f.p.min + " و " + f.p.max);
      out.push(f.p.key + "=" + v);
    }
    return out.join(",");
  };
  const apply = button("اعمال روی هر دو سرور", "primary", () => {
    let value;
    try { value = tune(); } catch (e) { return toast(e.message, "err"); }
    confirmBox("تنظیمات Backhaul", t.link.up ? "تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند. اگر تانل جواب ندهد، تنظیمات قبلی برمی‌گردد."
      : "سرور مقابل به پنل وصل نیست؛ تنظیمات آن طرف عوض نمی‌شود و تانل ممکن است قطع شود.", "اعمال", async () => { await api("POST", "tunnels/" + t.id + "/tune", { tune: value }); });
  });
  if (t.busy || !can("operator")) apply.disabled = true;
  const preview = button("فایل کانفیگ این سرور", "", (b) => act(b, async () => {
    const c = (await api("GET", "tunnels/" + t.id + "/config")).config;
    openModal("کانفیگ Backhaul (توکن پنهان است)", h("pre.code", { dir: "ltr" }, c), h("div.actions", null, button("کپی", "", () => copyText(c)), button("دانلود", "", () => save("backhaul-" + t.id + ".toml", "text/plain", c))));
  }));
  return [h("div.card-head", null, h("h2", null, "تنظیمات Backhaul"), preview),
    h("label.field", null, h("span", null, "پروفایل"), profile, fit),
    h("details", null, h("summary", null, "تنظیمات پیشرفته"), h("p.hint", null, "خانه‌ی خالی یعنی مقدار پروفایل. فقط پارامترهایی که این ترنسپورت می‌خواند فعال‌اند."), h("div.grid-fields", null, fields.map((f) => f.node))),
    h("p.hint", null, "همه‌ی ترنسپورت‌های Backhaul روی TCP یا UDP خام هستند و پروفایل «مسیر پرتلفات» ندارند؛ روی مسیر پرتلفات WireGuard + KCP را تست کنید."),
    h("div.actions", null, apply)];
}

// ---------------- how the packets reach the other server: straight, or through relay servers
const IPV4_RE = /^(\d{1,3}\.){3}\d{1,3}$/;
function routeCard(t) {
  const hops = t.hops || [], inp = h("input", { dir: "ltr", value: hops.join(" "), placeholder: "203.0.113.10", autocomplete: "off" }), out = h("div.stack");
  const read = () => {
    const l = inp.value.trim().split(/[\s,]+/).filter(Boolean);
    if (l.length > 3 || !l.every((x) => IPV4_RE.test(x))) throw new Error("آی‌پی رله را بنویسید؛ حداکثر سه رله با فاصله از هم");
    return l;
  };
  const apply = async (list) => {
    const r = await api("POST", "tunnels/" + t.id + "/via", { hops: list });
    if (r.command) setTimeout(() => openModal("روی سرور خارج اجرا کنید", h("p", null, "سرور خارج به پنل وصل نیست، پس مسیر آن را خودتان تنظیم کنید:"), cmdBox(r.command)), 50);
  };
  const commands = button("۱) دستور رله‌ها", "", (b) => act(b, async () => {
    const l = read();
    if (!l.length) throw new Error("اول آی‌پی رله را بنویسید");
    const r = await api("POST", "tunnels/" + t.id + "/via", { hops: l, preview: true });
    out.replaceChildren(...r.commands.map((c) => h("div.stack", null, h("p", null, "روی رله‌ی ", mono(c.server), " اجرا کنید:"), cmdBox(c.command))));
  }));
  const ok = button("۲) اعمال مسیر", "primary", () => {
    let l;
    try { l = read(); } catch (e) { return toast(e.message, "err"); }
    confirmBox(l.length ? "عبور از رله" : "مسیر مستقیم", t.link.up ? "هر دو سرور مسیر را عوض می‌کنند. اگر تانل جواب ندهد، خودکار به مسیر قبلی برمی‌گردد." : "سرور خارج به پنل وصل نیست؛ بعد از این باید یک دستور هم روی آن اجرا کنید.",
      "اعمال", () => apply(l));
  });
  const direct = hops.length ? button("برگشت به مسیر مستقیم", "", () => confirmBox("مسیر مستقیم", "تانل دیگر از رله عبور نمی‌کند.", "اعمال", () => apply([]))) : null;
  if (t.busy || !can("operator")) { ok.disabled = true; if (direct) direct.disabled = true; }
  return [h("h2", null, "مسیر اتصال"),
    h("p", null, hops.length ? ["ایران ← ", hops.map((x) => [mono(x), " ← "]), "خارج"] : "مستقیم، بدون رله"),
    h("p.hint", null, "اگر مسیر ایران به خارج بسته است ولی هر دو به یک سرور سوم وصل می‌شوند، تانل را از آن رد کنید. رله چیزی را باز نمی‌کند و ذخیره نمی‌کند."),
    h("label.field", null, h("span", null, "آی‌پی سرور رله"), inp), out, h("div.actions", null, commands, ok, direct)];
}

// ---------------- sharing the ports of a tunnel with other servers
const LB_MODES = { rr: ["نوبتی", "هر اتصال تازه به سرور بعدی می‌رود."], source: ["بر اساس آی‌پی کاربر", "هر کاربر همیشه به همان سرور می‌رود."], standby: ["پشتیبان", "همه به این سرور می‌روند؛ فقط وقتی جواب ندهد به بقیه."] };
function shareCard(t) {
  const others = S.state.tunnels.filter((x) => x.id !== t.id && !isForward(x.type));
  const chosen = Object.fromEntries((t.share || "").split(" ").filter(Boolean).map((m) => { const [id, w] = m.split(":"); return [id, +w || 1]; }));
  const weight = (id) => { const i = h("input", { type: "number", min: "1", max: "10", dir: "ltr", value: String(chosen[id] || 1), "aria-label": "سهم" }); i.className = "short"; return i; };
  const own = weight(t.id), rows = others.map((x) => ({ x, box: h("input", { type: "checkbox", checked: !!chosen[x.id] }), w: weight(x.id) }));
  const mode = h("select", null, Object.entries(LB_MODES).map(([v, l]) => h("option", { value: v }, l[0]))), about = h("small.hint");
  mode.value = t.lb;
  const sync = () => { about.textContent = LB_MODES[mode.value][1]; };
  mode.addEventListener("change", sync); sync();
  const save = (members, m) => api("POST", "tunnels/" + t.id + "/share", { members, mode: m });
  const apply = button("ذخیره", "primary", () => {
    const members = rows.filter((r) => r.box.checked).map((r) => ({ id: r.x.id, weight: +r.w.value || 1 }));
    if (!members.length) return toast("حداقل یک تانل دیگر را انتخاب کنید", "err");
    members.unshift({ id: t.id, weight: +own.value || 1 });
    confirmBox("توزیع بار", "پورت‌های این تانل بین سرورهای انتخاب‌شده پخش می‌شوند. سرویس شما باید روی همه‌ی آن‌ها روی همین پورت‌ها اجرا شود. تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند.", "ذخیره", () => save(members, mode.value));
  });
  const off = t.share ? button("خاموش کردن", "", () => confirmBox("خاموش کردن توزیع بار", "پورت‌ها دوباره فقط به همین سرور می‌روند.", "خاموش کن", () => save([], mode.value))) : null;
  if (!can("admin")) apply.disabled = true;
  const names = (ids) => ids.map((id) => (S.state.tunnels.find((x) => x.id === id) || { name: "#" + id }).name).join("، ");
  return [h("h2", null, "توزیع بار و سرور پشتیبان"),
    t.share ? h("p", null, "اتصال‌های تازه الان به: ", h("b", null, names(t.share_active) || "—")) : h("p.hint", null, "پورت‌های این تانل را بین چند سرور خارج پخش کنید، یا یک سرور را پشتیبان بگذارید."),
    !others.length ? h("p.hint", null, "برای این کار یک تانل دیگر به سرور خارج دوم بسازید.") : h("div.stack", null,
      h("label.field", null, h("span", null, "روش"), mode, about),
      h("div.share-list", null, h("div.share-row", null, h("span", null, t.name, h("small.hint", null, " (همین تانل)")), own),
        rows.map((r) => h("div.share-row", null, h("label.check", null, r.box, h("span", null, r.x.name, " ", mono(r.x.peer))), r.w))),
      h("p.hint", null, "عدد کنار هر سرور سهم آن است. سروری که جواب ندهد تا برگشتنش کنار گذاشته می‌شود؛ اتصال‌های باز روی همان سرور قبلی می‌مانند."),
      h("div.actions", null, apply, off))];
}

// ---------------- who may use the forwarded ports
function aclCard(t) {
  const area = (value, label, hint) => { const a = h("textarea", { rows: "3", dir: "ltr", placeholder: "5.6.7.0/24", spellcheck: "false" }); a.value = (value || "").split(" ").join("\n"); return [a, h("label.field", null, h("span", null, label), a, h("small.hint", null, hint))]; };
  const [allow, allowField] = area(t.allow, "فقط این آدرس‌ها", "خالی یعنی همه. در هر خط یک آی‌پی یا بازه.");
  const [block, blockField] = area(t.block, "مسدود", "این آدرس‌ها هیچ‌وقت وصل نمی‌شوند.");
  const out = h("pre.output.hidden", { dir: "ltr" });
  const lists = () => ({ allow: allow.value.split(/[\s,]+/).filter(Boolean), block: block.value.split(/[\s,]+/).filter(Boolean) });
  const preview = button("پیش‌نمایش قوانین", "", (b) => act(b, async () => {
    const r = await api("POST", "tunnels/" + t.id + "/acl", Object.assign(lists(), { preview: true }));
    out.textContent = r.rules.join("\n") || "# no rules"; out.classList.remove("hidden");
  }));
  const save = button("ذخیره", "primary", (b) => {
    const send = () => api("POST", "tunnels/" + t.id + "/acl", lists());
    if (lists().allow.length) confirmBox("محدود کردن پورت‌ها", "فقط آدرس‌های فهرست می‌توانند اتصال تازه به پورت‌های این تانل باز کنند. SSH و پنل تغییری نمی‌کنند.", "ذخیره", send);
    else act(b, send, "ذخیره شد");
  });
  if (!can("admin")) save.disabled = preview.disabled = true;
  return [h("h2", null, "محدودیت آی‌پی"), h("p.hint", null, "فقط روی اتصال‌های تازه به پورت‌های همین تانل اثر دارد؛ اتصال‌های باز، SSH و پنل دست نمی‌خورند."),
    h("div.form-row", null, allowField, blockField), h("div.actions", null, save, preview), out];
}

// ---------------- topology
const TOPO_COLOR = { online: "var(--bar-ok)", degraded: "var(--bar-warn)", "no-reply": "var(--bar-bad)", down: "var(--bar-bad)", disabled: "var(--line2)", checking: "var(--line2)", switching: "var(--accent)" };
// This server in the middle, the others around it; positions the user dragged are kept.
function topoLayout(ts, mini) {
  const saved = mini ? {} : JSON.parse(pref("topo") || "{}"), pos = { 0: saved[0] || { x: 0, y: 0 } }, n = ts.length;
  ts.forEach((t, i) => {
    const ringNo = Math.floor(i / 8), k = Math.min(8, n - ringNo * 8), a = n === 1 ? Math.PI : Math.PI + (i % 8) * 2 * Math.PI / k + ringNo * 0.4, R = 1 + ringNo * 0.75;
    pos[t.id] = saved[t.id] || { x: Math.cos(a) * (mini && n < 3 ? 250 : 300) * R, y: Math.sin(a) * (mini ? 130 : 190) * R };
  });
  return pos;
}
function topoSvg(s, mini) {
  const ts = s.tunnels, pos = topoLayout(ts, mini), all = Object.values(pos), pad = mini ? 90 : 130;
  const x0 = Math.min(...all.map((p) => p.x)) - pad, x1 = Math.max(...all.map((p) => p.x)) + pad, y0 = Math.min(...all.map((p) => p.y)) - 70, y1 = Math.max(...all.map((p) => p.y)) + 70;
  // Few servers: keep the boxes at a normal size instead of filling the page.
  const wide = Math.max(x1 - x0, mini ? 0 : innerWidth > 860 ? 900 : 520), left = (x0 + x1 - wide) / 2;
  const root = svg("svg", { class: "topo", viewBox: [left, y0, wide, Math.max(y1 - y0, 220)].join(" "), role: "img", "aria-label": "نقشه‌ی سرورها و تانل‌ها" }), edges = svg("g", {}), nodes = svg("g", {});
  const place = () => {
    edges.replaceChildren(...ts.map((t) => {
      const a = pos[0], b = pos[t.id], st = look(t), mx = (a.x + b.x) / 2, my = (a.y + b.y) / 2, label = P(t.type).name, w = Math.max(label.length * 7.2, 70) + 18, backup = t.primary !== t.type;
      const g = svg("g", { class: "edge", tabindex: mini ? null : 0, role: mini ? null : "link", "aria-label": tname(t) + "، " + STATUS[st] }, svg("line", { x1: a.x, y1: a.y, x2: b.x, y2: b.y, class: "wide" }),
        svg("line", { x1: a.x, y1: a.y, x2: b.x, y2: b.y, stroke: TOPO_COLOR[st], "stroke-width": 2.5, "stroke-dasharray": isDown(t) ? "3 7" : t.status === "disabled" ? "2 6" : null }),
        svg("g", { transform: `translate(${mx} ${my})` }, svg("rect", { x: -w / 2, y: mini ? -12 : -21, width: w, height: mini ? 24 : 42, rx: 7, class: "tagbox" }), svg("text", { y: mini ? 4.5 : -4, "text-anchor": "middle", class: "strong" }, label),
          mini ? null : svg("text", { y: 13, "text-anchor": "middle" }, t.status === "online" ? ms(t.rtt) + (backup ? " · backup" : "") : "—")));
      if (!mini) { const go = () => { location.hash = "#/t/" + t.id; }; g.addEventListener("click", go); g.addEventListener("keydown", (e) => { if (e.key === "Enter") go(); });
        tip(g, () => [h("b", null, tname(t) + " · " + STATUS[st]), h("div", null, h("i.key.s1"), "دریافت ", ltr(rate(last(t.rx_hist)))), h("div", null, h("i.key.s2"), "ارسال ", ltr(rate(last(t.tx_hist)))), h("div", null, "سلامت ", ltr(t.health.score == null ? "—" : t.health.score + " / 100"))]); }
      return g;
    }));
  };
  const node = (id, title, sub, cls, href) => {
    const p = pos[id], g = svg("g", { class: "node " + cls, transform: `translate(${p.x} ${p.y})`, tabindex: mini ? null : 0 }, svg("rect", { x: -74, y: -27, width: 148, height: 54, rx: 9 }), svg("text", { y: -3, "text-anchor": "middle", class: "strong" }, title.length > 17 ? title.slice(0, 16) + "…" : title), svg("text", { y: 15, "text-anchor": "middle" }, sub));
    if (mini) return g;
    let moved = false;
    g.addEventListener("pointerdown", (e) => {
      e.stopPropagation(); g.setPointerCapture(e.pointerId); moved = false;
      const m = root.getScreenCTM(), sx = e.clientX, sy = e.clientY, ox = p.x, oy = p.y;
      const mv = (ev) => { if (Math.hypot(ev.clientX - sx, ev.clientY - sy) < 4 && !moved) return; moved = true; p.x = ox + (ev.clientX - sx) / m.a; p.y = oy + (ev.clientY - sy) / m.d; g.setAttribute("transform", `translate(${p.x} ${p.y})`); place(); };
      const up = () => { g.removeEventListener("pointermove", mv); if (moved) pref("topo", JSON.stringify(pos)); };
      g.addEventListener("pointermove", mv); g.addEventListener("pointerup", up, { once: true }); g.addEventListener("pointercancel", up, { once: true });
    });
    g.addEventListener("click", () => { if (!moved) location.hash = href; });
    g.addEventListener("keydown", (e) => { if (e.key === "Enter") location.hash = href; });
    return g;
  };
  place();
  nodes.append(node(0, s.server.hostname || "panel", s.server.public_ip, "master", "#/nodes"), ...ts.map((t) => node(t.id, tname(t), t.peer, look(t), "#/nodes")));
  root.append(edges, nodes);
  return root;
}
const Topology = {
  title: "توپولوژی",
  build(root) {
    this.view = null; this.wrap = h("div.topo-wrap");
    const zoom = (k) => this.zoom(k);
    add(root, [pageHead("توپولوژی شبکه", button("چیدمان خودکار", "", () => { pref("topo", "{}"); this.view = null; this.draw(); })), h("section.card.flush.topo-card", null, this.wrap, h("div.topo-tools", null, h("button.btn.icon", { type: "button", "aria-label": "بزرگ‌تر", onclick: () => zoom(0.8) }, "+"), h("button.btn.icon", { type: "button", "aria-label": "کوچک‌تر", onclick: () => zoom(1.25) }, "−"),
      h("button.btn.icon", { type: "button", "aria-label": "تمام‌صفحه", onclick: () => { const c = this.wrap.parentNode; if (document.fullscreenElement) document.exitFullscreen(); else if (c.requestFullscreen) c.requestFullscreen(); } }, icon("fit")))),
      h("div.legend.wrap", null, [["ok", "سالم"], ["warn", "دارای اختلال"], ["bad", "قطع"], ["none", "متوقف یا نامشخص"]].map(([c, l]) => h("span", null, h("i.key." + c), l)), h("span.hint", null, "روی هر خط یا سرور بزنید؛ سرورها را بکشید تا جابه‌جا شوند."))]);
    this.down = false;
    this.wrap.addEventListener("pointerdown", () => { this.down = true; }); addEventListener("pointerup", this.upH = () => { this.down = false; });
  },
  destroy() { removeEventListener("pointerup", this.upH); },
  zoom(k) { const v = this.view; v[0] += v[2] * (1 - k) / 2; v[1] += v[3] * (1 - k) / 2; v[2] *= k; v[3] *= k; this.svg.setAttribute("viewBox", v.join(" ")); },
  update(s) { if (!this.down) slot(this.wrap, [s.server.public_ip, s.tunnels.map((t) => [t.id, t.name, look(t), t.type, Math.round(t.rtt * 10), t.primary])], () => { this.make(s); return this.svg; }); },
  draw() { this.wrap._sig = null; this.update(S.state); },
  make(s) {
    const e = this.svg = topoSvg(s, false);
    if (this.view) e.setAttribute("viewBox", this.view.join(" ")); else this.view = e.getAttribute("viewBox").split(" ").map(Number);
    e.addEventListener("wheel", (ev) => { ev.preventDefault(); this.zoom(ev.deltaY > 0 ? 1.12 : 0.89); }, { passive: false });
    e.addEventListener("pointerdown", (ev) => {
      if (ev.target.closest(".edge")) return;
      e.setPointerCapture(ev.pointerId);
      const m = e.getScreenCTM(), sx = ev.clientX, sy = ev.clientY, ox = this.view[0], oy = this.view[1];
      const mv = (x) => { this.view[0] = ox - (x.clientX - sx) / m.a; this.view[1] = oy - (x.clientY - sy) / m.d; e.setAttribute("viewBox", this.view.join(" ")); };
      e.addEventListener("pointermove", mv); e.addEventListener("pointerup", () => e.removeEventListener("pointermove", mv), { once: true });
    });
  }
};

// ---------------- nodes
const meter = (v) => { const i = h("i"); i.style.width = Math.min(100, v || 0) + "%"; return h("div.meter" + (v >= 90 ? ".bad" : v >= 75 ? ".warn" : ""), null, i); };
function nodeCard(n) {
  const x = n.sys || {}, mem = x.mem_total ? 100 * x.mem_used / x.mem_total : null, ct = x.conntrack_max ? 100 * x.conntrack / x.conntrack_max : null;
  const bar = (l, v, text) => h("div.gauge", null, h("div", null, h("span", null, l), ltr(v == null ? "—" : text || Math.round(v) + "%")), meter(v));
  return h("article.card", null, h("div.card-head", null, h("div", null, h("h2", null, n.name), h("div.tun-sub", null, h("span.state." + (n.up ? "online" : n.silent ? "checking" : "no-reply"), null, n.up ? "متصل به پنل" : n.silent ? "بدون گزارش" : "قطع از پنل"), mono(n.ip))), h("span.badge", null, n.role)),
    n.sys ? [h("div.gauges", null, bar("پردازنده", x.cpu), bar("حافظه", mem), bar("دیسک", x.disk), bar("جدول اتصال‌ها", ct, x.conntrack == null ? "" : x.conntrack.toLocaleString("en-US") + " / " + x.conntrack_max.toLocaleString("en-US"))),
      h("dl.facts", null, [["نام میزبان", ltr(x.hostname || "—")], ["سیستم‌عامل", ltr(x.os || "—")], ["کرنل", ltr(x.kernel || "—")], ["هسته و معماری", ltr(x.cpus ? x.cpus + " × " + (x.arch || "") : "—")], ["روشن از", x.uptime ? dur(x.uptime) + " پیش" : "—"], ["نسخه", ltr(x.version || "—")]].map(([a, b]) => [h("dt", null, a), h("dd", null, b)]))]
      : h("p.hint", null, "وقتی این سرور به پنل وصل شود، منابع و نسخه‌اش اینجا می‌آید."), n.acts ? h("div.actions", null, n.acts) : null);
}
const Nodes = {
  title: "نودها",
  build(root) { this.grid = h("div.tgrid"); add(root, [pageHead("نودها", can("admin") && h("button.btn.primary", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), this.grid]); },
  update(s) {
    const sv = s.server, old = s.tunnels.filter((t) => t.link.up && newer(sv.version, t.link.version));
    slot(this.grid, [Math.round(sv.cpu), Math.round(sv.load * 10), s.tunnels.map((t) => [t.id, t.name, t.link.up, t.link.version, Math.round((t.link.sys || {}).cpu), (t.link.sys || {}).conntrack])], () => [
      nodeCard({ name: "این سرور", ip: sv.public_ip, up: true, sys: sv, role: isIran() ? "مستر · ایران" : "مستر · خارج" }),
      s.tunnels.map((t) => nodeCard({ name: tname(t), ip: t.peer, up: t.link.up, silent: !t.link.up && !isDown(t), sys: t.link.sys && t.link.sys.hostname ? t.link.sys : null, role: "نود · " + otherSide(), acts: [h("a.btn", { href: "#/t/" + t.id }, "تانل"),
        old.includes(t) && !t.node_of_other && can("admin") ? button("آپدیت به " + sv.version, "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/update", {}), "دستور آپدیت فرستاده شد")) : null, !t.link.up && t.join ? button("دستور اتصال", "", () => joinModal(t)) : null] }))]);
  }
};

// ---------------- every protocol in one table: test one or all, compare, switch
const BENCH_SORT = [["score", "بهترین اول"], ["down", "سریع‌ترین به ایران"], ["up", "سریع‌ترین به خارج"], ["rtt", "کمترین تاخیر"], ["group", "به ترتیب دسته"]];
const Bench = {
  title: "تست پروتکل‌ها",
  build(root, id) {
    this.id = id || null; this.root = root; this.policy = null; this.data = null; this.shown = null; this.secs = pref("secs") || "3";
    this.q = ""; this.only = "all"; this.group = ""; this.sort = pref("bsort") || "score"; this.order = null;
    const redraw = () => { this.order = null; this.out._sig = null; if (S.state) this.draw(); };
    const q = h("input", { type: "search", placeholder: "جستجوی پروتکل", "aria-label": "جستجوی پروتکل", oninput: () => { this.q = q.value.trim().toLowerCase(); redraw(); } });
    const group = h("select", { "aria-label": "دسته", onchange: () => { this.group = group.value; redraw(); } }, h("option", { value: "" }, "همه‌ی دسته‌ها"), GROUPS.map(([g, title]) => h("option", { value: g }, title)));
    const sort = h("select", { "aria-label": "ترتیب", onchange: () => { this.sort = sort.value; pref("bsort", this.sort); redraw(); } }, BENCH_SORT.map(([v, l]) => h("option", { value: v }, l)));
    sort.value = this.sort;
    const only = segmented([["all", "همه"], ["ok", "جواب داده"], ["bad", "ناموفق"], ["enc", "رمزدار"]], "all", (v) => { this.only = v; redraw(); });
    this.bar = h("section.card.bench-bar"); this.sum = h("div.bsum"); this.tools = h("div.filters.bench-tools", null, q, only, group, sort); this.out = h("section.card.flush.bench-card");
    add(root, [pageHead("تست پروتکل‌ها", button("CSV", "", () => this.export("csv")), button("JSON", "", () => this.export("json"))), this.bar, this.sum, this.tools, this.out,
      h("p.hint", null, "هر پروتکل به صورت یک تانل موقت بین همین دو سرور تست می‌شود و تانل اصلی قطع نمی‌شود. تست سرعت در هر جهت حداکثر حدود ", ltr("64 MB"), " پهنای باند مصرف می‌کند. نتیجه‌ها تا ۱۴ روز نگه داشته می‌شوند و ترتیب پشتیبان‌های خودکار از همین‌ها ساخته می‌شود.")]);
  },
  destroy() { clearTimeout(this.timer); this.root = null; },
  async start(types) { await api("POST", "tunnels/" + this.id + "/benchmark", { types, secs: +this.secs }); await this.poll(); },
  job() { const j = this.data && this.data.job; return j && j.state === "running" ? j : null; },
  results() { return Object.fromEntries((this.data ? this.data.latest : []).map((r) => [r.type, r])); },
  best() { return this.data ? this.data.latest.reduce((a, r) => r.score != null && (!a || r.score > a.score) ? r : a, null) : null; },
  update(s) {
    const ts = s.tunnels.filter((t) => !t.node_of_other);
    if (!this.id || !ts.some((t) => t.id === this.id)) this.id = ts.length ? ts[0].id : null;
    const t = this.t = ts.find((x) => x.id === this.id);
    for (const x of [this.sum, this.tools, this.out]) x.classList.toggle("hidden", !t);
    if (!t) { slot(this.bar, 0, () => h("div.empty", null, "اول یک سرور اضافه کنید.")); return; }
    if (this.shown !== t.id) { this.shown = t.id; this.data = null; this.order = null; this.poll(); }
    const err = this.data && this.data.job && this.data.job.error, running = !!this.job();
    slot(this.bar, [ts.map((x) => [x.id, x.name]), t.id, t.link.up, t.link.types, t.link.installable, s.server.types, running, this.policy, err], () => {
      const sel = h("select", { onchange: () => { location.hash = "#/bench/" + sel.value; } }, ts.map((x) => h("option", { value: String(x.id) }, tname(x)))); sel.value = String(t.id);
      const secs = h("select", { onchange: () => { this.secs = secs.value; pref("secs", secs.value); } }, [[1, "۱ ثانیه"], [3, "۳ ثانیه"], [6, "۶ ثانیه"], [10, "۱۰ ثانیه"]].map(([v, l]) => h("option", { value: String(v) }, l))); secs.value = this.secs;
      const pol = h("select", { onchange: () => { this.policy = pol.value; this.order = null; this.poll(); } }, Object.entries(POLICY).map(([v, l]) => h("option", { value: v }, l))); pol.value = this.policy || "balanced";
      const list = Object.keys(S.proto).filter((k) => support(k, t.link, t.ports)[0] !== "no"), all = button("تست همه (" + fa.format(list.length) + ")", "primary", (b) => act(b, () => this.start(list)));
      all.disabled = running || !t.link.up || !can("operator");
      return [h("label.field", null, h("span", null, "تانل"), sel), h("label.field", null, h("span", null, "مدت تست سرعت در هر جهت"), secs), h("label.field", null, h("span", null, "امتیاز بر اساس"), pol),
        h("div.actions", null, all, running ? button("توقف", "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/benchmark_stop", {}))) : null),
        t.link.up ? null : h("div.notice.warn", null, h("div", null, h("h3", null, "سرور مقابل به پنل وصل نیست"), h("p", null, "برای تست، دستور اتصال را یک بار روی آن اجرا کنید.")), t.join ? h("div.actions", null, button("دستور اتصال", "", () => joinModal(t))) : null),
        err ? h("div.notice.warn", null, h("div", null, h("h3", null, trErr(err)))) : null];
    });
    this.summary();
    this.draw();
  },
  // The recommendation (or what is being tested now) and how far the comparison has got.
  summary() {
    const t = this.t, job = this.job(), tested = Object.values(this.results()), ok = tested.filter((r) => r.ok).length, best = this.best();
    const total = Object.keys(S.proto).filter((k) => support(k, t.link, t.ports)[0] !== "no").length;
    slot(this.sum, [tested.length, ok, total, best && [best.type, best.down, best.up, best.rtt, best.score], t.type, t.link.up, job && [job.now, job.results.length, job.types.length, job.stage]], () => {
      const tile = (label, v, cls) => h("div.bcard", null, h("span.kpi-l", null, label), h("b.big" + (cls ? "." + cls : ""), null, ltr(v)));
      let lead;
      if (job) {
        const m = h("i"); m.style.width = Math.round(100 * job.results.length / Math.max(1, job.types.length)) + "%";
        lead = [h("span.mark.run.spin"), h("div.grow", null, h("span.kpi-l", null, job.stage === "install" ? "در حال آماده کردن دو سرور..." : "در حال تست..."), h("b.big", null, job.now ? ltr(P(job.now).name) : "—"),
          h("div.meter", null, m), h("p.hint", null, ltr(fa.format(job.results.length) + " / " + fa.format(job.types.length))))];
      } else if (best) {
        lead = [ring(best.score, "huge"), h("div.grow", null, h("span.kpi-l", null, "پیشنهاد برای این مسیر"), h("b.big", null, ltr(P(best.type).name)),
          h("p.hint", null, "به ایران ", ltr(rate(best.down)), "، به خارج ", ltr(rate(best.up)), "، تاخیر ", ltr(ms(best.rtt)))),
          best.type === t.type ? h("span.tag-ok", null, "همین حالا فعال است") : can("operator") ? button("استفاده از این پروتکل", "primary", () => switchType(t, best.type)) : null];
      } else lead = [ring(null, "huge"), h("div.grow", null, h("b.big", null, "هنوز نتیجه‌ای نیست"), h("p.hint", null, "«تست همه» را بزنید تا بهترین پروتکل این مسیر پیشنهاد شود."))];
      return [h("div.bcard.lead", null, lead), tile("تست‌شده", fa.format(tested.length) + " / " + fa.format(total)), tile("جواب داده", fa.format(ok), ok ? "tag-ok" : ""), tile("ناموفق", fa.format(tested.length - ok), tested.length > ok ? "tag-bad" : "")];
    });
  },
  // Measured ones first (best on top), then untested, failed and unsupported.
  rank(res, sup) {
    const all = GROUPS.flatMap(([g]) => Object.keys(S.proto).filter((k) => P(k).group === g)), key = this.sort;
    if (key === "group") return all;
    const val = (k) => { const r = res[k]; return r && r.ok && r[key] != null ? (key === "rtt" ? -r[key] : r[key]) : null; };
    const tier = (k) => val(k) != null ? 0 : !res[k] && sup[k][0] !== "no" ? 1 : res[k] ? 2 : 3;
    return all.slice().sort((a, b) => tier(a) - tier(b) || (val(b) || 0) - (val(a) || 0));
  },
  draw() {
    const t = this.t; if (!t) return;
    const job = this.job(), res = this.results(), sup = Object.fromEntries(Object.keys(S.proto).map((k) => [k, support(k, t.link, t.ports)]));
    const waiting = job ? job.types.slice(job.results.length).filter((k) => k !== job.now) : [], top = Math.max(1, ...Object.values(res).map((r) => Math.max(r.down || 0, r.up || 0)));
    if (!job || !this.order) this.order = this.rank(res, sup);   // rows stay put while a run is going
    const keys = this.order.filter((k) => {
      const p = P(k), r = res[k];
      return (!this.q || [p.name, p.id, netLabel(p)].join(" ").toLowerCase().includes(this.q)) && (!this.group || p.group === this.group)
        && (this.only === "all" || (this.only === "ok" ? r && r.ok : this.only === "bad" ? r && !r.ok : p.enc));
    });
    slot(this.out, [t.id, t.type, t.link.up, sup, res, job && [job.now, job.stage], waiting, keys], () => {
      const speed = (cls, v, label, c) => {
        const i = h("i." + cls); i.style.width = v ? Math.max(2, 100 * v / top) + "%" : "0";
        return h("td." + c, { "data-label": tr(label) }, h("div.bcell", null, h("b", null, ltr(v ? rate(v) : "—")), h("div.track", { "aria-hidden": "true" }, i)));
      };
      const num = (label, v, c) => h("td." + c, { "data-label": tr(label) }, h("b", null, ltr(v)));
      const row = (k) => {
        const p = P(k), r = res[k], [s, why] = sup[k], now = job && job.now === k, wait = waiting.includes(k), active = k === t.type;
        const test = button(wait ? "در صف" : r ? "تست دوباره" : "تست", "small", (x) => act(x, () => this.start([k])));
        test.disabled = s === "no" || !t.link.up || wait || now || !can("operator"); test.setAttribute("aria-label", "تست " + p.name);
        const use = r && r.ok && !active && s !== "no" && !now && can("operator") ? button("انتخاب", "small use", () => switchType(t, k)) : null;
        const name = h("td.c-name", null, h("div.bname", null, ring(r && r.ok ? r.score : null), h("div", null, h("b", null, p.enc ? icon("lock") : null, ltr(p.name)),
          h("small", null, netLabel(p) ? ltr(netLabel(p)) : null, active ? h("span.tag-ok", null, "فعال") : null, p.level === "beta" ? h("span", null, "آزمایشی") : null, s !== "ok" ? h("span", null, why) : null))));
        const cells = now ? h("td.c-msg", { colspan: "7" }, h("span.mark.run.spin"), h("span", null, job.stage === "install" ? "در حال آماده کردن دو سرور..." : "در حال تست..."))
          : r && !r.ok ? [h("td.c-msg", { colspan: "6" }, h("span.tag-bad", null, trErr(r.error))), h("td.c-when", null, when(r.t))]
            : !r || s === "no" ? h("td.c-msg.idle", { colspan: "7" }, s === "no" ? "" : "هنوز تست نشده")
              : [speed("a", r.down, "به ایران", "c-down"), speed("b", r.up, "به خارج", "c-up"), num("تاخیر", ms(r.rtt), "c-rtt"), num("نوسان", ms(r.jitter), "c-jit"),
                num("گم شدن", Math.round(r.loss) + "%", "c-loss"), num("زمان اتصال", r.setup + " s", "c-setup"), h("td.c-when", null, when(r.t))];
        return h("tr" + (active ? ".active" : "") + (s === "no" ? ".off" : ""), { "data-id": k }, name, cells, h("td.c-act", null, h("div", null, use, test)));
      };
      const head = [["پروتکل"], ["به ایران", "s1"], ["به خارج", "s2"], ["تاخیر"], ["نوسان"], ["گم شدن"], ["زمان اتصال"], ["آخرین تست"], [""]];
      return keys.length ? h("table.btable", null, h("thead", null, h("tr", null, head.map(([l, key]) => h("th", { scope: "col" }, key ? h("i.key." + key) : null, l)))), h("tbody", null, keys.map(row)))
        : h("div.empty", null, "پروتکلی با این فیلتر پیدا نشد.");
    });
  },
  async poll() {
    clearTimeout(this.timer);
    const id = this.id;
    try { const d = await api("GET", "tunnels/" + id + "/benchmark" + (this.policy ? "?policy=" + this.policy : "")); if (!this.root || this.id !== id) return; this.data = d; this.policy = d.policy; } catch (e) { if (e.auth) return; }
    if (this.root && this.job()) this.timer = setTimeout(() => this.poll(), 1200);
    if (this.root && S.state) this.update(S.state);
  },
  export(kind) {
    const rows = this.data ? this.data.latest : []; if (!rows.length) return toast("هنوز نتیجه‌ای نیست", "err");
    const name = "sutaw-benchmark-" + this.id + "." + kind;
    if (kind === "json") return save(name, "application/json", JSON.stringify({ tunnel: this.t.name, policy: this.data.policy, results: rows }, null, 2));
    save(name, "text/csv", csv([["protocol", "time", "ok", "score", "foreign_to_iran_bps", "iran_to_foreign_bps", "rtt_ms", "jitter_ms", "loss_percent", "setup_s", "cpu_percent", "error"]].concat(rows.map((r) => [r.type, new Date(r.t * 1000).toISOString(), r.ok, r.score, r.down, r.up, r.rtt, r.jitter, r.loss, r.setup, r.cpu, r.error]))));
  }
};

// ---------------- incidents: one outage or fault, with what was measured and what was done about it
const SURE = { yes: ["علت مشخص است", "online"], likely: ["علت احتمالی", "degraded"], unknown: ["علت نامشخص", "checking"] };
const incState = (x) => x.kind === "loss" ? ["degraded", "ثبت شد"] : x.end ? ["online", "رفع شد"] : [x.kind === "service" ? "degraded" : "down", "در جریان"];
const incName = (x) => x.name || "تانل حذف شده";
const incLength = (x) => x.kind === "loss" ? null : (x.end || Date.now() / 1000) - x.t;

// The recorded minutes around the incident: connection first, then delay and traffic.
function aroundStrip(around) {
  const e = h("div.strip.around", { role: "img", "aria-label": "وضعیت اتصال پیش و پس از قطعی" });
  for (const p of around.points) {
    const i = h("i" + (p.up == null ? "" : p.up >= 99 ? ".ok" : p.up >= 50 ? ".warn" : ".bad"));
    tip(i, () => [h("b", null, when(p.t)), p.up == null ? "ثبت نشده" : ["وصل: ", ltr(pct(p.up))]]);
    e.append(i);
  }
  const at = (p) => h("span", null, fmtTime.format(new Date(p.t * 1000)));
  return h("div.stack.tight", null, e, h("div.span", null, at(around.points[0]), at(last(around.points))),
    h("div.legend.wrap", null, [["ok", "وصل"], ["warn", "نیمه‌وصل"], ["bad", "قطع"], ["none", "ثبت نشده"]].map(([c, l]) => h("span", null, h("i.key." + c), l))));
}
function aroundCard(around) {
  if (!around) return h("section.card", null, h("h2", null, "قبل، هنگام و بعد"), h("div.empty", null, "برای این بازه داده‌ای نگه داشته نشده است. داده‌ی دقیقه‌ای ۸ روز می‌ماند."));
  const card = h("section.card", null, h("h2", null, "قبل، هنگام و بعد"), aroundStrip(around));
  if (around.points.some((p) => p.rtt != null)) {
    const box = h("div.chart"); add(card, [h("h3", null, "تاخیر"), box]);
    latencyChart(box, around.points.map((p) => ({ t: p.t, rtt: p.rtt, loss: p.up == null ? null : 100 - p.up })));
  }
  if (around.points.some((p) => p.rx || p.tx)) {
    const box = h("div.chart"); add(card, [h("h3", null, "ترافیک"), box]);
    trafficChart(box, around.points.map((p) => ({ t: p.t, rx: p.rx || 0, tx: p.tx || 0 })), around.step);
  }
  return card;
}

// Every step of one incident in order: the start, what was done, the end.
function incSteps(x) {
  const out = [[x.t, x.kind === "loss" ? "افت کیفیت ثبت شد" : "مشکل شروع شد", "bad"]];
  for (const a of x.actions || []) out.push([a.t, [a.text, a.n > 1 ? h("small.hint", null, " (", fa.format(a.n), " بار)") : null], "info"]);
  if (x.end && x.kind !== "loss") out.push([x.end, x.recovery || "رفع شد", "ok"]);
  return h("ol.events", null, out.map(([t, text, level]) => h("li." + level, null, h("i"), h("div", null, h("p", null, text)), h("time", null, when(t)))));
}
function incPath(x) {
  if (!x.peer) return "—";
  const ends = x.here === "foreign" ? ["خارج", "ایران"] : ["ایران", "خارج"];
  return [ends[0], x.via ? " ← رله " : " ← ", x.via ? ltr(x.via) : null, x.via ? " ← " : null, ends[1], " ", mono(x.peer)];
}
function incDetail(x, around) {
  const [state, label] = incState(x), len = incLength(x), sure = SURE[x.sure];
  const item = (l, v) => h("div.m", null, h("span", null, l), h("b", null, v));
  const report = () => save("sutaw-incident-" + x.id + ".json", "application/json", JSON.stringify({ incident: x, around }, null, 2));
  return [
    h("section.card", null,
      h("div.card-head", null, h("div", null, h("h2", null, x.title), h("span.hint", null, incName(x))), h("span.state." + state, null, label)),
      h("div.nums.inc-nums", null, item("شروع", when(x.t)), x.end && x.kind !== "loss" ? item("پایان", when(x.end)) : null, len != null ? item("مدت", dur(len)) : null,
        x.type ? item("نوع تانل", P(x.type).name) : null, x.peer ? item("مسیر", incPath(x)) : null),
      h("div.actions", null, x.tid ? h("a.btn", { href: "#/t/" + x.tid }, "باز کردن تانل") : null,
        x.tid && can("operator") ? button("تست کامل", "", () => { Tunnel.autotest = true; location.hash = "#/t/" + x.tid + "/diag"; }) : null,
        button("دانلود گزارش", "quiet", report))),
    h("section.card", null, h("div.card-head", null, h("h2", null, "علت و پیشنهاد"), sure ? h("span.state." + sure[1], null, sure[0]) : null),
      h("p", null, x.detail || "—"), x.recovery ? h("p.hint", null, x.recovery) : null),
    aroundCard(around),
    h("div.cols", null,
      h("section.card", null, h("h2", null, "شواهد"), x.facts && x.facts.length ? h("ul.inc-facts", null, x.facts.map((f) => h("li", null, f)))
        : h("div.empty", null, "برای این مورد شواهدی ثبت نشده است. شواهد از این نسخه به بعد ثبت می‌شود.")),
      h("section.card", null, h("h2", null, "روند رویداد"), incSteps(x)))
  ];
}

const Incidents = {
  title: "قطعی‌ها",
  build(root, id) {
    this.id = id || 0; this.kind = "all"; this.all = null; this.at = 0; this.seq = (this.seq || 0) + 1;
    this.sum = h("div.figures.four"); this.list = h("section.card.flush.inc-list"); this.detail = h("div.stack.inc-detail");
    const filter = segmented([["all", "همه"], ["open", "در جریان"], ["down", "قطعی"], ["other", "اختلال"]], this.kind, (v) => { this.kind = v; this.draw(); });
    const report = () => save("sutaw-incidents.csv", "text/csv", csv([["start", "end", "tunnel", "kind", "title", "advice", "evidence", "actions"]].concat(this.rows().map((x) =>
      [new Date(x.t * 1000).toISOString(), x.end ? new Date(x.end * 1000).toISOString() : "", x.name, x.kind, x.title, x.detail, (x.facts || []).join(" | "), (x.actions || []).map((a) => a.text).join(" | ")]))));
    add(root, [pageHead("قطعی‌ها و اختلال‌ها", button("خروجی CSV", "", report)), this.sum,
      h("div.inc" + (id ? ".one" : ""), null, h("div.stack.inc-side", null, filter, this.list), h("div.stack", null, h("a.link.inc-back", { href: "#/incidents" }, "بازگشت به فهرست"), this.detail))]);
  },
  rows() {
    return (this.all || []).filter((x) => this.kind === "all" || (this.kind === "open" ? !x.end : this.kind === "down" ? x.kind === "down" : x.kind !== "down"));
  },
  async load() {
    this.at = Date.now() + 8000;
    const seq = this.seq, here = () => S.view === "incidents" && seq === this.seq;
    try {
      const all = (await api("GET", "incidents")).incidents;
      if (!here()) return;
      this.all = all; this.draw();
      const pick = this.id || (all[0] && all[0].id);
      if (!pick) return slot(this.detail, "none", () => null);
      const d = await api("GET", "incidents/" + pick);
      // A finished incident no longer changes, so its charts are not redrawn under the pointer.
      if (here()) slot(this.detail, [d.incident, d.incident.end ? 0 : d.around], () => incDetail(d.incident, d.around));
    } catch (e) {
      if (here() && !e.auth) slot(this.detail, e.message, () => h("div.empty", null, e.message));
    }
  },
  draw() {
    const all = this.all || [], now = Date.now() / 1000, week = all.filter((x) => x.kind === "down" && x.t > now - 7 * 86400), done = week.filter((x) => x.end);
    const lost = week.reduce((a, x) => a + (x.end || now) - x.t, 0), open = all.filter((x) => !x.end).length;
    slot(this.sum, [open, week.length, Math.floor(lost / 60)], () => [["در جریان", fa.format(open)], ["قطعی در ۷ روز", fa.format(week.length)],
      ["مجموع زمان قطعی", week.length ? dur(lost) : "—"], ["میانگین زمان بازیابی", done.length ? dur(done.reduce((a, x) => a + x.end - x.t, 0) / done.length) : "—"]]
      .map(([l, v]) => h("div.fig", null, h("span", null, l), h("b", null, v))));
    const rows = this.rows(), shown = this.id || (all[0] && all[0].id);
    slot(this.list, [this.kind, shown, rows.map((x) => [x.id, x.end, x.title]), Math.floor(now / 60)], () => rows.length ? rows.map((x) => {
      const [state] = incState(x), len = incLength(x);
      return h("a.inc-item." + state, { href: "#/incidents/" + x.id, "aria-current": x.id === shown ? "true" : null }, h("i"),
        h("div", null, h("b", null, incName(x)), h("span", null, x.title), h("small", null, when(x.t), len != null ? [" · ", dur(len)] : null, !x.end ? [" · ", "در جریان"] : null)));
    }) : h("div.empty", null, all.length ? "موردی با این فیلتر نیست." : "هنوز هیچ قطعی یا اختلالی ثبت نشده است."));
  },
  update() { if (Date.now() > this.at) this.load(); }
};

// ---------------- events
const KIND = { down: "قطعی", failover: "تغییر خودکار", failback: "بازگشت", switch: "تغییر پروتکل", service: "سرویس", quota: "سقف ترافیک", loss: "گم شدن بسته", mtu: "MTU", up: "وصل", pause: "توقف", delete: "حذف", restore: "بازیابی", heal: "خودترمیمی" };
function eventList(ev, small) {
  return h("ol.events" + (small ? ".small" : ""), null, ev.map((e) => h("li." + e.level, null, h("i"), h("div", null, h("h3", null, e.name ? e.name + ": " : "", e.title), e.detail && !small ? h("p", null, e.detail) : null,
    e.kind === "down" ? h("p", null, e.end ? "مدت قطعی: " + dur(e.end - e.t) : h("span.tag-bad", null, "هنوز قطع است، از " + dur(Date.now() / 1000 - e.t) + " پیش"), " ",
      h("a.link", { href: "#/incidents/" + e.id, onclick: closeModal }, "جزئیات قطعی")) : null), h("time", null, when(e.t)))));
}
const Events = {
  title: "رویدادها",
  build(root) {
    this.kind = "all"; this.q = ""; this.list = h("section.card"); this.sum = h("div.figures.three");
    const q = h("input", { type: "search", placeholder: "جستجو در رویدادها", "aria-label": "جستجو در رویدادها", oninput: () => { this.q = q.value.trim(); this.update(); } });
    const k = h("select", { "aria-label": "نوع رویداد", onchange: () => { this.kind = k.value; this.update(); } }, h("option", { value: "all" }, "همه‌ی رویدادها"), Object.entries(KIND).map(([v, l]) => h("option", { value: v }, l)));
    add(root, [pageHead("رویدادها", button("خروجی CSV", "", () => save("sutaw-events.csv", "text/csv", csv([["time", "end", "tunnel", "kind", "level", "title", "detail"]].concat(this.rows().map((e) => [new Date(e.t * 1000).toISOString(), e.end ? new Date(e.end * 1000).toISOString() : "", e.name, e.kind, e.level, e.title, e.detail])))))), this.sum, h("div.filters", null, q, k), this.list]);
  },
  rows() { return (S.events || []).filter((e) => (this.kind === "all" || e.kind === this.kind) && (!this.q || (e.name + " " + e.title + " " + e.detail).includes(this.q))); },
  update() {
    const ev = this.rows(), now = Date.now() / 1000, d = (S.events || []).filter((e) => e.kind === "down" && e.t > now - 7 * 86400), lost = d.reduce((a, e) => a + (e.end || now) - e.t, 0);
    slot(this.sum, [d.length, Math.floor(lost / 60)], () => [["قطعی در ۷ روز", fa.format(d.length)], ["مجموع زمان قطعی", d.length ? dur(lost) : "—"], ["تغییر خودکار در ۷ روز", fa.format((S.events || []).filter((e) => (e.kind === "failover" || e.kind === "failback") && e.level === "ok" && e.t > now - 7 * 86400).length)]].map(([l, v]) => h("div.fig", null, h("span", null, l), h("b", null, v))));
    slot(this.list, [this.kind, this.q, ev.map((e) => [e.id, e.end, e.title, e.detail]), Math.floor(now / 60)], () => ev.length ? eventList(ev) : h("div.empty", null, (S.events || []).length ? "رویدادی با این فیلتر پیدا نشد." : "هنوز رویدادی ثبت نشده است. قطع و وصل شدن تانل‌ها اینجا می‌آید."));
  }
};

// ---------------- usage
const Usage = {
  title: "ترافیک",
  build(root) {
    this.tab = h("section.card");
    add(root, [pageHead("ترافیک"), historyCard("همه‌ی تانل‌ها", "history"), this.tab]);
  },
  update(s) {
    slot(this.tab, s.tunnels.map((t) => [t.id, t.name, t.month, t.settings]), () => [h("h2", null, "این ماه، به تفکیک تانل"), s.tunnels.length ? h("div.scroll", null, h("table", null,
      h("thead", null, h("tr", null, ["تانل", "دریافت", "ارسال", "مجموع", "سقف"].map((x) => h("th", null, x)))), h("tbody", null, s.tunnels.map((t) => {
        const m = t.month || { rx: 0, tx: 0 }, q = t.settings.quota_gb;
        return h("tr", null, h("td", null, h("a", { href: "#/t/" + t.id }, t.name || "#" + t.id)), h("td.n", null, ltr(bytes(m.rx))), h("td.n", null, ltr(bytes(m.tx))), h("td.n", null, ltr(bytes(m.rx + m.tx))),
          h("td.n", null, q ? ltr(q + " GB (" + Math.round((m.rx + m.tx) / q / 1e7) + "%)") : "—"));
      })))) : h("div.empty", null, "تانلی وجود ندارد.")]);
  }
};

// ---------------- settings
// ---------------- settings, in tabs
const SET_TABS = [["", "عمومی"], ["security", "امنیت"], ["users", "کاربران"], ["alerts", "هشدارها"], ["backups", "پشتیبان"], ["api", "API"]];
const SET_ROLE = { users: "owner", backups: "owner", api: "owner", alerts: "admin" };
const field = (label, el, hint) => h("label.field", null, h("span", null, label), el, hint ? h("small.hint", null, hint) : null);
const pick = (options, value, attrs) => { const e = h("select", attrs || null, options.map(([v, l]) => h("option", { value: String(v) }, l))); e.value = String(value); return e; };
// A form whose button shows progress and whose error stays next to it.
function saveForm(label, fn, ...kids) {
  const err = h("div.form-err", { role: "alert" }), ok = h("button.btn.primary", { type: "submit" }, label);
  return h("form.form", { onsubmit: async (e) => { e.preventDefault(); err.textContent = ""; ok.disabled = true; try { await fn(); } catch (x) { if (!x.auth) err.textContent = x.message; } finally { ok.disabled = false; } } }, kids, err, h("div.actions", null, ok));
}
const roleSelect = (v) => pick(Object.entries(ROLE).slice(0, 3).map(([k, l]) => [k, l]), v);
const ROLE_HINT = "بیننده فقط می‌بیند. اپراتور تست و توقف و تغییر پروتکل هم دارد. مدیر تانل و پورت و هشدار را هم مدیریت می‌کند. کاربران، توکن‌ها و پشتیبان فقط با مالک است.";
const Settings = {
  title: "تنظیمات",
  build(root, id, tab) {
    const tabs = SET_TABS.filter(([k]) => !SET_ROLE[k] || can(SET_ROLE[k]));
    this.tab = tabs.some((x) => x[0] === tab) ? tab : ""; this.root = root; this.body = h("div.stack");
    add(root, [pageHead("تنظیمات"), h("nav.subtabs", { "aria-label": "بخش‌های تنظیمات" }, tabs.map(([k, l]) => h("a", { href: "#/settings" + (k ? "/" + k : ""), "aria-current": k === this.tab ? "page" : null }, l))), this.body]);
    this.loaded = false; if (!this.tab) { this.up = h("section.card"); this.srv = h("section.card"); add(this.body, [h("div.cols", null, this.up, this.srv)]); }
  },
  destroy() { this.root = null; },
  update(s) { if (!this.tab) this.general(s); else if (!this.loaded) { this.loaded = true; this.load(); } },
  async load() {
    const tab = this.tab, body = this.body;
    try { const parts = await this[tab](); if (this.body === body && this.root) { body.replaceChildren(); add(body, [parts]); } }
    catch (e) { if (!e.auth && this.body === body) { body.replaceChildren(h("div.notice", null, h("div", null, h("h3", null, e.message)), h("div.actions", null, button("دوباره", "", () => this.load())))); } }
  },
  general(s) {
    const v = s.server.version, l = s.server.latest;
    slot(this.up, [v, l], () => [h("h2", null, "نسخه"), h("p", null, "نسخه‌ی نصب‌شده: ", ltr(v || "—"), l ? [newer(l, v) ? "، نسخه‌ی جدید: " : "، آخرین نسخه: ", ltr(l)] : ""),
      !can("operator") ? null : h("div.actions", null, l && newer(l, v) && can("admin") ? button("آپدیت این سرور", "primary", (b) => act(b, () => api("POST", "update", {}), "آپدیت شروع شد؛ پنل حدود یک دقیقه‌ی دیگر دوباره باز می‌شود")) : null,
        button("بررسی نسخه‌ی جدید", "", (b) => act(b, () => api("POST", "update/check", {}), "بررسی شد"))), h("p.hint", null, "سرورهای مقابل را از صفحه‌ی «نودها» آپدیت کنید.")]);
    const sv = s.server;
    slot(this.srv, [sv.service, sv.hostname, sv.ssh_port, sv.panel_port, Math.round(sv.load * 10), Math.round(sv.disk), Math.round(sv.mem_used / sv.mem_total * 50)], () => [h("h2", null, "این سرور"),
      h("div.nums", null, metric("سرویس تانل", sv.service === "active" ? "فعال" : "متوقف"), metric("بار پردازنده", (sv.load || 0).toFixed(1)), metric("حافظه", sv.mem_total ? Math.round(100 * sv.mem_used / sv.mem_total) + "%" : "—"), metric("دیسک", sv.disk ? Math.round(sv.disk) + "%" : "—"), metric("پورت SSH", sv.ssh_port), metric("پورت پنل", sv.panel_port)),
      !can("operator") ? null : h("div.actions", null, button("ری‌استارت همه‌ی تانل‌ها", "", () => confirmBox("ری‌استارت تانل‌ها", "اتصال همه‌ی تانل‌ها چند ثانیه قطع می‌شود.", "ری‌استارت", () => api("POST", "service/restart", {}))))]);
  },

  // --- security of the signed-in account
  async security() {
    const me = S.me = await api("GET", "me"), list = can("owner") ? (await api("GET", "audit")).audit : null;
    const u = h("input", { dir: "ltr", value: me.user, autocomplete: "username", disabled: me.role !== "owner" }), cur = h("input", { type: "password", dir: "ltr", autocomplete: "current-password", required: true }), nw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", minlength: "10", required: true });
    return [h("div.cols", null, h("section.card", null, h("h2", null, "رمز ورود"), saveForm("تغییر رمز", async () => { await api("POST", "account", { user: u.value.trim(), current: cur.value, new: nw.value }); toast("رمز عوض شد؛ دوباره وارد شوید"); showLogin(); },
        field("نام کاربری", u), h("div.form-row", null, field("رمز فعلی", cur), field("رمز جدید (حداقل ۱۰ حرف)", nw)))), this.twoStep(me)),
      can("owner") ? this.cert(await api("GET", "cert")) : null,
      h("section.card", null, h("div.card-head", null, h("h2", null, me.role === "owner" ? "ورودهای فعال همه‌ی کاربران" : "ورودهای فعال"), me.sessions.length > 1 ? button("خروج از بقیه‌ی دستگاه‌های من", "", (b) => act(b, async () => { await api("DELETE", "me/sessions"); await this.load(); })) : null),
        h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["کاربر", "آی‌پی", "مرورگر", "آخرین فعالیت", ""].map((x) => h("th", null, x)))), h("tbody", null, me.sessions.map((x) => h("tr", null, h("td", null, ltr(x.user)), h("td", null, mono(x.ip)), h("td", null, ltr(browser(x.agent))), h("td", null, when(x.seen), x.remembered ? h("div.hint", null, "به خاطر سپرده شده") : null),
          h("td", null, x.current ? h("span.tag-ok", null, "همین دستگاه") : button("خروج", "small", (b) => act(b, async () => { await api("DELETE", "me/sessions/" + x.id); await this.load(); }))))))))),
      list ? h("section.card", null, h("h2", null, "گزارش کارها"), h("p.hint", null, "هر ورود و هر تغییری که از پنل یا API انجام شده است."), h("div.scroll.tall", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "کاربر", "آی‌پی", "کار", "نتیجه"].map((x) => h("th", null, x)))),
        h("tbody", null, list.map((x) => h("tr", null, h("td", null, when(x.t)), h("td", null, ltr(x.user)), h("td", null, mono(x.ip)), h("td", null, mono(x.action)), h("td", null, x.status < 400 ? h("span.tag-ok", null, "انجام شد") : h("span.tag-bad", null, x.status === 403 ? "رد شد" : "خطا ", x.status === 403 ? null : ltr(x.status))))))))) : null];
  },
  // The browser warning goes away with a certificate that browsers trust.
  cert(c) {
    const card = h("section.card"), run = c.job && c.job.state === "running", err = (c.job && c.job.error) || c.error, here = location.hostname;
    const name = h("input", { dir: "ltr", value: c.kind === "acme" && c.name !== c.ip ? c.name : "", placeholder: c.ip, autocomplete: "off" }), crt = h("textarea", { dir: "ltr", rows: "4", required: true, placeholder: "-----BEGIN CERTIFICATE-----" }), key = h("textarea", { dir: "ltr", rows: "4", required: true, placeholder: "-----BEGIN PRIVATE KEY-----" });
    const again = async (res) => { const n = this.cert(res || await api("GET", "cert")); card.replaceWith(n); };
    const url = "https://" + c.name + ":" + location.port + location.pathname;
    add(card, [h("div.card-head", null, h("h2", null, "گواهی پنل"), h("span.tag-" + (c.active ? "ok" : "warn"), null, c.active ? "معتبر" : "خودامضا")),
      h("p", null, c.active ? ["برای ", ltr(c.name), "، تا ", when(c.ends), c.kind === "acme" ? ". خودش تمدید می‌شود." : ". تمدید خودکار ندارد."] : "مرورگر به گواهی خودامضا هشدار «Your connection is not private» می‌دهد. با گواهی رایگان Let's Encrypt این هشدار برداشته می‌شود."),
      c.active ? null : h("p.hint", null, c.auto ? "پنل خودش برای گرفتن این گواهی تلاش می‌کند؛ با دکمه‌ی زیر همین حالا هم می‌شود." : "گرفتن خودکار خاموش است چون گواهی را حذف کرده‌اید. با گرفتن دوباره روشن می‌شود."),
      c.active && c.name !== here ? h("div.notice.ok", null, h("div", null, h("p", null, "پنل را از این به بعد با این آدرس باز کنید:"), cmdBox(url))) : c.active && !run ? h("p.hint", null, "اگر هشدار هنوز هست، صفحه را ببندید و دوباره باز کنید.") : null,
      err && !run ? h("div.notice.warn", null, h("div", null, h("h3", null, "گواهی گرفته نشد"), h("p", null, err), h("p.hint", null, "پنل مثل قبل کار می‌کند."))) : null,
      run ? h("div.pres", null, h("span.mark.run.spin"), h("span", null, c.job.step || "در حال شروع")) : saveForm(c.active ? "گرفتن دوباره" : "گرفتن گواهی", async () => { await api("POST", "cert/issue", { name: name.value.trim() }); await again(); },
        field("دامنه (اختیاری)", name, "خالی بماند، گواهی برای آی‌پی همین سرور گرفته می‌شود. دامنه باید به همین آی‌پی وصل باشد."),
        h("p.hint", null, "پورت ", ltr("80"), " یا ", ltr("443"), " این سرور باید چند ثانیه از اینترنت در دسترس و آزاد باشد. آدرس سرور در فهرست عمومی گواهی‌ها ثبت می‌شود؛ مسیر مخفی پنل نه.")),
      run ? null : h("details", null, h("summary", null, "گواهی خودم را دارم"), saveForm("نصب گواهی", async () => { await api("POST", "cert/custom", { cert: crt.value, key: key.value }); toast("گواهی نصب شد"); await again(); }, field("گواهی کامل (fullchain)", crt), field("کلید خصوصی", key)),
        c.active ? h("div.actions", null, button("برگشت به گواهی خودامضا", "", (b) => act(b, async () => { await api("POST", "cert/remove", {}); await again(); }))) : null)]);
    if (run) setTimeout(() => { if (this.root && card.isConnected) again().catch(() => {}); }, 1500);
    return card;
  },
  twoStep(me) {
    const card = h("section.card"), pw = h("input", { type: "password", dir: "ltr", autocomplete: "current-password", required: true });
    const first = () => { card.replaceChildren(); add(card, [h("div.card-head", null, h("h2", null, "ورود دومرحله‌ای"), h("span.tag-" + (me.totp ? "ok" : "warn"), null, me.totp ? "روشن" : "خاموش")),
      h("p", null, me.totp ? ["بعد از رمز، کد برنامه‌ی گوشی هم پرسیده می‌شود. کد بازیابی باقی‌مانده: ", fa.format(me.codes_left)] : "حتی اگر رمز لو برود، بدون گوشی شما نمی‌شود وارد شد. با Google Authenticator، Aegis و برنامه‌های مشابه کار می‌کند."),
      me.totp ? saveForm("خاموش کردن", async () => { await api("POST", "me/totp/stop", { current: pw.value }); toast("ورود دومرحله‌ای خاموش شد"); await this.load(); }, field("رمز فعلی", pw))
        : saveForm("روشن کردن", async () => second(await api("POST", "me/totp/start", { current: pw.value })), field("رمز فعلی", pw))]); };
    const second = (r) => {
      const code = h("input", { dir: "ltr", inputmode: "numeric", autocomplete: "one-time-code", maxlength: "6", required: true });
      card.replaceChildren(); add(card, [h("h2", null, "کد را با برنامه‌ی گوشی اسکن کنید"), h("div.qr-row", null, qrSvg(r.uri), h("div.stack", null, h("p", null, "اگر اسکن نشد، این کلید را دستی وارد کنید:"), cmdBox(r.secret))),
        saveForm("تأیید", async () => third((await api("POST", "me/totp/confirm", { code: code.value.trim() })).codes), field("کد ۶ رقمی برنامه", code))]); code.focus();
    };
    const third = (codes) => { card.replaceChildren(); add(card, [h("h2", null, "ورود دومرحله‌ای روشن شد"), h("p", null, "این کدهای بازیابی را همین حالا جای امن نگه دارید؛ دیگر نشان داده نمی‌شوند. اگر گوشی گم شد، هر کد یک بار به جای کد برنامه کار می‌کند."), cmdBox(codes.join("  ")), h("div.actions", null, button("نگه داشتم", "primary", () => this.load()))]); };
    first(); return card;
  },

  // --- people
  async users() {
    const list = (await api("GET", "users")).users, n = h("input", { dir: "ltr", required: true, autocomplete: "off" }), p = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", required: true, minlength: "10" }), r = roleSelect("viewer");
    const edit = (x) => { const role = roleSelect(x.role), pw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", placeholder: "بدون تغییر" }), t = h("input", { type: "checkbox" });
      openModal("ویرایش " + x.name, saveForm("ذخیره", async () => { await api("POST", "users/" + x.name, { role: role.value, password: pw.value, reset_totp: t.checked }); closeModal(); toast("ذخیره شد"); await this.load(); }, field("سطح دسترسی", role), field("رمز جدید", pw), x.totp ? h("label.check", null, t, h("span", null, "خاموش کردن ورود دومرحله‌ای (گوشی گم شده)")) : null, h("p.hint", null, "بعد از ذخیره، این کاربر باید دوباره وارد شود."))); };
    return [h("section.card", null, h("h2", null, "کاربران"), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["نام", "سطح دسترسی", "دومرحله‌ای", "آخرین ورود", ""].map((x) => h("th", null, x)))), h("tbody", null, list.map((x) => h("tr", null, h("td", null, ltr(x.name)), h("td", null, ROLE[x.role]), h("td", null, x.totp ? h("span.tag-ok", null, "روشن") : "خاموش"), h("td", null, x.last ? when(x.last) : "—"),
        h("td", null, x.role === "owner" ? null : h("div.actions", null, button("ویرایش", "small", () => edit(x)), button("حذف", "small.danger", () => confirmBox("حذف کاربر", "کاربر «" + x.name + "» و توکن‌هایی که ساخته حذف می‌شوند.", "حذف کاربر", async () => { await api("DELETE", "users/" + x.name); await this.load(); })))))))))),
      h("section.card", null, h("h2", null, "کاربر تازه"), h("p.hint", null, ROLE_HINT), saveForm("افزودن کاربر", async () => { await api("POST", "users", { name: n.value.trim(), password: p.value, role: r.value }); toast("کاربر ساخته شد"); await this.load(); }, h("div.form-row.three", null, field("نام کاربری", n), field("رمز (حداقل ۱۰ حرف)", p), field("سطح دسترسی", r))))];
  },

  // --- API tokens
  async api() {
    const list = (await api("GET", "tokens")).tokens, n = h("input", { required: true, maxlength: "40", placeholder: "مثلاً Grafana" }), r = roleSelect("viewer"), d = pick([[30, "۳۰ روز"], [90, "۹۰ روز"], [365, "یک سال"]], 90), base = location.origin + location.pathname + "api/v1/";
    return [h("section.card", null, h("h2", null, "توکن‌ها"), list.length ? h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["نام", "دسترسی", "اعتبار تا", "آخرین استفاده", ""].map((x) => h("th", null, x)))), h("tbody", null, list.map((x) => h("tr", null, h("td", null, x.name), h("td", null, ROLE[x.role]), h("td", null, x.expires < Date.now() / 1000 ? h("span.tag-bad", null, "تمام شده") : when(x.expires)), h("td", null, x.used ? when(x.used) : "—"),
        h("td", null, button("باطل کردن", "small", () => confirmBox("باطل کردن توکن", "برنامه‌ای که از «" + x.name + "» استفاده می‌کند دیگر به پنل دسترسی ندارد.", "باطل کردن", async () => { await api("DELETE", "tokens/" + x.id); await this.load(); })))))))) : h("p.hint", null, "هنوز توکنی ساخته نشده است."),
        saveForm("ساخت توکن", async () => { const x = await api("POST", "tokens", { name: n.value, role: r.value, days: +d.value }); await this.load(); openModal("توکن تازه", h("p", null, "همین حالا کپی کنید؛ دیگر نشان داده نمی‌شود."), cmdBox(x.token)); }, h("div.form-row.three", null, field("نام", n), field("دسترسی", r), field("اعتبار", d)))),
      h("section.card", null, h("h2", null, "استفاده"), h("p", null, "آدرس پایه:"), cmdBox(base), h("p", null, "نمونه، فهرست تانل‌های قطع:"), cmdBox(`curl -k -H "Authorization: Bearer TOKEN" "${base}tunnels?status=no-reply"`),
        h("p", null, "تنظیم Prometheus:"), cmdBox(["- job_name: sutaw", "  scheme: https", "  metrics_path: " + location.pathname + "api/v1/metrics", "  tls_config: {insecure_skip_verify: true}", "  authorization: {credentials: TOKEN}", '  static_configs: [{targets: ["' + location.host + '"]}]'].join("\n")), h("div.actions", null, h("a.btn", { href: "api/v1/openapi.json", target: "_blank" }, "مستندات OpenAPI")), h("p.hint", null, "گواهی پنل خودامضا است؛ گزینه‌ی -k بررسی آن را کنار می‌گذارد. هر توکن تا ۱۲۰ درخواست در دقیقه مجاز است."))];
  },

  // --- alerts
  async alerts() {
    const d = await api("GET", "alerts"), c = d.rules, n = (k, min, max) => h("input", { type: "number", dir: "ltr", min: String(min), max: String(max), value: String(c[k]) });
    const f = { cooldown: n("cooldown", 0, 1440), remind: n("remind", 0, 1440), cpu: n("cpu", 0, 100), memory: n("memory", 0, 100), loss: n("loss", 0, 100), latency: n("latency", 0, 10000) }, hours = Array.from({ length: 24 }, (x, i) => [i, fa.format(i) + ":۰۰"]);
    const quiet = h("input", { type: "checkbox", checked: c.quiet }), from = pick(hours, c.quiet_from), to = pick(hours, c.quiet_to), kinds = d.kinds.map((k) => [k, h("input", { type: "checkbox", checked: !c.muted.includes(k.id) })]);
    const tg = h("section.card"); add(tg, [this.telegram(S.state.telegram)]); if (d.telegram_problem) tg.append(h("p.tag-bad", null, "آخرین ارسال ناموفق بود: " + d.telegram_problem.error)); this.tg = tg;
    return [h("section.card", null, h("div.card-head", null, h("h2", null, "کانال‌ها"), h("div.actions", null, Object.entries(CHANNEL).map(([k, x]) => button("+ " + x.name, "small", () => this.channel(k, null))))),
        d.channels.length ? h("div.rows", null, d.channels.map((x) => h("div.chan", null, h("div.grow", null, h("b", null, x.name), h("div.hint", null, CHANNEL[x.type].name, "، ", LEVEL[x.level], x.enabled ? "" : "، خاموش"), x.problem ? h("div.tag-bad", null, "آخرین ارسال ناموفق بود: " + x.problem.error) : null),
          h("div.actions", null, button("پیام آزمایشی", "small", (b) => act(b, () => api("POST", "alerts/channels/" + x.id + "/test", {}), "فرستاده شد")), button("ویرایش", "small", () => this.channel(x.type, x)), button("حذف", "small.danger", () => confirmBox("حذف کانال", "دیگر به «" + x.name + "» هشداری فرستاده نمی‌شود.", "حذف کانال", async () => { await api("DELETE", "alerts/channels/" + x.id); await this.load(); })))))) : h("p.hint", null, "به جز تلگرام، کانالی ساخته نشده است.")),
      h("div.cols", null, h("section.card", null, h("h2", null, "قواعد"), saveForm("ذخیره", async () => { await api("POST", "alerts", Object.assign({ quiet: quiet.checked, quiet_from: +from.value, quiet_to: +to.value, muted: kinds.filter((x) => !x[1].checked).map((x) => x[0].id) }, Object.fromEntries(Object.entries(f).map(([k, e]) => [k, +e.value])))); toast("ذخیره شد"); },
          h("div.form-row", null, field("فاصله‌ی هشدار تکراری (دقیقه)", f.cooldown), field("یادآوری قطعی هر چند دقیقه", f.remind, "صفر یعنی بدون یادآوری")), h("div.form-row", null, field("پردازنده بیشتر از (٪)", f.cpu), field("حافظه بیشتر از (٪)", f.memory)), h("div.form-row", null, field("گم شدن بسته بیشتر از (٪)", f.loss), field("تاخیر بیشتر از (ms)", f.latency, "صفر یعنی خاموش")),
          h("label.check", null, quiet, h("span", null, h("b", null, "ساعت سکوت"), h("div.hint", null, "فقط قطعی‌ها فرستاده می‌شوند؛ بقیه بعد از پایان سکوت می‌رسند. به ساعت سرور."))), h("div.form-row", null, field("از", from), field("تا", to)),
          h("div.field", null, h("span", null, "کدام خبرها فرستاده شود"), h("div.checks", null, kinds.map(([k, e]) => h("label.check", null, e, h("span", null, k.name))))))), tg)];
  },
  channel(type, old) {
    const spec = CHANNEL[type], cfg = old ? old.config : {}, name = h("input", { maxlength: "40", value: old ? old.name : spec.name }), level = pick(Object.entries(LEVEL), old ? old.level : "info"), on = h("input", { type: "checkbox", checked: old ? old.enabled : true });
    const inputs = spec.fields.map(([k, label, hint, opts]) => { const saved = old && old.saved.includes(k); return [k, label, opts ? pick(opts, cfg[k] || opts[0][0]) : h("input", { dir: "ltr", type: k === "password" ? "password" : "text", autocomplete: "off", value: cfg[k] || "", placeholder: saved ? "ذخیره شده؛ برای تغییر وارد کنید" : hint || "" })]; });
    openModal((old ? "ویرایش " : "افزودن ") + spec.name, saveForm("ذخیره", async () => { await api("POST", "alerts/channels" + (old ? "/" + old.id : ""), { type, name: name.value, level: level.value, enabled: on.checked, config: Object.fromEntries(inputs.map(([k, , e]) => [k, e.value])) }); closeModal(); toast("ذخیره شد"); await this.load(); },
      field("نام", name), inputs.map(([, label, e]) => field(label, e)), field("کدام هشدارها", level), h("label.check", null, on, h("span", null, "روشن"))));
  },

  // --- backups
  async backups() {
    const d = await api("GET", "backups"), auto = h("input", { type: "checkbox", checked: d.auto }), hour = pick(Array.from({ length: 24 }, (x, i) => [i, fa.format(i) + ":۰۰"]), d.hour), keep = h("input", { type: "number", dir: "ltr", min: "1", max: "365", value: String(d.keep) }), pw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", placeholder: d.encrypted ? "ذخیره شده؛ برای تغییر وارد کنید" : "بدون رمز" }), clear = h("input", { type: "checkbox" });
    const s3on = h("input", { type: "checkbox", checked: d.s3.enabled }), s3 = [["endpoint", "آدرس سرویس", "https://s3.example.com"], ["bucket", "باکت", ""], ["region", "منطقه", "us-east-1"], ["prefix", "پوشه", "sutaw/"], ["key", "Access key", ""], ["secret", "Secret key", d.s3.has_secret ? "ذخیره شده" : ""]].map(([k, l, p]) => [k, l, h("input", { dir: "ltr", autocomplete: "off", type: k === "secret" ? "password" : "text", value: d.s3[k] || "", placeholder: p })]);
    const file = h("input", { type: "file", accept: ".json,application/json", class: "hidden", onchange: async () => { const f = file.files[0]; file.value = ""; if (!f) return; let x; try { x = JSON.parse(await f.text()); } catch (e) { return toast("این فایل پشتیبان نیست", "err"); } this.restore({ file: x }, x.encrypted); } });
    const KIND = { auto: "خودکار", manual: "دستی", "before-restore": "قبل از بازیابی" };
    return [h("section.card", null, h("div.card-head", null, h("h2", null, "پشتیبان‌های این سرور"), h("div.actions", null, button("پشتیبان‌گیری", "primary", (b) => act(b, async () => { const r = await api("POST", "backups", {}); await this.load(); if (r.error) throw new Error("فایل روی سرور ذخیره شد، ولی ارسال به بیرون نشد: " + r.error); }, "پشتیبان ساخته شد")), button("بازیابی از فایل", "", () => file.click()), file)),
        d.last && d.last.error ? h("div.notice.warn", null, h("div", null, h("h3", null, "آخرین پشتیبان کامل نشد"), h("p", null, d.last.error))) : null,
        d.files.length ? h("div.scroll.tall", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "نوع", "اندازه", "رمزدار", ""].map((x) => h("th", null, x)))), h("tbody", null, d.files.map((x) => h("tr", null, h("td", null, when(x.time)), h("td", null, KIND[x.kind]), h("td.n", null, ltr(bytes(x.size))), h("td", null, x.encrypted ? "بله" : "خیر"), h("td", null, h("div.actions", null, button("بازیابی", "small", () => this.restore({ name: x.name }, false)), h("a.btn.small", { href: "api/backups/" + x.name, download: x.name }, "دانلود"),
          button("حذف", "small.danger", () => confirmBox("حذف پشتیبان", "این فایل از روی سرور پاک می‌شود.", "حذف فایل", async () => { await api("DELETE", "backups/" + x.name); await this.load(); }))))))))) : h("p.hint", null, "هنوز پشتیبانی نیست."),
        h("p.hint", null, "تانل‌ها، پورت‌ها، کلیدهای تانل و تنظیمات هشدار داخل فایل است. کاربران، رمزها و توکن‌های پنل داخلش نیست.")),
      h("section.card", null, h("h2", null, "برنامه و رمز"), saveForm("ذخیره", async () => { await api("POST", "backups/config", { auto: auto.checked, hour: +hour.value, keep: +keep.value, passphrase: pw.value, clear_passphrase: clear.checked, s3: Object.assign({ enabled: s3on.checked }, Object.fromEntries(s3.map(([k, , e]) => [k, e.value]))) }); toast("ذخیره شد"); await this.load(); },
        h("label.check", null, auto, h("span", null, h("b", null, "هر روز خودکار پشتیبان بگیر"))), h("div.form-row.three", null, field("ساعت (به وقت سرور)", hour), field("تعداد نگه‌داری", keep), field("رمز فایل‌ها (حداقل ۱۲ حرف)", pw)), d.encrypted ? h("label.check", null, clear, h("span", null, "رمز را بردار و فایل‌های بعدی را بدون رمز ذخیره کن")) : null, h("p.hint", null, "رمز را جای دیگری هم نگه دارید. اگر این سرور از دست برود، فایل رمزدار بدون آن باز نمی‌شود."),
        h("label.check", null, s3on, h("span", null, h("b", null, "یک نسخه به فضای S3 هم بفرست"), h("div.hint", null, "با هر سرویس سازگار با S3 کار می‌کند. رمز فایل‌ها باید روشن باشد."))), h("div.form-row.three", null, s3.map(([, l, e]) => field(l, e)))))];
  },
  restore(src, locked) {
    const show = async (pass) => {
      const body = Object.assign({ passphrase: pass }, src), d = await api("POST", "backups/preview", body), N = { add: ["اضافه می‌شود", "ok"], remove: ["حذف می‌شود", "bad"], edit: ["تغییر می‌کند", "warn"], same: ["بدون تغییر", "none"] };
      openModal("پیش‌نمایش بازیابی", h("p", null, "پشتیبان ", when(d.created), "، نسخه‌ی ", ltr(d.version)), d.warnings.map((w) => h("div.notice.warn", null, h("div", null, h("p", null, w)))), h("div.scroll.tall", null, h("table", null, h("tbody", null, d.tunnels.map((t) => h("tr", null, h("td", null, h("b", null, t.name || "#" + t.id), h("div.hint", null, mono(t.peer))), h("td", null, h("span.tag-" + N[t.change][1], null, N[t.change][0]),
        t.fields.map((f) => h("div.hint", null, ltr(f.key + (f.from || f.to ? ": " + (f.from || "∅") + " → " + (f.to || "∅") : "")))))))))), h("p.hint", null, "قبل از بازیابی، از وضعیت فعلی یک پشتیبان گرفته می‌شود. تانل‌ها چند ثانیه قطع می‌شوند."),
        h("div.actions", null, button("بازیابی", "primary", async (b) => { if (await act(b, async () => { await api("POST", "restore", body); return true; }, "بازیابی شد")) { closeModal(); this.load(); } }), button("انصراف", "", closeModal)));
    };
    if (!locked) return show("").catch((e) => { if (/رمز/.test(e.message)) this.restore(src, true); else toast(e.message, "err"); });
    const pw = h("input", { type: "password", dir: "ltr", autocomplete: "off", required: true }); openModal("رمز فایل پشتیبان", saveForm("ادامه", () => show(pw.value), field("رمز", pw)));
  },
  telegram(c) {
    const on = h("input", { type: "checkbox", checked: c.enabled }), token = h("input", { dir: "ltr", autocomplete: "off", placeholder: c.has_token ? "ذخیره شده؛ برای تغییر وارد کنید" : "123456:ABC..." });
    const chat = h("input", { dir: "ltr", value: c.chat, placeholder: "123456789" }), label = h("input", { maxlength: "40", value: c.label, placeholder: S.state.server.hostname || "" });
    const save = h("button.btn.primary", { type: "submit" }, "ذخیره");
    return [h("h2", null, "هشدار تلگرام"), h("form.form", { onsubmit: (e) => { e.preventDefault(); save.focus(); act(save, async () => { await api("POST", "telegram", { enabled: on.checked, token: token.value, chat: chat.value, label: label.value }); save.blur(); this.tg._sig = null; }, "ذخیره شد"); } },
      h("label.check", null, on, h("span", null, h("b", null, "قطع و وصل شدن تانل‌ها را خبر بده"), h("div.hint", null, "علت قطعی، تغییر پروتکل، سقف ترافیک و خاموش شدن سرویس‌ها هم ارسال می‌شود."))),
      h("label.field", null, h("span", null, "توکن ربات"), token), h("div.form-row", null, h("label.field", null, h("span", null, "شناسه‌ی چت"), chat), h("label.field", null, h("span", null, "نام سرور در پیام"), label)),
      h("p.hint", null, "ربات را از ", ltr("@BotFather"), " بسازید، یک پیام به آن بدهید و شناسه‌ی خودتان را از ", ltr("@userinfobot"), " بگیرید.", isIran() ? " اگر تلگرام از ایران بسته باشد، پیام از سرور خارجِ وصل به پنل فرستاده می‌شود." : ""),
      h("div.actions", null, save, c.has_token && c.chat ? button("ارسال پیام آزمایشی", "", (b) => act(b, () => api("POST", "telegram/test", {}), "پیام ارسال شد")) : null))];
  },
};
const LEVEL = { info: "همه‌ی خبرها", warning: "هشدارها و قطعی‌ها", critical: "فقط قطعی‌ها" };
const CHANNEL = {
  email: { name: "ایمیل", fields: [["host", "سرور SMTP", "smtp.example.com"], ["port", "پورت", "465"], ["security", "امنیت اتصال", "", [["ssl", "SSL/TLS"], ["starttls", "STARTTLS"], ["none", "بدون رمزنگاری"]]], ["user", "نام کاربری", ""], ["password", "رمز", ""], ["from", "فرستنده", "panel@example.com"], ["to", "گیرنده‌ها، با کاما", "me@example.com"]] },
  discord: { name: "دیسکورد", fields: [["url", "آدرس وب‌هوک", "https://discord.com/api/webhooks/..."]] },
  ntfy: { name: "ntfy", fields: [["url", "آدرس موضوع", "https://ntfy.sh/my-topic"], ["token", "توکن (اختیاری)", ""]] },
  webhook: { name: "وب‌هوک", fields: [["url", "آدرس", "https://example.com/hook"], ["secret", "کلید امضا (اختیاری)", ""]] }
};
const browser = (a) => { const b = /Edg\//.test(a) ? "Edge" : /Firefox\//.test(a) ? "Firefox" : /Chrome\//.test(a) ? "Chrome" : /Safari\//.test(a) ? "Safari" : a.slice(0, 24) || "?", o = /Android/.test(a) ? "Android" : /iPhone|iPad/.test(a) ? "iOS" : /Windows/.test(a) ? "Windows" : /Mac OS/.test(a) ? "macOS" : /Linux/.test(a) ? "Linux" : ""; return b + (o ? " · " + o : ""); };

// ---------------- network tools: run from this server or from the other end of a tunnel
const TOOLS = { ping: ["Ping", "تأخیر، نوسان و گم شدن بسته (ده بسته)"], tcp: ["پورت TCP", "آیا یک پورت باز است و چقدر طول می‌کشد"], dns: ["DNS", "آدرس‌های یک نام دامنه"], trace: ["مسیریابی", "مسیریاب‌های بین راه (Traceroute)"], mtu: ["MTU", "بزرگ‌ترین بسته‌ای که سالم می‌رسد"] };
const Tools = {
  title: "ابزار شبکه",
  build(root) {
    this.tool = h("select", null, Object.entries(TOOLS).map(([v, t]) => h("option", { value: v }, t[0])));
    this.where = h("select", null, h("option", { value: "" }, "این سرور (پنل)"));
    this.host = h("input", { type: "text", dir: "ltr", placeholder: "45.0.2.2 یا example.com", autocomplete: "off", spellcheck: "false" });
    this.port = h("input", { type: "number", dir: "ltr", min: "1", max: "65535", value: "443" });
    const about = h("small.hint"), portField = h("label.field", null, h("span", null, "پورت"), this.port);
    const sync = () => { about.textContent = TOOLS[this.tool.value][1]; portField.classList.toggle("hidden", this.tool.value !== "tcp"); };
    this.tool.addEventListener("change", sync);
    this.hosts = h("div.chips"); this.out = h("section.card.hidden", { "aria-live": "polite" });
    const go = button("اجرا", "primary", (b) => this.run(b));
    this.host.addEventListener("keydown", (e) => { if (e.key === "Enter") go.click(); });
    if (!can("operator")) go.disabled = true;
    add(root, [pageHead("ابزار شبکه"), h("section.card", null, h("div.form", null,
      h("div.form-row.three", null, h("label.field", null, h("span", null, "ابزار"), this.tool, about), h("label.field", null, h("span", null, "از کجا"), this.where), portField),
      h("label.field", null, h("span", null, "مقصد"), this.host), this.hosts, h("div.actions", null, go))), this.out]);
    sync();
  },
  update(s) {
    const linked = s.tunnels.filter((t) => t.link && t.link.up && !t.node_of_other);
    slot(this.where, linked.map((t) => [t.id, t.name]), () => [h("option", { value: "" }, "این سرور (پنل)"), linked.map((t) => h("option", { value: String(t.id) }, "سرور مقابلِ " + t.name))]);
    const hosts = [...new Set(s.tunnels.flatMap((t) => [t.peer, t.peer_tun]).filter(Boolean))];
    slot(this.hosts, hosts, () => hosts.map((x) => h("button.chip", { type: "button", onclick: () => { this.host.value = x; } }, ltr(x))));
  },
  destroy() { this.out = null; },
  async run(b) {
    const tool = this.tool.value, host = this.host.value.trim(), where = this.where.value;
    if (!host) return toast("مقصد را وارد کنید", "err");
    this.out.classList.remove("hidden");
    this.out.replaceChildren(h("p.hint", null, "در حال اجرا… (حداکثر حدود نیم دقیقه)"));
    b.disabled = true;
    try {
      const r = await api("POST", "nettool", { tool, host, port: tool === "tcp" ? +this.port.value : 0, tunnel: where ? +where : 0 });
      if (this.out) this.out.replaceChildren(h("h2", null, TOOLS[tool][0] + " ", mono(host)), h("p", null, h("span.state." + (r.passed ? "online" : "down"), null, r.summary)), h("pre.output", { dir: "ltr" }, r.lines.join("\n")));
    } catch (e) { if (this.out) this.out.replaceChildren(h("p.form-err", null, e.message)); }
    b.disabled = false;
  }
};

// ---------------- the programs the tunnel types run on
const CORES = {
  kernel: ["کرنل لینوکس", "GPL-2.0", "https://kernel.org", "پروتکل‌های کرنل"], wireguard: ["WireGuard tools", "GPL-2.0", "https://git.zx2c4.com/wireguard-tools", "WireGuard و انواع wg"],
  openvpn: ["OpenVPN", "GPL-2.0", "https://github.com/OpenVPN/openvpn", "OpenVPN"], iodine: ["iodine", "ISC", "https://github.com/yarrick/iodine", "DNS"],
  gost: ["GOST", "MIT", "https://github.com/go-gost/gost", "WireGuard داخل TLS، وب‌سوکت و بقیه"], backhaul: ["Backhaul", "AGPL-3.0", "https://github.com/Musixal/Backhaul", "Backhaul (هفت ترنسپورت)"],
  backpack: ["BackPack (Amin Mohammadi)", "AGPL-3.0", "https://github.com/AminMGMT/BackPack", "BackPack (چهار ترنسپورت رمزنگاری‌شده)"],
  xray: ["Xray", "MPL-2.0", "https://github.com/XTLS/Xray-core", "REALITY"], udp2raw: ["udp2raw", "MIT", "https://github.com/wangyu-/udp2raw", "WireGuard + FakeTCP"],
  frp: ["FRP", "Apache-2.0", "https://github.com/fatedier/frp", "WireGuard + FRP"], rathole: ["rathole", "Apache-2.0", "https://github.com/rapiz1/rathole", "WireGuard + Rathole"],
  hysteria: ["Hysteria", "MIT", "https://github.com/apernet/hysteria", "WireGuard + Hysteria 2"]
};
const INTEGRITY = { verified: ["ok", "SHA-256 تأیید شد"], mismatch: ["bad", "SHA-256 نمی‌خواند"], package: ["", "از مخزن سیستم‌عامل"], kernel: ["", "بخشی از سیستم‌عامل"], none: ["", "—"] };

const Cores = {
  title: "هسته‌ها",
  build(root) {
    this.list = h("section.card", null, h("p.hint", null, "در حال بررسی هسته‌ها…"));
    add(root, [pageHead("هسته‌ها", button("بررسی دوباره", "", (b) => act(b, () => this.load(), "بررسی شد"))), this.list,
      h("p.hint", null, "این فهرست مربوط به همین سرور است. نسخه‌ی GOST، Backhaul، BackPack، Xray، udp2raw، FRP، rathole و Hysteria ثابت است و فقط فایلی با همان SHA-256 پذیرفته می‌شود. نصب بدون اینترنت گیت‌هاب: فایل را روی سرور کپی کنید و ", mono("mdtun core-install backhaul FILE"), " را بزنید."),
      h("p.hint", null, "Backhaul Premium (UTCPMUX، UWSMUX، TCPTUN، FAKETCPTUN) سورس عمومی ندارد و پشتیبانی نمی‌شود.")]);
    this.load().catch((e) => { if (this.list) this.list.replaceChildren(h("p.hint", null, "فهرست هسته‌ها خوانده نشد: " + e.message)); });
  },
  update() {},
  destroy() { this.list = null; },
  async load() {
    const d = await api("GET", "cores"); if (!this.list) return;
    const run = (b, action, core, done) => act(b, async () => { await api("POST", "cores", { action, core }); await this.load(); }, done);
    const titles = ["هسته", "نسخه", "یکپارچگی", "مجوز و سورس", "تانل‌ها", "حافظه", ""];
    const cell = (i, kind, ...kids) => h("td" + kind, { "data-label": titles[i] }, h("span", null, kids));
    this.list.replaceChildren(h("div.scroll", null, h("table.cards", null, h("thead", null, h("tr", null, titles.map((x) => h("th", null, x)))),
      h("tbody", null, d.cores.map((c) => {
        const [name, license, src, use] = CORES[c.id], [cls, text] = INTEGRITY[c.integrity === "-" ? "none" : c.integrity] || INTEGRITY.none;
        const own = ["gost", "backhaul", "backpack", "xray", "udp2raw", "frp", "rathole", "hysteria"].includes(c.id);
        const btn = !can("admin") || c.id === "kernel" ? null : !c.installed || c.integrity === "mismatch" ? button("نصب", "small", (b) => run(b, "install", c.id, "نصب شد"))
          : own && !c.tunnels.length ? button("حذف", "small", () => confirmBox("حذف " + name, "فایل این هسته از این سرور پاک می‌شود؛ هر وقت لازم باشد دوباره نصب می‌شود.", "حذف", async () => { await api("POST", "cores", { action: "remove", core: c.id }); await this.load(); })) : null;
        return h("tr", null, h("td", null, h("b", null, ltr(name)), h("div.hint", null, use)),
          cell(1, ".n", c.installed ? ltr(c.version || "—") : h("span.hint", null, "نصب نیست")),
          cell(2, "", h("span" + (cls ? ".tag-" + cls : ""), null, text)),
          cell(3, "", ltr(license), " ", h("a", { href: src, target: "_blank", rel: "noreferrer noopener" }, "سورس")),
          cell(4, ".n", c.tunnels.length ? c.tunnels.map((id) => h("a", { href: "#/t/" + id }, "#" + id, " ")) : "—"),
          cell(5, ".n", c.rss ? ltr(bytes(c.rss)) : "—"),
          h("td.act", null, btn));
      })))));
  }
};

// ---------------- shell, routing, polling
const VIEWS = { home: Home, tunnels: Tunnels, tunnel: Tunnel, nodes: Nodes, topology: Topology, bench: Bench, incidents: Incidents, events: Events, usage: Usage, tools: Tools, cores: Cores, settings: Settings };
const MENU = [["نمای کلی", ["home", "topology"]], ["شبکه", ["tunnels", "nodes"]], ["تحلیل", ["incidents", "events", "bench", "tools", "usage"]], ["سیستم", ["cores", "settings"]]];
const link = (v) => h("a", { href: "#/" + (v === "home" ? "" : v), "data-v": v, title: VIEWS[v].title }, icon(v), h("span", null, VIEWS[v].title));
add($("nav"), MENU.map(([g, vs]) => [h("h4", null, g), vs.map(link)]));
add($("tabs"), [["home", "tunnels", "topology", "events"].map(link), h("button", { type: "button", id: "more-btn", onclick: () => openModal("بیشتر", h("nav.more", null, ["incidents", "nodes", "bench", "tools", "usage", "cores", "settings"].map((v) => { const a = link(v); a.addEventListener("click", closeModal); return a; }), h("button", { type: "button", onclick: logout }, icon("out"), h("span", null, "خروج")))) }, icon("more"), h("span", null, "بیشتر"))]);

function crumb(parts) {
  slot($("crumbs"), parts, () => parts.map(([t, href], i) => [i ? h("i", { "aria-hidden": "true" }, "/") : null, href ? h("a", { href }, t) : h("b", null, t)]));
}
function navigate() {
  const m = /^#\/(?:t\/(\d+)(?:\/(\w+))?|(\w+)(?:\/(\w+))?)?/.exec(location.hash) || [];
  const name = m[1] ? "tunnel" : m[3] !== "tunnel" && VIEWS[m[3]] ? m[3] : "home", keep = S.view === "tunnel" && name === "tunnel";
  if (S.view && VIEWS[S.view].destroy) VIEWS[S.view].destroy();
  $("tip").classList.add("hidden");
  S.view = name;
  const root = $("view");
  root.replaceChildren(); root.className = "v-" + name;
  VIEWS[name].build(root, m[1] ? +m[1] : +m[4] || undefined, m[2] || m[4] || "");
  crumb([[VIEWS[name].title]]);
  const cur = name === "tunnel" ? "tunnels" : name;
  document.querySelectorAll("#nav a,#tabs a").forEach((a) => { if (a.dataset.v === cur) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current"); });
  $("more-btn").classList.toggle("on", ["incidents", "nodes", "bench", "tools", "usage", "cores", "settings"].includes(cur));
  if (!keep) scrollTo(0, 0);
  if (S.state) VIEWS[name].update(S.state);
}
function renderSide(s) {
  const v = s.server;
  slot($("side-server"), [v.public_ip, v.role, v.version, v.service, v.latest], () => [h("span.state." + (v.service === "active" ? "online" : "down"), null, v.service === "active" ? "سرویس فعال" : "سرویس متوقف"), mono(v.public_ip), h("span.hint", null, "نسخه ", ltr(v.version || "—"), v.latest && newer(v.latest, v.version) ? h("a", { href: "#/settings" }, " آپدیت هست") : null), h("span.hint", null, "ساخته‌ی MDJE")]);
  const bad = s.tunnels.filter(isDown).length;
  document.title = (bad ? "(" + bad + " قطع) " : "") + "SUTAW Tunnel";
}
function renderBell() {
  const n = (S.events || []).filter((e) => e.id > S.seen && e.level !== "info").length;
  $("bell-n").textContent = n > 9 ? "9+" : n; $("bell-n").classList.toggle("hidden", !n);
}
$("bell-btn").addEventListener("click", () => {
  const ev = (S.events || []).slice(0, 25);
  openModal("اعلان‌ها", ev.length ? eventList(ev) : h("div.empty", null, "اعلانی نیست."), h("div.actions", null, h("a.btn", { href: "#/events", onclick: closeModal }, "همه‌ی رویدادها")));
  if (ev.length) { S.seen = ev[0].id; pref("seen", String(S.seen)); } renderBell();
});

// ---------------- search and commands
function palette() {
  if (!S.state) return;
  const ts = S.state.tunnels, go = (x) => () => { location.hash = x; };
  const items = [...Object.keys(VIEWS).filter((v) => v !== "tunnel").map((v) => [VIEWS[v].title, "صفحه", go("#/" + (v === "home" ? "" : v))]), ...ts.flatMap((t) => [[tname(t), P(t.type).name + " · " + t.peer, go("#/t/" + t.id)], ["تست کامل " + tname(t), "فرمان", () => { Tunnel.autotest = true; location.hash = "#/t/" + t.id + "/diag"; }], ["تست پروتکل‌ها روی " + tname(t), "فرمان", go("#/bench/" + t.id)]]),
    ...(can("admin") ? [["افزودن سرور", "فرمان", addModal]] : []), ["تغییر حالت روشن و تاریک", "فرمان", toggleTheme], [LANG === "fa" ? "English" : "فارسی", "فرمان", () => setLang(LANG === "fa" ? "en" : "fa")], ["خروج", "فرمان", logout]];
  let at = 0, shown = [];
  const list = h("div.pal", { role: "listbox" }), q = h("input", { type: "search", placeholder: "نام تانل، آی‌پی، صفحه یا فرمان", "aria-label": "جستجو", oninput: () => { at = 0; draw(); }, onkeydown: (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); at = (at + (e.key === "ArrowDown" ? 1 : -1) + shown.length) % (shown.length || 1); draw(); }
    if (e.key === "Enter" && shown[at]) { e.preventDefault(); closeModal(); shown[at][2](); } } });
  const draw = () => {
    const v = q.value.trim().toLowerCase(); shown = items.filter((i) => !v || (i[0] + " " + i[1]).toLowerCase().includes(v)).slice(0, 9);
    list.replaceChildren(...shown.map((i, n) => h("button", { type: "button", role: "option", "aria-selected": String(n === at), onclick: () => { closeModal(); i[2](); } }, h("span", null, i[0]), h("small", null, i[1]))));
    if (!shown.length) list.append(h("div.empty", null, "چیزی پیدا نشد."));
  };
  openModal("جستجو و فرمان", q, list); draw(); q.focus();
}
$("find-btn").addEventListener("click", palette);
// Installable on a phone. Browsers allow it only with a trusted certificate; with the self-signed one this does nothing.
if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js").catch(() => {});
document.querySelectorAll("[data-lang]").forEach((b) => { b.textContent = LANG === "fa" ? "English" : "فارسی"; if (b.classList.contains("lang")) b.textContent = LANG === "fa" ? "EN" : "فا"; b.setAttribute("lang", LANG === "fa" ? "en" : "fa"); b.addEventListener("click", () => setLang(LANG === "fa" ? "en" : "fa")); });
document.addEventListener("keydown", (e) => { if ((e.ctrlKey || e.metaKey) && e.code === "KeyK") { e.preventDefault(); palette(); } });

// ---------------- data
let lost = 0, evAt = 0;
async function refresh() {
  try {
    const s = await api("GET", "state");
    lost = 0; $("stale").classList.add("hidden");
    // After an update the page itself is old.
    if (S.state && S.state.server.version && s.server.version && s.server.version !== S.state.server.version) return location.reload();
    S.state = s;
    if (Date.now() > evAt) { evAt = Date.now() + 6000; try { S.events = (await api("GET", "events")).events; } catch (e) { evAt = 0; } if (!S.seen && S.events && S.events[0] && pref("seen") == null) { S.seen = S.events[0].id; pref("seen", String(S.seen)); } renderBell(); }
    renderSide(s);
    VIEWS[S.view].update(s);
  } catch (e) {
    if (e.net) { lost = lost || Date.now(); $("stale").textContent = "ارتباط با پنل قطع است؛ اطلاعات این صفحه مال " + (S.state ? when(S.state.now) : "قبل") + " است."; $("stale").classList.remove("hidden"); }
    else if (!e.auth) console.error(e);
  }
}
function loop() { clearTimeout(S.timer); S.timer = setTimeout(async () => { if (!document.hidden) await refresh(); if (S.timer) loop(); }, 3000); }
function showLogin() {
  clearTimeout(S.timer); S.timer = null; S.state = null;
  $("modal").classList.add("hidden"); $("app").classList.add("hidden"); $("login").classList.remove("hidden"); $("lp").focus();
}
async function showApp() {
  $("login").classList.add("hidden"); $("app").classList.remove("hidden");
  try { S.me = await api("GET", "me"); } catch (e) { if (e.auth) return; }
  try { S.proto = Object.fromEntries((await api("GET", "protocols")).protocols.map((p) => [p.id, p])); } catch (e) { if (e.auth) return; }
  navigate(); await refresh(); loop();
}
function logout() { api("POST", "logout", {}).catch(() => {}).then(showLogin); }
function toggleTheme() {
  const root = document.documentElement;
  root.dataset.theme = root.dataset.theme === "light" ? "dark" : "light"; pref("theme", root.dataset.theme);
}
$("login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const ask = (on) => { $("lc-box").classList.toggle("hidden", !on); $("lc").required = on; if (!on) $("lc").value = ""; };
  $("login-err").textContent = ""; $("login-btn").disabled = true;
  try {
    const r = await fetch("api/login", { method: "POST", headers: { "Content-Type": "application/json" }, credentials: "same-origin", body: JSON.stringify({ user: $("lu").value, password: $("lp").value, code: $("lc").value.trim(), remember: $("lr").checked }) });
    const why = r.ok ? "" : (await r.json().catch(() => ({}))).error;
    if (why === "otp") { ask(true); $("lc").focus(); $("login-btn").disabled = false; return; }
    if (why === "otp wrong") { $("lc").value = ""; $("lc").focus(); throw new Error("کد دومرحله‌ای درست نیست یا قبلاً استفاده شده است."); }
    if (!r.ok) throw new Error(r.status === 429 ? "تلاش زیاد بود؛ ۵ دقیقه صبر کنید." : "نام کاربری یا رمز عبور درست نیست.");
    // Ask the browser to keep the password too. Only some browsers can, and none on a certificate they do not trust.
    if ($("lr").checked && window.PasswordCredential) navigator.credentials.store(new PasswordCredential({ id: $("lu").value, password: $("lp").value })).catch(() => {});
    pref("remember", $("lr").checked ? "" : "no");
    $("lp").value = ""; if ($("lp").type === "text") $("lp-show").click(); ask(false); await showApp();
  } catch (x) { $("login-err").textContent = x instanceof TypeError ? "ارتباط با پنل برقرار نشد." : x.message; }
  $("login-btn").disabled = false;
});
$("logout-btn").addEventListener("click", logout);
$("lp-show").addEventListener("click", (e) => { const on = $("lp").type === "password"; $("lp").type = on ? "text" : "password"; e.currentTarget.textContent = on ? "پنهان" : "نمایش"; e.currentTarget.setAttribute("aria-pressed", String(on)); });
$("theme-btn").addEventListener("click", toggleTheme);
$("side-btn").addEventListener("click", () => { const on = $("app").classList.toggle("slim"); pref("slim", on ? "1" : ""); });
document.documentElement.dataset.theme = pref("theme") === "light" ? "light" : "dark";
if (pref("slim")) $("app").classList.add("slim");
S.seen = +(pref("seen") || 0);
$("lr").checked = pref("remember") !== "no";
addEventListener("hashchange", () => { if (S.state || S.timer) navigate(); });
document.addEventListener("visibilitychange", () => { if (!document.hidden && S.timer) refresh(); });
fetch("api/session", { credentials: "same-origin" }).then((r) => r.json()).then((j) => j.ok ? showApp() : showLogin()).catch(showLogin);
})();
""".encode()),
    "manifest.webmanifest": ("application/manifest+json", r"""{
  "name": "SUTAW Tunnel",
  "short_name": "SUTAW",
  "start_url": "./",
  "scope": "./",
  "display": "standalone",
  "background_color": "#090e17",
  "theme_color": "#090e17",
  "icons": [
    { "src": "icon-192.png", "sizes": "192x192", "type": "image/png" },
    { "src": "icon-512.png", "sizes": "512x512", "type": "image/png" },
    { "src": "apple-touch-icon.png", "sizes": "180x180", "type": "image/png", "purpose": "maskable" }
  ]
}
""".encode()),
    "sw.js": ("application/javascript; charset=utf-8", r"""// The only job: a readable page when the panel cannot be reached. Nothing of the panel is ever cached.
const OFFLINE = '<!DOCTYPE html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>SUTAW Tunnel</title>' +
  '<body style="margin:0;min-height:100vh;display:grid;place-content:center;gap:14px;text-align:center;padding:24px;background:#090e17;color:#f1f5f9;font:16px/1.8 system-ui">' +
  '<h1 style="margin:0;font-size:20px">SUTAW Tunnel</h1><p dir="rtl" style="margin:0">ارتباط با پنل برقرار نیست.</p><p style="margin:0;color:#94a3b8">The panel cannot be reached.</p><a href="./" style="color:#38bdf8">دوباره · Retry</a>';
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (e) => e.waitUntil(self.clients.claim()));
self.addEventListener("fetch", (e) => {
  if (e.request.mode !== "navigate") return;
  e.respondWith(fetch(e.request).catch(() => new Response(OFFLINE, { headers: { "Content-Type": "text/html; charset=utf-8" } })));
});
""".encode()),
    "apple-touch-icon.png": ("image/png", base64.b64decode("""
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
""")),
    "icon-192.png": ("image/png", base64.b64decode("""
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
AAZJREFUAwB5mw2W/dGbVQAAAABJRU5ErkJggg==
""")),
    "icon-512.png": ("image/png", base64.b64decode("""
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
""")),
    "vazirmatn.woff2": ("font/woff2", base64.b64decode("""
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
/t+LW714Av6y0zcjFkaTDwAAAA==
""")),
}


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
    if cmd == "bhecho":
        echo_server(int(argv[2]))
        return
    if cmd == "bhping":   # bhping PORT COUNT tcp|udp -> "rtt_ms loss%"
        r = echo_stats(("iran", int(argv[2]), argv[4]), int(argv[3]), 0.2, 1)
        print("-" if r["avg"] is None else round(r["avg"], 3), round(r["loss"]))
        return
    if cmd == "bpstatus":   # bpstatus NAME: succeeds while that BackPack engine holds its control connection
        sys.exit(0 if engine_connected(argv[2]) else 1)
    if cmd == "agent":
        run_agent()
        return
    if cmd == "webcert":
        try:
            WebCert().issue(argv[2] if len(argv) > 2 else "")
        except ValueError as e:
            die(str(e))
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
        menu) menu;; apply) apply;; reconcile) reconcile;; stop-runtime) stop_runtime;; health) health;; status) status;;
        check-config) check_config;; mtu-test) probe_mtu "${2:-}";;
        deps) install_deps;; install-iran) self_install; setup_iran;; install-foreign) self_install; setup_foreign;;
        join) self_install; join_cmd "${2:-}";;
        tunnel-set-ports) tunnel_set_ports "${2:-}" "${3:-}" "${4:-}";;
        tunnel-add-managed) shift; tunnel_add_managed "$@";;
        has-agent) has_agent;; ensure-tokens) ensure_tokens;; type-supported) root; type_supported "${2:-}";; types-json) root; types_json;; types) show_types;;
        type-install) root; ensure_type "${2:-}";; carrier-install) root; install_gost "${2:-}"; ok 'GOST is ready.';;
        core-install) root; core_install "${2:-}" "${3:-}";; core-remove) root; core_remove "${2:-}";; cores-refresh) root; cores_refresh;; cores-json) root; cores_json;;
        tunnel-config) root; SUTAW_QUIET=1 load_config; tunnel_config "${2:-}";;
        acl-preview) acl_preview "${2:-}" "${3:-}" "${4:-}";; pool-refresh) pool_refresh;; relay-add) relay_add "${2:-}";; relay-apply) relay_apply;; relay-stop) root; relay_clear;; relay-check) relay_check;;
        relay-remove) relay_remove "${2:-}";; relay-list) relay_list;; via) via_cmd "${2:-}" "${3:-}";;
        probe-up) probe_up "${2:-}" "${3:-}";; probe-down) probe_down "${2:-}";; tunnel-rebuild) tunnel_rebuild "${2:-}";;
        tunnel-set) shift; tunnel_set "$@";; tunnel-enable) tunnel_enable "${2:-}" "${3:-}";; restore-dir) restore_dir "${2:-}";;
        tunnel-add) shift; tunnel_add "$@";; tunnel-del) tunnel_del "${2:-}" "${3:-}";;
        tunnels) root; SUTAW_QUIET=1 load_config; list_tunnels;; codes) show_join_codes "${2:-}";;
        join-code) root; SUTAW_QUIET=1 load_config; join_code_for "${2:-}"; echo;;
        test) live_test "${2:-}";;
        panel-install) panel_install "${2:-}";; panel-info) panel_info;; panel-passwd) panel_passwd;; panel-cert) panel_cert "${2:-}";; panel-remove) panel_remove;;
        emit-helper) helper_src;;
        upgrade-local) upgrade_local;; update) update_core "${2:-}";; remove) remove_all "${2:-}";;
        start|stop|restart) root; systemctl "$1" "$SERVICE";;
        version|--version|-v) printf '%s\n' "$VERSION";;
        help|--help|-h) usage;;
        *) usage; exit 1;;
    esac
}
[[ ${SUTAW_LIB:-} == 1 ]] || main "$@"
