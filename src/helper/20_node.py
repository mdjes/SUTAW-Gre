def warn(msg):
    print(f"{YELLOW}[!]{RESET} {msg}", file=sys.stderr)


def die(msg):
    print(f"{RED}[x]{RESET} {msg}", file=sys.stderr)
    sys.exit(1)


# ------------------------------------------------------------------ invite redemption
def pinned_request(host, port, fp, path, obj, headers=None, timeout=240, connect_timeout=15, ca=None):
    """POST JSON over TLS to a panel whose certificate SHA-256 is pinned by the join code. Raises on any failure."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # verified below by pinned SHA-256 fingerprint from the code
    body = json.dumps(obj).encode()
    extra = "".join(f"{k}: {v}\r\n" for k, v in (headers(body) if headers else {}).items())
    with socket.create_connection((host, int(port)), timeout=connect_timeout) as raw:
        with ctx.wrap_socket(raw) as s:
            if not hmac.compare_digest(hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest(), fp):
                raise RuntimeError("Panel certificate does not match the code (possible interception).")
            s.settimeout(timeout)
            s.sendall(f"POST {path} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\n{extra}"
                      f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)
            data = b""
            while True:
                b = s.recv(65536)
                if not b:
                    break
                data += b
    try:
        res = json.loads(data.partition(b"\r\n\r\n")[2].decode())
    except ValueError:
        raise RuntimeError("Unexpected response from panel.") from None
    if not res.get("ok"):
        raise RuntimeError("Panel refused: " + str(res.get("error", "unknown error")))
    return res


def pinned_post(host, port, fp, path, obj):
    try:
        return pinned_request(host, port, fp, path, obj)
    except (OSError, RuntimeError) as e:
        die(str(e))


def redeem_iran(foreign, port, token, fp, my_ip, used):
    """Iran node registers with a master panel on a Foreign server."""
    res = pinned_post(foreign, port, fp, "/api/redeem-node", {"token": token, "ip": my_ip,
                      "used": [x for x in used.split(",") if x]})
    for k in ("itun", "ftun"):
        if not valid_ip(str(res.get(k, ""))):
            die("Master panel returned invalid addresses.")
    if not re.fullmatch(r"[0-9a-f]{64}", str(res.get("agent_token", ""))):
        die("Master panel returned an invalid token.")
    name = re.sub(r"[^\w.\-]", "_", str(res.get("name", "")))[:40] or "master"
    ttype = res.get("type") if res.get("type") in TYPES else "gre"
    udp = str(res.get("udp_port") or "")
    print(res["itun"], res["ftun"], res["agent_token"], name, ttype, udp if udp.isdigit() else "")


def sign(token, ts, nonce, body):
    return hmac.new(bytes.fromhex(token), f"{ts}\n{nonce}\n".encode() + body, hashlib.sha256).hexdigest()


def agent_call(t, cmd, timeout=30, **kw):
    """Master (Foreign) -> Iran node agent, over the tunnel, HMAC-signed with the tunnel's agent token."""
    body = json.dumps(dict(kw, cmd=cmd)).encode()
    ts, nonce = str(int(time.time())), secrets.token_hex(12)
    req = (f"POST /agent HTTP/1.1\r\nHost: {t['peer_tun']}\r\nContent-Type: application/json\r\n"
           f"X-TS: {ts}\r\nX-Nonce: {nonce}\r\nX-Sig: {sign(t['agent_token'], ts, nonce, body)}\r\n"
           f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n").encode() + body
    with socket.create_connection((t["peer_tun"], AGENT_PORT), timeout=8, source_address=(t["local_tun"], 0)) as s:
        s.settimeout(timeout)
        s.sendall(req)
        data = b""
        while True:
            b = s.recv(65536)
            if not b:
                break
            data += b
    _, _, payload = data.partition(b"\r\n\r\n")
    res = json.loads(payload.decode() or "{}")
    if not res.get("ok"):
        raise RuntimeError(res.get("error") or "سرور مقابل بدون توضیح رد کرد")
    return res


def cli_run(*args, timeout=240):
    r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout, env=dict(os.environ, TERM="dumb"))
    msg = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + "\n" + r.stderr).strip()
    if r.returncode and not msg:
        msg = f"[x] {args[0]} failed with exit code {r.returncode} and printed nothing"
    return r.returncode, r.stdout.strip(), msg


