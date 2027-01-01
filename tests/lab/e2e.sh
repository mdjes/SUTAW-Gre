#!/usr/bin/env bash
# Panel on iran + linked node on foreign: benchmark, outage, failover to a tested backup, failback. Needs: lab.sh up
# e2e.sh <first-type> <blocked: gre|ipip|udp> <bench types json>
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd); L=$H/lab.sh; SRC=$(cd "$H/../.." && pwd)/sutaw-gre.sh; CLI=/usr/local/sbin/sutaw-gre.sh
export SUTAW_FAILBACK_EVERY=15 TERM=dumb
api() { "$L" on iran python3 "$H/api.py" "$@"; }
waitfor() { # seconds, pattern on the brief state
    local i; for (( i=0; i<$1; i+=2 )); do api brief 2>/dev/null | grep -Pq "$2" && { echo "   ok after ${i}s: $(api brief | cut -c1-230)"; return 0; }; sleep 2; done
    echo "   FAILED waiting for $2: $(api brief)"; exit 1; }
for h in iran foreign; do [[ -z ${GOST:-} ]] || "$L" on $h install -m 755 "$GOST" /usr/local/lib/sutaw-gre/gost; done
printf '1\n45.0.1.2\n22\n\n' | "$L" on iran bash "$SRC" install-iran 2>&1 | grep -E 'installed|\[x\]'
code=$("$L" on iran $CLI tunnel-add --peer 45.0.2.2 --ports "3090 2080:443" --name fin --type "$1" --code-only | tail -1)
"$L" on foreign bash "$SRC" join "$code" 2>&1 | grep -E 'Connected|\[x\]|\[!\]'
echo "== linked"; waitfor 40 " $1 online link "
"$L" on foreign python3 -m http.server 3090 --bind 0.0.0.0 > /dev/null 2>&1 & 
sleep 2; echo "== user -> iran:3090 -> foreign: HTTP $("$L" on user curl -s -o /dev/null -m 10 -w '%{http_code}' http://45.0.1.2:3090/)"
echo "== benchmark"; api POST tunnels/1/benchmark "{\"types\":$3,\"secs\":2}"
for _ in {1..120}; do sleep 2; [[ $(api GET tunnels/1/benchmark) == *'"state": "done"'* ]] && break; done
api GET tunnels/1/benchmark | python3 -c '
import json,sys
j=json.load(sys.stdin)["job"]; print("   ", j.get("error") or "")
for r in j["results"]: print("   ", r["type"], "ok" if r["ok"] else "NO: %s" % r["error"], "rtt", r["rtt"], "down Mb/s", r["down"] and round(r["down"]/1e6), "up", r["up"] and round(r["up"]/1e6), "setup", r["setup"])'
echo "== block $2"; "$L" block "$2" both; waitfor 220 "^1 fin (?!$1 )\S+ online"
api brief; echo "== user path after failover: HTTP $("$L" on user curl -s -o /dev/null -m 10 -w '%{http_code}' http://45.0.1.2:3090/)"
echo "== unblock, wait for failback to $1"; "$L" unblock; waitfor 200 "^1 fin $1 online"
api GET events | python3 -c '
import json,sys
for e in reversed(json.load(sys.stdin)["events"]): print("   ", e["kind"], "|", e["title"], "|", e["detail"][:110])'
"$L" on iran bash -c 'echo "errors in the panel log:"; grep -vE "listening|^$" /run/lab-units/sutaw-gre-panel.service.log | tail -5'
