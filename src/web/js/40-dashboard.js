// ---------------- dashboard
const Home = {
  title: "داشبورد",
  build(root) {
    for (const k of ["figs", "inv", "warn"]) this[k] = h("div." + (k === "figs" ? "figures" : "stack"));
    this.chart = h("div.chart"); this.leg = h("div"); this.top = h("section.card"); this.ev = h("section.card"); this.topo = h("div.mini-topo");
    add(root, [pageHead("داشبورد", can("admin") && h("button.btn.primary.wide-only", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), this.figs, this.warn, this.inv,
      h("div.cols.wide-left", null, h("section.card", null, h("div.card-head", null, h("h2", null, "ترافیک زنده"), this.leg), this.chart), h("section.card", null, h("div.card-head", null, h("h2", null, "توپولوژی"), h("a.link", { href: "#/topology" }, "نمای کامل")), this.topo)),
      h("div.cols.wide-left", null, this.top, this.ev)]);
    this.next = 0;
  },
  update(s) {
    const ts = s.tunnels, on = ts.filter((t) => t.status === "online"), bad = ts.filter((t) => t.enabled && isDown(t)), weak = ts.filter((t) => look(t) === "degraded");
    const scores = ts.filter((t) => t.enabled && t.health.score != null).map((t) => t.health.score), rx = sumSeries(ts, "rx_hist"), tx = sumSeries(ts, "tx_hist");
    const conns = ts.every((t) => t.conns == null) ? null : ts.reduce((a, t) => a + (t.conns || 0), 0), month = ts.reduce((a, t) => a + (t.month ? t.month.rx + t.month.tx : 0), 0);
    const fig = (l, v, sub, cls) => h("div.fig" + (cls ? "." + cls : ""), null, h("span", null, l), h("b", null, ltr(v)), h("small", null, sub));
    slot(this.figs, [ts.map((t) => t.status), on.length, bad.length, weak.length, scores, Math.round(last(rx) / 1e4), Math.round(last(tx) / 1e4), conns, Math.round(month / 1e7)], () => [
      fig("سلامت شبکه", scores.length ? Math.round(scores.reduce((a, b) => a + b, 0) / scores.length) + " / 100" : "—", scores.length ? "میانگین تانل‌های روشن" : "داده‌ای نیست"),
      fig("تانل‌های سالم", on.length - weak.length + " / " + ts.filter((t) => t.enabled).length, bad.length ? fa.format(bad.length) + " قطع" : weak.length ? fa.format(weak.length) + " دارای اختلال" : ts.some((t) => t.enabled && t.status !== "online") ? "در حال بررسی یا تغییر" : "بدون قطعی", bad.length ? "bad" : weak.length ? "warn" : ""),
      fig("نودهای متصل", ts.filter((t) => t.link.up).length + 1 + " / " + (ts.length + 1), "با همین سرور"),
      fig("ترافیک لحظه‌ای", rate((last(rx) || 0) + (last(tx) || 0)), "دریافت و ارسال"),
      fig("اتصال‌های فعال", conns == null ? "—" : conns.toLocaleString("en-US"), conns == null ? "کرنل این آمار را نمی‌دهد" : "تعداد اتصال، نه کاربر"),
      fig("مصرف این ماه", bytes(month), "ماه میلادی")]);
    slot(this.warn, ts.map((t) => [t.status, t.diag, t.op, t.name]), () => ts.map((t) => problem(t, true)).filter(Boolean));
    this.warn.classList.toggle("hidden", !this.warn.childNodes.length);
    slot(this.inv, s.invites, () => s.invites.map(inviteCard)); this.inv.classList.toggle("hidden", !s.invites.length);
    this.leg.replaceChildren(liveLegend(last(rx), last(tx)));
    if (ts.length) liveChart(this.chart, rx, tx); else this.chart.replaceChildren(h("div.empty", null, "با وصل شدن اولین سرور، ترافیک اینجا می‌آید."));
    slot(this.topo, ts.map((t) => [t.id, t.name, look(t), t.type, Math.round(t.rtt)]), () => topoSvg(s, true));
    const order = ts.slice().sort((a, b) => (last(b.rx_hist) || 0) + (last(b.tx_hist) || 0) - (last(a.rx_hist) || 0) - (last(a.tx_hist) || 0)).slice(0, 6);
    slot(this.top, order.map((t) => [t.id, t.name, look(t), t.type, t.rtt, last(t.rx_hist), last(t.tx_hist), t.health.score]), () => [h("div.card-head", null, h("h2", null, "تانل‌ها"), h("a.link", { href: "#/tunnels" }, "همه‌ی تانل‌ها")),
      order.length ? h("div.rows", null, order.map((t) => h("a.row", { href: "#/t/" + t.id }, ring(t.health.score), h("div.row-main", null, h("b", null, tname(t)), h("span", null, stateTag(t), protoTag(t.type))),
        metric("تاخیر", ms(t.rtt)), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist)))))) : h("div.empty", null, h("p", null, "هنوز سروری وصل نشده است."), can("admin") && button("افزودن سرور " + otherSide(), "primary", addModal))]);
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
