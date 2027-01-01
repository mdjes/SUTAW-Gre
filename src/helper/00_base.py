#!/usr/bin/env python3
# SUTAW-Gre helper: live tunnel test, web panel with monitoring, node agent, invite redemption.
# Built from src/helper and src/web by tools/build.py.
HELPER_VERSION = "__VERSION__"

import base64
import email.message
import email.utils
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import signal
import smtplib
import socket
import sqlite3
import ssl
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG = os.environ.get("SUTAW_CONFIG", "/etc/sutaw-gre.conf")
CONF_DIR = os.environ.get("SUTAW_CONF_DIR", "/etc/sutaw-gre")
TUN_DIR = os.path.join(CONF_DIR, "tunnels")
PANEL_CONF = os.path.join(CONF_DIR, "panel.conf")
SETTINGS = os.path.join(CONF_DIR, "settings.json")
INVITES = os.path.join(CONF_DIR, "invites.json")
STATE = os.environ.get("SUTAW_STATE", "/var/lib/sutaw-gre")
CLI = os.environ.get("SUTAW_CLI", "/usr/local/sbin/sutaw-gre.sh")
UPDATE_URL = "https://raw.githubusercontent.com/mdjes/SUTAW-Gre/main/sutaw-gre.sh"
C_INPUT = "SUTAWG_IN"
AGENT_PORT = 7420
MOTHER_NET = "10.201"
TUN_PREFIX = "sgre"
PROBE_PREFIX = "sgpr"
TG_API = os.environ.get("SUTAW_TG_API", "https://api.telegram.org")
# The delegated domain of a DNS tunnel (the shell checks the same pattern).
DOMAIN_RE = re.compile(r"([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}")

TTY = sys.stdout.isatty()
def _c(code):
    return code if TTY else ""
BOLD, RED, GREEN, YELLOW, CYAN, DIM, RESET = (_c("\033[1m"), _c("\033[31m"), _c("\033[32m"),
                                              _c("\033[33m"), _c("\033[36m"), _c("\033[2m"), _c("\033[0m"))


# ------------------------------------------------------------------ config helpers
def parse_kv(path):
    out = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if not line.strip() or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                    v = v[1:-1]
                out[k] = v
    except OSError:
        pass
    return out


def load_global():
    g = parse_kv(CONFIG)
    role = g.get("ROLE", "")
    pub = g.get("PUBLIC_IP") or (g.get("IRAN_IP") if role == "iran" else g.get("FOREIGN_IP")) or ""
    return {"role": role, "public_ip": pub, "ssh_port": g.get("SSH_PORT", "22"),
            "exclude_tcp": g.get("EXCLUDE_TCP", ""), "exclude_udp": g.get("EXCLUDE_UDP", "")}


def load_tunnels():
    res = []
    if not os.path.isdir(TUN_DIR):
        return res
    for name in os.listdir(TUN_DIR):
        m = re.fullmatch(r"([1-9][0-9]{0,2})\.conf", name)
        if not m:
            continue
        t = parse_kv(os.path.join(TUN_DIR, name))
        tid = int(m.group(1))
        res.append({"id": tid, "name": t.get("NAME", ""), "peer": t.get("PEER_IP", ""),
                    "local_tun": t.get("LOCAL_TUN", ""), "peer_tun": t.get("PEER_TUN", ""),
                    "ports": t.get("PORTS", "all") or "all", "enabled": t.get("ENABLED", "yes") != "no",
                    "created": int(t.get("CREATED", "0") or 0), "iface": f"{TUN_PREFIX}{tid}",
                    "agent_token": t.get("AGENT_TOKEN", ""), "ctrl": t.get("CTRL", ""),
                    "type": t.get("TYPE", "") or "gre", "udp_port": t.get("PORT", ""), "dial": t.get("DIAL", "") or "iran", "domain": t.get("DOMAIN", ""), "mtu": t.get("MTU", "") or "auto"})
    res.sort(key=lambda x: x["id"])
    return res


def get_tunnel(tid):
    for t in load_tunnels():
        if t["id"] == tid:
            return t
    return None


def panel_port():
    p = parse_kv(PANEL_CONF).get("PORT", "")
    return p if p.isdigit() else ""


def valid_ip(s):
    try:
        a = ipaddress.IPv4Address(s)
    except ValueError:
        return False
    return not (a.is_unspecified or a.is_multicast or a.is_loopback or a.is_link_local)


def b64e(s):
    return base64.urlsafe_b64encode(s.encode()).decode().rstrip("=")


def b64d(s):
    s = s.strip()
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4)).decode()


def iface_addrs():
    out = subprocess.run(["ip", "-o", "-4", "addr", "show"], capture_output=True, text=True).stdout
    res = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 4:
            res[parts[3].split("/")[0]] = parts[1].split("@")[0]
    return res


def read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def ping_stats(target, count=10, interval=0.2, iface=None, timeout=1):
    cmd = ["ping", "-4", "-n", "-q", "-c", str(count), "-i", str(interval), "-W", str(timeout)]
    if iface:
        cmd += ["-I", iface]
    cmd.append(target)
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=count * (interval + timeout) + 5).stdout
    except subprocess.TimeoutExpired:
        out = ""
    loss = re.search(r"([0-9.]+)% packet loss", out)
    rtt = re.search(r"= ([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)", out)
    return {"loss": float(loss.group(1)) if loss else 100.0,
            "min": float(rtt.group(1)) if rtt else None, "avg": float(rtt.group(2)) if rtt else None,
            "max": float(rtt.group(3)) if rtt else None, "jitter": float(rtt.group(4)) if rtt else None}


def iface_counters(iface):
    base = f"/sys/class/net/{iface}/statistics/"
    return {k: read_int(base + k) for k in ("rx_bytes", "tx_bytes", "rx_packets", "tx_packets")}


def listening_ports():
    """Ports with a service reachable from outside (loopback-only listeners are left out)."""
    out = {"tcp": set(), "udp": set()}
    for proto in ("tcp", "udp"):
        for fam in ("", "6"):
            try:
                with open(f"/proc/net/{proto}{fam}") as f:
                    rows = f.read().splitlines()[1:]
            except OSError:
                continue
            for row in rows:
                p = row.split()
                addr, port = p[1].split(":")
                if p[3] != ("0A" if proto == "tcp" else "07"):
                    continue
                if (not fam and addr.endswith("7F")) or addr == "00000000000000000000000001000000":
                    continue
                out[proto].add(int(port, 16))
    return {k: sorted(v) for k, v in out.items()}


def port_targets(ports):
    """[(iran_port, foreign_port)] of a port spec; a range is represented by its first port."""
    res = []
    for s in ([] if ports == "all" else ports.split()):
        m = re.fullmatch(r"(\d+)(?:([-:])(\d+))?", s)
        if m:
            a = int(m.group(1))
            res.append((a, int(m.group(3)) if m.group(2) == ":" else a))
    return res


def write_json(path, obj):
    tmp = f"{path}.{os.getpid()}.{threading.get_ident()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, path)


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default
