"""Unit tests for the Python helper; they need no root and no network. Run: python3 -m unittest discover tests"""
import importlib.util
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
TMP = tempfile.mkdtemp()
os.environ.update(SUTAW_STATE=TMP + "/state", SUTAW_CONF_DIR=TMP + "/conf", SUTAW_CONFIG=TMP + "/main.conf")
for k in ("SUTAW_LAB", "SUTAW_ACME", "SUTAW_ACME_CA"):    # settings of the lab
    os.environ.pop(k, None)
sys.path.insert(0, str(ROOT / "tools"))
import build  # noqa: E402

path = pathlib.Path(TMP) / "helper_under_test.py"
path.write_text(build.helper(), encoding="utf-8")
spec = importlib.util.spec_from_file_location("helper_under_test", path)
h = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h)

TUNNEL = {"id": 1, "name": "fin", "peer": "45.0.2.2", "local_tun": "10.200.7.1", "peer_tun": "10.200.7.2", "ports": "3090 2080:443", "enabled": True,
          "iface": "sgre1", "agent_token": "a" * 64, "ctrl": "", "type": "gre", "udp_port": "", "mtu": "auto", "created": 0}


class FakePanel:
    def __init__(self):
        self.calls, self.tests = [], {}

    def cli(self, *args):
        self.calls.append(args)
        return 0, "", ""


class Build(unittest.TestCase):
    def test_single_file_is_up_to_date(self):
        self.assertEqual((ROOT / "sutaw-gre.sh").read_text(encoding="utf-8"), build.build())

    def test_v41_updater_accepts_the_file(self):
        # v4.1 servers check the download with this pattern and then run `emit-helper`.
        out = subprocess.run(["bash", str(ROOT / "sutaw-gre.sh"), "emit-helper"], capture_output=True, text=True, check=True).stdout
        version = subprocess.run(["bash", str(ROOT / "sutaw-gre.sh"), "version"], capture_output=True, text=True, check=True).stdout.strip()
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        self.assertIn(f'HELPER_VERSION = "{version}"', out)


