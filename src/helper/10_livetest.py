# ------------------------------------------------------------------ live test protocol
# Code: SGT-<b64("t|iran_ip|iran_tun|foreign_tun|port|token|mode|probe_port|ports")>
def make_test_code(iran, itun, ftun, port, token, mode, probe, ports):
    return "SGT-" + b64e("|".join(["t", iran, itun, ftun, str(port), token, mode, str(probe), ports.replace(" ", ",")]))


def parse_test_code(code):
    code = re.sub(r"\s+", "", code)
    if not code.startswith("SGT-"):
        raise ValueError("not a test code")
    f = b64d(code[4:]).split("|")
    if len(f) != 9 or f[0] != "t":
        raise ValueError("damaged code")
    d = {"iran": f[1], "itun": f[2], "ftun": f[3], "port": int(f[4]), "token": f[5], "mode": f[6],
         "probe": int(f[7]), "ports": f[8].replace(",", " ")}
    if not (valid_ip(d["iran"]) and valid_ip(d["itun"]) and valid_ip(d["ftun"])
            and re.fullmatch(r"[0-9a-f]{32}", d["token"]) and 0 < d["port"] < 65536 and d["mode"] in ("a", "p")):
        raise ValueError("damaged code")
    return d


def recv_line(sock, limit=1 << 20):
    buf = b""
    while not buf.endswith(b"\n"):
        ch = sock.recv(1)
        if not ch:
            break
        buf += ch
        if len(buf) > limit:
            raise ValueError("line too long")
    return buf.decode(errors="replace").strip()


