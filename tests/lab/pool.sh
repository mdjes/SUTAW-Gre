#!/usr/bin/env bash
# One port of the Iran server shared between two Foreign servers, then one of them stops.
# Usage (as root, after lab.sh up): pool.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); L=$HERE/lab.sh; C=/usr/local/sbin/sutaw-gre.sh; S=$ROOT/sutaw-gre.sh
export SUTAW_LAB=1 TERM=dumb
bad=0
say() { printf '== %s\n' "$*"; }
# Which server answered each of N connections, e.g. "fin=5 two=5".
answers() { local i; for (( i=0; i<$1; i++ )); do "$L" on user curl -s -m 5 http://45.0.1.2:3090/who || echo none; echo; done | grep . | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}'; }
printf '1\n45.0.1.2\n22\n\n' | "$L" on iran bash "$S" install-iran 2>&1 | grep -E 'panel installed|\[x\]'
services=''
for pair in 'foreign 45.0.2.2 fin 3090' 'foreign2 45.0.5.2 two 3091'; do
    read -r host ip name port <<< "$pair"
    code=$("$L" on iran $C tunnel-add --peer "$ip" --ports "$port" --name "$name" --type vxlan --code-only | tail -1)
    "$L" on "$host" bash "$S" join "$code" 2>&1 | grep -E 'Connected|\[x\]'
    mkdir -p "/tmp/pool-$name"; echo "$name" > "/tmp/pool-$name/who"
    # Both serve the shared port 3090.
    "$L" on "$host" python3 -m http.server 3090 --bind 0.0.0.0 --directory "/tmp/pool-$name" >/dev/null 2>&1 & services+=" $!"
done
trap 'kill $services 2>/dev/null' EXIT
sleep 2
say "before sharing: $(answers 6)"
set_share() { "$L" on iran $C tunnel-set 1 --share "$1" --lb "$2" 2>&1 | grep -E '\[x\]|\[!\]'; sleep 3; }
set_share 2 rr
got=$(answers 20); say "turn by turn: $got"; [[ $got == *fin=10* && $got == *two=10* ]] || bad=1
set_share '2:3' rr
got=$(answers 20); say "weights 1 and 3: $got"; [[ $got == *fin=5* && $got == *two=15* ]] || bad=1
set_share 2 source
got=$(answers 12); say "same user, same server: $got"; [[ $got == 'fin=12 ' || $got == 'two=12 ' ]] || bad=1
set_share 2 standby
got=$(answers 8); say "standby while the first answers: $got"; [[ $got == 'fin=8 ' ]] || bad=1
"$L" on foreign systemctl stop sutaw-gre.service
"$L" on iran $C pool-refresh 2>&1 | grep -E '\[x\]|\[!\]'
got=$(answers 8); say "first server stopped: $got"; [[ $got == 'two=8 ' ]] || bad=1
"$L" on foreign systemctl start sutaw-gre.service; sleep 3
"$L" on iran $C pool-refresh 2>&1 | grep -E '\[x\]|\[!\]'
got=$(answers 8); say "first server back: $got"; [[ $got == 'fin=8 ' ]] || bad=1
"$L" on iran $C tunnel-set 1 --share none 2>&1 | grep -E '\[x\]|\[!\]'; sleep 3
got=$(answers 6); say "sharing off: $got"; [[ $got == 'fin=6 ' ]] || bad=1
say "left: $("$L" on iran bash -c 'iptables -t nat -S | grep -c SUTAWG_LB; ls /var/lib/sutaw-gre/pool-* 2>/dev/null | wc -l' | tr '\n' ' ')"
exit $bad
