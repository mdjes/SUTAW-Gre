#!/usr/bin/env bash
# Every tunnel type on two servers: switch both ends, ping, send $MB (20) MB, and run it as a probe next to another type.
# shellcheck disable=SC2048
# types.sh [type...]   (PROBE_ONLY=1 skips the first part) Needs: lab.sh up, and a GOST binary in $GOST for the wg-* carrier types
# (a udp2raw binary in $UDP2RAW for wg-fake; $FRPS and $FRPC for wg-frp*; $RATHOLE for wg-rathole; $HYSTERIA for wg-hy2*). The forwarding types have their own tests: backhaul.sh and reality.sh.
set -uo pipefail
L=$(dirname "$0")/lab.sh; CLI=/usr/local/sbin/sutaw-gre.sh; SRC=$(cd "$(dirname "$0")/../.." && pwd)/sutaw-gre.sh
TOKEN=$(printf 'ab%.0s' {1..32}); bad=0
for h in iran foreign; do
    if [[ $h == iran ]]; then ip=45.0.1.2 peer=45.0.2.2 a=1 b=2; else ip=45.0.2.2 peer=45.0.1.2 a=2 b=1; fi
    "$L" on $h bash -c "mkdir -p /etc/sutaw-gre/tunnels; printf \"ROLE='$h'\nPUBLIC_IP='$ip'\nSSH_PORT='22'\nEXCLUDE_TCP=''\nEXCLUDE_UDP=''\nMTU='auto'\n\" > /etc/sutaw-gre.conf
        printf \"ID='1'\nNAME='lab'\nPEER_IP='$peer'\nLOCAL_TUN='10.200.1.$a'\nPEER_TUN='10.200.1.$b'\nPORTS='3090'\nENABLED='yes'\nAGENT_TOKEN='$TOKEN'\nTYPE='gre'\n\" > /etc/sutaw-gre/tunnels/1.conf
        [[ -z '${GOST:-}' ]] || install -m 755 '${GOST:-}' /usr/local/lib/sutaw-gre/gost
        [[ -z '${UDP2RAW:-}' ]] || install -m 755 '${UDP2RAW:-}' /usr/local/lib/sutaw-gre/udp2raw
        for f in '${FRPS:-}' '${FRPC:-}' '${RATHOLE:-}' '${HYSTERIA:-}'; do [[ -z \$f ]] || install -m 755 \$f /usr/local/lib/sutaw-gre/; done
        bash $SRC upgrade-local" > /tmp/lab-deploy-$h.log 2>&1 || { cat /tmp/lab-deploy-$h.log; exit 1; }
done
"$L" on iran $CLI types
pingit() { "$L" on iran ping -n -q -c 5 -i 0.2 -W 2 "$1" 2>/dev/null | sed -n 's/.*= [0-9.]*\/\([0-9.]*\)\/.*/\1/p'; }
pump() { # address on foreign, MB to send
    "$L" on foreign timeout 60 python3 -c "
import socket,sys
s=socket.create_server(('$1',3090)); c,_=s.accept(); n=0
while (d:=c.recv(65536)): n+=len(d)
c.sendall(str(n).encode())" & sleep 0.7
    "$L" on iran timeout 60 python3 -c "
import socket,time
c=socket.create_connection(('$1',3090),55); t=time.time(); c.sendall(b'x'*int('${2:-${MB:-20}}')*1_000_000); c.shutdown(1); n=int(c.recv(99)); print('%d MB, %.0f Mb/s' % (n/1e6, n*8/1e6/(time.time()-t)))" 2>&1 | tail -1
    wait
}
[[ -n ${PROBE_ONLY:-} ]] || for t in ${*:-$("$L" on iran $CLI types-json | python3 -c 'import json,sys; print(*json.load(sys.stdin)["ready"])')}; do
    set=1    # a refused switch leaves the previous tunnel running, which must not count for this type
    for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type "$t" > /tmp/lab-set.log 2>&1 || { cat /tmp/lab-set.log; set=0; }; done
    (( set )) || { echo "MAIN  $t: SWITCH FAILED"; bad=1; continue; }
    r=''; for _ in {1..20}; do r=$(pingit 10.200.1.2); [[ -n $r ]] && break; sleep 1; done
    mb=${MB:-20}; [[ $t == dns ]] && mb=1    # a DNS tunnel is slow by nature
    if [[ -n $r ]]; then s=$(pump 10.200.1.2 $mb); else s=; bad=1; fi
    "$L" on iran $CLI health > /tmp/lab-health.log 2>&1; h=$(grep -c damaged /tmp/lab-health.log)
    echo "MAIN  $t: ping ${r:-FAILED} ms | ${s:-no transfer} | health-repairs $h"
done
for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type gre > /dev/null 2>&1; done
for t in ${*:-$("$L" on iran $CLI types-json | python3 -c 'import json,sys; print(*json.load(sys.stdin)["ready"])')}; do
    for h in foreign iran; do "$L" on $h $CLI probe-up 1 "$t" > /tmp/lab-set.log 2>&1 || cat /tmp/lab-set.log; done
    r=''; for _ in {1..20}; do r=$(pingit 10.202.1.2); [[ -n $r ]] && break; sleep 1; done
    m=$(pingit 10.200.1.2); [[ -n $r && -n $m ]] || bad=1
    echo "PROBE $t: ping ${r:-FAILED} ms | main tunnel still answers: ${m:-NO}"
    for h in foreign iran; do "$L" on $h $CLI probe-down 1; done
done
echo "left over: $("$L" on iran bash -c 'ip -br link | grep -c sgpr; ls /run/sutaw-gre/carriers | wc -l; iptables -S SUTAWG_IN | grep -c sgpr; ip fou show' | tr '\n' ' ')"
exit $bad
