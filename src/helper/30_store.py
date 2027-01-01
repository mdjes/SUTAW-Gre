# ------------------------------------------------------------------ history database
class Store:
    """Traffic, latency and event history of the master panel."""

    def __init__(self, path=None):
        os.makedirs(STATE, exist_ok=True)
        path = path or os.path.join(STATE, "panel.db")
        self.lock = threading.RLock()
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        if path != ":memory:":
            os.chmod(path, 0o600)
        self.db.executescript("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS minute(tid INT, t INT, n INT, ok INT, rtt REAL, rx INT, tx INT, PRIMARY KEY(tid, t)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS hour(tid INT, t INT, rx INT, tx INT, PRIMARY KEY(tid, t)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS counters(tid INT PRIMARY KEY, rx INT, tx INT, created INT);
            CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY, t INT, end INT, tid INT, name TEXT, kind TEXT, level TEXT,
                                              title TEXT, detail TEXT);
            CREATE TABLE IF NOT EXISTS incidents(eid INTEGER PRIMARY KEY, data TEXT);
            CREATE TABLE IF NOT EXISTS benches(id INTEGER PRIMARY KEY, t INT, tid INT, data TEXT);
            CREATE TABLE IF NOT EXISTS audit(id INTEGER PRIMARY KEY, t INT, user TEXT, ip TEXT, action TEXT, status INT);
            CREATE TABLE IF NOT EXISTS tests(id INTEGER PRIMARY KEY, t INT, tid INT, verdict TEXT, data TEXT);
        """)

    def q(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchall()

    def run(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).lastrowid

    def add_minute(self, tid, minute, n, ok, rtt, rx, tx):
        self.run("INSERT INTO minute VALUES(?,?,?,?,?,?,?) ON CONFLICT(tid,t) DO UPDATE SET n=n+excluded.n, ok=ok+excluded.ok, "
                 "rtt=COALESCE(excluded.rtt,rtt), rx=rx+excluded.rx, tx=tx+excluded.tx", tid, minute, n, ok, rtt, rx, tx)
        self.run("INSERT INTO hour VALUES(?,?,?,?) ON CONFLICT(tid,t) DO UPDATE SET rx=rx+excluded.rx, tx=tx+excluded.tx",
                 tid, minute - minute % 3600, rx, tx)

    def prune(self, now):
        self.run("DELETE FROM minute WHERE t<?", now - 8 * 86400)
        self.run("DELETE FROM hour WHERE t<?", now - 400 * 86400)
        self.run("DELETE FROM events WHERE id NOT IN (SELECT id FROM events ORDER BY id DESC LIMIT 2000)")
        self.run("DELETE FROM incidents WHERE eid NOT IN (SELECT id FROM events)")
        self.run("DELETE FROM audit WHERE id NOT IN (SELECT id FROM audit ORDER BY id DESC LIMIT 5000)")
        self.run("DELETE FROM tests WHERE id NOT IN (SELECT id FROM tests ORDER BY id DESC LIMIT 200)")

    def forget(self, tid):
        for table in ("minute", "hour", "counters", "tests", "benches"):
            self.run(f"DELETE FROM {table} WHERE tid=?", tid)
        self.run("UPDATE events SET tid=NULL, end=COALESCE(end, ?) WHERE tid=?", int(time.time()), tid)

    def event(self, t, kind, level, title, detail="", open_=False):
        now = int(time.time())
        return self.run("INSERT INTO events(t,end,tid,name,kind,level,title,detail) VALUES(?,?,?,?,?,?,?,?)", now,
                        None if open_ else now, t["id"] if t else None, (t["name"] or f"#{t['id']}") if t else "", kind, level, title, detail)

    def events(self, limit=200, tid=None):
        rows = self.q("SELECT id,t,end,tid,name,kind,level,title,detail FROM events WHERE (? IS NULL OR tid=?) ORDER BY id DESC LIMIT ?",
                      tid, tid, limit)
        return [dict(zip(("id", "t", "end", "tid", "name", "kind", "level", "title", "detail"), r)) for r in rows]

    # --- incidents: what is known about one outage, kept next to its event. A separate table, so an older version ignores it.
    INCIDENT = ("SELECT e.id,e.t,e.end,e.tid,e.name,e.kind,e.level,e.title,e.detail,i.data FROM events e LEFT JOIN incidents i ON i.eid=e.id "
                "WHERE (e.kind IN ('down','loss') OR (e.kind='service' AND e.level='warn'))")

    @staticmethod
    def incident_row(row):
        r = dict(zip(("id", "t", "end", "tid", "name", "kind", "level", "title", "detail"), row))
        r.update(json.loads(row[9]) if row[9] else {})
        return r

    def note_incident(self, eid, action=None, **known):
        """Add what was found out, or one thing that was done, to the incident of an event."""
        with self.lock:
            row = self.db.execute("SELECT data FROM incidents WHERE eid=?", (eid,)).fetchone()
            data = json.loads(row[0]) if row else {}
            data.update(known)
            if action:
                done = data.setdefault("actions", [])
                if done and done[-1]["text"] == action:   # a repair is retried every two minutes: counted, not listed again
                    done[-1].update(last=int(time.time()), n=done[-1].get("n", 1) + 1)
                else:
                    done.append({"t": int(time.time()), "text": action})
                    del done[1:-39]                        # the first step and the latest ones
            self.db.execute("INSERT OR REPLACE INTO incidents(eid,data) VALUES(?,?)", (eid, json.dumps(data, ensure_ascii=False)))

    def incidents(self, limit=200):
        return [self.incident_row(r) for r in self.q(self.INCIDENT + " ORDER BY e.t DESC, e.id DESC LIMIT ?", limit)]

    def incident(self, eid):
        rows = self.q(self.INCIDENT + " AND e.id=?", eid)
        return self.incident_row(rows[0]) if rows else None

    def around(self, tid, start, end):
        """The recorded minutes from before an incident to after it, in at most about 90 steps. None when nothing is kept."""
        now = int(time.time())
        first, last = start - 20 * 60, min((end or now) + 10 * 60, now)
        step = 60 * max(1, -(-(last - first) // (90 * 60)))
        first -= first % step
        got = {b: v for b, *v in self.q("SELECT (t-?)/?, SUM(n), SUM(ok), AVG(rtt), SUM(rx), SUM(tx) FROM minute WHERE tid=? AND t>=? AND t<=? GROUP BY 1",
                                        first, step, tid, first, last)}
        if not got:
            return None
        points = []
        for i in range((last - first) // step + 1):
            n, ok, rtt, rx, tx = got.get(i) or (None, None, None, None, None)
            points.append({"t": first + i * step, "up": 100.0 * ok / n if n else None, "rtt": rtt, "rx": rx, "tx": tx})
        return {"step": step, "points": points}

    def add_audit(self, user, ip, action, status):
        self.run("INSERT INTO audit(t,user,ip,action,status) VALUES(?,?,?,?,?)", int(time.time()), user, ip, action, status)

    def audit(self, limit=200):
        return [dict(zip(("id", "t", "user", "ip", "action", "status"), r)) for r in self.q("SELECT id,t,user,ip,action,status FROM audit ORDER BY id DESC LIMIT ?", limit)]

    def uptime(self, tid, since):
        n, ok = self.q("SELECT SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=?", tid, int(since))[0]
        return 100.0 * ok / n if n else None

    def strip(self, tid, now, hours=24, buckets=48):
        """Availability per half hour, oldest first; None where the panel was not recording."""
        size = hours * 3600 // buckets
        start = now - now % size - (buckets - 1) * size
        got = {b: 100.0 * ok / n for b, n, ok in self.q(
            "SELECT (t-?)/?, SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=? GROUP BY 1", start, size, tid, start) if n}
        return [{"t": start + i * size, "up": got.get(i)} for i in range(buckets)]

    def usage(self, tid, since):
        rx, tx = self.q("SELECT COALESCE(SUM(rx),0), COALESCE(SUM(tx),0) FROM hour WHERE tid=? AND t>=?", tid, int(since))[0]
        return {"rx": rx, "tx": tx}

    def history(self, tid, rng):
        # Buckets follow the server's local midnight so "a day" means the same as on the server clock.
        now = int(time.time())
        hours, size = {"24h": (24, 3600), "7d": (168, 21600), "30d": (720, 86400)}[rng]
        off = time.localtime(now).tm_gmtoff if size > 3600 else 0
        last = (now + off) - (now + off) % size - off
        start = last - hours * 3600 + size
        sel = "SELECT (t-?)/?, SUM(rx), SUM(tx) FROM hour WHERE t>=? AND (? IS NULL OR tid=?) GROUP BY 1"
        got = {b: (rx, tx) for b, rx, tx in self.q(sel, start, size, start, tid, tid)}
        traffic = [{"t": start + i * size, "rx": got.get(i, (0, 0))[0], "tx": got.get(i, (0, 0))[1]} for i in range(hours * 3600 // size)]
        lat = []
        if tid is not None:
            span, step = (86400, 600) if rng == "24h" else (7 * 86400, 3600)
            s0 = now - now % step - span + step
            rows = {b: (rtt, n, ok) for b, rtt, n, ok in self.q(
                "SELECT (t-?)/?, AVG(rtt), SUM(n), SUM(ok) FROM minute WHERE tid=? AND t>=? GROUP BY 1", s0, step, tid, s0)}
            for i in range(span // step):
                r = rows.get(i)
                lat.append({"t": s0 + i * step, "rtt": r[0] if r else None, "loss": 100.0 * (r[1] - r[2]) / r[1] if r and r[1] else None})
        return {"traffic": traffic, "latency": lat, "bucket": size}

    def add_test(self, tid, result):
        self.run("INSERT INTO tests(t,tid,verdict,data) VALUES(?,?,?,?)", int(time.time()), tid, result.get("verdict"),
                 json.dumps(result.get("metrics") or {}))

    def add_bench(self, tid, results):
        self.run("INSERT INTO benches(t,tid,data) VALUES(?,?,?)", int(time.time()), tid, json.dumps(results))
        self.run("DELETE FROM benches WHERE tid=? AND id NOT IN (SELECT id FROM benches WHERE tid=? ORDER BY id DESC LIMIT 60)", tid, tid)

    def benches(self, tid):
        return [{"t": t, "results": json.loads(d)} for t, d in self.q("SELECT t,data FROM benches WHERE tid=? ORDER BY id DESC LIMIT 60", tid)]

    def measured(self, tid, days=14):
        """The newest result of every tunnel type, each with its time; types may have been tested one by one."""
        out = {}
        for run in self.benches(tid):
            if run["t"] > time.time() - days * 86400:
                for r in run["results"]:
                    out.setdefault(r["type"], dict(r, t=run["t"]))
        return list(out.values())

    def usual_rtt(self, tid, now):
        """Median latency of the last day, used to notice when it rises."""
        v = [r for (r,) in self.q("SELECT rtt FROM minute WHERE tid=? AND t>=? AND rtt IS NOT NULL", tid, now - 86400)]
        return statistics.median(v) if len(v) >= 30 else None

    def tests(self, tid):
        return [{"t": t, "verdict": v, "metrics": json.loads(d)} for t, v, d in
                self.q("SELECT t,verdict,data FROM tests WHERE tid=? ORDER BY id DESC LIMIT 12", tid)]
