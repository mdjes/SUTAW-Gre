# ------------------------------------------------------------------ alert channels
LEVELS = ("info", "warning", "critical")
# kind: (level, name in the panel)
ALERTS = {
    "down": ("critical", "قطع شدن تانل"), "up": ("info", "وصل شدن دوباره‌ی تانل"), "failover": ("warning", "تغییر خودکار به پشتیبان"), "failback": ("info", "برگشت به پروتکل اصلی"),
    "loss": ("warning", "گم شدن زیاد بسته‌ها"), "latency": ("warning", "تاخیر زیاد"), "node_down": ("warning", "قطع ارتباط نود با پنل"), "node_up": ("info", "وصل شدن نود به پنل"),
    "cpu": ("warning", "پر شدن پردازنده"), "memory": ("warning", "پر شدن حافظه"), "service": ("warning", "خاموش شدن سرویس پشت پورت"), "quota": ("warning", "سقف ترافیک"),
    "login": ("warning", "ورود ناموفق تکراری"), "update": ("info", "نسخه‌ی جدید"), "backup": ("warning", "خطای پشتیبان‌گیری"), "cert": ("warning", "نزدیک شدن انقضای گواهی پنل"),
    "heal": ("critical", "به بن‌بست خوردن خودترمیمی")}
ALERT_DEFAULTS = {"muted": [], "cooldown": 10, "remind": 0, "quiet": False, "quiet_from": 0, "quiet_to": 7, "cpu": 90, "memory": 90, "loss": 20, "latency": 0}
# type: {field: (pattern, secret)}
CHANNELS = {
    "email": {"host": (r"[\w.-]{1,200}", False), "port": (r"\d{1,5}", False), "security": (r"ssl|starttls|none", False), "user": (r"[^\r\n]{0,200}", False),
              "password": (r"[^\r\n]{0,300}", True), "from": (r"[^\s<>@,]+@[^\s<>@,]+", False), "to": (r"[^\s<>@,]+@[^\s<>@,]+(,[^\s<>@,]+@[^\s<>@,]+){0,9}", False)},
    "discord": {"url": (r"https://(discord|discordapp)\.com/api/webhooks/\d+/[\w-]+", True)},
    "ntfy": {"url": (r"https?://[\w.-]+(:\d+)?/[\w-]{1,64}", False), "token": (r"[\w.-]{0,200}", True)},
    "webhook": {"url": (r"https?://[^\s\"'<>]{3,500}", True), "secret": (r"[^\r\n]{0,200}", True)},
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):
        return None


def post_out(url, data, headers, timeout=12):
    """POST to an address an admin entered. This server itself and link-local (cloud metadata) addresses are refused."""
    host = urllib.parse.urlsplit(url).hostname or ""
    try:
        addrs = {ipaddress.ip_address(x[4][0]) for x in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)}
    except (OSError, ValueError):
        raise OSError(f"{host}: name not found") from None
    if any((a.is_loopback or a.is_link_local or a.is_unspecified or a.is_multicast) for a in addrs) and not os.environ.get("SUTAW_LAB"):
        raise ValueError("این آدرس مجاز نیست")
    req = urllib.request.Request(url, data, dict({"User-Agent": "SUTAW-Tunnel"}, **headers))
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=timeout) as r:
            r.read(1000)
    except urllib.error.HTTPError as e:
        raise ValueError(f"{host}: HTTP {e.code}") from None


def send_email(c, subject, text):
    msg = email.message.EmailMessage()
    msg["Subject"], msg["From"], msg["To"], msg["Date"] = subject, c["from"], c["to"], email.utils.formatdate()
    msg.set_content(text)
    tls = ssl.create_default_context()
    if c["security"] == "ssl":
        s = smtplib.SMTP_SSL(c["host"], int(c["port"]), timeout=15, context=tls)
    else:
        s = smtplib.SMTP(c["host"], int(c["port"]), timeout=15)
    try:
        if c["security"] == "starttls":
            s.starttls(context=tls)
        if c.get("user"):
            if c["security"] == "none":
                raise ValueError("رمز ایمیل بدون TLS فرستاده نمی‌شود؛ ssl یا starttls را انتخاب کنید")
            s.login(c["user"], c.get("password", ""))
        s.send_message(msg)
    except smtplib.SMTPResponseException as e:
        raise ValueError(f"SMTP {e.smtp_code}: {e.smtp_error.decode(errors='replace')[:200] if isinstance(e.smtp_error, bytes) else e.smtp_error}") from None
    except (smtplib.SMTPRecipientsRefused, smtplib.SMTPNotSupportedError) as e:
        raise ValueError(f"SMTP: {str(e)[:200]}") from None
    finally:
        s.close()