def telegram_send(token, chat, text, timeout=10):
    data = urllib.parse.urlencode({"chat_id": chat, "text": text, "disable_web_page_preview": "true"}).encode()
    try:
        with urllib.request.urlopen(f"{TG_API}/bot{token}/sendMessage", data, timeout=timeout) as r:
            return bool(json.load(r).get("ok"))
    except urllib.error.HTTPError as e:
        # Telegram answered: a wrong token or chat id is a settings mistake, not a network problem.
        try:
            why = json.load(e).get("description", "")
        except ValueError:
            why = ""
        raise ValueError(f"Telegram: {why or e.code}") from None


def spawn_cli(*args):
    """Start a CLI action that may restart this very service, detached from it."""
    subprocess.Popen([CLI] + list(args), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def supported_types():
    """(usable now, usable after installing packages)"""
    try:
        d = json.loads(subprocess.run([CLI, "types-json"], capture_output=True, text=True, timeout=60).stdout)
        return [x for x in TYPES if x in d["ready"]], [x for x in TYPES if x in d["installable"]]
    except (ValueError, KeyError, OSError, subprocess.TimeoutExpired):
        return [], []


def run_test_client(code, on_update, on_start=None):
    """Run the live-test client and report each finished step: on_update(steps, result, error)."""
    steps, result = [], None
    p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testclient", code, "--json"],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if on_start:
        on_start(p)
    killer = threading.Timer(240, p.kill)
    killer.start()
    try:
        for line in p.stdout:
            if not line.startswith("{"):
                continue
            d = json.loads(line)
            if "step" in d:
                steps.append(d["step"])
                on_update(steps, None, None)
            else:
                result = d
        err = re.sub(r"\x1b\[[0-9;]*m", "", p.stderr.read()).strip()
        p.wait()
    finally:
        killer.cancel()
    on_update(steps, result, None if result else (err or "test client stopped"))


class Node:
    """Node side: keeps an outbound HTTPS link to the master panel for every tunnel that has a control address.

    The link does not run through the tunnel, so a blocked tunnel can still be diagnosed and repaired.
    """
    HOLD = 12

    def __init__(self):
        self.lock = threading.Lock()
        self.threads = {}
        self.tests, self.test_procs = {}, {}
        self.jobs = {}
        self.probes = {}
        self.sys, self.sys_at, self.cpu = {}, 0, None
        self.types, self.installable = supported_types()

    def handle(self, t, req):
        cmd = req.get("cmd")
        role = load_global()["role"]
        if cmd == "status":
            return {"version": HELPER_VERSION, "ports": t["ports"], "public_ip": load_global()["public_ip"],
                    "hostname": socket.gethostname()}
        if cmd == "set_ports":
            ports = str(req.get("ports", "")).strip()
            rc, _, msg = cli_run("tunnel-set-ports", str(t["id"]), ports, "--check")
            if rc != 0:
                raise ValueError(re.sub(r"^Tunnel \d+: ", "", last_error(msg)))
            self.later("tunnel-set-ports", str(t["id"]), ports)
            return {}
        if cmd == "set_ctrl":
            rc, _, msg = cli_run("tunnel-set", str(t["id"]), "--ctrl", str(req.get("ctrl", "")))
            if rc != 0:
                raise ValueError(last_error(msg))
            return {}
        if cmd == "repair":
            self.later("tunnel-set", str(t["id"]), "--mtu", t["mtu"])
            return {}
        if cmd == "prepare":
            self.prepare(t["id"], [x for x in req.get("types") or [] if x in TYPES])
            return {}
        if cmd == "probe_up":
            self.probe_down(t)
            rc, _, msg = cli_run("probe-up", str(t["id"]), str(req.get("type", "")), timeout=60)
            if rc != 0:
                raise ValueError(last_error(msg))
            if not is_forward(req.get("type")):   # a forwarding tunnel brings its own
                self.probes[t["id"]] = ProbeServer(probe_net(t)[0])
            return {}
        if cmd == "probe_down":
            self.probe_down(t)
            return {}
        if cmd == "nettool":
            return run_nettool(str(req.get("tool", "")), req.get("host"), int(req.get("port") or 0))
        if cmd == "remove":
            self.later("tunnel-del", str(t["id"]), "--yes")
            return {}
        if cmd == "update":
            spawn_cli("update", "--yes")
            return {}
        if cmd == "acme":
            code, head, data = acme_http("HEAD" if req.get("method") == "HEAD" else "POST" if req.get("body") else "GET", str(req.get("url", "")), str(req["body"]).encode() if req.get("body") else None)
            return {"code": code, "headers": head, "data": base64.b64encode(data).decode()}
        if cmd == "telegram":
            return {"sent": telegram_send(str(req.get("token", "")), str(req.get("chat", "")), str(req.get("text", ""))[:3500])}
        if cmd == "test_start" and role == "iran":
            return {"code": start_test_server(t["id"])}
        if cmd == "test_run" and role == "foreign":
            code = str(req.get("code", ""))
            if parse_test_code(code)["itun"] != t["peer_tun"]:
                raise ValueError("test code is for another tunnel")
            with self.lock:
                # The panel runs one test at a time, so a running one was left behind by a panel restart.
                old = self.test_procs.pop(t["id"], None)
                if old:
                    old.kill()
                self.tests[t["id"]] = {"state": "running", "steps": [], "code": code}
            threading.Thread(target=self.run_test, args=(t["id"], code), daemon=True).start()
            return {}
        raise ValueError("unknown command")

    @staticmethod
    def later(*args):
        # Changes restart the tunnel (possibly this very connection), so they run after the reply is sent.
        def go():
            time.sleep(1.5)
            cli_run(*args)
        threading.Thread(target=go, daemon=True).start()

    def probe_down(self, t):
        srv = self.probes.pop(t["id"], None)
        if srv:
            srv.close()
        cli_run("probe-down", str(t["id"]), timeout=60)

    def prepare(self, tid, types):
        """Install what the given types need. Takes minutes on a slow mirror, so the master follows it in the reports."""
        job = self.jobs.get(tid)
        if job and job["state"] == "running":
            return
        job = self.jobs[tid] = {"state": "running", "errors": {}}

        def go():
            for x in types:
                try:
                    rc, _, msg = cli_run("type-install", x, timeout=900)
                    if rc != 0:
                        job["errors"][x] = last_error(msg)
                except Exception as e:
                    job["errors"][x] = str(e)
            self.types, self.installable = supported_types()
            job["state"] = "done"
        threading.Thread(target=go, daemon=True).start()

    def system(self):
        if time.time() - self.sys_at > 10:
            now = cpu_times()
            self.sys = dict(system_info(), cpu=cpu_percent(self.cpu, now))
            self.cpu, self.sys_at = now, time.time()
        return self.sys

    def run_test(self, tid, code):
        def update(steps, result, error):
            state = "done" if result else "error" if error else "running"
            with self.lock:
                if self.tests.get(tid, {}).get("code") == code:    # not replaced by a newer test
                    self.tests[tid] = {"state": state, "steps": list(steps), "result": result, "error": error, "code": code}

        def started(p):
            with self.lock:
                if self.tests.get(tid, {}).get("code") == code:
                    self.test_procs[tid] = p
                else:
                    p.kill()
        try:
            run_test_client(code, update, started)
        except Exception as e:
            update([], None, str(e))

    def report(self, t):
        c = iface_counters(t["iface"])
        test = self.tests.get(t["id"])
        return {"version": HELPER_VERSION, "hostname": socket.gethostname(), "types": self.types, "installable": self.installable,
                "sys": self.system(), "job": self.jobs.get(t["id"]), "dial": t["dial"], "domain": t["domain"], "tune": t["tune"], "via": t["via"],
                "type": t["type"], "udp_port": t["udp_port"], "mtu": t["mtu"], "ports": t["ports"],
                "iface": c["rx_bytes"] is not None, "counters": c, "iface_mtu": read_int(f"/sys/class/net/{t['iface']}/mtu"),
                "listen": listening_ports(is_forward(t["type"])) if load_global()["role"] == "foreign" else None,
                "test": {k: v for k, v in test.items() if k != "code"} if test else None}

    def reconcile(self, t, want, memo):
        """The master's settings win: bring this end to the same type, UDP port and MTU."""
        args = []
        if want.get("type") in TYPES and want["type"] != t["type"]:
            args += ["--type", want["type"]]
        if str(want.get("udp_port", "")) != t["udp_port"]:
            args += ["--udp-port", str(want.get("udp_port", ""))]
        if want.get("dial") in ("iran", "foreign") and want["dial"] != t["dial"]:
            args += ["--dial", want["dial"]]
        if "domain" in want and str(want["domain"]) != t["domain"]:
            args += ["--domain", str(want["domain"])]
        if "tune" in want and str(want["tune"]) != t["tune"]:
            args += ["--tune", str(want["tune"])]
        via = want.get("via")
        if via is not None and via != t["via"] and (via == "" or valid_ip(str(via))):
            args += ["--via", str(via) or "none"]
        if want.get("mtu") and want["mtu"] != t["mtu"]:
            args += ["--mtu", str(want["mtu"])]
        key = json.dumps(args)
        if not args or (memo.get("key") == key and time.time() < memo.get("retry", 0)):
            return
        rc, _, msg = cli_run("tunnel-set", str(t["id"]), *args)
        memo.update(key=key, retry=time.time() + 60, error=None if rc == 0 else last_error(msg))

    def loop(self, tid):
        results, memo = [], {}
        path = 0
        while True:
            t = get_tunnel(tid)
            if not t or not t["ctrl"] or not t["agent_token"]:
                return
            host, port, fp = t["ctrl"].split(":")
            body = dict(self.report(t), results=results, error=memo.get("error"))
            running = (body["test"] or {}).get("state") == "running"
            body["hold"] = 0 if running else self.HOLD

            def headers(raw):
                nonce = secrets.token_hex(12)
                return {"X-Key": node_key(t["agent_token"]), "X-Nonce": nonce, "X-Sig": sign(t["agent_token"], "0", nonce, raw)}
            # The panel through the relay when there is one, else directly, else through the tunnel: whichever answers.
            paths = ([t["via"]] if t["via"] else []) + [host, t["peer_tun"]]
            try:
                res = pinned_request(paths[path % len(paths)], port, fp, "/api/node/poll", body, headers,
                                     timeout=self.HOLD + 15, connect_timeout=8)
            except (OSError, RuntimeError, ValueError):
                path += 1
                time.sleep(4)
                continue
            if body["test"] and body["test"]["state"] != "running" and self.tests.get(tid, {}).get("state") != "running":
                self.tests.pop(tid, None)  # delivered
            results = []
            for req in res.get("cmds") or []:
                try:
                    results.append(dict(self.handle(t, req), id=req.get("id"), ok=True))
                except Exception as e:
                    results.append({"id": req.get("id"), "ok": False, "error": str(e) or type(e).__name__})
            self.reconcile(get_tunnel(tid) or t, res.get("want") or {}, memo)
            if running:
                time.sleep(1)

    def run(self):
        while True:
            for t in load_tunnels():
                th = self.threads.get(t["id"])
                if t["ctrl"] and t["agent_token"] and not (th and th.is_alive()):
                    th = threading.Thread(target=self.guarded, args=(t["id"],), daemon=True)
                    self.threads[t["id"]] = th
                    th.start()
            time.sleep(5)

    def guarded(self, tid):
        try:
            self.loop(tid)
        except Exception as e:  # restarted by run()
            print(f"link {tid}: {e}", file=sys.stderr)


def node_key(token):
    return hashlib.sha256(b"sutaw-key|" + token.encode()).hexdigest()[:24]


def start_test_server(tid, timeout=300):
    """Start the live-test server for one tunnel (Iran side) and return its code."""
    os.makedirs(os.path.join(STATE, "tests"), exist_ok=True)
    status = os.path.join(STATE, "tests", f"{tid}.json")
    pidf = status + ".pid"
    try:
        with open(pidf) as f:
            pid = int(f.read())
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            if b"testserver" in f.read():
                os.kill(pid, signal.SIGTERM)
                time.sleep(0.3)
    except (OSError, ValueError):
        pass
    try:
        os.unlink(status)
    except OSError:
        pass
    p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "testserver", str(tid), "--status", status,
                          "--quiet", "--timeout", str(timeout)],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
    threading.Thread(target=p.wait, daemon=True).start()
    with open(pidf, "w") as f:
        f.write(str(p.pid))
    for _ in range(80):
        code = read_json(status, {}).get("code")
        if code:
            return code
        if p.poll() is not None:
            err = re.sub(r"\x1b\[[0-9;]*m", "", p.stderr.read().decode(errors="replace")).strip()
            raise RuntimeError(err or "test server failed")
        time.sleep(0.1)
    raise RuntimeError("test server did not start")


