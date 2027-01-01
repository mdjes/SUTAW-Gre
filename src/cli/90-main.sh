main() {
    case ${1:-menu} in
        menu) menu;; apply) apply;; reconcile) reconcile;; stop-runtime) stop_runtime;; health) health;; status) status;;
        check-config) check_config;; mtu-test) probe_mtu "${2:-}";;
        deps) install_deps;; install-iran) self_install; setup_iran;; install-foreign) self_install; setup_foreign;;
        join) self_install; join_cmd "${2:-}";;
        tunnel-set-ports) tunnel_set_ports "${2:-}" "${3:-}" "${4:-}";;
        tunnel-add-managed) shift; tunnel_add_managed "$@";;
        has-agent) has_agent;; ensure-tokens) ensure_tokens;; type-supported) root; type_supported "${2:-}";; types-json) root; types_json;; types) show_types;;
        type-install) root; ensure_type "${2:-}";; carrier-install) root; install_gost "${2:-}"; ok 'GOST is ready.';;
        core-install) root; core_install "${2:-}" "${3:-}";; core-remove) root; core_remove "${2:-}";; cores-refresh) root; cores_refresh;; cores-json) root; cores_json;;
        tunnel-config) root; SUTAW_QUIET=1 load_config; tunnel_config "${2:-}";;
        acl-preview) acl_preview "${2:-}" "${3:-}" "${4:-}";; pool-refresh) pool_refresh;; relay-add) relay_add "${2:-}";; relay-apply) relay_apply;; relay-stop) root; relay_clear;; relay-check) relay_check;;
        relay-remove) relay_remove "${2:-}";; relay-list) relay_list;; via) via_cmd "${2:-}" "${3:-}";;
        probe-up) probe_up "${2:-}" "${3:-}";; probe-down) probe_down "${2:-}";; tunnel-rebuild) tunnel_rebuild "${2:-}";;
        tunnel-set) shift; tunnel_set "$@";; tunnel-enable) tunnel_enable "${2:-}" "${3:-}";; restore-dir) restore_dir "${2:-}";;
        tunnel-add) shift; tunnel_add "$@";; tunnel-del) tunnel_del "${2:-}" "${3:-}";;
        tunnels) root; SUTAW_QUIET=1 load_config; list_tunnels;; codes) show_join_codes "${2:-}";;
        join-code) root; SUTAW_QUIET=1 load_config; join_code_for "${2:-}"; echo;;
        test) live_test "${2:-}";;
        panel-install) panel_install "${2:-}";; panel-info) panel_info;; panel-passwd) panel_passwd;; panel-cert) panel_cert "${2:-}";; panel-remove) panel_remove;;
        emit-helper) helper_src;;
        upgrade-local) upgrade_local;; update) update_core "${2:-}";; remove) remove_all "${2:-}";;
        start|stop|restart) root; systemctl "$1" "$SERVICE";;
        version|--version|-v) printf '%s\n' "$VERSION";;
        help|--help|-h) usage;;
        *) usage; exit 1;;
    esac
}
[[ ${SUTAW_LIB:-} == 1 ]] || main "$@"
