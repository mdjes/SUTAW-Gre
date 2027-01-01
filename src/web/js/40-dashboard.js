// ---------------- dashboard
const avgSeries = (ts, k) => { const n = Math.max(0, ...ts.map((t) => t[k].length)); return Array.from({ length: n }, (_, i) => { const v = ts.map((t) => t[k][i - n + t[k].length]).filter((x) => x != null); return v.length ? v.reduce((a, b) => a + b, 0) / v.length : null; }); };
// The browser warning of a self-signed certificate, and what the panel is doing about it.
function certNotice(c) {
  if (!c || c.active || !can("owner")) return [];
  return [h("div.notice.warn", null, h("div", null, h("h3", null, "مرورگر هنوز برای این پنل هشدار امنیتی می‌دهد"),
    h("p", null, c.busy ? "پنل در حال گرفتن گواهی معتبر است. حدود یک دقیقه بعد صفحه را ببندید و دوباره باز کنید."
      : c.error ? ["گرفتن گواهی معتبر نشد: ", c.error] : !c.auto ? "گواهی معتبر حذف شده است و خودکار گرفته نمی‌شود." : "پنل تا چند دقیقه‌ی دیگر خودش گواهی معتبر می‌گیرد.")),
    h("div.actions", null, h("a.btn", { href: "#/settings/security" }, "گواهی پنل")))];
}
const Home = {
  title: "داشبورد",
  build(root) {
    for (const k of ["cert", "warn", "inv"]) this[k] = h("div.stack");
    this.hero = h("section.hero"); this.kpis = h("div.kpis");
    this.chart = h("div.chart"); this.leg = h("div"); this.top = h("section.card"); this.ev = h("section.card");
    add(root, [pageHead("داشبورد", h("a.btn.wide-only", { href: "#/topology" }, icon("topology"), "توپولوژی"), can("admin") && h("button.btn.primary.wide-only", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")),
      this.cert, this.warn, this.inv, this.hero, this.kpis,
      h("section.card", null, h("div.card-head", null, h("h2", null, "ترافیک زنده"), this.leg), this.chart),
      h("div.cols.wide-left", null, this.top, this.ev)]);
    this.next = 0;
  },
  update(s) {
    const ts = s.tunnels, used = ts.filter((t) => t.enabled), bad = used.filter(isDown), weak = ts.filter((t) => look(t) === "degraded"), wait = used.filter((t) => t.status === "checking" || t.status === "switching");
    const scores = used.filter((t) => t.health.score != null).map((t) => t.health.score), score = scores.length ? Math.round(scores.reduce((a, b) => a + b, 0) / scores.length) : null;
    const rx = sumSeries(ts, "rx_hist"), tx = sumSeries(ts, "tx_hist"), rtt = avgSeries(used, "rtt_hist");
    const conns = ts.every((t) => t.conns == null) ? null : ts.reduce((a, t) => a + (t.conns || 0), 0), month = ts.reduce((a, t) => a + (t.month ? t.month.rx + t.month.tx : 0), 0);
    const ups = used.map((t) => t.up24).filter((v) => v != null), up = ups.length ? ups.reduce((a, b) => a + b, 0) / ups.length : null;
    // Connected is not the same as healthy: name the worst measured problem instead of claiming all is well.
    const issue = used.filter((t) => t.health.parts.length && t.health.score < 85).sort((a, b) => a.health.score - b.health.score)[0], why = issue && issue.health.parts.slice().sort((a, b) => b.points - a.points)[0];
    const state = bad.length ? "bad" : weak.length ? "warn" : !used.length || wait.length ? "idle" : issue ? "warn" : "ok";
    const title = bad.length ? (bad.length === 1 ? "تانل " + tname(bad[0]) + " قطع است" : fa.format(bad.length) + " تانل قطع است")
      : weak.length ? (weak.length === 1 ? "تانل " + tname(weak[0]) + " دارای اختلال است" : fa.format(weak.length) + " تانل دارای اختلال است")
        : !ts.length ? "هنوز سروری وصل نیست" : !used.length ? "همه‌ی تانل‌ها متوقف‌اند" : wait.length ? "در حال بررسی تانل‌ها" : issue ? "تانل‌ها وصل‌اند، ولی باید بررسی شوند" : "همه‌چیز سالم است";
    const shown = ts.slice().sort((a, b) => (isDown(b) - isDown(a)) || (last(b.rx_hist) || 0) + (last(b.tx_hist) || 0) - (last(a.rx_hist) || 0) - (last(a.tx_hist) || 0)).slice(0, 3);
    this.hero.className = "hero " + state;
    slot(this.hero, [title, why && [why.key, why.value], score, shown.map((t) => [t.id, t.name, look(t), t.type, Math.round(t.rtt * 10), Math.round(Math.log10(10 + (last(t.rx_hist) || 0))), Math.round(Math.log10(10 + (last(t.tx_hist) || 0)))]), conns, Math.round(month / 1e7), up && up.toFixed(1), used.length], () => [
      h("div.hero-sum", null, h("div.hero-title", null, ring(score, "huge"), h("div", null, h("h2", null, title), h("p.hint", null, score == null ? "با وصل شدن تانل، سلامت آن اینجا می‌آید." : issue && !bad.length && !weak.length ? [tname(issue), ": ", PART[why.key][0], " ", ltr(why.value + PART[why.key][1])] : "امتیاز سلامت تانل‌های روشن"))),
        h("div.pills", null, [["آپتایم ۲۴ ساعت", pct(up)], ["اتصال‌های فعال", conns == null ? "—" : conns.toLocaleString("en-US")], ["مصرف این ماه", bytes(month)]].map(([l, v]) => h("span.pill", null, l, h("b", null, ltr(v)))))),
      h("div.hero-map", null, shown.length ? [shown.map((t) => h("a.leg-row", { href: "#/t/" + t.id }, h("div.leg-head", null, h("b", null, tname(t)), stateTag(t), h("span.grow"), h("span.hint", null, "تاخیر ", ltr(ms(t.rtt)))), route(t))),
        ts.length > shown.length ? h("a.link", { href: "#/tunnels" }, "همه‌ی تانل‌ها (", fa.format(ts.length), ")") : null]
        : h("div.empty", null, h("p", null, "دستور اتصال را بسازید و روی سرور دیگر اجرا کنید."), can("admin") && button("افزودن سرور " + otherSide(), "primary", addModal)))]);
    const kpi = (cls, ic, label, value, sub, series) => h("div.kpi." + cls, null, h("span.kpi-ic", null, icon(ic)), h("div", null, h("span.kpi-l", null, label), h("b", null, ltr(value)), h("small", null, sub)), series ? spark(series) : null);
    slot(this.kpis, [rx.slice(-40), tx.slice(-40), rtt.slice(-40).map((v) => v && Math.round(v * 10)), ts.filter((t) => t.link.up).length, ts.length], () => [
      kpi("s1", "down", "دریافت", rate(last(rx)), "همه‌ی تانل‌ها", rx), kpi("s2", "up", "ارسال", rate(last(tx)), "همه‌ی تانل‌ها", tx),
      kpi("acc", "pulse", "تاخیر میانگین", ms(last(rtt)), "تانل‌های روشن", rtt),
      kpi("sec", "server", "نودهای متصل", ts.filter((t) => t.link.up).length + 1 + " / " + (ts.length + 1), "با همین سرور", null)]);
    slot(this.cert, s.server.cert || null, () => certNotice(s.server.cert)); this.cert.classList.toggle("hidden", !this.cert.childNodes.length);
    slot(this.warn, ts.map((t) => [t.status, t.diag, t.op, t.name]), () => ts.map((t) => problem(t, true)).filter(Boolean));
    this.warn.classList.toggle("hidden", !this.warn.childNodes.length);
    slot(this.inv, s.invites, () => s.invites.map(inviteCard)); this.inv.classList.toggle("hidden", !s.invites.length);
    this.leg.replaceChildren(liveLegend(last(rx), last(tx)));
    if (ts.length) liveChart(this.chart, rx, tx); else this.chart.replaceChildren(h("div.empty", null, "با وصل شدن اولین سرور، ترافیک اینجا می‌آید."));
    const order = ts.slice().sort((a, b) => (last(b.rx_hist) || 0) + (last(b.tx_hist) || 0) - (last(a.rx_hist) || 0) - (last(a.tx_hist) || 0)).slice(0, 6);
    slot(this.top, order.map((t) => [t.id, t.name, look(t), t.type, t.rtt, last(t.rx_hist), last(t.tx_hist), t.health.score]), () => [h("div.card-head", null, h("h2", null, "تانل‌ها"), h("a.link", { href: "#/tunnels" }, "همه‌ی تانل‌ها")),
      order.length ? h("div.rows", null, order.map((t) => h("a.row", { href: "#/t/" + t.id }, ring(t.health.score), h("div.row-main", null, h("b", null, tname(t)), h("span", null, stateTag(t), protoTag(t.type))),
        metric("تاخیر", ms(t.rtt)), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist)))))) : h("div.empty", null, "هنوز سروری وصل نشده است.")]);
    slot(this.ev, (S.events || []).slice(0, 6).map((e) => [e.id, e.end, e.title]), () => [h("div.card-head", null, h("h2", null, "آخرین رویدادها"), h("a.link", { href: "#/events" }, "همه")), (S.events || []).length ? eventList(S.events.slice(0, 6), true) : h("div.empty", null, "هنوز رویدادی ثبت نشده است.")]);
  }
};
function inviteCard(inv) {
  return h("div.card", null, h("div.card-head", null, h("div", null, h("h3", null, (inv.name || "سرور جدید") + "، در انتظار اتصال"), h("p.hint", null, "پروتکل ", ltr(P(inv.type).name), "، پورت‌ها: ", inv.ports === "all" ? "همه" : mono(inv.ports), "، اعتبار تا ", when(inv.expires))),
    button("لغو", "quiet", (b) => act(b, () => api("DELETE", "invites/" + inv.token), "دعوت لغو شد"))), cmdBox(inv.command));
}

