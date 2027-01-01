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
