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
