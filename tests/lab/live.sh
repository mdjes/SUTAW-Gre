#!/usr/bin/env bash
# Changing one tunnel must not disturb the others: a download through tunnel 1 runs while tunnel 2 is added, changed,
# paused, removed and the firewall rules are damaged and repaired. Short. Usage (as root, after lab.sh up): live.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); L=$HERE/lab.sh; C=/usr/local/sbin/sutaw-gre.sh; S=$ROOT/sutaw-gre.sh
export SUTAW_LAB=1 TERM=dumb
bad=0
check() { local what=$1; shift; if "$@"; then printf 'ok    %s\n' "$what"; else printf 'FAIL  %s\n' "$what"; bad=1; fi; }
iran() { "$L" on iran "$@"; }
run() { local out; out=$(iran $C "$@" 2>&1) || { printf '%s\n' "$out" | tail -5; return 1; }; }
index() { iran cat "/sys/class/net/$1/ifindex" 2>/dev/null || echo gone; }
get() { "$L" on user curl -s -m 5 "http://45.0.1.2:$1/who" || echo none; }

printf '1\n45.0.1.2\n22\n\n' | iran bash "$S" install-iran 2>&1 | grep -E 'panel installed|\[x\]'
code=$(iran $C tunnel-add --peer 45.0.2.2 --ports 3090 --name fin --type vxlan --code-only | tail -1)
"$L" on foreign bash "$S" join "$code" 2>&1 | grep -E 'Connected|\[x\]'
mkdir -p /tmp/live-fin; echo fin > /tmp/live-fin/who; head -c 30000000 /dev/zero > /tmp/live-fin/big
"$L" on foreign python3 -m http.server 3090 --bind 0.0.0.0 --directory /tmp/live-fin >/dev/null 2>&1 &
web=$!; trap 'kill $web 2>/dev/null' EXIT
sleep 2
check 'first tunnel forwards' [ "$(get 3090)" = fin ]
first=$(index sgre1)
# One long connection that has to survive everything below.
"$L" on user curl -s -m 120 --limit-rate 700k -o /dev/null -w '%{http_code} %{size_download}\n' http://45.0.1.2:3090/big > /tmp/live-long.out 2>&1 &
long=$!

out=$(iran $C tunnel-add --peer 45.0.5.2 --ports 3091 --name two --type vxlan --code-only 2>&1); code=${out##*$'\n'}
check 'adding a tunnel restarts only that tunnel' grep -q 'Only the changed tunnels' <<< "$out"
"$L" on foreign2 bash "$S" join "$code" 2>&1 | grep -E '\[x\]'
check 'the first tunnel was not rebuilt' [ "$(index sgre1)" = "$first" ]
second=$(index sgre2)
check 'second tunnel exists' [ "$second" != gone ]

check 'change its ports' run tunnel-set-ports 2 '3091 3095'
check 'ports are rules only: no rebuild' [ "$(index sgre2)" = "$second" ]
check 'new port has a rule' bash -c "'$L' on iran iptables -t nat -S SUTAWG_NPR | grep -q 'dport 3095'"
check 'pause it' run tunnel-enable 2 no
check 'paused tunnel is gone' [ "$(index sgre2)" = gone ]
check 'and its rules' bash -c "! '$L' on iran iptables -t nat -S SUTAWG_NPR | grep -q 'dport 3095'"
check 'resume it' run tunnel-enable 2 yes
check 'resumed tunnel exists' [ "$(index sgre2)" != gone ]
second=$(index sgre2)
check 'change its type' run tunnel-set 2 --type vxlan --mtu 1300
check 'address list' run tunnel-set 2 --allow 9.9.9.0/24
check 'address list is active' bash -c "'$L' on iran iptables -t mangle -S SUTAWG_ACL2 | grep -q '9.9.9.0/24'"
check 'share ports' run tunnel-set 1 --share 2 --lb standby
check 'shared chain exists' bash -c "'$L' on iran iptables -t nat -S | grep -q -- '-A SUTAWG_LB1_1tcp'"
check 'stop sharing' run tunnel-set 1 --share none
check 'shared chain removed' bash -c "! '$L' on iran iptables -t nat -S | grep -q SUTAWG_LB"
check 'remove it' run tunnel-del 2 --yes
check 'removed tunnel is gone' [ "$(index sgre2)" = gone ]

check 'the long download was never cut' bash -c "kill -0 $long 2>/dev/null || grep -qx '200 30000000' /tmp/live-long.out"

iran iptables -t nat -D PREROUTING -j SUTAWG_NPR; iran iptables -F SUTAWG_FWD
run health
check 'damaged rules are written again' bash -c "'$L' on iran iptables -t nat -C PREROUTING -j SUTAWG_NPR && '$L' on iran iptables -S SUTAWG_FWD | grep -q -- '-A SUTAWG_FWD'"
check 'jumps are not duplicated' [ "$(iran iptables -t nat -S PREROUTING | grep -c SUTAWG_NPR)" = 1 ]
iran ip link del sgre1
run health
check 'a deleted interface is rebuilt' [ "$(index sgre1)" != gone ]
sleep 2
check 'first tunnel still forwards' [ "$(get 3090)" = fin ]
kill "$long" 2>/dev/null; wait "$long" 2>/dev/null
exit $bad
