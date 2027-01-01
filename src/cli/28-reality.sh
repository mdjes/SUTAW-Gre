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
