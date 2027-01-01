#!/usr/bin/env python3
"""Accounts, 2FA, API tokens, alert channels and backups against a running lab panel. Run on iran with SUTAW_LAB=1 panel and one tunnel."""
import base64, hashlib, hmac, http.server, json, os, re, socketserver, ssl, struct, sys, threading, time, urllib.error, urllib.request
conf = dict(re.findall(r"^(\w+)='(.*)'$", open("/etc/sutaw-gre/panel.conf").read(), re.M))
pw = os.environ.get("PANEL_PASS") or open("/var/lib/sutaw-gre/panel-first-password").read().strip()
BASE, ctx, bad = f"https://127.0.0.1:{conf['PORT']}/{conf['BASE']}/api/", ssl._create_unverified_context(), []
def call(m, p, b=None, who="", **extra):
    h = {"X-SUTAW": "1", **{k.replace("_", "-"): v for k, v in extra.items()}}
    if who: h.update({"Authorization": "Bearer " + who} if not who.startswith("sutaw_s=") else {"Cookie": who})
    r = urllib.request.Request(BASE + p, method=m, data=json.dumps(b).encode() if b is not None else None, headers=h)
    try: r = urllib.request.urlopen(r, context=ctx, timeout=60)
    except urllib.error.HTTPError as e: r = e
    raw = r.read()
    try: return r.status, json.loads(raw), r.headers
    except ValueError: return r.status, raw.decode(), r.headers
def ok(name, good, got=""):
    print("  ok  " if good else "  FAIL", name, "" if good else got)
    if not good: bad.append(name)
def login(user, password, code=""):
    s, b, h = call("POST", "login", {"user": user, "password": password, "code": code})
    return s, b, (h["Set-Cookie"] or "").split(";")[0]
