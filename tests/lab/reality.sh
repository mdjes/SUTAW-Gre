#!/usr/bin/env bash
# REALITY on two servers: switch both ends, then an internet user reaches a service on foreign through iran's public
# port (TCP and UDP), a stranger probing the Foreign port gets the cover site, and the way back to VXLAN.
# Needs: lab.sh up, and a built Xray binary in $XRAY (tools/build-xray.sh). The cover site is a local TLS 1.3 server.
# shellcheck disable=SC2086
set -uo pipefail
L=$(dirname "$0")/lab.sh; CLI=/usr/local/sbin/sutaw-gre.sh; SRC=$(cd "$(dirname "$0")/../.." && pwd)/sutaw-gre.sh
TOKEN=$(printf 'ab%.0s' {1..32}); SITE=www.nvidia.com; W=$(mktemp -d); bad=0
for h in iran foreign; do
    if [[ $h == iran ]]; then ip=45.0.1.2 peer=45.0.2.2 a=1 b=2; else ip=45.0.2.2 peer=45.0.1.2 a=2 b=1; fi
    "$L" on $h bash -c "mkdir -p /etc/sutaw-gre/tunnels; printf \"ROLE='$h'\nPUBLIC_IP='$ip'\nSSH_PORT='22'\nEXCLUDE_TCP=''\nEXCLUDE_UDP=''\nMTU='auto'\n\" > /etc/sutaw-gre.conf
        printf \"ID='1'\nNAME='lab'\nPEER_IP='$peer'\nLOCAL_TUN='10.200.1.$a'\nPEER_TUN='10.200.1.$b'\nPORTS='3090 2080:443'\nENABLED='yes'\nAGENT_TOKEN='$TOKEN'\nTYPE='vxlan'\n\" > /etc/sutaw-gre.conf.d.tmp
        mv /etc/sutaw-gre.conf.d.tmp /etc/sutaw-gre/tunnels/1.conf
        install -m 755 '${XRAY:?a built xray binary}' /usr/local/lib/sutaw-gre/xray
        bash $SRC upgrade-local" > /tmp/lab-deploy-$h.log 2>&1 || { cat /tmp/lab-deploy-$h.log; exit 1; }
done
"$L" on foreign bash -c "grep -q ' $SITE\$' /etc/hosts || echo '45.0.3.2 $SITE' >> /etc/hosts"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=$SITE" -keyout "$W/key.pem" -out "$W/cert.pem" 2>/dev/null
"$L" on user openssl s_server -accept 45.0.3.2:443 -cert "$W/cert.pem" -key "$W/key.pem" -tls1_3 -alpn h2 -www -quiet > /tmp/lab-site.log 2>&1 &
site=$!
"$L" on foreign python3 -c "
import socket,threading
def tcp(port):
    s=socket.create_server(('127.0.0.1',port))
    def serve(c):
        n=0
        while (d:=c.recv(65536)) and not d.endswith(b'.'): n+=len(d)
        c.sendall(str(n+len(d)).encode()); c.close()
    while True: threading.Thread(target=serve,args=(s.accept()[0],),daemon=True).start()
def udp():
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('127.0.0.1',3090))
    while True:
        d,w=s.recvfrom(4096); s.sendto(d.upper(),w)
for p in (3090,443): threading.Thread(target=tcp,args=(p,),daemon=True).start()
udp()" > /tmp/lab-services.log 2>&1 &
services=$!
trap 'kill $services $site 2>/dev/null; rm -rf "$W"' EXIT
sleep 1
pump() { # PORT MB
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
for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type reality --udp-port 443 > /tmp/lab-set.log 2>&1 || { cat /tmp/lab-set.log; exit 1; }; done
probe() { "$L" on iran python3 -I /usr/local/lib/sutaw-gre/sutaw_helper.py bhping 27001 5 tcp; }
for _ in {1..15}; do r=$(probe); [[ $r != -* ]] && break; sleep 1; done
a=$(pump 3090 20); c=$(pump 2080 1); u=$(udp)
[[ $r != -* && $a$c != *[Ee]rror* && $a$c != *SHORT* && $u == ok ]] || bad=1
# Someone else who connects to the tunnel port must see the cover site, not a tunnel.
seen=$("$L" on user bash -c "echo | timeout 8 openssl s_client -connect 45.0.2.2:443 -servername $SITE -tls1_3 2>/dev/null" | grep -m1 -o "CN *= *$SITE")
[[ -n $seen ]] || bad=1
"$L" on iran $CLI health > /tmp/lab-health.log 2>&1
health=$("$L" on iran cut -d' ' -f1-3 /var/lib/sutaw-gre/health/1)
stranger=$("$L" on user bash -c 'for p in 27001 28001; do timeout 3 bash -c "echo > /dev/tcp/45.0.1.2/$p" 2>/dev/null && printf "OPEN-$p " ; done')
[[ -z $stranger ]] || bad=1
shown=$("$L" on iran $CLI tunnel-config 1 | grep -c "\[hidden\]")
leak=$("$L" on iran bash -c "$CLI tunnel-config 1 | grep -cE '\"(id|password|privateKey|shortId)\":\"[^[]'")
[[ $shown -gt 0 && $leak == 0 ]] || bad=1
echo "reality: probe $r | 3090 $a | 2080->443 $c | udp $u | stranger sees ${seen:-NOTHING} | health $health | probe ports ${stranger:-blocked} | secrets shown $leak"
echo "== counters: $("$L" on iran bash -c "iptables -nvxL SUTAWG_IN | awk '/acct-sgre1/ {s+=\$2} END {print s\" bytes in\"}'")"
for h in foreign iran; do "$L" on $h $CLI tunnel-set 1 --type vxlan > /tmp/lab-set.log 2>&1 || { cat /tmp/lab-set.log; bad=1; }; done
sleep 2
echo "== back on vxlan: $("$L" on iran ping -n -q -c 3 -i 0.2 -W 2 10.200.1.2 | grep -o '[0-9]*% packet loss')"
echo "left over: $("$L" on iran bash -c 'ls /run/sutaw-gre/carriers 2>/dev/null | wc -l; iptables -S SUTAWG_IN | grep -c acct-; ls /var/lib/sutaw-gre/forward-* 2>/dev/null | wc -l; pgrep -x xray | wc -l' | tr '\n' ' ')"
exit $bad
