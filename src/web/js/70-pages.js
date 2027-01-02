// ---------------- events
const KIND = { down: "قطعی", failover: "تغییر خودکار", failback: "بازگشت", switch: "تغییر پروتکل", service: "سرویس", quota: "سقف ترافیک", loss: "گم شدن بسته", mtu: "MTU", up: "وصل", pause: "توقف", delete: "حذف", restore: "بازیابی", heal: "خودترمیمی" };
function eventList(ev, small) {
  return h("ol.events" + (small ? ".small" : ""), null, ev.map((e) => h("li." + e.level, null, h("i"), h("div", null, h("h3", null, e.name ? e.name + ": " : "", e.title), e.detail && !small ? h("p", null, e.detail) : null,
    e.kind === "down" ? h("p", null, e.end ? "مدت قطعی: " + dur(e.end - e.t) : h("span.tag-bad", null, "هنوز قطع است، از " + dur(Date.now() / 1000 - e.t) + " پیش"), " ",
      h("a.link", { href: "#/incidents/" + e.id, onclick: closeModal }, "جزئیات قطعی")) : null), h("time", null, when(e.t)))));
}
const Events = {
  title: "رویدادها",
  build(root) {
    this.kind = "all"; this.q = ""; this.list = h("section.card"); this.sum = h("div.figures.three");
    const q = h("input", { type: "search", placeholder: "جستجو در رویدادها", "aria-label": "جستجو در رویدادها", oninput: () => { this.q = q.value.trim(); this.update(); } });
    const k = h("select", { "aria-label": "نوع رویداد", onchange: () => { this.kind = k.value; this.update(); } }, h("option", { value: "all" }, "همه‌ی رویدادها"), Object.entries(KIND).map(([v, l]) => h("option", { value: v }, l)));
    add(root, [pageHead("رویدادها", button("خروجی CSV", "", () => save("sutaw-events.csv", "text/csv", csv([["time", "end", "tunnel", "kind", "level", "title", "detail"]].concat(this.rows().map((e) => [new Date(e.t * 1000).toISOString(), e.end ? new Date(e.end * 1000).toISOString() : "", e.name, e.kind, e.level, e.title, e.detail])))))), this.sum, h("div.filters", null, q, k), this.list]);
  },
  rows() { return (S.events || []).filter((e) => (this.kind === "all" || e.kind === this.kind) && (!this.q || (e.name + " " + e.title + " " + e.detail).includes(this.q))); },
  update() {
    const ev = this.rows(), now = Date.now() / 1000, d = (S.events || []).filter((e) => e.kind === "down" && e.t > now - 7 * 86400), lost = d.reduce((a, e) => a + (e.end || now) - e.t, 0);
    slot(this.sum, [d.length, Math.floor(lost / 60)], () => [["قطعی در ۷ روز", fa.format(d.length)], ["مجموع زمان قطعی", d.length ? dur(lost) : "—"], ["تغییر خودکار در ۷ روز", fa.format((S.events || []).filter((e) => (e.kind === "failover" || e.kind === "failback") && e.level === "ok" && e.t > now - 7 * 86400).length)]].map(([l, v]) => h("div.fig", null, h("span", null, l), h("b", null, v))));
    slot(this.list, [this.kind, this.q, ev.map((e) => [e.id, e.end, e.title, e.detail]), Math.floor(now / 60)], () => ev.length ? eventList(ev) : h("div.empty", null, (S.events || []).length ? "رویدادی با این فیلتر پیدا نشد." : "هنوز رویدادی ثبت نشده است. قطع و وصل شدن تانل‌ها اینجا می‌آید."));
  }
};

// ---------------- usage
const Usage = {
  title: "ترافیک",
  build(root) {
    this.tab = h("section.card");
    add(root, [pageHead("ترافیک"), historyCard("همه‌ی تانل‌ها", "history"), this.tab]);
  },
  update(s) {
    slot(this.tab, s.tunnels.map((t) => [t.id, t.name, t.month, t.settings]), () => [h("h2", null, "این ماه، به تفکیک تانل"), s.tunnels.length ? h("div.scroll", null, h("table", null,
      h("thead", null, h("tr", null, ["تانل", "دریافت", "ارسال", "مجموع", "سقف"].map((x) => h("th", null, x)))), h("tbody", null, s.tunnels.map((t) => {
        const m = t.month || { rx: 0, tx: 0 }, q = t.settings.quota_gb;
        return h("tr", null, h("td", null, h("a", { href: "#/t/" + t.id }, t.name || "#" + t.id)), h("td.n", null, ltr(bytes(m.rx))), h("td.n", null, ltr(bytes(m.tx))), h("td.n", null, ltr(bytes(m.rx + m.tx))),
          h("td.n", null, q ? ltr(q + " GB (" + Math.round((m.rx + m.tx) / q / 1e7) + "%)") : "—"));
      })))) : h("div.empty", null, "تانلی وجود ندارد.")]);
  }
};

