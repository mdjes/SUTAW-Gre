#!/usr/bin/env bash
# The BackPack types on two servers: switch both ends, then an internet user reaches a service on foreign through
# iran's public port (TCP and UDP), health checks, a middlebox that opens the TLS, and the way back to VXLAN.
# backpack.sh [type...]   Needs: lab.sh up, and a built engine in $BACKPACK (tools/build-backpack.sh).
# shellcheck disable=SC2086
set -uo pipefail
L=$(dirname "$0")/lab.sh; CLI=/usr/local/sbin/sutaw-gre.sh; SRC=$(cd "$(dirname "$0")/../.." && pwd)/sutaw-gre.sh
ROOT=${LAB_ROOT:-/tmp/sutaw-lab}; TOKEN=$(printf 'ab%.0s' {1..32}); bad=0
for h in iran foreign; do
    if [[ $h == iran ]]; then ip=45.0.1.2 peer=45.0.2.2 a=1 b=2; else ip=45.0.2.2 peer=45.0.1.2 a=2 b=1; fi
    "$L" on $h bash -c "mkdir -p /etc/sutaw-gre/tunnels; printf \"ROLE='$h'\nPUBLIC_IP='$ip'\nSSH_PORT='22'\nEXCLUDE_TCP=''\nEXCLUDE_UDP=''\nMTU='auto'\n\" > /etc/sutaw-gre.conf
        printf \"ID='1'\nNAME='lab'\nPEER_IP='$peer'\nLOCAL_TUN='10.200.1.$a'\nPEER_TUN='10.200.1.$b'\nPORTS='3090 3100-3102 2080:443'\nENABLED='yes'\nAGENT_TOKEN='$TOKEN'\nTYPE='vxlan'\n\" > /etc/sutaw-gre/tunnels/1.conf
        install -m 755 '${BACKPACK:?a built backpack binary}' /usr/local/lib/sutaw-gre/backpack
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
services=$!; mitm=''
trap 'kill $services $mitm 2>/dev/null' EXIT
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
probe() { "$L" on iran python3 -I /usr/local/lib/sutaw-gre/sutaw_helper.py bhping 27001 5 tcp; }
wait_probe() { local r='-'; for _ in {1..20}; do r=$(probe); [[ $r != -* ]] && break; sleep 1; done; printf '%s\n' "$r"; }
types=${*:-bp-stealth bp-wssmux bp-kcp bp-quic}
for t in $types; do
    switch "$t" || { echo "$t: SWITCH FAILED"; bad=1; continue; }
    r=$(wait_probe)
    a=$(pump 3090 20); b=$(pump 3101 1); c=$(pump 2080 1); u=$(udp)
    [[ $r != -* && $a$b$c != *[Ee]rror* && $a$b$c != *SHORT* && $u == ok ]] || bad=1
    "$L" on iran $CLI health > /tmp/lab-health.log 2>&1; repairs=$(grep -c 'damaged\|can start now' /tmp/lab-health.log)
    health=$("$L" on iran cut -d' ' -f1-3 /var/lib/sutaw-gre/health/1)
    "$L" on foreign $CLI health > /dev/null 2>&1; other=$("$L" on foreign cut -d' ' -f1 /var/lib/sutaw-gre/health/1)
    [[ $health == reachable* && $other == reachable ]] || bad=1
    # The tunnel port answers the other server only; the probe port is not reachable from outside at all.
    stranger=$("$L" on user bash -c 'for p in 21001 27001; do timeout 3 bash -c "echo > /dev/tcp/45.0.1.2/$p" 2>/dev/null && printf "OPEN-$p " ; done')
    [[ -z $stranger ]] || bad=1
    leak=$("$L" on iran bash -c "grep -c '[0-9a-f]\{64\}' '/run/lab-units/sutaw-tunnel@sgre1.service.log'")
    (( leak == 0 )) || bad=1
    echo "$t: probe $r | 3090 $a | 3101 $b | 2080->443 $c | udp $u | health iran $health, foreign $other, repairs $repairs | strangers ${stranger:-blocked} | tokens in log $leak"
done
echo "== a middlebox that ends the TLS with its own certificate is refused (WSS Mux)"
switch bp-wssmux; r=$(wait_probe)
openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=node -keyout "$ROOT/mitm.key" -out "$ROOT/mitm.crt" 2>/dev/null
ip netns exec lab-router python3 -c "
import socket,ssl,threading
srv=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); srv.load_cert_chain('$ROOT/mitm.crt','$ROOT/mitm.key')
cli=ssl.create_default_context(); cli.check_hostname=False; cli.verify_mode=ssl.CERT_NONE
def pump(a,b):
    try:
        while (d:=a.recv(65536)): b.sendall(d)
    except OSError: pass
    for s in (a,b): s.close()
def serve(c):
    try:
        c=srv.wrap_socket(c,server_side=True); u=cli.wrap_socket(socket.create_connection(('45.0.1.2',21001),5))
    except OSError: return c.close()
    print('opened',flush=True); threading.Thread(target=pump,args=(u,c),daemon=True).start(); pump(c,u)
l=socket.create_server(('0.0.0.0',9443))
while True: threading.Thread(target=serve,args=(l.accept()[0],),daemon=True).start()" > "$ROOT/mitm.log" 2>&1 &
mitm=$!
sleep 1
ip netns exec lab-router iptables -t nat -A PREROUTING -i r-foreign -p tcp --dport 21001 -j REDIRECT --to-ports 9443
# Iran's firewall answers the other server only, so the middlebox's own address is let in for this check.
"$L" on iran iptables -I INPUT 1 -s 45.0.1.1 -p tcp --dport 21001 -j ACCEPT
for h in foreign iran; do "$L" on $h systemctl restart sutaw-tunnel@sgre1; done
sleep 8; r2=$(probe); opened=$(grep -c opened "$ROOT/mitm.log")
ip netns exec lab-router iptables -t nat -F PREROUTING
"$L" on iran iptables -D INPUT -s 45.0.1.1 -p tcp --dport 21001 -j ACCEPT
echo "direct: probe $r | through the middlebox: probe $r2, TLS connections it opened $opened"
[[ $r != -* && $r2 == -* ]] && (( opened > 0 )) || bad=1
switch vxlan || bad=1
sleep 2
echo "== back on vxlan: $("$L" on iran ping -n -q -c 3 -i 0.2 -W 2 10.200.1.2 | grep -o '[0-9]*% packet loss')"
echo "left over: $("$L" on iran bash -c 'ls /run/sutaw-gre/carriers 2>/dev/null | wc -l; iptables -S SUTAWG_IN | grep -c acct-; ls /var/lib/sutaw-gre/forward-* 2>/dev/null | wc -l; pgrep -x backpack | wc -l' | tr '\n' ' ')"
exit $bad
