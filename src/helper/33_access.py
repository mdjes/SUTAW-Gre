# ------------------------------------------------------------------ accounts, roles, two-step login, API tokens
ACCESS = os.path.join(CONF_DIR, "access.json")
ROLES = ("viewer", "operator", "admin", "owner")   # each role can do everything the ones before it can
SESSION_HOURS, SESSION_IDLE = 12, 2 * 3600
REMEMBER_DAYS, REMEMBER_MOST = 30, 10    # "remember me": how long, and how many devices per account
SCRYPT = (2 ** 15, 8, 1)
hash_lock = threading.Lock()    # one scrypt (32 MB) at a time, so many logins cannot use up a small server


def hash_password(pw):
    n, r, p = SCRYPT
    salt = os.urandom(16)
    with hash_lock:
        return f"scrypt${n}${r}${p}${salt.hex()}$" + hashlib.scrypt(pw.encode(), salt=salt, n=n, r=r, p=p, maxmem=2 ** 26, dklen=32).hex()


def verify_password(pw, stored):
    """Accepts scrypt and the PBKDF2 hashes ("salt$hash") of older versions and of `mdtun` password resets."""
    f = stored.split("$")
    try:
        if f[0] == "scrypt":
            with hash_lock:
                calc = hashlib.scrypt(pw.encode(), salt=bytes.fromhex(f[4]), n=int(f[1]), r=int(f[2]), p=int(f[3]), maxmem=2 ** 26, dklen=32)
        else:
            calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(f[0]), 200000)
        return hmac.compare_digest(calc.hex(), f[-1])
    except (ValueError, IndexError):
        return False


def totp(secret, counter):
    """RFC 6238 with the defaults of every authenticator app: SHA-1, 30 seconds, 6 digits."""
    mac = hmac.new(base64.b32decode(secret), counter.to_bytes(8, "big"), hashlib.sha1).digest()
    at = mac[-1] & 15
    return f"{(int.from_bytes(mac[at:at + 4], 'big') & 0x7fffffff) % 1000000:06d}"


def digest(s):
    return hashlib.sha256(s.encode()).hexdigest()


