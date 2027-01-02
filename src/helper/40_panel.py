# ------------------------------------------------------------------ web panel
class Panel:
    def __init__(self):
        cfg = parse_kv(PANEL_CONF)
        self.port = int(cfg.get("PORT", "0") or 0)
        self.user = cfg.get("USER", "admin")
        self.hash = cfg.get("HASH", "")
        self.base = "/" + cfg.get("BASE", "") + "/"
        if not self.port or "$" not in self.hash or len(self.base) < 4:
            die("Panel config incomplete; run panel-install.")
        self.access = Access(self.user, self.hash)
        self.replies, self.calls = {}, {}  # answers by Idempotency-Key, and recent calls per API token
        self.lock = threading.Lock()
        self.cli_lock = threading.Lock()
        self.install_lock = threading.Lock()
        self.invite_lock = threading.Lock()  # one code must never register two servers
        self.tests = {}
        self.cert = os.path.join(CONF_DIR, "panel.crt")
        with open(self.cert) as f:
            self.fp = hashlib.sha256(ssl.PEM_cert_to_DER_cert(f.read())).hexdigest()
        self.mon = Monitor(self)
        self.backups = Backups(self)
        self.web = WebCert(self.acme_by_node)

    def acme_by_node(self, method, url, body):
        """The certificate authority is not reachable from here: let a linked Foreign node pass the (signed) request on."""
        for t in load_tunnels():
            if self.mon.links.fresh(t["id"]):
                try:
                    r = self.mon.links.call(t["id"], "acme", 30, method=method, url=url, body=body.decode() if body else None)
                    return r["code"], r["headers"], base64.b64decode(r["data"])
                except (RuntimeError, KeyError, ValueError):
                    continue
        return None

    # --- auth
    def rate_limited(self, ip):
        return self.access.limited(ip)

    def note_fail(self, ip):
        self.access.failed(ip)

    def login(self, ip, b):
        """(status, answer, account name)"""
        a, name = self.access, str(b.get("user", ""))[:64]
        if a.limited(ip) or a.limited("user:" + name, 20):
            return 429, {"ok": False, "error": "too many attempts, wait 5 minutes"}, None
        acc, why = a.check(name, str(b.get("password", ""))[:256]), "wrong username or password"
        if acc and acc.get("totp"):
            if not b.get("code"):
                return 403, {"ok": False, "error": "otp"}, None
            if not a.check_code(name, b["code"]):
                acc, why = None, "otp wrong"
        if acc:
            if not acc["hash"].startswith("scrypt$"):
                self.set_password(name, str(b["password"]))  # same password, stronger hash
            return 200, {"ok": True}, name
        a.failed(ip, "user:" + name)
        self.mon.store.add_audit(name, ip, "POST login", 403)
        if a.limited(ip):
            self.mon.alerts.add("login", "چند ورود ناموفق به پنل", f"از آی‌پی {ip} با نام کاربری «{name}»", key=ip)
        return 403, {"ok": False, "error": why}, None

    def set_password(self, name, pw, new_name=None):
        a, new = self.access, hash_password(pw)
        if name != a.owner:
            with a.lock:
                a.data["users"][name]["hash"] = new
                a.save()
            return
        cfg = parse_kv(PANEL_CONF)
        cfg.update(USER=new_name or name, HASH=new)
        tmp = PANEL_CONF + ".tmp"
        with a.lock:
            # Written first: if we stop half way, the next start only sees an unknown hash and asks for no second step.
            a.data["owner"]["for"] = digest(new)
            a.save()
            with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                f.writelines(f"{k}='{v}'\n" for k, v in cfg.items())
            os.replace(tmp, PANEL_CONF)
            self.user = a.owner = cfg["USER"]
            self.hash = a.owner_hash = new

    # --- CLI
    # Installing can take many minutes (downloads, apt), so it waits in a line of its own and never holds up a
    # failover or any other change. Commands that only read need no line; the script has its own locks for the rest.
    INSTALLS = ("type-install", "core-install", "carrier-install")
    READS = ("cores-json", "tunnel-config", "acl-preview")

    def cli_line(self, command):
        if command in self.INSTALLS:
            return self.install_lock
        return threading.Lock() if command in self.READS else self.cli_lock

    def cli(self, *args, timeout=240):
        with self.cli_line(args[0]):
            r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout,
                               env=dict(os.environ, TERM="dumb"))
        clean = re.sub(r"\x1b\[[0-9;]*m", "", (r.stdout + "\n" + r.stderr)).strip()
        if r.returncode and not clean:
            clean = f"[x] {args[0]} failed with exit code {r.returncode} and printed nothing"
        return r.returncode, r.stdout.strip(), clean

    # --- invites
    def load_invites(self):
        try:
            with open(INVITES) as f:
                inv = json.load(f)
        except (OSError, ValueError):
            inv = {}
        now = time.time()
        return {k: v for k, v in inv.items() if v.get("expires", 0) > now}

    def save_invites(self, inv):
        tmp = INVITES + ".tmp"
        with open(tmp, "w") as f:
            json.dump(inv, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, INVITES)

    def invite_code(self, token, item=None):
        g = load_global()
        if g["role"] == "foreign":
            # Master on Foreign: the code is run on an Iran node and carries the port list for it.
            ports = (item or {}).get("ports", "all")
            return "SGR-" + b64e("|".join(["r", g["public_ip"], str(self.port), token, self.fp, ports]))
        return "SGI-" + b64e("|".join(["i", g["public_ip"], str(self.port), token, self.fp]))

    # --- state for the UI
    def state(self, role="owner"):
        admin = allows(role, "admin")
        g, mon = load_global(), self.mon
        out = []
        for t in load_tunnels():
            s = mon.st(t["id"])
            link, rep = mon.links.fresh(t["id"]), mon.links.report(t["id"]) or {}
            if not t["enabled"]:
                status = "disabled"
            elif s["busy"] == "switch":
                status = "switching"
            elif s["rx"] is None:
                status = "down"
            elif s["up"] is None:
                status = "checking"
            else:
                status = "online" if s["up"] else "no-reply"
            loss = s["loss"]
            cfg = mon.settings.tunnel(t["id"])
            legacy = s.get("legacy") or {}
            item = {k: v for k, v in t.items() if k not in ("agent_token", "ctrl")}
            item.update(
                status=status, since=s["since"], rtt=s["last_rtt"], rtt_hist=list(s["rtt"]), rx_hist=list(s["rx_rate"]), tx_hist=list(s["tx_rate"]),
                rx=s["rx"], tx=s["tx"], loss=(100.0 * sum(loss) / len(loss)) if loss else None, diag=s["diag"] if status in ("no-reply", "down") else None,
                op=s["op"] if s["op"] and (not s["op"]["done"] or time.time() - s["op"]["at"] < 90) else None,
                strip=s.get("strip") or [], up24=s.get("up24"), up7=s.get("up7"), month=s.get("month"), port=udp_port(t),
                iface_mtu=read_int(f"/sys/class/net/{t['iface']}/mtu"), services=mon.services(t),
                managed=mon.managed(t), node_of_other=bool(t["ctrl"]), hops=mon.hops(t), share_active=pool_active(t),
                join=self.join_command_for(t) if admin and g["role"] == "iran" and mon.managed(t) else None  # holds the tunnel key
               ,
                link={"up": link, "hostname": rep.get("hostname") or legacy.get("hostname"), "version": rep.get("version") or legacy.get("version"),
                      "types": rep.get("types"), "installable": rep.get("installable"), "sys": rep.get("sys"), "error": rep.get("error"), "legacy": not link and bool(legacy)},
                health=mon.health(t) if t["enabled"] else {"score": None, "parts": []}, conns=(mon.conns or {}).get(t["id"]) if mon.conns is not None else None,
                test=self.test_brief(t["id"]), busy=s["busy"], primary=cfg["primary"] or t["type"], backups=mon.candidates(t)[:6] if link else [],
                settings={k: cfg[k] for k in ("failover", "failback", "policy", "order", "degrade_loss", "max_switches", "quota_gb", "quota_action")},
                heal={"switches": cfg["max_switches"] - mon.allowance(t, "switches")[0], "until": int(s["next_failover"]) if s["up"] is False and s["next_failover"] > time.time() else 0}, quota_paused=bool(cfg.get("quota_paused")))
            out.append(item)
        inv = [{"token": k[:8], "name": v.get("name", ""), "ports": v.get("ports", "all"), "type": v.get("type", "gre"),
                "expires": v.get("expires"), "command": self.join_command(self.invite_code(k, v))}
               for k, v in sorted(self.load_invites().items() if admin else (), key=lambda kv: kv[1].get("created", 0))]
        tg = mon.settings.get()["telegram"]
        return {"server": dict(mon.server_info, public_ip=g["public_ip"], role=g["role"], ssh_port=g["ssh_port"], panel_port=self.port, cert=self.web.brief(),
                               user=self.user, latest=mon.latest["version"], types=mon.local_types, installable=mon.local_installable),
                "backhaul": BACKHAUL,
                "telegram": {"enabled": bool(tg.get("enabled")), "chat": tg.get("chat", "") if admin else "", "has_token": bool(tg.get("token")), "label": tg.get("label", "")},
                "tunnels": out, "invites": inv, "now": int(time.time())}

    @staticmethod
    def join_command(code):
        return f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh join {code}"

    def join_command_for(self, t):
        raw = "|".join(["k", load_global()["public_ip"], t["peer"], t["local_tun"], t["peer_tun"], t["ports"], t["mtu"], t["type"],
                        t["udp_port"] or "-", t["agent_token"] or "-", str(self.port), self.fp])
        return self.join_command("SGJ-" + b64e(raw))

    def relay_commands(self, t, hops):
        """One command per relay. Each knows only its neighbour towards Iran and towards the Foreign server."""
        chain = [load_global()["public_ip"]] + hops + [t["peer"]]
        default = udp_port(dict(t, udp_port=""))
        # The second port is the one protocol tests use next to the running tunnel.
        ports = f"{udp_port(t)},{default + 3000}"
        out = []
        for i, relay in enumerate(hops, 1):
            raw = "|".join(["v", chain[i - 1], chain[i + 1], ports, str(self.port), "yes" if t["type"] == "dns" else "no"])
            out.append({"server": relay, "command": f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh relay-add SGV-{b64e(raw)}"})
        return out

    # --- live test, always started and shown in the panel
    def start_test(self, t):
        tid, role = t["id"], load_global()["role"]
        cur = self.tests.get(tid)
        if cur and cur["state"] == "running" and time.time() - cur["started"] < 260:
            return cur
        job = self.tests[tid] = {"state": "running", "kind": "full", "steps": [], "started": time.time(), "result": None, "error": None}
        linked = self.mon.links.fresh(tid)

        def quick():
            job["kind"] = "quick"
            self.quick_test(t, job)

        def full_from_iran():
            code = start_test_server(tid)
            self.mon.links.call(tid, "test_run", 25, code=code)
            end = time.time() + 240
            while time.time() < end:
                rep = (self.mon.links.report(tid) or {}).get("test")
                if rep:
                    job["steps"] = rep.get("steps") or []
                    if rep.get("state") == "done" and rep.get("result"):
                        job["result"] = rep["result"]
                        return
                    if rep.get("state") == "error":
                        raise RuntimeError(rep.get("error") or "test failed")
                if not self.mon.links.fresh(tid):
                    raise RuntimeError("ارتباط سرور مقابل با پنل وسط تست قطع شد")
                time.sleep(0.5)
            raise RuntimeError("تست بیش از حد طول کشید")

        def full_from_foreign():
            code = self.mon.node_call(t, "test_start", 20)["code"]

            def update(steps, result, error):
                job["steps"] = list(steps)
                if result:
                    job["result"] = result
                if error:
                    raise RuntimeError(error)
            run_test_client(code, update)

        def run():
            try:
                if is_forward(t["type"]):
                    job["kind"] = "quick"
                    self.forward_test(t, job)
                elif role == "iran" and linked:
                    full_from_iran()
                elif role == "foreign" and self.mon.managed(t) and (linked or self.mon.st(tid)["up"]):
                    full_from_foreign()
                else:
                    quick()
                if job["result"] and job["result"].get("verdict") == "fail" and self.mon.st(tid)["up"] is not True and job["kind"] == "full":
                    job["diag"] = self.mon.diagnose(t)
                if job["result"]:
                    self.mon.store.add_test(tid, job["result"])
                job["state"] = "done"
            except Exception as e:  # report any failure in the UI
                job.update(state="error", error=str(e) or e.__class__.__name__)
        threading.Thread(target=run, daemon=True).start()
        return job

    def quick_test(self, t, job):
        """One-sided checks for a tunnel whose other end is not linked to the panel yet."""
        steps, metrics = job["steps"], {}

        def step(name, status, detail=""):
            steps.append({"name": name, "status": status, "detail": detail})
        mtu = read_int(f"/sys/class/net/{t['iface']}/mtu")
        step("Tunnel interface on this server", "ok" if mtu else "fail", f"{t['iface']} MTU {mtu}" if mtu else "interface is missing")
        pub = ping_stats(t["peer"], count=5)
        step("Other server (public IP)", "ok" if pub["avg"] is not None else "warn",
             f"avg {pub['avg']:.1f} ms  loss {pub['loss']:.0f}%" if pub["avg"] is not None else f"{t['peer']} does not answer ping")
        if mtu:
            p = ping_stats(t["peer_tun"], count=15, iface=t["iface"])
            metrics.update(ping_avg=p["avg"], ping_jitter=p["jitter"], ping_loss=p["loss"])
            if p["avg"] is None:
                step("Tunnel ping (ICMP)", "fail", "no reply through the tunnel")
            else:
                step("Tunnel ping (ICMP)", "ok" if p["loss"] <= 2 else "warn", f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")
                big = subprocess.run(["ping", "-4", "-n", "-I", t["iface"], "-M", "do", "-s", str(mtu - 28), "-c", "3", "-i", "0.3", "-W", "1", t["peer_tun"]],
                                     capture_output=True).returncode == 0
                metrics["path_mtu"] = mtu if big else None
                step("Path MTU", "ok" if big else "warn", f"{mtu} bytes (full size)" if big else f"packets of {mtu} bytes do not pass; use MTU tuning")
        bad = [x["status"] for x in steps]
        verdict = "fail" if "fail" in bad else "warn" if "warn" in bad else "ok"
        if verdict == "fail":
            job["diag"] = self.mon.diagnose(t)
        job["result"] = {"verdict": verdict, "checks": steps, "metrics": metrics, "time": int(time.time())}

    def forward_test(self, t, job):
        """A port-forwarding tunnel has no tunnel addresses: everything is measured through its own probe port."""
        steps, metrics = job["steps"], {}

        def step(name, status, detail=""):
            steps.append({"name": name, "status": status, "detail": detail})
        info = forward_info(t["iface"])
        step(PROTOCOLS[t["type"]]["name"] + " on this server", "ok" if info else "fail", "running" if info else "not running")
        pub = ping_stats(t["peer"], count=5)
        step("Other server (public IP)", "ok" if pub["avg"] is not None else "warn",
             f"avg {pub['avg']:.1f} ms  loss {pub['loss']:.0f}%" if pub["avg"] is not None else f"{t['peer']} does not answer ping")
        if info:
            p = ping_stats(None, count=15, iface=t["iface"])
            metrics.update(ping_avg=p["avg"], ping_jitter=p["jitter"], ping_loss=p["loss"])
            step("Round trip through the tunnel", "fail" if p["avg"] is None else "ok" if p["loss"] <= 2 else "warn",
                 "no answer through the tunnel" if p["avg"] is None else f"avg {p['avg']:.1f} ms  jitter {p['jitter']:.1f} ms  loss {p['loss']:.0f}%")
            if p["avg"] is not None and info[2] == "tcp":
                for key, kind, name in (("down", "D", "Download (Foreign to Iran)"), ("up", "V", "Upload (Iran to Foreign)")):
                    try:
                        bps = probe_speed("127.0.0.1", kind, 3, info[1])
                    except (OSError, ValueError):
                        bps = None
                    metrics[key] = bps
                    step(name, "ok" if bps else "warn", f"{bps / 1e6:.1f} Mb/s" if bps else "could not be measured")
        bad = [x["status"] for x in steps]
        verdict = "fail" if "fail" in bad else "warn" if "warn" in bad else "ok"
        if verdict == "fail":
            job["diag"] = self.mon.diagnose(t)
        job["result"] = {"verdict": verdict, "checks": steps, "metrics": metrics, "time": int(time.time())}

    def test_brief(self, tid):
        j = self.tests.get(tid)
        return j and {"state": j["state"], "verdict": (j["result"] or {}).get("verdict"), "at": int(j["started"])}

    def test_status(self, tid):
        j = self.tests.get(tid)
        if not j:
            return {"state": "none"}
        return dict(j, elapsed=int(time.time() - j["started"]))

    # --- backup
    def backup(self):
        g = load_global()
        return {"app": "SUTAW-Gre", "format": 1, "version": HELPER_VERSION, "created": int(time.time()), "role": g["role"], "public_ip": g["public_ip"],
                "tunnels": {str(t["id"]): parse_kv(os.path.join(TUN_DIR, f"{t['id']}.conf")) for t in load_tunnels()},
                "settings": {k: v for k, v in self.mon.settings.get().items() if k != "backups"}}  # not its own passphrase

    def restore(self, b):
        check_backup(b)
        self.backups.make("before-restore")
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, "tunnels"))
            for tid, conf in b["tunnels"].items():
                with open(os.path.join(d, "tunnels", f"{tid}.conf"), "w") as f:
                    f.writelines(f"{k}='{v}'\n" for k, v in conf.items())
            rc, _, msg = self.cli("restore-dir", d)
        if rc != 0:
            raise ValueError(last_error(msg))
        st = b.get("settings")
        if isinstance(st, dict) and isinstance(st.get("telegram", {}), dict) and isinstance(st.get("tunnels", {}), dict):
            new = {"telegram": st.get("telegram", {}), "tunnels": st.get("tunnels", {})}
            try:
                if isinstance(st.get("alerts"), dict):
                    new["alerts"] = clean_rules(st["alerts"])
                if isinstance(st.get("channels"), list):
                    new["channels"] = [clean_channel(c) for c in st["channels"][:20]]
            except (ValueError, TypeError, AttributeError):
                new.pop("channels", None)
            self.mon.settings.update(lambda s: s.update(new))
        self.mon.store.event(None, "restore", "info", "تنظیمات از فایل پشتیبان برگردانده شد", f"{len(b['tunnels'])} تانل")


def run_panel():
    panel = Panel()

    class Handler(BaseHTTPRequestHandler):
        server_version = "SUTAW"
        sys_version = ""
        timeout = 30
        raw = None

        def log_message(self, fmt, *args):
            pass

        who, v1, action, idem = None, False, None, None

        def send_json(self, code, obj, extra=None):
            if self.raw is None and 0 < int(self.headers.get("Content-Length") or 0) <= 65536:
                # Refused before the body was read: closing now would reset the connection and hide the answer.
                self.rfile.read(int(self.headers["Content-Length"]))
            if self.action and self.who:
                panel.mon.store.add_audit(self.who["name"], self.client_address[0], self.action, code)
                self.action = None
            if self.v1 and code >= 400:
                obj = {"error": {"code": ERROR_CODES.get(code, "error"), "message": str(obj.get("error") or "")}}
            if self.idem:
                with panel.lock:
                    panel.replies[self.idem] = (time.time(), code, json.loads(json.dumps(obj))) if code < 500 else None
                self.idem = None
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.common_headers()
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def common_headers(self):
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Strict-Transport-Security", "max-age=31536000")
            self.send_header("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self'; "
                             "script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")

        def send_static(self, name):
            ctype, data = ASSETS[name]
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "max-age=604800" if name.endswith(".woff2") else "no-cache")
            self.common_headers()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self, limit=65536):
            n = int(self.headers.get("Content-Length") or 0)
            if not 0 <= n <= limit:
                raise ValueError("too large")
            self.raw = raw = self.rfile.read(n) if n else b"{}"
            obj = json.loads(raw.decode() or "{}")
            if not isinstance(obj, dict):
                raise ValueError("bad body")
            return obj

        def session(self):
            for part in (self.headers.get("Cookie") or "").split(";"):
                k, _, v = part.strip().partition("=")
                if k == "sutaw_s":
                    return v
            return None

        def authorize(self, method, r):
            """Session or API token, then the role this request needs. Sends the refusal itself."""
            ip, bearer = self.client_address[0], self.headers.get("Authorization") or ""
            if bearer.startswith("Bearer "):
                if panel.access.limited("token:" + ip, 30):
                    return self.send_json(429, {"ok": False, "error": "too many attempts"})
                who = panel.access.token(bearer[7:].strip())
                if not who:
                    panel.access.failed("token:" + ip)
                    return self.send_json(401, {"ok": False, "error": "invalid or expired token"})
                now = time.time()
                with panel.lock:
                    calls = panel.calls.setdefault(who["key"], deque())
                    while calls and now - calls[0] > 60:
                        calls.popleft()
                    calls.append(now)
                    if len(calls) > TOKEN_RATE:
                        calls.pop()
                        return self.send_json(429, {"ok": False, "error": f"more than {TOKEN_RATE} requests per minute"}, {"Retry-After": "10"})
            else:
                who = panel.access.session(self.session())
                if not who:
                    return self.send_json(401, {"ok": False, "error": "auth"})
                if method != "GET" and self.headers.get("X-SUTAW") != "1":
                    return self.send_json(403, {"ok": False, "error": "csrf"})
            self.who = who
            if method != "GET":
                self.action = f"{method} {r[5:]}"
            if who["via"] == "token" and re.match(r"/api/(me|account|users|tokens|logout)(/|$)", r):
                return self.send_json(403, {"ok": False, "error": "accounts cannot be managed with a token"})
            if not allows(who["role"], needed_role(method, r)):
                return self.send_json(403, {"ok": False, "error": "forbidden"})
            key = self.headers.get("Idempotency-Key", "")
            if method == "POST" and key:
                if not re.fullmatch(r"[\w-]{8,80}", key):
                    return self.send_json(400, {"ok": False, "error": "Idempotency-Key must be 8-80 letters, digits, - or _"})
                k, now = (who["name"], r, key), time.time()
                with panel.lock:
                    panel.replies = {a: b for a, b in panel.replies.items() if b and now - b[0] < 86400}
                    old = panel.replies.get(k)
                    if not old:
                        panel.replies[k] = (now, 409, {"ok": False, "error": "the first request with this key is still running"})
                if old:
                    return self.send_json(old[1], old[2], {"Idempotent-Replay": "true"})
                self.idem = k
            return True

        def route(self):
            self.who, self.v1, self.action, self.idem = None, False, None, None
            path = self.path.split("?", 1)[0]
            if not path.startswith(panel.base):
                return None
            r = "/" + path[len(panel.base):]
            if r.startswith("/api/v1/"):
                self.v1, r = True, "/api/" + r[8:]
            return r

        def do_GET(self):
            r = self.route()
            if r is None:
                if self.path.split("?")[0] == panel.base.rstrip("/"):
                    self.send_response(301)
                    self.send_header("Location", panel.base)
                    self.end_headers()
                    return
                return self.send_error(404)
            if r == "/" or r[1:] in ASSETS:
                return self.send_static(r[1:] or "index.html")
            if r == "/api/session":
                return self.send_json(200, {"ok": bool(panel.access.session(self.session()))})
            if not self.authorize("GET", r):
                return
            query = dict(urllib.parse.parse_qsl(self.path.partition("?")[2]))
            try:
                return self.get(r, query)
            except ValueError as e:
                return self.send_json(400, {"ok": False, "error": str(e)})

        def get(self, r, query):
            role, a = self.who["role"], panel.access
            if r == "/api/state":
                return self.send_json(200, panel.state(role))
            if r == "/api/me":
                acc = a.account(self.who["name"])
                return self.send_json(200, {"user": self.who["name"], "role": role, "totp": bool(acc.get("totp")), "codes_left": len(acc.get("codes", [])),
                                            "sessions": a.list_sessions(self.who["name"], role == "owner", self.session())})
            if r == "/api/users":
                return self.send_json(200, {"users": a.users()})
            if r == "/api/tokens":
                return self.send_json(200, {"tokens": a.tokens()})
            if r == "/api/cert":
                return self.send_json(200, panel.web.show())
            if r == "/api/audit":
                return self.send_json(200, {"audit": panel.mon.store.audit(300)})
            if r == "/api/alerts":
                al = panel.mon.alerts
                return self.send_json(200, {"rules": al.rules(), "kinds": [{"id": k, "level": v[0], "name": v[1]} for k, v in ALERTS.items()],
                                            "channels": [dict(show_channel(c), problem=al.bad.get(c["id"])) for c in al.channels()], "telegram_problem": al.bad.get("telegram")})
            if r == "/api/backups":
                return self.send_json(200, panel.backups.show())
            m = re.fullmatch(r"/api/backups/([\w.-]+)", r)
            if m:
                return self.send_bytes(panel.backups.read(m.group(1)), "application/json", {"Content-Disposition": f'attachment; filename="{m.group(1)}"'})
            if r in ("/api/tunnels", "/api/nodes", "/api/server", "/api/health", "/api/metrics", "/api/openapi.json") or re.fullmatch(r"/api/tunnels/\d+", r):
                return self.api_get(r, query)
            m = re.fullmatch(r"/api/tunnels/(\d+)/test", r)
            if m:
                return self.send_json(200, panel.test_status(int(m.group(1))))
            m = re.fullmatch(r"/api/(?:tunnels/(\d+)/)?history", r)
            if m:
                rng = query.get("range") if query.get("range") in ("24h", "7d", "30d") else "24h"
                tid = int(m.group(1)) if m.group(1) else None
                return self.send_json(200, dict(panel.mon.store.history(tid, rng), tests=panel.mon.store.tests(tid) if tid else []))
            m = re.fullmatch(r"/api/tunnels/(\d+)/benchmark", r)
            if m:
                tid = int(m.group(1))
                policy = query.get("policy") if query.get("policy") in POLICIES else panel.mon.settings.tunnel(tid)["policy"]
                job, past, latest = panel.mon.benches.get(tid), panel.mon.store.benches(tid), {r["type"]: r for r in panel.mon.store.measured(tid)}
                job = dict(job, results=[dict(x, t=job["at"]) for x in job["results"]], types=list(job["types"])) if job else None
                if job:
                    latest.update({r["type"]: r for r in job["results"]} if job["state"] == "running" else {})
                latest = [dict(r) for r in latest.values()]
                for results in [latest] + [run["results"] for run in past]:
                    rank(results, policy)
                return self.send_json(200, {"job": job, "latest": latest, "history": past, "policy": policy})
            if r == "/api/cores":
                rc, out, msg = panel.cli("cores-json")
                if rc != 0:
                    raise ValueError(last_error(msg))
                return self.send_json(200, {"cores": json.loads(out)})
            m = re.fullmatch(r"/api/tunnels/(\d+)/config", r)
            if m:
                rc, out, msg = panel.cli("tunnel-config", m.group(1))
                if rc != 0:
                    raise ValueError(last_error(msg))
                return self.send_json(200, {"config": out + "\n"})
            if r == "/api/protocols":
                return self.send_json(200, {"protocols": list(PROTOCOLS.values())})
            if r == "/api/events":
                ev = panel.mon.store.events(2000 if self.v1 else 300)
                if not self.v1:
                    return self.send_json(200, {"events": ev})
                ev = [e for e in ev if all(str(e[k]) == query[q] for q, k in (("kind", "kind"), ("level", "level"), ("tunnel", "tid")) if q in query)]
                return self.send_json(200, page(ev, query, ("id", "t", "name", "kind", "level")))
            if r == "/api/incidents":
                return self.send_json(200, {"incidents": panel.mon.store.incidents()})
            m = re.fullmatch(r"/api/incidents/(\d+)", r)
            if m:
                x = panel.mon.store.incident(int(m.group(1)))
                if not x:
                    return self.send_json(404, {"ok": False, "error": "not found"})
                around = panel.mon.store.around(x["tid"], x["t"], x["end"]) if x["tid"] is not None else None
                return self.send_json(200, {"incident": x, "around": around})
            if r == "/api/backup":
                return self.send_json(200, panel.backup(), {"Content-Disposition": f'attachment; filename="sutaw-backup-{time.strftime("%Y%m%d-%H%M")}.json"'})
            self.send_json(404, {"ok": False, "error": "not found"})

        def api_get(self, r, query):
            st = panel.state("viewer")
            sv = st["server"]
            slim = [{k: v for k, v in t.items() if k not in ("rtt_hist", "rx_hist", "tx_hist", "strip", "join", "op", "busy")} |
                    {"rx_rate": (t["rx_hist"] or [None])[-1], "tx_rate": (t["tx_hist"] or [None])[-1]} for t in st["tunnels"]]
            if r == "/api/health":
                down = [t["id"] for t in slim if t["status"] in ("down", "no-reply")]
                return self.send_json(200, {"status": "degraded" if down or sv.get("service") != "active" else "ok", "service": sv.get("service"), "tunnels_down": down, "version": HELPER_VERSION})
            if r == "/api/server":
                return self.send_json(200, sv)
            if r == "/api/nodes":
                nodes = [{"id": t["id"], "name": t["name"], "ip": t["peer"], "connected": t["link"]["up"], "version": t["link"]["version"], "system": t["link"]["sys"]} for t in slim]
                return self.send_json(200, page(nodes, query, ("id", "name", "ip", "version")))
            if r == "/api/metrics":
                return self.send_bytes(prometheus(slim, sv).encode(), "text/plain; version=0.0.4; charset=utf-8")
            if r == "/api/openapi.json":
                return self.send_json(200, openapi(panel.base))
            if r == "/api/tunnels":
                slim = [t for t in slim if all(t[k] == query[k] for k in ("status", "type") if k in query) and query.get("q", "").lower() in f"{t['name']} {t['peer']} {t['ports']}".lower()]
                return self.send_json(200, page(slim, query, ("id", "name", "status", "type", "rtt", "loss")))
            t = next((t for t in slim if t["id"] == int(r.rsplit("/", 1)[1])), None)
            return self.send_json(200, t) if t else self.send_json(404, {"ok": False, "error": "unknown tunnel"})

        def send_bytes(self, data, ctype, extra=None):
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.common_headers()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            ip = self.client_address[0]
            path = self.path.split("?", 1)[0]
            try:
                if path == "/api/redeem":
                    with panel.invite_lock:
                        return self.redeem(ip)
                if path == "/api/node/poll":
                    return self.node_poll()
                if path == "/api/redeem-node":
                    with panel.invite_lock:
                        return self.redeem_node(ip)
                r = self.route()
                if r is None:
                    return self.send_error(404)
                if r == "/api/login":
                    self.sent = self.body()
                    code, answer, name = panel.login(ip, self.sent)
                    if not name:
                        return self.send_json(code, answer)
                    remember = self.sent.get("remember") is True
                    tok = panel.access.new_session(name, ip, self.headers.get("User-Agent", ""), remember)
                    panel.mon.store.add_audit(name, ip, "POST login", 200)
                    # Without "remember me" the cookie goes away when the browser is closed.
                    age = f"; Max-Age={REMEMBER_DAYS * 86400}" if remember else ""
                    return self.send_json(200, answer, {"Set-Cookie": f"sutaw_s={tok}; Path={panel.base}; HttpOnly; Secure; SameSite=Strict{age}"})
                if not self.authorize("POST", r):
                    return
                if r == "/api/logout":
                    panel.access.logout(self.session())
                    return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s=; Path={panel.base}; Max-Age=0"})
                if r == "/api/restore":
                    b = self.body(2 << 20)
                    panel.restore(self.backup_of(b))
                    return self.send_json(200, {"ok": True})
                if r == "/api/backups/preview":
                    return self.send_json(200, panel.backups.preview(self.backup_of(self.body(2 << 20))))
                b = self.body()
                if self.manage(r, b, ip):
                    return
                ttype = b.get("type", "gre")
                if is_forward(ttype) and load_global()["role"] != "iran":
                    raise ValueError("تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
                if ttype not in TYPES:
                    raise ValueError("invalid tunnel type")
                if r == "/api/tunnels":
                    peer, ports, name = str(b.get("peer", "")).strip(), str(b.get("ports", "all")).strip() or "all", str(b.get("name", "")).strip()
                    if not valid_ip(peer):
                        return self.send_json(400, {"ok": False, "error": "invalid foreign IP"})
                    rc, out, msg = panel.cli("tunnel-add", "--peer", peer, "--ports", ports, "--name", name, "--type", ttype, "--code-only")
                    if rc != 0:
                        return self.send_json(400, {"ok": False, "error": last_error(msg)})
                    code = out.splitlines()[-1].strip()
                    return self.send_json(200, {"ok": True, "command": Panel.join_command(code)})
                if r == "/api/invites":
                    ports, name = str(b.get("ports", "all")).strip() or "all", str(b.get("name", "")).strip()
                    if not re.fullmatch(r"all|[0-9:,\- ]{1,600}", ports, re.I) or len(name) > 40 or re.search(r"['\"\\$`|;<>&\x00-\x1f]", name):
                        return self.send_json(400, {"ok": False, "error": "invalid ports or name"})
                    inv = panel.load_invites()
                    tok = secrets.token_hex(16)
                    inv[tok] = {"ports": ports, "name": name, "type": ttype, "created": time.time(), "expires": time.time() + 86400}
                    panel.save_invites(inv)
                    return self.send_json(200, {"ok": True, "command": Panel.join_command(panel.invite_code(tok, inv[tok]))})
                m = re.fullmatch(r"/api/tunnels/(\d+)/(\w+)", r)
                if m:
                    t = get_tunnel(int(m.group(1)))
                    if not t:
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    return self.tunnel_action(t, m.group(2), b)
                if r == "/api/nettool":
                    port = b.get("port") or 0
                    if not isinstance(port, int):
                        raise ValueError("شماره‌ی پورت درست نیست")
                    if not b.get("tunnel"):
                        return self.send_json(200, dict(run_nettool(str(b.get("tool", "")), b.get("host"), port), ok=True))
                    t = get_tunnel(int(b["tunnel"]))
                    if not t:
                        return self.send_json(404, {"ok": False, "error": "unknown tunnel"})
                    tool_host(b.get("host"))
                    try:
                        res = panel.mon.node_call(t, "nettool", timeout=45, tool=str(b.get("tool", "")), host=str(b.get("host", "")).strip(), port=port)
                    except RuntimeError as e:
                        if str(e) == "unknown command":
                            raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
                        raise
                    return self.send_json(200, {"ok": True, "passed": bool(res.get("passed")), "summary": str(res.get("summary", ""))[:300], "lines": [str(x)[:300] for x in (res.get("lines") or [])[:40]]})
                if r == "/api/cores":
                    action, core = b.get("action"), b.get("core")
                    if action not in ("install", "remove") or core not in ("gost", "backhaul", "backpack", "xray", "udp2raw", "frp", "rathole", "hysteria", "wireguard", "openvpn", "iodine"):
                        raise ValueError("درخواست درست نیست")
                    rc, _, msg = panel.cli("core-" + action, core, timeout=900)
                    if rc != 0:
                        raise ValueError(last_error(msg))
                    panel.mon.local_types = None
                    panel.mon.types_here()
                    return self.send_json(200, {"ok": True})
                if r == "/api/telegram":
                    return self.save_telegram(b)
                if r == "/api/telegram/test":
                    if not panel.mon.telegram("✅ پیام آزمایشی پنل SUTAW-Gre", wait=True):
                        raise ValueError("پیام ارسال نشد. تلگرام از این سرور باز نیست و هیچ سرور خارجی هم به پنل وصل نیست.")
                    return self.send_json(200, {"ok": True})
                if r == "/api/update/check":
                    if not panel.mon.check_update():
                        raise ValueError("گیت‌هاب از این سرور در دسترس نیست")
                    return self.send_json(200, {"ok": True, "latest": panel.mon.latest["version"]})
                if r == "/api/update":
                    spawn_cli("update", "--yes")
                    return self.send_json(200, {"ok": True})
                if r == "/api/service/restart":
                    rc, _, msg = panel.cli("restart")
                    return self.send_json(200 if rc == 0 else 500, {"ok": rc == 0, "error": last_error(msg)})
                self.send_json(404, {"ok": False, "error": "not found"})
            except (ValueError, KeyError, RuntimeError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

        @staticmethod
        def backup_of(b):
            """A backup from an uploaded file ({file, passphrase} or the bare file) or one kept on this server ({name, passphrase})."""
            if b.get("app"):
                return b
            pw = str(b.get("passphrase", ""))
            if b.get("name"):
                obj = json.loads(panel.backups.read(str(b["name"])))
                return unseal(obj, pw or panel.backups.config()["passphrase"])
            obj = unseal(b.get("file"), pw)
            if not isinstance(obj, dict):
                raise ValueError("فایل پشتیبان خراب است")
            return obj

        def manage(self, r, b, ip):
            """Accounts, tokens, alerts and backups. True when the request was answered."""
            a, mon, me = panel.access, panel.mon, self.who["name"]

            def own_password():
                if a.limited(ip) or not a.check(me, str(b.get("current", ""))[:256]):
                    a.failed(ip)
                    raise ValueError("رمز فعلی درست نیست")
            out = {"ok": True}
            if r == "/api/account":
                own_password()
                user, new = str(b.get("user", "")).strip() or me, str(b.get("new", ""))
                if user != me and (me != a.owner or not re.fullmatch(r"[A-Za-z0-9_.@-]{3,32}", user) or a.account(user)):
                    raise ValueError("نام کاربری درست یا آزاد نیست")
                check_strength(new)
                panel.set_password(me, new, user)
                a.end_sessions(me)
                if me == a.owner or user == a.owner:
                    try:
                        os.unlink(os.path.join(STATE, "panel-first-password"))
                    except OSError:
                        pass
            elif r == "/api/me/totp/start":
                own_password()
                out.update(a.start_totp(me))
            elif r == "/api/me/totp/confirm":
                out["codes"] = a.finish_totp(me, b.get("code", ""))
                a.end_sessions(me, keep=self.session())
            elif r == "/api/me/totp/stop":
                own_password()
                a.stop_totp(me)
            elif r == "/api/users":
                a.add_user(str(b.get("name", "")).strip(), b.get("role"), str(b.get("password", "")))
            elif re.fullmatch(r"/api/users/[\w.@-]{3,32}", r):
                a.change_user(r.rsplit("/", 1)[1], b.get("role"), str(b.get("password") or "") or None, bool(b.get("reset_totp")))
            elif r == "/api/tokens":
                out["token"] = a.add_token(me, b.get("name", ""), b.get("role"), int(b.get("days") or 0))
            elif r == "/api/alerts":
                rules = clean_rules(b)
                mon.settings.update(lambda s: s.update(alerts=rules))
            elif r == "/api/alerts/channels" or re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}", r):
                cid = r.rsplit("/", 1)[1]
                old = next((c for c in mon.alerts.channels() if c["id"] == cid), None)
                if cid != "channels" and not old:
                    raise ValueError("این کانال پیدا نشد")
                ch = clean_channel(b, old)
                if not old and len(mon.alerts.channels()) >= 20:
                    raise ValueError("حداکثر ۲۰ کانال")
                mon.settings.update(lambda s: s.update(channels=[ch if c["id"] == ch["id"] else c for c in s.get("channels", [])] + ([] if old else [ch])))
                mon.alerts.bad.pop(ch["id"], None)
                out["id"] = ch["id"]
            elif re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}/test", r):
                ch = next((c for c in mon.alerts.channels() if c["id"] == r.split("/")[4]), None)
                if not ch:
                    raise ValueError("این کانال پیدا نشد")
                try:
                    deliver(ch, {"kind": "test", "level": "info", "title": "پیام آزمایشی SUTAW Tunnel", "text": "اگر این را می‌بینید، این کانال کار می‌کند.", "tunnel": None,
                                 "time": int(time.time()), "server": mon.settings.get()["telegram"].get("label") or socket.gethostname()})
                except OSError as e:
                    raise ValueError(f"ارسال نشد: {e}") from None
                mon.alerts.bad.pop(ch["id"], None)
            elif r == "/api/backups":
                out.update(panel.backups.make("manual"))
                out["ok"] = True
            elif r == "/api/cert/issue":
                panel.web.start(str(b.get("name", ""))[:253])
            elif r == "/api/cert/custom":
                chain = str(b.get("cert", "")).strip().encode() + b"\n"
                names = re.findall(r"(?:DNS|IP Address):([^,\s]+)", openssl("x509", "-noout", "-ext", "subjectAltName", data=chain).decode())
                if not names:
                    raise ValueError("گواهی نام دامنه یا آی‌پی ندارد")
                panel.web.install(chain, str(b.get("key", "")).strip().encode() + b"\n", names[0], "custom")
            elif r == "/api/cert/remove":
                panel.web.remove()
            elif r == "/api/backups/config":
                panel.backups.save_config(b)
            else:
                return False
            self.send_json(200, out)
            return True

        def node_poll(self):
            b = self.body()
            key = self.headers.get("X-Key", "")
            nonce, sig = self.headers.get("X-Nonce", ""), self.headers.get("X-Sig", "")
            t = next((x for x in load_tunnels() if panel.mon.managed(x) and hmac.compare_digest(node_key(x["agent_token"]), key)), None)
            # Node clocks are often wrong, so there is no timestamp; TLS with the pinned certificate prevents replay.
            if not t or not re.fullmatch(r"[0-9a-f]{24}", nonce) or not hmac.compare_digest(sign(t["agent_token"], "0", nonce, self.raw), sig):
                return self.send_json(403, {"ok": False, "error": "unknown node"})
            if not panel.mon.links.fresh(t["id"]):
                panel.mon.st(t["id"])["next_diag"] = 0  # a node that just connected can explain a running outage
            self.send_json(200, panel.mon.links.poll(t["id"], clean_report(b), nonce, lambda: panel.mon.want(t["id"])))

        def tunnel_action(self, t, action, b):
            mon, tid = panel.mon, t["id"]
            if action == "test":
                return self.send_json(200, panel.start_test(t))
            if t["ctrl"]:
                raise ValueError("این تانل از پنل سرور مستر مدیریت می‌شود")
            if action == "ports":
                ports = re.sub(r"[,\s]+", " ", str(b.get("ports", "")).strip()) or "all"
                if load_global()["role"] == "foreign":
                    if not t["agent_token"]:
                        raise ValueError("پورت‌های این تانل روی سرور ایران تنظیم می‌شوند")
                    mon.node_call(t, "set_ports", ports=ports)
                rc, _, msg = panel.cli("tunnel-set-ports", str(tid), ports)
            elif action == "type":
                if b.get("dial") not in (None, "iran", "foreign"):
                    raise ValueError("جهت اتصال درست نیست")
                domain = b.get("domain")
                if domain is not None and not (isinstance(domain, str) and (domain == "" or (len(domain) <= 100 and DOMAIN_RE.fullmatch(domain)))):
                    raise ValueError("دامنه درست نیست")
                linked = mon.switch_type(t, b.get("type"), b.get("port") or "", b.get("dial"), domain)
                return self.send_json(200, {"ok": True, "linked": linked, "command": None if linked or load_global()["role"] != "iran" else
                                            panel.join_command_for(get_tunnel(tid))})
            elif action == "share":
                if load_global()["role"] != "iran":
                    raise ValueError("توزیع بار روی سرور ایران تنظیم می‌شود")
                members, mode = b.get("members"), b.get("mode")
                ids = {x["id"] for x in load_tunnels()}
                if mode not in ("rr", "source", "standby") or not isinstance(members, list) or len(members) > 15 or not all(
                        isinstance(m, dict) and m.get("id") in ids and isinstance(m.get("weight", 1), int) and 1 <= m.get("weight", 1) <= 10 for m in members):
                    raise ValueError("تنظیم توزیع بار درست نیست")
                share = " ".join(str(m["id"]) if m.get("weight", 1) == 1 else f"{m['id']}:{m['weight']}" for m in members)
                if not any(m["id"] != tid for m in members):
                    share = ""
                rc, _, msg = panel.cli("tunnel-set", str(tid), "--share", share or "none", "--lb", mode)
                if rc == 0:
                    mon.store.event(t, "share", "info", "توزیع بار تنظیم شد" if share else "توزیع بار خاموش شد", share)
            elif action == "acl":
                if load_global()["role"] != "iran":
                    raise ValueError("محدودیت آی‌پی روی سرور ایران تنظیم می‌شود")
                allow, block = clean_cidrs(b.get("allow")), clean_cidrs(b.get("block"))
                if b.get("preview"):
                    rc, out, msg = panel.cli("acl-preview", str(tid), allow, block)
                    if rc != 0:
                        raise ValueError(last_error(msg))
                    return self.send_json(200, {"ok": True, "rules": out.splitlines()[:300]})
                rc, _, msg = panel.cli("tunnel-set", str(tid), "--allow", allow or "none", "--block", block or "none")
                if rc == 0:
                    mon.store.event(t, "acl", "info", "محدودیت آی‌پی پورت‌ها تغییر کرد", f"allow: {len(allow.split())}, block: {len(block.split())}")
            elif action == "via":
                if load_global()["role"] != "iran":
                    raise ValueError("رله فقط وقتی پنل روی سرور ایران است")
                hops = b.get("hops")
                if not (isinstance(hops, list) and len(hops) <= 3 and all(isinstance(x, str) and valid_ip(x) for x in hops) and len(set(hops)) == len(hops)) \
                        or any(x in (load_global()["public_ip"], t["peer"]) for x in hops):
                    raise ValueError("آدرس رله درست نیست: IPv4 یک سرور سوم، حداکثر سه رله پشت هم")
                if b.get("preview"):
                    return self.send_json(200, {"ok": True, "commands": panel.relay_commands(t, hops)})
                linked = mon.apply_via(t, hops)
                manual = None if linked else f"sudo mdtun via {load_global()['public_ip']} {hops[-1] if hops else 'none'}"
                return self.send_json(200, {"ok": True, "linked": linked, "command": manual})
            elif action == "tune":
                tune = str(b.get("tune", ""))
                if len(tune) > 400 or not re.fullmatch(r"([a-z_]+=[a-z0-9]+(,[a-z_]+=[a-z0-9]+)*)?", tune):
                    raise ValueError("تنظیمات درست نیست")
                return self.send_json(200, {"ok": True, "linked": mon.apply_tune(t, tune)})
            elif action == "benchmark":
                types = [x for x in TYPES if x in (b.get("types") or [])]
                if not types:
                    raise ValueError("حداقل یک نوع تانل انتخاب کنید")
                mon.benchmark(t, types, min(10, max(1, int(b.get("secs") or 3))))
                rc, msg = 0, ""
            elif action == "heal":
                mon.reset_healing(tid)
                rc, msg = 0, ""
            elif action == "benchmark_stop":
                (mon.benches.get(tid) or {})["stop"] = True
                rc, msg = 0, ""
            elif action == "mtu":
                mon.tune_mtu(t)
                rc, msg = 0, ""
            elif action == "enable":
                mon.settings.set_tunnel(tid, quota_paused=None)
                rc, _, msg = panel.cli("tunnel-enable", str(tid), "yes" if b.get("on") else "no")
                if rc == 0:
                    mon.store.event(t, "pause", "info", "تانل دستی فعال شد" if b.get("on") else "تانل دستی متوقف شد")
            elif action == "settings":
                quota = float(b.get("quota_gb") or 0)
                if not 0 <= quota <= 1e6 or b.get("quota_action") not in ("notify", "pause"):
                    raise ValueError("سقف ترافیک درست نیست")
                order = [x for x in (b.get("order") or []) if x in PROTOCOLS]
                policy, degrade = b.get("policy", "balanced"), float(b.get("degrade_loss") or 20)
                switches = int(b.get("max_switches") or 4)
                if policy not in POLICIES or not 5 <= degrade <= 90 or not 1 <= switches <= 20:
                    raise ValueError("تنظیم مسیر پشتیبان درست نیست")
                name = str(b.get("name", "")).strip()
                rc, msg = 0, ""
                if name and name != t["name"]:
                    rc, _, msg = panel.cli("tunnel-set", str(tid), "--name", name)
                if rc == 0:
                    mon.settings.set_tunnel(tid, failover=bool(b.get("failover")), failback=bool(b.get("failback", True)), policy=policy,
                                            order=list(dict.fromkeys(order)), degrade_loss=degrade, max_switches=switches, quota_gb=quota, quota_action=b["quota_action"], quota_told=None)
            elif action == "update":
                mon.node_call(t, "update")
                rc, msg = 0, ""
            else:
                return self.send_json(404, {"ok": False, "error": "not found"})
            self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})

        def save_telegram(self, b):
            token, chat = str(b.get("token", "")).strip(), str(b.get("chat", "")).strip()
            label = str(b.get("label", "")).strip()[:40]
            if token and not re.fullmatch(r"\d{5,20}:[\w-]{20,80}", token):
                raise ValueError("توکن ربات درست نیست")
            if chat and not re.fullmatch(r"-?\d{3,20}|@\w{4,40}", chat):
                raise ValueError("شناسه چت درست نیست؛ عدد یا @channel باشد")

            def change(s):
                s["telegram"].update(chat=chat, label=label, enabled=bool(b.get("enabled")))
                if token:
                    s["telegram"]["token"] = token
            panel.mon.settings.update(change)
            self.send_json(200, {"ok": True})

        def do_DELETE(self):
            r = self.route()
            if r is None:
                return self.send_error(404)
            if not self.authorize("DELETE", r):
                return
            try:
                self.delete(r)
            except (ValueError, RuntimeError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

        def delete(self, r):
            a, me, last = panel.access, self.who["name"], r.rsplit("/", 1)[1]
            if re.fullmatch(r"/api/me/sessions/[0-9a-f]{12}", r):
                a.end_sessions(me, sid=last, everyone=self.who["role"] == "owner")
                return self.send_json(200, {"ok": True})
            if r == "/api/me/sessions":
                a.end_sessions(me, keep=self.session())
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/users/[\w.@-]{3,32}", r):
                a.delete_user(last)
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/tokens/[0-9a-f]{12}", r):
                return self.send_json(200, {"ok": True}) if a.delete_token(last) else self.send_json(404, {"ok": False, "error": "unknown token"})
            if re.fullmatch(r"/api/backups/[\w.-]+", r):
                panel.backups.delete(last)
                return self.send_json(200, {"ok": True})
            if re.fullmatch(r"/api/alerts/channels/[0-9a-f]{8}", r):
                panel.mon.settings.update(lambda s: s.update(channels=[c for c in s.get("channels", []) if c["id"] != last]))
                return self.send_json(200, {"ok": True})
            m = re.fullmatch(r"/api/tunnels/(\d+)", r)
            if m:
                t = get_tunnel(int(m.group(1)))
                if t and panel.mon.managed(t):
                    try:
                        panel.mon.node_call(t, "remove", timeout=10)
                    except Exception:
                        pass  # node offline: remove locally anyway
                rc, _, msg = panel.cli("tunnel-del", m.group(1), "--yes")
                if rc == 0 and t:
                    panel.mon.store.event(t, "delete", "info", "تانل حذف شد", t["peer"])
                    panel.mon.store.forget(t["id"])
                    panel.mon.links.forget(t["id"])
                    panel.mon.open_events.pop(t["id"], None)
                    panel.mon.settings.update(lambda s: s["tunnels"].pop(str(t["id"]), None))
                return self.send_json(200 if rc == 0 else 400, {"ok": rc == 0, "error": last_error(msg)})
            m = re.fullmatch(r"/api/invites/([0-9a-f]{8})", r)
            if m:
                inv = panel.load_invites()
                inv = {k: v for k, v in inv.items() if not k.startswith(m.group(1))}
                panel.save_invites(inv)
                return self.send_json(200, {"ok": True})
            self.send_json(404, {"ok": False, "error": "not found"})

        def redeem(self, ip):
            if panel.rate_limited(ip):
                return self.send_json(429, {"ok": False, "error": "too many attempts"})
            b = self.body()
            tok, claimed = str(b.get("token", "")), str(b.get("ip", ""))
            inv = panel.load_invites()
            if tok not in inv:
                panel.note_fail(ip)
                return self.send_json(403, {"ok": False, "error": "invalid or expired invite code"})
            if claimed != ip or not valid_ip(ip):
                return self.send_json(400, {"ok": False, "error": f"source address {ip} does not match {claimed} (NAT is not supported)"})
            item = inv.pop(tok)
            panel.save_invites(inv)
            args = ["tunnel-add", "--peer", ip, "--ports", item.get("ports", "all"), "--type", item.get("type", "gre"), "--code-only"]
            if item.get("name"):
                args += ["--name", item["name"]]
            rc, out, msg = panel.cli(*args)
            if rc != 0:
                inv = panel.load_invites()
                inv[tok] = item
                panel.save_invites(inv)
                return self.send_json(400, {"ok": False, "error": last_error(msg)})
            return self.send_json(200, {"ok": True, "code": out.splitlines()[-1].strip()})

    def _redeem_node(self, ip):
        if panel.rate_limited(ip):
            return self.send_json(429, {"ok": False, "error": "too many attempts"})
        if load_global()["role"] != "foreign":
            return self.send_json(400, {"ok": False, "error": "this panel is not a Foreign master"})
        b = self.body()
        tok, claimed = str(b.get("token", "")), str(b.get("ip", ""))
        used = {str(x) for x in (b.get("used") or []) if isinstance(x, str)}
        inv = panel.load_invites()
        if tok not in inv:
            panel.note_fail(ip)
            return self.send_json(403, {"ok": False, "error": "invalid or expired invite code"})
        if claimed != ip or not valid_ip(ip):
            return self.send_json(400, {"ok": False, "error": f"source address {ip} does not match {claimed} (NAT is not supported)"})
        mine = {t["local_tun"].rsplit(".", 1)[0] for t in load_tunnels() if t["peer"] != ip}
        existing = next((t for t in load_tunnels() if t["peer"] == ip), None)
        if existing and existing["local_tun"].rsplit(".", 1)[0] not in used:
            net = existing["local_tun"].rsplit(".", 1)[0]
        else:
            net = next((f"{MOTHER_NET}.{x}" for x in range(1, 255) if f"{MOTHER_NET}.{x}" not in mine | used), None)
        if not net:
            return self.send_json(400, {"ok": False, "error": "no free tunnel subnet"})
        item = inv.pop(tok)
        panel.save_invites(inv)
        agent_token = secrets.token_hex(32)
        name = item.get("name") or ""
        args = ["tunnel-add-managed", "--peer", ip, "--local-tun", net + ".2", "--peer-tun", net + ".1",
                "--ports", item.get("ports", "all"), "--name", name or f"iran-{ip.rsplit('.', 1)[1]}", "--agent-token", agent_token, "--type", item.get("type", "gre")]
        rc, _, msg = panel.cli(*args)
        if rc != 0:
            inv = panel.load_invites()
            inv[tok] = item
            panel.save_invites(inv)
            return self.send_json(400, {"ok": False, "error": last_error(msg)})
        return self.send_json(200, {"ok": True, "itun": net + ".1", "ftun": net + ".2", "agent_token": agent_token,
                                    "name": name or "master", "type": item.get("type", "gre"), "udp_port": ""})
    Handler.redeem_node = _redeem_node

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True
        request_queue_size = 64

        def handle_error(self, request, client_address):
            if not isinstance(sys.exc_info()[1], OSError):  # a closed browser tab is not worth a traceback
                super().handle_error(request, client_address)

        def finish_request(self, request, client_address):
            request.settimeout(15)
            try:
                tls = ((peek_hello(request) and panel.web.context()) or ctx).wrap_socket(request, server_side=True)
            except (OSError, ssl.SSLError):
                return
            try:
                self.RequestHandlerClass(tls, client_address, self)
            finally:
                try:
                    tls.close()
                except OSError:
                    pass

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(panel.cert, os.path.join(CONF_DIR, "panel.key"))
    panel.cli("ensure-tokens")
    threading.Thread(target=panel.mon.run, daemon=True).start()
    srv = Server(("0.0.0.0", panel.port), Handler)
    print(f"SUTAW-Gre panel listening on :{panel.port}{panel.base}", flush=True)
    srv.serve_forever()


def last_error(msg):
    lines = [l for l in msg.splitlines() if l.strip()]
    errs = [l[3:].strip() for l in lines if l.startswith("[x]") or l.startswith("[!]")]
    # The last line is often a generic "... rejected." summary; the line before it says why.
    specific = [e for e in errs if not re.fullmatch(r"\w+ rejected\.", e)]
    if specific:
        return specific[-1]
    if errs:
        return errs[-1]
    return lines[-1] if lines else ""


SYS_KEYS = ("hostname", "version", "cpus", "kernel", "arch", "os", "uptime", "load", "mem_total", "mem_used", "disk", "conntrack", "conntrack_max", "cpu")


def clean_cidrs(value):
    """A list of IPv4 addresses and ranges from the browser, as the space separated form the CLI takes."""
    if value is None:
        return ""
    if not isinstance(value, list) or len(value) > 64 or not all(isinstance(x, str) for x in value):
        raise ValueError("حداکثر ۶۴ آدرس در هر فهرست")
    res = []
    for item in value:
        m = re.fullmatch(r"([0-9.]+)(?:/([0-9]{1,2}))?", item.strip())
        if not m or not valid_ip(m.group(1)) or not 1 <= int(m.group(2) or 32) <= 32:
            raise ValueError("آدرس درست نیست: " + item[:40])
        res.append(item.strip())
    return " ".join(res)


def pool_active(t):
    """The tunnels that get new connections of a shared tunnel right now."""
    if not t.get("share"):
        return []
    try:
        with open(os.path.join(STATE, f"pool-{t['id']}")) as f:
            return [int(x) for x in f.read().split() if x.isdigit()]
    except OSError:
        return []


def clean_report(b):
    """Keep only the expected fields and types of a node report; it is shown in the panel."""
    def text(v, n=80):
        return str(v)[:n] if v is not None else None
    c = b.get("counters") if isinstance(b.get("counters"), dict) else {}
    lst = b.get("listen") if isinstance(b.get("listen"), dict) else None
    test = b.get("test") if isinstance(b.get("test"), dict) else None
    if test:
        res = test.get("result") if isinstance(test.get("result"), dict) else None
        steps = [{"name": text(x.get("name"), 120), "status": x.get("status") if x.get("status") in ("ok", "warn", "fail") else "skip",
                  "detail": text(x.get("detail"), 300)} for x in (test.get("steps") or [])[:60] if isinstance(x, dict)]
        if res:
            m = res.get("metrics") if isinstance(res.get("metrics"), dict) else {}
            res = {"verdict": res.get("verdict") if res.get("verdict") in ("ok", "warn", "fail") else "fail", "checks": steps,
                   "metrics": {str(k)[:30]: v for k, v in m.items() if v is None or isinstance(v, (int, float))}, "time": int(time.time())}
        test = {"state": test.get("state"), "steps": steps, "result": res, "error": text(test.get("error"), 300)}
    sysinfo = b.get("sys") if isinstance(b.get("sys"), dict) else {}
    job = b.get("job") if isinstance(b.get("job"), dict) else None
    if job:
        err = job.get("errors") if isinstance(job.get("errors"), dict) else {}
        job = {"state": "running" if job.get("state") == "running" else "done", "errors": {k: text(v, 300) for k, v in err.items() if k in TYPES}}
    return {"installable": [x for x in TYPES if x in (b.get("installable") or [])], "job": job,
            "sys": {k: text(v, 120) if isinstance(v, str) else v for k, v in sysinfo.items() if k in SYS_KEYS and isinstance(v, (str, int, float))},
            "version": text(b.get("version"), 20), "hostname": text(b.get("hostname")), "via": text(b.get("via"), 20), "types": [x for x in TYPES if x in (b.get("types") or [])],
            "type": b.get("type") if b.get("type") in TYPES else None, "iface": bool(b.get("iface")), "error": text(b.get("error"), 300),
            "counters": {k: c.get(k) if isinstance(c.get(k), int) else None for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets")},
            "listen": {k: [p for p in (lst.get(k) or [])[:3000] if isinstance(p, int)] for k in ("tcp", "udp")} if lst else None,
            "test": test, "results": b.get("results") if isinstance(b.get("results"), list) else [], "hold": b.get("hold") if isinstance(b.get("hold"), (int, float)) else 0}
