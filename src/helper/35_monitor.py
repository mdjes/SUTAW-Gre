# ------------------------------------------------------------------ monitoring, diagnosis, failover
TYPE_NAMES = {k: p["name"] for k, p in PROTOCOLS.items()}
# Order in which backups are tried when the user did not choose one: kernel types first, then encrypted, then carried in TCP.
FAILOVER_ORDER = ("vxlan", "gre-udp", "wireguard", "gre", "openvpn-udp", "ipip", "openvpn-tcp", "wg-fake", "wg-tls", "wg-wss", "geneve", "gue", "ipip-udp", "gretap", "wg-quic", "wg-kcp", "wg-hy2", "wg-hy2-obfs",
                  "wg-h2", "wg-grpc", "wg-tcp", "wg-rathole", "wg-frp", "wg-ws", "wg-frp-ws", "wg-ssh", "wg-phts", "wg-otls", "wg-ohttp", "wg-icmp", "dns",
                  "reality", "bp-stealth", "bp-wssmux", "bp-kcp", "bp-quic", "bh-tcp", "bh-tcpmux", "bh-wsmux", "bh-wssmux", "bh-ws", "bh-wss", "bh-udp")
BACKOFF = (120, 300, 600, 1200, 1800)   # wait after each failover round in which nothing connected
FAILBACK_EVERY, FAILBACK_NEED = int(os.environ.get("SUTAW_FAILBACK_EVERY", "300")), 3  # the first choice must pass this many checks in a row before going back
DEGRADED_FOR = 180                      # seconds of heavy loss before a better type is looked for
PING_EVERY = 3
DOWN_AFTER = 4          # failed pings in a row before a tunnel counts as down
FAILOVER_AFTER = 20     # seconds down before the tunnel type is changed automatically
REBUILD_LIMIT, REBUILD_WINDOW = 3, 900   # automatic rebuilds of one tunnel, per this many seconds
REBUILD_WAIT = 25         # how long a rebuilt tunnel gets to answer before another type is tried
SWITCH_WINDOW = 3600      # "max_switches" automatic type changes per this many seconds
LINK_FRESH = 40         # a node that reported within this many seconds is connected to the panel


def proto_label(t):
    net = PROTOCOLS[t["type"]]["net"]
    if net in ("gre", "ipip"):
        return f"{TYPE_NAMES[t['type']]} (پروتکل {'47' if net == 'gre' else '4'})"
    if net in ("icmp", "dns"):
        return f"{TYPE_NAMES[t['type']]} ({'ICMP' if net == 'icmp' else 'UDP 53'})"
    return f"{TYPE_NAMES[t['type']]} ({net.upper()} {udp_port(t)})"


def udp_port(t):
    if t["udp_port"]:
        return int(t["udp_port"])
    b, c = (int(x) for x in t["local_tun"].split(".")[1:3])
    return 21000 + c + (256 if b == 201 else 0)


def newer_version(a, b):
    return [int(x) for x in re.findall(r"\d+", a)[:3]] > [int(x) for x in re.findall(r"\d+", b)[:3]]


def fmt_dur(sec):
    sec = int(sec)
    if sec < 60:
        return f"{sec} ثانیه"
    if sec < 3600:
        return f"{sec // 60} دقیقه"
    return f"{sec // 3600} ساعت و {sec % 3600 // 60} دقیقه"


class Links:
    """Master side of the node links: latest report per tunnel, command queue and results."""

    def __init__(self):
        self.cond = threading.Condition()
        self.items = {}

    def item(self, tid):
        return self.items.setdefault(tid, {"at": 0, "seq": 0, "report": None, "queue": [], "results": {}, "nudge": False, "nonces": deque(maxlen=200)})

    def fresh(self, tid):
        with self.cond:
            it = self.items.get(tid)
            return bool(it and time.time() - it["at"] < LINK_FRESH)

    def report(self, tid):
        with self.cond:
            it = self.items.get(tid)
            return dict(it["report"]) if it and it["report"] else None

    def forget(self, tid):
        with self.cond:
            self.items.pop(tid, None)

    def poll(self, tid, body, nonce, want):
        """Handle one node request; waits up to body['hold'] seconds for something to send."""
        with self.cond:
            it = self.item(tid)
            if nonce in it["nonces"]:
                raise ValueError("replay")
            it["nonces"].append(nonce)
            for r in body.get("results") or []:
                if isinstance(r, dict) and r.get("id") in it["results"]:
                    it["results"][r["id"]] = r
            it["report"], it["at"], it["seq"] = body, time.time(), it["seq"] + 1
            self.cond.notify_all()
            seq = it["seq"]
            end = time.time() + min(max(float(body.get("hold") or 0), 0), 15)
            while not it["queue"] and not it["nudge"] and it["seq"] == seq and time.time() < end:
                self.cond.wait(end - time.time())
            it["at"] = time.time()
            it["nudge"] = False
            cmds, it["queue"] = it["queue"], []
        return {"ok": True, "cmds": cmds, "want": want()}

    def nudge(self, tid):
        with self.cond:
            self.item(tid)["nudge"] = True
            self.cond.notify_all()

    def next_report(self, tid, timeout=10):
        """Ask the node for a new report and wait for it."""
        with self.cond:
            it = self.item(tid)
            seq = it["seq"]
            it["nudge"] = True
            self.cond.notify_all()
            self.cond.wait_for(lambda: it["seq"] > seq, timeout)
            return dict(it["report"]) if it["seq"] > seq else None

    def call(self, tid, cmd, timeout=20, **kw):
        rid = secrets.token_hex(8)
        with self.cond:
            it = self.item(tid)
            it["results"][rid] = None
            it["queue"].append(dict(kw, cmd=cmd, id=rid))
            self.cond.notify_all()
            try:
                if not self.cond.wait_for(lambda: it["results"][rid] is not None, timeout):
                    it["queue"] = [c for c in it["queue"] if c["id"] != rid]
                    raise RuntimeError("نود در زمان مقرر پاسخ نداد")
                res = it["results"][rid]
            finally:
                it["results"].pop(rid, None)
        if not res.get("ok"):
            raise RuntimeError(res.get("error") or "سرور مقابل بدون توضیح رد کرد")
        return res


class Settings:
    def __init__(self):
        self.lock = threading.Lock()

    def get(self):
        s = read_json(SETTINGS, {})
        s.setdefault("telegram", {})
        s.setdefault("tunnels", {})
        return s

    def tunnel(self, tid):
        return dict({"failover": True, "failback": True, "policy": "balanced", "order": [], "primary": "", "degrade_loss": 20, "max_switches": 4,
                     "quota_gb": 0, "quota_action": "notify"}, **self.get()["tunnels"].get(str(tid), {}))

    def update(self, fn):
        with self.lock:
            s = self.get()
            fn(s)
            os.makedirs(CONF_DIR, exist_ok=True)
            write_json(SETTINGS, s)

    def set_tunnel(self, tid, **kw):
        self.update(lambda s: s["tunnels"].setdefault(str(tid), {}).update(kw))