def deliver(ch, a):
    """Send one alert {kind, level, title, text, tunnel, time, server}. OSError means: try again later."""
    c, body = ch["config"], f"{a['title']}\n{a['text']}".strip() + f"\n\n{a['server']}"
    js = {"Content-Type": "application/json"}
    if ch["type"] == "email":
        send_email(c, f"[{a['server']}] {a['title']}", body)
    elif ch["type"] == "discord":
        post_out(c["url"], json.dumps({"content": body[:1900], "allowed_mentions": {"parse": []}}).encode(), js)
    elif ch["type"] == "ntfy":
        head = {"Title": base64_header(a["title"]), "Priority": {"critical": "5", "warning": "4"}.get(a["level"], "3")}
        if c.get("token"):
            head["Authorization"] = "Bearer " + c["token"]
        post_out(c["url"], f"{a['text']}\n{a['server']}".strip().encode(), head)
    elif ch["type"] == "webhook":
        raw = json.dumps(a, ensure_ascii=False).encode()
        head = dict(js)
        if c.get("secret"):
            head["X-SUTAW-Signature"] = "sha256=" + hmac.new(c["secret"].encode(), raw, hashlib.sha256).hexdigest()
        post_out(c["url"], raw, head)


def base64_header(s):
    return "=?UTF-8?B?" + base64.b64encode(s.encode()).decode() + "?="


def clean_channel(b, old=None):
    """A validated channel from a form. Secret fields left empty keep their saved value."""
    kind = old["type"] if old else b.get("type")
    if kind not in CHANNELS:
        raise ValueError("نوع کانال درست نیست")
    given = b.get("config") if isinstance(b.get("config"), dict) else {}
    cfg = {}
    for k, (rx, secret) in CHANNELS[kind].items():
        v = str(given.get(k, "")).strip()
        if secret and not v and old:
            v = old["config"].get(k, "")
        if not re.fullmatch(rx, v):
            raise ValueError(f"مقدار «{k}» درست نیست")
        cfg[k] = v
    if kind == "email" and not 1 <= int(cfg["port"]) <= 65535:
        raise ValueError("مقدار «port» درست نیست")
    level = b.get("level", "info")
    return {"id": old["id"] if old else secrets.token_hex(4), "type": kind, "name": str(b.get("name", "")).strip()[:40] or kind, "enabled": bool(b.get("enabled", True)),
            "level": level if level in LEVELS else "info", "config": cfg}


def show_channel(ch):
    """A channel without its secrets, for the panel and the API."""
    spec = CHANNELS[ch["type"]]
    return dict(ch, config={k: ("" if spec[k][1] else v) for k, v in ch["config"].items()}, saved=[k for k, v in ch["config"].items() if spec[k][1] and v])


def clean_rules(b):
    r = dict(ALERT_DEFAULTS)
    r["muted"] = [k for k in ALERTS if k in (b.get("muted") or [])]
    r["quiet"] = bool(b.get("quiet"))
    for k, lo, hi in (("cooldown", 0, 1440), ("remind", 0, 1440), ("quiet_from", 0, 23), ("quiet_to", 0, 23), ("cpu", 0, 100), ("memory", 0, 100), ("loss", 0, 100), ("latency", 0, 10000)):
        v = float(b.get(k, r[k]) or 0)
        if not lo <= v <= hi:
            raise ValueError(f"مقدار «{k}» درست نیست")
        r[k] = int(v)
    return r


