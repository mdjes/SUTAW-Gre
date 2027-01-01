// ---------------- every protocol in one table: test one or all, compare, switch
const BENCH_SORT = [["score", "بهترین اول"], ["down", "سریع‌ترین به ایران"], ["up", "سریع‌ترین به خارج"], ["rtt", "کمترین تاخیر"], ["group", "به ترتیب دسته"]];
const Bench = {
  title: "تست پروتکل‌ها",
  build(root, id) {
    this.id = id || null; this.root = root; this.policy = null; this.data = null; this.shown = null; this.secs = pref("secs") || "3";
    this.q = ""; this.only = "all"; this.group = ""; this.sort = pref("bsort") || "score"; this.order = null;
    const redraw = () => { this.order = null; this.out._sig = null; if (S.state) this.draw(); };
    const q = h("input", { type: "search", placeholder: "جستجوی پروتکل", "aria-label": "جستجوی پروتکل", oninput: () => { this.q = q.value.trim().toLowerCase(); redraw(); } });
    const group = h("select", { "aria-label": "دسته", onchange: () => { this.group = group.value; redraw(); } }, h("option", { value: "" }, "همه‌ی دسته‌ها"), GROUPS.map(([g, title]) => h("option", { value: g }, title)));
    const sort = h("select", { "aria-label": "ترتیب", onchange: () => { this.sort = sort.value; pref("bsort", this.sort); redraw(); } }, BENCH_SORT.map(([v, l]) => h("option", { value: v }, l)));
    sort.value = this.sort;
    const only = segmented([["all", "همه"], ["ok", "جواب داده"], ["bad", "ناموفق"], ["enc", "رمزدار"]], "all", (v) => { this.only = v; redraw(); });
    this.bar = h("section.card.bench-bar"); this.sum = h("div.bsum"); this.tools = h("div.filters.bench-tools", null, q, only, group, sort); this.out = h("section.card.flush.bench-card");
    add(root, [pageHead("تست پروتکل‌ها", button("CSV", "", () => this.export("csv")), button("JSON", "", () => this.export("json"))), this.bar, this.sum, this.tools, this.out,
      h("p.hint", null, "هر پروتکل به صورت یک تانل موقت بین همین دو سرور تست می‌شود و تانل اصلی قطع نمی‌شود. تست سرعت در هر جهت حداکثر حدود ", ltr("64 MB"), " پهنای باند مصرف می‌کند. نتیجه‌ها تا ۱۴ روز نگه داشته می‌شوند و ترتیب پشتیبان‌های خودکار از همین‌ها ساخته می‌شود.")]);
  },
  destroy() { clearTimeout(this.timer); this.root = null; },
  async start(types) { await api("POST", "tunnels/" + this.id + "/benchmark", { types, secs: +this.secs }); await this.poll(); },
  job() { const j = this.data && this.data.job; return j && j.state === "running" ? j : null; },
  results() { return Object.fromEntries((this.data ? this.data.latest : []).map((r) => [r.type, r])); },
  best() { return this.data ? this.data.latest.reduce((a, r) => r.score != null && (!a || r.score > a.score) ? r : a, null) : null; },
  update(s) {
    const ts = s.tunnels.filter((t) => !t.node_of_other);
    if (!this.id || !ts.some((t) => t.id === this.id)) this.id = ts.length ? ts[0].id : null;
    const t = this.t = ts.find((x) => x.id === this.id);
    for (const x of [this.sum, this.tools, this.out]) x.classList.toggle("hidden", !t);
    if (!t) { slot(this.bar, 0, () => h("div.empty", null, "اول یک سرور اضافه کنید.")); return; }
    if (this.shown !== t.id) { this.shown = t.id; this.data = null; this.order = null; this.poll(); }
    const err = this.data && this.data.job && this.data.job.error, running = !!this.job();
    slot(this.bar, [ts.map((x) => [x.id, x.name]), t.id, t.link.up, t.link.types, t.link.installable, s.server.types, running, this.policy, err], () => {
      const sel = h("select", { onchange: () => { location.hash = "#/bench/" + sel.value; } }, ts.map((x) => h("option", { value: String(x.id) }, tname(x)))); sel.value = String(t.id);
      const secs = h("select", { onchange: () => { this.secs = secs.value; pref("secs", secs.value); } }, [[1, "۱ ثانیه"], [3, "۳ ثانیه"], [6, "۶ ثانیه"], [10, "۱۰ ثانیه"]].map(([v, l]) => h("option", { value: String(v) }, l))); secs.value = this.secs;
      const pol = h("select", { onchange: () => { this.policy = pol.value; this.order = null; this.poll(); } }, Object.entries(POLICY).map(([v, l]) => h("option", { value: v }, l))); pol.value = this.policy || "balanced";
      const list = Object.keys(S.proto).filter((k) => support(k, t.link, t.ports)[0] !== "no"), all = button("تست همه (" + fa.format(list.length) + ")", "primary", (b) => act(b, () => this.start(list)));
      all.disabled = running || !t.link.up || !can("operator");
      return [h("label.field", null, h("span", null, "تانل"), sel), h("label.field", null, h("span", null, "مدت تست سرعت در هر جهت"), secs), h("label.field", null, h("span", null, "امتیاز بر اساس"), pol),
        h("div.actions", null, all, running ? button("توقف", "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/benchmark_stop", {}))) : null),
        t.link.up ? null : h("div.notice.warn", null, h("div", null, h("h3", null, "سرور مقابل به پنل وصل نیست"), h("p", null, "برای تست، دستور اتصال را یک بار روی آن اجرا کنید.")), t.join ? h("div.actions", null, button("دستور اتصال", "", () => joinModal(t))) : null),
        err ? h("div.notice.warn", null, h("div", null, h("h3", null, trErr(err)))) : null];
    });
    this.summary();
    this.draw();
  },
  // The recommendation (or what is being tested now) and how far the comparison has got.
  summary() {
    const t = this.t, job = this.job(), tested = Object.values(this.results()), ok = tested.filter((r) => r.ok).length, best = this.best();
    const total = Object.keys(S.proto).filter((k) => support(k, t.link, t.ports)[0] !== "no").length;
    slot(this.sum, [tested.length, ok, total, best && [best.type, best.down, best.up, best.rtt, best.score], t.type, t.link.up, job && [job.now, job.results.length, job.types.length, job.stage]], () => {
      const tile = (label, v, cls) => h("div.bcard", null, h("span.kpi-l", null, label), h("b.big" + (cls ? "." + cls : ""), null, ltr(v)));
      let lead;
      if (job) {
        const m = h("i"); m.style.width = Math.round(100 * job.results.length / Math.max(1, job.types.length)) + "%";
        lead = [h("span.mark.run.spin"), h("div.grow", null, h("span.kpi-l", null, job.stage === "install" ? "در حال آماده کردن دو سرور..." : "در حال تست..."), h("b.big", null, job.now ? ltr(P(job.now).name) : "—"),
          h("div.meter", null, m), h("p.hint", null, ltr(fa.format(job.results.length) + " / " + fa.format(job.types.length))))];
      } else if (best) {
        lead = [ring(best.score, "huge"), h("div.grow", null, h("span.kpi-l", null, "پیشنهاد برای این مسیر"), h("b.big", null, ltr(P(best.type).name)),
          h("p.hint", null, "به ایران ", ltr(rate(best.down)), "، به خارج ", ltr(rate(best.up)), "، تاخیر ", ltr(ms(best.rtt)))),
          best.type === t.type ? h("span.tag-ok", null, "همین حالا فعال است") : can("operator") ? button("استفاده از این پروتکل", "primary", () => switchType(t, best.type)) : null];
      } else lead = [ring(null, "huge"), h("div.grow", null, h("b.big", null, "هنوز نتیجه‌ای نیست"), h("p.hint", null, "«تست همه» را بزنید تا بهترین پروتکل این مسیر پیشنهاد شود."))];
      return [h("div.bcard.lead", null, lead), tile("تست‌شده", fa.format(tested.length) + " / " + fa.format(total)), tile("جواب داده", fa.format(ok), ok ? "tag-ok" : ""), tile("ناموفق", fa.format(tested.length - ok), tested.length > ok ? "tag-bad" : "")];
    });
  },
  // Measured ones first (best on top), then untested, failed and unsupported.
  rank(res, sup) {
    const all = GROUPS.flatMap(([g]) => Object.keys(S.proto).filter((k) => P(k).group === g)), key = this.sort;
    if (key === "group") return all;
    const val = (k) => { const r = res[k]; return r && r.ok && r[key] != null ? (key === "rtt" ? -r[key] : r[key]) : null; };
    const tier = (k) => val(k) != null ? 0 : !res[k] && sup[k][0] !== "no" ? 1 : res[k] ? 2 : 3;
    return all.slice().sort((a, b) => tier(a) - tier(b) || (val(b) || 0) - (val(a) || 0));
  },
  draw() {
    const t = this.t; if (!t) return;
    const job = this.job(), res = this.results(), sup = Object.fromEntries(Object.keys(S.proto).map((k) => [k, support(k, t.link, t.ports)]));
    const waiting = job ? job.types.slice(job.results.length).filter((k) => k !== job.now) : [], top = Math.max(1, ...Object.values(res).map((r) => Math.max(r.down || 0, r.up || 0)));
    if (!job || !this.order) this.order = this.rank(res, sup);   // rows stay put while a run is going
    const keys = this.order.filter((k) => {
      const p = P(k), r = res[k];
      return (!this.q || [p.name, p.id, netLabel(p)].join(" ").toLowerCase().includes(this.q)) && (!this.group || p.group === this.group)
        && (this.only === "all" || (this.only === "ok" ? r && r.ok : this.only === "bad" ? r && !r.ok : p.enc));
    });
    slot(this.out, [t.id, t.type, t.link.up, sup, res, job && [job.now, job.stage], waiting, keys], () => {
      const speed = (cls, v, label, c) => {
        const i = h("i." + cls); i.style.width = v ? Math.max(2, 100 * v / top) + "%" : "0";
        return h("td." + c, { "data-label": tr(label) }, h("div.bcell", null, h("b", null, ltr(v ? rate(v) : "—")), h("div.track", { "aria-hidden": "true" }, i)));
      };
      const num = (label, v, c) => h("td." + c, { "data-label": tr(label) }, h("b", null, ltr(v)));
      const row = (k) => {
        const p = P(k), r = res[k], [s, why] = sup[k], now = job && job.now === k, wait = waiting.includes(k), active = k === t.type;
        const test = button(wait ? "در صف" : r ? "تست دوباره" : "تست", "small", (x) => act(x, () => this.start([k])));
        test.disabled = s === "no" || !t.link.up || wait || now || !can("operator"); test.setAttribute("aria-label", "تست " + p.name);
        const use = r && r.ok && !active && s !== "no" && !now && can("operator") ? button("انتخاب", "small use", () => switchType(t, k)) : null;
        const name = h("td.c-name", null, h("div.bname", null, ring(r && r.ok ? r.score : null), h("div", null, h("b", null, p.enc ? icon("lock") : null, ltr(p.name)),
          h("small", null, netLabel(p) ? ltr(netLabel(p)) : null, active ? h("span.tag-ok", null, "فعال") : null, p.level === "beta" ? h("span", null, "آزمایشی") : null, s !== "ok" ? h("span", null, why) : null))));
        const cells = now ? h("td.c-msg", { colspan: "7" }, h("span.mark.run.spin"), h("span", null, job.stage === "install" ? "در حال آماده کردن دو سرور..." : "در حال تست..."))
          : r && !r.ok ? [h("td.c-msg", { colspan: "6" }, h("span.tag-bad", null, trErr(r.error))), h("td.c-when", null, when(r.t))]
            : !r || s === "no" ? h("td.c-msg.idle", { colspan: "7" }, s === "no" ? "" : "هنوز تست نشده")
              : [speed("a", r.down, "به ایران", "c-down"), speed("b", r.up, "به خارج", "c-up"), num("تاخیر", ms(r.rtt), "c-rtt"), num("نوسان", ms(r.jitter), "c-jit"),
                num("گم شدن", Math.round(r.loss) + "%", "c-loss"), num("زمان اتصال", r.setup + " s", "c-setup"), h("td.c-when", null, when(r.t))];
        return h("tr" + (active ? ".active" : "") + (s === "no" ? ".off" : ""), { "data-id": k }, name, cells, h("td.c-act", null, h("div", null, use, test)));
      };
      const head = [["پروتکل"], ["به ایران", "s1"], ["به خارج", "s2"], ["تاخیر"], ["نوسان"], ["گم شدن"], ["زمان اتصال"], ["آخرین تست"], [""]];
      return keys.length ? h("table.btable", null, h("thead", null, h("tr", null, head.map(([l, key]) => h("th", { scope: "col" }, key ? h("i.key." + key) : null, l)))), h("tbody", null, keys.map(row)))
        : h("div.empty", null, "پروتکلی با این فیلتر پیدا نشد.");
    });
  },
  async poll() {
    clearTimeout(this.timer);
    const id = this.id;
    try { const d = await api("GET", "tunnels/" + id + "/benchmark" + (this.policy ? "?policy=" + this.policy : "")); if (!this.root || this.id !== id) return; this.data = d; this.policy = d.policy; } catch (e) { if (e.auth) return; }
    if (this.root && this.job()) this.timer = setTimeout(() => this.poll(), 1200);
    if (this.root && S.state) this.update(S.state);
  },
  export(kind) {
    const rows = this.data ? this.data.latest : []; if (!rows.length) return toast("هنوز نتیجه‌ای نیست", "err");
    const name = "sutaw-benchmark-" + this.id + "." + kind;
    if (kind === "json") return save(name, "application/json", JSON.stringify({ tunnel: this.t.name, policy: this.data.policy, results: rows }, null, 2));
    save(name, "text/csv", csv([["protocol", "time", "ok", "score", "foreign_to_iran_bps", "iran_to_foreign_bps", "rtt_ms", "jitter_ms", "loss_percent", "setup_s", "cpu_percent", "error"]].concat(rows.map((r) => [r.type, new Date(r.t * 1000).toISOString(), r.ok, r.score, r.down, r.up, r.rtt, r.jitter, r.loss, r.setup, r.cpu, r.error]))));
  }
};
