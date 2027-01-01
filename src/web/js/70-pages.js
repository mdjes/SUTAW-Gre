// ---------------- events
const KIND = { down: "قطعی", failover: "تغییر خودکار", failback: "بازگشت", switch: "تغییر پروتکل", service: "سرویس", quota: "سقف ترافیک", loss: "گم شدن بسته", mtu: "MTU", up: "وصل", pause: "توقف", delete: "حذف", restore: "بازیابی" };
function eventList(ev, small) {
  return h("ol.events" + (small ? ".small" : ""), null, ev.map((e) => h("li." + e.level, null, h("i"), h("div", null, h("h3", null, e.name ? e.name + ": " : "", e.title), e.detail && !small ? h("p", null, e.detail) : null,
    e.kind === "down" ? h("p", null, e.end ? "مدت قطعی: " + dur(e.end - e.t) : h("span.tag-bad", null, "هنوز قطع است، از " + dur(Date.now() / 1000 - e.t) + " پیش")) : null), h("time", null, when(e.t)))));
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
const Settings = {
  title: "تنظیمات",
  build(root) {
    this.tg = h("section.card"); this.up = h("section.card"); this.acc = h("section.card"); this.bak = h("section.card"); this.srv = h("section.card");
    add(root, [pageHead("تنظیمات"), h("div.cols", null, h("div.stack", null, this.tg, this.acc), h("div.stack", null, this.up, this.srv, this.bak))]);
  },
  update(s) {
    if (!this.tg.contains(document.activeElement)) slot(this.tg, s.telegram, () => this.telegram(s.telegram));
    if (!this.acc.contains(document.activeElement)) slot(this.acc, s.server.user, () => this.account(s.server.user));
    const v = s.server.version, l = s.server.latest;
    slot(this.up, [v, l], () => [h("h2", null, "نسخه"), h("p", null, "نسخه‌ی نصب‌شده: ", ltr(v || "—"), l ? [newer(l, v) ? "، نسخه‌ی جدید: " : "، آخرین نسخه: ", ltr(l)] : ""),
      h("div.actions", null, l && newer(l, v) ? button("آپدیت این سرور", "primary", (b) => act(b, () => api("POST", "update", {}), "آپدیت شروع شد؛ پنل حدود یک دقیقه‌ی دیگر دوباره باز می‌شود")) : null,
        button("بررسی نسخه‌ی جدید", "", (b) => act(b, () => api("POST", "update/check", {}), "بررسی شد"))), h("p.hint", null, "سرورهای مقابل را از صفحه‌ی هر تانل آپدیت کنید.")]);
    const sv = s.server;
    slot(this.srv, [sv.service, sv.hostname, sv.ssh_port, sv.panel_port, Math.round(sv.load * 10), Math.round(sv.disk), Math.round(sv.mem_used / sv.mem_total * 50)], () => [h("h2", null, "این سرور"),
      h("div.nums", null, metric("سرویس تانل", sv.service === "active" ? "فعال" : "متوقف"), metric("بار پردازنده", (sv.load || 0).toFixed(1)), metric("حافظه", sv.mem_total ? Math.round(100 * sv.mem_used / sv.mem_total) + "%" : "—"), metric("دیسک", sv.disk ? Math.round(sv.disk) + "%" : "—"), metric("پورت SSH", sv.ssh_port), metric("پورت پنل", sv.panel_port)),
      h("div.actions", null, button("ری‌استارت همه‌ی تانل‌ها", "", () => confirmBox("ری‌استارت تانل‌ها", "اتصال همه‌ی تانل‌ها چند ثانیه قطع می‌شود.", "ری‌استارت", () => api("POST", "service/restart", {}))))]);
    slot(this.bak, 1, () => this.backup());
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
  account(user) {
    const u = h("input", { dir: "ltr", value: user, autocomplete: "username" }), cur = h("input", { type: "password", dir: "ltr", autocomplete: "current-password" }), nw = h("input", { type: "password", dir: "ltr", autocomplete: "new-password", minlength: "8" });
    const err = h("div.form-err", { role: "alert" }), save = h("button.btn", { type: "submit" }, "تغییر رمز");
    return [h("h2", null, "حساب ورود"), h("form.form", { onsubmit: async (e) => {
      e.preventDefault(); err.textContent = ""; save.disabled = true;
      try { await api("POST", "account", { user: u.value.trim(), current: cur.value, new: nw.value }); toast("رمز عوض شد؛ دوباره وارد شوید"); this.acc._sig = null; showLogin(); } catch (x) { err.textContent = x.message; } finally { save.disabled = false; }
    } }, h("label.field", null, h("span", null, "نام کاربری"), u), h("div.form-row", null, h("label.field", null, h("span", null, "رمز فعلی"), cur), h("label.field", null, h("span", null, "رمز جدید"), nw)), err, h("div.actions", null, save))];
  },
  backup() {
    const file = h("input", { type: "file", accept: ".json,application/json", class: "hidden", onchange: async () => {
      const f = file.files[0]; if (!f) return;
      let d; try { d = JSON.parse(await f.text()); } catch (e) { file.value = ""; return toast("این فایل پشتیبان نیست", "err"); }
      file.value = "";
      confirmBox("برگرداندن پشتیبان", "همه‌ی تانل‌های فعلی با " + fa.format(Object.keys(d.tunnels || {}).length) + " تانل این فایل جایگزین می‌شوند.", "برگرداندن", () => api("POST", "restore", d));
    } });
    return [h("h2", null, "پشتیبان"), h("p", null, "تانل‌ها، پورت‌ها و تنظیمات در یک فایل. کلیدهای تانل هم داخلش است؛ جای امن نگهش دارید."),
      h("div.actions", null, h("a.btn", { href: "api/backup", download: true }, "دانلود پشتیبان"), button("برگرداندن از فایل", "", () => file.click())), file];
  }
};
