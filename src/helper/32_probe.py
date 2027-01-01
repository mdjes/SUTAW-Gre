# ------------------------------------------------------------------ probes: measure another tunnel type next to the live one
PROBE_PORT = 7421
PROBE_MAX_BYTES = 64 << 20
POLICIES = {  # weight of speed, latency, stability
    "balanced": (0.4, 0.25, 0.35), "speed": (0.75, 0.05, 0.2), "latency": (0.1, 0.65, 0.25), "stability": (0.1, 0.1, 0.8), "secure": (0.4, 0.25, 0.35)}


def probe_net(t):
    """Inner addresses (this end, other end) of a tunnel's probe; the same rule as load_probe in the CLI."""
    _, b, c, d = (int(x) for x in t["local_tun"].split("."))
    idx = c + (256 if b == 201 else 0)
    net = f"10.{202 + idx // 256}.{idx % 256}"
    return f"{net}.{d}", f"{net}.{3 - d}"


class ProbeServer:
    """Counts or sends bytes for the speed test of one probe. Bound to the probe address, which only the peer can reach.

    A forwarding tunnel runs one for good on its Foreign end (idle=None), where it also echoes the health checks.
    """

    def __init__(self, addr, port=PROBE_PORT, idle=120):
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((addr, port))
        self.sock.listen(32)
        self.sock.settimeout(idle)
        threading.Thread(target=self.run, daemon=True).start()

    def close(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)  # wakes the thread waiting in accept, which frees the port
        except OSError:
            pass
        self.sock.close()

    def run(self):
        try:
            while True:
                c, _ = self.sock.accept()
                threading.Thread(target=self.serve, args=(c,), daemon=True).start()
        except OSError:
            self.sock.close()

    @staticmethod
    def serve(c):
        with c:
            try:
                c.settimeout(20)
                kind = c.recv(1)
                if kind == b"E":
                    while (b := c.recv(4096)):
                        c.sendall(b)
                elif kind == b"D":
                    pump_send(c, 12)
                elif kind == b"U":
                    pump_recv(c, 20)
                elif kind == b"V":   # the same, for paths that close both ways at once (port forwarding)
                    pump_recv(c, 20, until=b"\x01")
            except OSError:
                pass


def pump_send(sock, secs, mark=None):
    """Send until the time or the byte limit is reached; the end is a half-close, or `mark` on a forwarded path."""
    block, sent, end = b"\0" * 65536, 0, time.time() + secs
    while time.time() < end and sent < PROBE_MAX_BYTES:
        sock.sendall(block)
        sent += len(block)
    if mark:
        sock.sendall(mark)
    else:
        sock.shutdown(socket.SHUT_WR)
    return sent


def pump_recv(sock, secs, until=None):
    """Receive until the other end stops (or sends `until`); returns bits per second."""
    got, start, last, end = 0, None, None, time.time() + secs
    while time.time() < end:
        b = sock.recv(262144)
        if not b:
            break
        last = time.time()
        start = start or last
        got += len(b)
        if until and until in b:
            break
    span = (last - start) if start else 0
    bps = got * 8 / span if span > 0.02 else None
    try:
        sock.sendall(json.dumps({"bps": bps}).encode())
    except OSError:
        pass
    return bps


def echo_server(port):
    """The Foreign end of a forwarding tunnel: speed tests and echoes on TCP, echoes on UDP. Loopback only."""
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.bind(("127.0.0.1", port))
    server = ProbeServer("127.0.0.1", port, idle=None)
    try:
        while True:
            data, who = udp.recvfrom(2048)
            udp.sendto(data, who)
    finally:
        server.close()


def probe_speed(addr, kind, secs, port=PROBE_PORT):
    """Measured by the receiving end. kind D: other end -> here, U (V through a forwarder): here -> other end."""
    with socket.create_connection((addr, port), timeout=8) as s:
        s.settimeout(secs + 15)
        s.sendall(kind.encode())
        if kind == "D":
            got, start, end = 0, None, time.time() + secs + 1
            while time.time() < end:
                b = s.recv(262144)
                if not b:
                    break
                start = start or time.time()
                got += len(b)
            span = time.time() - start if start else 0
            return got * 8 / span if span > 0.02 else None
        pump_send(s, secs, b"\x01" if kind == "V" else None)
        return json.loads(s.recv(200).decode() or "{}").get("bps")


