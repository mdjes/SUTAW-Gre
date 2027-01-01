#!/usr/bin/env bash
# Every Backhaul type on two servers: switch both ends, then an internet user reaches a service on foreign through
# iran's public port (TCP, and UDP where the type forwards it), health and speed probes, and the way back to VXLAN.
# backhaul.sh [type...]   Needs: lab.sh up, and a built Backhaul binary in $BACKHAUL (tools/build-backhaul.sh).
# shellcheck disable=SC2086
set -uo pipefail
L=$(dirname "$0")/lab.sh; CLI=/usr/local/sbin/sutaw-gre.sh; SRC=$(cd "$(dirname "$0")/../.." && pwd)/sutaw-gre.sh
TOKEN=$(printf 'ab%.0s' {1..32}); bad=0
for h in iran foreign; do
    if [[ $h == iran ]]; then ip=45.0.1.2 peer=45.0.2.2 a=1 b=2; else ip=45.0.2.2 peer=45.0.1.2 a=2 b=1; fi
    "$L" on $h bash -c "mkdir -p /etc/sutaw-gre/tunnels; printf \"ROLE='$h'\nPUBLIC_IP='$ip'\nSSH_PORT='22'\nEXCLUDE_TCP=''\nEXCLUDE_UDP=''\nMTU='auto'\n\" > /etc/sutaw-gre.conf
        printf \"ID='1'\nNAME='lab'\nPEER_IP='$peer'\nLOCAL_TUN='10.200.1.$a'\nPEER_TUN='10.200.1.$b'\nPORTS='3090 3100-3102 2080:443'\nENABLED='yes'\nAGENT_TOKEN='$TOKEN'\nTYPE='vxlan'\n\" > /etc/sutaw-gre/tunnels/1.conf
        install -m 755 '${BACKHAUL:?a built backhaul binary}' /usr/local/lib/sutaw-gre/backhaul-pin
        bash $SRC upgrade-local" > /tmp/lab-deploy-$h.log 2>&1 || { cat /tmp/lab-deploy-$h.log; exit 1; }
done
# Services on foreign, bound to loopback only: what a forwarding tunnel dials.
"$L" on foreign python3 -c "
import socket,threading
def tcp(port):
    s=socket.create_server(('127.0.0.1',port))
    def serve(c):
        n=0
        while (d:=c.recv(65536)) and not d.endswith(b'.'): n+=len(d)
        c.sendall(str(n+len(d)).encode()); c.close()
    while True: threading.Thread(target=serve,args=(s.accept()[0],),daemon=True).start()
def udp(port):
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('127.0.0.1',port))
    while True:
        d,w=s.recvfrom(4096); s.sendto(d.upper(),w)