// ---------------- tunnels
const Tunnels = {
  title: "تانل‌ها",
  build(root) {
    this.f = { q: "", st: "all", sort: "name", view: pref("tview") || "cards" }; this.sel = new Set();
    const redraw = () => { this.list._sig = null; this.update(S.state); };
    const q = h("input", { type: "search", placeholder: "نام، آی‌پی، پورت یا پروتکل", "aria-label": "جستجو در تانل‌ها", oninput: () => { this.f.q = q.value.trim().toLowerCase(); redraw(); } });
    const st = h("select", { "aria-label": "وضعیت", onchange: () => { this.f.st = st.value; redraw(); } }, [["all", "همه‌ی وضعیت‌ها"], ["online", "سالم"], ["bad", "قطع"], ["degraded", "دارای اختلال"], ["disabled", "متوقف"]].map(([v, l]) => h("option", { value: v }, l)));
    const so = h("select", { "aria-label": "ترتیب", onchange: () => { this.f.sort = so.value; redraw(); } }, [["name", "به ترتیب نام"], ["health", "بدترین سلامت اول"], ["rtt", "بیشترین تاخیر اول"], ["traffic", "پرترافیک‌ترین اول"]].map(([v, l]) => h("option", { value: v }, l)));
    const mode = h("div.seg.wide-only", { role: "group", "aria-label": "نوع نمایش" }, [["cards", "cards", "کارت"], ["table", "rows", "جدول"]].map(([v, i, l]) => h("button", { type: "button", "aria-label": l, "aria-pressed": String(this.f.view === v), onclick: (e) => {
      this.f.view = v; pref("tview", v); mode.querySelectorAll("button").forEach((b) => b.setAttribute("aria-pressed", String(b === e.currentTarget))); redraw(); } }, icon(i))));
    this.bulk = h("div.bulk.hidden"); this.list = h("div.stack"); this.inv = h("div.stack");
    add(root, [pageHead("تانل‌ها", button("خروجی CSV", "", () => this.export()), can("admin") && h("button.btn.primary.wide-only", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), h("div.filters", null, q, st, so, mode), this.bulk, this.inv, this.list,
      can("admin") && h("button.fab.narrow-only", { type: "button", "aria-label": "افزودن سرور", onclick: addModal }, icon("plus"))]);
  },
  rows(s) {
    const f = this.f, load = (t) => (last(t.rx_hist) || 0) + (last(t.tx_hist) || 0);
    return s.tunnels.filter((t) => (!f.q || [t.name, t.peer, t.ports, P(t.type).name, t.link.hostname].join(" ").toLowerCase().includes(f.q)) && (f.st === "all" || (f.st === "bad" ? isDown(t) : look(t) === f.st)))
      .sort(f.sort === "health" ? (a, b) => (a.health.score ?? 101) - (b.health.score ?? 101) : f.sort === "rtt" ? (a, b) => (b.rtt || 0) - (a.rtt || 0) : f.sort === "traffic" ? (a, b) => load(b) - load(a) : (a, b) => tname(a).localeCompare(tname(b), "fa"));
  },
  update(s) {
    slot(this.inv, s.invites, () => s.invites.map(inviteCard)); this.inv.classList.toggle("hidden", !s.invites.length);
    for (const id of this.sel) if (!s.tunnels.some((t) => t.id === id)) this.sel.delete(id);
    const ts = this.rows(s), table = this.f.view === "table" && innerWidth > 860;
    this.drawBulk();
    if (this.list.contains(document.activeElement) && this.list._sig && document.activeElement.type !== "checkbox") return;
    slot(this.list, [table, [...this.sel], ts.map((t) => [t.id, t.name, look(t), t.type, t.rtt, t.loss, last(t.rx_hist), last(t.tx_hist), t.health.score, t.conns, t.up24, t.op, t.diag, t.month, t.ports, t.backups, t.test])], () => {
      if (!s.tunnels.length) return s.invites.length ? [] : h("div.card.empty", null, h("h2", null, "هنوز سروری وصل نشده"), h("p", null, "دستور اتصال را بسازید و روی سرور ", otherSide(), " اجرا کنید؛ تانل همین‌جا ظاهر می‌شود."), can("admin") && button("افزودن سرور", "primary", addModal));
      if (!ts.length) return h("div.card.empty", null, "تانلی با این فیلتر پیدا نشد.");
      const pick = (t) => can("operator") && h("input", { type: "checkbox", checked: this.sel.has(t.id), "aria-label": "انتخاب " + tname(t), onchange: (e) => { if (e.target.checked) this.sel.add(t.id); else this.sel.delete(t.id); this.drawBulk(); } });
      if (table) return h("div.card.flush", null, h("div.scroll", null, h("table.grid", null, h("thead", null, h("tr", null, ["", "تانل", "وضعیت", "سلامت", "پروتکل", "تاخیر", "گم شدن", "دریافت", "ارسال", "اتصال", "۲۴ ساعت", "تست"].map((x) => h("th", null, x)))),
        h("tbody", null, ts.map((t) => h("tr", null, h("td", null, pick(t)), h("td", null, h("a", { href: "#/t/" + t.id }, h("b", null, tname(t))), h("div.hint", null, mono(t.peer))), h("td", null, stateTag(t)), h("td", null, ring(t.health.score)), h("td", null, protoTag(t.type)),
          [ms(t.rtt), t.loss == null ? "—" : t.loss.toFixed(0) + "%", rate(last(t.rx_hist)), rate(last(t.tx_hist)), t.conns == null ? "—" : t.conns, pct(t.up24)].map((v) => h("td.n", null, ltr(v))), h("td", null, testButton(t))))))));
      return h("div.tgrid", null, ts.map((t) => h("article.card.tun." + look(t), null, h("div.tun-head", null, pick(t), h("a.tun-name", { href: "#/t/" + t.id }, tname(t)), stateTag(t), ring(t.health.score)), route(t),
        h("div.nums", null, metric("تاخیر", ms(t.rtt)), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist))), metric("اتصال‌ها", t.conns == null ? "—" : t.conns), metric("این ماه", t.month ? bytes(t.month.rx + t.month.tx) : "—"), metric("آپتایم ۲۴ ساعت", pct(t.up24))),
        strip(t.strip), h("div.tun-foot", null, h("span", null, "پورت‌ها: ", t.ports === "all" ? "همه" : mono(t.ports.length > 34 ? t.ports.slice(0, 34) + "…" : t.ports)), h("span", null, t.node_of_other ? "مدیریت از پنل مستر" : t.link.up ? (t.backups.length ? "پشتیبان آماده: " + fa.format(t.backups.length) : "بدون پشتیبان") : "نود به پنل وصل نیست"), testButton(t)), problem(t))));
    });
  },
  drawBulk() {
    const n = this.sel.size;
    this.bulk.classList.toggle("hidden", !n);
    slot(this.bulk, [...this.sel], () => {
      const each = (body, text) => (b) => act(b, async () => { for (const id of [...this.sel]) await api("POST", "tunnels/" + id + "/enable", body); this.sel.clear(); this.list._sig = null; }, text);
      return [h("b", null, fa.format(n) + " تانل انتخاب شده"), button("فعال کردن", "", each({ on: true }, "تانل‌ها فعال شدند")), button("توقف", "", () => confirmBox("توقف " + fa.format(n) + " تانل", "ترافیک پورت‌های این تانل‌ها تا فعال کردن دوباره قطع می‌شود.", "توقف", async () => {
        for (const id of [...this.sel]) await api("POST", "tunnels/" + id + "/enable", { on: false }); this.sel.clear(); this.list._sig = null; })), button("لغو انتخاب", "quiet", () => { this.sel.clear(); this.list._sig = null; this.update(S.state); })];
    });
  },
  export() {
    save("sutaw-tunnels.csv", "text/csv", csv([["id", "name", "protocol", "status", "health", "peer", "ports", "rtt_ms", "loss_percent", "connections", "month_rx_bytes", "month_tx_bytes", "uptime_24h_percent"]].concat(
      this.rows(S.state).map((t) => [t.id, t.name, t.type, look(t), t.health.score, t.peer, t.ports, t.rtt, t.loss, t.conns, t.month && t.month.rx, t.month && t.month.tx, t.up24]))));
  }
};
