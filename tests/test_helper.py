"""Unit tests for the Python helper; they need no root and no network. Run: python3 -m unittest discover tests"""
import glob
import importlib.util
import os
import pathlib
import re
import shlex
import socket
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

TUNNEL = {"id": 1, "via": "", "name": "fin", "peer": "45.0.2.2", "local_tun": "10.200.7.1", "peer_tun": "10.200.7.2", "ports": "3090 2080:443", "enabled": True,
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

    def test_rules_are_collected_into_one_restore_file(self):
        script = (f"source {ROOT}/sutaw-gre.sh; iptables() {{ return 1; }}; iptables-restore() {{ cat; }}; batch_start;"
                  " ipt -N SUTAWG_IN; ipt -N SUTAWG_IN; ipt -A SUTAWG_IN -j DROP; ipt -t nat -A SUTAWG_NPR -j RETURN;"
                  " batch_load filter $'-I INPUT 1 -j SUTAWG_IN\\n'; batch_end")
        out = subprocess.run(["bash", "-c", script], env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.splitlines(), ["*filter", ":SUTAWG_IN - [0:0]", "-A SUTAWG_IN -j DROP", "-I INPUT 1 -j SUTAWG_IN", "COMMIT"])

    def test_only_link_settings_rebuild_a_tunnel(self):
        script = (f"source {ROOT}/sutaw-gre.sh; T_TYPE=gre T_PEER_IP=45.0.2.2 T_REMOTE=45.0.2.2 T_LOCAL_TUN=10.200.1.1 T_PEER_TUN=10.200.1.2"
                  " T_PORT= T_MTU=auto T_DIAL= T_DOMAIN= T_TUNE= T_AGENT_TOKEN=x T_TARGET=tun; sig() { T_PORTS=$1; link_signature; };"
                  " sig 80; sig 81; T_MTU=1300; sig 80; T_TYPE=bh-tcp T_MTU=auto; sig 80; sig 81")
        a, b, mtu, c, d = subprocess.run(["bash", "-c", script], env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(a, b)       # a port change is a firewall change only
        self.assertNotEqual(a, mtu)
        self.assertNotEqual(c, d)    # a forwarding type listens on the ports itself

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


class CliLines(unittest.TestCase):
    def test_installs_never_hold_up_a_tunnel_change(self):
        p = h.Panel.__new__(h.Panel)
        p.cli_lock, p.install_lock = threading.Lock(), threading.Lock()
        with p.install_lock:
            self.assertFalse(p.cli_line("tunnel-set").locked())
            self.assertIs(p.cli_line("type-install"), p.install_lock)
        with p.cli_lock:
            self.assertFalse(p.cli_line("cores-json").locked())
            self.assertFalse(p.cli_line("core-install").locked())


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

    def diagnose(self, reports, local, peer_ping=10.0, here="iran", t=TUNNEL, fresh=True, full=False):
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
            found = mon.diagnose(t)
            return found if full else found["code"]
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

    def test_evidence_and_certainty(self):
        d = self.diagnose([self.rep(5), self.rep(5)], [9, 9, 9], full=True)
        self.assertEqual(d["sure"], "likely")
        self.assertTrue(any("0 بسته" in f for f in d["facts"]), d["facts"])
        self.assertEqual(self.diagnose([], [None], full=True)["sure"], "yes")
        self.assertEqual(self.diagnose([], [1], fresh=False, full=True)["sure"], "unknown")
        # A node that stops answering half way leaves the cause open instead of guessing.
        d = self.diagnose([self.rep(5)], [9, 9, 9], full=True)
        self.assertEqual((d["code"], d["sure"]), ("unknown", "unknown"))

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


class HealingTests(unittest.TestCase):
    def setUp(self):
        self.saved = h.load_global, h.get_tunnel
        h.load_global = lambda: {"role": "iran", "public_ip": "45.0.1.2"}
        h.get_tunnel = lambda tid: TUNNEL
        self.panel = FakePanel()
        self.mon = mon = h.Monitor(self.panel)
        mon.store = h.Store(":memory:")   # the default file is shared with the other tests
        mon.links.fresh = lambda tid: True
        self.asked = []
        mon.node_call = lambda t, cmd, *a, **kw: self.asked.append(cmd)
        mon.alerts.add = lambda kind, *a, **kw: self.asked.append("alert " + kind)
        self.state = mon.st(1)
        self.state.update(up=False, since=time.time() - 100, busy="diag")

    def tearDown(self):
        h.load_global, h.get_tunnel = self.saved

    def test_the_same_tunnel_is_rebuilt_once_before_the_type_changes(self):
        self.mon.answers = lambda t, wait: True
        self.assertTrue(self.mon.recover_same(TUNNEL, self.state))
        self.assertEqual(self.asked, ["repair"])
        self.assertEqual(self.panel.calls, [("tunnel-set", "1", "--mtu", "auto")])
        self.assertFalse(self.mon.recover_same(TUNNEL, self.state))   # once per outage
        self.assertEqual(len(self.panel.calls), 1)

    def test_the_ladder_rebuilds_first_and_only_then_changes_the_type(self):
        done = []
        self.mon.diagnose = lambda t: {"code": "forward_blocked", "title": "x", "hint": "y", "sure": "likely", "facts": []}
        self.mon.failover = lambda t: done.append("failover")
        self.mon.answers = lambda t, wait: done.append("rebuild") or False
        self.mon.handle_down(TUNNEL)
        self.assertEqual(done, ["rebuild", "failover"])
        self.state.update(busy="diag", rebuilt=False)
        del done[:]
        self.mon.answers = lambda t, wait: done.append("rebuild") or True
        self.mon.handle_down(TUNNEL)
        self.assertEqual(done, ["rebuild"])

    def test_rebuilds_are_limited(self):
        self.mon.answers = lambda t, wait: False
        for _ in range(10):
            self.state["rebuilt"] = False
            self.mon.recover_same(TUNNEL, self.state)
        self.assertEqual(len(self.panel.calls), h.REBUILD_LIMIT)

    def test_type_changes_stop_at_the_limit_and_say_so_once(self):
        self.assertFalse(self.mon.limit_reached(TUNNEL))
        self.state["switches"].extend([time.time()] * 4)
        self.assertTrue(self.mon.limit_reached(TUNNEL))
        self.assertTrue(self.mon.limit_reached(TUNNEL))
        self.assertEqual(self.asked, ["alert heal"])
        self.assertGreater(self.state["next_failover"], time.time() + 3500)
        self.mon.reset_healing(1)
        self.assertFalse(self.mon.limit_reached(TUNNEL))
        self.state["switches"].extend([time.time() - h.SWITCH_WINDOW - 1] * 4)   # older than the window
        self.assertFalse(self.mon.limit_reached(TUNNEL))

    def test_large_packets_that_do_not_pass_are_one_incident(self):
        saved = h.read_int, h.ping_stats, h.subprocess.run
        code = [1]
        h.read_int = lambda path: 1400
        h.ping_stats = lambda host, **kw: {"avg": 10.0}
        h.subprocess.run = lambda cmd, **kw: subprocess.CompletedProcess(cmd, code[0])
        self.state.update(up=True, busy=None)
        try:
            self.mon.check_mtu(TUNNEL)
            self.mon.check_mtu(TUNNEL)
            self.assertEqual([x["code"] for x in self.mon.store.incidents()], ["mtu_blackhole"])
            self.assertEqual(self.mon.health(TUNNEL)["parts"][0]["key"], "mtu")
            code[0] = 0
            self.mon.check_mtu(TUNNEL)
            self.assertFalse(self.state["mtu_bad"])
        finally:
            h.read_int, h.ping_stats, h.subprocess.run = saved

    def test_a_tunnel_that_keeps_breaking_is_rebuilt_ever_less_often(self):
        script = (f"source {ROOT}/sutaw-gre.sh; STATE=$(mktemp -d); retry_later 1; retry_clear 1; test -f $STATE/retry-1 && echo kept;"
                  " printf '%s 60\\n' $(( $(date +%s) - 61 )) > $STATE/retry-1; retry_clear 1; test -f $STATE/retry-1 || echo cleared")
        out = subprocess.run(["bash", "-c", script], env=dict(os.environ, SUTAW_LIB="1"), capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(out, ["kept", "cleared"])

class IncidentTests(unittest.TestCase):
    def test_evidence_actions_and_the_minutes_around(self):
        s, now = h.Store(":memory:"), int(time.time())
        start = now - 3600
        for i in range(-30, 20):
            down = 0 <= i < 5
            s.add_minute(1, start - start % 60 + i * 60, 20, 0 if down else 20, None if down else 80.0, 0 if down else 500, 0 if down else 50)
        eid = s.event(TUNNEL, "down", "bad", "cut", open_=True)
        s.run("UPDATE events SET t=?, end=? WHERE id=?", start, start + 300, eid)
        s.event(TUNNEL, "switch", "info", "not an incident")
        for text in ("rebuild", "rebuild", "switched"):
            s.note_incident(eid, action=text)
        s.note_incident(eid, code="return_blocked", sure="likely", facts=["a"], type="gre")
        x = s.incident(eid)
        self.assertEqual([(a["text"], a.get("n", 1)) for a in x["actions"]], [("rebuild", 2), ("switched", 1)])
        self.assertEqual((x["code"], x["sure"], x["facts"], x["type"]), ("return_blocked", "likely", ["a"], "gre"))
        self.assertEqual([i["id"] for i in s.incidents()], [eid])
        around = s.around(1, x["t"], x["end"])
        self.assertLessEqual(len(around["points"]), 92)
        self.assertIn(0.0, [p["up"] for p in around["points"]])
        self.assertIn(100.0, [p["up"] for p in around["points"]])
        self.assertIsNone(s.around(2, x["t"], x["end"]))
        for i in range(60):
            s.note_incident(eid, action=f"step {i}")
        steps = s.incident(eid)["actions"]
        self.assertEqual((len(steps), steps[0]["text"], steps[-1]["text"]), (40, "rebuild", "step 59"))

    def test_a_silent_port_is_one_incident_until_it_listens_again(self):
        panel = FakePanel()
        mon = h.Monitor(panel)
        listening = [True]
        mon.services = lambda t: [{"iran": 2080, "foreign": 443, "up": listening[0]}]
        saved = h.load_global
        h.load_global = lambda: {"role": "iran", "public_ip": "45.0.1.2"}
        try:
            mon.check_services(TUNNEL)
            listening[0] = False
            for _ in range(5):
                mon.check_services(TUNNEL)
            found = mon.store.incidents()
            self.assertEqual([(x["kind"], x["end"], x["port"], x["sure"]) for x in found], [("service", None, 443, "yes")])
            listening[0] = True
            mon.check_services(TUNNEL)
            self.assertIsNotNone(mon.store.incident(found[0]["id"])["end"])
            self.assertTrue(mon.store.incident(found[0]["id"])["recovery"])
        finally:
            h.load_global = saved


class ProtocolTests(unittest.TestCase):
    def test_no_shell_function_is_defined_twice(self):
        # The parts are joined into one script, so a second definition silently replaces the first.
        names = []
        for path in glob.glob(os.path.join(ROOT, "src", "cli", "*.sh")):
            with open(path, encoding="utf-8") as f:
                names += re.findall(r"(?m)^([A-Za-z_]\w*)\(\)", f.read())
        self.assertEqual(sorted({n for n in names if names.count(n) > 1}), [])

    def test_registry_is_complete(self):
        self.assertEqual(len(h.TYPES), 43)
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

    def test_counting_rules_are_removed_with_their_tunnel(self):
        # iptables -S prints a rule without a target with its comment at the end of the line.
        r = self.shell("ROLE=foreign C_INPUT=IN C_MSS_OUT=OUT\n"
                       "ipt() { if [[ $3 == -S ]]; then printf '%s\\n' \"-A $4 -p tcp -m comment --comment acct-sgpr1\" "
                       "\"-A $4 -p tcp -m comment --comment outer-sgpr1 -j ACCEPT\" \"-A $4 -p tcp -m comment --comment acct-sgpr10\"; else echo \"$*\"; fi; }\n"
                       "drop_outer_rules sgpr1")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.count("acct-sgpr1\n"), 2, r.stdout)
        self.assertEqual(r.stdout.count("outer-sgpr1 -j ACCEPT"), 1, r.stdout)
        self.assertNotIn("sgpr10", r.stdout)

    def test_wireguard_keys_never_touch_a_file(self):
        # Ubuntu 26.04 confines wg with AppArmor: a key file outside /etc/wireguard gives "fopen: Permission denied".
        r = self.shell("ROLE=iran T_AGENT_TOKEN=$(printf 'ab%.0s' {1..32})\n"
                       "mktemp() { echo no-temp-files >&2; return 1; }\n"
                       "ip() { :; }; wg() { echo \"$*\"; cat; }\n"
                       "T_IF=sgre1 T_PEER_IP=203.0.113.9 T_REMOTE=203.0.113.9 T_UDP=21001; up_wireguard")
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


class BackhaulTests(unittest.TestCase):
    ENV = ("ROLE=iran PUBLIC_IP=203.0.113.1 T_PEER_IP=203.0.113.2 T_REMOTE=203.0.113.2 T_UDP=21001 T_BHP=27001 T_BHE=28001 T_IF=sgre1 T_PROBE='' "
           "T_PORTS='3090 2080:443 3000-3002' T_AGENT_TOKEN=$(printf 'ab%.0s' {1..32})\n")

    def shell(self, script):
        return subprocess.run(["bash", "-c", f"source {ROOT}/sutaw-gre.sh\n{self.ENV}{script}"], env=dict(os.environ, SUTAW_LIB="1"),
                              capture_output=True, text=True, timeout=60)

    def test_ports_are_listed_one_by_one(self):
        self.assertEqual(self.shell("bh_ports").stdout.split("\n")[:-1], ["3090 3090", "2080 443", "3000 3000", "3001 3001", "3002 3002"])
        self.assertNotEqual(self.shell("T_PORTS=all; bh_ports").returncode, 0)
        self.assertNotEqual(self.shell("T_PORTS='1000-2000'; bh_ports >/dev/null").returncode, 0)

    def test_tune_is_checked(self):
        for good in ("", "profile=speed", "profile=speed,pool=32,mux_ver=2"):
            self.assertEqual(self.shell(f"valid_tune '{good}'").returncode, 0, good)
        for bad in ("pool=0", "pool=999", "profile=fast", "x=1", "pool=1;id", "pool=$(id)", "streambuf=8000000,recvbuf=262144"):
            self.assertNotEqual(self.shell(f"valid_tune '{bad}'").returncode, 0, bad)
        self.assertEqual(self.shell("bh_value pool profile=speed; bh_value pool profile=speed,pool=5; bh_value pool ''").stdout.split(), ["16", "5", "8"])

    def test_config_only_holds_what_the_transport_reads(self):
        tcp = self.shell("T_TYPE=bh-tcp T_TUNE=''; bh_config secret /c").stdout
        self.assertIn("accept_udp = true", tcp)
        self.assertNotIn("mux_", tcp)
        mux = self.shell("T_TYPE=bh-wssmux T_TUNE='profile=light'; bh_config secret /c").stdout
        for line in ('transport = "wssmux"', "mux_con = 4", 'tls_cert = "/c/leaf.crt"', "skip_optz = true", "web_port = 0",
                     '"203.0.113.1:2080=127.0.0.1:443"', '"127.0.0.1:27001=127.0.0.1:28001"'):
            self.assertIn(line, mux)
        udp = self.shell("T_TYPE=bh-udp T_TUNE='nodelay=1'; bh_config secret /c").stdout
        self.assertNotIn("nodelay", udp)
        client = self.shell("ROLE=foreign T_TYPE=bh-tcpmux T_TUNE=''; bh_config secret /c").stdout
        self.assertIn('remote_addr = "203.0.113.2:21001"', client)
        self.assertNotIn("ports =", client)

    def test_backpack_config(self):
        for ttype in ("bp-stealth", "bp-wssmux", "bp-kcp", "bp-quic"):
            self.assertTrue(h.is_forward(ttype))
            for side in ("iran", "foreign"):
                conf = self.shell(f"ROLE={side} T_TYPE={ttype}; bp_config secret /c").stdout
                # Both ends must prove the token, and the engine must not retune the server or open a page.
                for line in ('peer_auth = "required"', "skip_optz = true", "web_port = 0", "sniffer = false"):
                    self.assertIn(line, conf, (ttype, side))
        iran = self.shell("T_TYPE=bp-wssmux; bp_config secret /c").stdout
        for line in ('transport = "wssmux"', 'port_protocol = "both"', 'tls_cert = "/c/leaf.crt"', "mux_version = 2",
                     '"203.0.113.1:2080=127.0.0.1:443"', '"127.0.0.1:27001=127.0.0.1:28001"'):
            self.assertIn(line, iran)
        foreign = self.shell("ROLE=foreign T_TYPE=bp-stealth; bp_config secret /c").stdout
        self.assertIn('remote_addr = "203.0.113.2:21001"', foreign)
        self.assertNotIn("ports =", foreign)
        self.assertEqual(self.shell("bh_protos bp-kcp; bh_protos bh-wss").stdout.split("\n")[:2], ["tcp udp", "tcp"])

    def test_backpack_engine_is_asked_for_its_connection(self):
        with tempfile.TemporaryDirectory() as folder:
            server = socket.socket(socket.AF_UNIX)
            server.bind(os.path.join(folder, "sgre1.sock"))
            server.listen()

            def serve():
                for connected in ("true", "false"):
                    conn, _ = server.accept()
                    with conn:
                        conn.recv(100)
                        conn.sendall(('{"ok":true,"body":{"connected":%s}}\n' % connected).encode())

            threading.Thread(target=serve, daemon=True).start()
            self.assertTrue(h.engine_connected("sgre1", folder))
            self.assertFalse(h.engine_connected("sgre1", folder))
            self.assertFalse(h.engine_connected("other", folder))
            server.close()

    def test_round_trips_through_a_forwarder(self):
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", 0))
        port = udp.getsockname()[1]
        server = h.ProbeServer("127.0.0.1", port, idle=None)

        def echo():
            try:
                while True:
                    data, who = udp.recvfrom(99)
                    udp.sendto(data, who)
            except OSError:
                pass
        threading.Thread(target=echo, daemon=True).start()
        try:
            for proto in ("tcp", "udp"):
                r = h.echo_stats(("iran", port, proto), 3, 0.01, 1)
                self.assertEqual(r["loss"], 0, proto)
                self.assertIsNotNone(r["avg"])
            self.assertEqual(h.echo_stats(("foreign", port, "tcp"), 3, 0.01, 1)["loss"], 100)
            self.assertGreater(h.probe_speed("127.0.0.1", "V", 1, port) or 1, 0)
        finally:
            server.close()
            udp.close()


if __name__ == "__main__":
    unittest.main()