class TestServer:
    def __init__(self, tid, status_file=None, timeout=900, quiet=False):
        self.t = get_tunnel(tid)
        if not self.t:
            die(f"Unknown tunnel {tid}")
        self.g = load_global()
        if self.g["role"] != "iran":
            die("Run the test server on the Iran server.")
        if iface_addrs().get(self.t["local_tun"]) != self.t["iface"]:
            die(f"Tunnel {tid} is not running on this server (start the service first).")
        self.status_file = status_file
        self.timeout = timeout
        self.quiet = quiet
        self.token = secrets.token_hex(16)
        self.done = threading.Event()
        self.result = None
        self.rules = []

    def write_status(self, **kw):
        if not self.status_file:
            return
        data = {"tunnel": self.t["id"], "updated": int(time.time())}
        data.update(kw)
        tmp = self.status_file + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f)
        os.replace(tmp, self.status_file)

    def pick_probe(self):
        reserved = set()
        for x in (self.g["ssh_port"] + " " + self.g["exclude_tcp"] + " " + self.g["exclude_udp"] + " " + panel_port()).split():
            if x.isdigit():
                reserved.add(int(x))
        while True:
            p = 30000 + secrets.randbelow(30000)
            if p not in reserved:
                return p

    def add_rules(self, port):
        for proto in ("tcp", "udp"):
            rule = ["-i", self.t["iface"], "-s", self.t["peer_tun"], "-d", self.t["local_tun"], "-p", proto,
                    "--dport", str(port), "-m", "comment", "--comment", "sutaw-test", "-j", "ACCEPT"]
            r = subprocess.run(["iptables", "-w", "10", "-I", C_INPUT, "1"] + rule, capture_output=True, text=True)
            if r.returncode != 0:
                self.del_rules()
                die("Cannot open the test port (is the tunnel service running?): " + r.stderr.strip())
            self.rules.append(rule)

    def del_rules(self):
        for rule in self.rules:
            subprocess.run(["iptables", "-w", "10", "-D", C_INPUT] + rule, capture_output=True)
        self.rules = []

    def run(self):
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        udp = None
        for _ in range(20):
            tcp.bind((self.t["local_tun"], 0))
            port = tcp.getsockname()[1]
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                udp.bind((self.t["local_tun"], port))
                break
            except OSError:
                udp.close()
                tcp.close()
                tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp.listen(32)
        tcp.settimeout(1)
        self.port = port
        self.add_rules(port)
        mode = "a" if self.t["ports"] == "all" else "p"
        probe = self.pick_probe()
        code = make_test_code(self.g["public_ip"], self.t["local_tun"], self.t["peer_tun"], port, self.token,
                              mode, probe, "" if mode == "a" else self.t["ports"])
        self.code = code
        self.write_status(state="waiting", code=code, started=int(time.time()), expires=int(time.time()) + self.timeout)
        if not self.quiet:
            print(f"\n{BOLD}Live test for tunnel {self.t['id']}{RESET} ({self.t['name']}) -> {self.t['peer']}")
            print(f"Run this on the Foreign server ({self.t['peer']}):\n")
            print(f"  {GREEN}sudo bash sutaw-gre.sh test {code}{RESET}\n")
            print(f"{DIM}Or open the menu there, choose 'Live tunnel test' and paste:{RESET}\n  {code}\n")
            print(f"Waiting for the Foreign server (up to {self.timeout // 60} min, Ctrl+C to cancel)...")
        threading.Thread(target=self.udp_loop, args=(udp,), daemon=True).start()
        deadline = time.time() + self.timeout
        try:
            while not self.done.is_set() and time.time() < deadline:
                try:
                    conn, _ = tcp.accept()
                except socket.timeout:
                    continue
                threading.Thread(target=self.handle, args=(conn,), daemon=True).start()
        finally:
            self.del_rules()
            tcp.close()
        if self.result is None:
            self.write_status(state="expired", code=code)
            if not self.quiet:
                warn("No test result received before timeout.")
            return 1
        self.write_status(state="done", code=code, result=self.result)
        if not self.quiet:
            print_report(self.result, title="Result reported by the Foreign server")
        return 0 if self.result.get("verdict") != "fail" else 2

    def udp_loop(self, udp):
        tok = self.token.encode()
        while not self.done.is_set():
            try:
                data, addr = udp.recvfrom(2048)
            except OSError:
                return
            if data.startswith(tok) and addr[0] == self.t["peer_tun"]:
                udp.sendto(data, addr)

    def handle(self, conn):
        conn.settimeout(120)
        try:
            if recv_line(conn) != "AUTH " + self.token:
                return
            conn.sendall(b"OK\n")
            self.write_status(state="running", code=self.code)
            while True:
                line = recv_line(conn)
                if not line:
                    return
                if line == "PING":
                    conn.sendall(b"PONG\n")
                elif line.startswith("DL "):
                    secs = min(max(float(line[3:]), 1), 15)
                    chunk = os.urandom(65536)
                    end = time.time() + secs
                    while time.time() < end:
                        conn.sendall(chunk)
                    return
                elif line == "UL":
                    total, start = 0, time.time()
                    while True:
                        b = conn.recv(262144)
                        if not b:
                            break
                        total += len(b)
                    conn.sendall(f"RX {total} {time.time() - start:.3f}\n".encode())
                    return
                elif line.startswith("RESULT "):
                    self.result = json.loads(line[7:])
                    conn.sendall(b"BYE\n")
                    self.done.set()
                    return
                else:
                    return
        except (OSError, ValueError):
            pass
        finally:
            conn.close()


