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
