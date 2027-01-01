# ---------------------------------------------------------------- live test
helper_src() { emit_helper | sed "s/__VERSION__/$VERSION/"; }
ensure_helper() {
    if [[ -f $HELPER ]] && grep -q "HELPER_VERSION = \"$VERSION\"" "$HELPER"; then printf '%s' "$HELPER"; return; fi
    mkdir -p "$STATE"
    helper_src > "$STATE/helper.py"; printf '%s' "$STATE/helper.py"
}
live_test() {
    root; deps
    local arg=${1:-} h role='' id
    h=$(ensure_helper)
    if [[ $arg == SGT-* ]]; then exec python3 -I "$h" testclient "$arg"; fi
    if [[ -f $CONFIG ]]; then SUTAW_QUIET=1 load_config; role=$ROLE; fi
    if [[ $role != iran ]]; then
        read -rp 'Paste the test code from the Iran server: ' arg
        [[ $arg == SGT-* ]] || die 'Invalid test code.'
        exec python3 -I "$h" testclient "$arg"
    fi
    id=$(pick_tunnel "$arg")
    exec python3 -I "$h" testserver "$id"
}
