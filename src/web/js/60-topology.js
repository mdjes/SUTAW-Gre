// ---------------- topology
const TOPO_COLOR = { online: "var(--bar-ok)", degraded: "var(--bar-warn)", "no-reply": "var(--bar-bad)", down: "var(--bar-bad)", disabled: "var(--line2)", checking: "var(--line2)", switching: "var(--accent)" };
// This server in the middle, the others around it; positions the user dragged are kept.
function topoLayout(ts, mini) {
  const saved = mini ? {} : JSON.parse(pref("topo") || "{}"), pos = { 0: saved[0] || { x: 0, y: 0 } }, n = ts.length;
  ts.forEach((t, i) => {
    const ringNo = Math.floor(i / 8), k = Math.min(8, n - ringNo * 8), a = n === 1 ? Math.PI : Math.PI + (i % 8) * 2 * Math.PI / k + ringNo * 0.4, R = 1 + ringNo * 0.75;
    pos[t.id] = saved[t.id] || { x: Math.cos(a) * (mini && n < 3 ? 250 : 300) * R, y: Math.sin(a) * (mini ? 130 : 190) * R };
  });
  return pos;
}
function topoSvg(s, mini) {
  const ts = s.tunnels, pos = topoLayout(ts, mini), all = Object.values(pos), pad = mini ? 90 : 130;
  const x0 = Math.min(...all.map((p) => p.x)) - pad, x1 = Math.max(...all.map((p) => p.x)) + pad, y0 = Math.min(...all.map((p) => p.y)) - 70, y1 = Math.max(...all.map((p) => p.y)) + 70;
  // Few servers: keep the boxes at a normal size instead of filling the page.
  const wide = Math.max(x1 - x0, mini ? 0 : innerWidth > 860 ? 900 : 520), left = (x0 + x1 - wide) / 2;
  const root = svg("svg", { class: "topo", viewBox: [left, y0, wide, Math.max(y1 - y0, 220)].join(" "), role: "img", "aria-label": "نقشه‌ی سرورها و تانل‌ها" }), edges = svg("g", {}), nodes = svg("g", {});
  const place = () => {
    edges.replaceChildren(...ts.map((t) => {
      const a = pos[0], b = pos[t.id], st = look(t), mx = (a.x + b.x) / 2, my = (a.y + b.y) / 2, label = P(t.type).name, w = Math.max(label.length * 7.2, 70) + 18, backup = t.primary !== t.type;
      const g = svg("g", { class: "edge", tabindex: mini ? null : 0, role: mini ? null : "link", "aria-label": tname(t) + "، " + STATUS[st] }, svg("line", { x1: a.x, y1: a.y, x2: b.x, y2: b.y, class: "wide" }),
        svg("line", { x1: a.x, y1: a.y, x2: b.x, y2: b.y, stroke: TOPO_COLOR[st], "stroke-width": 2.5, "stroke-dasharray": isDown(t) ? "3 7" : t.status === "disabled" ? "2 6" : null }),
        svg("g", { transform: `translate(${mx} ${my})` }, svg("rect", { x: -w / 2, y: mini ? -12 : -21, width: w, height: mini ? 24 : 42, rx: 7, class: "tagbox" }), svg("text", { y: mini ? 4.5 : -4, "text-anchor": "middle", class: "strong" }, label),
          mini ? null : svg("text", { y: 13, "text-anchor": "middle" }, t.status === "online" ? ms(t.rtt) + (backup ? " · backup" : "") : "—")));
      if (!mini) { const go = () => { location.hash = "#/t/" + t.id; }; g.addEventListener("click", go); g.addEventListener("keydown", (e) => { if (e.key === "Enter") go(); });
        tip(g, () => [h("b", null, tname(t) + " · " + STATUS[st]), h("div", null, h("i.key.s1"), "دریافت ", ltr(rate(last(t.rx_hist)))), h("div", null, h("i.key.s2"), "ارسال ", ltr(rate(last(t.tx_hist)))), h("div", null, "سلامت ", ltr(t.health.score == null ? "—" : t.health.score + " / 100"))]); }
      return g;
    }));
  };
  const node = (id, title, sub, cls, href) => {
    const p = pos[id], g = svg("g", { class: "node " + cls, transform: `translate(${p.x} ${p.y})`, tabindex: mini ? null : 0 }, svg("rect", { x: -74, y: -27, width: 148, height: 54, rx: 9 }), svg("text", { y: -3, "text-anchor": "middle", class: "strong" }, title.length > 17 ? title.slice(0, 16) + "…" : title), svg("text", { y: 15, "text-anchor": "middle" }, sub));
    if (mini) return g;
    let moved = false;
    g.addEventListener("pointerdown", (e) => {
      e.stopPropagation(); g.setPointerCapture(e.pointerId); moved = false;
      const m = root.getScreenCTM(), sx = e.clientX, sy = e.clientY, ox = p.x, oy = p.y;
      const mv = (ev) => { if (Math.hypot(ev.clientX - sx, ev.clientY - sy) < 4 && !moved) return; moved = true; p.x = ox + (ev.clientX - sx) / m.a; p.y = oy + (ev.clientY - sy) / m.d; g.setAttribute("transform", `translate(${p.x} ${p.y})`); place(); };
      const up = () => { g.removeEventListener("pointermove", mv); if (moved) pref("topo", JSON.stringify(pos)); };
      g.addEventListener("pointermove", mv); g.addEventListener("pointerup", up, { once: true }); g.addEventListener("pointercancel", up, { once: true });
    });
    g.addEventListener("click", () => { if (!moved) location.hash = href; });
    g.addEventListener("keydown", (e) => { if (e.key === "Enter") location.hash = href; });
    return g;
  };
  place();
  nodes.append(node(0, s.server.hostname || "panel", s.server.public_ip, "master", "#/nodes"), ...ts.map((t) => node(t.id, tname(t), t.peer, look(t), "#/nodes")));
  root.append(edges, nodes);
  return root;
}
const Topology = {
  title: "توپولوژی",
  build(root) {
    this.view = null; this.wrap = h("div.topo-wrap");
    const zoom = (k) => this.zoom(k);
    add(root, [pageHead("توپولوژی شبکه", button("چیدمان خودکار", "", () => { pref("topo", "{}"); this.view = null; this.draw(); })), h("section.card.flush.topo-card", null, this.wrap, h("div.topo-tools", null, h("button.btn.icon", { type: "button", "aria-label": "بزرگ‌تر", onclick: () => zoom(0.8) }, "+"), h("button.btn.icon", { type: "button", "aria-label": "کوچک‌تر", onclick: () => zoom(1.25) }, "−"),
      h("button.btn.icon", { type: "button", "aria-label": "تمام‌صفحه", onclick: () => { const c = this.wrap.parentNode; if (document.fullscreenElement) document.exitFullscreen(); else if (c.requestFullscreen) c.requestFullscreen(); } }, icon("fit")))),
      h("div.legend.wrap", null, [["ok", "سالم"], ["warn", "دارای اختلال"], ["bad", "قطع"], ["none", "متوقف یا نامشخص"]].map(([c, l]) => h("span", null, h("i.key." + c), l)), h("span.hint", null, "روی هر خط یا سرور بزنید؛ سرورها را بکشید تا جابه‌جا شوند."))]);
    this.down = false;
    this.wrap.addEventListener("pointerdown", () => { this.down = true; }); addEventListener("pointerup", this.upH = () => { this.down = false; });
  },
  destroy() { removeEventListener("pointerup", this.upH); },
  zoom(k) { const v = this.view; v[0] += v[2] * (1 - k) / 2; v[1] += v[3] * (1 - k) / 2; v[2] *= k; v[3] *= k; this.svg.setAttribute("viewBox", v.join(" ")); },
  update(s) { if (!this.down) slot(this.wrap, [s.server.public_ip, s.tunnels.map((t) => [t.id, t.name, look(t), t.type, Math.round(t.rtt * 10), t.primary])], () => { this.make(s); return this.svg; }); },
  draw() { this.wrap._sig = null; this.update(S.state); },
  make(s) {
    const e = this.svg = topoSvg(s, false);
    if (this.view) e.setAttribute("viewBox", this.view.join(" ")); else this.view = e.getAttribute("viewBox").split(" ").map(Number);
    e.addEventListener("wheel", (ev) => { ev.preventDefault(); this.zoom(ev.deltaY > 0 ? 1.12 : 0.89); }, { passive: false });
    e.addEventListener("pointerdown", (ev) => {
      if (ev.target.closest(".edge")) return;
      e.setPointerCapture(ev.pointerId);
      const m = e.getScreenCTM(), sx = ev.clientX, sy = ev.clientY, ox = this.view[0], oy = this.view[1];
      const mv = (x) => { this.view[0] = ox - (x.clientX - sx) / m.a; this.view[1] = oy - (x.clientY - sy) / m.d; e.setAttribute("viewBox", this.view.join(" ")); };
      e.addEventListener("pointermove", mv); e.addEventListener("pointerup", () => e.removeEventListener("pointermove", mv), { once: true });
    });
  }
};

