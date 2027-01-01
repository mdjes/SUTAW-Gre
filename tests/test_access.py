"""Unit tests for accounts, roles, alerts, backups and the API helpers; no root and no network."""
import base64
import copy
import os
import ssl
import time
import types
import unittest

from test_helper import h

PW = "Corner-lamp-42"


class Passwords(unittest.TestCase):
    def test_scrypt_and_the_old_format(self):
        s = h.hash_password(PW)
        self.assertNotIn(PW, s)
        self.assertNotEqual(s, h.hash_password(PW))
        self.assertTrue(h.verify_password(PW, s))
        self.assertFalse(h.verify_password(PW + "x", s))
        self.assertFalse(h.verify_password(PW, "garbage"))
        self.assertFalse(h.verify_password(PW, ""))

    def test_strength(self):
        for bad in ("short1!", "1111111111", "aaaaabbbbb"):
            with self.assertRaises(ValueError):
                h.check_strength(bad)
        h.check_strength(PW)

    def test_totp_rfc6238(self):
        secret = base64.b32encode(b"12345678901234567890").decode()
        for t, code in ((59, "287082"), (1111111109, "081804"), (1234567890, "005924"), (20000000000, "353130")):
            self.assertEqual(h.totp(secret, t // 30), code)


class Accounts(unittest.TestCase):
    def setUp(self):
        self.a = h.Access("admin", h.hash_password(PW))
        for u in self.a.users():
            if u["role"] != "owner":
                self.a.delete_user(u["name"])

    def test_users_and_sessions(self):
        a = self.a
        a.add_user("sara", "operator", PW)
        self.assertTrue(a.check("sara", PW))
        self.assertFalse(a.check("sara", "nope"))
        for args in (("sara", "viewer", PW), ("x", "viewer", PW), ("root2", "owner", PW), ("admin", "viewer", PW)):
            with self.assertRaises(ValueError):
                a.add_user(*args)
        s = a.new_session("sara", "1.2.3.4", "x")
        self.assertEqual(a.session(s)["role"], "operator")
        self.assertIsNone(a.session(s + "x"))
        a.change_user("sara", role="viewer", pw="Another-pass-77")
        self.assertIsNone(a.session(s), "a changed account must log in again")
        with self.assertRaises(ValueError):
            a.delete_user("admin")

    def test_remember_me_survives_a_restart_but_not_a_new_password(self):
        a = self.a
        plain = a.new_session("admin", "1.2.3.4", "x")
        kept = a.new_session("admin", "1.2.3.4", "x", remember=True)
        with open(h.ACCESS, encoding="utf-8") as f:
            self.assertNotIn(kept, f.read(), "only a hash of the cookie is stored")
        later = h.Access("admin", a.owner_hash)
        self.assertIsNone(later.session(plain))
        self.assertEqual(later.session(kept)["role"], "owner")
        self.assertTrue(next(x for x in later.list_sessions("admin", False, kept) if x["current"])["remembered"])
        # Idle for a day: fine for a remembered device; too old or a reset password: not.
        later.sessions[h.digest(kept)]["seen"] -= 86400
        self.assertTrue(later.session(kept))
        later.sessions[h.digest(kept)]["created"] -= h.REMEMBER_DAYS * 86400
        self.assertIsNone(later.session(kept))
        self.assertIsNone(h.Access("admin", a.owner_hash).session(kept))
        kept = later.new_session("admin", "1.2.3.4", "x", remember=True)
        self.assertIsNone(h.Access("admin", h.hash_password(PW + "9")).session(kept))

    def test_logout_and_sign_out_everywhere_forget_remembered_devices(self):
        a = self.a
        one, two, three = (a.new_session("admin", "1.2.3.4", "x", remember=True) for _ in range(3))
        a.logout(one)
        a.end_sessions("admin", keep=two)
        b = h.Access("admin", a.owner_hash)
        self.assertIsNone(b.session(one))
        self.assertIsNone(b.session(three))
        self.assertTrue(b.session(two))
        for _ in range(h.REMEMBER_MOST + 3):
            b.new_session("admin", "1.2.3.4", "x", remember=True)
        self.assertEqual(len(b.data["remembered"]), h.REMEMBER_MOST)

    def test_tokens(self):
        t = self.a.add_token("admin", "mon", "viewer", 1)
        tok = t["token"] if isinstance(t, dict) else t
        self.assertEqual(self.a.token(tok)["role"], "viewer")
        self.assertIsNone(self.a.token(tok[:-1] + ("a" if tok[-1] != "a" else "b")))
        self.assertNotIn(tok, str(self.a.tokens()))
        self.a.delete_token(self.a.tokens()[-1]["id"])
        self.assertIsNone(self.a.token(tok))

    def test_every_change_needs_a_role(self):
        self.assertEqual(h.needed_role("POST", "/api/made-up"), "owner")
        self.assertEqual(h.needed_role("GET", "/api/backups/x.json"), "owner")
        self.assertEqual(h.needed_role("GET", "/api/state"), "viewer")
        self.assertEqual(h.needed_role("POST", "/api/tunnels/1/benchmark"), "operator")
        self.assertEqual(h.needed_role("DELETE", "/api/tunnels/1"), "admin")
        self.assertEqual(h.needed_role("POST", "/api/restore"), "owner")
        self.assertEqual(h.needed_role("POST", "/api/tunnels/1/settings/x"), "owner")
        self.assertTrue(h.allows("owner", "admin") and h.allows("viewer", "viewer"))
        self.assertFalse(h.allows("viewer", "operator") or h.allows("admin", "owner"))
        with self.assertRaises(ValueError):
            h.allows("bogus", "viewer")


class AlertRules(unittest.TestCase):
    def setUp(self):
        conf = {"telegram": {"enabled": False, "label": "lab"}}
        self.al = h.Alerts(types.SimpleNamespace(settings=types.SimpleNamespace(get=lambda: copy.deepcopy(conf))))
        self.conf, self.t = conf, {"id": 1, "name": "fin"}

    def kinds(self):
        return [a["kind"] for a in self.al.queue]

    def test_repeats_are_held_back(self):
        for _ in range(5):
            self.al.add("down", "x", t=self.t)
        self.assertEqual(self.kinds(), ["down"])
        self.al.add("down", "x", t={"id": 2, "name": "de"})
        self.assertEqual(self.kinds(), ["down", "down"])

    def test_up_only_after_down(self):
        self.al.add("up", "x", t=self.t)
        self.assertEqual(self.kinds(), [])
        self.al.add("down", "x", t=self.t)
        self.al.add("up", "x", t=self.t)
        self.assertEqual(self.kinds(), ["down", "up"])

    def test_quiet_hours_across_midnight(self):
        now = time.localtime().tm_hour
        q = lambda a, b: self.al.quiet_now({"quiet": True, "quiet_from": a % 24, "quiet_to": b % 24})  # noqa: E731
        self.assertTrue(q(now, now + 1) and q(now - 1, now + 20))
        self.assertFalse(q(now + 1, now + 2) or q(now + 1, now))

    def test_channels(self):
        c = h.clean_channel({"type": "webhook", "name": "a", "level": "info", "enabled": True, "config": {"url": "https://example.com/x", "secret": "hide-me"}})
        self.assertNotIn("hide-me", str(h.show_channel(c)))
        again = h.clean_channel({"type": "webhook", "name": "b", "level": "info", "enabled": True, "config": {"url": "https://example.com/x", "secret": ""}}, c)
        self.assertEqual(again["config"]["secret"], "hide-me")
        for bad in ({"type": "shell"}, {"type": "discord", "config": {"url": "https://example.com/"}}, {"type": "ntfy", "config": {"url": "file:///etc/passwd"}}):
            with self.assertRaises(ValueError):
                h.clean_channel(dict({"name": "a", "level": "info", "enabled": True, "config": {}}, **bad))
        for url in ("http://127.0.0.1:1/", "http://169.254.169.254/latest", "http://[::1]/"):
            with self.assertRaises(ValueError):
                h.post_out(url, b"", {})


class BackupFiles(unittest.TestCase):
    def test_sealed_backup(self):
        plain = {"app": "sutaw-gre", "key": "TOP-SECRET"}
        box = h.seal(plain, "a long passphrase")
        self.assertNotIn("TOP-SECRET", str(box))
        self.assertEqual(h.unseal(box, "a long passphrase"), plain)
        with self.assertRaises(ValueError):
            h.unseal(box, "another passphrase")
        k = max((k for k in box if isinstance(box[k], str)), key=lambda k: len(box[k]))
        v = box[k]
        with self.assertRaises(ValueError):
            h.unseal(dict(box, **{k: v[:10] + ("A" if v[10] != "A" else "B") + v[11:]}), "a long passphrase")

    def test_s3_signature_matches_the_aws_example(self):
        # "PUT Object" example of the Signature Version 4 documentation.
        head = h.s3_sign("PUT", "https://examplebucket.s3.amazonaws.com/test%24file.text", "us-east-1", "AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                         b"Welcome to Amazon S3.", time.strptime("20130524", "%Y%m%d"), {"date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"})
        self.assertTrue(head["authorization"].endswith("Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"))


class WebCert(unittest.TestCase):
    def hello(self, alpn=None, name=None):
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        if alpn:
            ctx.set_alpn_protocols(alpn)
        out = ssl.MemoryBIO()
        with self.assertRaises(ssl.SSLWantReadError):
            ctx.wrap_bio(ssl.MemoryBIO(), out, server_hostname=name).do_handshake()
        return out.read()

    def test_nodes_keep_the_pinned_certificate(self):
        self.assertIs(h.wants_trusted(self.hello()), False)
        self.assertIs(h.wants_trusted(self.hello(name="1.2.3.4")), False)
        self.assertIs(h.wants_trusted(self.hello(alpn=["h2", "http/1.1"])), True)
        self.assertIs(h.wants_trusted(self.hello(name="panel.example.com")), True)

    def test_odd_hellos(self):
        full = self.hello(alpn=["h2"])
        self.assertIsNone(h.wants_trusted(full[:200]))
        self.assertIsNone(h.wants_trusted(b""))
        self.assertIs(h.wants_trusted(b"GET / HTTP/1.1"), False)
        self.assertIs(h.wants_trusted(b"\x16\x03\x01\x00\x05hello"), False)

    def test_the_first_certificate_is_fetched_without_being_asked(self):
        web, asked, alerts = h.WebCert(), [], []
        web.remove()
        os.unlink(web.conf)
        outcome = [ValueError("مرجع گواهی به‌موقع جواب نداد")]

        def issue(name):
            asked.append(name)
            if outcome[0]:
                raise outcome[0]
            web.save(name=name, kind="acme", error=None, tries=0)
        web.issue = issue
        real, h.WebCert.automatic.__globals__["load_global"] = h.load_global, lambda: {"public_ip": "93.184.216.34", "role": "iran"}
        try:
            web.tick(lambda *a: alerts.append(a))
            web.tick(lambda *a: alerts.append(a))
            self.assertEqual((asked, len(alerts)), (["93.184.216.34"], 1), "one try at once, then it waits")
            self.assertTrue(web.state()["error"])
            web.save(tried=time.time() - 3601)
            outcome[0] = None
            web.tick(lambda *a: alerts.append(a))
            self.assertEqual((len(asked), web.state()["name"], web.state()["error"]), (2, "93.184.216.34", None))
            web.remove()
            web.tick(lambda *a: alerts.append(a))
            self.assertEqual(len(asked), 2, "a certificate removed on purpose stays removed")
        finally:
            h.WebCert.automatic.__globals__["load_global"] = real

    def test_relay_only_reaches_the_authority(self):
        for url in ("https://example.com/", "http://acme-v02.api.letsencrypt.org/x", "https://acme-v02.api.letsencrypt.org.evil.test/"):
            with self.assertRaises(ValueError):
                h.acme_http("GET", url)


class Api(unittest.TestCase):
    def test_page(self):
        rows = [{"id": i, "name": "n%d" % i, "type": "gre" if i % 2 else "vxlan"} for i in range(1, 8)]
        p = h.page(rows, {"limit": "2", "offset": "1", "sort": "-id"}, ("id", "name"))
        self.assertEqual(([x["id"] for x in p["items"]], p["total"]), ([6, 5], 7))
        for bad in ({"limit": "x"}, {"limit": "-1"}, {"sort": "secret"}):
            with self.assertRaises(ValueError):
                h.page(rows, bad, ("id", "name"))

    def test_docs_cover_real_routes(self):
        doc = h.openapi("/base/")
        self.assertTrue(doc["openapi"].startswith("3.") and len(doc["paths"]) > 10)


class Measured(unittest.TestCase):
    def test_single_type_runs_are_merged(self):
        s = h.Store(":memory:")
        row = {"ok": True, "rtt": 1, "jitter": 0, "loss": 0, "down": 1e6, "up": 1e6, "setup": 1, "cpu": 1, "error": None}
        s.add_bench(77, [dict(row, type="gre"), dict(row, type="vxlan")])
        s.add_bench(77, [dict(row, type="gre", rtt=9)])
        got = {r["type"]: r["rtt"] for r in s.measured(77)}
        self.assertEqual(got, {"gre": 9, "vxlan": 1})


if __name__ == "__main__":
    unittest.main()
