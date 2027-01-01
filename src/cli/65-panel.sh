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