class Basics(unittest.TestCase):
    def test_udp_port_matches_shell(self):
        for net, port in (("10.200.7", 21007), ("10.201.7", 21263)):
            self.assertEqual(h.udp_port(dict(TUNNEL, local_tun=net + ".1")), port)
            conf = pathlib.Path(TMP) / "conf/tunnels"
            conf.mkdir(parents=True, exist_ok=True)
            (conf / "7.conf").write_text(f"ID='7'\nNAME='x'\nPEER_IP='45.0.2.2'\nLOCAL_TUN='{net}.1'\nPEER_TUN='{net}.2'\nPORTS='all'\nENABLED='yes'\n")
            r = subprocess.run(["bash", "-c", f"source {ROOT}/sutaw-gre.sh; TUN_DIR={conf}; load_tunnel 7; echo $T_UDP $T_TYPE"],
                               env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True)
            self.assertEqual(r.stdout.split(), [str(port), "gre"], r.stderr)
            (conf / "7.conf").unlink()

    def test_panel_join_code_is_readable_by_the_shell(self):
        raw = "|".join(["k", "45.0.1.2", "45.0.2.2", "10.200.7.1", "10.200.7.2", "3090 2080:443", "auto", "vxlan", "-", "a" * 64, "5000", "b" * 64])
        r = subprocess.run(["bash", "-c", f'source {ROOT}/sutaw-gre.sh; decode_code "$1" && echo "$J_TYPE $J_TTYPE [$J_UDP] $J_PPORT $J_PORTS"', "_", "SGJ-" + h.b64e(raw)],
                           env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "j vxlan [] 5000 3090 2080:443", r.stderr)

    def test_wireguard_keys_of_both_ends_match(self):
        script = f"source {ROOT}/sutaw-gre.sh; T_AGENT_TOKEN={'a' * 64}; wg_pub \"$(wg_priv iran)\"; echo; wg_pub \"$(wg_priv foreign)\""
        a, b = subprocess.run(["bash", "-c", script], env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual((len(a), len(b)), (44, 44))
        self.assertNotEqual(a, b)

    def test_port_targets(self):
        self.assertEqual(h.port_targets("3090 2080:443 5000-5010"), [(3090, 3090), (2080, 443), (5000, 5000)])
        self.assertEqual(h.port_targets("all"), [])

    def test_clean_report_drops_unexpected_data(self):
        r = h.clean_report({"type": "evil", "hostname": "x" * 500, "counters": {"rx_packets": "1"}, "listen": {"tcp": [1, "a"]}, "extra": 1,
                            "test": {"steps": [{"name": 1, "status": "<b>"}], "result": {"verdict": "ok", "metrics": {"a": "b", "c": 2}}}})
        self.assertIsNone(r["type"])
        self.assertEqual(len(r["hostname"]), 80)
        self.assertIsNone(r["counters"]["rx_packets"])
        self.assertEqual(r["listen"]["tcp"], [1])
        self.assertEqual(r["test"]["result"]["metrics"], {"c": 2})
        self.assertNotIn("extra", r)


class StoreTests(unittest.TestCase):
    def test_uptime_usage_and_strip(self):
        s, now = h.Store(":memory:"), int(time.time())
        m = now - now % 60
        s.add_minute(1, m - 60, 20, 20, 50.0, 1000, 100)
        s.add_minute(1, m, 20, 10, 60.0, 1000, 100)
        self.assertEqual(s.uptime(1, now - 3600), 75.0)
        self.assertEqual(s.usage(1, now - 7200), {"rx": 2000, "tx": 200})
        self.assertEqual(len(s.strip(1, now)), 48)
        for rng, n in (("24h", 24), ("7d", 28), ("30d", 30)):
            hist = s.history(1, rng)["traffic"]
            self.assertEqual(len(hist), n)
            self.assertEqual(sum(x["rx"] for x in hist), 2000)
            self.assertTrue(hist[-1]["t"] <= now < hist[-1]["t"] + {"24h": 3600, "7d": 21600, "30d": 86400}[rng])


class LinksTests(unittest.TestCase):
    def test_call_round_trip_and_replay(self):
        links, out = h.Links(), {}
        links.poll(1, {"hold": 0}, "n0", dict)
        th = threading.Thread(target=lambda: out.update(links.call(1, "status", timeout=5)))
        th.start()
        cmd = links.poll(1, {"hold": 5}, "n1", dict)["cmds"][0]
        links.poll(1, {"hold": 0, "results": [{"id": cmd["id"], "ok": True, "x": 7}]}, "n2", dict)
        th.join(5)
        self.assertEqual(out["x"], 7)
        with self.assertRaises(ValueError):
            links.poll(1, {"hold": 0}, "n2", dict)


class DiagnoseTests(unittest.TestCase):
    """The receive counters of both ends decide which direction is blocked."""

    def diagnose(self, reports, local, peer_ping=10.0, here="iran", t=TUNNEL, fresh=True):
        mon = h.Monitor(FakePanel())
        mon.links.fresh = lambda tid: fresh
        mon.links.next_report = lambda tid, timeout=10: reports.pop(0) if reports else None
        seq = list(local)
        saved = h.iface_counters, h.ping_stats, h.load_global
        clock = [time.time()]
        h.iface_counters = lambda i: {"rx_packets": seq.pop(0), "rx_bytes": 0, "tx_bytes": 0, "tx_packets": 0}
        h.ping_stats = lambda host, **kw: {"avg": peer_ping if host == t["peer"] else None, "loss": 0, "jitter": 0}
        h.load_global = lambda: {"role": here, "public_ip": "45.0.1.2"}

        class Clock:
            time = staticmethod(lambda: clock[0])
            sleep = staticmethod(lambda s: clock.__setitem__(0, clock[0] + 5))
        real, h.time = h.time, Clock
        try:
            return mon.diagnose(t)["code"]
        finally:
            h.time = real
            h.iface_counters, h.ping_stats, h.load_global = saved

    @staticmethod
    def rep(rx, **kw):
        return dict({"iface": True, "type": "gre", "counters": {"rx_packets": rx}}, **kw)

    def test_directions(self):
        self.assertEqual(self.diagnose([self.rep(5), self.rep(5)], [9, 9, 9]), "forward_blocked")
        self.assertEqual(self.diagnose([self.rep(5), self.rep(50)], [9, 9, 9]), "return_blocked")
        self.assertEqual(self.diagnose([self.rep(5), self.rep(50)], [9, 9, 40]), "icmp_only")

    def test_other_causes(self):
        self.assertEqual(self.diagnose([], [None]), "local_down")
        self.assertEqual(self.diagnose([self.rep(5, iface=False)], [1]), "node_iface_down")
        self.assertEqual(self.diagnose([self.rep(5, type="vxlan")], [1]), "type_mismatch")
        self.assertEqual(self.diagnose([], [1], fresh=False), "peer_silent")
        self.assertEqual(self.diagnose([], [1], fresh=False, peer_ping=None), "no_internet")

    def test_another_live_tunnel_proves_that_this_server_is_online(self):
        saved, h.load_tunnels = h.load_tunnels, lambda: [TUNNEL, dict(TUNNEL, id=2)]
        init = h.Monitor.__init__

        def with_second_tunnel(mon, panel):
            init(mon, panel)
            mon.st(2)["up"] = True
        h.Monitor.__init__ = with_second_tunnel
        try:
            self.assertEqual(self.diagnose([], [1], fresh=False, peer_ping=None), "peer_unreachable")
        finally:
            h.load_tunnels, h.Monitor.__init__ = saved, init


class ProtocolTests(unittest.TestCase):
    def test_registry_is_complete(self):
        self.assertEqual(len(h.TYPES), 25)
        self.assertEqual(sum(p["group"] == "emergency" for p in h.PROTOCOLS.values()), 10)
        for p in h.PROTOCOLS.values():
            for key in ("id", "name", "kind", "net", "overhead", "enc", "group", "level", "fit", "limit"):
                self.assertIn(key, p, p["id"])
        self.assertTrue({"gre", "ipip", "vxlan", "wireguard"} <= set(h.TYPES), "types of v5 must stay")

    def test_shell_and_panel_share_the_list(self):
        r = subprocess.run(["bash", "-c", f'source {ROOT}/sutaw-gre.sh; echo $TYPES; echo "${{P_OVERHEAD[vxlan]}} ${{P_DIAL[openvpn-tcp]}}"'],
                           env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True, check=True).stdout.splitlines()
        self.assertEqual(r[0].split(), list(h.TYPES))
        self.assertEqual(r[1].split()[0], str(h.PROTOCOLS["vxlan"]["overhead"]))

    def shell(self, script):
        return subprocess.run(["bash", "-c", f"source {ROOT}/sutaw-gre.sh\n{script}"], env=dict(os.environ, SUTAW_LIB="1"),
                              capture_output=True, text=True, timeout=60)

    def test_wireguard_keys_never_touch_a_file(self):
        # Ubuntu 26.04 confines wg with AppArmor: a key file outside /etc/wireguard gives "fopen: Permission denied".
        r = self.shell("ROLE=iran T_AGENT_TOKEN=$(printf 'ab%.0s' {1..32})\n"
                       "mktemp() { echo no-temp-files >&2; return 1; }\n"
                       "ip() { :; }; wg() { echo \"$*\"; cat; }\n"
                       "T_IF=sgre1 T_PEER_IP=203.0.113.9 T_UDP=21001; up_wireguard")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(r.stdout.startswith("setconf sgre1 /proc/self/fd/0\n"), r.stdout)
        for line in ("[Interface]", "ListenPort=21001", "[Peer]", "Endpoint=203.0.113.9:21001", "AllowedIPs=0.0.0.0/0"):
            self.assertIn(line + "\n", r.stdout)
        self.assertEqual(len(re.findall(r"^(?:PrivateKey|PublicKey|PresharedKey)=\S{44}$", r.stdout, re.M)), 3)

    def test_probe_failure_says_why(self):
        stubs = ("root() { :; }; load_config() { :; }; lock_runtime() { :; }; load_tunnel() { T_TYPE=gre T_IF=sgre1 T_AGENT_TOKEN=abc; }\n"
                 "load_probe() { T_TYPE=$2 T_IF=sgpr1; }; type_supported() { :; }; probe_clean() { :; }\n"
                 "d=$(mktemp -d); TUN_DIR=$d STATE=$d; touch $d/1.conf $d/active\n")
        r = self.shell(stubs + "preflight_global() { :; }; tunnel_preflight() { :; }\n"
                       "make_tunnel() { echo 'fopen: Permission denied' >&2; return 1; }\nprobe_up 1 wireguard")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(h.last_error(r.stderr), "Could not create a WireGuard test tunnel: fopen: Permission denied")
        # A command that fails silently still leaves a reason behind.
        r = self.shell(stubs + "preflight_global() { x=$(false); }\nprobe_up 1 gre")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("probe-up stopped at line", h.last_error(r.stderr))

    def test_dns_domain_is_validated(self):
        good, bad = ["", "t.example.com", "a-b.example.ir"], ["example", "-a.com", "a b.com", "x.com;reboot", "$(id).com", "a." * 60 + "com"]
        r = self.shell("".join(f"valid_domain {shlex.quote(d)} && echo 1 || echo 0\n" for d in good + bad))
        self.assertEqual(r.stdout.split(), ["1"] * len(good) + ["0"] * len(bad))
        for d in good[1:]:
            self.assertTrue(h.DOMAIN_RE.fullmatch(d), d)
        for d in bad[:-1]:
            self.assertFalse(h.DOMAIN_RE.fullmatch(d), d)

    def test_ranking_follows_the_policy(self):
        def res(t, speed, rtt, loss=0, ok=True):
            return {"type": t, "ok": ok, "down": speed, "up": speed, "rtt": rtt, "jitter": 0, "loss": loss}
        rs = [res("gre", 900e6, 90, 8), res("wireguard", 300e6, 60), res("vxlan", 0, 0, ok=False)]
        self.assertEqual([r["type"] for r in h.rank(rs, "speed")], ["gre", "wireguard"])
        self.assertEqual(h.rank(rs, "latency")[0]["type"], "wireguard")
        self.assertEqual(h.rank(rs, "stability")[0]["type"], "wireguard")
        self.assertEqual([r["type"] for r in h.rank(rs, "secure")], ["wireguard"])
        self.assertIsNone(rs[2]["score"])


class EngineTests(unittest.TestCase):
    def monitor(self, **cfg):
        mon = h.Monitor(FakePanel())
        mon.ready_types = lambda tid: list(h.TYPES)
        base = mon.settings.tunnel(1)
        mon.settings.tunnel = lambda tid: dict(base, **cfg)
        mon.services = lambda t: []
        mon.server_info = {}
        return mon

    def test_backups(self):
        auto = self.monitor().candidates(TUNNEL)
        self.assertNotIn("gre", auto)
        self.assertNotEqual(h.PROTOCOLS[auto[0]]["net"], "gre", "the first backup must not use the blocked kind of packet")
        self.assertEqual(self.monitor(order=["wg-wss", "gre", "vxlan"]).candidates(TUNNEL), ["wg-wss", "vxlan"])
        self.assertTrue(all(h.PROTOCOLS[x]["enc"] for x in self.monitor(policy="secure").candidates(TUNNEL)))

    def test_health_score(self):
        mon = self.monitor()
        self.assertIsNone(mon.health(TUNNEL)["score"])
        s = mon.st(1)
        s["up"] = True
        s["rtt"].extend([50.0] * 40)
        self.assertEqual(mon.health(TUNNEL), {"score": 100, "parts": []})
        s["rtt"].extend([None] * 10)
        r = mon.health(TUNNEL)
        self.assertEqual((r["score"], r["parts"][0]["key"]), (40, "loss"))
        s["up"] = False
        self.assertEqual(mon.health(TUNNEL)["score"], 0)


if __name__ == "__main__":
    unittest.main()
