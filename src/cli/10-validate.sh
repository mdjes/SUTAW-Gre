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
