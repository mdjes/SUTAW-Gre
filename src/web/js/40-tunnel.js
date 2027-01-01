// ---------------- one tunnel
const CHECKS = [
  [/^Tunnel interface on this server$/, "تانل روی سرور ساخته شده"], [/^Tunnel ping \(ICMP\)$|^GRE ping \(ICMP\)$/, "پینگ داخل تانل"],
  [/^TCP through tunnel$/, "اتصال TCP داخل تانل"], [/^UDP through tunnel$/, "اتصال UDP داخل تانل"], [/^Path MTU$/, "اندازه‌ی بسته (MTU)"],
  [/^Speed Iran -> Foreign$/, "سرعت از ایران به خارج"], [/^Speed Foreign -> Iran$/, "سرعت از خارج به ایران"],
  [/^Other server \(public IP\)$/, "در دسترس بودن سرور مقابل"], [/^Public path (.*)$/, "مسیر واقعی کاربر \u2066$1\u2069"]];
const checkName = (n) => { for (const [re, t] of CHECKS) if (re.test(n)) return n.replace(re, t); return n; };
const num = (l, v, u) => v == null ? null : h("div", null, h("span.hint", null, l), h("div", null, h("b", null, ltr(v + (u ? " " + u : "")))));

const Tunnel = {
  build(root, id) {
    this.id = id; this.root = root; this.test = null; this.testSig = null;
    for (const k of ["head", "alert", "link", "live", "ports", "type", "set"]) this[k] = h(k === "head" || k === "alert" ? "div" : "section.card");
    this.testBox = h("section.card"); this.hist = historyCard("ترافیک", "tunnels/" + id + "/history", true);
    this.past = h("section.card"); this.hist.onhistory = (d) => this.renderPast(d.tests);
    add(root, [this.head, this.alert, this.link, this.live, this.testBox, h("div.cols", null, h("div.stack", null, this.type, this.ports), h("div.stack", null, this.set, this.past)), this.hist]);
    this.pollTest();
  },
  destroy() { clearTimeout(this.testTimer); this.id = null; },
  update(s) {
    const t = s.tunnels.find((x) => x.id === this.id);
    if (!t) { location.hash = "#/"; return; }
    this.t = t;
    slot(this.head, [t.name, t.status, t.peer, t.link.hostname, t.enabled, t.managed], () => h("div.page-head", null,
      h("div", null, h("a.btn.quiet", { href: "#/" }, icon("back"), "همه‌ی تانل‌ها"), h("h1", null, t.name || "تانل " + fa.format(t.id)),
        h("div.tun-sub", null, stateTag(t), mono(t.peer), t.link.hostname ? mono(t.link.hostname) : null, mono(t.iface))),
      h("div.actions", null, button("تست تانل", "primary", () => this.startTest()), t.node_of_other ? null : [
        button(t.enabled ? "توقف" : "فعال کردن", "", (b) => t.enabled ? confirmBox("توقف تانل", "ترافیک پورت‌های این تانل تا فعال کردن دوباره قطع می‌شود.", "توقف تانل", () => api("POST", "tunnels/" + t.id + "/enable", { on: false }))
          : act(b, () => api("POST", "tunnels/" + t.id + "/enable", { on: true }), "تانل فعال شد")),
        button("حذف", "danger", () => confirmBox("حذف تانل", "تانل «" + t.name + "» و تاریخچه‌اش حذف می‌شود" + (t.link.up ? "؛ روی سرور مقابل هم پاک می‌شود." : "."), "حذف تانل", async () => { await api("DELETE", "tunnels/" + t.id); location.hash = "#/"; }))])));
    const p = problem(t);
    slot(this.alert, [t.op, t.status, t.diag, t.link.up], () => p);
    this.alert.classList.toggle("hidden", !p);

    const needs = t.managed && !t.link.up;
    slot(this.link, [needs, t.link, t.join], () => h("div.form", null, h("h2", null, "این سرور هنوز به پنل گزارش نمی‌دهد"),
      h("p", null, t.link.version && newer("5", t.link.version) ? "نسخه‌ی " : "", t.link.version && newer("5", t.link.version) ? ltr(t.link.version) : "", t.link.version && newer("5", t.link.version) ? " روی آن نصب است. " : "",
        "تست کامل، پیدا کردن دقیق علت قطعی و تغییر خودکار نوع تانل به این ارتباط نیاز دارند."),
      t.join ? [h("p", null, "یک بار روی سرور خارج اجرا کنید:"), cmdBox(t.join)] : h("p", null, "روی سرور ایران ", mono("sudo sutaw-gre.sh update"), " را بزنید؛ اگر وصل نشد، با «افزودن سرور» یک دستور اتصال تازه بسازید و آنجا اجرا کنید.")));
    this.link.classList.toggle("hidden", !needs);

    this.live.className = "card " + t.status;
    slot(this.live, [t.rtt, t.loss, last(t.rx_hist), last(t.tx_hist), t.strip, t.up7, t.type, t.status, t.iface_mtu], () => [route(t),
      h("div.nums", null, metric("تاخیر", t.rtt == null ? "—" : t.rtt.toFixed(1) + " ms"), metric("پکت‌لاس ۱ دقیقه", t.loss == null ? "—" : t.loss.toFixed(0) + "%"), metric("دریافت", rate(last(t.rx_hist))),
        metric("ارسال", rate(last(t.tx_hist))), metric("آپتایم ۲۴ ساعت", pct(t.up24)), metric("آپتایم ۷ روز", pct(t.up7)), metric("MTU", t.iface_mtu || "—")), strip(t.strip)]);

    const types = t.link.types && S.state.server.types ? t.link.types.filter((x) => S.state.server.types.includes(x)) : S.state.server.types;
    slot(this.type, [t.type, t.udp_port, t.port, types, t.status === "switching", t.link.up, t.node_of_other], () => {
      const udp = h("input", { dir: "ltr", inputmode: "numeric", placeholder: String(t.port), value: t.udp_port });
      const go = (k) => {
        const port = udp.value.trim();
        if (k === t.type && port === t.udp_port) return;
        confirmBox("تغییر به " + TYPES[k][0], t.link.up ? "هر دو سرور با هم تغییر می‌کنند و اتصال چند ثانیه قطع می‌شود. اگر نوع جدید جواب ندهد، خودکار به قبلی برمی‌گردد."
          : "سرور مقابل به پنل وصل نیست؛ بعد از تغییر باید دستور اتصال را روی آن هم اجرا کنید و تا آن موقع تانل قطع است.", "تغییر نوع", async () => {
          const r = await api("POST", "tunnels/" + t.id + "/type", { type: k, port });
          if (r.command) setTimeout(() => joinModal(Object.assign({}, t, { join: r.command })), 50);
        });
      };
      return [h("h2", null, "نوع تانل"), typePicker(t.type, (k) => t.node_of_other || t.status === "switching" || (types ? !types.includes(k) : false), go),
        t.type === "vxlan" || t.type === "wireguard" ? h("label.field", null, h("span", null, "پورت UDP"), h("div.actions", null, h("div", null, udp), button("ذخیره", "", () => go(t.type)))) : null];
    });

    slot(this.ports, [t.ports, t.services, t.managed], () => {
      const sv = t.services || [], map = Object.fromEntries(sv.map((x) => [x.iran, x]));
      const rows = t.ports === "all" ? [h("div.port", null, "همه‌ی پورت‌ها به جز SSH، پنل و استثناها")] : t.ports.split(" ").map((p) => {
        const x = map[parseInt(p, 10)];
        return h("div.port", null, mono(p.replace(":", " → ")), x ? h("span." + (x.up ? "tag-ok" : "tag-bad"), null, x.up ? "سرویس روشن است" : "سرویسی گوش نمی‌دهد") : h("span.hint", null, "وضعیت سرویس نامشخص"));
      });
      return [h("div.card-head", null, h("h2", null, "پورت‌ها"), t.node_of_other ? null : button("ویرایش", "quiet", () => this.editPorts(t))), h("div.ports", null, rows)];
    });

    if (!this.set.contains(document.activeElement)) slot(this.set, [t.settings, t.month, t.name, t.mtu, t.managed, t.node_of_other, t.link.version, S.state.server.latest], () => this.settings(t));
  },
  settings(t) {
    if (t.node_of_other) return [h("h2", null, "تنظیمات"), h("p", null, "این تانل از پنل سرور مستر مدیریت می‌شود.")];
    const c = t.settings, used = t.month ? t.month.rx + t.month.tx : 0, share = c.quota_gb ? Math.min(100, used / c.quota_gb / 1e7) : 0;
    const name = h("input", { maxlength: "40", value: t.name }), fo = h("input", { type: "checkbox", checked: c.failover });
    const quota = h("input", { dir: "ltr", inputmode: "decimal", placeholder: "بدون سقف", value: c.quota_gb ? String(c.quota_gb) : "" });
    const action = h("select", null, h("option", { value: "notify" }, "فقط خبر بده"), h("option", { value: "pause" }, "تانل را متوقف کن"));
    action.value = c.quota_action;
    const save = h("button.btn.primary", { type: "submit" }, "ذخیره");
    const upd = t.link.up && newer(S.state.server.version, t.link.version);
    return [h("h2", null, "تنظیمات"), h("form.form", { onsubmit: (e) => { e.preventDefault(); save.focus(); act(save, async () => {
      const q = parseFloat(quota.value.replace(/[^\d.]/g, "")) || 0;
      await api("POST", "tunnels/" + t.id + "/settings", { name: name.value.trim(), failover: fo.checked, quota_gb: q, quota_action: action.value });
      save.blur(); this.set._sig = null;
    }, "ذخیره شد"); } },
      h("label.field", null, h("span", null, "نام"), name),
      h("label.check", null, fo, h("span", null, h("b", null, "تغییر خودکار نوع تانل"), h("div.hint", null, "اگر مسیر پروتکل فعلی بسته شد، نوع‌های دیگر را امتحان کن تا تانل وصل شود."))),
      h("div.form-row", null, h("label.field", null, h("span", null, "سقف ترافیک ماهانه (GB)"), quota), h("label.field", null, h("span", null, "وقتی پر شد"), action)),
      h("div", null, c.quota_gb ? h("div.meter" + (share >= 100 ? ".bad" : share >= 80 ? ".warn" : ""), null, (() => { const i = h("i"); i.style.width = share + "%"; return i; })()) : null,
        h("p.hint", null, "مصرف این ماه میلادی: ", ltr(bytes(used)), c.quota_gb ? [" از ", ltr(c.quota_gb + " GB")] : null)),
      h("div.actions", null, save, button("تنظیم خودکار MTU", "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/mtu", {}), "اندازه‌گیری شروع شد")),
        upd ? button("آپدیت سرور مقابل", "", (b) => act(b, () => api("POST", "tunnels/" + t.id + "/update", {}), "دستور آپدیت فرستاده شد")) : null))];
  },
  editPorts(t) {
    const inp = h("input", { dir: "ltr", value: t.ports }), err = h("div.form-err", { role: "alert" }), ok = h("button.btn.primary", { type: "submit" }, "ذخیره‌ی پورت‌ها");
    openModal("پورت‌های " + t.name, h("form.form", { onsubmit: async (e) => {
      e.preventDefault(); const v = normPorts(inp.value);
      if (v !== "all" && !PORTS_RE.test(v)) { err.textContent = "فرمت پورت‌ها درست نیست."; return; }
      ok.disabled = true;
      try { await api("POST", "tunnels/" + t.id + "/ports", { ports: v }); closeModal(); toast("پورت‌ها ذخیره شد"); refresh(); } catch (x) { err.textContent = x.message; } finally { ok.disabled = false; }
    } }, h("label.field", null, h("span", null, "پورت‌ها"), inp), h("p.hint", null, PORT_HINT), h("p.hint", null, "با ذخیره، همه‌ی تانل‌ها چند لحظه دوباره راه‌اندازی می‌شوند."), err, h("div.actions", null, ok)));
  },

  // ---------------- test, inside the page
  async startTest() {
    try { this.testSig = null; this.renderTest(await api("POST", "tunnels/" + this.id + "/test", {})); this.testBox.scrollIntoView({ block: "center", behavior: "smooth" }); this.pollTest(); }
    catch (e) { toast(e.message, "err"); }
  },
  async pollTest() {
    clearTimeout(this.testTimer);
    const id = this.id;
    let d;
    try { d = await api("GET", "tunnels/" + id + "/test"); } catch (e) { d = this.test || { state: "none" }; }
    if (this.id !== id) return;
    const was = this.test && this.test.state;
    this.renderTest(d);
    if (d.state === "running") this.testTimer = setTimeout(() => this.pollTest(), 1000);
    else if (was === "running") this.hist.reload();
  },
  renderTest(d) {
    this.test = d;
    const sig = [d.state, d.kind, d.steps, d.result, d.error, d.diag];
    slot(this.testBox, sig, () => {
      const head = (b) => h("div.card-head", null, h("h2", null, "تست تانل"), b || null);
      if (d.state === "none") return [head(button("شروع تست", "", () => this.startTest())), h("p.muted", null, "پینگ، TCP، UDP، اندازه‌ی بسته، سرعت دو طرف و مسیر واقعی کاربر را بررسی می‌کند. حدود ۳۰ ثانیه طول می‌کشد و همین‌جا نتیجه می‌دهد.")];
      const marks = { ok: "✓", warn: "!", fail: "×", skip: "–" };
      const steps = h("ol.steps", null, (d.steps || []).map((x) => h("li", null, h("span.mark." + x.status, { "aria-label": x.status }, marks[x.status]), h("div", null, checkName(x.name), h("small", null, x.detail)))),
        d.state === "running" ? h("li", null, h("span.mark.run.spin"), h("div.muted", null, "در حال بررسی مرحله‌ی بعد...")) : null);
      if (d.state === "running") return [head(), steps];
      const again = button("تست دوباره", "", () => this.startTest());
      if (d.state === "error") return [head(again), h("div.notice", null, h("div", null, h("h3", null, "تست کامل نشد"), h("p", null, trErr(d.error)))), d.steps.length ? steps : null];
      const r = d.result, m = r.metrics || {}, v = r.verdict, f = (x, n) => x == null ? null : x.toFixed(n);
      const msg = { ok: "تانل سالم است", warn: "تانل کار می‌کند، ولی موارد زرد را ببینید", fail: "تانل کار نمی‌کند" }[v];
      return [head(again), h("div.notice." + (v === "fail" ? "bad" : v), null, h("div", null, h("h3", null, d.diag ? d.diag.title : msg), d.diag ? h("p", null, d.diag.hint) :
        d.kind === "quick" ? h("p", null, "این تست فقط از همین سرور انجام شد. برای تست سرعت، UDP و مسیر کاربر، دستور اتصال را یک بار روی سرور مقابل اجرا کنید.") : null)),
        h("div.nums", null, num("پینگ", f(m.ping_avg, 1), "ms"), num("جیتر", f(m.ping_jitter, 1), "ms"), num("پکت‌لاس", f(m.ping_loss, 0), "%"), num("ایران به خارج", f(m.download_mbps, 1), "Mb/s"), num("خارج به ایران", f(m.upload_mbps, 1), "Mb/s")), steps];
    });
  },
  renderPast(list) {
    this.past.classList.toggle("hidden", !list.length);
    const w = { ok: ["سالم", "tag-ok"], warn: ["با هشدار", "tag-warn"], fail: ["ناموفق", "tag-bad"] };
    slot(this.past, list, () => [h("h2", null, "تست‌های قبلی"), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "نتیجه", "پینگ", "سرعت به ایران"].map((x) => h("th", null, x)))),
      h("tbody", null, list.map((x) => h("tr", null, h("td", null, when(x.t)), h("td." + w[x.verdict][1], null, w[x.verdict][0]), h("td.n", null, ltr(x.metrics.ping_avg == null ? "—" : x.metrics.ping_avg.toFixed(1) + " ms")),
        h("td.n", null, ltr(x.metrics.upload_mbps == null ? "—" : x.metrics.upload_mbps.toFixed(0) + " Mb/s")))))))]);
  }
};