for p in (3090,3101,443): threading.Thread(target=tcp,args=(p,),daemon=True).start()
udp(3090)" > /tmp/lab-services.log 2>&1 &
services=$!
trap 'kill $services 2>/dev/null' EXIT
sleep 1
pump() { # PORT MB -> "N MB, X Mb/s"
    "$L" on user timeout 60 python3 -c "
import socket,time
c=socket.create_connection(('45.0.1.2',$1),10); c.settimeout(40); t=time.time(); n=$2*1_000_000; c.sendall(b'x'*(n-1)+b'.'); got=int(c.recv(99))
print('%d MB, %.0f Mb/s' % (got/1e6, got*8/1e6/(time.time()-t)) if got==n else 'SHORT %d'%got)" 2>&1 | tail -1
}
udp() { "$L" on user timeout 20 python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(3)
for i in range(3):
    s.sendto(b'hello',('45.0.1.2',3090))
    try: print('ok' if s.recv(99)==b'HELLO' else 'WRONG'); break
    except OSError: pass
else: print('no answer')"; }
switch() { # TYPE
    local h; for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type "$1" > /tmp/lab-set.log 2>&1 || { cat /tmp/lab-set.log; return 1; }; done
}
probe() { "$L" on iran python3 -I /usr/local/lib/sutaw-gre/sutaw_helper.py bhping 27001 5 "$1"; }
types=${*:-bh-tcp bh-tcpmux bh-udp bh-ws bh-wss bh-wsmux bh-wssmux}
for t in $types; do
    switch "$t" || { echo "$t: SWITCH FAILED"; bad=1; continue; }
    proto=tcp; [[ $t == bh-udp ]] && proto=udp
    for _ in {1..15}; do r=$(probe $proto); [[ $r != -* ]] && break; sleep 1; done
    a='-' b='-' c='-' u='-'
    if [[ $t != bh-udp ]]; then a=$(pump 3090 20); b=$(pump 3101 1); c=$(pump 2080 1); fi
    [[ $t == bh-tcp || $t == bh-udp ]] && u=$(udp)
    [[ $r != -* && $a$b$c$u != *[Ee]rror* && $a$b$c$u != *SHORT* && $u != 'no answer' ]] || bad=1
    "$L" on iran $CLI health > /tmp/lab-health.log 2>&1; repairs=$(grep -c 'damaged\|can start now' /tmp/lab-health.log)
    health=$("$L" on iran cut -d' ' -f1-3 /var/lib/sutaw-gre/health/1)
    other=$("$L" on foreign $CLI health > /dev/null 2>&1; "$L" on foreign cut -d' ' -f1 /var/lib/sutaw-gre/health/1)
    # The tunnel port answers the other server only; the probe port is not reachable from outside at all.
    stranger=$("$L" on user bash -c 'for p in 21001 27001; do timeout 3 bash -c "echo > /dev/tcp/45.0.1.2/$p" 2>/dev/null && printf "OPEN-$p " ; done')
    [[ -z $stranger ]] || bad=1
    leak=$("$L" on iran bash -c "grep -c 'token.*[0-9a-f]\{64\}' '/run/lab-units/sutaw-tunnel@sgre1.service.log'")
    echo "$t: probe $r | 3090 $a | 3101 $b | 2080->443 $c | udp $u | health iran $health, foreign $other, repairs $repairs | strangers ${stranger:-blocked} | tokens in log $leak"
done
echo "== counters: $("$L" on iran bash -c "iptables -nvxL SUTAWG_IN | grep -c acct-sgre1; iptables -nvxL SUTAWG_IN | awk '/acct-sgre1/ {s+=\$2} END {print s\" bytes in\"}'" | tr '\n' ' ')"
echo "== tuning"
for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type bh-tcpmux > /dev/null 2>&1; "$L" on $h $CLI tunnel-set 1 --tune profile=speed,pool=12,mux_ver=2 > /tmp/lab-set.log 2>&1 || cat /tmp/lab-set.log; done
"$L" on iran $CLI tunnel-config 1 | grep -E 'mux_|channel|token|skip|ports' | head -12
"$L" on foreign $CLI tunnel-config 1 | grep -E 'connection_pool|mux_version|remote_addr'
for _ in {1..15}; do r=$(probe tcp); [[ $r != -* ]] && break; sleep 1; done
echo "tuned bh-tcpmux: probe $r | $(pump 3090 20)"
"$L" on iran $CLI tunnel-set 1 --tune 'pool=999' > /dev/null 2>&1 && { echo 'BAD TUNE ACCEPTED'; bad=1; }
echo "== a probe of one Backhaul type next to another, then next to VXLAN"
for pair in "bh-tcpmux bh-wsmux" "vxlan bh-tcp" "bh-tcp vxlan"; do
    read -r main second <<< "$pair"; switch "$main"
    for h in foreign iran; do "$L" on $h $CLI probe-up 1 "$second" > /tmp/lab-set.log 2>&1 || cat /tmp/lab-set.log; done
    if [[ $second == bh-* ]]; then for _ in {1..15}; do r=$("$L" on iran python3 -I /usr/local/lib/sutaw-gre/sutaw_helper.py bhping 30001 5 tcp); [[ $r != -* ]] && break; sleep 1; done
    else r=$("$L" on iran ping -n -q -c 5 -i 0.2 -W 2 10.202.1.2 | tail -1); fi
    echo "PROBE $second next to $main: ${r:-FAILED}"
    for h in foreign iran; do "$L" on $h $CLI probe-down 1; done
done
echo "== a server holding another key is refused (WSS)"
switch bh-wss
for _ in {1..15}; do r=$(probe tcp); [[ $r != -* ]] && break; sleep 1; done
c=/run/sutaw-gre/carriers/sgre1
"$L" on iran bash -c "openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=node -keyout $c/leaf.key -out $c/leaf.crt 2>/dev/null; systemctl restart sutaw-tunnel@sgre1"
"$L" on foreign systemctl restart sutaw-tunnel@sgre1
sleep 6; r2=$(probe tcp); refused=$("$L" on foreign grep -c 'tls_pin' '/run/lab-units/sutaw-tunnel@sgre1.service.log')
echo "own key: probe $r | another key: probe $r2, refusals in the log $refused"
[[ $r != -* && $r2 == -* && $refused -gt 0 ]] || bad=1
switch vxlan || bad=1
sleep 2
echo "== back on vxlan: $("$L" on iran ping -n -q -c 3 -i 0.2 -W 2 10.200.1.2 | grep -o '[0-9]*% packet loss')"
echo "left over: $("$L" on iran bash -c 'ls /run/sutaw-gre/carriers 2>/dev/null | wc -l; iptables -S SUTAWG_IN | grep -c acct-; iptables -S SUTAWG_IN | grep -c sgpr; ls /var/lib/sutaw-gre/forward-* 2>/dev/null | wc -l; pgrep -x backhaul-pin | wc -l' | tr '\n' ' ')"
exit $bad
