# ------------------------------------------------------------------ trusted certificate of the panel (ACME, RFC 8555 and 8738)
# Nodes pin the self-signed certificate made at install time, so that one always stays. Browsers get the trusted one:
# they send ALPN or a server name in the TLS hello, and nodes send neither.
ACME_URL = os.environ.get("SUTAW_ACME", "https://acme-v02.api.letsencrypt.org/directory")
WEB_DIR = os.path.join(CONF_DIR, "web")


def openssl(*args, data=None):
    r = subprocess.run(["openssl", *args], input=data, capture_output=True, timeout=60)
    if r.returncode:
        raise ValueError("openssl: " + (r.stderr.decode(errors="replace").strip().splitlines() or ["failed"])[-1][:200])
    return r.stdout


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def is_ip(name):
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def write_private(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.replace(path + ".new", path)


def wants_trusted(hello):
    """True for a ClientHello with ALPN or a server name; None while it is incomplete."""
    if len(hello) < 5:
        return None
    if hello[0] != 22:
        return False
    if len(hello) < 5 + int.from_bytes(hello[3:5], "big"):
        return None
    try:
        p = 5 + 4 + 2 + 32
        p += 1 + hello[p]
        p += 2 + int.from_bytes(hello[p:p + 2], "big")
        p += 1 + hello[p]
        end = p + 2 + int.from_bytes(hello[p:p + 2], "big")
        p += 2
        while p + 4 <= min(end, len(hello)):
            kind, size = int.from_bytes(hello[p:p + 2], "big"), int.from_bytes(hello[p + 2:p + 4], "big")
            if kind in (0, 16):
                return True
            p += 4 + size
    except IndexError:
        pass
    return False


def peek_hello(sock, wait=5):
    end = time.time() + wait
    while time.time() < end:
        got = sock.recv(18000, socket.MSG_PEEK)
        r = wants_trusted(got) if got else False
        if r is not None:
            return r
        time.sleep(0.02)
    return False


def acme_http(method, url, body=None):
    """One request to the certificate authority: (status, headers, body). Also runs on a node for a panel that cannot reach it."""
    if url != ACME_URL and urllib.parse.urlsplit(url)[:2] != urllib.parse.urlsplit(ACME_URL)[:2]:
        raise ValueError("not an address of the certificate authority")
    req = urllib.request.Request(url, body, {"User-Agent": "sutaw-tunnel/" + HELPER_VERSION, **({"Content-Type": "application/jose+json"} if body else {})}, method=method)
    ctx = ssl.create_default_context(cafile=os.environ.get("SUTAW_ACME_CA"))
    try:
        r = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=ctx)).open(req, timeout=20)
    except urllib.error.HTTPError as e:
        r = e
    with r:
        return r.status, {k.lower(): v for k, v in r.headers.items() if k.lower() in ("replay-nonce", "location", "retry-after")}, r.read(200000)


