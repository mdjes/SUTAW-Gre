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
