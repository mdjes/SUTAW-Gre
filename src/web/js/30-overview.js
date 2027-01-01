// ---------------- overview
const TYPES = {
  gre: ["GRE", "پروتکل 47. سبک و سریع؛ بعضی مسیرها آن را می‌بندند."],
  ipip: ["IPIP", "پروتکل 4. کم‌سربارترین نوع؛ وقتی فقط GRE بسته است."],
  vxlan: ["VXLAN", "داخل UDP می‌رود؛ وقتی GRE در مسیر فیلتر شده است."],
  wireguard: ["WireGuard", "داخل UDP و رمزنگاری‌شده؛ امن‌ترین نوع."]
};
const STATUS = { online: "آنلاین", "no-reply": "قطع", down: "ساخته نشده", disabled: "متوقف", checking: "در حال بررسی", switching: "در حال تغییر نوع" };
const isIran = () => S.state.server.role === "iran";
const otherSide = () => isIran() ? "خارج" : "ایران";
const stateTag = (t) => h("span.state." + t.status, null, STATUS[t.status] || t.status);

function route(t) {
  const iran = isIran() ? t.local_tun : t.peer_tun, out = isIran() ? t.peer_tun : t.local_tun;
  return h("div.route", null, h("div.end", null, h("b", null, "ایران"), mono(iran)),
    h("div.wire", null, h("span", null, TYPES[t.type][0])), h("div.end", null, h("b", null, "خارج"), mono(out)));
}
const metric = (label, v) => h("div.m", null, h("span", null, label), h("b", null, ltr(v)));

function problem(t, compact) {
  const acts = [];
  if (t.op) return h("div.notice." + (t.op.done ? (t.op.ok ? "ok" : "warn") : "info"), null, h("div", null, h("h3", null, t.op.text)));
  if (t.status !== "no-reply" && t.status !== "down") return null;
  if (!compact && t.managed && !t.link.up && t.join) acts.push(button("دستور اتصال", "", () => joinModal(t)));
  if (compact) acts.push(h("a.btn", { href: "#/t/" + t.id }, "بررسی و رفع"));
  const d = t.diag;
  return h("div.notice", null, h("div", null, h("h3", null, d ? d.title : "تانل جواب نمی‌دهد؛ در حال پیدا کردن علت..."),
    h("p", null, d ? d.hint : "این بررسی حدود ۱۵ ثانیه طول می‌کشد.")), acts.length ? h("div.actions", null, acts) : null);
}

function tunnelRow(t, now) {
  const rtt = t.rtt == null ? "—" : t.rtt.toFixed(1) + " ms";
  const down = t.status === "no-reply" && t.since ? "از " + dur(now - t.since) + " پیش" : null;
  return [
    h("a.tun-main", { href: "#/t/" + t.id }, h("div.who", null, h("div.tun-name", null, t.name || "تانل " + fa.format(t.id)),
      h("div.tun-sub", null, stateTag(t), down ? h("span", null, down) : mono(t.peer))), route(t),
      metric("تاخیر", rtt), metric("دریافت", rate(last(t.rx_hist))), metric("ارسال", rate(last(t.tx_hist)))),
    h("div.tun-foot", null, strip(t.strip), h("span.hint", null, "۲۴ ساعت: ", ltr(pct(t.up24)))),
    problem(t, true)];
}

function inviteCard(inv) {
  return h("div.card", null, h("div.card-head", null, h("div", null, h("h3", null, (inv.name || "سرور جدید") + "، در انتظار اتصال"),
    h("p.hint", null, "نوع ", ltr(TYPES[inv.type][0]), "، پورت‌ها: ", inv.ports === "all" ? "همه" : mono(inv.ports))),
    button("لغو", "quiet", (b) => act(b, () => api("DELETE", "invites/" + inv.token), "دعوت لغو شد"))), cmdBox(inv.command));
}

const Home = {
  build(root) {
    this.fig = h("div.figures"); this.inv = h("div.stack"); this.list = h("div.stack");
    add(root, [h("div.page-head", null, h("h1", null, "تانل‌ها"), h("button.btn.primary", { type: "button", onclick: addModal }, icon("plus"), "افزودن سرور")), this.fig, this.inv, this.list]);
    this.rows = {};
  },
  update(s) {
    const ts = s.tunnels, live = ts.filter((t) => t.enabled), on = ts.filter((t) => t.status === "online");
    const rt = on.map((t) => t.rtt).filter((x) => x != null), sum = (k) => ts.reduce((a, t) => a + (last(t[k]) || 0), 0);
    const month = ts.reduce((a, t) => a + (t.month ? t.month.rx + t.month.tx : 0), 0);
    const fig = (l, v, u) => h("div.fig", null, h("span", null, l), h("b", null, ltr(v), u ? h("small", null, " " + u) : null));
    this.fig.replaceChildren(fig("تانل‌های آنلاین", on.length + " / " + live.length), fig("میانگین تاخیر", rt.length ? (rt.reduce((a, b) => a + b, 0) / rt.length).toFixed(1) + " ms" : "—"),
      fig("ترافیک لحظه‌ای", rate(sum("rx_hist") + sum("tx_hist"))), fig("مصرف این ماه", bytes(month)));
    slot(this.inv, s.invites, () => s.invites.map(inviteCard));
    this.inv.classList.toggle("hidden", !s.invites.length);
    const ids = new Set(ts.map((t) => String(t.id)));
    for (const id in this.rows) if (!ids.has(id)) { this.rows[id].remove(); delete this.rows[id]; }
    for (const t of ts) {
      const row = this.rows[t.id] || (this.rows[t.id] = h("article"));
      if (!row.parentNode) this.list.append(row);
      row.className = "card tun " + t.status;
      // Keep the row under the pointer or keyboard focus stable while it is being used.
      if (row.contains(document.activeElement) && row._sig) continue;
      slot(row, t, () => tunnelRow(t, s.now));
    }
    if (this.empty) this.empty.remove();
    this.empty = null;
    if (!ts.length && !s.invites.length) this.list.append(this.empty = h("div.card.empty", null, h("h2", null, "هنوز سروری وصل نشده"),
      h("p", null, "«افزودن سرور» را بزنید، دستور را روی سرور ", otherSide(), " اجرا کنید؛ تانل همین‌جا ظاهر می‌شود.")));
  }
};

