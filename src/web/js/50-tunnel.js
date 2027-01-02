// ---------------- one tunnel, in tabs
const CHECKS = [
  [/^Tunnel interface on this server$/, "تانل روی سرور ساخته شده"], [/^Tunnel ping \(ICMP\)$|^GRE ping \(ICMP\)$/, "پینگ داخل تانل"],
  [/^TCP through tunnel$/, "اتصال TCP داخل تانل"], [/^UDP through tunnel$/, "اتصال UDP داخل تانل"], [/^Path MTU$/, "اندازه‌ی بسته (MTU)"],
  [/^Speed Iran -> Foreign$/, "سرعت از ایران به خارج"], [/^Speed Foreign -> Iran$/, "سرعت از خارج به ایران"],
  [/^Other server \(public IP\)$/, "در دسترس بودن سرور مقابل"], [/^Public path (.*)$/, "مسیر واقعی کاربر \u2066$1\u2069"]];
const checkName = (n) => { for (const [re, t] of CHECKS) if (re.test(n)) return n.replace(re, t); return n; };
const num = (l, v, u) => v == null ? null : h("div", null, h("span.hint", null, l), h("div", null, h("b", null, ltr(v + (u ? " " + u : "")))));

const TABS = [["", "نمای کلی"], ["config", "پیکربندی"], ["ports", "پورت‌ها"], ["monitor", "مانیتورینگ"], ["failover", "مسیر پشتیبان"], ["diag", "عیب‌یابی"], ["log", "رویدادها"]];

