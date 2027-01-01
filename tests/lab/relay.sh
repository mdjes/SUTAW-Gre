#!/usr/bin/env bash
# The direct path between the two servers is cut; the tunnel has to work through a third server.
# Usage (as root, after lab.sh up): relay.sh [tunnel types...]
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); L=$HERE/lab.sh; C=/usr/local/sbin/sutaw-gre.sh; S=$ROOT/sutaw-gre.sh
export SUTAW_LAB=1 TERM=dumb
types=("$@"); (( ${#types[@]} )) || types=(vxlan openvpn-tcp)
bad=0
say() { printf '== %s\n' "$*"; }
http() { "$L" on user curl -s -o /dev/null -m 8 -w '%{http_code}' http://45.0.1.2:3090/; }
printf '1\n45.0.1.2\n22\n\n' | "$L" on iran bash "$S" install-iran 2>&1 | grep -E 'panel installed|\[x\]'
code=$("$L" on iran $C tunnel-add --peer 45.0.2.2 --ports "3090" --name fin --type "${types[0]}" --code-only | tail -1)
"$L" on foreign bash "$S" join "$code" 2>&1 | grep -E 'Connected|\[x\]'
"$L" on foreign python3 -m http.server 3090 --bind 0.0.0.0 >/dev/null 2>&1 &
web=$!; trap 'kill $web 2>/dev/null' EXIT
sleep 2
say "direct: HTTP $(http)"
port=21001,24001
panel=$("$L" on iran sed -n "s/^PORT='\(.*\)'/\1/p" /etc/sutaw-gre/panel.conf)
relay_code="SGV-$(printf 'v|45.0.1.2|45.0.2.2|%s|%s|no' "$port" "$panel" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
"$L" on relay bash "$S" relay-add "$relay_code" 2>&1 | grep -E '\[\+\]|\[x\]|\[!\]'
"$L" on foreign $C via 45.0.1.2 45.0.4.2 2>&1 | grep -E '\[x\]|\[!\]|updated'
"$L" on iran $C tunnel-set 1 --via 45.0.4.2 2>&1 | grep -E '\[x\]|\[!\]|updated'
"$L" block all both
sleep 4
for type in "${types[@]}"; do
    if [[ $type != "${types[0]}" ]]; then
        "$L" on foreign $C tunnel-set 1 --type "$type" 2>&1 | grep -E '\[x\]|\[!\]'
        "$L" on iran $C tunnel-set 1 --type "$type" 2>&1 | grep -E '\[x\]|\[!\]'
        sleep 6
    fi
    p=$("$L" on iran ping -n -q -c 5 -i 0.3 -W 2 10.200.1.2 2>/dev/null | grep -o '[0-9]*% packet loss')
    h=$(http)
    say "$type through the relay (direct path cut): ${p:-no ping}, HTTP $h"
    [[ $h == 200 ]] || bad=1
done
# The node still reaches the panel, through the relay.
sleep 8
link=$("$L" on iran python3 "$HERE/api.py" brief 2>/dev/null | grep -o ' online link [0-9.]*\| link [0-9.]*\|no-link' | head -1)
say "panel link while direct is cut: ${link:-unknown}"
[[ $link == *link\ [0-9]* ]] || bad=1
"$L" unblock
say 'back to direct'
"$L" on foreign $C via 45.0.1.2 none 2>&1 | grep -E '\[x\]|\[!\]'
"$L" on iran $C tunnel-set 1 --via none 2>&1 | grep -E '\[x\]|\[!\]'
"$L" on relay $C relay-remove 1 2>&1 | grep -E '\[\+\]|\[x\]'
sleep 3
say "direct again: HTTP $(http)"
say "left on the relay: $("$L" on relay bash -c 'iptables -t nat -S | grep -c SUTAW; iptables -S | grep -c SUTAW' | tr '\n' ' ')"
exit $bad
