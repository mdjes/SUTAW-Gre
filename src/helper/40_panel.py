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
        self.sessions = {}
        self.fails = {}
        self.lock = threading.Lock()
        self.cli_lock = threading.Lock()
        self.invite_lock = threading.Lock()  # one code must never register two servers
        self.tests = {}
        self.cert = os.path.join(CONF_DIR, "panel.crt")
        with open(self.cert) as f:
            self.fp = hashlib.sha256(ssl.PEM_cert_to_DER_cert(f.read())).hexdigest()
        self.mon = Monitor(self)

    # --- auth
    def check_password(self, user, pw):
        salt, h = self.hash.split("$", 1)
        calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000).hex()
        return hmac.compare_digest(calc, h) and hmac.compare_digest(user, self.user)

    def rate_limited(self, ip):
        now = time.time()
        with self.lock:
            arr = [t for t in self.fails.get(ip, []) if now - t < 300]
            self.fails[ip] = arr
            return len(arr) >= 5

    def note_fail(self, ip):
        with self.lock:
            self.fails.setdefault(ip, []).append(time.time())

    def new_session(self):
        tok = secrets.token_urlsafe(32)
        with self.lock:
            self.sessions[tok] = time.time() + 12 * 3600
        return tok

    def valid_session(self, tok):
        with self.lock:
            exp = self.sessions.get(tok or "")
            if exp and exp > time.time():
                return True
            self.sessions.pop(tok or "", None)
        return False

    # --- CLI
    def cli(self, *args, timeout=240):
        with self.cli_lock:
            r = subprocess.run([CLI] + list(args), capture_output=True, text=True, timeout=timeout,
                               env=dict(os.environ, TERM="dumb"))
        clean = re.sub(r"\x1b\[[0-9;]*m", "", (r.stdout + "\n" + r.stderr)).strip()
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
    def state(self):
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
                managed=mon.managed(t), node_of_other=bool(t["ctrl"]),
                join=self.join_command_for(t) if g["role"] == "iran" and mon.managed(t) else None,
                link={"up": link, "hostname": rep.get("hostname") or legacy.get("hostname"), "version": rep.get("version") or legacy.get("version"),
                      "types": rep.get("types"), "installable": rep.get("installable"), "sys": rep.get("sys"), "error": rep.get("error"), "legacy": not link and bool(legacy)},
                health=mon.health(t) if t["enabled"] else {"score": None, "parts": []}, conns=(mon.conns or {}).get(t["id"]) if mon.conns is not None else None,
                busy=s["busy"], primary=cfg["primary"] or t["type"], backups=mon.candidates(t)[:6] if link else [],
                settings={k: cfg[k] for k in ("failover", "failback", "policy", "order", "degrade_loss", "quota_gb", "quota_action")}, quota_paused=bool(cfg.get("quota_paused")))
            out.append(item)
        inv = [{"token": k[:8], "name": v.get("name", ""), "ports": v.get("ports", "all"), "type": v.get("type", "gre"),
                "expires": v.get("expires"), "command": self.join_command(self.invite_code(k, v))}
               for k, v in sorted(self.load_invites().items(), key=lambda kv: kv[1].get("created", 0))]
        tg = mon.settings.get()["telegram"]
        return {"server": dict(mon.server_info, public_ip=g["public_ip"], role=g["role"], ssh_port=g["ssh_port"], panel_port=self.port,
                               user=self.user, latest=mon.latest["version"], types=mon.local_types, installable=mon.local_installable),
                "telegram": {"enabled": bool(tg.get("enabled")), "chat": tg.get("chat", ""), "has_token": bool(tg.get("token")), "label": tg.get("label", "")},
                "tunnels": out, "invites": inv, "now": int(time.time())}

    @staticmethod
    def join_command(code):
        return f"curl -fsSL -o sutaw-gre.sh {UPDATE_URL} && sudo bash sutaw-gre.sh join {code}"

    def join_command_for(self, t):
        raw = "|".join(["k", load_global()["public_ip"], t["peer"], t["local_tun"], t["peer_tun"], t["ports"], t["mtu"], t["type"],
                        t["udp_port"] or "-", t["agent_token"] or "-", str(self.port), self.fp])
        return self.join_command("SGJ-" + b64e(raw))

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
                if role == "iran" and linked:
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

    def test_status(self, tid):
        j = self.tests.get(tid)
        if not j:
            return {"state": "none"}
        return dict(j, elapsed=int(time.time() - j["started"]))

    # --- account, backup
    def save_account(self, user, pw):
        salt = os.urandom(16)
        cfg = parse_kv(PANEL_CONF)
        cfg.update(USER=user, HASH=salt.hex() + "$" + hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 200000).hex())
        tmp = PANEL_CONF + ".tmp"
        with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            f.writelines(f"{k}='{v}'\n" for k, v in cfg.items())
        os.replace(tmp, PANEL_CONF)
        try:
            os.unlink(os.path.join(STATE, "panel-first-password"))
        except OSError:
            pass
        self.user, self.hash = cfg["USER"], cfg["HASH"]
        with self.lock:
            self.sessions.clear()

    def backup(self):
        g = load_global()
        return {"app": "SUTAW-Gre", "format": 1, "version": HELPER_VERSION, "created": int(time.time()), "role": g["role"], "public_ip": g["public_ip"],
                "tunnels": {str(t["id"]): parse_kv(os.path.join(TUN_DIR, f"{t['id']}.conf")) for t in load_tunnels()},
                "settings": self.mon.settings.get()}

    def restore(self, b):
        if b.get("app") != "SUTAW-Gre" or b.get("format") != 1 or not isinstance(b.get("tunnels"), dict):
            raise ValueError("این فایل پشتیبان SUTAW-Gre نیست")
        if b.get("role") != load_global()["role"]:
            raise ValueError("این پشتیبان برای سرور ایران است، نه خارج" if b.get("role") == "iran" else "این پشتیبان برای سرور خارج است، نه ایران")
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, "tunnels"))
            for tid, conf in b["tunnels"].items():
                if not re.fullmatch(r"[1-9][0-9]{0,2}", str(tid)) or not isinstance(conf, dict):
                    raise ValueError("فایل پشتیبان خراب است")
                lines = []
                for k, v in conf.items():
                    if not re.fullmatch(r"[A-Z_]{1,20}", str(k)) or re.search(r"['\x00-\x1f]", str(v)):
                        raise ValueError("فایل پشتیبان خراب است")
                    lines.append(f"{k}='{v}'\n")
                with open(os.path.join(d, "tunnels", f"{tid}.conf"), "w") as f:
                    f.writelines(lines)
            rc, _, msg = self.cli("restore-dir", d)
        if rc != 0:
            raise ValueError(last_error(msg))
        st = b.get("settings")
        if isinstance(st, dict) and isinstance(st.get("telegram", {}), dict) and isinstance(st.get("tunnels", {}), dict):
            self.mon.settings.update(lambda s: (s.clear(), s.update(telegram=st.get("telegram", {}), tunnels=st.get("tunnels", {}))))
        self.mon.store.event(None, "restore", "info", "تنظیمات از فایل پشتیبان برگردانده شد", f"{len(b['tunnels'])} تانل")