class Access:
    """Who may use the panel. The owner account lives in panel.conf (so `mdtun` can reset it); the rest in access.json."""

    def __init__(self, user, hash_):
        self.lock = threading.RLock()
        self.owner, self.owner_hash = user, hash_
        self.sessions, self.pending, self.fails = {}, {}, {}
        self.dummy = hash_password(secrets.token_hex(8))
        d = self.data = read_json(ACCESS, {})
        for k in ("users", "tokens", "owner", "remembered"):
            if not isinstance(d.get(k), dict):
                d[k] = {}
        if d["owner"].get("for") != digest(hash_):
            # The password was reset on the server itself: that also turns two-step login off, for a lost phone.
            d["owner"] = {"for": digest(hash_)}
            self.save()
        # Keys are hashes of the cookie value, so nothing on disk can be used to sign in.
        self.sessions = {k: v for k, v in d["remembered"].items() if isinstance(v, dict) and {"user", "ip", "agent", "created", "seen", "pw"} <= set(v)}

    def save(self):
        os.makedirs(CONF_DIR, exist_ok=True)
        write_json(ACCESS, self.data)

    # --- accounts
    def account(self, name):
        """{role, hash, totp...} of a user name, or None."""
        if name == self.owner:
            return dict(self.data["owner"], role="owner", hash=self.owner_hash)
        u = self.data["users"].get(name)
        return dict(u) if u else None

    def record(self, name):
        return self.data["owner"] if name == self.owner else self.data["users"][name]

    def users(self):
        with self.lock:
            return [{"name": n, "role": self.account(n)["role"], "totp": bool(self.account(n).get("totp")), "last": self.account(n).get("last")}
                    for n in [self.owner] + sorted(self.data["users"])]

    def add_user(self, name, role, pw):
        if not re.fullmatch(r"[A-Za-z0-9_.@-]{3,32}", name):
            raise ValueError("نام کاربری ۳ تا ۳۲ حرف انگلیسی باشد")
        if role not in ROLES[:3]:
            raise ValueError("سطح دسترسی درست نیست")
        check_strength(pw)
        new = hash_password(pw)
        with self.lock:
            if self.account(name):
                raise ValueError("این نام کاربری وجود دارد")
            self.data["users"][name] = {"role": role, "hash": new, "created": int(time.time())}
            self.save()

    def change_user(self, name, role=None, pw=None, reset_totp=False):
        new = None
        if pw:
            check_strength(pw)
            new = hash_password(pw)
        with self.lock:
            u = self.data["users"].get(name)
            if not u:
                raise ValueError("این کاربر پیدا نشد")
            if role is not None:
                if role not in ROLES[:3]:
                    raise ValueError("سطح دسترسی درست نیست")
                u["role"] = role
            if new:
                u["hash"] = new
            if reset_totp:
                u.pop("totp", None)
                u.pop("codes", None)
            self.save()
            self.end_sessions(name)

    def delete_user(self, name):
        with self.lock:
            if not self.data["users"].pop(name, None):
                raise ValueError("این کاربر پیدا نشد")
            for k in [k for k, t in self.data["tokens"].items() if t.get("by") == name]:
                self.data["tokens"].pop(k)
            self.save()
            self.end_sessions(name)

    # --- login
    def limited(self, key, most=5):
        now = time.time()
        with self.lock:
            arr = self.fails[key] = [t for t in self.fails.get(key, []) if now - t < 300]
            if not arr:
                del self.fails[key]
            return len(arr) >= most

    def failed(self, *keys):
        with self.lock:
            for k in keys:
                self.fails.setdefault(k, []).append(time.time())

    def check(self, name, pw):
        """The account when name and password match. Takes the same time for unknown names."""
        with self.lock:
            a = self.account(name)
        good = verify_password(pw, a["hash"] if a else self.dummy)
        return a if a and good else None

    def check_code(self, name, code):
        """A current app code, each usable once, or an unused recovery code."""
        code = re.sub(r"[\s-]", "", str(code)).lower()
        with self.lock:
            r = self.record(name)
            if re.fullmatch(r"\d{6}", code):
                now = int(time.time()) // 30
                for c in (now - 1, now, now + 1):
                    if c > r.get("totp_used", 0) and hmac.compare_digest(totp(r["totp"], c), code):
                        r["totp_used"] = c
                        self.save()
                        return True
            elif digest(code) in r.get("codes", []):
                r["codes"].remove(digest(code))
                self.save()
                return True
        return False

    def start_totp(self, name):
        secret = base64.b32encode(os.urandom(20)).decode()
        with self.lock:
            self.pending[name] = (secret, time.time() + 900)
        label = urllib.parse.quote(f"SUTAW Tunnel:{name}@{socket.gethostname()}")
        return {"secret": secret, "uri": f"otpauth://totp/{label}?secret={secret}&issuer=SUTAW%20Tunnel"}

    def finish_totp(self, name, code):
        with self.lock:
            secret, until = self.pending.get(name, (None, 0))
            now = int(time.time()) // 30
            used = next((c for c in (now - 1, now, now + 1) if secret and until > time.time() and hmac.compare_digest(totp(secret, c), str(code).strip())), None)
            if used is None:
                raise ValueError("کد درست نیست. ساعت گوشی و سرور باید دقیق باشد")
            codes = [secrets.token_hex(5) for _ in range(8)]
            self.pending.pop(name)
            self.record(name).update(totp=secret, totp_used=used, codes=[digest(c) for c in codes])
            self.save()
            return [c[:5] + "-" + c[5:] for c in codes]

    def stop_totp(self, name):
        with self.lock:
            for k in ("totp", "totp_used", "codes"):
                self.record(name).pop(k, None)
            self.save()

    # --- sessions: kept in memory, except the "remember me" ones, which survive a restart of the panel
    def new_session(self, name, ip, agent, remember=False):
        tok, now = secrets.token_urlsafe(32), time.time()
        with self.lock:
            s = {"user": name, "ip": ip, "agent": agent[:160], "created": now, "seen": now, "pw": digest(self.account(name)["hash"])}
            self.sessions[digest(tok)] = s
            if remember:
                kept = self.data["remembered"]
                kept[digest(tok)] = s
                for k in sorted((k for k, v in kept.items() if v["user"] == name), key=lambda k: -kept[k]["seen"])[REMEMBER_MOST:]:
                    self.drop(k)
            self.record(name)["last"] = int(now)
            self.save()
        return tok

    def session(self, tok):
        now, key = time.time(), digest(tok or "")
        with self.lock:
            s = self.sessions.get(key)
            if not s:
                return None
            a, kept = self.account(s["user"]), key in self.data["remembered"]
            # A changed password, here or on the server, ends every session made with the old one.
            if not a or digest(a["hash"]) != s["pw"] or now - s["created"] > (REMEMBER_DAYS * 86400 if kept else SESSION_HOURS * 3600) \
                    or (not kept and now - s["seen"] > SESSION_IDLE):
                if self.drop(key):
                    self.save()
                return None
            s["seen"] = now
            return {"name": s["user"], "role": a["role"], "via": "session"}

    def drop(self, key):
        """Forget one session; True when it was a remembered one and the file has to be written."""
        self.sessions.pop(key, None)
        return self.data["remembered"].pop(key, None) is not None

    def logout(self, tok):
        with self.lock:
            if self.drop(digest(tok or "")):
                self.save()

    def list_sessions(self, name, everyone, current):
        now = digest(current or "")
        with self.lock:
            return [{"id": k[:12], "user": s["user"], "ip": s["ip"], "agent": s["agent"], "created": int(s["created"]), "seen": int(s["seen"]),
                     "current": k == now, "remembered": k in self.data["remembered"]}
                    for k, s in sorted(self.sessions.items(), key=lambda x: -x[1]["seen"]) if everyone or s["user"] == name]

    def end_sessions(self, name, sid=None, keep=None, everyone=False):
        keep = digest(keep) if keep else None
        with self.lock:
            kept = [self.drop(k) for k in [k for k, s in self.sessions.items() if (everyone or s["user"] == name) and (sid is None or k[:12] == sid) and k != keep]]
            if any(kept):
                self.save()

    # --- API tokens; only their hash is stored
    def add_token(self, by, name, role, days):
        name = str(name).strip()[:40]
        if not name or role not in ROLES[:3] or not 1 <= days <= 3650:
            raise ValueError("نام، سطح دسترسی و مدت اعتبار توکن را درست وارد کنید")
        tok = "sutaw_" + secrets.token_urlsafe(32)
        with self.lock:
            self.data["tokens"][digest(tok)] = {"name": name, "role": role, "by": by, "created": int(time.time()), "expires": int(time.time() + days * 86400)}
            self.save()
        return tok

    def token(self, tok):
        with self.lock:
            t = self.data["tokens"].get(digest(tok))
            if not t or t["expires"] < time.time():
                return None
            owner = self.account(t["by"]) if t["by"] != self.owner else {"role": "owner"}
            if not owner:
                return None
            t["used"] = int(time.time())    # saved with the next change; exact times are not worth a disk write per call
            # A token never outranks the person who made it.
            return {"name": "api:" + t["name"], "role": min(t["role"], owner["role"], key=ROLES.index), "via": "token", "key": digest(tok)[:12]}

    def tokens(self):
        with self.lock:
            return [dict({k: t.get(k) for k in ("name", "role", "by", "created", "expires", "used")}, id=k[:12]) for k, t in sorted(self.data["tokens"].items(), key=lambda x: -x[1]["created"])]

    def delete_token(self, tid):
        with self.lock:
            hit = [k for k in self.data["tokens"] if k[:12] == tid]
            for k in hit:
                self.data["tokens"].pop(k)
            self.save()
            return bool(hit)


