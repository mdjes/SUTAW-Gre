#!/usr/bin/env bash
# Server lab in network namespaces: iran (45.0.1.2) -- router -- foreign (45.0.2.2), plus an internet user (45.0.3.2),
# a third server to relay through (45.0.4.2) and a second Foreign server (45.0.5.2).
# lab.sh up | down | on <host> <command...> | block <all|gre|ipip|udp|tcp|UDP_PORT> <both|to-foreign|to-iran> | unblock | netem ...
# Needs a kernel with the tunnel modules (any Ubuntu server, or a VM).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=${LAB_ROOT:-/tmp/sutaw-lab}; HOSTS="iran foreign user relay foreign2"
net() { case $1 in iran) echo 1;; foreign) echo 2;; user) echo 3;; relay) echo 4;; foreign2) echo 5;; esac; }
case ${1:-} in
up)
    "$0" down 2>/dev/null || :
    mkdir -p "$ROOT"; ip netns add lab-router; ip -n lab-router link set lo up
    ip netns exec lab-router sysctl -qw net.ipv4.ip_forward=1
    for h in $HOSTS; do
        n=$(net "$h"); ip netns add "lab-$h"; ip link add eth0 netns "lab-$h" type veth peer name "r-$h" netns lab-router
        ip -n "lab-$h" link set lo up; ip -n "lab-$h" addr add "45.0.$n.2/24" dev eth0; ip -n "lab-$h" link set eth0 up
        ip -n lab-router addr add "45.0.$n.1/24" dev "r-$h"; ip -n lab-router link set "r-$h" up
        ip -n "lab-$h" route add default via "45.0.$n.1"
        r=$ROOT/$h; mkdir -p "$r"/{lib,sbin,libexec,backups,run/lock,tmp}; cp -a /etc "$r/etc"
        mkdir -p /var/lib/sutaw-gre /usr/local/lib/sutaw-gre
        # A long-lived process keeps each host's network and file view.
        setsid ip netns exec "lab-$h" unshare -m bash -c 'mount --make-rprivate /; mount --bind $0/etc /etc
            mount --bind $0/lib /var/lib/sutaw-gre; mount --bind $0/sbin /usr/local/sbin; mount --bind $0/libexec /usr/local/lib/sutaw-gre
            mount --bind $0/backups /var/backups; mount --bind $0/run /run; echo $$ > /run/holder; exec sleep infinity' "$r" > /dev/null 2>&1 < /dev/null &
        for _ in {1..50}; do [[ -s $r/run/holder ]] && break; sleep 0.1; done
    done;;
down)
    for h in $HOSTS router; do ip netns pids "lab-$h" 2>/dev/null | xargs -r kill -9 2>/dev/null || :; ip netns del "lab-$h" 2>/dev/null || :; done
    rm -rf "$ROOT";;
on)
    h=$2; shift 2
    exec nsenter -t "$(cat "$ROOT/$h/run/holder")" -m -n env PATH="$HERE/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin" TMPDIR="$ROOT/$h/tmp" "$@";;
block)
    case $2 in all) m=();; gre) m=(-p 47);; ipip) m=(-p 4);; udp|tcp) m=(-p "$2");; *) m=(-p udp --dport "$2");; esac
    [[ $3 == to-iran ]] || ip netns exec lab-router iptables -A FORWARD -i r-iran -o r-foreign "${m[@]}" -j DROP
    [[ $3 == to-foreign ]] || ip netns exec lab-router iptables -A FORWARD -i r-foreign -o r-iran "${m[@]}" -j DROP;;
netem) # delay/loss/rate on the path between the servers, e.g. netem delay 40ms loss 1% rate 200mbit
    shift; for h in iran foreign; do ip netns exec lab-router tc qdisc replace dev "r-$h" root netem "$@"; done;;
unblock) ip netns exec lab-router iptables -F FORWARD;;
*) grep '^# ' "$0"; exit 1;;
esac