// ---------------- nodes
const meter = (v) => { const i = h("i"); i.style.width = Math.min(100, v || 0) + "%"; return h("div.meter" + (v >= 90 ? ".bad" : v >= 75 ? ".warn" : ""), null, i); };
function nodeCard(n) {
  const x = n.sys || {}, mem = x.mem_total ? 100 * x.mem_used / x.mem_total : null, ct = x.conntrack_max ? 100 * x.conntrack / x.conntrack_max : null;
  const bar = (l, v, text) => h("div.gauge", null, h("div", null, h("span", null, l), ltr(v == null ? "—" : text || Math.round(v) + "%")), meter(v));
  return h("article.card", null, h("div.card-head", null, h("div", null, h("h2", null, n.name), h("div.tun-sub", null, h("span.state." + (n.up ? "online" : n.silent ? "checking" : "no-reply"), null, n.up ? "متصل به پنل" : n.silent ? "بدون گزارش" : "قطع از پنل"), mono(n.ip))), h("span.badge", null, n.role)),
    n.sys ? [h("div.gauges", null, bar("پردازنده", x.cpu), bar("حافظه", mem), bar("دیسک", x.disk), bar("جدول اتصال‌ها", ct, x.conntrack == null ? "" : x.conntrack.toLocaleString("en-US") + " / " + x.conntrack_max.toLocaleString("en-US"))),
      h("dl.facts", null, [["نام میزبان", ltr(x.hostname || "—")], ["سیستم‌عامل", ltr(x.os || "—")], ["کرنل", ltr(x.kernel || "—")], ["هسته و معماری", ltr(x.cpus ? x.cpus + " × " + (x.arch || "") : "—")], ["روشن از", x.uptime ? dur(x.uptime) + " پیش" : "—"], ["نسخه", ltr(x.version || "—")]].map(([a, b]) => [h("dt", null, a), h("dd", null, b)]))]
      : h("p.hint", null, "وقتی این سرور به پنل وصل شود، منابع و نسخه‌اش اینجا می‌آید."), n.acts ? h("div.actions", null, n.acts) : null);
}
const Nodes = {
  title: "نودها",
  build(root) { this.grid = h("div.tgrid"); add(root, [pageHead("نودها", can("admin") && h("button.btn.primary", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), this.grid]); },
  update(s) {
    const sv = s.server, old = s.tunnels.filter((t) => t.link.up && newer(sv.version, t.link.version));
    slot(this.grid, [Math.round(sv.cpu), Math.round(sv.load * 10), s.tunnels.map((t) => [t.id, t.name, t.link.up, t.link.version, Math.round((t.link.sys || {}).cpu), (t.link.sys || {}).conntrack])], () => [
      nodeCard({ name: "این سرور", ip: sv.public_ip, up: true, sys: sv, role: isIran() ? "مستر · ایران" : "مستر · خارج" }),
      s.tunnels.map((t) => nodeCard({ name: tname(t), ip: t.peer, up: t.link.up, silent: !t.link.up && !isDown(t), sys: t.link.sys && t.link.sys.hostname ? t.link.sys : null, role: "نود · " + otherSide(), acts: [h("a.btn", { href: "#/t/" + t.id }, "تانل"),
        old.includes(t) && !t.node_of_other && can("admin") ? button("آپدیت به " + sv.version, "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/update", {}), "دستور آپدیت فرستاده شد")) : null, !t.link.up && t.join ? button("دستور اتصال", "", () => joinModal(t)) : null] }))]);
  }
};

