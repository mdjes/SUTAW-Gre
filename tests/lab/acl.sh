#!/usr/bin/env bash
# Address lists of a tunnel's ports: block, allow, "all ports", and that SSH and other tunnels are left alone.
# Usage (as root, after lab.sh up): acl.sh [type]      (default vxlan; bh-tcp needs the Backhaul binary installed)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); L=$HERE/lab.sh; C=/usr/local/sbin/sutaw-gre.sh; S=$ROOT/sutaw-gre.sh
export SUTAW_LAB=1 TERM=dumb
TYPE=${1:-vxlan}; bad=0
say() { printf '== %s\n' "$*"; }
get() { local code; code=$("$L" on "$1" curl -s -o /dev/null -m 4 -w '%{http_code}' "http://45.0.1.2:$2/" || :); echo "${code:-000}"; }
# check "text" expected-of-user expected-of-relay port
check() {
    local u r; u=$(get user "$4"); r=$(get relay "$4")
    say "$1: user=$u other=$r"; [[ $u == "$2" && $r == "$3" ]] || { say "FAILED (wanted $2 and $3)"; bad=1; }
}
printf '1\n45.0.1.2\n22\n\n' | "$L" on iran bash "$S" install-iran 2>&1 | grep -E 'panel installed|\[x\]'
code=$("$L" on iran $C tunnel-add --peer 45.0.2.2 --ports "3090" --name fin --type "$TYPE" --code-only | tail -1)
"$L" on foreign bash "$S" join "$code" 2>&1 | grep -E 'Connected|\[x\]'
"$L" on foreign python3 -m http.server 3090 --bind 0.0.0.0 >/dev/null 2>&1 & web=$!
"$L" on iran python3 -m http.server 22 --bind 0.0.0.0 >/dev/null 2>&1 & ssh=$!
trap 'kill $web $ssh 2>/dev/null' EXIT
sleep 3
set_acl() { "$L" on iran $C tunnel-set 1 "$@" 2>&1 | grep -E '\[x\]|\[!\]'; }
check "no lists" 200 200 3090
set_acl --block 45.0.3.2
check "user blocked" 000 200 3090
set_acl --block none --allow "45.0.4.0/24 10.9.9.9"
check "only the other network allowed" 000 200 3090
check "SSH not touched by the allow list" 200 200 22
"$L" on iran $C restart 2>&1 | grep -E '\[x\]|\[!\]'; sleep 3
check "same after a restart" 000 200 3090
say "preview:"; "$L" on iran $C acl-preview 1 "" "45.0.3.2" | head -4
"$L" on iran $C tunnel-set 1 --allow "45.0.3.2; reboot" >/dev/null 2>&1 && { say "FAILED: bad address accepted"; bad=1; }
set_acl --allow none
check "lists off" 200 200 3090
if [[ $TYPE != bh-* ]]; then
    "$L" on iran $C tunnel-set-ports 1 all 2>&1 | grep -E '\[x\]'; sleep 3
    set_acl --allow 45.0.4.2
    check "all ports, allow list" 000 200 3090
    check "all ports: SSH still open" 200 200 22
    ( "$L" on iran ping -c1 -W2 45.0.2.2 >/dev/null ) || { say "FAILED: the other server is cut off"; bad=1; }
    set_acl --allow none
    check "all ports, lists off" 200 200 3090
fi
"$L" on iran $C stop-runtime >/dev/null 2>&1
left=$("$L" on iran bash -c 'iptables -t mangle -S | grep -c SUTAWG || :')
say "rules left after stop: $left"; [[ $left == 0 ]] || bad=1
exit $bad