class Acme:
    def __init__(self, send):
        self.send, self.nonce, self.kid = send, None, None
        self.key = os.path.join(WEB_DIR, "account.key")
        if not os.path.exists(self.key):
            write_private(self.key, openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"))
        pub = openssl("pkey", "-in", self.key, "-pubout", "-outform", "DER")[-64:]
        self.jwk = {"crv": "P-256", "kty": "EC", "x": b64u(pub[:32]), "y": b64u(pub[32:])}
        self.thumb = b64u(hashlib.sha256(json.dumps(self.jwk, sort_keys=True, separators=(",", ":")).encode()).digest())
        self.dir = json.loads(self.send("GET", ACME_URL)[2])

    def sign(self, data):
        der = openssl("dgst", "-sha256", "-sign", self.key, data=data)   # SEQUENCE of two INTEGERs
        n = 4 + der[3]
        return b"".join(int.from_bytes(x, "big").to_bytes(32, "big") for x in (der[4:n], der[n + 2:n + 2 + der[n + 1]]))

    def post(self, url, obj, raw=False):
        for attempt in range(6):
            if not self.nonce:
                self.nonce = self.send("HEAD", self.dir["newNonce"])[1]["replay-nonce"]
            head = {"alg": "ES256", "nonce": self.nonce, "url": url, **({"kid": self.kid} if self.kid else {"jwk": self.jwk})}
            p, b = b64u(json.dumps(head).encode()), b64u(json.dumps(obj).encode()) if obj is not None else ""
            code, h, data = self.send("POST", url, json.dumps({"protected": p, "payload": b, "signature": b64u(self.sign(f"{p}.{b}".encode()))}).encode())
            self.nonce = h.get("replay-nonce")
            if code < 400:
                return h, data if raw else json.loads(data or b"{}")
            try:
                err = json.loads(data)
            except ValueError:
                err = {}
            if err.get("type", "").endswith(":badNonce") and attempt < 5:
                continue
            raise ValueError("مرجع گواهی درخواست را رد کرد: " + str(err.get("detail") or code)[:300])

    def wait(self, url, until, secs=90):
        end = time.time() + secs
        while True:
            o = self.post(url, None)[1]
            if o.get("status") in until:
                return o
            if o.get("status") == "invalid":
                err = next((c["error"] for c in o.get("challenges", []) if c.get("error")), o.get("error") or {})
                raise ValueError("مرجع گواهی نتوانست از بیرون به این سرور برسد: " + str(err.get("detail") or "")[:300])
            if time.time() > end:
                raise ValueError("مرجع گواهی به‌موقع جواب نداد")
            time.sleep(2)

    def issue(self, name, method, step):
        """(chain, key) in PEM for one IP address or domain."""
        ip = is_ip(name)
        self.kid = self.post(self.dir["newAccount"], {"termsOfServiceAgreed": True})[0]["location"]
        profiles = self.dir.get("meta", {}).get("profiles") or {}
        if ip and "shortlived" not in profiles:
            raise ValueError("این مرجع برای آی‌پی گواهی نمی‌دهد")
        h, order = self.post(self.dir["newOrder"], {"identifiers": [{"type": "ip" if ip else "dns", "value": name}], **({"profile": "shortlived"} if ip else {})})
        url = h["location"]
        for a in order["authorizations"]:
            auth = self.post(a, None)[1]
            if auth["status"] == "valid":
                continue
            ch = next((c for c in auth["challenges"] if c["type"] == method), None)
            if not ch:
                raise ValueError("این مرجع روش بررسی لازم را ندارد")
            step("مرجع گواهی در حال بررسی این سرور از بیرون است")
            with Answer(method, name, ch["token"], ch["token"] + "." + self.thumb):
                self.post(ch["url"], {})
                self.wait(a, ("valid",))
        step("در حال گرفتن گواهی")
        with tempfile.TemporaryDirectory() as d:
            key = openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256")
            write_private(d + "/k", key)
            csr = openssl("req", "-new", "-key", d + "/k", "-subj", "/", "-addext", f"subjectAltName={'IP' if ip else 'DNS'}:{name}", "-outform", "DER")
        self.post(order["finalize"], {"csr": b64u(csr)})
        order = self.wait(url, ("valid",))
        return self.post(order["certificate"], None, raw=True)[1], key


class Answer:
    """Proves control of this server for as long as the block runs: a file on port 80 or a TLS answer on port 443."""

    def __init__(self, method, name, token, proof):
        self.port = 80 if method == "http-01" else 443
        ctx = None
        if method == "http-01":
            class H(BaseHTTPRequestHandler):
                timeout = 10

                def do_GET(self):
                    good = self.path == "/.well-known/acme-challenge/" + token
                    self.send_response(200 if good else 404)
                    self.end_headers()
                    self.wfile.write(proof.encode() if good else b"")

                def log_message(self, *a):
                    pass
        else:
            class H(BaseHTTPRequestHandler):
                timeout = 10

                def handle(self):
                    pass
            with tempfile.TemporaryDirectory() as d:
                openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "2", "-subj", "/CN=acme", "-keyout", d + "/k", "-out", d + "/c",
                        "-addext", f"subjectAltName={'IP' if is_ip(name) else 'DNS'}:{name}", "-addext", "1.3.6.1.5.5.7.1.31=critical,DER:0420" + hashlib.sha256(proof.encode()).hexdigest())
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.load_cert_chain(d + "/c", d + "/k")
                ctx.set_alpn_protocols(["acme-tls/1"])

        class S(ThreadingHTTPServer):
            daemon_threads = True

            def finish_request(self, request, addr):
                request.settimeout(10)
                try:
                    H(ctx.wrap_socket(request, server_side=True) if ctx else request, addr, self)
                except OSError:
                    pass
        self.srv = S(("0.0.0.0", self.port), H)

    def __enter__(self):
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def __exit__(self, *a):
        self.srv.shutdown()
        self.srv.server_close()