def check_strength(pw):
    if len(pw) < 10 or len(set(pw)) < 5:
        raise ValueError("رمز حداقل ۱۰ حرف و متنوع باشد")


def allows(role, need):
    return ROLES.index(role) >= ROLES.index(need)


# What each request needs; the first matching line decides. Anything not listed needs the owner.
RULES = [(m, re.compile(p), role) for m, p, role in (
    ("POST", r"/api/(logout|me/.*|account)", "viewer"),
    ("DELETE", r"/api/me/.*", "viewer"),
    ("GET", r"/api/(state|me|protocols|events|incidents(/\d+)?|history|metrics|health|openapi\.json|server|nodes|cores|tunnels(/.*)?)", "viewer"),
    ("GET", r"/api/(alerts|invites)", "admin"),
    ("GET", r"/api/(audit|users|tokens|backups|backup)(/.*)?", "owner"),
    ("POST", r"/api/tunnels/\d+/(test|benchmark|benchmark_stop|mtu|type|tune|via|enable|heal)", "operator"),
    ("POST", r"/api/(service/restart|nettool)", "operator"),
    ("POST", r"/api/update/check", "operator"),
    ("POST", r"/api/(cores|tunnels(/\d+/(ports|settings|update|share|acl))?|invites|telegram(/test)?|update|alerts(/.*)?)", "admin"),
    ("DELETE", r"/api/(tunnels/\d+|invites/\w+|alerts/.*)", "admin"),
)]


def needed_role(method, path):
    return next((role for m, rx, role in RULES if m == method and rx.fullmatch(path)), "owner")