class Alerts:
    """Decides what is sent, when and where. Every alert is also an event in the panel, whatever is decided here."""

    def __init__(self, mon):
        self.mon, self.queue, self.ev, self.lock = mon, deque(), threading.Event(), threading.Lock()
        self.sent, self.skipped, self.told, self.bad = {}, {}, set(), {}

    def rules(self):
        return dict(ALERT_DEFAULTS, **self.mon.settings.get().get("alerts", {}))

    def channels(self):
        return self.mon.settings.get().get("channels", [])

    def add(self, kind, title, text="", t=None, key=None):
        r, now, tid = self.rules(), time.time(), t["id"] if t else 0
        level = ALERTS[kind][0]
        with self.lock:
            if kind in r["muted"]:
                return
            pair = {"up": "down", "node_up": "node_down"}.get(kind)
            if pair:
                # "It is back" only makes sense to someone who was told that it was gone.
                if (pair, tid) not in self.told:
                    return
                self.told.discard((pair, tid))
            else:
                k = (kind, tid, key)
                if key != "remind" and now - self.sent.get(k, 0) < r["cooldown"] * 60:
                    self.skipped[k] = self.skipped.get(k, 0) + 1
                    return
                self.sent[k] = now
                if kind in ("down", "node_down"):
                    self.told.add((kind, tid))
                n = self.skipped.pop(k, 0)
                if n:
                    text = f"{text}\n({n} هشدار مشابه در این فاصله فرستاده نشد)".strip()
            self.queue.append({"kind": kind, "level": level, "title": title, "text": text, "tunnel": t["name"] if t else None, "time": int(now),
                               "server": self.mon.settings.get()["telegram"].get("label") or socket.gethostname(), "_left": None, "_tries": 0})
        self.ev.set()

    def quiet_now(self, r):
        h, a, b = time.localtime().tm_hour, r["quiet_from"], r["quiet_to"]
        return r["quiet"] and a != b and (a <= h < b if a < b else h >= a or h < b)

    def targets(self, a):
        out = [c["id"] for c in self.channels() if c["enabled"] and LEVELS.index(a["level"]) >= LEVELS.index(c["level"])]
        return out + (["telegram"] if self.mon.settings.get()["telegram"].get("enabled") else [])

    def send_pending(self):
        r = self.rules()
        for a in list(self.queue):
            if a["level"] != "critical" and self.quiet_now(r):
                continue    # kept until the quiet hours are over
            if a["_left"] is None:
                a["_left"] = self.targets(a)
            public = {k: v for k, v in a.items() if k[0] != "_"}
            for cid in list(a["_left"]):
                ch = next((c for c in self.channels() if c["id"] == cid), None)
                try:
                    if cid == "telegram":
                        done = self.mon.telegram(f"{'🔴' if a['level'] == 'critical' else '⚠️' if a['level'] == 'warning' else '✅'} {a['title']}\n{a['text']}".strip())
                        if not done:
                            raise OSError("تلگرام در دسترس نیست")
                    elif ch:
                        deliver(ch, public)
                    self.bad.pop(cid, None)
                    a["_left"].remove(cid)
                except OSError as e:
                    self.bad[cid] = {"error": str(e)[:200], "time": int(time.time())}
                except Exception as e:  # a wrong setting; trying again cannot help
                    self.bad[cid] = {"error": str(e)[:200], "time": int(time.time())}
                    a["_left"].remove(cid)
            a["_tries"] += 1
            if not a["_left"] or a["_tries"] > 20:
                self.queue.remove(a)

    def loop(self):
        while True:
            self.ev.wait(30)
            self.ev.clear()
            try:
                self.send_pending()
            except Exception as e:
                print("alerts:", repr(e), file=sys.stderr)

    # --- thresholds, looked at every 15 seconds
    def over(self, key, value, limit, need=8):
        """True once when a value stayed over its limit for `need` checks; rearmed after it dropped clearly."""
        s = self.sent_over = getattr(self, "sent_over", {})
        n, told = s.get(key, (0, False))
        if not limit or value is None or value < limit * 0.9:
            s[key] = (0, False)
            return False
        n = n + 1 if value >= limit else n
        s[key] = (n, told or n >= need)
        return n >= need and not told

    def check(self, tunnels, info):
        r, mon = self.rules(), self.mon
        if self.over("cpu", info.get("cpu"), r["cpu"]):
            self.add("cpu", f"پردازنده‌ی سرور {info['cpu']:.0f}٪ پر است", "چند دقیقه است که پایین نیامده.")
        mem = 100 * info["mem_used"] / info["mem_total"] if info.get("mem_total") else None
        if self.over("memory", mem, r["memory"]):
            self.add("memory", f"حافظه‌ی سرور {mem:.0f}٪ پر است")
        for t in tunnels:
            s, tid = mon.st(t["id"]), t["id"]
            # Right after an outage the window still holds its missed pings; that is the outage, not packet loss.
            loss = mon.loss(s) if s["up"] and time.time() - (s["since"] or 0) >= s["rtt"].maxlen * PING_EVERY else None
            if self.over(("loss", tid), loss, r["loss"]):
                self.add("loss", f"تانل «{t['name']}»: {loss:.0f}٪ بسته‌ها گم می‌شود", TYPE_NAMES[t["type"]], t)
                mon.store.event(t, "loss", "warn", f"{loss:.0f}٪ بسته‌ها گم می‌شود", "بیشتر از حدی که در هشدارها تعیین شده است.")
            if self.over(("latency", tid), s["last_rtt"] if s["up"] else None, r["latency"]):
                self.add("latency", f"تانل «{t['name']}»: تاخیر {s['last_rtt']:.0f} میلی‌ثانیه است", TYPE_NAMES[t["type"]], t)
            if mon.managed(t):
                fresh, was = mon.links.fresh(tid), s.get("node_seen")
                if was and not fresh:
                    self.add("node_down", f"نود «{t['name']}» دیگر به پنل وصل نیست", "اگر تانل هنوز کار می‌کند، فقط مدیریت از راه دور قطع است.", t)
                elif fresh and was is False:
                    self.add("node_up", f"نود «{t['name']}» دوباره به پنل وصل شد", "", t)
                if fresh or was:
                    s["node_seen"] = fresh
            if r["remind"] and s["up"] is False and s["since"]:
                n = int((time.time() - s["since"]) // (r["remind"] * 60))
                if n > s.get("reminded", 0):
                    self.add("down", f"تانل «{t['name']}» هنوز قطع است", f"مدت قطعی: {fmt_dur(time.time() - s['since'])}", t, key="remind")
                s["reminded"] = n
            elif s["up"]:
                s["reminded"] = 0
