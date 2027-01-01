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