def totp(secret, step=0):
    d = hmac.new(base64.b32decode(secret + "=" * (-len(secret) % 8)), struct.pack(">Q", int(time.time()) // 30 + step), hashlib.sha1).digest(); o = d[-1] & 15
    return "%06d" % ((struct.unpack(">I", d[o:o + 4])[0] & 0x7fffffff) % 1000000)

s, b, own = login(conf["USER"], pw); ok("owner logs in with the 5.9 password", s == 200, b)
for n in ("viewer1", "oper1", "adm1"): call("DELETE", "users/" + n, None, own)  # left by an aborted run
for x in call("GET", "alerts", None, own)[1]["channels"]: call("DELETE", "alerts/channels/" + x["id"], None, own)
print("roles")
P1 = "Corner-lamp-42"
for name, role in (("viewer1", "viewer"), ("oper1", "operator"), ("adm1", "admin")):
    s, b, _ = call("POST", "users", {"name": name, "role": role, "password": P1}, own); ok("create " + name, s == 200, b)
s, b, _ = call("POST", "users", {"name": "weak", "role": "viewer", "password": "1111111111"}, own); ok("weak password refused", s == 400, b)
c = {n: login(n, P1)[2] for n in ("viewer1", "oper1", "adm1")}
want = [("GET", "state", None, (200, 200, 200)), ("GET", "tokens", None, (403, 403, 403)), ("GET", "alerts", None, (403, 403, 200)), ("GET", "backups", None, (403, 403, 403)),
        ("POST", "tunnels/1/enable", {"on": True}, (403, 200, 200)), ("DELETE", "tunnels/99", None, (403, 403, 400)), ("POST", "users", {"name": "x1", "role": "owner", "password": P1}, (403, 403, 403)), ("GET", "nope", None, (403, 403, 403))]
for m, p, b, exp in want:
    got = tuple(call(m, p, b, c[n])[0] for n in c); ok(f"{m} {p} for viewer/operator/admin", got == exp, got)
text = json.dumps(call("GET", "state", None, c["viewer1"])[1]); ok("viewer state has no join command or key", "sg3" not in text and '"join": "' not in text, re.findall(r'"join": .{60}', text))
ok("no session", call("GET", "state")[0] == 401)
r = urllib.request.Request(BASE + "tunnels/1/restart", method="POST", data=b"{}", headers={"Cookie": own})
try: s = urllib.request.urlopen(r, context=ctx).status
except urllib.error.HTTPError as e: s = e.code
ok("request without the CSRF header refused", s == 403, s)
print("two-step login")
s, b, _ = call("POST", "me/totp/start", {"current": "wrong"}, c["adm1"]); ok("wrong password refused", s >= 400, b)
s, b, _ = call("POST", "me/totp/start", {"current": P1}, c["adm1"]); ok("start", s == 200, b); sec = b["secret"]
s, b, _ = call("POST", "me/totp/confirm", {"code": totp(sec)}, c["adm1"]); ok("confirm", s == 200 and len(b["codes"]) >= 8, b); codes = b["codes"]
s, b, _ = login("adm1", P1); ok("asks for the code", s == 403 and b["error"] == "otp", b)
ok("wrong code", login("adm1", P1, "000000")[1]["error"] == "otp wrong")
ok("used code refused again", login("adm1", P1, totp(sec))[0] != 200)
ok("next code works", login("adm1", P1, totp(sec, 1))[0] == 200)
ok("recovery code works once", login("adm1", P1, codes[0])[0] == 200 and login("adm1", P1, codes[0])[0] != 200)
print("API")
for _ in range(30):
    if call("GET", "state", None, own)[1]["tunnels"][0]["status"] == "online": break
    time.sleep(1)
s, b, _ = call("POST", "tokens", {"name": "mon", "role": "viewer", "days": 30}, own); ok("token", s == 200, b); tok = b["token"]
ok("token hidden in the list", tok not in json.dumps(call("GET", "tokens", None, own)[1]))
s, b, _ = call("GET", "v1/tunnels?limit=1&status=online", None, tok); ok("v1 tunnels", s == 200 and "fin" in json.dumps(b), b)
s, b, _ = call("POST", "v1/tunnels/1/test", {}, tok); ok("structured 403", s == 403 and isinstance(b["error"], dict), b)
s, b, _ = call("GET", "v1/metrics", None, tok); ok("metrics", s == 200 and "sutaw_" in b, b); print("     ", *[x for x in str(b).splitlines() if x[0] != "#"][:4], sep="\n      ")
s, b, _ = call("GET", "v1/openapi.json", None, tok); ok("openapi", s == 200 and b["openapi"].startswith("3"), b)
s, b, _ = call("POST", "tokens", {"name": "op", "role": "operator", "days": 30}, own); op = b["token"]
a = [call("POST", "v1/tunnels/1/test", {}, op, Idempotency_Key="lab-key-1") for _ in range(2)]; ok("same Idempotency-Key runs once", a[0][:2] == a[1][:2] and a[0][0] == 200, a)
s, b, _ = call("GET", "me", None, tok); ok("token on GET me", s in (200, 403), b)
n = [call("GET", "v1/health", None, tok)[0] for _ in range(130)]; ok("rate limit", 429 in n and n[0] == 200, n[-3:])
print("alerts")
seen = []
class Hook(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        seen.append((self.path, dict(self.headers), self.rfile.read(int(self.headers["Content-Length"])))); self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
class Smtp(socketserver.StreamRequestHandler):
    def handle(self):
        w = lambda x: self.wfile.write(x.encode() + b"\r\n"); w("220 lab")
        while (l := self.rfile.readline().strip()):
            u = l.upper()
            if u == b"DATA":
                w("354 go"); d = b""
                while not d.endswith(b"\r\n.\r\n"): d += self.rfile.readline()
                seen.append(("smtp", {}, d)); w("250 ok")
            elif u == b"QUIT": return w("221 bye")
            else: w("250 ok")
hs, ss = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Hook), socketserver.ThreadingTCPServer(("127.0.0.1", 0), Smtp)
for x in (hs, ss): threading.Thread(target=x.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{hs.server_port}/"
ids = {}
for t, cfg in (("webhook", {"url": url + "hook", "secret": "s3cr3t-key"}), ("ntfy", {"url": url + "topic"}), ("email", {"host": "127.0.0.1", "port": str(ss.server_address[1]), "security": "none", "from": "a@lab.test", "to": "b@lab.test"})):
    s, b, _ = call("POST", "alerts/channels", {"type": t, "name": t, "level": "info", "enabled": True, "config": cfg}, own); ok("add " + t, s == 200, b)
ok("only discord.com for Discord", call("POST", "alerts/channels", {"type": "discord", "name": "d", "level": "info", "enabled": True, "config": {"url": url}}, own)[0] == 400)
for ch in call("GET", "alerts", None, own)[1]["channels"]:
    ids[ch["type"]] = ch["id"]; k = len(seen); s, b, _ = call("POST", f"alerts/channels/{ch['id']}/test", {}, own); ok("test message by " + ch["type"], s == 200 and len(seen) > k, b)
ok("channel secret hidden", "s3cr3t-key" not in json.dumps(call("GET", "alerts", None, own)[1]))
w = next((x for x in seen if x[0] == "/hook"), None)
sig = {k.lower(): v for k, v in w[1].items()}["x-sutaw-signature"]; ok("webhook signature", sig.split("=")[-1] == hmac.new(b"s3cr3t-key", w[2], hashlib.sha256).hexdigest(), sig)
k = len(seen); [login("nobody", "x") for _ in range(6)]; time.sleep(4); ok("failed logins raise one alert", sum(x[0] == "/hook" for x in seen[k:]) == 1, [x[2][:200] for x in seen[k:] if x[0] == "/hook"])
print("backups")
s, b, _ = call("POST", "backups/config", {"auto": True, "hour": 3, "keep": 3, "passphrase": "long-pass-phrase-1", "clear_passphrase": False, "s3": {"enabled": False}}, own); ok("settings", s == 200, b)
s, b, _ = call("POST", "backups", {}, own); ok("make", s == 200, b)
f = call("GET", "backups", None, own)[1]["files"]; ok("listed and encrypted", f and f[0]["encrypted"], f)
s, full, _ = call("GET", "backups/" + f[0]["name"], None, own); ok("download", s == 200 and "10.200" not in json.dumps(full) and "fin" not in json.dumps(full)[:300], str(full)[:200])
s, b, _ = call("POST", "backups/preview", {"file": full, "passphrase": "bad-bad-bad-bad"}, own); ok("wrong passphrase", s == 400, b)
ok("path traversal refused", call("GET", "backups/..%2f..%2fetc%2fpasswd", None, own)[0] in (400, 404))
call("POST", "tunnels/1/settings", {"name": "renamed", "quota_action": "notify"}, own)
s, b, _ = call("POST", "backups/preview", {"name": f[0]["name"]}, own); ok("preview shows the change", s == 200 and b["tunnels"][0]["change"] == "edit", b)
s, b, _ = call("POST", "restore", {"file": full, "passphrase": "long-pass-phrase-1"}, own); ok("restore", s == 200, b)
time.sleep(3); ok("name is back", call("GET", "state", None, own)[1]["tunnels"][0]["name"] == "fin")
print("clean up")
for n in ("viewer1", "oper1", "adm1"): ok("delete " + n, call("DELETE", "users/" + n, None, own)[0] == 200)
ok("deleted user is out", call("GET", "state", None, c["viewer1"])[0] == 401)
for x in call("GET", "tokens", None, own)[1]["tokens"]:
    if x["name"] in ("mon", "op"): call("DELETE", "tokens/" + x["id"], None, own)
for i in ids.values(): call("DELETE", "alerts/channels/" + i, None, own)
call("POST", "backups/config", {"auto": True, "hour": 3, "keep": 7, "passphrase": "", "clear_passphrase": True, "s3": {"enabled": False}}, own)
a = call("GET", "audit", None, own)[1]["audit"]; ok("audit has entries and no secrets", len(a) > 15 and P1 not in json.dumps(a) and sec not in json.dumps(a), len(a))
print("FAILED: " + ", ".join(bad) if bad else "all passed"); sys.exit(bool(bad))