// ---------------- settings
// ---------------- settings, in tabs
const SET_TABS = [["", "عمومی"], ["security", "امنیت"], ["users", "کاربران"], ["alerts", "هشدارها"], ["backups", "پشتیبان"], ["api", "API"]];
const SET_ROLE = { users: "owner", backups: "owner", api: "owner", alerts: "admin" };
const field = (label, el, hint) => h("label.field", null, h("span", null, label), el, hint ? h("small.hint", null, hint) : null);
const pick = (options, value, attrs) => { const e = h("select", attrs || null, options.map(([v, l]) => h("option", { value: String(v) }, l))); e.value = String(value); return e; };
// A form whose button shows progress and whose error stays next to it.
function saveForm(label, fn, ...kids) {
  const err = h("div.form-err", { role: "alert" }), ok = h("button.btn.primary", { type: "submit" }, label);
  return h("form.form", { onsubmit: async (e) => { e.preventDefault(); err.textContent = ""; ok.disabled = true; try { await fn(); } catch (x) { if (!x.auth) err.textContent = x.message; } finally { ok.disabled = false; } } }, kids, err, h("div.actions", null, ok));
}
const roleSelect = (v) => pick(Object.entries(ROLE).slice(0, 3).map(([k, l]) => [k, l]), v);
const ROLE_HINT = "بیننده فقط می‌بیند. اپراتور تست و توقف و تغییر پروتکل هم دارد. مدیر تانل و پورت و هشدار را هم مدیریت می‌کند. کاربران، توکن‌ها و پشتیبان فقط با مالک است.";
const Settings = {
  title: "تنظیمات",
  build(root, id, tab) {
    const tabs = SET_TABS.filter(([k]) => !SET_ROLE[k] || can(SET_ROLE[k]));
    this.tab = tabs.some((x) => x[0] === tab) ? tab : ""; this.root = root; this.body = h("div.stack");
    add(root, [pageHead("تنظیمات"), h("nav.subtabs", { "aria-label": "بخش‌های تنظیمات" }, tabs.map(([k, l]) => h("a", { href: "#/settings" + (k ? "/" + k : ""), "aria-current": k === this.tab ? "page" : null }, l))), this.body]);
    this.loaded = false; if (!this.tab) { this.up = h("section.card"); this.srv = h("section.card"); add(this.body, [h("div.cols", null, this.up, this.srv)]); }
  },
  destroy() { this.root = null; },
  update(s) { if (!this.tab) this.general(s); else if (!this.loaded) { this.loaded = true; this.load(); } },
  async load() {
    const tab = this.tab, body = this.body;
    try { const parts = await this[tab](); if (this.body === body && this.root) { body.replaceChildren(); add(body, [parts]); } }
    catch (e) { if (!e.auth && this.body === body) { body.replaceChildren(h("div.notice", null, h("div", null, h("h3", null, e.message)), h("div.actions", null, button("دوباره", "", () => this.load())))); } }
  },
  general(s) {
    const v = s.server.version, l = s.server.latest;
    slot(this.up, [v, l], () => [h("h2", null, "نسخه"), h("p", null, "نسخه‌ی نصب‌شده: ", ltr(v || "—"), l ? [newer(l, v) ? "، نسخه‌ی جدید: " : "، آخرین نسخه: ", ltr(l)] : ""),
      !can("operator") ? null : h("div.actions", null, l && newer(l, v) && can("admin") ? button("آپدیت این سرور", "primary", (b) => act(b, () => api("POST", "update", {}), "آپدیت شروع شد؛ پنل حدود یک دقیقه‌ی دیگر دوباره باز می‌شود")) : null,
        button("بررسی نسخه‌ی جدید", "", (b) => act(b, () => api("POST", "update/check", {}), "بررسی شد"))), h("p.hint", null, "سرورهای مقابل را از صفحه‌ی «نودها» آپدیت کنید.")]);
    const sv = s.server;
    slot(this.srv, [sv.service, sv.hostname, sv.ssh_port, sv.panel_port, Math.round(sv.load * 10), Math.round(sv.disk), Math.round(sv.mem_used / sv.mem_total * 50)], () => [h("h2", null, "این سرور"),
      h("div.nums", null, metric("سرویس تانل", sv.service === "active" ? "فعال" : "متوقف"), metric("بار پردازنده", (sv.load || 0).toFixed(1)), metric("حافظه", sv.mem_total ? Math.round(100 * sv.mem_used / sv.mem_total) + "%" : "—"), metric("دیسک", sv.disk ? Math.round(sv.disk) + "%" : "—"), metric("پورت SSH", sv.ssh_port), metric("پورت پنل", sv.panel_port)),
      !can("operator") ? null : h("div.actions", null, button("ری‌استارت همه‌ی تانل‌ها", "", () => confirmBox("ری‌استارت تانل‌ها", "اتصال همه‌ی تانل‌ها چند ثانیه قطع می‌شود.", "ری‌استارت", () => api("POST", "service/restart", {}))))]);
  },

  // --- security of the signed-in account
  async security() {
    const me = S.me = await api("GET", "me"), list = can("owner") ? (await api("GET", "audit")).audit : null;
    const u = h("input", { dir: "ltr", value: me.user, autocomplete: "username", disabled: me.role !== "owner" }), cur = h("input", { type: "password", dir: "ltr", autocomplete: "current-password", required: true }), nw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", minlength: "10", required: true });
    return [h("div.cols", null, h("section.card", null, h("h2", null, "رمز ورود"), saveForm("تغییر رمز", async () => { await api("POST", "account", { user: u.value.trim(), current: cur.value, new: nw.value }); toast("رمز عوض شد؛ دوباره وارد شوید"); showLogin(); },
        field("نام کاربری", u), h("div.form-row", null, field("رمز فعلی", cur), field("رمز جدید (حداقل ۱۰ حرف)", nw)))), this.twoStep(me)),
      can("owner") ? this.cert(await api("GET", "cert")) : null,
      h("section.card", null, h("div.card-head", null, h("h2", null, me.role === "owner" ? "ورودهای فعال همه‌ی کاربران" : "ورودهای فعال"), me.sessions.length > 1 ? button("خروج از بقیه‌ی دستگاه‌های من", "", (b) => act(b, async () => { await api("DELETE", "me/sessions"); await this.load(); })) : null),
        h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["کاربر", "آی‌پی", "مرورگر", "آخرین فعالیت", ""].map((x) => h("th", null, x)))), h("tbody", null, me.sessions.map((x) => h("tr", null, h("td", null, ltr(x.user)), h("td", null, mono(x.ip)), h("td", null, ltr(browser(x.agent))), h("td", null, when(x.seen), x.remembered ? h("div.hint", null, "به خاطر سپرده شده") : null),
          h("td", null, x.current ? h("span.tag-ok", null, "همین دستگاه") : button("خروج", "small", (b) => act(b, async () => { await api("DELETE", "me/sessions/" + x.id); await this.load(); }))))))))),
      list ? h("section.card", null, h("h2", null, "گزارش کارها"), h("p.hint", null, "هر ورود و هر تغییری که از پنل یا API انجام شده است."), h("div.scroll.tall", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "کاربر", "آی‌پی", "کار", "نتیجه"].map((x) => h("th", null, x)))),
        h("tbody", null, list.map((x) => h("tr", null, h("td", null, when(x.t)), h("td", null, ltr(x.user)), h("td", null, mono(x.ip)), h("td", null, mono(x.action)), h("td", null, x.status < 400 ? h("span.tag-ok", null, "انجام شد") : h("span.tag-bad", null, x.status === 403 ? "رد شد" : "خطا ", x.status === 403 ? null : ltr(x.status))))))))) : null];
  },
  // The browser warning goes away with a certificate that browsers trust.
  cert(c) {
    const card = h("section.card"), run = c.job && c.job.state === "running", err = (c.job && c.job.error) || c.error, here = location.hostname;
    const name = h("input", { dir: "ltr", value: c.kind === "acme" && c.name !== c.ip ? c.name : "", placeholder: c.ip, autocomplete: "off" }), crt = h("textarea", { dir: "ltr", rows: "4", required: true, placeholder: "-----BEGIN CERTIFICATE-----" }), key = h("textarea", { dir: "ltr", rows: "4", required: true, placeholder: "-----BEGIN PRIVATE KEY-----" });
    const again = async (res) => { const n = this.cert(res || await api("GET", "cert")); card.replaceWith(n); };
    const url = "https://" + c.name + ":" + location.port + location.pathname;
    add(card, [h("div.card-head", null, h("h2", null, "گواهی پنل"), h("span.tag-" + (c.active ? "ok" : "warn"), null, c.active ? "معتبر" : "خودامضا")),
      h("p", null, c.active ? ["برای ", ltr(c.name), "، تا ", when(c.ends), c.kind === "acme" ? ". خودش تمدید می‌شود." : ". تمدید خودکار ندارد."] : "مرورگر به گواهی خودامضا هشدار «Your connection is not private» می‌دهد. با گواهی رایگان Let's Encrypt این هشدار برداشته می‌شود."),
      c.active ? null : h("p.hint", null, c.auto ? "پنل خودش برای گرفتن این گواهی تلاش می‌کند؛ با دکمه‌ی زیر همین حالا هم می‌شود." : "گرفتن خودکار خاموش است چون گواهی را حذف کرده‌اید. با گرفتن دوباره روشن می‌شود."),
      c.active && c.name !== here ? h("div.notice.ok", null, h("div", null, h("p", null, "پنل را از این به بعد با این آدرس باز کنید:"), cmdBox(url))) : c.active && !run ? h("p.hint", null, "اگر هشدار هنوز هست، صفحه را ببندید و دوباره باز کنید.") : null,
      err && !run ? h("div.notice.warn", null, h("div", null, h("h3", null, "گواهی گرفته نشد"), h("p", null, err), h("p.hint", null, "پنل مثل قبل کار می‌کند."))) : null,
      run ? h("div.pres", null, h("span.mark.run.spin"), h("span", null, c.job.step || "در حال شروع")) : saveForm(c.active ? "گرفتن دوباره" : "گرفتن گواهی", async () => { await api("POST", "cert/issue", { name: name.value.trim() }); await again(); },
        field("دامنه (اختیاری)", name, "خالی بماند، گواهی برای آی‌پی همین سرور گرفته می‌شود. دامنه باید به همین آی‌پی وصل باشد."),
        h("p.hint", null, "پورت ", ltr("80"), " یا ", ltr("443"), " این سرور باید چند ثانیه از اینترنت در دسترس و آزاد باشد. آدرس سرور در فهرست عمومی گواهی‌ها ثبت می‌شود؛ مسیر مخفی پنل نه.")),
      run ? null : h("details", null, h("summary", null, "گواهی خودم را دارم"), saveForm("نصب گواهی", async () => { await api("POST", "cert/custom", { cert: crt.value, key: key.value }); toast("گواهی نصب شد"); await again(); }, field("گواهی کامل (fullchain)", crt), field("کلید خصوصی", key)),
        c.active ? h("div.actions", null, button("برگشت به گواهی خودامضا", "", (b) => act(b, async () => { await api("POST", "cert/remove", {}); await again(); }))) : null)]);
    if (run) setTimeout(() => { if (this.root && card.isConnected) again().catch(() => {}); }, 1500);
    return card;
  },
  twoStep(me) {
    const card = h("section.card"), pw = h("input", { type: "password", dir: "ltr", autocomplete: "current-password", required: true });
    const first = () => { card.replaceChildren(); add(card, [h("div.card-head", null, h("h2", null, "ورود دومرحله‌ای"), h("span.tag-" + (me.totp ? "ok" : "warn"), null, me.totp ? "روشن" : "خاموش")),
      h("p", null, me.totp ? ["بعد از رمز، کد برنامه‌ی گوشی هم پرسیده می‌شود. کد بازیابی باقی‌مانده: ", fa.format(me.codes_left)] : "حتی اگر رمز لو برود، بدون گوشی شما نمی‌شود وارد شد. با Google Authenticator، Aegis و برنامه‌های مشابه کار می‌کند."),
      me.totp ? saveForm("خاموش کردن", async () => { await api("POST", "me/totp/stop", { current: pw.value }); toast("ورود دومرحله‌ای خاموش شد"); await this.load(); }, field("رمز فعلی", pw))
        : saveForm("روشن کردن", async () => second(await api("POST", "me/totp/start", { current: pw.value })), field("رمز فعلی", pw))]); };
    const second = (r) => {
      const code = h("input", { dir: "ltr", inputmode: "numeric", autocomplete: "one-time-code", maxlength: "6", required: true });
      card.replaceChildren(); add(card, [h("h2", null, "کد را با برنامه‌ی گوشی اسکن کنید"), h("div.qr-row", null, qrSvg(r.uri), h("div.stack", null, h("p", null, "اگر اسکن نشد، این کلید را دستی وارد کنید:"), cmdBox(r.secret))),
        saveForm("تأیید", async () => third((await api("POST", "me/totp/confirm", { code: code.value.trim() })).codes), field("کد ۶ رقمی برنامه", code))]); code.focus();
    };
    const third = (codes) => { card.replaceChildren(); add(card, [h("h2", null, "ورود دومرحله‌ای روشن شد"), h("p", null, "این کدهای بازیابی را همین حالا جای امن نگه دارید؛ دیگر نشان داده نمی‌شوند. اگر گوشی گم شد، هر کد یک بار به جای کد برنامه کار می‌کند."), cmdBox(codes.join("  ")), h("div.actions", null, button("نگه داشتم", "primary", () => this.load()))]); };
    first(); return card;
  },

  // --- people
  async users() {
    const list = (await api("GET", "users")).users, n = h("input", { dir: "ltr", required: true, autocomplete: "off" }), p = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", required: true, minlength: "10" }), r = roleSelect("viewer");
    const edit = (x) => { const role = roleSelect(x.role), pw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", placeholder: "بدون تغییر" }), t = h("input", { type: "checkbox" });
      openModal("ویرایش " + x.name, saveForm("ذخیره", async () => { await api("POST", "users/" + x.name, { role: role.value, password: pw.value, reset_totp: t.checked }); closeModal(); toast("ذخیره شد"); await this.load(); }, field("سطح دسترسی", role), field("رمز جدید", pw), x.totp ? h("label.check", null, t, h("span", null, "خاموش کردن ورود دومرحله‌ای (گوشی گم شده)")) : null, h("p.hint", null, "بعد از ذخیره، این کاربر باید دوباره وارد شود."))); };
    return [h("section.card", null, h("h2", null, "کاربران"), h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["نام", "سطح دسترسی", "دومرحله‌ای", "آخرین ورود", ""].map((x) => h("th", null, x)))), h("tbody", null, list.map((x) => h("tr", null, h("td", null, ltr(x.name)), h("td", null, ROLE[x.role]), h("td", null, x.totp ? h("span.tag-ok", null, "روشن") : "خاموش"), h("td", null, x.last ? when(x.last) : "—"),
        h("td", null, x.role === "owner" ? null : h("div.actions", null, button("ویرایش", "small", () => edit(x)), button("حذف", "small.danger", () => confirmBox("حذف کاربر", "کاربر «" + x.name + "» و توکن‌هایی که ساخته حذف می‌شوند.", "حذف کاربر", async () => { await api("DELETE", "users/" + x.name); await this.load(); })))))))))),
      h("section.card", null, h("h2", null, "کاربر تازه"), h("p.hint", null, ROLE_HINT), saveForm("افزودن کاربر", async () => { await api("POST", "users", { name: n.value.trim(), password: p.value, role: r.value }); toast("کاربر ساخته شد"); await this.load(); }, h("div.form-row.three", null, field("نام کاربری", n), field("رمز (حداقل ۱۰ حرف)", p), field("سطح دسترسی", r))))];
  },

  // --- API tokens
  async api() {
    const list = (await api("GET", "tokens")).tokens, n = h("input", { required: true, maxlength: "40", placeholder: "مثلاً Grafana" }), r = roleSelect("viewer"), d = pick([[30, "۳۰ روز"], [90, "۹۰ روز"], [365, "یک سال"]], 90), base = location.origin + location.pathname + "api/v1/";
    return [h("section.card", null, h("h2", null, "توکن‌ها"), list.length ? h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["نام", "دسترسی", "اعتبار تا", "آخرین استفاده", ""].map((x) => h("th", null, x)))), h("tbody", null, list.map((x) => h("tr", null, h("td", null, x.name), h("td", null, ROLE[x.role]), h("td", null, x.expires < Date.now() / 1000 ? h("span.tag-bad", null, "تمام شده") : when(x.expires)), h("td", null, x.used ? when(x.used) : "—"),
        h("td", null, button("باطل کردن", "small", () => confirmBox("باطل کردن توکن", "برنامه‌ای که از «" + x.name + "» استفاده می‌کند دیگر به پنل دسترسی ندارد.", "باطل کردن", async () => { await api("DELETE", "tokens/" + x.id); await this.load(); })))))))) : h("p.hint", null, "هنوز توکنی ساخته نشده است."),
        saveForm("ساخت توکن", async () => { const x = await api("POST", "tokens", { name: n.value, role: r.value, days: +d.value }); await this.load(); openModal("توکن تازه", h("p", null, "همین حالا کپی کنید؛ دیگر نشان داده نمی‌شود."), cmdBox(x.token)); }, h("div.form-row.three", null, field("نام", n), field("دسترسی", r), field("اعتبار", d)))),
      h("section.card", null, h("h2", null, "استفاده"), h("p", null, "آدرس پایه:"), cmdBox(base), h("p", null, "نمونه، فهرست تانل‌های قطع:"), cmdBox(`curl -k -H "Authorization: Bearer TOKEN" "${base}tunnels?status=no-reply"`),
        h("p", null, "تنظیم Prometheus:"), cmdBox(["- job_name: sutaw", "  scheme: https", "  metrics_path: " + location.pathname + "api/v1/metrics", "  tls_config: {insecure_skip_verify: true}", "  authorization: {credentials: TOKEN}", '  static_configs: [{targets: ["' + location.host + '"]}]'].join("\n")), h("div.actions", null, h("a.btn", { href: "api/v1/openapi.json", target: "_blank" }, "مستندات OpenAPI")), h("p.hint", null, "گواهی پنل خودامضا است؛ گزینه‌ی -k بررسی آن را کنار می‌گذارد. هر توکن تا ۱۲۰ درخواست در دقیقه مجاز است."))];
  },

  // --- alerts
  async alerts() {
    const d = await api("GET", "alerts"), c = d.rules, n = (k, min, max) => h("input", { type: "number", dir: "ltr", min: String(min), max: String(max), value: String(c[k]) });
    const f = { cooldown: n("cooldown", 0, 1440), remind: n("remind", 0, 1440), cpu: n("cpu", 0, 100), memory: n("memory", 0, 100), loss: n("loss", 0, 100), latency: n("latency", 0, 10000) }, hours = Array.from({ length: 24 }, (x, i) => [i, fa.format(i) + ":۰۰"]);
    const quiet = h("input", { type: "checkbox", checked: c.quiet }), from = pick(hours, c.quiet_from), to = pick(hours, c.quiet_to), kinds = d.kinds.map((k) => [k, h("input", { type: "checkbox", checked: !c.muted.includes(k.id) })]);
    const tg = h("section.card"); add(tg, [this.telegram(S.state.telegram)]); if (d.telegram_problem) tg.append(h("p.tag-bad", null, "آخرین ارسال ناموفق بود: " + d.telegram_problem.error)); this.tg = tg;
    return [h("section.card", null, h("div.card-head", null, h("h2", null, "کانال‌ها"), h("div.actions", null, Object.entries(CHANNEL).map(([k, x]) => button("+ " + x.name, "small", () => this.channel(k, null))))),
        d.channels.length ? h("div.rows", null, d.channels.map((x) => h("div.chan", null, h("div.grow", null, h("b", null, x.name), h("div.hint", null, CHANNEL[x.type].name, "، ", LEVEL[x.level], x.enabled ? "" : "، خاموش"), x.problem ? h("div.tag-bad", null, "آخرین ارسال ناموفق بود: " + x.problem.error) : null),
          h("div.actions", null, button("پیام آزمایشی", "small", (b) => act(b, () => api("POST", "alerts/channels/" + x.id + "/test", {}), "فرستاده شد")), button("ویرایش", "small", () => this.channel(x.type, x)), button("حذف", "small.danger", () => confirmBox("حذف کانال", "دیگر به «" + x.name + "» هشداری فرستاده نمی‌شود.", "حذف کانال", async () => { await api("DELETE", "alerts/channels/" + x.id); await this.load(); })))))) : h("p.hint", null, "به جز تلگرام، کانالی ساخته نشده است.")),
      h("div.cols", null, h("section.card", null, h("h2", null, "قواعد"), saveForm("ذخیره", async () => { await api("POST", "alerts", Object.assign({ quiet: quiet.checked, quiet_from: +from.value, quiet_to: +to.value, muted: kinds.filter((x) => !x[1].checked).map((x) => x[0].id) }, Object.fromEntries(Object.entries(f).map(([k, e]) => [k, +e.value])))); toast("ذخیره شد"); },
          h("div.form-row", null, field("فاصله‌ی هشدار تکراری (دقیقه)", f.cooldown), field("یادآوری قطعی هر چند دقیقه", f.remind, "صفر یعنی بدون یادآوری")), h("div.form-row", null, field("پردازنده بیشتر از (٪)", f.cpu), field("حافظه بیشتر از (٪)", f.memory)), h("div.form-row", null, field("گم شدن بسته بیشتر از (٪)", f.loss), field("تاخیر بیشتر از (ms)", f.latency, "صفر یعنی خاموش")),
          h("label.check", null, quiet, h("span", null, h("b", null, "ساعت سکوت"), h("div.hint", null, "فقط قطعی‌ها فرستاده می‌شوند؛ بقیه بعد از پایان سکوت می‌رسند. به ساعت سرور."))), h("div.form-row", null, field("از", from), field("تا", to)),
          h("div.field", null, h("span", null, "کدام خبرها فرستاده شود"), h("div.checks", null, kinds.map(([k, e]) => h("label.check", null, e, h("span", null, k.name))))))), tg)];
  },
  channel(type, old) {
    const spec = CHANNEL[type], cfg = old ? old.config : {}, name = h("input", { maxlength: "40", value: old ? old.name : spec.name }), level = pick(Object.entries(LEVEL), old ? old.level : "info"), on = h("input", { type: "checkbox", checked: old ? old.enabled : true });
    const inputs = spec.fields.map(([k, label, hint, opts]) => { const saved = old && old.saved.includes(k); return [k, label, opts ? pick(opts, cfg[k] || opts[0][0]) : h("input", { dir: "ltr", type: k === "password" ? "password" : "text", autocomplete: "off", value: cfg[k] || "", placeholder: saved ? "ذخیره شده؛ برای تغییر وارد کنید" : hint || "" })]; });
    openModal((old ? "ویرایش " : "افزودن ") + spec.name, saveForm("ذخیره", async () => { await api("POST", "alerts/channels" + (old ? "/" + old.id : ""), { type, name: name.value, level: level.value, enabled: on.checked, config: Object.fromEntries(inputs.map(([k, , e]) => [k, e.value])) }); closeModal(); toast("ذخیره شد"); await this.load(); },
      field("نام", name), inputs.map(([, label, e]) => field(label, e)), field("کدام هشدارها", level), h("label.check", null, on, h("span", null, "روشن"))));
  },

  // --- backups
  async backups() {
    const d = await api("GET", "backups"), auto = h("input", { type: "checkbox", checked: d.auto }), hour = pick(Array.from({ length: 24 }, (x, i) => [i, fa.format(i) + ":۰۰"]), d.hour), keep = h("input", { type: "number", dir: "ltr", min: "1", max: "365", value: String(d.keep) }), pw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", placeholder: d.encrypted ? "ذخیره شده؛ برای تغییر وارد کنید" : "بدون رمز" }), clear = h("input", { type: "checkbox" });
    const s3on = h("input", { type: "checkbox", checked: d.s3.enabled }), s3 = [["endpoint", "آدرس سرویس", "https://s3.example.com"], ["bucket", "باکت", ""], ["region", "منطقه", "us-east-1"], ["prefix", "پوشه", "sutaw/"], ["key", "Access key", ""], ["secret", "Secret key", d.s3.has_secret ? "ذخیره شده" : ""]].map(([k, l, p]) => [k, l, h("input", { dir: "ltr", autocomplete: "off", type: k === "secret" ? "password" : "text", value: d.s3[k] || "", placeholder: p })]);
    const file = h("input", { type: "file", accept: ".json,application/json", class: "hidden", onchange: async () => { const f = file.files[0]; file.value = ""; if (!f) return; let x; try { x = JSON.parse(await f.text()); } catch (e) { return toast("این فایل پشتیبان نیست", "err"); } this.restore({ file: x }, x.encrypted); } });
    const KIND = { auto: "خودکار", manual: "دستی", "before-restore": "قبل از بازیابی" };
    return [h("section.card", null, h("div.card-head", null, h("h2", null, "پشتیبان‌های این سرور"), h("div.actions", null, button("پشتیبان‌گیری", "primary", (b) => act(b, async () => { const r = await api("POST", "backups", {}); await this.load(); if (r.error) throw new Error("فایل روی سرور ذخیره شد، ولی ارسال به بیرون نشد: " + r.error); }, "پشتیبان ساخته شد")), button("بازیابی از فایل", "", () => file.click()), file)),
        d.last && d.last.error ? h("div.notice.warn", null, h("div", null, h("h3", null, "آخرین پشتیبان کامل نشد"), h("p", null, d.last.error))) : null,
        d.files.length ? h("div.scroll.tall", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "نوع", "اندازه", "رمزدار", ""].map((x) => h("th", null, x)))), h("tbody", null, d.files.map((x) => h("tr", null, h("td", null, when(x.time)), h("td", null, KIND[x.kind]), h("td.n", null, ltr(bytes(x.size))), h("td", null, x.encrypted ? "بله" : "خیر"), h("td", null, h("div.actions", null, button("بازیابی", "small", () => this.restore({ name: x.name }, false)), h("a.btn.small", { href: "api/backups/" + x.name, download: x.name }, "دانلود"),
          button("حذف", "small.danger", () => confirmBox("حذف پشتیبان", "این فایل از روی سرور پاک می‌شود.", "حذف فایل", async () => { await api("DELETE", "backups/" + x.name); await this.load(); }))))))))) : h("p.hint", null, "هنوز پشتیبانی نیست."),
        h("p.hint", null, "تانل‌ها، پورت‌ها، کلیدهای تانل و تنظیمات هشدار داخل فایل است. کاربران، رمزها و توکن‌های پنل داخلش نیست.")),
      h("section.card", null, h("h2", null, "برنامه و رمز"), saveForm("ذخیره", async () => { await api("POST", "backups/config", { auto: auto.checked, hour: +hour.value, keep: +keep.value, passphrase: pw.value, clear_passphrase: clear.checked, s3: Object.assign({ enabled: s3on.checked }, Object.fromEntries(s3.map(([k, , e]) => [k, e.value]))) }); toast("ذخیره شد"); await this.load(); },
        h("label.check", null, auto, h("span", null, h("b", null, "هر روز خودکار پشتیبان بگیر"))), h("div.form-row.three", null, field("ساعت (به وقت سرور)", hour), field("تعداد نگه‌داری", keep), field("رمز فایل‌ها (حداقل ۱۲ حرف)", pw)), d.encrypted ? h("label.check", null, clear, h("span", null, "رمز را بردار و فایل‌های بعدی را بدون رمز ذخیره کن")) : null, h("p.hint", null, "رمز را جای دیگری هم نگه دارید. اگر این سرور از دست برود، فایل رمزدار بدون آن باز نمی‌شود."),
        h("label.check", null, s3on, h("span", null, h("b", null, "یک نسخه به فضای S3 هم بفرست"), h("div.hint", null, "با هر سرویس سازگار با S3 کار می‌کند. رمز فایل‌ها باید روشن باشد."))), h("div.form-row.three", null, s3.map(([, l, e]) => field(l, e)))))];
  },
  restore(src, locked) {
    const show = async (pass) => {
      const body = Object.assign({ passphrase: pass }, src), d = await api("POST", "backups/preview", body), N = { add: ["اضافه می‌شود", "ok"], remove: ["حذف می‌شود", "bad"], edit: ["تغییر می‌کند", "warn"], same: ["بدون تغییر", "none"] };
      openModal("پیش‌نمایش بازیابی", h("p", null, "پشتیبان ", when(d.created), "، نسخه‌ی ", ltr(d.version)), d.warnings.map((w) => h("div.notice.warn", null, h("div", null, h("p", null, w)))), h("div.scroll.tall", null, h("table", null, h("tbody", null, d.tunnels.map((t) => h("tr", null, h("td", null, h("b", null, t.name || "#" + t.id), h("div.hint", null, mono(t.peer))), h("td", null, h("span.tag-" + N[t.change][1], null, N[t.change][0]),
        t.fields.map((f) => h("div.hint", null, ltr(f.key + (f.from || f.to ? ": " + (f.from || "∅") + " → " + (f.to || "∅") : "")))))))))), h("p.hint", null, "قبل از بازیابی، از وضعیت فعلی یک پشتیبان گرفته می‌شود. تانل‌ها چند ثانیه قطع می‌شوند."),
        h("div.actions", null, button("بازیابی", "primary", async (b) => { if (await act(b, async () => { await api("POST", "restore", body); return true; }, "بازیابی شد")) { closeModal(); this.load(); } }), button("انصراف", "", closeModal)));
    };
    if (!locked) return show("").catch((e) => { if (/رمز/.test(e.message)) this.restore(src, true); else toast(e.message, "err"); });
    const pw = h("input", { type: "password", dir: "ltr", autocomplete: "off", required: true }); openModal("رمز فایل پشتیبان", saveForm("ادامه", () => show(pw.value), field("رمز", pw)));
  },
  telegram(c) {
    const on = h("input", { type: "checkbox", checked: c.enabled }), token = h("input", { dir: "ltr", autocomplete: "off", placeholder: c.has_token ? "ذخیره شده؛ برای تغییر وارد کنید" : "123456:ABC..." });
    const chat = h("input", { dir: "ltr", value: c.chat, placeholder: "123456789" }), label = h("input", { maxlength: "40", value: c.label, placeholder: S.state.server.hostname || "" });
    const save = h("button.btn.primary", { type: "submit" }, "ذخیره");
    return [h("h2", null, "هشدار تلگرام"), h("form.form", { onsubmit: (e) => { e.preventDefault(); save.focus(); act(save, async () => { await api("POST", "telegram", { enabled: on.checked, token: token.value, chat: chat.value, label: label.value }); save.blur(); this.tg._sig = null; }, "ذخیره شد"); } },
      h("label.check", null, on, h("span", null, h("b", null, "قطع و وصل شدن تانل‌ها را خبر بده"), h("div.hint", null, "علت قطعی، تغییر پروتکل، سقف ترافیک و خاموش شدن سرویس‌ها هم ارسال می‌شود."))),
      h("label.field", null, h("span", null, "توکن ربات"), token), h("div.form-row", null, h("label.field", null, h("span", null, "شناسه‌ی چت"), chat), h("label.field", null, h("span", null, "نام سرور در پیام"), label)),
      h("p.hint", null, "ربات را از ", ltr("@BotFather"), " بسازید، یک پیام به آن بدهید و شناسه‌ی خودتان را از ", ltr("@userinfobot"), " بگیرید.", isIran() ? " اگر تلگرام از ایران بسته باشد، پیام از سرور خارجِ وصل به پنل فرستاده می‌شود." : ""),
      h("div.actions", null, save, c.has_token && c.chat ? button("ارسال پیام آزمایشی", "", (b) => act(b, () => api("POST", "telegram/test", {}), "پیام ارسال شد")) : null))];
  },
};
const LEVEL = { info: "همه‌ی خبرها", warning: "هشدارها و قطعی‌ها", critical: "فقط قطعی‌ها" };
const CHANNEL = {
  email: { name: "ایمیل", fields: [["host", "سرور SMTP", "smtp.example.com"], ["port", "پورت", "465"], ["security", "امنیت اتصال", "", [["ssl", "SSL/TLS"], ["starttls", "STARTTLS"], ["none", "بدون رمزنگاری"]]], ["user", "نام کاربری", ""], ["password", "رمز", ""], ["from", "فرستنده", "panel@example.com"], ["to", "گیرنده‌ها، با کاما", "me@example.com"]] },
  discord: { name: "دیسکورد", fields: [["url", "آدرس وب‌هوک", "https://discord.com/api/webhooks/..."]] },
  ntfy: { name: "ntfy", fields: [["url", "آدرس موضوع", "https://ntfy.sh/my-topic"], ["token", "توکن (اختیاری)", ""]] },
  webhook: { name: "وب‌هوک", fields: [["url", "آدرس", "https://example.com/hook"], ["secret", "کلید امضا (اختیاری)", ""]] }
};
const browser = (a) => { const b = /Edg\//.test(a) ? "Edge" : /Firefox\//.test(a) ? "Firefox" : /Chrome\//.test(a) ? "Chrome" : /Safari\//.test(a) ? "Safari" : a.slice(0, 24) || "?", o = /Android/.test(a) ? "Android" : /iPhone|iPad/.test(a) ? "iOS" : /Windows/.test(a) ? "Windows" : /Mac OS/.test(a) ? "macOS" : /Linux/.test(a) ? "Linux" : ""; return b + (o ? " · " + o : ""); };
