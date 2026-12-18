#!/usr/bin/env bash
# SUTAW-Gre v3.0.0 | IPv4 GRE manager for Ubuntu/Debian
set -Eeuo pipefail
umask 077
VERSION="3.0.0"
UPDATE_URL="https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
TUN=SUTAW-Gre
INSTALL_PATH=/usr/local/sbin/sutaw-gre.sh
CONFIG=/etc/sutaw-gre.conf
STATE=/var/lib/sutaw-gre
UNIT_DIR=/etc/systemd/system
SERVICE=sutaw-gre.service
HEALTH_SERVICE=sutaw-gre-health.service
TIMER=sutaw-gre-health.timer
TABLE=52000
PRIORITY=10500
MARK=0x535554
MASK=0xffffffff
IRAN_TUN_IP=10.200.200.1
FOREIGN_TUN_IP=10.200.200.2
C_INPUT=SUTAWG_IN
C_FORWARD=SUTAWG_FWD
C_MANGLE=SUTAWG_MPR
C_NAT_PRE=SUTAWG_NPR
C_NAT_POST=SUTAWG_POST
C_MSS_FWD=SUTAWG_MFWD
C_MSS_OUT=SUTAWG_MOUT
log() { printf '[*] %s\n' "$*"; }
ok() { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die() { warn "$*"; exit 1; }
root() { [[ $EUID -eq 0 ]] || die 'Run as root.'; }
deps() {
    local x
    for x in ip iptables sysctl python3 systemctl ping flock install awk grep; do
        command -v "$x" >/dev/null || die "Missing $x. Run: bash sutaw-gre.sh deps"
    done
}
ipt() { iptables -w 10 "$@"; }
valid_ip() {
    python3 - "$1" <<'PY'
import ipaddress,sys
try:
    a=ipaddress.IPv4Address(sys.argv[1])
    sys.exit(0 if not (a.is_unspecified or a.is_multicast or a.is_loopback or a.is_link_local or a == ipaddress.IPv4Address('255.255.255.255')) else 1)
except ValueError:
    sys.exit(1)
PY
}
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
valid_ports() {
    local p
    for p in $1; do valid_port "$p" || return 1; done
    [[ $1 =~ ^[0-9\ ]*$ ]]
}
valid_mtu() { [[ $1 == auto ]] || { [[ $1 =~ ^[1-9][0-9]{2,4}$ ]] && (( 10#$1 >= 576 && 10#$1 <= 9000 )); }; }
load_config() {
    [[ -f $CONFIG && ! -L $CONFIG ]] || die 'Config missing or unsafe.'
    # Parse known keys only; never execute the config as shell code.
    local line key value
    ROLE= IRAN_IP= FOREIGN_IP= SSH_PORT=22 EXCLUDE_TCP= EXCLUDE_UDP= MTU=auto
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -z $line || $line == \#* ]] && continue
        [[ $line == *=* ]] || die 'Invalid config line.'
        key=${line%%=*}; value=${line#*=}
        if [[ $value == \'*\' || $value == \"*\" ]]; then value=${value:1:${#value}-2}; fi
        case $key in
            ROLE) ROLE=$value;; IRAN_IP) IRAN_IP=$value;; FOREIGN_IP) FOREIGN_IP=$value;;
            SSH_PORT) SSH_PORT=$value;; EXCLUDE_TCP) EXCLUDE_TCP=$value;;
            EXCLUDE_UDP) EXCLUDE_UDP=$value;; MTU) MTU=$value;;
            *) die "Unknown config key: $key";;
        esac
    done < "$CONFIG"
    [[ $ROLE == iran || $ROLE == foreign ]] || die 'Invalid role.'
    valid_ip "$IRAN_IP" && valid_ip "$FOREIGN_IP" && [[ $IRAN_IP != "$FOREIGN_IP" ]] || die 'Invalid endpoint IPv4 addresses.'
    valid_port "$SSH_PORT" && valid_ports "$EXCLUDE_TCP" && valid_ports "$EXCLUDE_UDP" || die 'Invalid port list.'
    valid_mtu "$MTU" || die 'Invalid MTU.'
    if [[ $ROLE == iran ]]; then
        LOCAL_IP=$IRAN_IP; PEER_IP=$FOREIGN_IP; LOCAL_TUN_IP=$IRAN_TUN_IP; PEER_TUN_IP=$FOREIGN_TUN_IP
    else
        LOCAL_IP=$FOREIGN_IP; PEER_IP=$IRAN_IP; LOCAL_TUN_IP=$FOREIGN_TUN_IP; PEER_TUN_IP=$IRAN_TUN_IP
    fi
}
lock_runtime() {
    mkdir -p /run/lock "$STATE"
    exec 9>/run/lock/sutaw-gre-runtime.lock
    flock -w 30 9 || die 'Another SUTAW-Gre runtime operation is active.'
}
# Only dedicated chains and exact owned routes are removed. Never flush global firewall or conntrack.
chain_specs() {
    printf '%s\n' "filter INPUT $C_INPUT" "filter FORWARD $C_FORWARD" \
        "mangle PREROUTING $C_MANGLE" "nat PREROUTING $C_NAT_PRE" \
        "nat POSTROUTING $C_NAT_POST" "mangle FORWARD $C_MSS_FWD" "mangle OUTPUT $C_MSS_OUT"
}
remove_chain() {
    local t=$1 p=$2 c=$3
    while ipt -t "$t" -C "$p" -j "$c" 2>/dev/null; do
        ipt -t "$t" -D "$p" -j "$c" || return 1
    done
    if ipt -t "$t" -S "$c" >/dev/null 2>&1; then
        ipt -t "$t" -F "$c" && ipt -t "$t" -X "$c" || return 1
    fi
}
new_chain() { ipt -t "$1" -N "$2"; }
attach() { ipt -t "$1" -I "$2" 1 -j "$3"; }
cleanup_runtime() {
    local t p c rc=0
    # Disable new NAT/marking first, then detach the remaining chains.
    remove_chain nat PREROUTING "$C_NAT_PRE" || rc=1
    remove_chain mangle PREROUTING "$C_MANGLE" || rc=1
    while read -r t p c; do remove_chain "$t" "$p" "$c" || rc=1; done < <(chain_specs)
    if [[ -f $STATE/owns-table ]]; then
        while ip rule del priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE" 2>/dev/null; do :; done
    fi
    # Table contents are reserved exclusively while SUTAW owns them. Delete only our routes.
    if [[ -f $STATE/route-destination ]]; then
        local dst
        read -r dst < "$STATE/route-destination" || dst=''
        if valid_ip "$dst"; then ip route del "$dst/32" dev "$TUN" table "$TABLE" 2>/dev/null || :; fi
    fi
    if [[ -f $STATE/owns-table ]]; then
        ip route del unreachable default metric 42760 table "$TABLE" 2>/dev/null || :
    fi
    if ip link show "$TUN" >/dev/null 2>&1; then
        ip tunnel del "$TUN" || rc=1
    fi
    if (( rc == 0 )); then rm -f "$STATE/route-destination" "$STATE/owns-table" "$STATE/active" "$STATE/peer-health"; fi
    return "$rc"
}
preflight() {
    local route route_mtu wan_mtu local_addrs
    local_addrs=$(ip -o -4 addr show | awk '{sub(/\/.*/,"",$4); print $4}')
    grep -Fxq "$LOCAL_IP" <<< "$local_addrs" || die "$LOCAL_IP is not assigned locally (NAT VPS not supported)."
    route=$(ip -4 route get "$PEER_IP" from "$LOCAL_IP") || die 'No route to GRE peer.'
    WAN_IF=$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}' <<< "$route")
    [[ -n $WAN_IF && $WAN_IF != "$TUN" && $WAN_IF != lo ]] || die 'Invalid WAN path.'
    wan_mtu=$(cat "/sys/class/net/$WAN_IF/mtu")
    route_mtu=$(awk '{for(i=1;i<NF;i++) if($i=="mtu"){print $(i+1);exit}}' <<< "$route")
    if [[ $route_mtu =~ ^[0-9]+$ ]] && (( route_mtu < wan_mtu )); then wan_mtu=$route_mtu; fi
    TUN_MTU=$((wan_mtu-24)) # IPv4 outer header 20 + unkeyed GRE header 4
    # Default cap avoids accidentally relying on jumbo frames across the Internet.
    if [[ $MTU == auto ]]; then
        if (( TUN_MTU > 1476 )); then TUN_MTU=1476; fi
    elif (( MTU < TUN_MTU )); then TUN_MTU=$MTU
    fi
    (( TUN_MTU >= 576 )) || die 'Underlying MTU too small.'
    MSS=$((TUN_MTU-40))
    log "WAN=$WAN_IF | GRE MTU=$TUN_MTU | IPv4 TCP MSS ceiling=$MSS"
}
check_resources() {
    local rules routes t p c
    # On a first install, refuse to claim preexisting resources. Legacy v2 is migrated by stopping its unit first.
    if [[ ! -f $STATE/active && ! -f $STATE/owns-table ]]; then
        if ip link show "$TUN" >/dev/null 2>&1; then die "Interface $TUN already exists; stop the old installation first."; fi
        while read -r t p c; do
            if ipt -t "$t" -S "$c" >/dev/null 2>&1; then die "Reserved chain $c already exists."; fi
        done < <(chain_specs)
    fi
    if [[ $ROLE == iran ]]; then
        rules=$(ip -4 rule show)
        routes=$(ip -4 route show table "$TABLE" 2>/dev/null || :)
        # Check after cleaning owned resources too, to avoid overriding unrelated entries.
        if [[ ! -f $STATE/active && ! -f $STATE/owns-table ]]; then
            if grep -Eq "^${PRIORITY}:" <<< "$rules"; then die "Rule priority $PRIORITY already in use."; fi
            [[ -z $routes ]] || die "Routing table $TABLE already in use."
        fi
    fi
}
make_tunnel() {
    ip tunnel add "$TUN" mode gre local "$LOCAL_IP" remote "$PEER_IP" ttl 255
    ip link set dev "$TUN" mtu "$TUN_MTU"
    ip -4 addr add "$LOCAL_TUN_IP/30" dev "$TUN"
    ip link set dev "$TUN" up
    # Only touch our own interface. Loose RPF accepts the asymmetric public-IP reply route.
    printf '2\n' > "/proc/sys/net/ipv4/conf/$TUN/rp_filter"
}
input_rules() {
    new_chain filter "$C_INPUT"
    ipt -A "$C_INPUT" -i "$WAN_IF" -p 47 -s "$PEER_IP" -d "$LOCAL_IP" -j ACCEPT
    # Allow PMTU errors addressed to this endpoint; do not disable ICMP globally.
    ipt -A "$C_INPUT" -i "$WAN_IF" -d "$LOCAL_IP" -p icmp --icmp-type fragmentation-needed -j ACCEPT
    ipt -A "$C_INPUT" -i "$TUN" -s "$PEER_TUN_IP" -d "$LOCAL_TUN_IP" -p icmp -j ACCEPT
    if [[ $ROLE == foreign ]]; then
        for proto in tcp udp; do
            ipt -A "$C_INPUT" -i "$TUN" -s "$IRAN_TUN_IP" -d "$FOREIGN_IP" -p "$proto" -m conntrack ! --ctstate INVALID -j ACCEPT
        done
        ipt -A "$C_INPUT" -i "$TUN" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    fi
    attach filter INPUT "$C_INPUT"
}
mss_rules() {
    new_chain mangle "$C_MSS_FWD"
    new_chain mangle "$C_MSS_OUT"
    # Cap SYN and SYN/ACK in both directions, including Docker-forwarded TCP.
    # TCPMSS never increases a smaller advertised MSS on modern Linux.
    ipt -t mangle -A "$C_MSS_FWD" -i "$TUN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
    ipt -t mangle -A "$C_MSS_FWD" -o "$TUN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
    ipt -t mangle -A "$C_MSS_OUT" -o "$TUN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
    attach mangle FORWARD "$C_MSS_FWD"
    attach mangle OUTPUT "$C_MSS_OUT"
}
iran_rules() {
    local p proto exclusions
    [[ -z $(ip -4 route show table "$TABLE" 2>/dev/null || :) ]] || die 'Reserved route table is not empty.'
    if ip -4 rule show | grep -Eq "^${PRIORITY}:"; then die 'Reserved rule priority is not free.'; fi
    printf '%s\n' "$FOREIGN_IP" > "$STATE/route-destination"
    touch "$STATE/owns-table"
    # Fail closed if tunnel device disappears; no fall-through to the public WAN route.
    ip -4 route add unreachable default metric 42760 table "$TABLE"
    ip -4 route add "$FOREIGN_IP/32" dev "$TUN" table "$TABLE"
    ip -4 rule add priority "$PRIORITY" fwmark "$MARK/$MASK" table "$TABLE"
    if [[ $(sysctl -n net.ipv4.ip_forward) != 1 ]]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
    fi
    # ip_forward changes may reset IPv4 interface defaults: apply tunnel RPF after enabling it.
    printf '2\n' > "/proc/sys/net/ipv4/conf/$TUN/rp_filter"
    new_chain filter "$C_FORWARD"
    new_chain mangle "$C_MANGLE"
    new_chain nat "$C_NAT_PRE"
    new_chain nat "$C_NAT_POST"
    for proto in tcp udp; do
        if [[ $proto == tcp ]]; then exclusions="$SSH_PORT $EXCLUDE_TCP"; else exclusions=$EXCLUDE_UDP; fi
        # Protect original local management ports in BOTH marking and DNAT chains.
        for p in $exclusions; do
            ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$IRAN_IP" -p "$proto" --dport "$p" -j RETURN
            ipt -t nat -A "$C_NAT_PRE" -i "$WAN_IF" -d "$IRAN_IP" -p "$proto" --dport "$p" -j RETURN
        done
        ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$IRAN_IP" -p "$proto" -j MARK --set-xmark "$MARK/$MASK"
        ipt -t nat -A "$C_NAT_PRE" -i "$WAN_IF" -d "$IRAN_IP" -p "$proto" -m mark --mark "$MARK/$MASK" -j DNAT --to-destination "$FOREIGN_IP"
        ipt -A "$C_FORWARD" -i "$WAN_IF" -o "$TUN" -d "$FOREIGN_IP" -p "$proto" -m conntrack --ctstate NEW,ESTABLISHED --ctdir ORIGINAL --ctorigdst "$IRAN_IP" -j ACCEPT
    done
    # Conntrack also translates related ICMP errors; route those through GRE.
    ipt -t mangle -A "$C_MANGLE" -i "$WAN_IF" -d "$IRAN_IP" -p icmp -m conntrack --ctstate RELATED --ctorigdst "$IRAN_IP" -j MARK --set-xmark "$MARK/$MASK"
    ipt -t nat -A "$C_NAT_POST" -o "$TUN" -d "$FOREIGN_IP" -m conntrack --ctdir ORIGINAL --ctorigdst "$IRAN_IP" -j SNAT --to-source "$IRAN_TUN_IP"
    # Reverse SNAT occurs before FORWARD; reverse DNAT occurs later, in POSTROUTING.
    ipt -A "$C_FORWARD" -i "$TUN" -s "$FOREIGN_IP" -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigdst "$IRAN_IP" -j ACCEPT
    ipt -A "$C_FORWARD" -i "$TUN" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    ipt -A "$C_FORWARD" -o "$TUN" -p icmp -m conntrack --ctstate RELATED -j ACCEPT
    attach filter FORWARD "$C_FORWARD"
    attach nat POSTROUTING "$C_NAT_POST"
    attach mangle PREROUTING "$C_MANGLE"
    # Attach destination NAT last, when routes and return rules already exist.
    attach nat PREROUTING "$C_NAT_PRE"
}
apply() {
    root; deps; load_config; lock_runtime; preflight; check_resources
    if [[ -f $STATE/active || -f $STATE/owns-table ]]; then cleanup_runtime || die 'Cannot clean previous owned runtime.'; fi
    # EXIT also catches explicit die/exit, unlike an ERR-only trap.
    trap 'rc=$?; trap - EXIT; if (( rc != 0 )); then warn "Apply failed; cleaning owned runtime"; cleanup_runtime || warn "Cleanup incomplete"; fi; exit "$rc"' EXIT
    touch "$STATE/active"
    make_tunnel
    input_rules
    mss_rules
    if [[ $ROLE == iran ]]; then iran_rules; fi
    printf '%s\n' "$TUN_MTU" > "$STATE/mtu"
    trap - EXIT
    ok "SUTAW-Gre $VERSION active ($ROLE)."
}
stop_runtime() {
    root; deps; lock_runtime
    if [[ -f $STATE/active || -f $STATE/owns-table ]]; then cleanup_runtime || die 'Cleanup incomplete.'; fi
    # Do not reset the shared ip_forward sysctl: Docker or other routers may now depend on it.
    ok 'SUTAW-Gre runtime stopped.'
}
local_health() {
    local t p c link rule routes actual
    [[ -f $STATE/active ]] || return 1
    link=$(ip -4 tunnel show "$TUN" 2>/dev/null) || return 1
    [[ $link == *"remote $PEER_IP"* && $link == *"local $LOCAL_IP"* ]] || return 1
    ip -o link show dev "$TUN" | grep -Eq '<[^>]*\bUP\b' || return 1
    ip -o -4 addr show dev "$TUN" | grep -Fq "$LOCAL_TUN_IP/30" || return 1
    [[ -f $STATE/mtu ]] || return 1
    actual=$(cat "/sys/class/net/$TUN/mtu") || return 1
    [[ $actual == "$(cat "$STATE/mtu")" ]] || return 1
    while read -r t p c; do
        if [[ $ROLE == foreign && ( $c == "$C_FORWARD" || $c == "$C_MANGLE" || $c == "$C_NAT_PRE" || $c == "$C_NAT_POST" ) ]]; then continue; fi
        ipt -t "$t" -C "$p" -j "$c" >/dev/null 2>&1 || return 1
        # Detect a flushed or removed chain (not a complete rule-by-rule audit).
        ipt -t "$t" -S "$c" | grep -q "^-A $c " || return 1
    done < <(chain_specs)
    if [[ $ROLE == iran ]]; then
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || return 1
        rule=$(ip -4 rule show priority "$PRIORITY") || return 1
        [[ $rule == *"fwmark $MARK"* && $rule == *"lookup $TABLE"* ]] || return 1
        routes=$(ip -4 route show table "$TABLE") || return 1
        [[ $routes == *"$FOREIGN_IP dev $TUN"* || $routes == *"$FOREIGN_IP/32 dev $TUN"* ]] || return 1
        [[ $routes == *"unreachable default"* ]] || return 1
    fi
    return 0
}
health() {
    root; deps
    if ! systemctl is-active --quiet "$SERVICE"; then
        # A manually stopped unit is inactive, not failed. Respect manual stops.
        if systemctl is-failed --quiet "$SERVICE" && systemctl is-enabled --quiet "$SERVICE"; then
            warn 'Enabled tunnel service failed; retrying startup.'
            systemctl start "$SERVICE"
        fi
        return 0
    fi
    load_config
    if ! local_health; then
        warn 'Local tunnel configuration damaged; attempting one service restart.'
        systemctl try-restart "$SERVICE"
        return
    fi
    local state old=unknown
    if ping -4 -I "$TUN" -c 3 -W 1 "$PEER_TUN_IP" >/dev/null 2>&1; then state=reachable; else state=unreachable; fi
    if [[ -f $STATE/peer-health ]]; then read -r old < "$STATE/peer-health" || :; fi
    if [[ $state != "$old" ]]; then log "Peer: $state (ICMP health; remote loss does not trigger a restart)"; fi
    printf '%s\n' "$state" > "$STATE/peer-health"
}
status() {
    root; deps; load_config
    printf '\nSUTAW-Gre v%s | %s | %s -> %s\n' "$VERSION" "$ROLE" "$LOCAL_IP" "$PEER_IP"
    systemctl is-active "$SERVICE" || :
    systemctl is-enabled "$SERVICE" || :
    if local_health; then ok 'Local configuration check passed.'; else warn 'Local configuration not healthy.'; fi
    ip -s link show dev "$TUN" || :
    ip -4 addr show dev "$TUN" || :
    ip -4 rule show priority "$PRIORITY" || :
    ip -4 route show table "$TABLE" || :
    ping -4 -I "$TUN" -c 5 -W 2 "$PEER_TUN_IP" || :
    if [[ $ROLE == iran ]]; then
        ipt -t nat -L "$C_NAT_PRE" -nvx || :
        ipt -L "$C_FORWARD" -nvx || :
    fi
}
probe_mtu() {
    root; deps; load_config
    local lo=576 hi mid best=0
    hi=$(cat "/sys/class/net/$TUN/mtu") || die 'Tunnel is not running.'
    log "Testing IPv4 DF ping to $PEER_TUN_IP; no settings will be modified."
    while (( lo <= hi )); do
        mid=$(( (lo+hi)/2 ))
        if ping -4 -I "$TUN" -M do -s "$((mid-28))" -c 2 -W 1 "$PEER_TUN_IP" >/dev/null 2>&1; then
            best=$mid; lo=$((mid+1))
        else
            hi=$((mid-1))
        fi
    done
    if (( best == 0 )); then die 'No DF probe succeeded; check peer connectivity and ICMP.'; fi
    ok "Largest successful IPv4 packet in this probe: $best bytes."
    warn 'Approximate only: loss or ICMP filtering can underestimate PMTU. Repeat on both endpoints before changing MTU.'
}
write_units() {
    cat > "$UNIT_DIR/$SERVICE" <<EOF
[Unit]
Description=SUTAW-Gre IPv4 GRE tunnel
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
Description=SUTAW-Gre local health check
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
validate_core() {
    local candidate=$1
    [[ -f $candidate ]] && grep -Eq '^VERSION="[0-9]+\.[0-9]+\.[0-9]+"$' "$candidate" && grep -q 'SUTAW-Gre' "$candidate" && bash -n "$candidate"
}
# Deployment transaction: back up the core/config/unit files; restore and restart old version on failure.
deploy() (
    set -Eeuo pipefail
    root; deps
    local candidate=$1 new_config=${2:-} backup path name old_active=0 old_enabled=0 old_timer=0 committed=0 stopped=0
    validate_core "$candidate" || die 'Invalid candidate script.'
    mkdir -p "$STATE" "$(dirname "$INSTALL_PATH")" /run/lock
    exec 8>/run/lock/sutaw-gre-deploy.lock; flock -w 30 8 || die 'Deployment busy.'
    backup=$(mktemp -d "$STATE/deploy.XXXXXX")
    local -a paths=("$INSTALL_PATH" "$CONFIG" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER")
    for path in "${paths[@]}"; do if [[ -f $path ]]; then cp -a "$path" "$backup/$(basename "$path")"; fi; done
    # Stage a copy before overwriting the running script path.
    cp "$candidate" "$backup/candidate"
    if [[ -n $new_config ]]; then cp "$new_config" "$backup/new-config"; fi
    if systemctl is-active --quiet "$SERVICE"; then old_active=1; fi
    if systemctl is-enabled --quiet "$SERVICE"; then old_enabled=1; fi
    if systemctl is-enabled --quiet "$TIMER"; then old_timer=1; fi
    rollback_deploy() {
        local rc=$? p
        trap - EXIT
        if (( committed == 0 && stopped == 1 )); then
            set +e
            warn 'Deployment failed; restoring previous files and service.'
            systemctl stop "$TIMER" "$HEALTH_SERVICE" "$SERVICE" 2>/dev/null
            systemctl disable "$TIMER" "$SERVICE" 2>/dev/null
            for p in "${paths[@]}"; do
                if [[ -f $backup/$(basename "$p") ]]; then cp -a "$backup/$(basename "$p")" "$p"; else rm -f "$p"; fi
            done
            systemctl daemon-reload
            if (( old_enabled )); then systemctl enable "$SERVICE"; fi
            if (( old_active )); then systemctl reset-failed "$SERVICE"; systemctl start "$SERVICE" || warn 'Old service failed to restart; inspect journal.'; fi
            if (( old_timer )); then systemctl enable --now "$TIMER"; fi
            warn "Backup retained: $backup"
        elif (( committed == 1 )); then
            rm -rf "$backup"
        fi
        exit "$rc"
    }
    trap rollback_deploy EXIT
    stopped=1
    systemctl stop "$TIMER" "$HEALTH_SERVICE" 2>/dev/null || :
    if (( old_active )); then systemctl stop "$SERVICE"; fi
    install -m 0755 "$backup/candidate" "$INSTALL_PATH.new"
    mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    if [[ -n $new_config ]]; then install -m 0600 "$backup/new-config" "$CONFIG.new"; mv -f "$CONFIG.new" "$CONFIG"; fi
    [[ -f $CONFIG ]] || die 'No configuration; install a role first.'
    write_units
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    systemctl enable "$SERVICE" >/dev/null
    systemctl start "$SERVICE"
    systemctl enable --now "$TIMER" >/dev/null
    committed=1
    ok 'Deployment complete; startup and health timer enabled.'
)
source_file() {
    local src=${BASH_SOURCE[0]}
    # A consumed /dev/fd stream cannot be reliably copied; require a saved file.
    [[ -f $src ]] || die 'Save this script to disk before running it (do not use bash <(curl ...)).'
    printf '%s\n' "$src"
}
setup() (
    root; deps
    local role=$1 iran='' foreign='' ssh=22 ex_tcp='' ex_udp='' mtu=auto temp src
    if [[ -f $CONFIG ]]; then
        load_config
        iran=$IRAN_IP; foreign=$FOREIGN_IP; ssh=$SSH_PORT; ex_tcp=$EXCLUDE_TCP; ex_udp=$EXCLUDE_UDP; mtu=$MTU
    elif [[ -n ${SSH_CONNECTION:-} ]]; then
        ssh=${SSH_CONNECTION##* }; valid_port "$ssh" || ssh=22
    fi
    local v
    read -rp "Iran public IPv4 [$iran]: " v; iran=${v:-$iran}
    read -rp "Foreign public IPv4 [$foreign]: " v; foreign=${v:-$foreign}
    read -rp "Iran SSH port [$ssh]: " v; ssh=${v:-$ssh}
    read -rp "Additional local TCP ports (space separated, - clears) [$ex_tcp]: " v; ex_tcp=${v:-$ex_tcp}; [[ $ex_tcp != - ]] || ex_tcp=''
    read -rp "Additional local UDP ports (space separated, - clears) [$ex_udp]: " v; ex_udp=${v:-$ex_udp}; [[ $ex_udp != - ]] || ex_udp=''
    read -rp "GRE MTU (auto or number) [$mtu]: " v; mtu=${v:-$mtu}
    valid_ip "$iran" && valid_ip "$foreign" && [[ $iran != "$foreign" ]] || die 'Invalid IPs.'
    valid_port "$ssh" && valid_ports "$ex_tcp" && valid_ports "$ex_udp" && valid_mtu "$mtu" || die 'Invalid ports or MTU.'
    # If installing from an SSH session on Iran, never forward its actual server port.
    if [[ $role == iran && -n ${SSH_CONNECTION:-} ]]; then
        local connected_port=${SSH_CONNECTION##* }
        if valid_port "$connected_port" && [[ $connected_port != "$ssh" ]]; then
            ex_tcp="$ex_tcp $connected_port"; warn "Preserving current SSH session port $connected_port as an additional exclusion."
        fi
    fi
    if [[ $role == iran ]]; then
        warn 'All incoming TCP/UDP to Iran public IP will be forwarded except excluded ports. Existing management services must be excluded.'
    else
        warn 'TCP/UDP arriving from the configured GRE peer to the public IP will be allowed, bypassing normal INPUT rules.'
    fi
    read -rp 'Apply configuration now? [y/N]: ' v; [[ $v == y || $v == Y ]] || exit 0
    src=$(source_file)
    temp=$(mktemp); trap 'rm -f "$temp"' EXIT
    printf "ROLE='%s'\nIRAN_IP='%s'\nFOREIGN_IP='%s'\nSSH_PORT='%s'\nEXCLUDE_TCP='%s'\nEXCLUDE_UDP='%s'\nMTU='%s'\n" "$role" "$iran" "$foreign" "$ssh" "$ex_tcp" "$ex_udp" "$mtu" > "$temp"
    deploy "$src" "$temp"
)
update_core() (
    root; deps
    command -v curl >/dev/null || die 'Install curl first.'
    local tmp remote current
    tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 120 "$UPDATE_URL?cache=$(date +%s)" -o "$tmp"
    validate_core "$tmp" || die 'Downloaded script validation failed.'
    remote=$(sed -n 's/^VERSION="\([0-9.]*\)"$/\1/p' "$tmp" | head -n1)
    current=$VERSION
    if [[ $(printf '%s\n%s\n' "$current" "$remote" | sort -V | head -n1) != "$current" ]]; then die "Refusing downgrade to $remote."; fi
    if [[ $remote == "$current" ]]; then ok 'Already on this version; use a local deployment for same-version changes.'; exit 0; fi
    warn "Downloaded $remote from GitHub. Syntax checking does not prove authenticity; trust the repository before proceeding."
    local answer; read -rp 'Install downloaded core? [y/N]: ' answer; [[ $answer == y || $answer == Y ]] || exit 0
    deploy "$tmp"
)
remove_all() {
    root; deps
    systemctl disable --now "$TIMER" 2>/dev/null || :
    systemctl stop "$HEALTH_SERVICE" 2>/dev/null || :
    if systemctl is-active --quiet "$SERVICE"; then systemctl stop "$SERVICE"; fi
    stop_runtime
    systemctl disable "$SERVICE" 2>/dev/null || :
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$HEALTH_SERVICE" "$UNIT_DIR/$TIMER" "$CONFIG" "$INSTALL_PATH"
    rm -f "$STATE/mtu" "$STATE/peer-health"
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" 2>/dev/null || :
    ok 'Removed. Shared IPv4 forwarding and other firewall rules were not reset.'
}
install_deps() {
    root
    command -v apt-get >/dev/null || die 'Debian/Ubuntu only.'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y iproute2 iptables iputils-ping python3 curl ca-certificates util-linux
}
menu() {
    root
    printf '\n========================================\n SUTAW-Gre v%s | IPv4 GRE Manager\n========================================\n' "$VERSION"
    printf '%s\n' '1 - Install / configure Iran' '2 - Install / configure Foreign' '3 - Remove tunnel' '4 - Status and packet loss' '5 - Start' '6 - Stop' '7 - Install prerequisites' '8 - Update from GitHub' '9 - Exit' '10 - Upgrade from this local file (keep config)' '11 - Restart / repair' '12 - Test tunnel path MTU'
    local choice; read -rp 'Select: ' choice
    case $choice in
        1) setup iran;; 2) setup foreign;; 3) remove_all;; 4) status;;
        5) systemctl start "$SERVICE";; 6) systemctl stop "$SERVICE";;
        7) install_deps;; 8) update_core;; 9) return 0;;
        10) deploy "$(source_file)";; 11) systemctl restart "$SERVICE";; 12) probe_mtu;;
        *) die 'Invalid option.';;
    esac
}
case ${1:-menu} in
    menu) menu;; apply) apply;; stop-runtime) stop_runtime;; health) health;; status) status;; mtu-test) probe_mtu;;
    deps) install_deps;; install-iran) setup iran;; install-foreign) setup foreign;;
    upgrade-local) deploy "$(source_file)";; update) update_core;; remove) remove_all;;
    start|stop|restart) root; systemctl "$1" "$SERVICE";;
    version|--version) printf '%s\n' "$VERSION";;
    *) die 'Usage: sutaw-gre.sh [menu|install-iran|install-foreign|upgrade-local|status|mtu-test|start|stop|restart|deps|update|remove|version]';;
esac
