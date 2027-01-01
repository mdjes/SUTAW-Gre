#!/usr/bin/env python3
"""Small panel API client for the lab: api.py <GET|POST|DELETE> <path> [json]; `api.py brief` prints a short state."""
import json, os, re, ssl, sys, urllib.request
conf = dict(re.findall(r"^(\w+)='(.*)'$", open("/etc/sutaw-gre/panel.conf").read(), re.M))
pw = os.environ.get("PANEL_PASS") or open("/var/lib/sutaw-gre/panel-first-password").read().strip()
ctx = ssl._create_unverified_context()
base = f"https://127.0.0.1:{conf['PORT']}/{conf['BASE']}/api/"
def call(m, p, b=None, cookie=""):
    r = urllib.request.Request(base + p, method=m, data=json.dumps(b).encode() if b is not None else None, headers={"X-SUTAW": "1", "Cookie": cookie})
    try: return urllib.request.urlopen(r, context=ctx, timeout=60)
    except urllib.error.HTTPError as e: return e
try: cookie = open("/run/lab-cookie").read()
except OSError: cookie = ""
if call("GET", "state", cookie=cookie).status == 401:
    cookie = call("POST", "login", {"user": conf["USER"], "password": pw}).headers["Set-Cookie"].split(";")[0]
    open("/run/lab-cookie", "w").write(cookie)
if sys.argv[1] == "brief":
    for t in json.load(call("GET", "state", cookie=cookie))["tunnels"]:
        print(t["id"], t["name"], t["type"], t["status"], "link" if t["link"]["up"] else "no-link", t["link"]["version"], "rtt", t["rtt"], "|", (t["diag"] or {}).get("code"), "|", (t["op"] or {}).get("text"), "|", t["services"])
else:
    print(json.dumps(json.load(call(sys.argv[1], sys.argv[2], json.loads(sys.argv[3]) if len(sys.argv) > 3 else None, cookie)), ensure_ascii=False))