class TestClient:
    def __init__(self, code, as_json=False):
        try:
            self.c = parse_test_code(code)
        except Exception:
            die("Invalid or damaged test code. Copy the whole code from the Iran server.")
        self.as_json = as_json
        self.checks = []
        self.metrics = {}

    def step(self, name, status, detail=""):
        self.checks.append({"name": name, "status": status, "detail": detail})
        if self.as_json:
            print(json.dumps({"step": self.checks[-1]}), flush=True)
        else:
            icon = {"ok": GREEN + "✔", "warn": YELLOW + "!", "fail": RED + "✘", "skip": DIM + "-"}[status]
            print(f"  {icon}{RESET} {name:<34} {DIM}{detail}{RESET}")

    def connect(self):
        s = socket.create_connection((self.c["itun"], self.c["port"]), timeout=6)
        s.settimeout(20)
        s.sendall(f"AUTH {self.c['token']}\n".encode())
        if recv_line(s) != "OK":
            s.close()
            raise OSError("authentication rejected")
        return s

    def run(self):
        c = self.c
        if not self.as_json:
            print(f"\n{BOLD}SUTAW-Gre live tunnel test{RESET}  Iran {c['iran']}  ({c['ftun']} -> {c['itun']})\n")
        addrs = iface_addrs()
        iface = addrs.get(c["ftun"])
        my_pub = None
        if not iface:
            self.step("Tunnel interface on this server", "fail", f"{c['ftun']} not found; run 'join' with the code from Iran first")
            return self.finish()
        mtu = read_int(f"/sys/class/net/{iface}/mtu") or 1476
        self.step("Tunnel interface on this server", "ok", f"{iface} {c['ftun']} MTU {mtu}")
        self.metrics["iface_mtu"] = mtu
        for ip, ifc in addrs.items():
            if ifc != iface and not ip.startswith("127.") and valid_ip(ip) and not ipaddress.IPv4Address(ip).is_private:
                my_pub = my_pub or ip

        p = ping_stats(c["itun"], count=20, interval=0.2, iface=iface)
        self.metrics.update({"ping_loss": p["loss"], "ping_avg": p["avg"], "ping_jitter": p["jitter"],
                             "ping_min": p["min"], "ping_max": p["max"]})
        if p["avg"] is None:
            self.step("Tunnel ping (ICMP)", "fail", "no reply through the tunnel")
        else:
            st = "ok" if p["loss"] <= 2 else "warn"
            self.step("Tunnel ping (ICMP)", st, f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")

        try:
            ctl = self.connect()
        except OSError as e:
            self.step("TCP through tunnel", "fail", f"cannot reach Iran test service: {e}")
            return self.finish()
        rtts = []
        try:
            for _ in range(20):
                t0 = time.perf_counter()
                ctl.sendall(b"PING\n")
                if recv_line(ctl) != "PONG":
                    break
                rtts.append((time.perf_counter() - t0) * 1000)
        except OSError:
            pass
        if rtts:
            self.metrics["tcp_rtt"] = statistics.mean(rtts)
            self.metrics["tcp_jitter"] = statistics.pstdev(rtts)
            self.step("TCP through tunnel", "ok", f"rtt {self.metrics['tcp_rtt']:.1f} ms  jitter {self.metrics['tcp_jitter']:.1f} ms")
        else:
            self.step("TCP through tunnel", "fail", "no response")
        self.ctl = ctl

        self.udp_test()
        self.mtu_test(iface, mtu)
        self.speed_test()
        self.public_path_test()
        return self.finish()

    def udp_test(self):
        n = 200
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u.settimeout(0.05)
        got, rtts, sent_at = set(), [], {}
        tok = self.c["token"].encode()
        for i in range(n):
            sent_at[i] = time.perf_counter()
            u.sendto(tok + b"%08d" % i, (self.c["itun"], self.c["port"]))
            self._udp_drain(u, tok, got, rtts, sent_at)
            time.sleep(0.004)
        end = time.time() + 1.5
        while time.time() < end and len(got) < n:
            self._udp_drain(u, tok, got, rtts, sent_at)
        u.close()
        loss = 100.0 * (n - len(got)) / n
        self.metrics["udp_loss"] = loss
        self.metrics["udp_rtt"] = statistics.mean(rtts) if rtts else None
        if not got:
            self.step("UDP through tunnel", "fail", "no UDP echo received")
        else:
            self.step("UDP through tunnel", "ok" if loss <= 2 else "warn",
                      f"loss {loss:.1f}%  rtt {self.metrics['udp_rtt']:.1f} ms  ({len(got)}/{n})")

    @staticmethod
    def _udp_drain(u, tok, got, rtts, sent_at):
        while True:
            try:
                data, _ = u.recvfrom(2048)
            except (socket.timeout, BlockingIOError):
                return
            if data.startswith(tok) and len(data) == len(tok) + 8:
                i = int(data[len(tok):])
                if i not in got:
                    got.add(i)
                    rtts.append((time.perf_counter() - sent_at[i]) * 1000)

    def mtu_test(self, iface, mtu):
        lo, hi, best = 576, mtu, 0
        while lo <= hi:
            mid = (lo + hi) // 2
            r = subprocess.run(["ping", "-4", "-n", "-I", iface, "-M", "do", "-s", str(mid - 28), "-c", "1", "-W", "1",
                                self.c["itun"]], capture_output=True)
            if r.returncode == 0:
                best, lo = mid, mid + 1
            else:
                hi = mid - 1
        self.metrics["path_mtu"] = best
        if best == 0:
            self.step("Path MTU", "warn", "DF probes failed (ICMP may be filtered)")
        elif best < mtu:
            self.step("Path MTU", "warn", f"{best} bytes < interface MTU {mtu}; set MTU {best} on both servers")
        else:
            self.step("Path MTU", "ok", f"{best} bytes (full size)")

    def _stream(self, kind, secs, results, idx):
        try:
            s = self.connect()
            if kind == "dl":
                s.sendall(f"DL {secs}\n".encode())
                total, start = 0, None
                while True:
                    b = s.recv(262144)
                    if not b:
                        break
                    if start is None:
                        start = time.perf_counter()
                    total += len(b)
                results[idx] = (total, time.perf_counter() - (start or time.perf_counter()))
            else:
                s.sendall(b"UL\n")
                chunk = os.urandom(65536)
                end = time.time() + secs
                while time.time() < end:
                    s.sendall(chunk)
                s.shutdown(socket.SHUT_WR)
                line = recv_line(s).split()
                results[idx] = (int(line[1]), float(line[2])) if len(line) == 3 and line[0] == "RX" else (0, 1)
            s.close()
        except (OSError, ValueError, IndexError):
            results[idx] = (0, 1)

    def speed(self, kind, secs=5, streams=4):
        results = [None] * streams
        th = [threading.Thread(target=self._stream, args=(kind, secs, results, i)) for i in range(streams)]
        for t in th:
            t.start()
        for t in th:
            t.join(secs + 25)
        total = sum(r[0] for r in results if r)
        dur = max([r[1] for r in results if r and r[0]] or [secs])
        return total * 8 / max(dur, 0.001) / 1e6

    def speed_test(self):
        dl = self.speed("dl")
        ul = self.speed("ul")
        self.metrics["download_mbps"], self.metrics["upload_mbps"] = dl, ul
        for name, v in (("Speed Iran -> Foreign", dl), ("Speed Foreign -> Iran", ul)):
            st = "fail" if v <= 0.05 else ("warn" if v < 5 else "ok")
            self.step(name, st, f"{v:.1f} Mbit/s (4 TCP streams, inside tunnel)")

    def _probe_listen(self, port):
        """Bind TCP+UDP on a foreign port. Returns (tcp, udp) or None if the port is taken by a service."""
        t = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            t.bind(("0.0.0.0", port))
        except OSError:
            t.close()
            return None
        t.listen(4)
        t.settimeout(6)
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            u.bind(("0.0.0.0", port))
            u.settimeout(4)
        except OSError:
            u.close()
            u = None
        return t, u

    def _path_via_listener(self, iran_port, lst):
        t, u = lst
        nonce = secrets.token_hex(8).encode()
        tcp_ok = udp_ok = False
        box = {}

        def acceptor():
            try:
                conn, addr = t.accept()
                conn.settimeout(5)
                box["data"] = conn.recv(64)
                box["src"] = addr[0]
                conn.sendall(b"ACK" + box["data"])
                conn.close()
            except OSError:
                pass
        th = threading.Thread(target=acceptor, daemon=True)
        th.start()
        try:
            s = socket.create_connection((self.c["iran"], iran_port), timeout=6)
            s.settimeout(5)
            s.sendall(nonce)
            tcp_ok = s.recv(64) == b"ACK" + nonce
            s.close()
        except OSError:
            pass
        th.join(7)
        t.close()
        if u:
            try:
                c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                c.sendto(nonce, (self.c["iran"], iran_port))
                data, _ = u.recvfrom(64)
                udp_ok = data == nonce
                c.close()
            except OSError:
                pass
            u.close()
        return tcp_ok, udp_ok

    def public_path_test(self):
        """Real user path: Internet -> Iran public IP:port -> tunnel -> this server."""
        c = self.c
        results = []
        if c["mode"] == "a":
            targets = [(c["probe"], c["probe"])]
        else:
            targets = []
            for spec in c["ports"].split():
                m = re.fullmatch(r"(\d+)-(\d+)", spec) or re.fullmatch(r"(\d+)", spec)
                if m:
                    targets.append((int(m.group(1)), int(m.group(1))))
                else:
                    a, b = spec.split(":")
                    targets.append((int(a), int(b)))
            targets = targets[:8]
        any_ok = False
        for iran_port, fport in targets:
            lst = self._probe_listen(fport)
            label = f"Public path {c['iran']}:{iran_port}" + (f" -> :{fport}" if fport != iran_port else "")
            if lst is None:
                try:
                    s = socket.create_connection((c["iran"], iran_port), timeout=6)
                    s.close()
                    any_ok = True
                    self.step(label, "ok", f"reaches your service on port {fport} (TCP)")
                    results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": True, "udp": None, "service": True})
                except OSError as e:
                    self.step(label, "fail", f"service on :{fport} not reachable via Iran ({e.__class__.__name__})")
                    results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": False, "udp": None, "service": True})
                continue
            tcp_ok, udp_ok = self._path_via_listener(iran_port, lst)
            any_ok = any_ok or tcp_ok
            note = "" if c["mode"] == "a" else f"  {DIM if TTY else ''}(no service is listening on :{fport} yet){RESET if TTY else ''}"
            st = "ok" if tcp_ok and udp_ok else ("warn" if tcp_ok or udp_ok else "fail")
            self.step(label, st, f"TCP {'ok' if tcp_ok else 'FAIL'}  UDP {'ok' if udp_ok else 'FAIL'}{note}")
            results.append({"iran_port": iran_port, "foreign_port": fport, "tcp": tcp_ok, "udp": udp_ok, "service": False})
        self.metrics["public_paths"] = results
        self.metrics["public_ok"] = any_ok

    def finish(self):
        fails = [x for x in self.checks if x["status"] == "fail"]
        warns = [x for x in self.checks if x["status"] == "warn"]
        verdict = "fail" if fails else ("warn" if warns else "ok")
        result = {"verdict": verdict, "checks": self.checks, "metrics": self.metrics, "time": int(time.time()),
                  "foreign_tun": self.c["ftun"]}
        ctl = getattr(self, "ctl", None)
        if ctl is not None:
            ctl.close()
            # Fresh connection: the first one may have idled out during the speed/path tests.
            for _ in range(3):
                try:
                    s = self.connect()
                    s.sendall(("RESULT " + json.dumps(result) + "\n").encode())
                    if recv_line(s) == "BYE":
                        s.close()
                        break
                    s.close()
                except (OSError, ValueError):
                    time.sleep(1)
        if self.as_json:
            print(json.dumps(result))
        else:
            print_verdict(result)
        return 0 if verdict != "fail" else 2


def print_report(result, title):
    print(f"\n{BOLD}{title}{RESET}")
    for ch in result.get("checks", []):
        icon = {"ok": GREEN + "✔", "warn": YELLOW + "!", "fail": RED + "✘"}.get(ch["status"], DIM + "-")
        print(f"  {icon}{RESET} {ch['name']:<34} {DIM}{ch.get('detail', '')}{RESET}")
    print_verdict(result)


def print_verdict(result):
    v = result.get("verdict")
    if v == "ok":
        print(f"\n  {GREEN}{BOLD}RESULT: TUNNEL WORKS ✔{RESET}  everything passed.\n")
    elif v == "warn":
        print(f"\n  {YELLOW}{BOLD}RESULT: TUNNEL WORKS, WITH WARNINGS{RESET}  see the '!' lines above.\n")
    else:
        print(f"\n  {RED}{BOLD}RESULT: TUNNEL DOES NOT WORK ✘{RESET}  see the '✘' lines above.\n")


def engine_connected(name, folder="/run/backpack"):
    """What a BackPack engine says about its control connection, asked on its local status socket."""
    try:
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(3)
            sock.connect(f"{folder}/{name}.sock")
            sock.sendall(b'{"op":"status"}\n')
            with sock.makefile("rb") as f:
                answer = json.loads(f.readline())
        return bool(answer["ok"] and answer["body"]["connected"])
    except (OSError, ValueError, KeyError, TypeError):
        return False
