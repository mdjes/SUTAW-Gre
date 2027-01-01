# ------------------------------------------------------------------ network tools (no shell, checked arguments only)
HOSTNAME_RE = re.compile(r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*")
NETTOOLS = ("ping", "tcp", "dns", "trace", "mtu")
nettool_lock = threading.Lock()


def tool_host(value):
    """An IP address or a host name. Never something a program could read as an option."""
    value = str(value or "").strip()
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        if len(value) <= 253 and HOSTNAME_RE.fullmatch(value) and not value.replace(".", "").isdigit():
            return value
    raise ValueError("یک آی‌پی یا نام دامنه‌ی درست وارد کنید")


def ping_once(host, extra, wait=1):
    try:
        p = subprocess.run(["ping", "-n", "-c", "1", "-W", str(wait), *extra, host], capture_output=True, text=True, timeout=wait + 3,
                           env=dict(os.environ, LC_ALL="C"))
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 1, ""


def tool_ping(host, port):
    try:
        p = subprocess.run(["ping", "-n", "-c", "10", "-i", "0.25", "-W", "2", host], capture_output=True, text=True, timeout=20, env=dict(os.environ, LC_ALL="C"))
    except subprocess.TimeoutExpired:
        return False, ["پاسخی نرسید."], "در دسترس نیست"
    lines = [x for x in (p.stdout + p.stderr).splitlines() if x.strip()]
    m = re.search(r"(\d+)% packet loss", p.stdout)
    rtt = re.search(r"= [\d.]+/([\d.]+)/[\d.]+/([\d.]+) ms", p.stdout)
    loss = int(m.group(1)) if m else 100
    summary = f"{loss}٪ از بسته‌ها گم شد" + (f"، میانگین {rtt.group(1)} ms، نوسان {rtt.group(2)} ms" if rtt else "")
    return loss < 100, lines, summary


def tool_tcp(host, port):
    lines, times = [], []
    for i in range(1, 4):
        start = time.monotonic()
        try:
            socket.create_connection((host, port), timeout=4).close()
            times.append((time.monotonic() - start) * 1000)
            lines.append(f"{i}: connected in {times[-1]:.0f} ms")
        except OSError as e:
            lines.append(f"{i}: {e.strerror or type(e).__name__}")
    if times:
        return True, lines, f"پورت {port} باز است، {len(times)} از ۳ اتصال برقرار شد، میانگین {sum(times) / len(times):.0f} ms"
    return False, lines, f"به پورت {port} وصل نشد"


def tool_dns(host, port):
    start = time.monotonic()
    try:
        found = sorted({a[4][0] for a in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)})
    except OSError as e:
        return False, [str(e)], "نام پیدا نشد"
    return True, found, f"{len(found)} آدرس در {(time.monotonic() - start) * 1000:.0f} ms"


def tool_trace(host, port):
    """ICMP echo with a growing TTL. Routers that do not answer show as *."""
    lines, silent, end = [], 0, time.monotonic() + 22
    for ttl in range(1, 25):
        start = time.monotonic()
        code, out = ping_once(host, ["-t", str(ttl)])
        ms = (time.monotonic() - start) * 1000
        hop = re.search(r"From ([0-9a-fA-F.:]+?):? icmp_seq=\d+ Time", out) or re.search(r"bytes from ([0-9a-fA-F.:]+?):? icmp_seq", out)
        lines.append(f"{ttl:>2}  {hop.group(1)}  ~{ms:.0f} ms" if hop else f"{ttl:>2}  *")
        if code == 0:
            return True, lines, f"مقصد بعد از {ttl} گام جواب داد"
        silent = 0 if hop else silent + 1
        if silent >= 6 or time.monotonic() > end:
            break
    return False, lines, "مسیر تا مقصد کامل نشد (بعضی مسیریاب‌ها ICMP را جواب نمی‌دهند)"


def tool_mtu(host, port):
    """The largest packet that arrives whole, found by halving between two sizes."""
    v6 = ":" in host
    extra = 48 if v6 else 28
    fits = lambda size: ping_once(host, ["-M", "do", "-s", str(size - extra)], wait=2)[0] == 0
    low, high, lines = 576 if not v6 else 1280, 1500, []
    if not fits(low):
        return False, [f"{low}: no reply"], "حتی بسته‌ی کوچک جواب نداد؛ اول Ping را امتحان کنید"
    while low < high:
        mid = (low + high + 1) // 2
        ok = fits(mid)
        lines.append(f"{mid}: {'OK' if ok else 'no reply'}")
        low, high = (mid, high) if ok else (low, mid - 1)
    return True, lines, f"بزرگ‌ترین بسته‌ای که سالم می‌رسد: {low} بایت"


def run_nettool(tool, host, port=0):
    if tool not in NETTOOLS:
        raise ValueError("ابزار ناشناخته است")
    host = tool_host(host)
    if tool == "tcp" and not (isinstance(port, int) and 1 <= port <= 65535):
        raise ValueError("شماره‌ی پورت درست نیست")
    if not nettool_lock.acquire(blocking=False):
        raise ValueError("ابزار دیگری در حال اجراست؛ چند ثانیه بعد دوباره بزنید")
    try:
        passed, lines, summary = {"ping": tool_ping, "tcp": tool_tcp, "dns": tool_dns, "trace": tool_trace, "mtu": tool_mtu}[tool](host, port)
    finally:
        nettool_lock.release()
    return {"passed": passed, "lines": lines[-40:], "summary": summary}
