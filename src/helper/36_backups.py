# ------------------------------------------------------------------ scheduled, encrypted and remote backups
BACKUP_DIR = os.environ.get("SUTAW_BACKUPS", "/var/backups/sutaw-gre/auto")
BACKUP_DEFAULTS = {"auto": True, "hour": 4, "keep": 14, "passphrase": "", "s3": {}}
BACKUP_NAME = r"sutaw-\d{8}-\d{6}-(auto|manual|before-restore)(\.enc)?\.json"
KDF_ROUNDS = 600000


def openssl_crypt(data, passphrase, decrypt=False):
    # The passphrase goes through the environment: command lines are visible to other users, this is not.
    r = subprocess.run(["openssl", "enc", "-aes-256-cbc", "-pbkdf2", "-iter", str(KDF_ROUNDS), "-pass", "env:SUTAW_PASS"] + (["-d"] if decrypt else ["-salt"]),
                       input=data, capture_output=True, env=dict(os.environ, SUTAW_PASS=passphrase))
    if r.returncode:
        raise ValueError("رمز فایل پشتیبان درست نیست" if decrypt else "رمزنگاری پشتیبان انجام نشد")
    return r.stdout


def seal(obj, passphrase):
    """AES-256-CBC by openssl, then HMAC-SHA256 with a separately derived key, so a changed file is refused."""
    data, salt = openssl_crypt(json.dumps(obj, ensure_ascii=False).encode(), passphrase), os.urandom(16)
    key = hashlib.pbkdf2_hmac("sha256", passphrase.encode(), salt, KDF_ROUNDS)
    return {"app": "SUTAW-Gre", "encrypted": 1, "salt": salt.hex(), "mac": hmac.new(key, data, hashlib.sha256).hexdigest(), "data": base64.b64encode(data).decode()}


def unseal(obj, passphrase):
    if not isinstance(obj, dict) or not obj.get("encrypted"):
        return obj
    if not passphrase:
        raise ValueError("این فایل رمزدار است؛ رمز آن را وارد کنید")
    try:
        data = base64.b64decode(obj["data"], validate=True)
        key = hashlib.pbkdf2_hmac("sha256", passphrase.encode(), bytes.fromhex(obj["salt"]), KDF_ROUNDS)
        good = hmac.compare_digest(hmac.new(key, data, hashlib.sha256).hexdigest(), str(obj["mac"]))
    except (KeyError, ValueError, TypeError):
        raise ValueError("فایل پشتیبان خراب است") from None
    if not good:
        raise ValueError("رمز فایل پشتیبان درست نیست یا فایل تغییر کرده است")
    return json.loads(openssl_crypt(data, passphrase, decrypt=True))