const Tunnel = {
  title: "تانل",
  build(root, id, tab) {
    this.id = id; this.tab = TABS.some((x) => x[0] === tab) ? tab : ""; this.test = null; this.pastCard = null; this.hist = null; this.boxes = {};
    this.head = h("div"); this.alert = h("div"); this.body = h("div.stack");
    this.nav = h("nav.subtabs", { "aria-label": "بخش‌های تانل" }, TABS.map(([k, l]) => h("a", { href: "#/t/" + id + (k ? "/" + k : ""), "aria-current": k === this.tab ? "page" : null }, l)));
    add(root, [this.head, this.alert, this.nav, this.body]);
    this["build_" + (this.tab || "overview")](id);
    const on = this.nav.querySelector("[aria-current]"); if (on) on.scrollIntoView({ block: "nearest", inline: "center" });
  },
  box(name, cls) { const b = this.boxes[name] = h(cls || "section.card"); return b; },
  destroy() { clearTimeout(this.testTimer); this.id = null; },
  update(s) {
    const t = s.tunnels.find((x) => x.id === this.id);
    if (!t) { location.hash = "#/tunnels"; return; }
    this.t = t;
    crumb([["تانل‌ها", "#/tunnels"], [tname(t)]]);
    slot(this.head, [t.name, look(t), t.peer, t.link.hostname, t.enabled, t.managed, t.health.score, t.type], () => h("div.page-head", null,
      h("div.tun-title", null, ring(t.health.score, "big"), h("div", null, h("h1", null, tname(t)), h("div.tun-sub", null, stateTag(t), protoTag(t.type), mono(t.peer), t.link.hostname ? mono(t.link.hostname) : null))),
      h("div.actions", null, can("operator") && h("a.btn.primary", { href: "#/t/" + t.id + "/diag", onclick: () => { Tunnel.autotest = true; if (this.tab === "diag") this.startTest(); } }, "تست کامل"), t.node_of_other || !can("operator") ? null : [
        button(t.enabled ? "توقف" : "فعال کردن", "", (b) => t.enabled ? confirmBox("توقف تانل", "ترافیک پورت‌های این تانل تا فعال کردن دوباره قطع می‌شود.", "توقف تانل", () => api("POST", "tunnels/" + t.id + "/enable", { on: false }))
          : act(b, () => api("POST", "tunnels/" + t.id + "/enable", { on: true }), "تانل فعال شد")),
        can("admin") && button("حذف", "danger", () => confirmBox("حذف تانل", "تانل «" + t.name + "» و تاریخچه‌اش حذف می‌شود" + (t.link.up ? "؛ روی سرور مقابل هم پاک می‌شود." : "."), "حذف تانل", async () => { await api("DELETE", "tunnels/" + t.id); location.hash = "#/tunnels"; }))])));
    const p = problem(t);
    slot(this.alert, [t.op, t.status, t.diag, t.link.up], () => p);
    this.alert.classList.toggle("hidden", !p);
    this["update_" + (this.tab || "overview")](t, s);
  },

  // --- overview
  build_overview() {
    add(this.body, [this.box("link"), this.box("live"), h("div.cols.wide-left", null, h("section.card", null, h("div.card-head", null, h("h2", null, "ترافیک زنده"), this.leg = h("div")), this.chart = h("div.chart")), this.box("health"))]);
  },
  update_overview(t) {
    const needs = t.managed && !t.link.up, b = this.boxes;
    slot(b.link, [needs, t.join], () => [h("h2", null, "این سرور به پنل گزارش نمی‌دهد"), h("p", null, "تست کامل، پیدا کردن دقیق علت قطعی، مقایسه‌ی پروتکل‌ها و تغییر خودکار به این ارتباط نیاز دارند."),
      t.join ? [h("p", null, "یک بار روی سرور خارج اجرا کنید:"), cmdBox(t.join)] : h("p", null, "روی سرور ایران ", mono("sudo sutaw-gre.sh update"), " را بزنید؛ اگر وصل نشد، با «افزودن سرور» یک دستور اتصال تازه بسازید و آنجا اجرا کنید.")]);
    b.link.classList.toggle("hidden", !needs);
    slot(b.live, [t.rtt, t.loss, t.strip, t.up7, t.type, look(t), t.iface_mtu, t.conns, t.since && Math.floor((S.state.now - t.since) / 60), t.month], () => [route(t), h("div.nums", null, metric("تاخیر", ms(t.rtt)), metric("گم شدن بسته (۱ دقیقه)", t.loss == null ? "—" : t.loss.toFixed(0) + "%"),
      metric("اتصال‌های فعال", t.conns == null ? "—" : t.conns), metric("مصرف این ماه", t.month ? bytes(t.month.rx + t.month.tx) : "—"), metric("آپتایم ۲۴ ساعت", pct(t.up24)), metric("آپتایم ۷ روز", pct(t.up7)),
      h("div.m", null, h("span", null, isDown(t) ? "قطع از" : t.status === "online" ? "وصل از" : "این وضعیت از"), h("b", null, t.since ? dur(S.state.now - t.since) + " پیش" : "—"))), strip(t.strip)]);
    slot(b.health, [t.health, t.settings.failover, t.backups], () => [h("h2", null, "امتیاز سلامت"), h("div.health", null, ring(t.health.score, "huge"), h("div.grow", null, healthWhy(t))),
      h("p.hint", null, "از اندازه‌گیری‌های چند دقیقه‌ی گذشته حساب می‌شود."), h("div.line", null, h("span", null, "پشتیبان بعدی"), t.settings.failover ? t.backups.length ? protoTag(t.backups[0]) : h("span.tag-warn", null, "آماده نیست") : h("span.hint", null, "خاموش"))]);
    this.leg.replaceChildren(liveLegend(last(t.rx_hist), last(t.tx_hist))); liveChart(this.chart, t.rx_hist, t.tx_hist);
  },

  // --- configuration
  build_config(id) {
    add(this.body, [this.box("type"), h("div.cols.three", null, this.box("set"), this.box("route"), this.box("mtu")), this.box("bh")]);
    // The last test of each protocol on this path, shown beside its name.
    this.results = {}; this.picker = null;
    api("GET", "tunnels/" + id + "/benchmark").then((d) => { this.results = Object.fromEntries(d.latest.map((r) => [r.type, r])); if (this.picker) this.picker.setResults(this.results); }).catch(() => {});
  },
  update_config(t) {
    const b = this.boxes, sv = S.state.server, ro = [h("h2", null, "پیکربندی"), h("p", null, "این تانل از پنل سرور مستر مدیریت می‌شود.")];
    slot(b.type, [t.type, t.udp_port, t.port, t.dial, t.domain, t.ports, t.link.types, t.link.installable, sv.types, t.busy, t.link.up, t.node_of_other], () => {
      if (t.node_of_other) return ro;
      let pick = null;
      const port = h("input", { dir: "ltr", inputmode: "numeric", value: t.udp_port }), dial = h("select", null, h("option", { value: "iran" }, "ایران به خارج وصل شود"), h("option", { value: "foreign" }, "خارج به ایران وصل شود"));
      dial.value = t.dial;
      const domain = h("input", { dir: "ltr", value: t.domain || "", placeholder: "t.example.com", autocomplete: "off" });
      const domLabel = h("span"), domHint = h("small.hint"), domF = h("label.field", null, domLabel, domain, domHint);
      const portHint = h("small.hint"), portF = h("label.field", null, h("span", null, "پورت تانل"), port, portHint), dialF = h("label.field", null, h("span", null, "شروع‌کننده‌ی اتصال"), dial), extra = h("div.form-row", null, portF, dialF, domF);
      const ok = button("اعمال روی هر دو سرور", "primary", () => switchType(t, pick.value, { port: port.value.trim(), dial: dial.value, domain: wantsDomain(P(pick.value)) ? domain.value.trim() : undefined }));
      const plain = String(21000 + (+t.local_tun.split(".")[2]) + (t.local_tun.startsWith("10.201.") ? 256 : 0));
      const sync = () => { const p = P(pick.value), sni = p.kind === "reality"; portF.classList.toggle("hidden", !(p.net === "udp" || p.net === "tcp")); dialF.classList.toggle("hidden", !p.dial); domF.classList.toggle("hidden", !wantsDomain(p)); extra.classList.toggle("hidden", [portF, dialF, domF].every((x) => x.classList.contains("hidden")));
        domLabel.textContent = tr(sni ? "سایت پوششی (SNI)" : "دامنه‌ی DNS (اختیاری)"); domain.placeholder = sni ? "www.nvidia.com" : "t.example.com";
        domHint.textContent = tr(sni ? "اتصال دو سرور شبیه بازدید از این سایت دیده می‌شود. خالی: www.nvidia.com" : "خالی: مستقیم از پورت 53 سرور مقابل. با دامنه: رکورد NS آن باید به سرور شنونده اشاره کند.");
        domain.value = pick.value === t.type ? t.domain || "" : "";
        port.value = pick.value === t.type ? t.udp_port : ""; port.placeholder = plain;
        portHint.textContent = tr(sni ? "پورت 443 طبیعی‌تر است، اگر روی سرور خارج آزاد باشد. خالی: پورت خودکار." : ""); };
      pick = this.picker = protoPicker(t.type, t.link, () => sync(), t.ports, { results: this.results, footer: h("div.pk-form", null, extra, h("div.actions", null, ok, h("a.btn", { href: "#/bench/" + t.id }, "تست تک‌تک پروتکل‌ها"))) });
      sync();
      if (t.busy || !can("operator")) ok.disabled = true;
      return [h("h2", null, "پروتکل تانل"), pick];
    });
    b.route.classList.toggle("hidden", t.node_of_other || sv.role !== "iran");
    if (!b.route.contains(document.activeElement) && !b.route.querySelector(".cmd")) slot(b.route, [t.hops, t.busy, t.link.up], () => routeCard(t));
    b.bh.classList.toggle("hidden", P(t.type).kind !== "backhaul");
    b.mtu.classList.toggle("hidden", isForward(t.type));
    if (P(t.type).kind === "backhaul" && !b.bh.contains(document.activeElement)) slot(b.bh, [t.type, t.tune, t.busy, t.node_of_other], () => t.node_of_other ? ro : backhaulSettings(t));
    if (!b.set.contains(document.activeElement)) slot(b.set, [t.settings, t.month, t.name, t.node_of_other], () => t.node_of_other ? ro : can("admin") ? this.settings(t) : [h("h2", null, "نام و سقف ترافیک"), h("p", null, "تغییر این بخش سطح دسترسی مدیر می‌خواهد.")]);
    slot(b.mtu, [t.mtu, t.iface_mtu, t.node_of_other, t.status, t.link.version, sv.version], () => [h("h2", null, "اندازه‌ی بسته و نسخه"), h("dl.facts", null, [["MTU فعلی", ltr(t.iface_mtu || "—")], ["تنظیم", t.mtu === "auto" ? "خودکار" : "اندازه‌گیری‌شده"], ["رابط شبکه", mono(t.iface)], ["نسخه‌ی سرور مقابل", ltr(t.link.version || "—")]].map(([a, x]) => [h("dt", null, a), h("dd", null, x)])),
      t.node_of_other ? null : h("div.actions", null, h("button.btn", { type: "button", disabled: t.status !== "online" || !can("operator"), onclick: (e) => act(e.currentTarget, () => api("POST", "tunnels/" + t.id + "/mtu", {}), "اندازه‌گیری شروع شد") }, "تنظیم خودکار MTU"),
        t.link.up && newer(sv.version, t.link.version) ? button("آپدیت سرور مقابل", "", (x) => act(x, () => api("POST", "tunnels/" + t.id + "/update", {}), "دستور آپدیت فرستاده شد")) : null)]);
  },
  saveSettings(t, change) {
    const c = t.settings;
    return api("POST", "tunnels/" + t.id + "/settings", Object.assign({ name: t.name, failover: c.failover, failback: c.failback, policy: c.policy, order: c.order, degrade_loss: c.degrade_loss, max_switches: c.max_switches, quota_gb: c.quota_gb, quota_action: c.quota_action }, change));
  },
  settings(t) {
    const c = t.settings, used = t.month ? t.month.rx + t.month.tx : 0, share = c.quota_gb ? Math.min(100, used / c.quota_gb / 1e7) : 0;
    const name = h("input", { maxlength: "40", value: t.name }), quota = h("input", { dir: "ltr", inputmode: "decimal", placeholder: "بدون سقف", value: c.quota_gb ? String(c.quota_gb) : "" });
    const action = h("select", null, h("option", { value: "notify" }, "فقط خبر بده"), h("option", { value: "pause" }, "تانل را متوقف کن")), ok = h("button.btn.primary", { type: "submit" }, "ذخیره");
    action.value = c.quota_action;
    return [h("h2", null, "نام و سقف ترافیک"), h("form.form", { onsubmit: (e) => { e.preventDefault(); ok.focus(); act(ok, async () => {
      await this.saveSettings(this.t, { name: name.value.trim(), quota_gb: parseFloat(quota.value.replace(/[^\d.]/g, "")) || 0, quota_action: action.value }); ok.blur(); this.boxes.set._sig = null; }, "ذخیره شد"); } },
      h("label.field", null, h("span", null, "نام"), name), h("div.form-row", null, h("label.field", null, h("span", null, "سقف ماهانه (GB)"), quota), h("label.field", null, h("span", null, "وقتی پر شد"), action)),
      h("div", null, c.quota_gb ? meter(share) : null, h("p.hint", null, "مصرف این ماه میلادی: ", ltr(bytes(used)), c.quota_gb ? [" از ", ltr(c.quota_gb + " GB")] : null)), h("div.actions", null, ok))];
  },

  // --- ports
  build_ports() { add(this.body, [this.box("ports"), this.box("share"), this.box("acl")]); },
  update_ports(t) {
    const b = this.boxes.share, hide = t.node_of_other || S.state.server.role !== "iran" || isForward(t.type);
    b.classList.toggle("hidden", hide);
    if (!hide && !b.contains(document.activeElement)) slot(b, [t.share, t.lb, t.share_active, S.state.tunnels.map((x) => [x.id, x.name, x.type])], () => shareCard(t));
    const acl = this.boxes.acl, noAcl = t.node_of_other || S.state.server.role !== "iran";
    acl.classList.toggle("hidden", noAcl);
    if (!noAcl && !acl.contains(document.activeElement)) slot(acl, [t.allow, t.block], () => aclCard(t));
    slot(this.boxes.ports, [t.ports, t.services, t.node_of_other, t.link.up], () => {
      const map = Object.fromEntries((t.services || []).map((x) => [x.iran, x]));
      const rows = t.ports === "all" ? [["همه‌ی پورت‌ها", "همان پورت", null]] : t.ports.split(" ").map((p) => [p.split(":")[0], p.split(":")[1] || p, map[parseInt(p, 10)]]);
      return [h("div.card-head", null, h("h2", null, "پورت‌های فوروارد شده"), t.node_of_other || !can("admin") ? null : button("ویرایش پورت‌ها", "", () => this.editPorts(t))), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["پورت روی ایران", "پورت روی خارج", "پروتکل", "سرویس مقصد"].map((x) => h("th", null, x)))),
        h("tbody", null, rows.map(([a, b, x]) => h("tr", null, h("td", null, t.ports === "all" ? a : mono(a)), h("td", null, t.ports === "all" ? b : mono(b)), h("td", null, ltr(!isForward(t.type) || P(t.type).via === "tcp" ? "TCP + UDP" : P(t.type).via === "udp" ? "UDP" : "TCP")), h("td", null, x ? h("span." + (x.up ? "tag-ok" : "tag-bad"), null, x.up ? "گوش می‌دهد" : "برنامه‌ای گوش نمی‌دهد") : h("span.hint", null, "نامشخص"))))))),
        h("p.hint", null, "پورت SSH، پورت پنل و پورت‌های استثنا هیچ‌وقت فوروارد نمی‌شوند.")];
    });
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


  // --- monitoring
  build_monitor(id) { this.hist = historyCard("ترافیک و تاخیر", "tunnels/" + id + "/history", true); add(this.body, [this.hist]); },
  update_monitor() {},

  // --- failover
  build_failover() { add(this.body, [h("div.cols.wide-left", null, this.box("fo"), this.box("plan"))]); },
  update_failover(t) {
    const b = this.boxes, ready = Object.keys(S.proto).filter((k) => k !== t.type && support(k, t.link, t.ports)[0] !== "no");
    if (!b.fo.contains(document.activeElement)) slot(b.fo, [t.settings, t.type, t.node_of_other, ready], () => {
      if (!can("admin")) return h("p", null, "تغییر این بخش سطح دسترسی مدیر می‌خواهد.");
      if (t.node_of_other) return h("p", null, "این تانل از پنل سرور مستر مدیریت می‌شود.");
      const c = t.settings, order = c.order.slice(), list = h("ol.order"), fo = h("input", { type: "checkbox", checked: c.failover }), fb = h("input", { type: "checkbox", checked: c.failback });
      const policy = h("select", null, Object.entries(POLICY).map(([v, l]) => h("option", { value: v }, l))), loss = h("input", { type: "number", min: "5", max: "90", dir: "ltr", value: String(c.degrade_loss) }), most = h("input", { type: "number", min: "1", max: "20", dir: "ltr", value: String(c.max_switches) }), ok = h("button.btn.primary", { type: "submit" }, "ذخیره");
      policy.value = c.policy;
      const addSel = h("select", { "aria-label": "افزودن پشتیبان", onchange: () => { if (addSel.value) { order.push(addSel.value); draw(); } } });
      const draw = () => {
        list.replaceChildren(...order.map((k, i) => h("li", null, h("i", null, fa.format(i + 1)), protoTag(k), h("span.grow"), h("button.btn.quiet.icon", { type: "button", disabled: !i, "aria-label": "بالاتر", onclick: () => { order.splice(i - 1, 0, order.splice(i, 1)[0]); draw(); } }, icon("up")),
          h("button.btn.quiet.icon", { type: "button", disabled: i === order.length - 1, "aria-label": "پایین‌تر", onclick: () => { order.splice(i + 1, 0, order.splice(i, 1)[0]); draw(); } }, icon("down")), h("button.btn.quiet.icon", { type: "button", "aria-label": "حذف از فهرست", onclick: () => { order.splice(i, 1); draw(); } }, icon("close")))));
        if (!order.length) list.append(h("li.hint", null, "خودکار: پنل بر اساس اولویت بالا و آخرین مقایسه انتخاب می‌کند."));
        addSel.replaceChildren(h("option", { value: "" }, "افزودن پروتکل به فهرست..."), ...ready.filter((k) => !order.includes(k)).map((k) => h("option", { value: k }, P(k).name)));
      };
      draw();
      return [h("h2", null, "تغییر خودکار به مسیر پشتیبان"), h("form.form", { onsubmit: (e) => { e.preventDefault(); ok.focus(); act(ok, async () => {
        await this.saveSettings(this.t, { failover: fo.checked, failback: fb.checked, policy: policy.value, order, degrade_loss: +loss.value || 20, max_switches: +most.value || 4 }); ok.blur(); b.fo._sig = null; }, "ذخیره شد"); } },
        h("label.check", null, fo, h("span", null, h("b", null, "اگر مسیر پروتکل فعلی بسته شد، عوضش کن"), h("div.hint", null, "هر پشتیبان اول جدا آزمایش می‌شود و تا جواب ندهد تانل فعلی دست نمی‌خورد."))),
        h("label.check", null, fb, h("span", null, h("b", null, "وقتی پروتکل اصلی درست شد، برگرد"), h("div.hint", null, "هر ۵ دقیقه آزمایش می‌شود و بعد از چند بار موفق پشت سر هم برمی‌گردد."))),
        h("div.form-row", null, h("label.field", null, h("span", null, "اولویت انتخاب"), policy), h("label.field", null, h("span", null, "حد گم شدن بسته برای تغییر (٪)"), loss), h("label.field", null, h("span", null, "حداکثر تغییر خودکار در یک ساعت"), most)),
        h("p.hint", null, "وقتی تانل قطع شود، اول همان تانل دوباره ساخته می‌شود؛ اگر کافی نبود پشتیبان‌ها آزمایش می‌شوند؛ اگر هیچ‌کدام جواب نداد، خبرتان می‌کند."),
        h("div.field", null, h("span", null, "ترتیب پشتیبان‌ها"), list, addSel), h("div.actions", null, ok))];
    });
    slot(b.plan, [t.type, t.primary, t.backups, t.settings.failover, t.settings.failback, t.link.up, t.heal.switches, t.settings.max_switches, t.heal.until && Math.ceil((t.heal.until - S.state.now) / 60)], () => [h("h2", null, "وضعیت"), h("dl.facts", null, [["پروتکل فعلی", protoTag(t.type)], ["پروتکل اصلی", protoTag(t.primary)], ["تغییر خودکار در یک ساعت گذشته", ltr(t.heal.switches + " / " + t.settings.max_switches)]].map(([a, x]) => [h("dt", null, a), h("dd", null, x)])),
      t.heal.until ? h("div.notice.warn", null, h("div", null, h("p", null, "تلاش خودکار بعدی: ", dur(Math.max(60, t.heal.until - S.state.now)), " دیگر")), can("operator") ? h("div.actions", null, button("الان دوباره امتحان کن", "small", (x) => act(x, () => api("POST", "tunnels/" + t.id + "/heal", {}), "دوباره امتحان می‌شود"))) : null) : null,
      t.primary !== t.type ? h("p.tag-warn", null, t.settings.failback ? "روی پشتیبان کار می‌کند؛ پروتکل اصلی مرتب آزمایش می‌شود." : "روی پشتیبان کار می‌کند و بازگشت خودکار خاموش است.") : null, h("h3", null, "ترتیب آزمایش در قطعی"),
      !t.link.up ? h("p.tag-warn", null, "سرور مقابل به پنل وصل نیست، پس تغییر خودکار ممکن نیست.") : t.backups.length ? h("ol.order", null, t.backups.map((k, i) => h("li", null, h("i", null, fa.format(i + 1)), protoTag(k)))) : h("p.tag-warn", null, "هیچ پشتیبانی روی هر دو سرور آماده نیست."),
      h("p.hint", null, "پروتکل‌هایی که نصب نشده‌اند در این فهرست نیستند. با تست هرکدام، نیازهایشان نصب می‌شود."), h("a.btn", { href: "#/bench/" + t.id }, "تست و آماده‌سازی")]);
  },

  // --- diagnostics
  build_diag(id) {
    this.testBox = h("section.card"); this.pastCard = h("section.card.hidden");
    add(this.body, [this.testBox, this.pastCard]);
    this.pollTest().then(() => { if (Tunnel.autotest && this.id === id) { Tunnel.autotest = false; this.startTest(); } });
    this.loadPast();
  },
  update_diag() {},
  async loadPast() { const id = this.id; try { const d = await api("GET", "tunnels/" + id + "/history?range=24h"); if (this.id === id && this.pastCard) this.renderPast(d.tests); } catch (e) { /* shown on the next visit */ } },

  // --- events
  build_log() { add(this.body, [this.box("log")]); },
  update_log(t) {
    const ev = (S.events || []).filter((e) => e.tid === t.id);
    slot(this.boxes.log, ev.map((e) => [e.id, e.end, e.title, e.detail]), () => [h("h2", null, "رویدادهای این تانل"), ev.length ? eventList(ev) : h("div.empty", null, "رویدادی ثبت نشده است.")]);
  },

  // ---------------- test, inside the page
  async startTest() {
    try { this.testSig = null; this.renderTest(await api("POST", "tunnels/" + this.id + "/test", {})); this.pollTest(); }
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
    else if (was === "running" && this.pastCard) this.loadPast();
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
    this.pastCard.classList.toggle("hidden", !list.length);
    const w = { ok: ["سالم", "tag-ok"], warn: ["با هشدار", "tag-warn"], fail: ["ناموفق", "tag-bad"] };
    slot(this.pastCard, list, () => [h("h2", null, "تست‌های قبلی"), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "نتیجه", "پینگ", "سرعت به ایران"].map((x) => h("th", null, x)))),
      h("tbody", null, list.map((x) => h("tr", null, h("td", null, when(x.t)), h("td." + w[x.verdict][1], null, w[x.verdict][0]), h("td.n", null, ltr(x.metrics.ping_avg == null ? "—" : x.metrics.ping_avg.toFixed(1) + " ms")),
        h("td.n", null, ltr(x.metrics.upload_mbps == null ? "—" : x.metrics.upload_mbps.toFixed(0) + " Mb/s")))))))]);
  }
};