def run_agent():
    """Node agent: link to the master panel, plus (on Iran) the v4.1 in-tunnel endpoint for a master not yet upgraded."""
    node = Node()
    if load_global()["role"] != "iran":
        print("SUTAW-Gre node agent running", flush=True)
        node.run()
        return
    threading.Thread(target=node.run, daemon=True).start()
    nonces = {}
    lock = threading.Lock()

    class AgentHandler(BaseHTTPRequestHandler):
        server_version = "SUTAW-agent"
        sys_version = ""
        timeout = 30

        def log_message(self, fmt, *args):
            pass

        def reply(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            ip = self.client_address[0]
            local = self.connection.getsockname()[0]
            t = next((x for x in load_tunnels() if x["peer_tun"] == ip and x["local_tun"] == local and x["agent_token"]), None)
            n = int(self.headers.get("Content-Length") or 0)
            if t is None or self.path != "/agent" or n > 65536:
                return self.reply(403, {"ok": False, "error": "forbidden"})
            body = self.rfile.read(n)
            ts, nonce, sig = self.headers.get("X-TS", ""), self.headers.get("X-Nonce", ""), self.headers.get("X-Sig", "")
            now = time.time()
            if not ts.isdigit() or abs(now - int(ts)) > 120 or not re.fullmatch(r"[0-9a-f]{24}", nonce) or \
                    not hmac.compare_digest(sign(t["agent_token"], ts, nonce, body), sig):
                return self.reply(403, {"ok": False, "error": "bad signature"})
            with lock:
                for k in [k for k, v in nonces.items() if now - v > 300]:
                    nonces.pop(k)
                if nonce in nonces:
                    return self.reply(403, {"ok": False, "error": "replay"})
                nonces[nonce] = now
            try:
                return self.reply(200, dict(node.handle(t, json.loads(body.decode())), ok=True))
            except Exception as e:
                return self.reply(400, {"ok": False, "error": str(e)})

    class AgentServer(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    srv = AgentServer(("0.0.0.0", AGENT_PORT), AgentHandler)
    print(f"SUTAW-Gre agent listening on :{AGENT_PORT}", flush=True)
    srv.serve_forever()


def redeem(iran, port, token, fp, my_ip):
    res = pinned_post(iran, port, fp, "/api/redeem", {"token": token, "ip": my_ip})
    print(res["code"])