// ---------------- add server
const PORTS_RE = /^(\d+(-\d+|:\d+)?)( \d+(-\d+|:\d+)?)*$/;
const normPorts = (v) => v.replace(/[،,]/g, " ").replace(/\s+/g, " ").trim().toLowerCase();
const PORT_HINT = ["با فاصله جدا کنید: ", mono("2050"), " همان پورت، ", mono("2080:443"), " پورت ۲۰۸۰ ایران به ۴۴۳ خارج، ", mono("3000-3100"), " بازه، ", mono("all"), " همه‌ی پورت‌ها."];
function typePicker(value, disabled, onpick) {
  const e = h("div.types", { role: "group", "aria-label": "نوع تانل" });
  e.value = value;
  for (const k in TYPES) e.append(h("button.type", { type: "button", "aria-pressed": String(k === value), disabled: disabled ? disabled(k) : false, onclick: (ev) => {
    if (onpick) return onpick(k);
    e.value = k; e.querySelectorAll("button").forEach((b) => b.setAttribute("aria-pressed", String(b === ev.currentTarget)));
  } }, h("b", null, TYPES[k][0]), h("span", null, TYPES[k][1])));
  return e;
}
function addModal() {
  const iran = isIran();
  const name = h("input", { maxlength: "40", placeholder: iran ? "مثلاً فنلاند" : "مثلاً تهران ۱" }), ports = h("input", { dir: "ltr", placeholder: "2050 2080:443" });
  const ip = h("input", { dir: "ltr", placeholder: "خالی بگذارید تا خودکار پیدا شود" }), err = h("div.form-err", { role: "alert" });
  const types = typePicker("gre"), go = h("button.btn.primary", { type: "submit" }, "ساخت دستور اتصال");
  const form = h("form.form", { onsubmit: async (e) => {
    e.preventDefault(); err.textContent = "";
    const p = normPorts(ports.value), peer = ip.value.trim();
    if (p !== "all" && !PORTS_RE.test(p)) { err.textContent = p ? "فرمت پورت‌ها درست نیست." : "پورت‌ها را وارد کنید، یا all برای همه."; ports.focus(); return; }
    go.disabled = true;
    try {
      const body = { name: name.value.trim(), ports: p, type: types.value };
      const r = peer ? await api("POST", "tunnels", Object.assign(body, { peer })) : await api("POST", "invites", body);
      openModal("این دستور را روی سرور " + otherSide() + " اجرا کنید", h("div.form", null, cmdBox(r.command),
        h("p.hint", null, peer ? "این کد فقط برای همان سرور است و هر وقت لازم شد می‌توانید دوباره اجرایش کنید." : "کد یک‌بار مصرف است و ۲۴ ساعت اعتبار دارد. بعد از اجرا، تانل خودش در پنل ظاهر می‌شود."),
        h("div.actions", null, button("بستن", "", closeModal))));
      refresh();
    } catch (x) { err.textContent = x.message; } finally { go.disabled = false; }
  } }, h("div.form-row", null, h("label.field", null, h("span", null, "نام"), name), h("label.field", null, h("span", null, "پورت‌ها"), ports)), h("p.hint", null, PORT_HINT),
    h("div.field", null, h("span", null, "نوع تانل"), types), iran ? h("label.field", null, h("span", null, "آی‌پی سرور خارج (اختیاری)"), ip) : null, err, h("div.actions", null, go));
  openModal("افزودن سرور " + otherSide(), form);
}
function joinModal(t) {
  openModal("دستور اتصال سرور خارج", h("div.form", null, h("p", null, "روی سرور ", mono(t.peer), " با دسترسی root اجرا کنید:"), cmdBox(t.join),
    h("p.hint", null, "اجرای دوباره‌اش امن است: سرور را آپدیت و به پنل وصل می‌کند. پورت‌ها و نام تانل عوض نمی‌شوند.")));
}