// ---------------- every protocol in one list, tested one by one or all together
const Bench = {
  title: "تست پروتکل‌ها",
  build(root, id) {
    this.id = id || null; this.root = root; this.policy = null; this.data = null; this.shown = null; this.secs = pref("secs") || "3";
    this.form = h("section.card"); this.out = h("section.card.flush"); this.note = h("p.hint");
    add(root, [pageHead("تست پروتکل‌ها", button("CSV", "", () => this.export("csv")), button("JSON", "", () => this.export("json"))), this.form, this.out, this.note]);
  },
  destroy() { clearTimeout(this.timer); this.root = null; },
  async start(types) { await api("POST", "tunnels/" + this.id + "/benchmark", { types, secs: +this.secs }); await this.poll(); },
  update(s) {
    const ts = s.tunnels.filter((t) => !t.node_of_other);
    if (!this.id || !ts.some((t) => t.id === this.id)) this.id = ts.length ? ts[0].id : null;
    const t = this.t = ts.find((x) => x.id === this.id);
    if (!t) { slot(this.form, 0, () => h("div.empty", null, "اول یک سرور اضافه کنید.")); this.out.classList.add("hidden"); return; }
    if (this.shown !== t.id) { this.shown = t.id; this.data = null; this.poll(); }
    const job = this.data && this.data.job, running = !!job && job.state === "running", best = this.best();
    slot(this.form, [ts.map((x) => [x.id, x.name]), t.id, t.type, t.link.up, t.link.types, s.server.types, running, this.policy, best && best.type, job && job.error], () => {
      const sel = h("select", { onchange: () => { location.hash = "#/bench/" + sel.value; } }, ts.map((x) => h("option", { value: String(x.id) }, tname(x)))); sel.value = String(t.id);
      const secs = h("select", { onchange: () => { this.secs = secs.value; pref("secs", secs.value); } }, [[1, "۱ ثانیه"], [3, "۳ ثانیه"], [6, "۶ ثانیه"], [10, "۱۰ ثانیه"]].map(([v, l]) => h("option", { value: String(v) }, l))); secs.value = this.secs;
      const pol = h("select", { onchange: () => { this.policy = pol.value; this.poll(); } }, Object.entries(POLICY).map(([v, l]) => h("option", { value: v }, l))); pol.value = this.policy || "balanced";
      const list = Object.keys(S.proto).filter((k) => support(k, t.link)[0] !== "no"), all = button("تست همه (" + fa.format(list.length) + ")", "primary", (b) => act(b, () => this.start(list)));
      all.disabled = running || !t.link.up || !can("operator");
      return [h("p", null, "هر پروتکل جدا و به صورت یک تانل موقت بین همین دو سرور تست می‌شود و تانل اصلی قطع نمی‌شود. تست سرعت از پهنای باند استفاده می‌کند: حداکثر حدود ", ltr("64 MB"), " در هر جهت."),
        t.link.up ? null : h("div.notice.warn", null, h("div", null, h("h3", null, "سرور مقابل به پنل وصل نیست"), h("p", null, "برای تست، دستور اتصال را یک بار روی آن اجرا کنید.")), t.join ? h("div.actions", null, button("دستور اتصال", "", () => joinModal(t))) : null),
        job && job.error ? h("div.notice.warn", null, h("div", null, h("h3", null, trErr(job.error)))) : null,
        h("div.form-row.three", null, h("label.field", null, h("span", null, "تانل"), sel), h("label.field", null, h("span", null, "مدت تست سرعت در هر جهت"), secs), h("label.field", null, h("span", null, "رتبه‌بندی بر اساس"), pol)),
        best && !running ? h("div.notice.ok", null, h("div", null, h("h3", null, "پیشنهاد: ", ltr(P(best.type).name)), h("p", null, P(best.type).fit)), best.type !== t.type ? h("div.actions", null, h("a.btn", { href: "#/t/" + this.id + "/config" }, "رفتن به تغییر پروتکل")) : h("span", null, "همین حالا فعال است")) : null,
        h("div.actions", null, all, running ? button("توقف", "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/benchmark_stop", {}))) : null)];
    });
    this.draw();
  },
  best() { return this.data ? this.data.latest.reduce((a, r) => r.score != null && (!a || r.score > a.score) ? r : a, null) : null; },
  async poll() {
    clearTimeout(this.timer);
    const id = this.id;
    try { const d = await api("GET", "tunnels/" + id + "/benchmark" + (this.policy ? "?policy=" + this.policy : "")); if (!this.root || this.id !== id) return; this.data = d; this.policy = d.policy; } catch (e) { if (e.auth) return; }
    if (this.root && this.data && this.data.job && this.data.job.state === "running") this.timer = setTimeout(() => this.poll(), 1200);
    if (this.root && S.state) this.update(S.state);
  },
  draw() {
    const d = this.data, t = this.t, job = d && d.job && d.job.state === "running" ? d.job : null, res = Object.fromEntries((d ? d.latest : []).map((r) => [r.type, r]));
    const waiting = job ? job.types.slice(job.results.length).filter((k) => k !== job.now) : [], top = Math.max(1, ...Object.values(res).map((r) => Math.max(r.down || 0, r.up || 0)));
    slot(this.out, [t.id, t.type, t.link.up, t.link.types, t.link.installable, S.state.server.types, res, job && [job.now, job.stage], waiting], () => {
      const bar = (label, v, c) => { const i = h("i." + c); i.style.width = (v ? Math.max(1.5, 100 * v / top) : 0) + "%"; return h("div.sbar", null, h("small", null, label), i, ltr(v ? rate(v) : "—")); };
      const row = (k) => {
        const r = res[k], sup = support(k, t.link), now = job && job.now === k, wait = waiting.includes(k);
        const b = button(wait ? "در صف" : r ? "تست دوباره" : "تست", "", (x) => act(x, () => this.start([k]))); b.disabled = sup[0] === "no" || !t.link.up || wait || !can("operator"); b.setAttribute("aria-label", "تست " + P(k).name);
        return h("div.prow" + (sup[0] === "no" ? ".off" : ""), { "data-id": k }, r && r.ok ? ring(r.score) : ring(null), h("div.pname", null, protoTag(k), h("small", null, ltr(netLabel(P(k))), k === t.type ? h("span.tag-ok", null, "فعال") : null, P(k).level === "beta" ? h("span", null, "آزمایشی") : null, sup[0] !== "ok" ? h("span", null, sup[1]) : null)),
          now ? h("div.pres", null, h("span.mark.run.spin"), h("span", null, job.stage === "install" ? "در حال آماده کردن دو سرور..." : "در حال تست...")) : !r || sup[0] === "no" ? h("div.pres.hint", null, sup[0] === "no" ? "" : "هنوز تست نشده") : !r.ok ? h("div.pres", null, h("span.tag-bad", null, trErr(r.error)), h("small", null, when(r.t)))
            : h("div.pres.full", null, bar("به ایران", r.down, "a"), bar("به خارج", r.up, "b"), metric("تاخیر", ms(r.rtt)), metric("نوسان", ms(r.jitter)), metric("گم شدن", Math.round(r.loss) + "%"), metric("زمان اتصال", r.setup + " s"), h("small", null, when(r.t))),
          now ? h("span") : b);
      };
      return GROUPS.map(([g, title, text]) => h("section.pgroup", null, h("div.pick-title", null, h("b", null, title), h("span", null, text)), Object.keys(S.proto).filter((k) => P(k).group === g).map(row)));
    });
    this.note.textContent = "نتیجه‌ی هر پروتکل تا ۱۴ روز نگه داشته می‌شود و ترتیب پشتیبان‌های خودکار از همین نتیجه‌ها ساخته می‌شود.";
  },
  export(kind) {
    const rows = this.data ? this.data.latest : []; if (!rows.length) return toast("هنوز نتیجه‌ای نیست", "err");
    const name = "sutaw-benchmark-" + this.id + "." + kind;
    if (kind === "json") return save(name, "application/json", JSON.stringify({ tunnel: this.t.name, policy: this.data.policy, results: rows }, null, 2));
    save(name, "text/csv", csv([["protocol", "time", "ok", "score", "foreign_to_iran_bps", "iran_to_foreign_bps", "rtt_ms", "jitter_ms", "loss_percent", "setup_s", "cpu_percent", "error"]].concat(rows.map((r) => [r.type, new Date(r.t * 1000).toISOString(), r.ok, r.score, r.down, r.up, r.rtt, r.jitter, r.loss, r.setup, r.cpu, r.error]))));
  }
};