class Monitor:
    def __init__(self, panel):
        self.panel = panel
        self.store = Store()
        self.links = Links()
        self.settings = Settings()
        self.s = {}
        self.server_info = {}
        self.local_types, self.local_installable = None, []
        self.cpu = None
        self.benches, self.bench_lock = {}, threading.Lock()
        self.conns = None
        self.latest = {"version": None, "checked": 0}
        self.switch_lock = threading.Lock()
        self.pool = ThreadPoolExecutor(max_workers=16)
        self.alerts = Alerts(self)
        # Outages left open by a previous run are closed or reopened by what the pings show now.
        self.open_events = {tid: eid for eid, tid in self.store.q("SELECT id,tid FROM events WHERE end IS NULL AND kind='down'")}
        self.closed_events = {}   # tid -> (event, time): a repair can still report after the tunnel answered again
        for x in self.store.incidents(200):   # a port that was still silent before a restart stays the same incident
            if x["kind"] == "service" and x["end"] is None and x["tid"] is not None and "port" in x:
                self.st(x["tid"])["svc"][x["port"]] = {"up": False, "bad": 4, "eid": x["id"]}
        self.alerts.told.update(("down", tid) for tid in self.open_events)

    # --- node access
    def managed(self, t):
        """True when this panel is the master of the tunnel (not a node of another panel)."""
        return bool(t["agent_token"]) and not t["ctrl"] and not (
            load_global()["role"] == "iran" and t["local_tun"].startswith(MOTHER_NET + "."))

    def legacy(self, t):
        return load_global()["role"] == "foreign" and self.managed(t) and not self.links.fresh(t["id"])

    def node_call(self, t, cmd, timeout=20, **kw):
        if self.links.fresh(t["id"]):
            return self.links.call(t["id"], cmd, timeout, **kw)
        if self.legacy(t):
            return agent_call(t, cmd, timeout, **kw)
        raise RuntimeError("سرور مقابل به پنل وصل نیست")

    def want(self, tid):
        t = get_tunnel(tid) or {}
        want = {"type": t.get("type"), "udp_port": t.get("udp_port", ""), "mtu": t.get("mtu"), "dial": t.get("dial"), "domain": t.get("domain", ""),
                "tune": t.get("tune", "")}
        # Only once a route was chosen here: one set by hand on the other server is left alone.
        hops = self.settings.tunnel(tid).get("hops")
        if hops is not None:
            want["via"] = hops[-1] if hops else ""
        return want

    def hops(self, t):
        """The relays of a tunnel, from this server towards the other one."""
        h = self.settings.tunnel(t["id"]).get("hops")
        return h if h is not None else [t["via"]] if t.get("via") else []

    def apply_via(self, t, hops):
        """Route a tunnel through relays, or straight again. With a linked node a route that does not answer is undone."""
        s, tid = self.st(t["id"]), t["id"]
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        linked = self.links.fresh(tid)
        if linked and newer_version("6.0.0", (self.links.report(tid) or {}).get("version") or "0"):
            raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
        before = self.hops(t)
        route = " ← ".join(hops) if hops else "مستقیم"

        def use(h):
            self.settings.set_tunnel(tid, hops=h)
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--via", h[0] if h else "none")
            if rc != 0:
                raise RuntimeError(last_error(msg))
            self.links.nudge(tid)
        if not linked:
            try:
                use(hops)
            except RuntimeError as e:
                self.settings.set_tunnel(tid, hops=before)
                raise ValueError(str(e)) from None
            self.store.event(t, "route", "info", f"مسیر این سرور: {route}", "سرور مقابل باید با دستور mdtun via هماهنگ شود.")
            return False
        was_up = s["up"]
        s["busy"] = "switch"

        def go():
            with self.switch_lock:
                try:
                    self.set_op(tid, "switch", "در حال تغییر مسیر روی دو سرور...")
                    # The other server gets the new route first; it keeps reaching the panel over the public path.
                    self.settings.set_tunnel(tid, hops=hops)
                    self.links.nudge(tid)
                    self.links.next_report(tid)
                    use(hops)
                    if self.answers(t, 40):
                        self.set_op(tid, "switch", f"مسیر تانل: {route}", True, True)
                        self.store.event(t, "route", "ok", f"مسیر تانل عوض شد: {route}")
                    elif was_up:
                        use(before)
                        self.set_op(tid, "switch", "مسیر تازه جواب نداد؛ به مسیر قبلی برگشت. دستور رله را اجرا کرده‌اید؟", True, False)
                        self.store.event(t, "route", "warn", f"مسیر {route} جواب نداد", "تنظیم به مسیر قبلی برگشت.")
                    else:
                        self.set_op(tid, "switch", "مسیر تازه هم جواب نداد", True, False)
                except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
                    self.settings.set_tunnel(tid, hops=before)
                    self.set_op(tid, "switch", str(e), True, False)
                finally:
                    s["busy"] = None
        threading.Thread(target=go, daemon=True).start()
        return True

    # --- sampling
    def st(self, tid):
        return self.s.setdefault(tid, {
            "rtt": deque(maxlen=80), "rx_rate": deque(maxlen=80), "tx_rate": deque(maxlen=80), "loss": deque(maxlen=20),
            "last_rtt": None, "fails": 0, "oks": 0, "up": None, "since": None, "prev": None, "busy": None, "op": None, "diag": None,
            "min": None, "acc": [0, 0, 0.0, 0, 0], "next_failover": 0, "next_diag": 0, "rounds": 0, "bad_since": None, "next_improve": 0, "next_back": 0, "back_ok": 0, "base": None, "svc": {}, "rx": None, "tx": None,
            "rebuilt": False, "rebuilds": deque(), "switches": deque(), "limit_told": False, "mtu_bad": False})

    def sample(self, t):
        s, now = self.st(t["id"]), time.time()
        c = iface_counters(t["iface"])
        rx, tx = c["rx_bytes"], c["tx_bytes"]
        s["rx"], s["tx"] = rx, tx
        drx = dtx = 0
        if rx is not None:
            if s["prev"] is None:
                row = self.store.q("SELECT rx,tx FROM counters WHERE tid=?", t["id"])
                s["prev"] = (row[0][0], row[0][1], None) if row else (rx, tx, None)
            prx, ptx, pt = s["prev"]
            # The interface is recreated on every change, which resets its counters.
            drx, dtx = (rx - prx if rx >= prx else rx), (tx - ptx if tx >= ptx else tx)
            if pt:
                s["rx_rate"].append(drx * 8 / max(now - pt, 0.1))
                s["tx_rate"].append(dtx * 8 / max(now - pt, 0.1))
            s["prev"] = (rx, tx, now)
        rtt = ping_stats(t["peer_tun"], count=1, iface=t["iface"], timeout=1)["avg"] if rx is not None else None
        s["last_rtt"] = rtt
        s["rtt"].append(rtt)
        s["loss"].append(0 if rtt is not None else 1)
        self.account(t, s, int(now), rtt, drx, dtx)
        if rtt is not None:
            s["oks"], s["fails"] = s["oks"] + 1, 0
        else:
            s["fails"], s["oks"] = s["fails"] + 1, 0
        if s["oks"] >= 2 and s["up"] is not True:
            self.on_up(t, s)
        elif s["fails"] >= DOWN_AFTER and s["up"] is not False and s["busy"] not in ("switch", "mtu"):
            self.on_down(t, s)

    def account(self, t, s, now, rtt, drx, dtx):
        minute = now - now % 60
        if s["min"] is not None and s["min"] != minute:
            n, ok, rsum, arx, atx = s["acc"]
            self.store.add_minute(t["id"], s["min"], n, ok, rsum / ok if ok else None, arx, atx)
            if s["prev"]:
                self.store.run("INSERT OR REPLACE INTO counters(tid,rx,tx,created) VALUES(?,?,?,?)", t["id"], s["prev"][0], s["prev"][1], t["created"])
            s["acc"] = [0, 0, 0.0, 0, 0]
        s["min"] = minute
        a = s["acc"]
        a[0] += 1
        if rtt is not None:
            a[1] += 1
            a[2] += rtt
        a[3] += drx
        a[4] += dtx

    def on_up(self, t, s):
        was_known = s["up"] is not None
        s["up"], s["since"], s["diag"], s["rebuilt"] = True, time.time(), None, False
        self.pool_refresh()
        eid = self.open_events.pop(t["id"], None)
        if eid:
            self.closed_events[t["id"]] = (eid, time.time())
            start = self.store.q("SELECT t FROM events WHERE id=?", eid)[0][0]
            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
            was = (self.store.incident(eid) or {}).get("type")
            self.store.note_incident(eid, recovery=f"تانل با تغییر نوع به {TYPE_NAMES[t['type']]} دوباره وصل شد" if was and was != t["type"]
                                     else "تانل با همان نوع دوباره وصل شد")
            self.alerts.add("up", f"تانل «{t['name']}» دوباره وصل شد", f"مدت قطعی: {fmt_dur(time.time() - start)}\nنوع تانل: {TYPE_NAMES[t['type']]}", t)
        elif not was_known and not self.store.q("SELECT 1 FROM minute WHERE tid=? LIMIT 1", t["id"]):
            self.store.event(t, "up", "ok", "تانل برای اولین بار وصل شد", proto_label(t))

    def on_down(self, t, s):
        s["up"], s["since"] = False, time.time() - s["fails"] * PING_EVERY
        self.pool_refresh()
        s["next_diag"] = 0
        if t["id"] not in self.open_events:
            self.open_events[t["id"]] = self.store.event(t, "down", "bad", "تانل قطع شد", "در حال پیدا کردن علت...", open_=True)
            self.store.run("UPDATE events SET t=? WHERE id=?", int(s["since"]), self.open_events[t["id"]])
            self.store.note_incident(self.open_events[t["id"]], type=t["type"], peer=t["peer"], via=t.get("via") or "",
                                     here=load_global()["role"])
            s["announce"] = True
        else:
            s["since"] = self.store.q("SELECT t FROM events WHERE id=?", self.open_events[t["id"]])[0][0]

    def note(self, tid, action):
        """Record what was done about the outage that is open, or that ended a moment ago."""
        eid = self.open_events.get(tid)
        if not eid:
            eid, at = self.closed_events.get(tid, (None, 0))
            if time.time() - at > 90:
                return
        if eid:
            self.store.note_incident(eid, action=action)

    def pool_refresh(self):
        """A server stopped or started answering: shared ports move at once, without waiting for the health timer."""
        if load_global()["role"] == "iran" and any(t.get("share") for t in load_tunnels()):
            threading.Thread(target=lambda: self.panel.cli("pool-refresh"), daemon=True).start()

    # --- diagnosis
    def diagnose(self, t):
        """Find out why a tunnel does not answer. Returns {code, title, hint}."""
        d = self.find_cause(t)
        if t["via"] and d["code"] not in ("local_down", "no_internet"):
            d["hint"] += f" این تانل از رله‌ی {t['via']} می‌گذرد: روشن بودن رله و دستور mdtun relay-list روی آن را هم بررسی کنید."
        return d

    @staticmethod
    def resources():
        """Load and firewall table of this server at the moment of the outage."""
        facts = [f"بار پردازنده‌ی این سرور: {os.getloadavg()[0]:.1f} روی {os.cpu_count()} هسته"]
        used, limit = (read_int("/proc/sys/net/netfilter/" + x) for x in ("nf_conntrack_count", "nf_conntrack_max"))
        if used is not None and limit:
            facts.append(f"جدول اتصال‌های فایروال (conntrack) {100 * used / limit:.0f}٪ پر است")
        return facts

    def find_cause(self, t):
        here, there = ("ایران", "خارج") if load_global()["role"] == "iran" else ("خارج", "ایران")
        proto = proto_label(t)
        facts = self.resources()

        def res(code, title, hint, sure="likely"):
            # sure: "yes" when the cause itself was observed, "likely" when it is the best reading of what was measured.
            return {"code": code, "title": title, "hint": hint, "sure": sure, "facts": facts, "at": int(time.time())}
        before = iface_counters(t["iface"])
        if before["rx_packets"] is None:
            facts.append("رابط تانل روی این سرور وجود ندارد")
            return res("local_down", f"تانل روی همین سرور ({here}) بالا نیست",
                       "پنل سعی می‌کند آن را دوباره بسازد. اگر درست نشد، سرویس را از تنظیمات ری‌استارت کنید.", "yes")
        facts.append("رابط تانل روی این سرور بالا است")
        if self.links.fresh(t["id"]):
            facts.append(f"سرور {there} روشن است و به پنل گزارش می‌دهد")
            a = self.links.next_report(t["id"])
            if a and not a.get("iface"):
                facts.append(f"سرور {there} گزارش داد رابط تانلش وجود ندارد")
                return res("node_iface_down", f"تانل روی سرور {there} بالا نیست", "سرور مقابل روشن و به پنل وصل است؛ دستور ساخت دوباره‌ی تانل برایش فرستاده شد.", "yes")
            if a and a.get("type") != t["type"]:
                why = f" خطای نود: {a['error']}" if a.get("error") else ""
                facts.append(f"نوع تانل این سرور: {TYPE_NAMES[t['type']]}، سرور {there}: {TYPE_NAMES.get(a.get('type'), '?')}")
                return res("type_mismatch", "نوع تانل در دو سرور یکی نیست",
                           f"این سرور {TYPE_NAMES[t['type']]} و سرور {there} {TYPE_NAMES.get(a.get('type'), '?')} است؛ نود باید خودکار هماهنگ شود.{why}", "yes")
            if a and is_forward(t["type"]):
                facts.append("داده‌ی آزمایشی از داخل تانل رد نشد")
                return res("forward_blocked", f"داده‌ای بین {there} و {here} روی {proto} رد نمی‌شود",
                           f"سرور {there} باید به پورت {udp_port(t)} سرور {here} وصل شود. یا این پورت در مسیر فیلتر است، یا فایروال دیتاسنتر آن را بسته است.")
            if a:
                # Both ends keep sending; each end's receive counter shows which direction gets through.
                before = iface_counters(t["iface"])
                end = time.time() + 9
                while time.time() < end:
                    ping_stats(t["peer_tun"], count=5, interval=0.2, iface=t["iface"])
                    time.sleep(1)
                b = self.links.next_report(t["id"])
                after = iface_counters(t["iface"])
                if b and b.get("iface") and after["rx_packets"] is not None:
                    arrived = (b["counters"].get("rx_packets") or 0) - (a["counters"].get("rx_packets") or 0)
                    returned = after["rx_packets"] - (before["rx_packets"] or 0)
                    facts.append(f"در چند ثانیه پینگ داخل تانل، {max(arrived, 0)} بسته به سرور {there} رسید و {max(returned, 0)} بسته برگشت")
                    if arrived <= 2:
                        return res("forward_blocked", f"بسته‌های {proto} از {here} به {there} نمی‌رسند",
                                   "هر دو سرور روشن‌اند، پس احتمالاً این پروتکل در مسیر فیلتر شده یا فایروالی جلوی آن است. ری‌استارت معمولاً کمکی نمی‌کند؛ نوع تانل را عوض کنید.")
                    if returned <= 2:
                        return res("return_blocked", f"جواب‌های {proto} از {there} به {here} برنمی‌گردند",
                                   f"بسته‌ها به سرور {there} می‌رسند ولی مسیر برگشت بسته است. نوع تانل باید عوض شود.")
                    return res("icmp_only", "بسته‌ها رد و بدل می‌شوند ولی پینگ داخل تانل جواب ندارد", f"فایروال سرور {there} را بررسی کنید.")
                facts.append("اندازه‌گیری دوم کامل نشد")
                return res("unknown", "علت قطعی مشخص نشد",
                           f"سرور {there} بار اول جواب داد ولی اندازه‌گیری کامل نشد. پنل دو دقیقه‌ی دیگر دوباره بررسی می‌کند.", "unknown")
        else:
            facts.append(f"سرور {there} الان به پنل گزارش نمی‌دهد")
        pub = ping_stats(t["peer"], count=4, interval=0.3)
        facts.append(f"پینگ آی‌پی {t['peer']} بیرون از تانل جواب نداد" if pub["avg"] is None
                     else f"پینگ آی‌پی {t['peer']} بیرون از تانل: {pub['avg']:.0f} میلی‌ثانیه")
        if pub["avg"] is None:
            # Pings abroad are often filtered; another live tunnel or node proves that this server is online.
            online = any(x["id"] != t["id"] and (self.st(x["id"])["up"] or self.links.fresh(x["id"])) for x in load_tunnels())
            net = [1] if online else list(self.pool.map(lambda h: ping_stats(h, count=2, interval=0.3)["avg"], ("1.1.1.1", "8.8.8.8", "4.2.2.4")))
            facts.append("تانل یا سرور دیگری از همین سرور وصل است، پس اینترنت آن کار می‌کند" if online else
                         "پینگ 1.1.1.1 و 8.8.8.8 و 4.2.2.4 هم جواب نداد" if not any(x is not None for x in net) else "پینگ مقصدهای دیگر اینترنت جواب داد")
            if not any(x is not None for x in net):
                return res("no_internet", f"اینترنت بین‌الملل سرور {here} احتمالاً قطع است",
                           "نه سرور مقابل به پینگ جواب می‌دهد و نه هیچ مقصد خارجی دیگر. به احتمال زیاد مشکل از دیتاسنتر یا اینترنت کشور است، نه از تانل.")
            return res("peer_unreachable", f"سرور {there} ({t['peer']}) در دسترس نیست",
                       "این سرور اینترنت دارد ولی آی‌پی مقابل جواب نمی‌دهد: سرور خاموش است، آی‌پی فیلتر شده، یا پینگ آن بسته است.")
        why = ("سرور به پنل گزارش می‌داد ولی دیگر وصل نیست؛ احتمالاً سرویس تانل روی آن متوقف شده یا سرور ری‌استارت شده است."
               if self.links.report(t["id"]) else
               "برای تشخیص دقیق و تغییر خودکار نوع تانل، دستور اتصال این تانل را یک بار روی سرور مقابل اجرا کنید.")
        return res("peer_silent", f"سرور {there} روشن است ولی تانل {proto} جواب نمی‌دهد", "یا این پروتکل در مسیر فیلتر شده یا سرویس تانل روی آن سرور متوقف است. " + why, "unknown")

    # --- limits: a path that keeps failing must not turn into a restart loop or an endless switching of types
    def allowance(self, t, kind):
        """(automatic actions of this kind left now, when the next one is free again or 0)."""
        s = self.st(t["id"])
        limit, window = (REBUILD_LIMIT, REBUILD_WINDOW) if kind == "rebuilds" else (self.settings.tunnel(t["id"])["max_switches"], SWITCH_WINDOW)
        done = s[kind]
        while done and done[0] <= time.time() - window:
            done.popleft()
        return max(0, limit - len(done)), int(done[-limit] + window) if len(done) >= limit > 0 else 0

    def may_rebuild(self, t):
        if not self.allowance(t, "rebuilds")[0]:
            self.note(t["id"], "ساخت دوباره‌ی خودکار موقتاً متوقف است؛ در ۱۵ دقیقه چند بار انجام شده")
            return False
        self.st(t["id"])["rebuilds"].append(time.time())
        return True

    def limit_reached(self, t):
        """True, and says so once, when the type of this tunnel may not be changed automatically for a while."""
        s = self.st(t["id"])
        left, again = self.allowance(t, "switches")
        if left:
            s["limit_told"] = False
            return False
        s["next_failover"] = max(s["next_failover"], again)
        if not s["limit_told"]:
            s["limit_told"] = True
            text = f"در یک ساعت گذشته چند بار عوض شده است. تا {fmt_dur(max(60, again - time.time()))} دیگر خودکار عوض نمی‌شود."
            self.set_op(t["id"], "failover", "تغییر خودکار موقتاً متوقف شد تا تانل پشت سر هم عوض نشود", True, False)
            self.note(t["id"], "تغییر خودکار موقتاً متوقف شد تا تانل پشت سر هم عوض نشود")
            self.store.event(t, "heal", "warn", "تغییر خودکار موقتاً متوقف شد", text)
            self.alerts.add("heal", f"تانل «{t['name']}»: تغییر خودکار موقتاً متوقف شد", text, t)
        return True

    def reset_healing(self, tid):
        """The user acted, or asked for another try: earlier automatic attempts no longer count."""
        s = self.st(tid)
        s["switches"].clear()
        s["rebuilds"].clear()
        s.update(rounds=0, next_failover=0, next_diag=0, next_back=0, next_improve=0, rebuilt=False, limit_told=False)

    def recover_same(self, t, s):
        """Level 2: once per outage the same tunnel is built again before anything about it is changed.
        True when nothing more should be done: it answers, or something else took over."""
        if s["rebuilt"]:
            return False
        wait = FAILOVER_AFTER - (time.time() - (s["since"] or 0))
        if wait > 0:
            time.sleep(wait)
        now_t = get_tunnel(t["id"])
        if s["up"] is not False or s["busy"] != "diag" or not now_t or now_t["type"] != t["type"]:
            return True
        if not self.may_rebuild(t):
            return False
        s["rebuilt"] = True
        self.note(t["id"], "همین تانل دوباره ساخته شد، بدون تغییر نوع")
        try:
            self.node_call(t, "repair")
        except (RuntimeError, OSError, ValueError):
            pass   # the other server cannot be reached: this end is rebuilt alone
        self.panel.cli("tunnel-set", str(t["id"]), "--mtu", t["mtu"])
        if self.answers(t, REBUILD_WAIT):
            self.note(t["id"], "تانل بعد از ساخت دوباره جواب داد")
            return True
        self.note(t["id"], "ساخت دوباره‌ی همین تانل کافی نبود")
        return False

    def handle_down(self, t):
        """Runs in its own thread while a tunnel is down: diagnose, tell the user, repair or switch type."""
        s = self.st(t["id"])
        try:
            d = self.diagnose(t)
            if s["up"] is not False:
                return
            s["diag"] = d
            eid = self.open_events.get(t["id"])
            if eid:
                old = (self.store.incident(eid) or {}).get("code")
                self.store.run("UPDATE events SET title=?, detail=? WHERE id=?", d["title"], d["hint"], eid)
                self.store.note_incident(eid, action=f"تشخیص تازه: {d['title']}" if old and old != d["code"] else None,
                                         code=d["code"], sure=d["sure"], facts=d["facts"])
            if s.pop("announce", False):
                self.alerts.add("down", f"تانل «{t['name']}» قطع شد", f"{d['title']}\n{d['hint']}", t)
            switch = d["code"] in ("forward_blocked", "return_blocked", "icmp_only")
            if (switch or d["code"] in ("peer_silent", "unknown")) and self.recover_same(t, s):
                return
            if d["code"] == "local_down":
                if self.may_rebuild(t):
                    rc = self.panel.cli("tunnel-set", str(t["id"]), "--mtu", t["mtu"])[0]
                    self.note(t["id"], "ساخت دوباره‌ی تانل روی این سرور اجرا شد" if rc == 0 else "ساخت دوباره‌ی تانل روی این سرور ناموفق بود")
            elif d["code"] == "node_iface_down":
                if self.may_rebuild(t):
                    self.note(t["id"], "دستور ساخت دوباره‌ی تانل برای سرور مقابل فرستاده شد")
                    self.node_call(t, "repair")
            elif switch and not self.settings.tunnel(t["id"])["failover"]:
                self.note(t["id"], "تغییر خودکار نوع برای این تانل خاموش است")
            elif switch and time.time() >= s["next_failover"]:
                wait = FAILOVER_AFTER - (time.time() - (s["since"] or 0))
                if wait > 0:
                    time.sleep(wait)
                now_t = get_tunnel(t["id"])
                if s["up"] is False and s["busy"] == "diag" and now_t and now_t["type"] == t["type"]:
                    self.failover(t)
        except Exception as e:
            print("handle_down:", e, file=sys.stderr)
        finally:
            s["next_diag"] = time.time() + 120
            if s["busy"] == "diag":
                s["busy"] = None

    # --- tunnel type
    def types_here(self):
        if self.local_types is None:
            self.local_types, self.local_installable = supported_types()
        return self.local_types

    def apply_type(self, t, ttype, port, wait=35, dial=None, domain=None):
        """Switch both ends and wait for a ping. Returns True when the tunnel answers."""
        extra = [] if domain is None else ["--domain", domain]
        rc, _, msg = self.panel.cli("tunnel-set", str(t["id"]), "--type", ttype, "--udp-port", str(port or ""), "--dial", dial or t["dial"], *extra)
        if rc != 0:
            raise RuntimeError(last_error(msg))
        self.links.nudge(t["id"])
        return self.answers(t, wait)

    def answers(self, t, wait):
        end = time.time() + wait
        while time.time() < end:
            if ping_stats(t["peer_tun"], count=2, interval=0.3, iface=t["iface"])["avg"] is not None:
                return True
            time.sleep(1)
        return False

    def set_op(self, tid, kind, text, done=False, ok=None):
        self.st(tid)["op"] = {"kind": kind, "text": text, "done": done, "ok": ok, "at": int(time.time())}

    # --- probes, failover, failback
    def probe(self, t, ttype, speed_secs=0, wait=14):
        """Bring up a second tunnel of another type on both ends, measure it and remove it. The live tunnel is not touched."""
        tid, here = t["id"], load_global()["role"]
        local, peer = probe_net(t)
        iface = f"{PROBE_PREFIX}{tid}"
        r = {"type": ttype, "ok": False, "rtt": None, "jitter": None, "loss": None, "down": None, "up": None, "setup": None, "cpu": None, "error": None}
        start = time.time()
        if is_forward(ttype) and here != "iran":
            return dict(r, error="تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
        try:
            self.node_call(t, "probe_up", 75, type=ttype)
            rc, _, msg = self.panel.cli("probe-up", str(tid), ttype, timeout=75)
            if rc != 0:
                raise RuntimeError(last_error(msg))
            end = time.time() + wait
            while ping_stats(peer, count=1, iface=iface)["avg"] is None:
                if time.time() > end:
                    r["error"] = "no answer"
                    return r
            r["setup"] = round(time.time() - start, 1)
            p = ping_stats(peer, count=20, interval=0.1, iface=iface)
            r.update(ok=p["avg"] is not None, rtt=p["avg"], jitter=p["jitter"], loss=p["loss"])
            if speed_secs and r["ok"]:
                cpu = cpu_times()
                forward = forward_info(iface)
                to = (peer,) if not forward else ("127.0.0.1",)
                port = forward[1] if forward else PROBE_PORT
                a, b = None, None
                if not forward or forward[2] == "tcp":   # a UDP-only forward has no stream to measure
                    a, b = (probe_speed(to[0], kind, speed_secs, port) for kind in ("D", "V" if forward else "U"))
                r["cpu"] = cpu_percent(cpu, cpu_times())
                # "down" is always Foreign -> Iran, the direction users download in.
                r["down"], r["up"] = (a, b) if here == "iran" else (b, a)
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as e:
            r["error"] = str(e)
        finally:
            self.panel.cli("probe-down", str(tid), timeout=60)
            try:
                self.node_call(t, "probe_down", 30)
            except (RuntimeError, OSError, ValueError):
                pass  # the node removes an abandoned probe by itself
        return r

    def ready_types(self, tid):
        node = (self.links.report(tid) or {}).get("types") or []
        return [x for x in TYPES if x in node and x in self.types_here()]

    def candidates(self, t):
        """Backup types to try, best first."""
        cfg, ready = self.settings.tunnel(t["id"]), self.ready_types(t["id"])
        order = [x for x in cfg["order"] if x in PROTOCOLS] or list(FAILOVER_ORDER)
        if load_global()["role"] != "iran" or t["ports"] == "all":
            order = [x for x in order if not is_forward(x)]
        elif not cfg["order"]:
            # Of the port forwarders, REALITY, bh-tcp and BackPack keep forwarding UDP; dropping it is for the user to decide.
            order = [x for x in order if not is_forward(x) or x in ("reality", "bh-tcp") or PROTOCOLS[x]["kind"] == "backpack"]
        if not cfg["order"]:
            # Another kind of packet gets past a filter; the same kind usually does not.
            order.sort(key=lambda x: PROTOCOLS[x]["net"] == PROTOCOLS[t["type"]]["net"] == "gre")
            # A recent comparison on this very path says more than the general order.
            best = [r["type"] for r in rank(self.store.measured(t["id"]), cfg["policy"])]
            order = [x for x in best if x in order] + [x for x in order if x not in best]
            if cfg["policy"] == "secure":
                order = [x for x in order if PROTOCOLS[x]["enc"]]
        return [x for x in order if x != t["type"] and x in ready]

    @staticmethod
    def can_probe(t, ttype):
        return not (PROTOCOLS[t["type"]].get("dev") == "ipip" == PROTOCOLS[ttype].get("dev"))

    def change_to(self, t, ttype, kind, why, port=""):
        """Switch both ends; go back to the previous type when the new one does not answer."""
        tid, old = t["id"], TYPE_NAMES[t["type"]]
        self.st(tid)["switches"].append(time.time())
        self.set_op(tid, kind, f"در حال تغییر از {old} به {TYPE_NAMES[ttype]}...")
        if self.apply_type(t, ttype, port):
            self.set_op(tid, kind, f"تانل با {TYPE_NAMES[ttype]} وصل است", True, True)
            self.store.event(t, kind, "ok", f"نوع تانل خودکار از {old} به {TYPE_NAMES[ttype]} عوض شد", why)
            self.alerts.add(kind, f"نوع تانل «{t['name']}» خودکار از {old} به {TYPE_NAMES[ttype]} عوض شد", why, t)
            return True
        self.apply_type(t, t["type"], t["udp_port"], wait=5)
        return False

    def failover(self, t):
        s, tid = self.st(t["id"]), t["id"]
        cfg = self.settings.tunnel(tid)
        with self.switch_lock:
            s["busy"] = "switch"
            try:
                for ttype in self.candidates(t):
                    if s["up"]:
                        return self.set_op(tid, "failover", "تانل خودش دوباره وصل شد", True, True)
                    if self.limit_reached(t):
                        return
                    self.set_op(tid, "failover", f"در حال آزمایش {TYPE_NAMES[ttype]} در کنار {TYPE_NAMES[t['type']]}...")
                    if self.can_probe(t, ttype):
                        r = self.probe(t, ttype)
                        if not r["ok"] or r["loss"] > 30:
                            self.note(tid, f"{TYPE_NAMES[ttype]} در کنار تانل آزمایش شد و جواب قابل قبولی نداد")
                            continue
                    try:
                        changed = self.change_to(t, ttype, "failover", "تانل قبلی قطع بود؛ مسیر تازه قبل از تغییر آزمایش شد.")
                    except RuntimeError as e:   # refused here, for example a port that is taken: try the next one
                        print(f"failover to {ttype}: {e}", file=sys.stderr)
                        self.note(tid, f"تغییر به {TYPE_NAMES[ttype]} انجام نشد")
                        continue
                    self.note(tid, f"نوع تانل به {TYPE_NAMES[ttype]} عوض شد" if changed else f"{TYPE_NAMES[ttype]} وصل نشد و تنظیم قبلی برگشت")
                    if changed:
                        s["rounds"], s["next_back"], s["back_ok"] = 0, time.time() + FAILBACK_EVERY, 0
                        # A first choice that fails again soon after going back must prove itself for longer next time.
                        again = time.time() - cfg.get("back_at", 0) < 6 * 3600
                        self.settings.set_tunnel(tid, primary=cfg["primary"] or t["type"], back_need=min(48, cfg.get("back_need", FAILBACK_NEED) * 3) if again else FAILBACK_NEED)
                        return
                wait = BACKOFF[min(s["rounds"], len(BACKOFF) - 1)]
                s["rounds"] += 1
                s["next_failover"] = time.time() + wait
                self.set_op(tid, "failover", "هیچ مسیر پشتیبانی جواب نداد", True, False)
                self.note(tid, "هیچ مسیر پشتیبانی جواب نداد؛ بعداً دوباره آزمایش می‌شود")
                if s["rounds"] == 1:
                    self.store.event(t, "failover", "bad", "هیچ مسیر پشتیبانی جواب نداد", f"همه‌ی نوع‌های آماده آزمایش شدند. تلاش بعدی {fmt_dur(wait)} دیگر است.")
                    self.alerts.add("heal", f"تانل «{t['name']}»: هیچ مسیر قابل دسترسی پیدا نشد", "همه‌ی نوع‌های آماده آزمایش شدند و هیچ‌کدام جواب نداد.", t)
            finally:
                s["busy"] = None

    def background(self, kind, t, fn):
        s = self.st(t["id"])
        if s["busy"]:
            return
        s["busy"] = kind

        def go():
            try:
                fn()
            except Exception as e:
                print(f"{kind}:", repr(e), file=sys.stderr)
            finally:
                s["busy"] = None
        threading.Thread(target=go, daemon=True).start()

    def look_after(self, t):
        """For a tunnel that is up: return to the first choice once it works again, or leave a type that loses packets."""
        s, cfg, now = self.st(t["id"]), self.settings.tunnel(t["id"]), time.time()
        if s["up"] is not True or s["busy"] or not self.managed(t) or not self.links.fresh(t["id"]):
            return
        first = cfg["primary"]
        if cfg["failback"] and first in PROTOCOLS and first != t["type"] and now >= s["next_back"] and self.can_probe(t, first):
            s["next_back"] = now + FAILBACK_EVERY
            if self.limit_reached(t):
                return

            def back():
                r = self.probe(t, first)
                s["back_ok"] = s["back_ok"] + 1 if r["ok"] and r["loss"] <= 5 else 0
                if s["back_ok"] >= cfg.get("back_need", FAILBACK_NEED):
                    s["back_ok"] = 0
                    self.settings.set_tunnel(t["id"], back_at=time.time())
                    self.change_to(t, first, "failback", "انتخاب اول چند بار پشت سر هم آزمایش شد و دوباره سالم است.", cfg.get("primary_port", ""))
            return self.background("probe", t, back)
        loss = self.loss(s, 40)
        if loss is None or loss < cfg["degrade_loss"] or not cfg["failover"]:
            s["bad_since"] = None
            return
        s["bad_since"] = s["bad_since"] or now
        if now - s["bad_since"] < DEGRADED_FOR or now < s["next_improve"]:
            return
        s["next_improve"] = now + 1800
        if self.limit_reached(t):
            return

        def improve():
            for ttype in [x for x in self.candidates(t) if self.can_probe(t, x)][:4]:
                r = self.probe(t, ttype)
                if r["ok"] and r["loss"] <= min(5, loss / 3):
                    if self.change_to(t, ttype, "failover", f"تانل قبلی {loss:.0f}٪ بسته‌ها را گم می‌کرد."):
                        self.settings.set_tunnel(t["id"], primary=cfg["primary"] or t["type"])
                        s["next_back"] = time.time() + FAILBACK_EVERY
                        return
            self.store.event(t, "loss", "warn", f"تانل {loss:.0f}٪ بسته‌ها را گم می‌کند", "نوع‌های پشتیبان هم بهتر نبودند؛ مشکل از خود مسیر است.")
        self.background("probe", t, improve)

    def check_mtu(self, t):
        """Small pings get through while full-size packets do not: pages half load and downloads stall."""
        s = self.st(t["id"])
        if s["up"] is not True or s["busy"] or is_forward(t["type"]):
            return
        size = read_int(f"/sys/class/net/{t['iface']}/mtu")
        if not size:
            return

        def full():
            return subprocess.run(["ping", "-4", "-n", "-q", "-I", t["iface"], "-M", "do", "-s", str(size - 28), "-c", "4", "-i", "0.3", "-W", "1",
                                   t["peer_tun"]], capture_output=True).returncode == 0
        passes = full() or full()
        if passes:
            s["mtu_bad"] = False
        # Only a tunnel that still carries small packets has a size problem; otherwise it is simply down.
        elif not s["mtu_bad"] and s["up"] is True and ping_stats(t["peer_tun"], count=3, interval=0.3, iface=t["iface"])["avg"] is not None:
            s["mtu_bad"] = True
            title, hint = "بسته‌های بزرگ از تانل رد نمی‌شوند", "بعضی سایت‌ها و دانلودها گیر می‌کنند. در «پیکربندی» تانل «تنظیم خودکار MTU» را بزنید."
            eid = self.store.event(t, "loss", "warn", title, hint)
            self.store.note_incident(eid, code="mtu_blackhole", sure="yes", type=t["type"],
                                     facts=[f"پینگ کوچک داخل تانل جواب می‌دهد ولی بسته‌ی {size} بایتی رد نمی‌شود"])
            self.alerts.add("loss", f"تانل «{t['name']}»: {title}", hint, t)

    # --- health score
    @staticmethod
    def loss(s, n=80):
        last = list(s["rtt"])[-n:]
        return 100.0 * sum(x is None for x in last) / len(last) if len(last) >= 10 else None

    def health(self, t):
        """0-100 from measured values; every deduction is listed, so the number can be explained."""
        s = self.st(t["id"])
        if s["up"] is not True:
            return {"score": 0 if s["up"] is False else None, "parts": []}
        rtts = [x for x in s["rtt"] if x is not None]
        loss = self.loss(s)
        parts = []

        def take(key, value, points):
            if points >= 1:
                parts.append({"key": key, "value": round(value, 1), "points": round(points)})
        if loss:
            take("loss", loss, min(60, loss * 3))
        if len(rtts) > 5:
            jitter = statistics.mean(abs(a - b) for a, b in zip(rtts, rtts[1:]))
            take("jitter", jitter, min(15, max(0, jitter - 5) * 0.75))
            if s["base"]:
                now = statistics.median(rtts)
                take("rtt", now, min(20, max(0, now / s["base"] - 1.3) * 25))
        if s["mtu_bad"]:
            take("mtu", 1, 25)
        down = [x for x in self.services(t) or [] if not x["up"]]
        take("service", len(down), min(30, 15 * len(down)))
        i = self.server_info
        if i.get("conntrack_max") and i["conntrack"] / i["conntrack_max"] > 0.8:
            take("conntrack", 100 * i["conntrack"] / i["conntrack_max"], 20)
        if (i.get("cpu") or 0) > 90:
            take("cpu", i["cpu"], 15)
        return {"score": max(1, 100 - sum(p["points"] for p in parts)), "parts": parts}

    # --- benchmark
    def prepare(self, t, types):
        """Install what the types need on both ends; returns {type: error} for what could not be installed."""
        here, node = [x for x in types if x not in self.types_here()], self.links.report(t["id"]) or {}
        errors, there = {}, [x for x in types if x not in (node.get("types") or [])]
        if there:
            self.node_call(t, "prepare", types=there)
        for x in here:
            rc, _, msg = self.panel.cli("type-install", x, timeout=900)
            if rc != 0:
                errors[x] = last_error(msg)
        if here:
            self.local_types = None
        end = time.time() + 900
        while there and time.time() < end:
            job = (self.links.next_report(t["id"]) or {}).get("job")
            if job and job["state"] == "done":
                errors.update({k: "سرور مقابل: " + v for k, v in job["errors"].items()})
                break
            time.sleep(1)
        return errors

    def benchmark(self, t, types, secs):
        tid, s = t["id"], self.st(t["id"])
        if not self.links.fresh(tid):
            raise ValueError("برای مقایسه، سرور مقابل باید به پنل وصل باشد؛ دستور اتصال را یک بار روی آن اجرا کنید")
        with self.bench_lock:
            job = self.benches.get(tid)
            if job and job["state"] == "running" and not job["stop"]:
                # Another type was picked while one is being measured: it waits for its turn.
                job["types"].extend(x for x in types if x not in job["types"][len(job["results"]):])
                return job
            if s["busy"] or (job and job["state"] == "running"):
                raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
            job = self.benches[tid] = {"state": "running", "now": None, "stage": "install", "types": list(types), "results": [], "at": int(time.time()), "stop": False}

        def following():
            with self.bench_lock:
                if job["stop"] or s["up"] is False:
                    job["error"] = "متوقف شد" if job["stop"] else "تانل اصلی وسط آزمایش قطع شد"
                elif len(job["results"]) < len(job["types"]):
                    return job["types"][len(job["results"])]
                job.update(state="done", now=None)

        def go():
            try:
                while (x := following()):
                    job.update(now=x, stage="install")
                    empty = {"type": x, "ok": False, "rtt": None, "jitter": None, "loss": None, "down": None, "up": None, "setup": None, "cpu": None}
                    if not self.can_probe(t, x):
                        r = dict(empty, error="کنار تانل IPIP فعلی قابل آزمایش نیست")
                    else:
                        error = self.prepare(t, [x]).get(x)
                        job["stage"] = "test"
                        r = dict(empty, error=error) if error else self.probe(t, x, secs)
                    job["results"].append(r)
            except Exception as e:
                job["error"] = str(e)
            finally:
                with self.bench_lock:
                    job.update(state="done", now=None)
                if job["results"]:
                    self.store.add_bench(tid, job["results"])
        self.background("bench", t, go)
        return job

    def apply_tune(self, t, tune):
        """New Backhaul settings on both ends; the old ones come back when the tunnel no longer answers."""
        s, tid = self.st(t["id"]), t["id"]
        if PROTOCOLS[t["type"]]["kind"] != "backhaul":
            raise ValueError("این تنظیمات فقط برای تانل‌های Backhaul است")
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        was_up, linked = s["up"], self.links.fresh(tid)
        s["busy"] = "switch"
        try:
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--tune", tune)
            if rc != 0:
                raise ValueError(last_error(msg))
            if not linked:
                return False
            self.links.nudge(tid)
            end = time.time() + 40
            while time.time() < end:
                if ping_stats(t["peer_tun"], count=1, iface=t["iface"])["avg"] is not None:
                    self.store.event(t, "switch", "info", "تنظیمات Backhaul عوض شد", tune or "پیش‌فرض")
                    return True
                time.sleep(2)
            if was_up:
                self.panel.cli("tunnel-set", str(tid), "--tune", t["tune"])
                self.links.nudge(tid)
                raise ValueError("با تنظیمات تازه تانل جواب نداد؛ تنظیمات قبلی برگشت")
            return True
        finally:
            s["busy"] = None

    def switch_type(self, t, ttype, port, dial=None, domain=None):
        """Change requested by the user. With a linked node a switch that does not answer is rolled back."""
        s, tid = self.st(t["id"]), t["id"]
        linked = self.links.fresh(tid)
        rep = self.links.report(tid) or {}
        if ttype not in TYPES:
            raise ValueError("نوع تانل درست نیست")
        if linked and rep.get("types") and ttype not in rep["types"] + (rep.get("installable") or []):
            if newer_version(HELPER_VERSION, rep.get("version") or "0"):
                raise ValueError("اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید")
            raise ValueError(f"سرور مقابل از {TYPE_NAMES[ttype]} پشتیبانی نمی‌کند")
        if ttype not in self.types_here() + self.local_installable:
            raise ValueError(f"کرنل این سرور از {TYPE_NAMES[ttype]} پشتیبانی نمی‌کند")
        if port and not (str(port).isdigit() and 0 < int(port) < 65536):
            raise ValueError("شماره‌ی پورت درست نیست")
        if is_forward(ttype):
            if load_global()["role"] != "iran":
                raise ValueError("تانل‌های پورت‌فوروارد فقط وقتی پنل روی سرور ایران است")
            if t["ports"] == "all":
                raise ValueError("تانل‌های پورت‌فوروارد «همه‌ی پورت‌ها» ندارند؛ اول در تنظیمات تانل فهرست پورت‌ها را بنویسید")
        if s["busy"] in ("switch", "probe", "bench", "mtu"):
            raise ValueError("عملیات دیگری روی این تانل در حال انجام است")
        self.settings.set_tunnel(tid, primary=ttype, primary_port=str(port or ""))
        self.reset_healing(tid)
        extra = [] if domain is None else ["--domain", domain]
        if not linked:
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--type", ttype, "--udp-port", str(port or ""), "--dial", dial or t["dial"], *extra)
            if rc != 0:
                raise ValueError(last_error(msg))
            self.store.event(t, "switch", "info", f"نوع تانل روی این سرور {TYPE_NAMES[ttype]} شد", "سرور مقابل باید با دستور اتصال هماهنگ شود.")
            return False
        was_up = s["up"]
        s["busy"] = "switch"

        def go():
            with self.switch_lock:
                try:
                    if ttype not in self.ready_types(tid):
                        self.set_op(tid, "switch", f"در حال نصب نیازهای {TYPE_NAMES[ttype]} روی دو سرور...")
                        err = self.prepare(t, [ttype]).get(ttype)
                        if err:
                            raise RuntimeError(err)
                    self.set_op(tid, "switch", f"در حال تغییر هر دو سرور به {TYPE_NAMES[ttype]}...")
                    if self.apply_type(t, ttype, port, dial=dial, domain=domain):
                        self.set_op(tid, "switch", f"تانل با {TYPE_NAMES[ttype]} وصل است", True, True)
                        self.store.event(t, "switch", "ok", f"نوع تانل به {TYPE_NAMES[ttype]} تغییر کرد")
                    elif was_up:
                        self.apply_type(t, t["type"], t["udp_port"])
                        self.settings.set_tunnel(tid, primary=t["type"], primary_port=t["udp_port"])
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} وصل نشد؛ به {TYPE_NAMES[t['type']]} برگشت", True, False)
                        self.store.event(t, "switch", "warn", f"{TYPE_NAMES[ttype]} وصل نشد", f"تنظیم به {TYPE_NAMES[t['type']]} برگشت.")
                    else:
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} هم جواب نداد", True, False)
                except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
                    self.settings.set_tunnel(tid, primary=t["type"], primary_port=t["udp_port"])
                    self.set_op(tid, "switch", str(e), True, False)
                finally:
                    s["busy"] = None
        threading.Thread(target=go, daemon=True).start()
        return True

    # --- MTU
    def tune_mtu(self, t):
        s, tid = self.st(t["id"]), t["id"]
        if s["up"] is not True or s["busy"]:
            raise ValueError("تانل باید آنلاین باشد")
        s["busy"] = "mtu"

        def probe():
            hi = read_int(f"/sys/class/net/{t['iface']}/mtu") or 1400
            top, lo, best = hi, 576, 0
            while lo <= hi:
                mid = (lo + hi) // 2
                ok = subprocess.run(["ping", "-4", "-n", "-I", t["iface"], "-M", "do", "-s", str(mid - 28), "-c", "2", "-i", "0.2",
                                     "-W", "1", t["peer_tun"]], capture_output=True).returncode == 0
                if ok:
                    best, lo = mid, mid + 1
                else:
                    hi = mid - 1
            return best, top

        def go():
            try:
                self.set_op(tid, "mtu", "در حال اندازه‌گیری بزرگ‌ترین بسته‌ی سالم...")
                if t["mtu"] != "auto":
                    self.apply_mtu(tid, "auto")
                best, top = probe()
                if not best:
                    if t["mtu"] != "auto":
                        self.apply_mtu(tid, t["mtu"])
                    return self.set_op(tid, "mtu", "اندازه‌گیری جواب نداد؛ MTU تغییر نکرد", True, False)
                if best < top:
                    self.apply_mtu(tid, str(best))
                    text = f"MTU از {top} به {best} تغییر کرد"
                    self.store.event(t, "mtu", "info", text)
                else:
                    text = f"MTU فعلی ({top}) بهترین مقدار است"
                self.set_op(tid, "mtu", text, True, True)
            except Exception as e:
                self.set_op(tid, "mtu", str(e), True, False)
            finally:
                s["busy"] = None
        threading.Thread(target=go, daemon=True).start()

    def apply_mtu(self, tid, mtu):
        rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--mtu", mtu)
        if rc != 0:
            raise RuntimeError(last_error(msg))
        self.links.nudge(tid)
        t = get_tunnel(tid)
        for _ in range(20):
            if ping_stats(t["peer_tun"], count=1, iface=t["iface"])["avg"] is not None:
                return
            time.sleep(1)

    # --- quota, services, updates
    @staticmethod
    def month_start():
        n = time.localtime()
        return int(time.mktime((n.tm_year, n.tm_mon, 1, 0, 0, 0, 0, 0, -1)))

    def check_quota(self, t):
        cfg, month = self.settings.tunnel(t["id"]), time.strftime("%Y%m")
        u = self.store.usage(t["id"], self.month_start())
        self.st(t["id"])["month"] = u
        if cfg.get("quota_paused") and (cfg["quota_paused"] != month or not cfg["quota_gb"]):
            self.settings.set_tunnel(t["id"], quota_paused=None)
            if not t["enabled"]:
                self.panel.cli("tunnel-enable", str(t["id"]), "yes")
                self.store.event(t, "quota", "ok", "تانل دوباره فعال شد", "ماه جدید شروع شد یا سقف ترافیک برداشته شد.")
            return
        if not cfg["quota_gb"]:
            return
        pct = 100.0 * (u["rx"] + u["tx"]) / (cfg["quota_gb"] * 1e9)
        level = 100 if pct >= 100 else 80 if pct >= 80 else 0
        told = cfg.get("quota_told") or ["", 0]
        if level and (told[0] != month or told[1] < level):
            self.settings.set_tunnel(t["id"], quota_told=[month, level])
            title = f"{level}٪ سقف ترافیک ماهانه مصرف شد"
            self.store.event(t, "quota", "bad" if level == 100 else "warn", title, f"سقف: {cfg['quota_gb']:g} GB")
            self.alerts.add("quota", f"تانل «{t['name']}»: {title}", f"سقف: {cfg['quota_gb']:g} GB", t, key=level)
        if level == 100 and cfg["quota_action"] == "pause" and t["enabled"]:
            self.settings.set_tunnel(t["id"], quota_paused=month)
            self.panel.cli("tunnel-enable", str(t["id"]), "no")
            self.store.event(t, "quota", "bad", "تانل به خاطر پر شدن سقف ترافیک متوقف شد", "اول ماه بعد خودکار فعال می‌شود.")

    def services(self, t):
        """State of the services behind the forwarded ports on the Foreign server."""
        if load_global()["role"] == "foreign":
            listen = self.listen_here
        else:
            listen = (self.links.report(t["id"]) or {}).get("listen") if self.links.fresh(t["id"]) else None
        if not listen:
            return None
        tcp, udp = set(listen.get("tcp") or []), set(listen.get("udp") or [])
        return [{"iran": a, "foreign": b, "up": b in tcp or b in udp} for a, b in port_targets(t["ports"])[:40]]

    listen_here = None

    def close_service(self, old, why):
        if old.get("eid"):
            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), old["eid"])
            self.store.note_incident(old.pop("eid"), recovery=why)

    def check_services(self, t):
        test = self.panel.tests.get(t["id"])
        if test and time.time() - test["started"] < 120:
            return  # the live test opens unused ports for a moment
        sv = self.services(t)
        mem = self.st(t["id"])["svc"]
        for x in sv or []:
            old = mem.setdefault(x["foreign"], {"up": x["up"], "bad": 0})
            old["bad"] = 0 if x["up"] else old["bad"] + 1
            if old["up"] and old["bad"] >= 4:
                old["up"] = False
                old["eid"] = self.store.event(t, "service", "warn", f"سرویس پورت {x['foreign']} روی سرور خارج بالا نیست", "تانل را جدا بررسی کنید؛ خود برنامه (مثلاً xray) گوش نمی‌دهد.", open_=True)
                self.store.note_incident(old["eid"], port=x["foreign"], type=t["type"], peer=t["peer"], via=t.get("via") or "",
                                         here=load_global()["role"], code="service", sure="yes",
                                         facts=[f"چند بررسی پشت سر هم: هیچ برنامه‌ای روی پورت {x['foreign']} سرور خارج گوش نمی‌داد"])
                self.alerts.add("service", f"تانل «{t['name']}»: سرویس پورت {x['foreign']} روی سرور خارج متوقف شده است", "", t, key=x["foreign"])
            elif not old["up"] and x["up"]:
                old["up"] = True
                self.store.event(t, "service", "ok", f"سرویس پورت {x['foreign']} دوباره بالا آمد")
                self.close_service(old, "برنامه دوباره روی این پورت گوش می‌دهد")
        if sv is not None:
            for port in [p for p in mem if p not in {x["foreign"] for x in sv}]:
                self.close_service(mem.pop(port), "این پورت از تنظیمات تانل حذف شد")

    def check_update(self):
        self.latest["checked"] = time.time()
        try:
            with urllib.request.urlopen(f"{UPDATE_URL}?c={int(time.time())}", timeout=20) as r:
                m = re.search(rb'^VERSION="(\d+\.\d+\.\d+)"', r.read(8192), re.M)
            if m:
                self.latest["version"] = m.group(1).decode()
            return True
        except (OSError, ValueError):
            return False

    # --- notifications
    def telegram(self, text, wait=False):
        cfg = self.settings.get()["telegram"]
        if not cfg.get("token") or not cfg.get("chat") or not (cfg.get("enabled") or wait):
            return False
        text = f"{text}\n\n— {cfg.get('label') or socket.gethostname()}"
        try:
            if telegram_send(cfg["token"], cfg["chat"], text):
                return True
        except ValueError:
            raise
        except OSError:
            pass
        # Telegram is usually blocked in Iran: let a Foreign node that is linked to the panel send it.
        if load_global()["role"] == "iran":
            for t in load_tunnels():
                if self.links.fresh(t["id"]):
                    try:
                        return bool(self.links.call(t["id"], "telegram", 25, token=cfg["token"], chat=cfg["chat"], text=text).get("sent"))
                    except RuntimeError as e:
                        if "Telegram:" in str(e):
                            raise ValueError(str(e)) from None
        return False

    # --- main loops
    def run(self):
        threading.Thread(target=self.alerts.loop, daemon=True).start()
        threading.Thread(target=self.slow_loop, daemon=True).start()
        while True:
            start = time.time()
            try:
                tunnels = load_tunnels()
                active = [t for t in tunnels if t["enabled"]]
                list(self.pool.map(self.safe_sample, active))
                for t in active:
                    s = self.st(t["id"])
                    if s["up"] is False and not s["busy"] and time.time() >= s["next_diag"]:
                        s["busy"] = "diag"
                        threading.Thread(target=self.handle_down, args=(t,), daemon=True).start()
                ids = {t["id"] for t in tunnels}
                for t in tunnels:
                    if not t["enabled"]:
                        s = self.st(t["id"])
                        s.update(up=None, last_rtt=None, diag=None, fails=0, oks=0, prev=None, since=None)
                        for old in s["svc"].values():
                            self.close_service(old, "تانل متوقف شد، نه اینکه دوباره وصل شده باشد")
                        s["svc"].clear()
                        eid = self.open_events.pop(t["id"], None)
                        if eid:
                            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
                            self.store.note_incident(eid, recovery="تانل متوقف شد، نه اینکه دوباره وصل شده باشد")
                for tid in [x for x in self.s if x not in ids]:
                    self.s.pop(tid)
            except Exception as e:  # keep sampling no matter what
                print("monitor:", repr(e), file=sys.stderr)
            time.sleep(max(0.5, PING_EVERY - (time.time() - start)))

    def safe_sample(self, t):
        try:
            self.sample(t)
        except Exception as e:
            print("sample:", repr(e), file=sys.stderr)

    def slow_loop(self):
        tick = 0
        while True:
            try:
                role = load_global()["role"]
                self.server_info = self.collect_server()
                self.conns = tunnel_connections([t for t in load_tunnels() if t["enabled"]])
                if self.local_types is None:
                    self.types_here()
                self.listen_here = listening_ports() if role == "foreign" else None
                now = int(time.time())
                for t in load_tunnels():
                    s = self.st(t["id"])
                    if tick % 2 == 0:
                        self.check_quota(t)
                        s["strip"] = self.store.strip(t["id"], now)
                        s["up24"] = self.store.uptime(t["id"], now - 86400)
                        s["up7"] = self.store.uptime(t["id"], now - 7 * 86400)
                    self.check_services(t)
                    if tick % 40 == 0:
                        s["base"] = self.store.usual_rtt(t["id"], now)
                    if tick % 40 == 4 and t["enabled"]:
                        self.pool.submit(self.check_mtu, t)
                    self.look_after(t)
                    if self.legacy(t) and s["up"]:
                        self.adopt(t)
                if tick % 60 == 0:
                    self.store.prune(now)
                self.alerts.check([t for t in load_tunnels() if t["enabled"]], self.server_info)
                self.panel.backups.tick()
                self.pool.submit(self.panel.web.tick, lambda title, text="": self.alerts.add("cert", title, text))
                if tick % 240 == 1 and subprocess.run(["openssl", "x509", "-in", self.panel.cert, "-noout", "-checkend", str(21 * 86400)], capture_output=True).returncode == 1:
                    self.alerts.add("cert", "گواهی پنل کمتر از ۲۱ روز دیگر منقضی می‌شود")
                v = self.latest["version"]
                if v and v != self.settings.get().get("told_version") and newer_version(v, HELPER_VERSION):
                    self.settings.update(lambda s: s.update(told_version=v))
                    self.alerts.add("update", f"نسخه‌ی {v} آماده است", "از تنظیمات پنل آپدیت کنید.")
                if now - self.latest["checked"] > 6 * 3600:
                    self.pool.submit(self.check_update)  # may hang on a filtered network
            except Exception as e:
                print("slow loop:", repr(e), file=sys.stderr)
            tick += 1
            time.sleep(15)

    def adopt(self, t):
        """A v4.1 Iran node that was upgraded to v5 gets the address of this panel, so it can open its own link."""
        try:
            r = agent_call(t, "status", timeout=5)
        except Exception:
            return
        self.st(t["id"])["legacy"] = {"hostname": r.get("hostname"), "version": r.get("version")}
        if int(str(r.get("version", "0")).split(".")[0] or 0) >= 5:
            g = load_global()
            agent_call(t, "set_ctrl", timeout=20, ctrl=f"{g['public_ip']}:{self.panel.port}:{self.panel.fp}")

    def collect_server(self):
        now = cpu_times()
        info = dict(system_info(), cpu=cpu_percent(self.cpu, now))
        self.cpu = now
        r = subprocess.run(["systemctl", "is-active", "sutaw-gre.service"], capture_output=True, text=True)
        info["service"] = r.stdout.strip() or "unknown"
        return info
