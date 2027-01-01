# ------------------------------------------------------------------ monitoring, diagnosis, failover
TYPE_NAMES = {"gre": "GRE", "ipip": "IPIP", "vxlan": "VXLAN", "wireguard": "WireGuard"}
FAILOVER_ORDER = ("vxlan", "wireguard", "gre", "ipip")
PING_EVERY = 3
DOWN_AFTER = 4          # failed pings in a row before a tunnel counts as down
FAILOVER_AFTER = 45     # seconds down before the tunnel type is changed automatically
LINK_FRESH = 40         # a node that reported within this many seconds is connected to the panel


def proto_label(t):
    if t["type"] in ("gre", "ipip"):
        return f"{TYPE_NAMES[t['type']]} (پروتکل {'47' if t['type'] == 'gre' else '4'})"
    return f"{TYPE_NAMES[t['type']]} (UDP {udp_port(t)})"


def udp_port(t):
    if t["udp_port"]:
        return int(t["udp_port"])
    b, c = (int(x) for x in t["local_tun"].split(".")[1:3])
    return 21000 + c + (256 if b == 201 else 0)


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
            raise RuntimeError(res.get("error") or "node refused")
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
        return dict({"failover": True, "quota_gb": 0, "quota_action": "notify"}, **self.get()["tunnels"].get(str(tid), {}))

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
        self.local_types = None
        self.latest = {"version": None, "checked": 0}
        self.switch_lock = threading.Lock()
        self.pool = ThreadPoolExecutor(max_workers=16)
        self.notes = deque()
        self.note_ev = threading.Event()
        # Outages left open by a previous run are closed or reopened by what the pings show now.
        self.open_events = {tid: eid for eid, tid in self.store.q("SELECT id,tid FROM events WHERE end IS NULL AND kind='down'")}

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
        return {"type": t.get("type"), "udp_port": t.get("udp_port", ""), "mtu": t.get("mtu")}

    # --- sampling
    def st(self, tid):
        return self.s.setdefault(tid, {
            "rtt": deque(maxlen=80), "rx_rate": deque(maxlen=80), "tx_rate": deque(maxlen=80), "loss": deque(maxlen=20),
            "last_rtt": None, "fails": 0, "oks": 0, "up": None, "since": None, "prev": None, "busy": None, "op": None, "diag": None,
            "min": None, "acc": [0, 0, 0.0, 0, 0], "next_failover": 0, "next_diag": 0, "svc": {}, "rx": None, "tx": None})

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
        s["up"], s["since"], s["diag"] = True, time.time(), None
        eid = self.open_events.pop(t["id"], None)
        if eid:
            start = self.store.q("SELECT t FROM events WHERE id=?", eid)[0][0]
            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
            self.notify(f"✅ تانل «{t['name']}» دوباره وصل شد\nمدت قطعی: {fmt_dur(time.time() - start)}\nنوع تانل: {TYPE_NAMES[t['type']]}")
        elif not was_known and not self.store.q("SELECT 1 FROM minute WHERE tid=? LIMIT 1", t["id"]):
            self.store.event(t, "up", "ok", "تانل برای اولین بار وصل شد", proto_label(t))

    def on_down(self, t, s):
        s["up"], s["since"] = False, time.time() - s["fails"] * PING_EVERY
        s["next_diag"] = 0
        if t["id"] not in self.open_events:
            self.open_events[t["id"]] = self.store.event(t, "down", "bad", "تانل قطع شد", "در حال پیدا کردن علت...", open_=True)
            self.store.run("UPDATE events SET t=? WHERE id=?", int(s["since"]), self.open_events[t["id"]])
            s["announce"] = True
        else:
            s["since"] = self.store.q("SELECT t FROM events WHERE id=?", self.open_events[t["id"]])[0][0]

    # --- diagnosis
    def diagnose(self, t):
        """Find out why a tunnel does not answer. Returns {code, title, hint}."""
        here, there = ("ایران", "خارج") if load_global()["role"] == "iran" else ("خارج", "ایران")
        proto = proto_label(t)

        def res(code, title, hint):
            return {"code": code, "title": title, "hint": hint, "at": int(time.time())}
        before = iface_counters(t["iface"])
        if before["rx_packets"] is None:
            return res("local_down", f"تانل روی همین سرور ({here}) بالا نیست",
                       "پنل سعی می‌کند آن را دوباره بسازد. اگر درست نشد، سرویس را از تنظیمات ری‌استارت کنید.")
        if self.links.fresh(t["id"]):
            a = self.links.next_report(t["id"])
            if a and not a.get("iface"):
                return res("node_iface_down", f"تانل روی سرور {there} بالا نیست", "سرور مقابل روشن و به پنل وصل است؛ دستور ساخت دوباره‌ی تانل برایش فرستاده شد.")
            if a and a.get("type") != t["type"]:
                why = f" خطای نود: {a['error']}" if a.get("error") else ""
                return res("type_mismatch", "نوع تانل در دو سرور یکی نیست",
                           f"این سرور {TYPE_NAMES[t['type']]} و سرور {there} {TYPE_NAMES.get(a.get('type'), '?')} است؛ نود باید خودکار هماهنگ شود.{why}")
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
                    if arrived <= 2:
                        return res("forward_blocked", f"بسته‌های {proto} از {here} به {there} نمی‌رسند",
                                   "هر دو سرور روشن‌اند و اینترنت دارند، پس این پروتکل در مسیر فیلتر شده است. ری‌استارت کمکی نمی‌کند؛ نوع تانل باید عوض شود.")
                    if returned <= 2:
                        return res("return_blocked", f"جواب‌های {proto} از {there} به {here} برنمی‌گردند",
                                   f"بسته‌ها به سرور {there} می‌رسند ولی مسیر برگشت بسته است. نوع تانل باید عوض شود.")
                    return res("icmp_only", "بسته‌ها رد و بدل می‌شوند ولی پینگ داخل تانل جواب ندارد", f"فایروال سرور {there} را بررسی کنید.")
        pub = ping_stats(t["peer"], count=4, interval=0.3)
        if pub["avg"] is None:
            net = list(self.pool.map(lambda h: ping_stats(h, count=2, interval=0.3)["avg"], ("1.1.1.1", "8.8.8.8", "4.2.2.4")))
            if not any(x is not None for x in net):
                return res("no_internet", f"اینترنت بین‌الملل سرور {here} قطع است",
                           "هیچ مقصد خارجی به پینگ جواب نمی‌دهد. مشکل از دیتاسنتر یا اینترنت کشور است، نه از تانل.")
            return res("peer_unreachable", f"سرور {there} ({t['peer']}) در دسترس نیست",
                       "این سرور اینترنت دارد ولی آی‌پی مقابل جواب نمی‌دهد: سرور خاموش است، آی‌پی فیلتر شده، یا پینگ آن بسته است.")
        why = ("سرور به پنل گزارش می‌داد ولی دیگر وصل نیست؛ احتمالاً سرویس تانل روی آن متوقف شده یا سرور ری‌استارت شده است."
               if self.links.report(t["id"]) else
               "برای تشخیص دقیق و تغییر خودکار نوع تانل، دستور اتصال این تانل را یک بار روی سرور مقابل اجرا کنید.")
        return res("peer_silent", f"سرور {there} روشن است ولی تانل {proto} جواب نمی‌دهد", "یا این پروتکل در مسیر فیلتر شده یا سرویس تانل روی آن سرور متوقف است. " + why)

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
                self.store.run("UPDATE events SET title=?, detail=? WHERE id=?", d["title"], d["hint"], eid)
            if s.pop("announce", False):
                self.notify(f"🔴 تانل «{t['name']}» قطع شد\n{d['title']}\n{d['hint']}")
            if d["code"] == "local_down":
                self.panel.cli("tunnel-set", str(t["id"]), "--mtu", t["mtu"])
            elif d["code"] == "node_iface_down":
                self.node_call(t, "repair")
            elif d["code"] in ("forward_blocked", "return_blocked") and self.settings.tunnel(t["id"])["failover"] \
                    and time.time() >= s["next_failover"]:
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
            self.local_types = supported_types()
        return self.local_types

    def apply_type(self, t, ttype, port, wait=35):
        """Switch both ends and wait for a ping. Returns True when the tunnel answers."""
        rc, _, msg = self.panel.cli("tunnel-set", str(t["id"]), "--type", ttype, "--udp-port", str(port or ""))
        if rc != 0:
            raise RuntimeError(last_error(msg))
        self.links.nudge(t["id"])
        end = time.time() + wait
        while time.time() < end:
            if ping_stats(t["peer_tun"], count=2, interval=0.3, iface=t["iface"])["avg"] is not None:
                return True
            time.sleep(1)
        return False

    def set_op(self, tid, kind, text, done=False, ok=None):
        self.st(tid)["op"] = {"kind": kind, "text": text, "done": done, "ok": ok, "at": int(time.time())}

    def failover(self, t):
        s, tid = self.st(t["id"]), t["id"]
        node_types = (self.links.report(tid) or {}).get("types") or []
        usable = [x for x in FAILOVER_ORDER if x != t["type"] and x in node_types and x in self.types_here()]
        with self.switch_lock:
            s["busy"] = "switch"
            try:
                for ttype in usable:
                    self.set_op(tid, "failover", f"در حال امتحان {TYPE_NAMES[ttype]} به جای {TYPE_NAMES[t['type']]}...")
                    try:
                        works = self.apply_type(t, ttype, "")
                    except RuntimeError as e:
                        print("failover:", e, file=sys.stderr)
                        continue
                    if works:
                        self.set_op(tid, "failover", f"تانل با {TYPE_NAMES[ttype]} دوباره وصل شد", True, True)
                        self.store.event(t, "failover", "ok", f"نوع تانل خودکار از {TYPE_NAMES[t['type']]} به {TYPE_NAMES[ttype]} عوض شد", "تانل دوباره وصل است.")
                        self.notify(f"🔁 نوع تانل «{t['name']}» خودکار از {TYPE_NAMES[t['type']]} به {TYPE_NAMES[ttype]} عوض شد و دوباره وصل است.")
                        return
                self.apply_type(t, t["type"], t["udp_port"], wait=5)
                s["next_failover"] = time.time() + 1800
                self.set_op(tid, "failover", "هیچ‌کدام از انواع تانل وصل نشد", True, False)
                self.store.event(t, "failover", "bad", "هیچ‌کدام از انواع تانل وصل نشد", f"تنظیم به {TYPE_NAMES[t['type']]} برگشت. ۳۰ دقیقه دیگر دوباره امتحان می‌شود.")
            finally:
                s["busy"] = None

    def switch_type(self, t, ttype, port):
        """Change requested by the user. With a linked node a switch that does not answer is rolled back."""
        s, tid = self.st(t["id"]), t["id"]
        linked = self.links.fresh(tid)
        if linked and ttype not in ((self.links.report(tid) or {}).get("types") or [ttype]):
            raise ValueError(f"سرور مقابل از {TYPE_NAMES[ttype]} پشتیبانی نمی‌کند")
        rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--type", ttype, "--udp-port", str(port or ""), "--check")
        if rc != 0:
            raise ValueError(last_error(msg))
        if s["busy"] == "switch":
            raise ValueError("تغییر دیگری روی این تانل در حال انجام است")
        if not linked:
            rc, _, msg = self.panel.cli("tunnel-set", str(tid), "--type", ttype, "--udp-port", str(port or ""))
            if rc != 0:
                raise ValueError(last_error(msg))
            self.store.event(t, "switch", "info", f"نوع تانل روی این سرور {TYPE_NAMES[ttype]} شد", "سرور مقابل باید با دستور اتصال هماهنگ شود.")
            return False
        was_up = s["up"]
        s["busy"] = "switch"

        def go():
            with self.switch_lock:
                try:
                    self.set_op(tid, "switch", f"در حال تغییر هر دو سرور به {TYPE_NAMES[ttype]}...")
                    if self.apply_type(t, ttype, port):
                        self.set_op(tid, "switch", f"تانل با {TYPE_NAMES[ttype]} وصل است", True, True)
                        self.store.event(t, "switch", "ok", f"نوع تانل به {TYPE_NAMES[ttype]} تغییر کرد")
                    elif was_up:
                        self.apply_type(t, t["type"], t["udp_port"])
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} وصل نشد؛ به {TYPE_NAMES[t['type']]} برگشت", True, False)
                        self.store.event(t, "switch", "warn", f"{TYPE_NAMES[ttype]} وصل نشد", f"تنظیم به {TYPE_NAMES[t['type']]} برگشت.")
                    else:
                        self.set_op(tid, "switch", f"{TYPE_NAMES[ttype]} هم جواب نداد", True, False)
                except RuntimeError as e:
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
            self.notify(f"📊 تانل «{t['name']}»: {title} (سقف {cfg['quota_gb']:g} GB)")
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
                self.store.event(t, "service", "warn", f"سرویس پورت {x['foreign']} روی سرور خارج بالا نیست", "تانل را جدا بررسی کنید؛ خود برنامه (مثلاً xray) گوش نمی‌دهد.")
                self.notify(f"⚠️ تانل «{t['name']}»: سرویس پورت {x['foreign']} روی سرور خارج متوقف شده است.")
            elif not old["up"] and x["up"]:
                old["up"] = True
                self.store.event(t, "service", "ok", f"سرویس پورت {x['foreign']} دوباره بالا آمد")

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

    def notify(self, text):
        self.notes.append([text, 0])
        self.note_ev.set()

    def notifier(self):
        while True:
            self.note_ev.wait(30)
            self.note_ev.clear()
            for note in list(self.notes):
                try:
                    done = self.telegram(note[0]) or not self.settings.get()["telegram"].get("enabled")
                except Exception as e:
                    print("telegram:", e, file=sys.stderr)
                    done = True
                note[1] += 1
                if done or note[1] > 20:
                    self.notes.remove(note)

    # --- main loops
    def run(self):
        threading.Thread(target=self.notifier, daemon=True).start()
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
                        eid = self.open_events.pop(t["id"], None)
                        if eid:
                            self.store.run("UPDATE events SET end=? WHERE id=?", int(time.time()), eid)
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
                    if self.legacy(t) and s["up"]:
                        self.adopt(t)
                if tick % 60 == 0:
                    self.store.prune(now)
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
        info = {"hostname": socket.gethostname(), "version": HELPER_VERSION, "cpus": os.cpu_count() or 1}
        try:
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
        r = subprocess.run(["systemctl", "is-active", "sutaw-gre.service"], capture_output=True, text=True)
        info["service"] = r.stdout.strip() or "unknown"
        return info