def cpu_times():
    try:
        with open("/proc/stat") as f:
            v = [int(x) for x in f.readline().split()[1:9]]
        return sum(v), v[3] + v[4]
    except (OSError, ValueError, IndexError):
        return None


def cpu_percent(a, b):
    if not a or not b or b[0] <= a[0]:
        return None
    return 100.0 * (1 - (b[1] - a[1]) / (b[0] - a[0]))


def system_info():
    """Load, memory, disk and connection tracking of this server."""
    info = {"hostname": socket.gethostname(), "version": HELPER_VERSION, "cpus": os.cpu_count() or 1, "kernel": os.uname().release, "arch": os.uname().machine}
    try:
        info["os"] = parse_kv("/etc/os-release").get("PRETTY_NAME", "")
        with open("/proc/uptime") as f:
            info["uptime"] = int(float(f.read().split()[0]))
        with open("/proc/loadavg") as f:
            info["load"] = float(f.read().split()[0])
        with open("/proc/meminfo") as f:
            mem = {k: int(v.split()[0]) for k, v in (line.split(":", 1) for line in f)}
        info["mem_total"] = mem.get("MemTotal", 0) * 1024
        info["mem_used"] = (mem.get("MemTotal", 0) - mem.get("MemAvailable", 0)) * 1024
        d = os.statvfs("/")
        info["disk"] = 100.0 * (d.f_blocks - d.f_bavail) / (d.f_blocks or 1)
    except (OSError, ValueError, IndexError):
        pass
    used, top = read_int("/proc/sys/net/netfilter/nf_conntrack_count"), read_int("/proc/sys/net/netfilter/nf_conntrack_max")
    if used is not None and top:
        info["conntrack"], info["conntrack_max"] = used, top
    return info


def forward_connections(t):
    """Open TCP connections on the forwarded ports of a forwarding tunnel (Iran end)."""
    ports = set()
    for spec in ([] if t["ports"] == "all" else t["ports"].split()):
        m = re.fullmatch(r"(\d+)(?:([-:])(\d+))?", spec)
        if m:
            ports.update(range(int(m.group(1)), int(m.group(3)) + 1) if m.group(2) == "-" else [int(m.group(1))])
    try:
        rows = subprocess.run(["ss", "-Htn", "state", "established"], capture_output=True, text=True, timeout=10).stdout.splitlines()
        return sum(int(row.split()[2].rsplit(":", 1)[1]) in ports for row in rows)
    except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
        return 0


def tunnel_connections(tunnels):
    """Tracked connections per tunnel id, or None when the kernel does not list them. These are connections, not users."""
    if not os.path.exists("/proc/net/nf_conntrack"):
        return None
    res = {}
    for t in tunnels:
        a, b = re.escape(t["local_tun"]), re.escape(t["peer_tun"])
        r = subprocess.run(["grep", "-cE", f"src=({a} dst={b}|{b} dst={a}) ", "/proc/net/nf_conntrack"], capture_output=True, text=True)
        # Our own pings add one or two entries.
        res[t["id"]] = forward_connections(t) if forward_info(t["iface"]) else int(r.stdout.strip() or 0)
    return res


def rank(results, policy):
    """Order measured types by a policy. Adds a 0-100 score to every result that connected."""
    ws, wl, wt = POLICIES.get(policy, POLICIES["balanced"])
    good = [r for r in results if r["ok"] and (policy != "secure" or PROTOCOLS[r["type"]]["enc"])]

    def speed(r):
        return min(r["down"], r["up"]) if r.get("down") and r.get("up") else None
    top = max([speed(r) or 0 for r in good] or [0])
    fast = min([r["rtt"] for r in good if r["rtt"]] or [1])
    for r in results:
        r["score"] = None
    for r in good:
        stable = max(0.0, 1 - (r["loss"] or 0) / 20 - (r["jitter"] or 0) / 60)
        sp = (speed(r) or 0) / top if top else 1
        # A few milliseconds more on a long path are not a real difference.
        r["score"] = round(100 * (ws * sp + wl * min(1, (fast + 5) / (r["rtt"] + 5)) + wt * stable))
    return sorted(good, key=lambda r: -r["score"])