def s3_sign(method, url, region, key, secret, payload, now, extra=None):
    """AWS Signature Version 4 headers for one request."""
    u = urllib.parse.urlsplit(url)
    stamp, day, sha = time.strftime("%Y%m%dT%H%M%SZ", now), time.strftime("%Y%m%d", now), hashlib.sha256(payload).hexdigest()
    head = dict({"host": u.netloc, "x-amz-content-sha256": sha, "x-amz-date": stamp}, **(extra or {}))
    names = ";".join(sorted(head))
    canon = "\n".join([method, u.path or "/", u.query, "".join(f"{k}:{head[k]}\n" for k in sorted(head)), names, sha])
    scope = f"{day}/{region}/s3/aws4_request"
    k = ("AWS4" + secret).encode()
    for part in (day, region, "s3", "aws4_request"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    sig = hmac.new(k, "\n".join(["AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(canon.encode()).hexdigest()]).encode(), hashlib.sha256).hexdigest()
    head["authorization"] = f"AWS4-HMAC-SHA256 Credential={key}/{scope},SignedHeaders={names},Signature={sig}"
    head.pop("host")
    return head


def s3_put(c, name, payload):
    url = f"{c['endpoint'].rstrip('/')}/{urllib.parse.quote(c['bucket'])}/{urllib.parse.quote((c.get('prefix') or '') + name)}"
    req = urllib.request.Request(url, payload, s3_sign("PUT", url, c.get("region") or "us-east-1", c["key"], c["secret"], payload, time.gmtime()), method="PUT")
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=60) as r:
            r.read(1000)
    except urllib.error.HTTPError as e:
        m = re.search(rb"<Code>([^<]+)</Code>", e.read(2000))
        raise ValueError(f"S3: {m.group(1).decode() if m else e.code}") from None


class Backups:
    def __init__(self, panel):
        self.panel, self.lock, self.last = panel, threading.Lock(), None

    def config(self):
        return dict(BACKUP_DEFAULTS, **self.panel.mon.settings.get().get("backups", {}))

    def show(self):
        c = self.config()
        s3 = c["s3"] or {}
        return {"auto": c["auto"], "hour": c["hour"], "keep": c["keep"], "encrypted": bool(c["passphrase"]), "last": self.last, "files": self.files(),
                "s3": dict({k: s3.get(k, "") for k in ("endpoint", "region", "bucket", "prefix", "key")}, enabled=bool(s3.get("enabled")), has_secret=bool(s3.get("secret")))}

    def save_config(self, b):
        old, s3 = self.config(), b.get("s3") if isinstance(b.get("s3"), dict) else {}
        hour, keep, pw = int(b.get("hour", 4)), int(b.get("keep", 14)), str(b.get("passphrase", ""))
        if not 0 <= hour <= 23 or not 1 <= keep <= 365:
            raise ValueError("ساعت یا تعداد نگه‌داری درست نیست")
        if pw and len(pw) < 12:
            raise ValueError("رمز پشتیبان حداقل ۱۲ حرف باشد")
        new = {k: str(s3.get(k, "")).strip() for k in ("endpoint", "region", "bucket", "prefix", "key")}
        new.update(enabled=bool(s3.get("enabled")), secret=str(s3.get("secret", "")).strip() or (old["s3"] or {}).get("secret", ""))
        if new["enabled"]:
            if not re.fullmatch(r"https?://[\w.-]+(:\d+)?/?", new["endpoint"]) or not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", new["bucket"]) \
                    or not re.fullmatch(r"[\w./-]{0,100}", new["prefix"]) or not re.fullmatch(r"[\w-]{0,40}", new["region"]) or not new["key"] or not new["secret"]:
                raise ValueError("تنظیمات S3 کامل یا درست نیست")
            if not (pw or (old["passphrase"] and not b.get("clear_passphrase"))):
                raise ValueError("برای فرستادن پشتیبان به بیرون از سرور، اول رمز پشتیبان را تعیین کنید")
        cfg = {"auto": bool(b.get("auto")), "hour": hour, "keep": keep, "passphrase": "" if b.get("clear_passphrase") else pw or old["passphrase"], "s3": new}
        self.panel.mon.settings.update(lambda s: s.update(backups=cfg))

    def files(self):
        try:
            names = [n for n in os.listdir(BACKUP_DIR) if re.fullmatch(BACKUP_NAME, n)]
        except OSError:
            return []
        out = []
        for n in sorted(names, reverse=True):
            st = os.stat(os.path.join(BACKUP_DIR, n))
            out.append({"name": n, "time": int(st.st_mtime), "size": st.st_size, "encrypted": ".enc." in n, "kind": re.fullmatch(BACKUP_NAME, n).group(1)})
        return out

    def read(self, name):
        if not re.fullmatch(BACKUP_NAME, name):
            raise ValueError("این پشتیبان پیدا نشد")
        try:
            with open(os.path.join(BACKUP_DIR, name), "rb") as f:
                return f.read()
        except OSError:
            raise ValueError("این پشتیبان پیدا نشد") from None

    def delete(self, name):
        self.read(name)
        os.unlink(os.path.join(BACKUP_DIR, name))

    def make(self, kind):
        """Write one backup, send it to S3 when that is on, and drop the oldest automatic ones."""
        with self.lock:
            c = self.config()
            obj = self.panel.backup()
            if c["passphrase"]:
                obj = seal(obj, c["passphrase"])
            raw = json.dumps(obj, ensure_ascii=False).encode()
            os.makedirs(BACKUP_DIR, mode=0o700, exist_ok=True)
            name = f"sutaw-{time.strftime('%Y%m%d-%H%M%S')}-{kind}{'.enc' if c['passphrase'] else ''}.json"
            write_json(os.path.join(BACKUP_DIR, name), obj)
            for f in [f for f in self.files() if f["kind"] == kind][c["keep"]:]:
                os.unlink(os.path.join(BACKUP_DIR, f["name"]))
            self.last = {"time": int(time.time()), "name": name, "ok": True, "remote": None, "error": ""}
            if c["s3"] and c["s3"].get("enabled"):
                try:
                    s3_put(c["s3"], name, raw)
                    self.last["remote"] = True
                except (OSError, ValueError) as e:
                    self.last.update(ok=False, remote=False, error=str(e)[:200])
            return self.last

    def tick(self):
        """Called every 15 seconds: one automatic backup a day, after the chosen hour."""
        c, n = self.config(), time.localtime()
        today = time.strftime("%Y%m%d", n)
        if not c["auto"] or n.tm_hour < c["hour"] or getattr(self, "day", "") == today or not load_tunnels():
            return
        self.day = today
        if any(f["kind"] == "auto" and f["name"].startswith(f"sutaw-{today}-") for f in self.files()):
            return
        try:
            r = self.make("auto")
            err = r["error"]
        except (OSError, ValueError) as e:
            err = str(e)[:200]
            self.last = {"time": int(time.time()), "name": None, "ok": False, "remote": None, "error": err}
        if err:
            self.panel.mon.store.event(None, "backup", "warn", "پشتیبان‌گیری خودکار کامل نشد", err)
            self.panel.mon.alerts.add("backup", "پشتیبان‌گیری خودکار کامل نشد", err)

    def preview(self, b):
        """What a restore would change, without changing anything."""
        check_backup(b)
        now = self.panel.backup()
        old, new, out = now["tunnels"], b["tunnels"], []
        for tid in sorted(set(old) | set(new), key=int):
            a, z = old.get(tid), new.get(tid)
            # Keys are compared but never shown.
            diff = [] if not a or not z else [{"key": k, "from": "" if k == "AGENT_TOKEN" else a.get(k, ""), "to": "" if k == "AGENT_TOKEN" else z.get(k, "")}
                                              for k in sorted(set(a) | set(z)) if a.get(k, "") != z.get(k, "")]
            src = z or a
            out.append({"id": int(tid), "name": src.get("NAME", ""), "peer": src.get("PEER_IP", ""), "change": "add" if not a else "remove" if not z else "edit" if diff else "same", "fields": diff})
        warn = []
        g = load_global()
        if b.get("public_ip") != g["public_ip"]:
            warn.append(f"این پشتیبان از سروری با آی‌پی {b.get('public_ip')} گرفته شده است؛ سرورهای مقابل باید دوباره وصل شوند.")
        if tuple(int(x) for x in re.findall(r"\d+", str(b.get("version", "0")))[:3]) > tuple(int(x) for x in re.findall(r"\d+", HELPER_VERSION)[:3]):
            warn.append(f"این پشتیبان از نسخه‌ی جدیدتر {b.get('version')} است؛ اول این سرور را آپدیت کنید.")
        keep = {g["ssh_port"], str(self.panel.port)}
        for z in new.values():
            for p, _ in port_targets(z.get("PORTS", "all") or "all"):
                if str(p) in keep:
                    warn.append(f"پورت {p} برای SSH یا پنل رزرو است و بازیابی رد می‌شود.")
        return {"tunnels": out, "warnings": warn, "created": b.get("created"), "version": b.get("version"), "settings": isinstance(b.get("settings"), dict)}


def check_backup(b):
    if b.get("app") != "SUTAW-Gre" or b.get("format") != 1 or not isinstance(b.get("tunnels"), dict):
        raise ValueError("این فایل پشتیبان SUTAW نیست")
    if b.get("role") != load_global()["role"]:
        raise ValueError("این پشتیبان برای سرور ایران است، نه خارج" if b.get("role") == "iran" else "این پشتیبان برای سرور خارج است، نه ایران")
    for tid, conf in b["tunnels"].items():
        if not re.fullmatch(r"[1-9][0-9]{0,2}", str(tid)) or not isinstance(conf, dict):
            raise ValueError("فایل پشتیبان خراب است")
        for k, v in conf.items():
            if not re.fullmatch(r"[A-Z_]{1,20}", str(k)) or re.search(r"['\x00-\x1f]", str(v)):
                raise ValueError("فایل پشتیبان خراب است")
