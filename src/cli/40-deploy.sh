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