def run_panel():
    panel = Panel()

    class Handler(BaseHTTPRequestHandler):
        server_version = "SUTAW"
        sys_version = ""
        timeout = 30

        def log_message(self, fmt, *args):
            pass

        def send_json(self, code, obj, extra=None):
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

        def authed(self, mutating=False):
            if not panel.valid_session(self.session()):
                self.send_json(401, {"ok": False, "error": "auth"})
                return False
            if mutating and self.headers.get("X-SUTAW") != "1":
                self.send_json(403, {"ok": False, "error": "csrf"})
                return False
            return True

        def route(self):
            path = self.path.split("?", 1)[0]
            if not path.startswith(panel.base):
                return None
            return "/" + path[len(panel.base):]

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
                return self.send_json(200, {"ok": panel.valid_session(self.session())})
            if not self.authed():
                return
            if r == "/api/state":
                return self.send_json(200, panel.state())
            query = dict(urllib.parse.parse_qsl(self.path.partition("?")[2]))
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
                job, past = panel.mon.benches.get(tid), panel.mon.store.benches(tid)
                job = dict(job, results=[dict(x) for x in job["results"]]) if job else None
                for run in past + ([job] if job else []):
                    rank(run["results"], policy)
                return self.send_json(200, {"job": job, "history": past, "policy": policy})
            if r == "/api/protocols":
                return self.send_json(200, {"protocols": list(PROTOCOLS.values())})
            if r == "/api/events":
                return self.send_json(200, {"events": panel.mon.store.events(300)})
            if r == "/api/backup":
                return self.send_json(200, panel.backup(), {"Content-Disposition": f'attachment; filename="sutaw-backup-{time.strftime("%Y%m%d-%H%M")}.json"'})
            self.send_error(404)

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
                    if panel.rate_limited(ip):
                        return self.send_json(429, {"ok": False, "error": "too many attempts, wait 5 minutes"})
                    b = self.body()
                    if panel.check_password(str(b.get("user", "")), str(b.get("password", ""))):
                        tok = panel.new_session()
                        return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s={tok}; Path={panel.base}; HttpOnly; Secure; SameSite=Strict; Max-Age=43200"})
                    panel.note_fail(ip)
                    return self.send_json(403, {"ok": False, "error": "wrong username or password"})
                if not self.authed(mutating=True):
                    return
                if r == "/api/logout":
                    with panel.lock:
                        panel.sessions.pop(self.session() or "", None)
                    return self.send_json(200, {"ok": True}, {"Set-Cookie": f"sutaw_s=; Path={panel.base}; Max-Age=0"})
                if r == "/api/restore":
                    panel.restore(self.body(1 << 20))
                    return self.send_json(200, {"ok": True})
                b = self.body()
                ttype = b.get("type", "gre")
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
                if r == "/api/telegram":
                    return self.save_telegram(b)
                if r == "/api/telegram/test":
                    if not panel.mon.telegram("✅ پیام آزمایشی پنل SUTAW-Gre", wait=True):
                        raise ValueError("پیام ارسال نشد. تلگرام از این سرور باز نیست و هیچ سرور خارجی هم به پنل وصل نیست.")
                    return self.send_json(200, {"ok": True})
                if r == "/api/account":
                    user, new = str(b.get("user", "")).strip(), str(b.get("new", ""))
                    if panel.rate_limited(ip) or not panel.check_password(panel.user, str(b.get("current", ""))):
                        panel.note_fail(ip)
                        raise ValueError("رمز فعلی درست نیست")
                    if not re.fullmatch(r"[A-Za-z0-9_.@-]{3,32}", user) or len(new) < 8:
                        raise ValueError("نام کاربری ۳ تا ۳۲ حرف انگلیسی و رمز جدید حداقل ۸ حرف باشد")
                    panel.save_account(user, new)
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
                self.send_error(404)
            except (ValueError, KeyError, RuntimeError) as e:
                self.send_json(400, {"ok": False, "error": str(e)})
            except subprocess.TimeoutExpired:
                self.send_json(504, {"ok": False, "error": "operation timed out"})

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
                linked = mon.switch_type(t, b.get("type"), b.get("port") or "", b.get("dial"))
                return self.send_json(200, {"ok": True, "linked": linked, "command": None if linked or load_global()["role"] != "iran" else
                                            panel.join_command_for(get_tunnel(tid))})
            elif action == "benchmark":
                types = [x for x in TYPES if x in (b.get("types") or [])]
                if not types:
                    raise ValueError("حداقل یک نوع تانل انتخاب کنید")
                mon.benchmark(t, types, min(10, max(1, int(b.get("secs") or 3))))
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
                if policy not in POLICIES or not 5 <= degrade <= 90:
                    raise ValueError("تنظیم مسیر پشتیبان درست نیست")
                name = str(b.get("name", "")).strip()
                rc, msg = 0, ""
                if name and name != t["name"]:
                    rc, _, msg = panel.cli("tunnel-set", str(tid), "--name", name)
                if rc == 0:
                    mon.settings.set_tunnel(tid, failover=bool(b.get("failover")), failback=bool(b.get("failback", True)), policy=policy,
                                            order=list(dict.fromkeys(order)), degrade_loss=degrade, quota_gb=quota, quota_action=b["quota_action"], quota_told=None)
            elif action == "update":
                mon.node_call(t, "update")
                rc, msg = 0, ""
            else:
                return self.send_error(404)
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
            if not self.authed(mutating=True):
                return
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
            self.send_error(404)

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
                tls = ctx.wrap_socket(request, server_side=True)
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
            "version": text(b.get("version"), 20), "hostname": text(b.get("hostname")), "types": [x for x in TYPES if x in (b.get("types") or [])],
            "type": b.get("type") if b.get("type") in TYPES else None, "iface": bool(b.get("iface")), "error": text(b.get("error"), 300),
            "counters": {k: c.get(k) if isinstance(c.get(k), int) else None for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets")},
            "listen": {k: [p for p in (lst.get(k) or [])[:3000] if isinstance(p, int)] for k in ("tcp", "udp")} if lst else None,
            "test": test, "results": b.get("results") if isinstance(b.get("results"), list) else [], "hold": b.get("hold") if isinstance(b.get("hold"), (int, float)) else 0}
