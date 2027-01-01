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