def port_free(port):
    """Nothing listens on the port and no tunnel forwards it."""
    if load_global()["role"] == "iran":
        for t in load_tunnels():
            if t["enabled"] and (t["ports"] == "all" or any(int(x.split(":")[0].split("-")[0]) <= port <= int(x.split(":")[0].split("-")[-1]) for x in t["ports"].split())):
                return False
    try:
        with socket.socket() as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", port))
        return True
    except OSError:
        return False


class WebCert:
    def __init__(self, relay=None):
        self.relay, self.job, self.ctx, self.stamp, self.lock = relay, None, None, None, threading.Lock()
        self.crt, self.key, self.conf = (os.path.join(WEB_DIR, x) for x in ("cert.pem", "key.pem", "web.json"))

    def state(self):
        try:
            with open(self.conf) as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def save(self, **kw):
        write_private(self.conf, json.dumps(dict(self.state(), **kw)).encode())

    def context(self):
        """TLS context with the trusted certificate, or None when there is none or it has expired."""
        try:
            stamp = os.stat(self.crt).st_mtime_ns
        except OSError:
            self.ctx = None
            return None
        with self.lock:
            if stamp != self.stamp:
                self.stamp, self.ctx = stamp, None
                try:
                    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                    c.minimum_version = ssl.TLSVersion.TLSv1_2
                    c.load_cert_chain(self.crt, self.key)
                    c.set_alpn_protocols(["http/1.1"])
                    self.ctx, self.ends = c, self.dates()[1]
                except (OSError, ValueError) as e:
                    print("trusted certificate not usable:", e, flush=True)
            return self.ctx if self.ctx and self.ends > time.time() else None

    def dates(self, path=None):
        out = openssl("x509", "-in", path or self.crt, "-noout", "-dates").decode()
        return [int(ssl.cert_time_to_seconds(x.partition("=")[2].strip())) for x in out.splitlines()[:2]]

    def brief(self):
        """For the dashboard: whether browsers get a trusted certificate, and why not."""
        s, j = self.state(), self.job
        return {"active": bool(self.context()), "busy": bool(j and j["state"] == "running"), "auto": s.get("auto") is not False, "error": s.get("error")}

    def show(self):
        s, j = self.state(), self.job
        out = {"active": bool(self.context()), "name": s.get("name"), "kind": s.get("kind"), "error": s.get("error"), "job": dict(j) if j else None, "ip": load_global()["public_ip"],
               "auto": s.get("auto") is not False}
        if out["active"]:
            out["ends"] = self.ends
        return out

    def send(self, method, url, body=None):
        try:
            return acme_http(method, url, body)
        except OSError as e:
            r = self.relay and self.relay(method, url, body)
            if r:
                return r
            raise ValueError(f"این سرور به مرجع گواهی (Let's Encrypt) نمی‌رسد: {e}") from None

    def issue(self, name):
        """Get a certificate now; raises ValueError with a reason the user can act on."""
        name = (name or "").strip().lower().rstrip(".") or load_global()["public_ip"]
        if is_ip(name):
            if name != load_global()["public_ip"] or not (ipaddress.ip_address(name).is_global or os.environ.get("SUTAW_LAB")):
                raise ValueError("گواهی آی‌پی فقط برای آی‌پی عمومی همین سرور گرفته می‌شود")
        elif not re.fullmatch(r"(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}", name):
            raise ValueError("نام دامنه درست نیست")
        method = "http-01" if port_free(80) else "tls-alpn-01" if port_free(443) else None
        if not method:
            raise ValueError("برای گرفتن گواهی، پورت 80 یا 443 این سرور باید چند ثانیه آزاد باشد. الان هر دو دست تانل یا برنامه‌ی دیگری است")
        step = lambda text: self.job is not None and self.job.update(step=text)  # noqa: E731
        try:
            step("در حال تماس با Let's Encrypt")
            chain, key = Acme(self.send).issue(name, method, step)
            self.install(chain, key, name, "acme")
        except (KeyError, IndexError, json.JSONDecodeError) as e:
            raise ValueError(f"جواب مرجع گواهی قابل فهم نبود: {e!r}") from None
        except OSError as e:
            raise ValueError(str(e)) from None

    def install(self, chain, key, name, kind):
        with tempfile.TemporaryDirectory() as d:
            write_private(d + "/c", chain)
            write_private(d + "/k", key)
            try:
                ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(d + "/c", d + "/k", password=lambda: "")
            except (OSError, ValueError):
                raise ValueError("گواهی و کلید خوانا نیستند یا به هم نمی‌خورند") from None
            if self.dates(d + "/c")[1] < time.time():
                raise ValueError("این گواهی منقضی شده است")
        # Key first: a reader that sees the new certificate must find its key.
        write_private(self.key, key)
        write_private(self.crt, chain)
        write_private(os.path.join(WEB_DIR, "name"), name.encode())
        self.save(name=name, kind=kind, error=None, tried=int(time.time()), tries=0, auto=True)
        if kind == "custom":
            self.job = None

    def claim(self):
        """Mark that a certificate is being fetched; False when one already is."""
        with self.lock:
            if self.job and self.job["state"] == "running":
                return False
            self.job = {"state": "running", "step": "", "error": None}
            return True

    def run(self, name):
        try:
            self.issue(name)
            self.job.update(state="done")
        except Exception as e:
            self.job.update(state="done", error=str(e))
            self.save(error=str(e))
        return self.job["error"]

    def start(self, name):
        if not self.claim():
            raise ValueError("گرفتن گواهی در حال انجام است")
        threading.Thread(target=self.run, args=(name,), daemon=True).start()

    def remove(self):
        for f in (self.crt, self.key, self.conf, os.path.join(WEB_DIR, "name")):
            try:
                os.unlink(f)
            except OSError:
                pass
        self.save(auto=False)    # removed on purpose: do not fetch another one by itself
        self.job = None

    def automatic(self, s, alert):
        """The panel gets a certificate for its own address without being asked, until the user removes it."""
        ip = load_global()["public_ip"]
        if s.get("auto") is False or not is_ip(ip) or not (ipaddress.ip_address(ip).is_global or os.environ.get("SUTAW_LAB")):
            return
        # At once the first time, then after 1, 2, 4, 8 and every 12 hours: the authority limits failed tries.
        n = s.get("tries", 0)
        if n and time.time() - s.get("tried", 0) < min(3600 * 2 ** (n - 1), 12 * 3600):
            return
        if not self.claim():
            return
        self.save(tried=int(time.time()), tries=n + 1)
        error = self.run(ip)
        if error and not n:
            alert("گواهی معتبر پنل گرفته نشد", error)

    def tick(self, alert):
        """Get the first certificate, and renew when a third of the lifetime is left; a failed try is repeated after 4 hours."""
        s = self.state()
        if not s.get("name"):
            return self.automatic(s, alert)
        a, b = self.dates()
        left = b - time.time()
        if s["kind"] != "acme":
            if left < 14 * 86400:
                alert(f"گواهی {s['name']} {'منقضی شده است' if left < 0 else 'کمتر از ۱۴ روز دیگر منقضی می‌شود'}")
        elif left < (b - a) / 3 and time.time() - s.get("tried", 0) > 4 * 3600 and not (self.job and self.job["state"] == "running"):
            self.save(tried=int(time.time()))
            try:
                self.issue(s["name"])
            except ValueError as e:
                self.save(error=str(e))
                alert(f"تمدید گواهی {s['name']} نشد", str(e))
