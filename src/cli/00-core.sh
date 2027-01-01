#!/usr/bin/env bash
# SUTAW Tunnel (SUTAW-Gre) | Multi-protocol tunnel manager for Ubuntu/Debian
# Built from src/ by tools/build.py - edit the files there, not this one.
# One Iran server -> many Foreign servers, per-port routing, live tunnel test, web panel.
set -Eeuo pipefail
umask 077
VERSION="6.6.0"
UPDATE_URL="https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
INSTALL_PATH=/usr/local/sbin/sutaw-gre.sh
CONFIG=/etc/sutaw-gre.conf
CONF_DIR=/etc/sutaw-gre
TUN_DIR=$CONF_DIR/tunnels
PANEL_CONF=$CONF_DIR/panel.conf
LIB_DIR=/usr/local/lib/sutaw-gre
HELPER=$LIB_DIR/sutaw_helper.py
BACKUP_DIR=/var/backups/sutaw-gre
STATE=/var/lib/sutaw-gre
UNIT_DIR=/etc/systemd/system
SERVICE=sutaw-gre.service
HEALTH_SERVICE=sutaw-gre-health.service
TIMER=sutaw-gre-health.timer
PANEL_SERVICE=sutaw-gre-panel.service
AGENT_SERVICE=sutaw-gre-agent.service
AGENT_PORT=7420
MOTHER_NET=10.201
TABLE=52000
PRIORITY=10500
MARK=0x535554
MASK=0xffffffff
TUN_PREFIX=sgre
PROBE_PREFIX=sgpr
LEGACY_TUN=SUTAW-Gre
LEGACY_NET=10.200.200
MAX_TUNNELS=199
C_INPUT=SUTAWG_IN
C_FORWARD=SUTAWG_FWD
C_MANGLE=SUTAWG_MPR
C_NAT_PRE=SUTAWG_NPR
C_NAT_POST=SUTAWG_POST
C_MSS_FWD=SUTAWG_MFWD
C_MSS_OUT=SUTAWG_MOUT

if [[ -t 1 ]]; then
    B=$'\e[1m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' D=$'\e[2m' N=$'\e[0m'
else
    B='' R='' G='' Y='' C='' D='' N=''
fi
log() { printf '%s[*]%s %s\n' "$C" "$N" "$*"; }
ok() { printf '%s[+]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[!]%s %s\n' "$Y" "$N" "$*" >&2; }
die() { printf '%s[x]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
root() { [[ $EUID -eq 0 ]] || die 'Run as root.'; }
DEP_CMDS="ip iptables sysctl python3 systemctl ping flock install awk grep base64 openssl curl"
deps() {
    local x missing=''
    for x in $DEP_CMDS; do command -v "$x" >/dev/null || missing+=" $x"; done
    [[ -z $missing ]] && return 0
    # One-command install: fetch prerequisites automatically on Debian/Ubuntu.
    if [[ $EUID -eq 0 ]] && command -v apt-get >/dev/null; then
        log "Installing prerequisites:$missing"
        install_deps >/dev/null 2>&1 || die 'Installing prerequisites failed. Run: apt-get update && apt-get install -y iproute2 iptables iputils-ping python3 curl openssl'
        for x in $DEP_CMDS; do command -v "$x" >/dev/null || die "Missing $x after install."; done
        return 0
    fi
    die "Missing:$missing. Run: bash sutaw-gre.sh deps"
}
SHORTCUT=/usr/local/bin/mdtun
# Copy this script to its fixed place and add the "mdtun" command, so later runs need no download.
self_install() {
    local src
    [[ $EUID -eq 0 ]] || return 0
    src=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || :)
    # First run only; upgrades of an existing install go through deploy (install / upgrade-local / update).
    if [[ ! -f $INSTALL_PATH && -f $src ]] && validate_core "$src"; then
        mkdir -p "$(dirname "$INSTALL_PATH")"
        install -m 0755 "$src" "$INSTALL_PATH.new" && mv -f "$INSTALL_PATH.new" "$INSTALL_PATH"
    fi
    [[ -z $src || $src == "$INSTALL_PATH" ]] || import_cores "$(dirname "$src")/cores"
    if [[ -f $INSTALL_PATH && ( ! -L $SHORTCUT || $(readlink "$SHORTCUT") != "$INSTALL_PATH" ) ]]; then
        mkdir -p "$(dirname "$SHORTCUT")"
        ln -sfn "$INSTALL_PATH" "$SHORTCUT"
    fi
    return 0
}
# While RULE_BATCH names a directory, rules are only recorded there and then written in one step.
RULE_BATCH=''
ipt() {
    if [[ -n $RULE_BATCH ]]; then rule_record "$@"; else iptables -w 10 "$@"; fi
}
